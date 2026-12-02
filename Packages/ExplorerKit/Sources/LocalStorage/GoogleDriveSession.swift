import CryptoKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a
/// fresh Restore review. The report cannot access file contents or send a write.
public struct GoogleDriveSharedTrashReport: Sendable, CustomReflectable {
    fileprivate struct RestoreWitness: Sendable {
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
        fileprivate let restore: RestoreWitness?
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

        fileprivate var exportMIME: String? {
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
    fileprivate let downloadableRevision: DriveDownloadRevision?
    fileprivate let workspaceExportRevision: WorkspaceExportRevision?
    public fileprivate(set) var modifiedAt: Date?
    public fileprivate(set) var lastViewedAt: Date? = nil
    public fileprivate(set) var sharedWithMeAt: Date? = nil
    public fileprivate(set) var workspaceKind: WorkspaceKind?
    public fileprivate(set) var canDuplicateFile = false
    public fileprivate(set) var canDuplicateWithinSharedDrive = false
    public fileprivate(set) var canCopyWithinSharedDrive = false
    public fileprivate(set) var starred: Bool?
    public fileprivate(set) var canBrowseVersions = false
    public fileprivate(set) var driveQuotaBytes: UInt64? = nil
    public fileprivate(set) var hasReadOnlyContent = false
    public fileprivate(set) var folderColor: GoogleDriveFolderColor?
    fileprivate var folderColorRevision: GoogleDriveFolderColorRevision?
    fileprivate var renameWitness: GoogleDriveItemRevision?
    fileprivate var trashWitness: GoogleDriveTrashWitness?
    fileprivate var moveWitness: GoogleDriveItemRevision?
    fileprivate var shortcutTarget: DriveShortcutTarget?
    fileprivate var sharingVersion: String?
    public fileprivate(set) var canRestoreFromTrash = false
    fileprivate var canEnterSharedDriveFolder = false
    fileprivate var folderDownloadVersion: String?
    fileprivate var offersPrivateFolderCopy = false
    fileprivate var offersOneDriveFileCopy = false
    fileprivate var snapshotOnly = false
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

        fileprivate static let fields = "imageMediaMetadata(width,height,rotation,cameraMake,cameraModel),videoMediaMetadata(width,height,durationMillis)"

        fileprivate struct Observation: Decodable, Sendable {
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
    fileprivate var accountCollection: GoogleDriveAccountCollection? = nil
    public var isAccountCollection: Bool { accountCollection != nil }
    public var isSharedWithMe: Bool { accountCollection == .sharedWithMe }
    public fileprivate(set) var sharedDriveName: String?
    public fileprivate(set) var media: Media?
}

fileprivate struct DriveDownloadRevision: Equatable, Sendable {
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

fileprivate struct WorkspaceExportRevision: Equatable, Sendable {
    let name: String, mimeType: String, version: String
}

fileprivate struct DriveShortcutTarget: Equatable, Sendable {
    let targetID: String
    let version: String
    let mimeType: String
    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
}

fileprivate enum GoogleDriveAccountCollection: Sendable {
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
    fileprivate let binding: Data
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
    private var canAddInUnfilteredMyDriveFolder: Bool {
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
    public fileprivate(set) var canUploadFileToSharedDrive = false
    public let canGoToPreviousPage: Bool
    public let hasNextPage: Bool
    public let isIncomplete: Bool
    public fileprivate(set) var namePrefix: String? = nil
    public fileprivate(set) var starredOnly = false
    public fileprivate(set) var browserPath: [GoogleDriveFolderLocation] = []
    public fileprivate(set) var showsAccountDrive = false
    public fileprivate(set) var reconnectIdentity: GoogleDriveReconnectIdentity?
    public fileprivate(set) var isSharedDriveBrowser = false
    fileprivate var sharedDriveID: String?
    fileprivate var accountCollection: GoogleDriveAccountCollection? = nil
    public var isAccountCollection: Bool { accountCollection != nil }
    public var isReadOnlyCollection: Bool { isAccountCollection && !isTrash }
    public var isSharedWithMe: Bool { accountCollection == .sharedWithMe }
    public var isStarredCollection: Bool { accountCollection == .starred }
    public var isRecentCollection: Bool { accountCollection == .recent }
    public var isTrash: Bool { accountCollection == .trash }
    fileprivate var canCreateSharedDriveFolder = false
    public fileprivate(set) var accountDisplayName: String?
    public fileprivate(set) var accountNickname: String?
    public fileprivate(set) var accountStorage: GoogleDriveStorageSummary?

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
        return showsAccountDrive && !isAccountCollection && !isSharedDriveBrowser && !isIncomplete
            && namePrefix == nil && !starredOnly && item.offersOneDriveFileCopy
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

    fileprivate struct Segment: Equatable, Sendable { let id: String, name: String }
    fileprivate let page: UUID
    fileprivate let connection: UUID
    fileprivate let trail: [Segment]
    fileprivate let prefix: String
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
    fileprivate let pageID: UUID
    fileprivate let generation: UUID
    fileprivate let itemID: String
    fileprivate let snapshot: GoogleDriveFolderTreeSnapshot
    public var name: String { snapshot.root.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderCopyReview: Sendable, CustomReflectable {
    fileprivate let original: GoogleDriveFolderDownload
    fileprivate let destinationPage: UUID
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

fileprivate struct GoogleDriveFolderTreeSnapshot: Equatable, Sendable {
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
    public fileprivate(set) var sharedDriveName: String?
}

@_spi(ApplicationOwnership)
public struct GoogleDriveImageSnapshot: Sendable {
    public let item: GoogleDriveSelectedItem
    public let preview: ArchiveImagePreview
    public let pdf: RasterPDFSnapshot?
    fileprivate let workspacePDFBytes: Data?
}

@_spi(ApplicationOwnership)
public struct GoogleDrivePublicationFolder: Sendable {
    public let location: GoogleDriveFolderLocation
    fileprivate let trail: [GoogleDriveSession.FolderComponent]
    fileprivate let accountBinding: Data
    fileprivate let session: UUID
}

@_spi(ApplicationOwnership)
public struct GoogleDriveCopyDestination: Sendable {
    public let name: String
    fileprivate let fileID: String
    fileprivate let version: String
    fileprivate let accountBinding: Data
    fileprivate let session: UUID
    fileprivate let allowsPublication: Bool
    fileprivate var boundFolder: GoogleDrivePublicationFolder? = nil
    fileprivate var uploadedFolder: GoogleDriveUploadedFolder? = nil
    public var folderPath: [String] { boundFolder?.trail.map(\.name) ?? [name] }
}

/// Internal authority for files in a folder created by this exact upload.
/// Neither a folder name nor a caller-supplied Drive ID can mint this value.
private struct GoogleDriveUploadedFolder: Sendable {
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
    fileprivate let session: UUID
    fileprivate let accountBinding: Data
    fileprivate let page: GoogleDriveFolderPage?

    public var title: String { revision.title }
    public var text: String { revision.text }
    public var canReplaceParagraph: Bool { revision.canReplaceParagraph }
}

@_spi(ApplicationOwnership)
public struct GoogleDocsPreparedEdit: Sendable {
    let capture: GoogleDocsEditCapture
    let edit: GoogleDocsTextRevision.Edit
    fileprivate let id: UUID
}

@_spi(ApplicationOwnership)
public enum GoogleDocsEditOutcome: Equatable, Sendable {
    case verified(privateReviewPending: Bool)
    case rejected(privateReviewPending: Bool)
    case acceptedNeedsReview
    case unconfirmed
}

@_spi(ApplicationOwnership)
public enum GoogleDocsColdReview: Equatable, Sendable {
    case noRecordedEdit
    case verified(privateReviewPending: Bool)
    case expectedEditPresentUnconfirmed
    case priorRevisionStillVisible
    case needsReview
}

/// One app-owned Drive account. Picker and account consent stay separate;
/// only an exact whole-Drive grant admits the My Drive root.
@_spi(ApplicationOwnership)
public actor GoogleDriveSession {
    public static let maximumTextBytes = 64 << 10
    public static let maximumDownloadBytes = 256 << 20
    static let maximumBufferedDownloadBytes = CloudDownloadProducer.maximumBufferedBytes
    public static let maximumDownloadGroupCount = 8
    private static let maximumSelectedItems = 32
    private static let folderPageSize = 24
    fileprivate static let maximumFolderDepth = 8
    private static let downloadTreeFields = "id,name,mimeType,version,trashed,parents,driveId,size,sha256Checksum,capabilities(canListChildren,canDownload,canCopy)"
    static let maximumWorkspaceExportBytes = 10_000_000
    private let transport: GoogleDriveHTTPTransport
    private var connection: Connection?
    private var generation = UUID()
    private var pending: UUID?
    private var folder: FolderListing?
    private var offeredDocumentEdit: UUID?
    private var offeredTrashChange: UUID?
    private var offeredMove: UUID?
    private var renewal: AccountRenewal?
    private var activeStarChanges: [String: UUID] = [:]
    private var offeredFolderColor: UUID?

    private struct AccountRenewal {
        let id: UUID
        let task: Task<Void, Error>
    }
    private struct AccountSignIn: Sendable {
        let clientSecret: GoogleDriveDesktopPicker.ClientSecret?
        var vault: GoogleDriveAccountVault?
        var shortcutID: UUID?
    }
    private struct Connection: Sendable {
        let account: String
        var grant: Grant
        let clientID: String
        var items: [GoogleDriveSelectedItem]
        var signIn: AccountSignIn? = nil
        var accountDisplayName: String? = nil
        var accountStorage: GoogleDriveStorageSummary? = nil
        var accountNickname: String? = nil

        var binding: Data { Self.binding(clientID: clientID, account: account, access: grant.access) }

        static func binding(clientID: String, account: String, access: Access) -> Data {
            let scope = access == .account ? "\0" + access.scope : ""
            return Data(SHA256.hash(data: Data((clientID + "\0" + account + scope).utf8)))
        }
    }
    private enum Access: Equatable, Sendable {
        case picker, account
        var scope: String { self == .picker ? GoogleDriveDesktopPicker.scope : GoogleDriveAccountConsent.scope }
    }
    private struct Grant: Sendable {
        let value: String
        let expires: ContinuousClock.Instant
        let access: Access
        var refreshToken: String? = nil
        var refreshExpires: Date? = nil
        var isCurrent: Bool { expires > .now }
    }
    fileprivate struct FolderComponent: Equatable, Sendable {
        let id: String
        let name: String
        var browserLocation: GoogleDriveFolderLocation? = nil
    }
    private struct FolderPath: Sendable {
        let id: String
        let ancestors: [FolderComponent]
    }
    private struct BrowserFolders: Sendable {
        let accountBinding: Data
        let selectedParent: String?
        var paths: [UUID: FolderPath]
        var displayed: FolderListing?
        var pending: UUID?
    }
    private struct FolderListing: Sendable {
        let page: GoogleDriveFolderPage
        let ancestors: [FolderComponent]
        let current: FolderComponent
        let cursor: FolderCursor
        let nextPageToken: String?
        let destination: GoogleDriveCopyDestination?
    }
    private struct AccountCollectionBrowser: Sendable {
        let location: GoogleDriveFolderLocation
        let accountBinding: Data
        let collection: GoogleDriveAccountCollection
        var displayed: AccountCollectionPage? = nil
    }
    private struct AccountCollectionPage: Sendable {
        let page: GoogleDriveFolderPage
        let records: [String: Metadata]
        let cursor: FolderCursor
        let nextPageToken: String?
    }
    private struct SharedDriveRoute: Sendable {
        let location: GoogleDriveFolderLocation
        /// Empty at the account catalog. Otherwise the first ID names the drive and its root folder.
        let trail: [FolderComponent]
    }
    private struct SharedDriveBrowser: Sendable {
        let catalog: GoogleDriveFolderLocation
        let accountBinding: Data
        var routes: [UUID: SharedDriveRoute]
        var displayed: SharedDrivePage?
        var pending: UUID?
    }
    private struct SharedDrivePage: Sendable {
        let page: GoogleDriveFolderPage
        let route: SharedDriveRoute
        let records: [String: Metadata]
        let cursor: FolderCursor
        let nextPageToken: String?
    }
    private struct SharedDriveObservation {
        let folderVersions: [String]
        let canAddChildren: Bool
        let canDownload: Bool
    }
    private struct SharedDriveRead {
        let shown: SharedDrivePage
        let drive: FolderComponent
        let folder: FolderComponent
        let connection: Connection
        let generation: UUID
        let attempt: UUID
        var browserID: UUID { shown.route.location.browserID }

        func selecting(_ id: String) throws -> SharedDriveItemRead {
            guard let row = shown.records[id], row.sharedDriveVersion != nil else { throw GoogleDriveFailure.unsupportedItem }
            return .init(scope: self, selected: row)
        }
    }
    private struct SharedDriveItemRead {
        let scope: SharedDriveRead
        let selected: Metadata
    }
    private struct SharedDrivePublicationFolder {
        let read: SharedDriveRead
        var created: GoogleDriveCopyIntent? = nil

        var id: String { created?.fileID ?? read.folder.id }
        var trail: [FolderComponent] {
            guard let created else { return read.shown.route.trail }
            return read.shown.route.trail + [.init(id: created.fileID, name: created.name)]
        }
    }
    private struct SharedDrivePublicationVerification {
        let parentVersions: [String]
        let itemVersion: String
    }
    private enum DriveNameSearch {
        case personal(FolderListing, Connection, generation: UUID)
        case shared(SharedDriveRead, Connection)

        var folder: FolderComponent {
            switch self { case .personal(let origin, _, _): origin.current; case .shared(let read, _): read.folder }
        }
        var depth: Int {
            switch self { case .personal(let origin, _, _): origin.ancestors.count + 1; case .shared(let read, _): read.shown.route.trail.count }
        }
        var generation: UUID {
            switch self { case .personal(_, _, let current): current; case .shared(let read, _): read.generation }
        }
        var grant: Grant {
            switch self { case .personal(_, let live, _), .shared(_, let live): live.grant }
        }
        var sharedDriveID: String? {
            if case .shared(let read, _) = self { return read.drive.id }
            return nil
        }
    }
    private struct DriveSearchFolder: Equatable {
        let id: String
        let name: String
        let versions: [String]
    }
    private struct DriveVersionRead {
        enum Source {
            case personal(FileReadSelection)
            case shared(SharedDriveItemRead, folderVersions: [String])
        }
        let source: Source
        let connection: Connection
        let generation: UUID
    }
    private struct DriveMembership: Decodable {
        let id: String
        let name: String
        let hidden: Bool?
        let capabilities: Metadata.Capabilities?
        var isVisible: Bool {
            GoogleDriveDesktopPicker.validFileID(id) && !name.isEmpty && name.utf8.count <= 1_024 && hidden != true
        }
    }
    private struct ChildPage: Decodable {
        let nextPageToken: String?
        let incompleteSearch: Bool?
        let files: [Metadata]?
    }
    /// The provider may expose any number of pages. Keep only the recent
    /// cursor trail per active folder; the first page never needs a token.
    private struct FolderCursor: Sendable {
        let number: Int
        let namePrefix: String?
        let starredOnly: Bool
        private let trail: [String]

        init(namePrefix: String? = nil, starredOnly: Bool = false, number: Int = 1, trail: [String] = []) {
            self.namePrefix = namePrefix
            self.starredOnly = starredOnly
            self.number = number
            self.trail = trail
        }

        var token: String? { trail.last }
        var canGoBack: Bool { number == 2 || trail.count > 1 }

        func next(_ token: String) throws -> Self {
            guard number < .max else { throw GoogleDriveFailure.responseLimit }
            return .init(namePrefix: namePrefix, starredOnly: starredOnly, number: number + 1, trail: Array((trail + [token]).suffix(32)))
        }
        func previous() throws -> Self {
            guard canGoBack else { throw GoogleDriveFailure.unsupportedItem }
            return .init(namePrefix: namePrefix, starredOnly: starredOnly, number: number - 1, trail: Array(trail.dropLast()))
        }
        func accepts(_ token: String) -> Bool {
            (1...4_096).contains(token.utf8.count) && token.utf8.allSatisfy({ (33...126).contains($0) }) && !trail.contains(token)
        }
    }
    private var browsers: [UUID: BrowserFolders] = [:]
    private var accountCollections: [UUID: AccountCollectionBrowser] = [:]
    private var sharedDriveBrowsers: [UUID: SharedDriveBrowser] = [:]
    private var hasRoomForBrowser: Bool { browsers.count + accountCollections.count + sharedDriveBrowsers.count < 8 }

    public init() { transport = .init() }
    init(transport: GoogleDriveHTTPTransport) { self.transport = transport }
    #if DEBUG
    @_spi(Qualification)
    public init(generatedTransport: @escaping @Sendable (URLRequest, Int) async throws -> Data) {
        transport = .init(send: generatedTransport)
    }
    #endif

    public func addSelectedFile(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                                clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil)
        async throws -> [GoogleDriveSelectedItem] {
        guard picker.selection == .file, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        var admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let description = try await metadata(callback.fileID, grant: admitted.grant)
        try check(generation: current)
        guard !description.isFolder else { throw GoogleDriveFailure.unsupportedItem }
        var items = admitted.items
        if let index = items.firstIndex(where: { $0.id == description.id }) {
            items[index] = description.item
        } else {
            guard items.count < Self.maximumSelectedItems else { throw GoogleDriveFailure.responseLimit }
            items.append(description.item)
        }
        admitted.items = items
        connection = admitted
        folder = nil
        return items
    }

    public func selectFolder(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                             clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil) async throws -> GoogleDriveFolderPage {
        guard picker.selection == .folder, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let observed: FolderListing
        do {
            observed = try await observeFolderPage(callback.fileID, ancestors: [], cursor: .init(),
                connection: admitted, generation: current)
        } catch GoogleDriveFailure.serviceUnavailable {
            throw GoogleDriveFailure.folderListingUnavailable
        } catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.folderListingUnavailable
        }
        try check(generation: current)
        connection = admitted
        folder = observed
        return observed.page
    }

    /// The account route starts with Google's documented My Drive alias. It
    /// resolves that alias once, then issues the same checked folder handles.
    public func connectAccount(_ consent: GoogleDriveAccountConsent, callback: GoogleDriveAccountConsent.Callback,
                               clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                               matching identity: GoogleDriveReconnectIdentity? = nil,
                               nickname: String? = nil) async throws -> GoogleDriveFolderPage {
        guard connection == nil, pending == nil, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        guard consent.installedCallbackScheme == nil || clientSecret == nil else { throw GoogleDriveFailure.invalidConfiguration }
        guard callback.state == consent.attempt.state else { throw GoogleDriveFailure.invalidCallback }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        var grant = try await exchange(consent.attempt, code: callback.code, access: .account, clientSecret: clientSecret)
        if consent.mode == .sessionOnly {
            grant.refreshToken = nil
            grant.refreshExpires = nil
        }
        return try await establishAccount(grant, clientID: consent.attempt.clientID, signIn: .init(clientSecret: clientSecret),
                                          expected: nil, matching: identity, nickname: nickname, generation: current)
    }

    /// Called after the user chooses to keep the signed-in account on this Mac.
    @discardableResult
    public func rememberAccount(in vault: GoogleDriveAccountVault, defaultNickname: String? = nil,
                                updating shortcut: GoogleDriveAccountVault.SavedShortcut? = nil)
        async throws -> GoogleDriveAccountVault.SavedShortcut {
        guard let connection, connection.grant.access == .account, let refreshToken = connection.grant.refreshToken,
              pending == nil, renewal == nil, browsers.isEmpty, accountCollections.isEmpty else { throw GoogleDriveFailure.accountCredentialUnavailable }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        let record = try GoogleDriveRememberedAccount(account: connection.account, refreshToken: refreshToken,
            expires: connection.grant.refreshExpires, nickname: connection.accountNickname ?? defaultNickname)
        try check(generation: current)
        let remembered = try await vault.remember(record, for: connection.clientID, updating: shortcut)
        try check(generation: current)
        self.connection?.signIn?.vault = vault
        self.connection?.signIn?.shortcutID = remembered.id
        return remembered
    }

    /// Resume the exact stored account after an explicit Connect request. A
    /// missing record can use ordinary consent; denied or changed records fail.
    public func resumeAccount(clientID: String, clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                              from vault: GoogleDriveAccountVault,
                              matching identity: GoogleDriveReconnectIdentity? = nil,
                              nickname: String? = nil,
                              shortcut: GoogleDriveAccountVault.SavedShortcut? = nil) async throws -> GoogleDriveFolderPage? {
        guard connection == nil, pending == nil, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        guard let stored = try await vault.rememberedSignIn(for: clientID, matching: shortcut) else { return nil }
        let saved = stored.account
        try check(generation: current)
        if let identity, identity.binding != Connection.binding(clientID: clientID, account: saved.account, access: .account) {
            throw GoogleDriveFailure.accountChanged
        }
        let grant = try await refreshAccountGrant(saved, clientID: clientID, clientSecret: clientSecret)
        return try await establishAccount(grant, clientID: clientID,
                                          signIn: .init(clientSecret: clientSecret, vault: vault, shortcutID: stored.shortcut.id),
                                          expected: saved, matching: identity, nickname: nickname, generation: current)
    }

    /// Resolve the one explicitly selected saved identity before reauthorizing
    /// it. This does not return its credential or make a provider request.
    public func savedAccountIdentity(_ shortcut: GoogleDriveAccountVault.SavedShortcut, clientID: String,
                                     in vault: GoogleDriveAccountVault) async throws -> GoogleDriveReconnectIdentity {
        guard let stored = try await vault.rememberedAccount(for: clientID, matching: shortcut) else {
            throw GoogleDriveFailure.accountCredentialUnavailable
        }
        return .init(binding: Connection.binding(clientID: clientID, account: stored.account, access: .account))
    }

    /// Reuses an active account only if the selected local shortcut still
    /// identifies that account. The check does not send a provider request.
    public func matchesSavedAccount(_ shortcut: GoogleDriveAccountVault.SavedShortcut, in vault: GoogleDriveAccountVault) async throws -> Bool {
        guard let connection, connection.grant.access == .account else { return false }
        let current = generation
        let saved = try await vault.rememberedAccount(for: connection.clientID, matching: shortcut)
        try check(generation: current)
        return connection.account == saved?.account
    }

    private func establishAccount(_ grant: Grant, clientID: String, signIn: AccountSignIn,
                                  expected saved: GoogleDriveRememberedAccount?, matching identity: GoogleDriveReconnectIdentity?,
                                  nickname: String?, generation current: UUID) async throws -> GoogleDriveFolderPage {
        try check(generation: current)
        let profile = try await accountProfile(grant)
        try check(generation: current)
        guard saved == nil || profile.user.permissionId == saved?.account else { throw GoogleDriveFailure.accountChanged }
        let connectionNickname = ConnectionNickname.normalized(nickname) ?? saved?.nickname
        let admitted = Connection(account: profile.user.permissionId, grant: grant, clientID: clientID, items: [],
            signIn: signIn, accountDisplayName: profile.user.displayLabel, accountStorage: profile.storageQuota?.summary,
            accountNickname: connectionNickname)
        if let identity, identity.binding != admitted.binding { throw GoogleDriveFailure.accountChanged }
        let root = try await metadata("root", grant: grant, for: .listFolder, resolvingAccountRoot: true)
        try check(generation: current)
        guard root.isFolder, root.driveId == nil else { throw GoogleDriveFailure.folderListingUnavailable }
        let observed = try await observeFolderPage(root.id, ancestors: [], cursor: .init(), connection: admitted, generation: current)
        try check(generation: current)
        if let saved {
            try await persistRememberedAccount(saved, grant: grant, nickname: connectionNickname, clientID: clientID, signIn: signIn)
            try check(generation: current)
        }
        connection = admitted
        folder = observed
        return observed.page
    }

    private func refreshAccountGrant(_ saved: GoogleDriveRememberedAccount, clientID: String,
                                     clientSecret: GoogleDriveDesktopPicker.ClientSecret?) async throws -> Grant {
        guard saved.expires.map({ $0 > Date() }) ?? true else { throw GoogleDriveFailure.accountNeedsSignIn }
        do {
            return try await requestGrant(parameters: [.init(name: "grant_type", value: "refresh_token"),
                .init(name: "refresh_token", value: saved.refreshToken), .init(name: "client_id", value: clientID)],
                access: .account, clientSecret: clientSecret, retainingRefresh: saved)
        } catch GoogleDriveFailure.authorizationCodeRejected { throw GoogleDriveFailure.accountNeedsSignIn }
    }

    private func persistRememberedAccount(_ saved: GoogleDriveRememberedAccount, grant: Grant, nickname: String?,
                                          clientID: String, signIn: AccountSignIn) async throws {
        guard let vault = signIn.vault, let id = signIn.shortcutID, let token = grant.refreshToken,
              token != saved.refreshToken || grant.refreshExpires != saved.expires || nickname != saved.nickname else { return }
        let updated = try GoogleDriveRememberedAccount(account: saved.account, refreshToken: token, expires: grant.refreshExpires,
            nickname: nickname)
        try await vault.replace(saved, with: updated, for: clientID, id: id)
    }

    /// Renew only at an admitted request's entry. An in-flight action keeps
    /// its captured grant and handles uncertainty without replaying requests.
    private func prepareConnection(_ captured: Connection, generation current: UUID) async throws -> Connection {
        let active = try requireConnection(captured.binding, generation: current)
        guard let signIn = active.signIn, active.grant.expires <= .now + .seconds(20) else { return active }
        guard let token = active.grant.refreshToken else {
            if active.grant.isCurrent { return active }
            throw GoogleDriveFailure.accountNeedsSignIn
        }
        let submitted: AccountRenewal
        if let renewal { submitted = renewal }
        else {
            let saved = try GoogleDriveRememberedAccount(account: active.account, refreshToken: token,
                expires: active.grant.refreshExpires, nickname: active.accountNickname)
            submitted = .init(id: UUID(), task: Task { [self] in
                let grant = try await refreshAccountGrant(saved, clientID: active.clientID, clientSecret: signIn.clientSecret)
                try check(generation: current)
                let returned = try await accountProfile(grant)
                try check(generation: current)
                guard returned.user.permissionId == saved.account else { throw GoogleDriveFailure.accountChanged }
                try await persistRememberedAccount(saved, grant: grant, nickname: saved.nickname, clientID: active.clientID, signIn: signIn)
                var checked = try requireConnection(active.binding, generation: current)
                checked.grant = grant
                checked.accountDisplayName = returned.user.displayLabel
                checked.accountStorage = returned.storageQuota?.summary
                connection = checked
            })
            renewal = submitted
        }
        defer { if renewal?.id == submitted.id { renewal = nil } }
        try await submitted.task.value
        return try requireConnection(captured.binding, generation: current)
    }

    private func requireConnection(_ binding: Data, generation current: UUID) throws -> Connection {
        try check(generation: current)
        guard let connection, connection.binding == binding else { throw GoogleDriveFailure.accountChanged }
        return connection
    }

    public func checkAccountStorage(in page: GoogleDriveFolderPage) async throws -> GoogleDriveStorageSummary? {
        guard page.canCheckAccountStorage, let location = page.browserPath.last,
              let captured = connection, captured.grant.access == .account else { throw GoogleDriveFailure.changed }
        let current = generation
        func requireDisplayedPage() throws {
            let active = try requireConnection(captured.binding, generation: current)
            guard let browser = browsers[location.browserID], browser.accountBinding == active.binding, browser.pending == nil,
                  let displayed = browser.displayed, displayed.page.id == page.id, displayed.current.browserLocation == location,
                  displayed.page.canCheckAccountStorage else { throw GoogleDriveFailure.changed }
        }
        try requireDisplayedPage()
        let active = try await prepareConnection(captured, generation: current)
        try requireDisplayedPage()
        let profile = try await accountProfile(active.grant, storageOnly: true)
        try requireDisplayedPage()
        guard profile.user.permissionId == active.account else { throw GoogleDriveFailure.accountChanged }
        return profile.storageQuota?.summary
    }

    public func navigate(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser { return try await navigateSharedDrive(from: page, to: destination) }
        if page.isAccountCollection { return try await navigateAccountCollection(from: page, to: destination) }
        guard let folder = listing(for: page), let captured = connection else { throw GoogleDriveFailure.changed }
        let folderID: String, ancestors: [FolderComponent]
        let cursor: FolderCursor
        switch destination {
        case .parent:
            guard let parent = folder.ancestors.last else { throw GoogleDriveFailure.unsupportedItem }
            folderID = parent.id; ancestors = Array(folder.ancestors.dropLast()); cursor = .init()
        case .child(let id):
            let child = try selectedChildFolder(id, in: folder)
            folderID = child.id; ancestors = folder.ancestors + [folder.current]; cursor = .init()
        case .currentPage:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = folder.cursor
        case .firstPage:
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: folder.cursor.namePrefix, starredOnly: folder.cursor.starredOnly)
        case .previousPage:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = try folder.cursor.previous()
        case .nextPage:
            guard folder.page.hasNextPage, let next = folder.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = try folder.cursor.next(next)
        case .namePrefix(let name):
            guard Self.validNamePrefix(name) else { throw GoogleDriveFailure.unsupportedItem }
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: name, starredOnly: folder.cursor.starredOnly)
        case .clearNameSearch:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = .init(starredOnly: folder.cursor.starredOnly)
        case .starredOnly(let starred):
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: folder.cursor.namePrefix, starredOnly: starred)
        }
        if let origin = folder.current.browserLocation {
            guard let browser = browsers[origin.browserID], browser.accountBinding == captured.binding else {
                throw GoogleDriveFailure.changed
            }
            let path = FolderPath(id: folderID, ancestors: ancestors)
            let target = try browserLocation(of: path, in: origin.browserID, under: browser, namedFrom: folder)
            return try await readBrowserFolder(target, path: path, cursor: cursor, browser: browser,
                                               connection: captured, generation: generation)
        }
        guard pending == nil else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try checkFolderSelection(folder, generation: current)
        let observed = try await observeFolderPage(folderID, ancestors: ancestors, cursor: cursor,
                                                   connection: connection, generation: current)
        try check(generation: current)
        self.folder = observed
        return observed.page
    }

    /// Starts a separate tab at the exact authorized folder shown in the Picker.
    /// Its first metadata load and later visits use the same provider checks.
    public func beginBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let folder, folder.page.id == page.id, page.browserPath.isEmpty,
              let connection, connection.grant.isCurrent || connection.signIn != nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let root = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: folder.current.name)
        browsers[root.browserID] = .init(accountBinding: connection.binding, selectedParent: folder.ancestors.last?.id,
                                        paths: [root.id: .init(id: folder.current.id, ancestors: [])])
        return root
    }

    /// Open the exact selected folder with independent paging and navigation.
    /// Recreate its checked ancestor locations for the new browser ID so Up
    /// still leads to the original folder and cannot cross the granted root.
    public func openChildInSeparateBrowser(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser { return try await openSharedDriveChildInSeparateBrowser(id: id, from: page) }
        guard pending == nil, let connection, let shown = listing(for: page),
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.accountBinding == connection.binding, browser.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let child = try selectedChildFolder(id, in: shown)
        let current = generation
        return try await openFolderInSeparateBrowser(.init(id: child.id, name: child.name), after: shown.ancestors + [shown.current],
            from: shown, selectedParent: browser.selectedParent, connection: connection, generation: current)
    }

    public func openCurrentFolderInNewTab(from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, page.canOpenCurrentFolderInNewTab,
              let captured = connection, captured.grant.access == .account,
              let shown = listing(for: page), let location = shown.current.browserLocation,
              let browser = browsers[location.browserID], browser.accountBinding == captured.binding,
              browser.selectedParent == nil, browser.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        try checkFolderSelection(shown, generation: current)
        return try await openFolderInSeparateBrowser(shown.current, after: shown.ancestors, from: shown,
            selectedParent: nil, connection: connection, generation: current, recheckingSelection: {
                _ = try await self.validateBrowserRoute(shown, connection: connection, generation: current)
            })
    }

    /// Follow a listed folder shortcut through the authenticated My Drive root.
    /// The target needs an ordinary account route under that root.
    public func openFolderShortcut(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, page.showsAccountDrive, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard let expected = selected.item.shortcutTarget, expected.isFolder, let shown = selected.folder,
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.selectedParent == nil else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let root = shown.ancestors.first ?? shown.current

        try await requireShortcut(expected, selected: selected, connection: connection, generation: current)
        let route = try await myDriveFolderTrail(from: expected.targetID, to: root.id, selection: selected,
            connection: connection, generation: current, invalidRoute: .shortcutTargetUnavailable)
        guard let target = route.last, route.first?.name.utf8.elementsEqual(root.name.utf8) == true else {
            throw GoogleDriveFailure.shortcutTargetUnavailable
        }
        return try await openFolderInSeparateBrowser(target, after: Array(route.dropLast()), from: shown,
            selectedParent: nil, connection: connection, generation: current) {
                try await self.requireShortcut(expected, selected: selected, connection: connection, generation: current)
            }
    }

    /// Reveal a checked file shortcut in its ordinary My Drive folder.
    public func showFileShortcutTarget(id: String, from page: GoogleDriveFolderPage)
        async throws -> (page: GoogleDriveFolderPage, itemID: String) {
        guard pending == nil, page.showsAccountDrive, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard let shortcut = selected.item.shortcutTarget, !shortcut.isFolder, let shown = selected.folder,
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.selectedParent == nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await requireShortcut(shortcut, selected: selected, connection: live, generation: current)
        func observeTarget() async throws -> Metadata {
            let file = try await metadata(shortcut.targetID, grant: live.grant, for: .shortcutFile)
            try checkReadSelection(selected, generation: current)
            guard file.ownedByMe == true, file.driveId == nil, file.mimeType == shortcut.mimeType,
                  !file.isFolder, file.sharedDriveVersion != nil,
                  Self.validNamePrefix(file.name) else { throw GoogleDriveFailure.shortcutTargetUnavailable }
            return file
        }
        let target = try await observeTarget()
        guard let parents = target.parents, parents.count == 1, let parent = parents.first, parent != target.id,
              GoogleDriveDesktopPicker.validFileID(parent) else { throw GoogleDriveFailure.shortcutTargetUnavailable }
        let originRoot = shown.ancestors.first ?? shown.current
        let route = try await myDriveFolderTrail(from: parent, to: originRoot.id, selection: selected,
            connection: live, generation: current, invalidRoute: .shortcutTargetUnavailable)
        guard let destination = route.last, route.first?.name.utf8.elementsEqual(originRoot.name.utf8) == true else {
            throw GoogleDriveFailure.shortcutTargetUnavailable
        }
        func requireTarget() async throws {
            let fresh = try await observeTarget()
            guard fresh.name.utf8.elementsEqual(target.name.utf8), fresh.parents == parents,
                  fresh.sharedDriveVersion == target.sharedDriveVersion else { throw GoogleDriveFailure.changed }
        }
        let opened = try await openFolderInSeparateBrowser(destination, after: Array(route.dropLast()), from: shown,
            selectedParent: nil, connection: live, generation: current, cursor: .init(namePrefix: target.name)) {
                try await self.requireShortcut(shortcut, selected: selected, connection: live, generation: current)
                try await requireTarget()
            }
        do {
            try await requireTarget()
            guard opened.items.contains(where: { $0.id == target.id && !$0.isFolder && $0.name.utf8.elementsEqual(target.name.utf8) })
            else { throw GoogleDriveFailure.shortcutTargetUnavailable }
            return (opened, target.id)
        } catch {
            if let location = opened.browserPath.last { closeBrowser(location.browserID) }
            throw error
        }
    }

    private func requireShortcut(_ expected: DriveShortcutTarget, selected: FileReadSelection,
        connection: Connection, generation: UUID) async throws {
        _ = try await validateBrowserRoute(selected.folder, connection: connection, generation: generation)
        let fresh = try await observeReadItem(selected, grant: connection.grant, for: .shortcutTarget, generation: generation)
        guard fresh.name.utf8.elementsEqual(selected.item.name.utf8), fresh.shortcutTarget == expected else {
            throw GoogleDriveFailure.changed
        }
    }

    /// Open the original parent as a separate folder without making the
    /// collection itself into a file-operation source.
    public func openCollectionItemInMyDrive(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.changed
        }
        let selected = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard page.allowsShowingInMyDrive(selected.item) else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let item = try await observeReadItem(selected, grant: connection.grant, for: .myDriveLocation, generation: current)
        guard item.ownedByMe == true, item.driveId == nil, let parents = item.parents, parents.count == 1,
              let parent = parents.first, GoogleDriveDesktopPicker.validFileID(parent) else {
            throw GoogleDriveFailure.collectionLocationUnavailable
        }
        let root = try await metadata("root", grant: connection.grant, for: .listFolder, resolvingAccountRoot: true)
        try checkReadSelection(selected, generation: current)
        guard root.isFolder, root.driveId == nil else { throw GoogleDriveFailure.collectionLocationUnavailable }
        let route = try await myDriveFolderTrail(from: parent, to: root.id, selection: selected,
            connection: connection, generation: current, invalidRoute: .collectionLocationUnavailable)
        guard let folder = route.last, route.first?.name.utf8.elementsEqual(root.name.utf8) == true else {
            throw GoogleDriveFailure.changed
        }
        let opened = try await openFolderInSeparateBrowser(folder, after: Array(route.dropLast()), from: nil,
            selectedParent: nil, connection: connection, generation: current, cursor: .init(namePrefix: item.name),
            recheckingSelection: {
                let fresh = try await self.observeReadItem(selected, grant: connection.grant, for: .myDriveLocation, generation: current)
                guard fresh.ownedByMe == true, fresh.driveId == nil, fresh.parents == parents else { throw GoogleDriveFailure.changed }
            })
        do {
            try checkReadSelection(selected, generation: current)
            guard opened.items.contains(where: {
                $0.id == id && $0.name.utf8.elementsEqual(item.name.utf8) && $0.isFolder == item.isFolder
            }) else { throw GoogleDriveFailure.collectionLocationUnavailable }
            return opened
        } catch {
            if let location = opened.browserPath.last { closeBrowser(location.browserID) }
            throw error
        }
    }

    private func myDriveFolderTrail(from target: String, to root: String, selection: FileReadSelection,
        connection: Connection, generation current: UUID, invalidRoute: GoogleDriveFailure) async throws -> [FolderComponent] {
        var trail: [FolderComponent] = [], visited = Set<String>()
        var id = target
        while trail.count < Self.maximumFolderDepth {
            guard visited.insert(id).inserted else { throw invalidRoute }
            let folder = try await metadata(id, grant: connection.grant, for: .shortcutFolder)
            try checkReadSelection(selection, generation: current)
            guard folder.isFolder, folder.driveId == nil else { throw invalidRoute }
            trail.append(.init(id: folder.id, name: folder.name))
            if id == root { return Array(trail.reversed()) }
            guard let parents = folder.parents, parents.count == 1, let parent = parents.first,
                  GoogleDriveDesktopPicker.validFileID(parent) else { throw invalidRoute }
            id = parent
        }
        throw GoogleDriveFailure.responseLimit
    }

    private func openFolderInSeparateBrowser(_ child: FolderComponent, after originalTrail: [FolderComponent],
        from source: FolderListing?, selectedParent: String?, connection: Connection, generation current: UUID,
        cursor: FolderCursor = .init(), recheckingSelection: (() async throws -> Void)? = nil) async throws -> GoogleDriveFolderPage {
        try check(generation: current)
        guard source != nil || recheckingSelection != nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let browserID = UUID()
        var trail: [FolderComponent] = []
        var paths: [UUID: FolderPath] = [:]
        for component in originalTrail {
            let location = GoogleDriveFolderLocation(browserID: browserID, id: UUID(), name: component.name)
            paths[location.id] = .init(id: component.id, ancestors: trail)
            trail.append(.init(id: component.id, name: component.name, browserLocation: location))
        }
        let location = GoogleDriveFolderLocation(browserID: browserID, id: UUID(), name: child.name)
        let path = FolderPath(id: child.id, ancestors: trail)
        paths[location.id] = path
        let opened = BrowserFolders(accountBinding: connection.binding, selectedParent: selectedParent, paths: paths)
        browsers[browserID] = opened
        do {
            let observed = try await readBrowserFolder(location, path: path, cursor: cursor, browser: opened,
                connection: connection, generation: current, recheckingSelection: recheckingSelection)
            try checkFolderSelection(source, generation: current)
            let originalNames = originalTrail.map(\.name) + [child.name]
            guard observed.path.map({ Data($0.utf8) }) == originalNames.map({ Data($0.utf8) }) else { throw GoogleDriveFailure.changed }
            return observed
        } catch {
            closeBrowser(browserID)
            throw error
        }
    }

    private func selectedChildFolder(_ id: String, in folder: FolderListing) throws -> GoogleDriveSelectedItem {
        guard folder.page.canOpenChild, id != folder.current.id, !folder.ancestors.contains(where: { $0.id == id }),
              let child = folder.page.items.first(where: { $0.id == id && $0.isFolder }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return child
    }

    public func browse(_ location: GoogleDriveFolderLocation) async throws -> GoogleDriveFolderPage {
        if let collection = accountCollections[location.browserID], collection.location == location {
            return try await readAccountCollection(collection, cursor: .init())
        }
        if let sharedDrive = sharedDriveBrowsers[location.browserID], let route = sharedDrive.routes[location.id] {
            return try await readSharedDrive(route, cursor: .init())
        }
        guard let browser = browsers[location.browserID], let path = browser.paths[location.id], let connection,
              connection.binding == browser.accountBinding else { throw GoogleDriveFailure.changed }
        return try await readBrowserFolder(location, path: path, cursor: .init(), browser: browser,
                                           connection: connection, generation: generation)
    }

    public func closeBrowser(_ browserID: UUID) {
        browsers.removeValue(forKey: browserID)
        accountCollections.removeValue(forKey: browserID)
        sharedDriveBrowsers.removeValue(forKey: browserID)
    }

    /// Shared with Me is an account collection and has no writable folder
    /// identity. A Picker grant cannot start this view.
    public func beginSharedBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.sharedWithMe, from: page)
    }

    public func beginStarredBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.starred, from: page)
    }

    public func beginRecentBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.recent, from: page)
    }

    public func beginTrashBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.trash, from: page)
    }

    public func inspectSharedDriveTrash(in page: GoogleDriveFolderPage) async throws -> GoogleDriveSharedTrashReport {
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        guard read.shown.page.namePrefix == nil, !read.shown.page.starredOnly else { throw GoogleDriveFailure.unsupportedItem }
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let trail = read.shown.route.trail
        let isRoot = read.folder.id == read.drive.id
        let filter = isRoot ? "trashed = true" : "'\(read.folder.id)' in parents and trashed = true"
        func requireAttempt() throws { try requireSharedDriveRead(read) }
        try requireAttempt()
        let parent = try await inspectSharedDrive(trail, grant: live.grant, requireAttempt: requireAttempt)

        let fields = "id,name,mimeType,size,driveId,trashed,explicitlyTrashed,trashedTime,parents,version,headRevisionId,capabilities(canUntrash)"
        var cursor = FolderCursor(), complete = true
        var items: [GoogleDriveSharedTrashReport.Item] = []
        var observed = Set<String>()
        for _ in 0..<3 {
            try requireAttempt()
            let listing = try await listFiles(matching: filter, fields: fields, token: cursor.token,
                grant: live.grant, sharedDriveID: read.drive.id)
            try requireAttempt()
            guard let listed = listing.files else { throw GoogleDriveFailure.changed }
            if listing.incompleteSearch == true { complete = false }
            for item in listed {
                guard item.trashed, item.driveId == read.drive.id, item.id != read.drive.id, item.id != read.folder.id,
                      isRoot || item.isChild(of: read.folder.id, inSharedDrive: read.drive.id),
                      GoogleDriveDesktopPicker.validFileID(item.id), !item.name.isEmpty, item.name.utf8.count <= 1_024 else {
                    complete = false
                    continue
                }
                guard observed.insert(item.id).inserted else { throw GoogleDriveFailure.changed }
                let restore = parent.canAddChildren ? item.sharedTrashRevision(in: read.drive.id, parent: read.folder.id).map {
                    GoogleDriveSharedTrashReport.RestoreWitness(file: $0, drive: read.drive.id, parent: read.folder.id,
                        page: page.id, session: read.generation)
                } : nil
                items.append(.init(name: item.name, isFolder: item.isFolder, byteCount: item.byteCount.map(Int64.init),
                    trashedAt: GoogleDriveTimestamp.parse(item.trashedTime), explicitlyTrashed: item.explicitlyTrashed, restore: restore))
            }
            guard let next = listing.nextPageToken else { break }
            guard cursor.accepts(next) else { throw GoogleDriveFailure.changed }
            if cursor.number == 3 { complete = false }
            cursor = try cursor.next(next)
        }
        let confirmed = try await inspectSharedDrive(trail, grant: live.grant, requireAttempt: requireAttempt)
        guard confirmed.folderVersions == parent.folderVersions, confirmed.canAddChildren == parent.canAddChildren
        else { throw GoogleDriveFailure.changed }
        try requireAttempt()
        return .init(driveName: read.drive.name, folderName: isRoot ? nil : read.folder.name, items: items, isIncomplete: !complete)
    }

    private func beginAccountCollection(_ collection: GoogleDriveAccountCollection, from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let connection, connection.grant.access == .account,
              let shown = listing(for: page), let origin = shown.current.browserLocation,
              let browser = browsers[origin.browserID], browser.accountBinding == connection.binding,
              browser.pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let root = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: collection.title)
        accountCollections[root.browserID] = .init(location: root, accountBinding: connection.binding, collection: collection)
        return root
    }

    /// Register the account's Shared Drives catalog. Its pages never become ordinary file admissions.
    public func beginSharedDrivesBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let connection, connection.grant.access == .account,
              let listing = listing(for: page), let source = listing.current.browserLocation,
              let native = browsers[source.browserID], native.accountBinding == connection.binding,
              native.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let catalog = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: "Shared Drives")
        sharedDriveBrowsers[catalog.browserID] = .init(catalog: catalog, accountBinding: connection.binding,
            routes: [catalog.id: .init(location: catalog, trail: [])])
        return catalog
    }

    private func openSharedDriveChildInSeparateBrowser(id: String, from page: GoogleDriveFolderPage) async throws
        -> GoogleDriveFolderPage {
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              let origin = page.browserPath.last, let browser = sharedDriveBrowsers[origin.browserID],
              browser.accountBinding == captured.binding, browser.pending == nil,
              let shown = browser.displayed, shown.page.id == page.id, shown.route.location == origin else {
            throw GoogleDriveFailure.changed
        }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let child = try selectedSharedDriveFolder(id, in: shown)
        if shown.page.starredOnly {
            _ = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "capabilities(canListChildren)")
            guard hasRoomForBrowser, sharedDriveBrowsers[origin.browserID]?.displayed?.page.id == page.id else {
                throw GoogleDriveFailure.changed
            }
        }
        let current = generation
        let catalog = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: browser.catalog.name)
        var route = SharedDriveRoute(location: catalog, trail: [])
        var routes = [catalog.id: route]
        for var component in shown.route.trail + [.init(id: child.id, name: child.name)] {
            let location = GoogleDriveFolderLocation(browserID: catalog.browserID, id: UUID(), name: component.name)
            component.browserLocation = location
            route = .init(location: location, trail: route.trail + [component])
            routes[location.id] = route
        }
        sharedDriveBrowsers[catalog.browserID] = .init(catalog: catalog, accountBinding: captured.binding, routes: routes)
        do {
            let opened = try await readSharedDrive(route, cursor: .init())
            _ = try requireConnection(captured.binding, generation: current)
            guard let original = sharedDriveBrowsers[origin.browserID], original.displayed?.page.id == page.id,
                  original.pending == nil else { throw GoogleDriveFailure.changed }
            return opened
        } catch {
            closeBrowser(catalog.browserID)
            throw error
        }
    }

    private func selectedSharedDriveFolder(_ id: String, in shown: SharedDrivePage) throws -> GoogleDriveSelectedItem {
        guard let item = shown.page.items.first(where: { $0.id == id }), shown.page.allowsOpeningFolder(item),
              !shown.route.trail.contains(where: { $0.id == id }) else { throw GoogleDriveFailure.unsupportedItem }
        return item
    }

    private func navigateSharedDrive(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination)
        async throws -> GoogleDriveFolderPage {
        guard let location = page.browserPath.last, let browser = sharedDriveBrowsers[location.browserID],
              let shown = browser.displayed, shown.page.id == page.id else { throw GoogleDriveFailure.changed }
        switch destination {
        case .parent:
            guard page.canGoUp, let parent = page.browserPath.dropLast().last,
                  let route = browser.routes[parent.id] else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(route, cursor: .init())
        case .child(let id):
            let item = try selectedSharedDriveFolder(id, in: shown)
            if shown.page.starredOnly {
                _ = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "capabilities(canListChildren)")
                guard sharedDriveBrowsers[location.browserID]?.displayed?.page.id == page.id else {
                    throw GoogleDriveFailure.changed
                }
            }
            let ids = shown.route.trail.map(\.id) + [id]
            let existing = browser.routes.values.first { $0.trail.map(\.id) == ids }
            guard existing != nil || browser.routes.count < 128 else { throw GoogleDriveFailure.responseLimit }
            let child = GoogleDriveFolderLocation(browserID: location.browserID, id: existing?.location.id ?? UUID(), name: item.name)
            let trail = shown.route.trail + [.init(id: id, name: item.name, browserLocation: child)]
            return try await readSharedDrive(.init(location: child, trail: trail), cursor: .init())
        case .firstPage:
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: shown.cursor.namePrefix, starredOnly: shown.cursor.starredOnly))
        case .currentPage: return try await readSharedDrive(shown.route, cursor: shown.cursor)
        case .previousPage: return try await readSharedDrive(shown.route, cursor: shown.cursor.previous())
        case .nextPage:
            guard let next = shown.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: shown.cursor.next(next))
        case .namePrefix(let name):
            guard !shown.route.trail.isEmpty, Self.validNamePrefix(name) else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: name, starredOnly: shown.cursor.starredOnly))
        case .clearNameSearch:
            guard shown.cursor.namePrefix != nil else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(starredOnly: shown.cursor.starredOnly))
        case .starredOnly(let starred):
            guard !shown.route.trail.isEmpty else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: shown.cursor.namePrefix, starredOnly: starred))
        }
    }

    private func readSharedDrive(_ route: SharedDriveRoute, cursor: FolderCursor, registering: [UUID: SharedDriveRoute] = [:],
                                 revealing match: GoogleDriveFolderNameMatch? = nil) async throws -> GoogleDriveFolderPage {
        let browserID = route.location.browserID
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              let browser = sharedDriveBrowsers[browserID], browser.accountBinding == captured.binding,
              browser.pending == nil else { throw GoogleDriveFailure.changed }
        if let match, browser.displayed?.page.id != match.page || match.connection != generation { throw GoogleDriveFailure.changed }
        guard Set(browser.routes.keys).union(registering.keys).count <= 128 else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        sharedDriveBrowsers[browserID]?.pending = attempt
        defer {
            if sharedDriveBrowsers[browserID]?.pending == attempt { sharedDriveBrowsers[browserID]?.pending = nil }
        }
        func requireAttempt() throws {
            _ = try requireConnection(captured.binding, generation: current)
            guard sharedDriveBrowsers[browserID]?.pending == attempt else { throw CancellationError() }
        }
        let live = try await prepareConnection(captured, generation: current)
        try requireAttempt()
        let result: (items: [GoogleDriveSelectedItem], next: String?, incomplete: Bool)
        var records: [Metadata] = []
        var canCreateFolder = false
        var canUploadFile = false
        if let drive = route.trail.first, let folder = route.trail.last {
            let before = try await inspectSharedDrive(route.trail, grant: live.grant, requireAttempt: requireAttempt)
            let constraints = [cursor.namePrefix.map(Self.namePredicate), cursor.starredOnly ? "starred = true" : nil].compactMap { $0 }
            let fields = Self.sharedDriveFileFields + (cursor.starredOnly ? ",starred" : "")
            let response = try await listChildren(of: folder.id, constraints: constraints, fields: fields,
                token: cursor.token, grant: live.grant, sharedDriveID: drive.id)
            try requireAttempt()
            let after = try await inspectSharedDrive(route.trail, grant: live.grant, requireAttempt: requireAttempt)
            guard before.folderVersions == after.folderVersions else { throw GoogleDriveFailure.changed }
            let isUnfiltered = cursor.namePrefix == nil && !cursor.starredOnly
            let canWriteInFolder = isUnfiltered && before.canAddChildren && after.canAddChildren
            canCreateFolder = canWriteInFolder && route.trail.count < Self.maximumFolderDepth
            canUploadFile = canWriteInFolder && before.canDownload && after.canDownload
            let trail = Set(route.trail.map(\.id))
            let received = response.files ?? []
            records = received.filter { item in
                item.isVisible(to: .account) && item.isChild(of: folder.id, inSharedDrive: drive.id) && !trail.contains(item.id)
                    && (cursor.namePrefix.map { Self.name(item.name, startsWith: $0) } ?? true)
                    && (!cursor.starredOnly || item.starred == true)
            }
            let items = records.map { file in
                var item = file.sharedDriveListingItem(includingContent: true)
                if isUnfiltered {
                    item.renameWitness = file.renameObservation(inSharedDrive: drive.id, requiringPermission: true)
                    item.canCopyWithinSharedDrive = before.canDownload && after.canDownload
                        && file.canDuplicateFile && file.storedRevision(inSharedDrive: drive.id) != nil
                    item.canDuplicateWithinSharedDrive = canUploadFile && item.canCopyWithinSharedDrive
                }
                return item
            }
            result = (items, response.nextPageToken,
                      response.incompleteSearch == true || records.count != received.count)
        } else {
            result = try await readSharedDriveCatalog(cursor: cursor, grant: live.grant)
        }
        try requireAttempt()
        guard Set(result.items.map(\.id)).count == result.items.count,
              result.next.map(cursor.accepts) ?? true else { throw GoogleDriveFailure.changed }
        if let match {
            guard records.contains(where: { $0.id == match.id && $0.name.utf8.elementsEqual(match.name.utf8)
                && $0.isFolder == match.isFolder }) else { throw GoogleDriveFailure.changed }
        }
        let next = cursor.number < Int.max ? result.next : nil
        var page = GoogleDriveFolderPage(id: UUID(), path: [browser.catalog.name] + route.trail.map(\.name), items: result.items,
            number: cursor.number, canGoUp: !route.trail.isEmpty, canOpenChild: route.trail.count < Self.maximumFolderDepth,
            canAddChildren: false, canGoToPreviousPage: cursor.canGoBack, hasNextPage: next != nil,
            isIncomplete: result.incomplete || result.next != next)
        page.browserPath = [browser.catalog] + route.trail.compactMap(\.browserLocation)
        page.showsAccountDrive = true
        page.isSharedDriveBrowser = true
        page.sharedDriveID = route.trail.first?.id
        page.reconnectIdentity = .init(binding: live.binding)
        page.canCreateSharedDriveFolder = canCreateFolder
        page.canUploadFileToSharedDrive = canUploadFile
        page.accountDisplayName = live.accountDisplayName
        page.namePrefix = cursor.namePrefix
        page.starredOnly = cursor.starredOnly
        for (id, relative) in registering { sharedDriveBrowsers[browserID]?.routes[id] = relative }
        sharedDriveBrowsers[browserID]?.routes[route.location.id] = route
        sharedDriveBrowsers[browserID]?.displayed = .init(page: page, route: route,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }), cursor: cursor, nextPageToken: next)
        return page
    }

    private static let sharedDriveFields = "id,name,hidden,capabilities(canListChildren,canAddChildren,canDownload)"
    private static let sharedDriveFileFacts = "id,name,mimeType,trashed,driveId,parents,size,modifiedTime,version"
    private static let itemStorageFields = "quotaBytesUsed,contentRestrictions(readOnly)"
    private static let sharedDriveFileFields = sharedDriveFileFacts
        + ",sha256Checksum,headRevisionId,\(itemStorageFields),capabilities(canListChildren,canDownload,canReadRevisions,canRename,canCopy)"

    private func readSharedDriveCatalog(cursor: FolderCursor, grant: Grant) async throws
        -> (items: [GoogleDriveSelectedItem], next: String?, incomplete: Bool) {
        struct Catalog: Decodable { let drives: [DriveMembership]?; let nextPageToken: String? }
        var query: [URLQueryItem] = [
            .init(name: "q", value: "hidden = false"), .init(name: "useDomainAdminAccess", value: "false"),
            .init(name: "pageSize", value: String(Self.folderPageSize)),
            .init(name: "fields", value: "nextPageToken,drives(\(Self.sharedDriveFields))")
        ]
        if let token = cursor.token { query.append(.init(name: "pageToken", value: token)) }
        let bytes = try await send(Self.driveURL("/drive/v3/drives", query: query), grant: grant, limit: 64 << 10)
        guard let listing = try? JSONDecoder().decode(Catalog.self, from: bytes),
              (listing.drives?.count ?? 0) <= Self.folderPageSize else { throw GoogleDriveFailure.responseLimit }
        let received = listing.drives ?? []
        let items = received.filter(\.isVisible).map { drive -> GoogleDriveSelectedItem in
            var item = GoogleDriveSelectedItem(id: drive.id, name: drive.name, byteCount: nil, textRepresentation: nil,
                canPreviewImage: false, isFolder: true, downloadableRevision: nil, workspaceExportRevision: nil)
            item.canEnterSharedDriveFolder = drive.capabilities?.canListChildren == true
            return item
        }
        return (items, listing.nextPageToken, items.count != received.count)
    }

    private func observeSharedDrive(_ trail: [FolderComponent], grant: Grant, requireAttempt: () throws -> Void) async throws -> [String] {
        try await inspectSharedDrive(trail, grant: grant, requireAttempt: requireAttempt).folderVersions
    }

    private func inspectSharedDrive(_ trail: [FolderComponent], grant: Grant,
                                    requireAttempt: () throws -> Void) async throws -> SharedDriveObservation {
        guard let root = trail.first, GoogleDriveDesktopPicker.validFileID(root.id) else { throw GoogleDriveFailure.changed }
        let driveURL = Self.driveURL("/drive/v3/drives/" + root.id, query: [
            .init(name: "fields", value: Self.sharedDriveFields), .init(name: "useDomainAdminAccess", value: "false")
        ])
        let driveBytes = try await send(driveURL, grant: grant, limit: 32 << 10)
        try requireAttempt()
        guard let drive = try? JSONDecoder().decode(DriveMembership.self, from: driveBytes), drive.isVisible,
              drive.id == root.id, drive.name.utf8.elementsEqual(root.name.utf8), drive.capabilities?.canListChildren == true else {
            throw GoogleDriveFailure.changed
        }
        var parent = root.id
        var versions: [String] = []
        var canAddChildren = drive.capabilities?.canAddChildren == true
        for expected in trail.dropFirst() {
            guard GoogleDriveDesktopPicker.validFileID(expected.id) else { throw GoogleDriveFailure.changed }
            let url = Self.fileURL(expected.id, query: [.init(name: "supportsAllDrives", value: "true"),
                .init(name: "fields", value: Self.sharedDriveFileFacts + ",capabilities(canListChildren,canAddChildren)")])
            let bytes = try await send(url, grant: grant, limit: 32 << 10)
            try requireAttempt()
            guard let file = try? JSONDecoder().decode(Metadata.self, from: bytes), file.isVisible(to: .account),
                  file.id == expected.id, file.isChild(of: parent, inSharedDrive: drive.id), file.isFolder,
                  file.name.utf8.elementsEqual(expected.name.utf8), file.capabilities?.canListChildren == true,
                  let version = file.sharedDriveVersion else {
                throw GoogleDriveFailure.changed
            }
            parent = file.id
            versions.append(version)
            canAddChildren = file.capabilities?.canAddChildren == true
        }
        return .init(folderVersions: versions, canAddChildren: canAddChildren, canDownload: drive.capabilities?.canDownload == true)
    }

    private func accountCollectionPage(for page: GoogleDriveFolderPage) -> AccountCollectionPage? {
        guard let root = page.browserPath.last, let browser = accountCollections[root.browserID], browser.location == root,
              let displayed = browser.displayed, displayed.page.id == page.id else { return nil }
        return displayed
    }

    private func navigateAccountCollection(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination)
        async throws -> GoogleDriveFolderPage {
        guard let shown = accountCollectionPage(for: page), let root = page.browserPath.last,
              let browser = accountCollections[root.browserID] else { throw GoogleDriveFailure.changed }
        let cursor: FolderCursor
        switch destination {
        case .firstPage: cursor = .init()
        case .currentPage: cursor = shown.cursor
        case .previousPage: cursor = try shown.cursor.previous()
        case .nextPage:
            guard let next = shown.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            cursor = try shown.cursor.next(next)
        default: throw GoogleDriveFailure.unsupportedItem
        }
        return try await readAccountCollection(browser, cursor: cursor)
    }

    private func readAccountCollection(_ browser: AccountCollectionBrowser, cursor: FolderCursor) async throws -> GoogleDriveFolderPage {
        let root = browser.location
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              captured.binding == browser.accountBinding else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try check(generation: current)
        guard accountCollections[root.browserID]?.location == root else { throw GoogleDriveFailure.changed }
        let collection = browser.collection
        let fields = switch collection {
        case .sharedWithMe: MetadataUse.snapshot.fields + ",ownedByMe,driveId,sharedWithMeTime"
        case .starred: MetadataUse.snapshot.fields + ",driveId,starred"
        case .recent: MetadataUse.snapshot.fields + ",driveId,viewedByMeTime"
        case .trash: Self.trashItemFields
        }
        let orderBy = switch collection {
        case .recent: "viewedByMeTime desc,name_natural"
        case .sharedWithMe: "sharedWithMeTime desc,name_natural"
        case .starred, .trash: "folder,name_natural"
        }
        let response = try await listFiles(matching: collection.predicate, fields: fields, token: cursor.token, grant: connection.grant,
            orderBy: orderBy)
        try check(generation: current)
        guard accountCollections[root.browserID]?.location == root,
              collection != .trash || response.files != nil else { throw GoogleDriveFailure.changed }
        if let next = response.nextPageToken, !cursor.accepts(next) { throw GoogleDriveFailure.changed }
        let received = response.files ?? []
        let items = received.filter { $0.isMember(of: collection) }
        guard Set(items.map(\.id)).count == items.count else { throw GoogleDriveFailure.changed }
        let next = cursor.number < Int.max ? response.nextPageToken : nil
        var page = GoogleDriveFolderPage(id: UUID(), path: [root.name], items: items.map { $0.item(in: collection) },
            number: cursor.number, canGoUp: false, canOpenChild: false, canAddChildren: false,
            canGoToPreviousPage: cursor.canGoBack, hasNextPage: next != nil,
            isIncomplete: response.incompleteSearch == true || received.count != items.count || response.nextPageToken != next)
        page.browserPath = [root]
        page.showsAccountDrive = true
        page.reconnectIdentity = .init(binding: connection.binding)
        page.accountCollection = collection
        page.accountDisplayName = connection.accountDisplayName
        accountCollections[root.browserID]?.displayed = .init(page: page,
            records: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }), cursor: cursor, nextPageToken: next)
        return page
    }

    private static let trashItemFields = "id,name,mimeType,size,modifiedTime,trashed,explicitlyTrashed,ownedByMe,shared,driveId,parents,version,headRevisionId,capabilities(canTrash,canUntrash)"

    public func observeTrashChange(_ action: GoogleDriveTrashAction, id: String,
                                   in page: GoogleDriveFolderPage) async throws -> GoogleDriveTrashSelection {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        let baseline = try trashChangeBaseline(action, id: id, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        offeredTrashChange = nil
        let live = try await prepareConnection(captured, generation: current)
        let folder = try await observeTrashFolder(baseline.folderID, listing: baseline.listing, connection: live, generation: current)
        if action == .restore { try await requireVacantRestoreName(baseline.item.name, in: folder.id, grant: live.grant) }
        let fresh = try await observeTrashItem(id, grant: live.grant)
        guard fresh.matchesTrashBaseline(baseline.item, parent: folder.id, action: action) else { throw GoogleDriveFailure.changed }
        _ = try trashChangeBaseline(action, id: id, in: page, connection: live, generation: current)
        offeredTrashChange = attempt
        return .init(item: baseline.item, folder: folder, accountBinding: live.binding, page: page.id,
            session: current, id: attempt, action: action)
    }

    public func observeSharedDriveTrashRestore(_ row: GoogleDriveSharedTrashReport.Item,
                                                in page: GoogleDriveFolderPage) async throws -> GoogleDriveTrashSelection {
        guard let witness = row.restore, witness.page == page.id, witness.session == generation else {
            throw GoogleDriveFailure.changed
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        try requireSharedTrashVisit(read, drive: witness.drive, parent: witness.parent)
        offeredTrashChange = nil
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let parent = try await checkSharedDriveRestoreSource(witness.file, read: read, grant: live.grant)
        try Task.checkCancellation()
        offeredTrashChange = read.attempt
        return .init(item: .file(witness.file), folder: parent,
            accountBinding: live.binding, page: page.id, session: read.generation, id: read.attempt,
            action: .restore, sharedDriveID: witness.drive)
    }

    private func restoreSharedDriveFile(_ selection: GoogleDriveTrashSelection, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        guard let drive = selection.sharedDriveID, page.id == selection.page, generation == selection.session,
              connection?.binding == selection.accountBinding, offeredTrashChange == selection.id,
              selection.action == .restore, case .file(let file) = selection.item else { throw GoogleDriveFailure.changed }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        try requireSharedTrashVisit(read, drive: drive, parent: selection.folder.id)
        guard read.folder.name.utf8.elementsEqual(selection.folder.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        offeredTrashChange = nil
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let intent = GoogleDriveTrashIntent(version: read.folder.id == drive ? 4 : 5, id: selection.id,
            accountBinding: live.binding, folderID: read.folder.id,
            item: selection.item, requestedAction: .restore, sharedDriveID: drive)
        let request = try trashChangeRequest(intent, grant: live.grant)
        let receipt = try await history.add(intent)
        do {
            guard try await checkSharedDriveRestoreSource(file, read: read, grant: live.grant) == selection.folder
            else { throw GoogleDriveFailure.changed }
            try Task.checkCancellation()
        } catch {
            if await Self.trashRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }
        _ = try? await transport.send(request, limit: 4_096)
        do {
            return try await verifySharedDriveRestore(receipt, read: read, grant: live.grant, history: history)
        } catch { return .needsReview }
    }

    private func checkSharedDriveRestoreSource(_ file: GoogleDriveStoredFileRevision, read: SharedDriveRead,
                                               grant: Grant) async throws -> GoogleDriveTrashFolder {
        let trail = read.shown.route.trail
        let parent = try await inspectSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        guard parent.canAddChildren else { throw GoogleDriveFailure.authorizationRefused }
        do { try await requireVacantSharedDriveName(file.name, in: read, grant: grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.restoreNameTaken }
        let observed = try await observeSharedTrashItem(file.id, read: read, grant: grant)
        let confirmed = try await inspectSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        guard confirmed.canAddChildren, confirmed.folderVersions == parent.folderVersions,
              observed.sharedTrashRevision(in: read.drive.id, parent: read.folder.id) == file,
              observed.name.utf8.elementsEqual(file.name.utf8), grant.isCurrent else { throw GoogleDriveFailure.changed }
        return .init(id: read.folder.id, name: read.folder.name, version: parent.folderVersions.last)
    }

    private func requireSharedTrashVisit(_ read: SharedDriveRead, drive: String?, parent: String) throws {
        try requireSharedDriveRead(read)
        guard read.shown.page.namePrefix == nil, !read.shown.page.starredOnly,
              read.drive.id == drive, read.folder.id == parent else {
            throw GoogleDriveFailure.changed
        }
    }

    private func observeSharedTrashItem(_ id: String, read: SharedDriveRead, grant: Grant) async throws -> Metadata {
        try requireSharedDriveRead(read)
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let url = Self.fileURL(id, query: [.init(name: "fields", value: Self.trashItemFields),
            .init(name: "supportsAllDrives", value: "true")])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(read)
        guard let observed = try? JSONDecoder().decode(Metadata.self, from: bytes), observed.id == id,
              observed.isChild(of: read.folder.id, inSharedDrive: read.drive.id) else { throw GoogleDriveFailure.changed }
        return observed
    }

    private func verifySharedDriveRestore(_ receipt: GoogleDriveTrashHistory.Reservation, read: SharedDriveRead,
                                          grant: Grant, history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        let intent = receipt.intent
        try requireSharedTrashVisit(read, drive: intent.sharedDriveID, parent: intent.folderID)
        try Task.checkCancellation()
        guard intent.accountBinding == read.connection.binding, case .file(let file) = intent.item else {
            throw GoogleDriveFailure.changed
        }
        let trail = read.shown.route.trail
        let parent = try await observeSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        let observed = try await observeSharedTrashItem(file.id, read: read, grant: grant)
        let confirmed = try await observeSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        try Task.checkCancellation()
        guard confirmed == parent, let current = observed.storedRevision(inSharedDrive: read.drive.id, includingTrashed: true),
              current.hasSameStoredRevision(as: file), current.name.utf8.elementsEqual(file.name.utf8),
              current.version >= file.version else { return .needsReview }
        if observed.trashed, observed.explicitlyTrashed == true { return .earlierStateVisible }
        guard !observed.trashed, observed.explicitlyTrashed == false, current.version > file.version else { return .needsReview }
        return .requestedStateVisible(privateRecordPending: await Self.trashRecordRemains(receipt, history: history))
    }

    private func trashChangeRequest(_ intent: GoogleDriveTrashIntent, grant: Grant) throws -> URLRequest {
        var query = [URLQueryItem(name: "fields", value: "id,trashed")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: query))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["trashed": intent.action.requestsTrash])
        return try authorized(request, grant: grant)
    }

    public func applyTrashChange(_ selection: GoogleDriveTrashSelection, in page: GoogleDriveFolderPage,
                                  history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        if selection.sharedDriveID != nil { return try await restoreSharedDriveFile(selection, in: page, history: history) }
        guard pending == nil, let captured = connection, captured.binding == selection.accountBinding,
              page.id == selection.page, generation == selection.session, offeredTrashChange == selection.id else {
            throw GoogleDriveFailure.changed
        }
        let current = selection.session, action = selection.action
        let baseline = try trashChangeBaseline(action, id: selection.item.id, in: page, connection: captured, generation: current)
        guard baseline.folderID == selection.folder.id, baseline.item == selection.item else {
            throw GoogleDriveFailure.changed
        }
        offeredTrashChange = nil
        pending = selection.id
        defer { if pending == selection.id { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let intent = GoogleDriveTrashIntent(version: selection.isFolder ? 3 : 2, id: selection.id, accountBinding: live.binding,
            folderID: selection.folder.id, item: selection.item, requestedAction: action)
        let authorizedRequest = try trashChangeRequest(intent, grant: live.grant)
        _ = try trashChangeBaseline(action, id: intent.item.id, in: page, connection: live, generation: current)
        let receipt = try await history.add(intent)
        do {
            let folder = try await observeTrashFolder(intent.folderID, listing: baseline.listing, connection: live, generation: current)
            guard folder == selection.folder, folder.name.utf8.elementsEqual(selection.folder.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            if action == .restore { try await requireVacantRestoreName(intent.item.name, in: intent.folderID, grant: live.grant) }
            let latest = try await observeTrashItem(intent.item.id, grant: live.grant)
            guard latest.matchesTrashBaseline(intent.item, parent: intent.folderID, action: action), live.grant.isCurrent else {
                throw GoogleDriveFailure.changed
            }
            _ = try trashChangeBaseline(action, id: intent.item.id, in: page, connection: live, generation: current)
            try Task.checkCancellation()
        } catch {
            if await Self.trashRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }

        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            return try await verifyRecordedTrashChange(receipt, in: page, connection: live, generation: current, history: history)
        } catch { return .needsReview }
    }

    public func verifyTrashChange(_ review: GoogleDriveTrashReview, in page: GoogleDriveFolderPage,
                                   history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        if review.intent.sharedDriveID != nil {
            let read = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(read) }
            try requireSharedTrashVisit(read, drive: review.intent.sharedDriveID, parent: review.intent.folderID)
            let receipt = try await history.reserveReview(review)
            let live = try await prepareConnection(captured, generation: read.generation)
            return try await verifySharedDriveRestore(receipt, read: read, grant: live.grant, history: history)
        }
        let current = generation, attempt = UUID()
        _ = try trashReviewVisit(review.intent, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        return try await verifyRecordedTrashChange(receipt, in: page, connection: live, generation: current, history: history)
    }

    private func verifyRecordedTrashChange(_ receipt: GoogleDriveTrashHistory.Reservation, in page: GoogleDriveFolderPage,
                                           connection: Connection, generation current: UUID, history: GoogleDriveTrashHistory)
        async throws -> GoogleDriveTrashOutcome {
        try Task.checkCancellation()
        let intent = receipt.intent
        let listing = try trashReviewVisit(intent, in: page, connection: connection, generation: current)
        _ = try await observeTrashFolder(intent.folderID, listing: listing, connection: connection, generation: current)
        let observed = try await observeTrashItem(intent.item.id, grant: connection.grant)
        _ = try trashReviewVisit(intent, in: page, connection: connection, generation: current)
        try Task.checkCancellation()
        guard let item = observed.ownedTrashWitness, item.identifiesSameItem(as: intent.item),
              observed.parents == [intent.folderID], item.name.utf8.elementsEqual(intent.item.name.utf8),
              item.version >= intent.item.version else { return .needsReview }
        let requested = intent.action.requestsTrash
        if observed.trashed != requested && (observed.trashed ? observed.explicitlyTrashed == true : observed.explicitlyTrashed != true) {
            return .earlierStateVisible
        }
        guard observed.trashed == requested, observed.explicitlyTrashed == requested,
              item.version > intent.item.version else { return .needsReview }
        return .requestedStateVisible(privateRecordPending: await Self.trashRecordRemains(receipt, history: history))
    }

    private static func trashRecordRemains(_ receipt: GoogleDriveTrashHistory.Reservation, history: GoogleDriveTrashHistory) async -> Bool {
        let job = Task.detached(priority: .utility) { try await history.retire(receipt) }
        return (try? await job.value) == nil
    }

    private func trashChangeBaseline(_ action: GoogleDriveTrashAction, id: String, in page: GoogleDriveFolderPage,
                                     connection: Connection, generation current: UUID) throws
        -> (item: GoogleDriveTrashWitness, folderID: String, listing: FolderListing?) {
        if action == .restore {
            let shown = try requireTrashVisit(page, account: connection.binding, generation: current)
            guard let row = shown.records[id], let parent = row.restorableParent,
                  let item = row.ownedTrashWitness else { throw GoogleDriveFailure.unsupportedItem }
            return (item, parent, nil)
        }
        _ = try requireConnection(connection.binding, generation: current)
        guard page.showsAccountDrive, connection.grant.access == .account, !page.isSharedDriveBrowser,
              !page.isAccountCollection, page.namePrefix == nil, !page.starredOnly else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: connection)
        guard let listing = selected.folder, listing.current.browserLocation != nil, listing.destination != nil,
              let item = selected.item.trashWitness else { throw GoogleDriveFailure.unsupportedItem }
        return (item, listing.current.id, listing)
    }

    private func trashReviewVisit(_ intent: GoogleDriveTrashIntent, in page: GoogleDriveFolderPage,
                                  connection: Connection, generation current: UUID) throws -> FolderListing? {
        guard connection.binding == intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        if page.isTrash {
            _ = try requireTrashVisit(page, account: intent.accountBinding, generation: current)
            return nil
        }
        _ = try requireConnection(intent.accountBinding, generation: current)
        guard intent.action == .moveToTrash, !page.isSharedDriveBrowser, !page.isReadOnlyCollection,
              try accountCopyFolder(in: page, connection: connection)?.id == intent.folderID,
              let listing = listing(for: page) else { throw GoogleDriveFailure.changed }
        try checkFolderSelection(listing, generation: current)
        return listing
    }

    private func requireTrashVisit(_ page: GoogleDriveFolderPage, account: Data, generation current: UUID) throws -> AccountCollectionPage {
        let live = try requireConnection(account, generation: current)
        guard page.isTrash, live.grant.access == .account, let location = page.browserPath.last,
              let browser = accountCollections[location.browserID], browser.collection == .trash, browser.accountBinding == account,
              let shown = accountCollectionPage(for: page) else { throw GoogleDriveFailure.changed }
        return shown
    }

    private func observeTrashFolder(_ id: String, listing: FolderListing?, connection: Connection,
                                    generation current: UUID) async throws -> GoogleDriveTrashFolder {
        let folder: Metadata
        if let listing {
            guard let observed = try await validateBrowserRoute(listing, connection: connection, generation: current) else {
                throw GoogleDriveFailure.changed
            }
            folder = observed
        } else {
            folder = try await metadata(id, grant: connection.grant, for: .listFolder)
        }
        guard folder.id == id, folder.canCreateDraft, let version = folder.sharedDriveVersion else {
            throw GoogleDriveFailure.authorizationRefused
        }
        return .init(id: id, name: folder.name, version: version)
    }

    private func observeTrashItem(_ id: String, grant: Grant) async throws -> Metadata {
        guard grant.access == .account, GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let data = try await send(Self.fileURL(id, query: [.init(name: "fields", value: Self.trashItemFields)]), grant: grant, limit: 32 << 10)
        guard let result = try? JSONDecoder().decode(Metadata.self, from: data), result.id == id, result.ownedTrashWitness != nil else {
            throw GoogleDriveFailure.changed
        }
        return result
    }

    private func requireVacantRestoreName(_ name: String, in folderID: String, grant: Grant) async throws {
        do { try await requireVacantOwnedItemName(name, in: folderID, grant: grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.restoreNameTaken }
    }

    public static func validNamePrefix(_ name: String) -> Bool {
        (1...256).contains(name.utf8.count) && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private func listing(for page: GoogleDriveFolderPage) -> FolderListing? {
        if let location = page.browserPath.last {
            guard let shown = browsers[location.browserID]?.displayed, shown.page.id == page.id else { return nil }
            return shown
        }
        return folder?.page.id == page.id ? folder : nil
    }

    private func browserLocation(of path: FolderPath, in browserID: UUID, under browser: BrowserFolders,
                                 namedFrom shown: FolderListing) throws -> GoogleDriveFolderLocation {
        let saved = Self.existingPathID(for: path, in: browser.paths)
        guard saved != nil || browser.paths.count < 128 else { throw GoogleDriveFailure.responseLimit }
        let name = if path.id == shown.current.id { shown.current.name }
            else if let parent = shown.ancestors.last, parent.id == path.id { parent.name }
            else { shown.page.items.first { $0.id == path.id }?.name ?? "Google Drive" }
        return .init(browserID: browserID, id: saved ?? UUID(), name: name)
    }

    private static func existingPathID(for path: FolderPath, in paths: [UUID: FolderPath]) -> UUID? {
        let ids = path.ancestors.map(\.id)
        return paths.first { $0.value.id == path.id && $0.value.ancestors.map(\.id) == ids }?.key
    }

    private func readBrowserFolder(_ location: GoogleDriveFolderLocation, path: FolderPath, cursor: FolderCursor,
                                   browser: BrowserFolders, connection: Connection,
                                   generation current: UUID, registering relatedPaths: [UUID: FolderPath] = [:],
                                   recheckingSelection: (() async throws -> Void)? = nil) async throws -> GoogleDriveFolderPage {
        guard browser.pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let attempt = UUID()
        browsers[location.browserID]?.pending = attempt
        defer {
            if browsers[location.browserID]?.pending == attempt { browsers[location.browserID]?.pending = nil }
        }
        func requireAttempt() throws {
            try check(generation: current)
            guard browsers[location.browserID]?.pending == attempt else { throw CancellationError() }
        }
        let connection = try await prepareConnection(connection, generation: current)
        try requireAttempt()
        let ancestors = try await browserAncestors(path.ancestors, selectedParent: browser.selectedParent,
            connection: connection, generation: current, checkRoute: requireAttempt).components
        try requireAttempt()
        let observed = try await observeFolderPage(path.id, ancestors: ancestors, cursor: cursor,
            connection: connection, generation: current, browserLocation: location, selectedParent: browser.selectedParent)
        var finalRoute = path.ancestors
        var expectedRoute = ancestors
        if let recheckingSelection {
            try await recheckingSelection()
            try requireAttempt()
            finalRoute.append(observed.current)
            expectedRoute.append(observed.current)
        }
        let final = try await browserAncestors(finalRoute, selectedParent: browser.selectedParent,
            connection: connection, generation: current, checkRoute: requireAttempt).components
        guard final == expectedRoute,
              recheckingSelection == nil || final.map({ Data($0.name.utf8) }) == expectedRoute.map({ Data($0.name.utf8) }) else {
            throw GoogleDriveFailure.changed
        }
        try check(generation: current)
        guard var active = browsers[location.browserID], active.pending == attempt else { throw CancellationError() }
        active.paths.merge(relatedPaths) { existing, _ in existing }
        active.paths[location.id] = path
        guard active.paths.count <= 128 else { throw GoogleDriveFailure.responseLimit }
        active.displayed = observed
        browsers[location.browserID] = active
        return observed.page
    }

    private func browserAncestors(_ trail: [FolderComponent], selectedParent: String?, connection: Connection,
                                  generation current: UUID, checkRoute: () throws -> Void = {}) async throws
        -> (components: [FolderComponent], finalFolder: Metadata?) {
        var ancestors: [FolderComponent] = []
        var parent = selectedParent
        var finalFolder: Metadata?
        for prior in trail {
            let folder = try await metadata(prior.id, grant: connection.grant, for: .listFolder, in: parent)
            try check(generation: current)
            try checkRoute()
            guard folder.isFolder, folder.driveId == nil, let location = prior.browserLocation else {
                throw GoogleDriveFailure.changed
            }
            let named = GoogleDriveFolderLocation(browserID: location.browserID, id: location.id, name: folder.name)
            ancestors.append(.init(id: folder.id, name: folder.name, browserLocation: named))
            parent = folder.id
            finalFolder = folder
        }
        return (ancestors, finalFolder)
    }

    public func returnToChosenFiles(from page: GoogleDriveFolderPage) throws -> [GoogleDriveSelectedItem] {
        guard folder?.page.id == page.id, let connection, pending == nil else { throw GoogleDriveFailure.changed }
        folder = nil
        return connection.items
    }

    private func observeFolderPage(_ id: String, ancestors: [FolderComponent], cursor: FolderCursor,
                                   connection: Connection, generation current: UUID,
                                   browserLocation: GoogleDriveFolderLocation? = nil, selectedParent: String? = nil) async throws -> FolderListing {
        let grant = connection.grant
        let parent = ancestors.last?.id ?? selectedParent
        let before = try await metadata(id, grant: grant, for: .listFolder, in: parent)
        try check(generation: current)
        guard before.isFolder, before.driveId == nil, let version = before.version, !version.isEmpty else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let listsFileActions = grant.access == .account && cursor.namePrefix == nil && !cursor.starredOnly
        let shortcutFields = grant.access == .account ? ",shortcutDetails(targetId,targetMimeType)" : ""
        let rowFields = (listsFileActions ? MetadataUse.fileActionListing : .snapshot).fields
            + ",parents,driveId,starred,folderColorRgb,\(Self.itemStorageFields)" + shortcutFields
        let constraints = [cursor.namePrefix.map(Self.namePredicate), cursor.starredOnly ? "starred = true" : nil].compactMap { $0 }
        let response = try await listChildren(of: id, constraints: constraints, fields: rowFields, token: cursor.token, grant: grant)
        try check(generation: current)
        if let token = response.nextPageToken {
            guard cursor.accepts(token) else { throw GoogleDriveFailure.changed }
        }
        let rows = try Self.checkedChildren(response, of: id, access: grant.access) { row in
            (!cursor.starredOnly || row.starred == true)
                && (cursor.namePrefix.map { Self.name(row.name, startsWith: $0) } ?? true)
        }
        let after = try await metadata(id, grant: grant, for: .listFolder, in: parent)
        try check(generation: current)
        guard after.isFolder, after.driveId == nil, after.version == version, after.name == before.name else {
            throw GoogleDriveFailure.changed
        }
        let hasNextPage = response.nextPageToken != nil && cursor.number < Int.max
        let destination = cursor.namePrefix == nil && !cursor.starredOnly && after.canCreateDraft
            ? GoogleDriveCopyDestination(name: after.name, fileID: id, version: version,
                                         accountBinding: connection.binding, session: current, allowsPublication: true) : nil
        let location = browserLocation.map { GoogleDriveFolderLocation(browserID: $0.browserID, id: $0.id, name: after.name) }
        let items = rows.map { row in
            var item = row.item
            if grant.access == .account { item.shortcutTarget = row.shortcutTarget }
            if listsFileActions {
                if item.workspaceKind != .shortcut { item.sharingVersion = row.sharedDriveVersion }
                item.folderColorRevision = row.folderColorRevision
                item.offersPrivateFolderCopy = row.isFolder && row.hasPrivateCopyAccess
                item.offersOneDriveFileCopy = row.hasPrivateCopyAccess && row.downloadableRevision.map {
                    (1...OneDriveUploadSelection.maximumBytes).contains($0.byteCount)
                } == true
                item.renameWitness = row.renameObservation(requiringPermission: true)
                if destination != nil, location != nil {
                    item.trashWitness = row.trashObservation
                    item.moveWitness = row.moveObservation
                }
            }
            return item
        }
        var page = GoogleDriveFolderPage(id: UUID(), path: ancestors.map(\.name) + [after.name], items: items,
            number: cursor.number, canGoUp: !ancestors.isEmpty, canOpenChild: ancestors.count + 1 < Self.maximumFolderDepth,
            canAddChildren: destination != nil, canGoToPreviousPage: cursor.canGoBack, hasNextPage: hasNextPage,
            isIncomplete: response.incompleteSearch == true || (response.nextPageToken != nil && !hasNextPage))
        page.showsAccountDrive = grant.access == .account
        if page.showsAccountDrive { page.reconnectIdentity = .init(binding: connection.binding) }
        page.accountDisplayName = connection.accountDisplayName
        page.accountStorage = connection.accountStorage
        page.accountNickname = connection.accountNickname
        page.namePrefix = cursor.namePrefix
        page.starredOnly = cursor.starredOnly
        if let location { page.browserPath = ancestors.compactMap(\.browserLocation) + [location] }
        return .init(page: page, ancestors: ancestors, current: .init(id: id, name: after.name, browserLocation: location),
                     cursor: cursor, nextPageToken: response.nextPageToken, destination: destination)
    }

    private func listChildren(of id: String, constraints: [String], fields: String, token: String?, grant: Grant,
                              sharedDriveID: String? = nil) async throws -> ChildPage {
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let predicate = (["'\(id)' in parents", "trashed = false"] + constraints).joined(separator: " and ")
        return try await listFiles(matching: predicate, fields: fields, token: token, grant: grant, sharedDriveID: sharedDriveID)
    }

    private func listFiles(matching predicate: String, fields: String, token: String?, grant: Grant,
                           sharedDriveID: String? = nil, orderBy: String = "folder,name_natural") async throws -> ChildPage {
        var query: [URLQueryItem] = [
            .init(name: "q", value: predicate), .init(name: "spaces", value: "drive"),
            .init(name: "corpora", value: sharedDriveID == nil ? "user" : "drive"),
            .init(name: "orderBy", value: orderBy), .init(name: "pageSize", value: String(Self.folderPageSize)),
            .init(name: "fields", value: "nextPageToken,incompleteSearch,files(\(fields))"),
        ]
        if let sharedDriveID {
            guard grant.access == .account, GoogleDriveDesktopPicker.validFileID(sharedDriveID) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            query += [.init(name: "driveId", value: sharedDriveID), .init(name: "supportsAllDrives", value: "true"),
                      .init(name: "includeItemsFromAllDrives", value: "true")]
        }
        if let token { query.append(.init(name: "pageToken", value: token)) }
        let data = try await send(Self.driveURL("/drive/v3/files", query: query), grant: grant, limit: 128 << 10)
        guard let response = try? JSONDecoder().decode(ChildPage.self, from: data),
              (response.files?.count ?? 0) <= Self.folderPageSize else { throw GoogleDriveFailure.responseLimit }
        return response
    }

    private static func checkedChildren(_ page: ChildPage, of parent: String, access: Access, sharedDrive: String? = nil,
                                        matching: (Metadata) -> Bool = { _ in true }) throws -> [Metadata] {
        let rows = (page.files ?? []).filter { file in
            guard file.isVisible(to: access), file.id != parent else { return false }
            let matchesParent = if let sharedDrive { file.isChild(of: parent, inSharedDrive: sharedDrive) } else { file.isChild(of: parent) }
            return matchesParent && matching(file)
        }
        guard Set(rows.map(\.id)).count == rows.count else { throw GoogleDriveFailure.changed }
        return rows
    }

    private static func namePredicate(_ prefix: String) -> String {
        "name contains '\(escapedQueryText(prefix))'"
    }

    private static func escapedQueryText(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private static func name(_ name: String, startsWith prefix: String) -> Bool {
        name.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Metadata only. Search one checked tab visit, with the same provider
    /// parent and grant checks used by ordinary folder views.
    public func findNamesInFolderTree(startingWith prefix: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderNameReport {
        guard Self.validNamePrefix(prefix) else { throw GoogleDriveFailure.changed }
        if page.isSharedDriveBrowser {
            let shared = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(shared) }
            let live = try await prepareConnection(shared.connection, generation: shared.generation)
            return try await findNames(startingWith: prefix, in: page, source: .shared(shared, live))
        }
        guard let origin = listing(for: page), origin.current.browserLocation != nil,
              let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        return try await findNames(startingWith: prefix, in: page, source: .personal(origin, connection, generation: current))
    }

    private func findNames(startingWith prefix: String, in page: GoogleDriveFolderPage, source: DriveNameSearch) async throws
        -> GoogleDriveFolderNameReport {
        let deadline = ContinuousClock.now + .seconds(20)
        let folderLimit = 12, matchLimit = 96
        var pagesRemaining = 24, foldersChecked = 0, incomplete = false
        var pending: [[GoogleDriveFolderNameMatch.Segment]] = [[]]
        var knownFolders: Set<String> = [source.folder.id]
        var matches: [GoogleDriveFolderNameMatch] = []
        var seenMatches: Set<String> = [], repeatedMatches: Set<String> = []
        let nameFilter = Self.namePredicate(prefix) + (page.starredOnly ? " and starred = true" : "")
        let constraints = ["(mimeType = 'application/vnd.google-apps.folder' or (\(nameFilter)))"]
        let sharedRoot: DriveSearchFolder? = if source.sharedDriveID != nil { try await observeSearchFolder([], source: source) } else { nil }

        while !pending.isEmpty, pagesRemaining > 0, .now < deadline, matches.count < matchLimit {
            try checkSearchVisit(source)
            let trail = pending.removeFirst()
            let branch: (rows: [Metadata], incomplete: Bool)
            do {
                branch = try await searchBranch(trail, source: source, constraints: constraints, deadline: deadline,
                    pagesRemaining: &pagesRemaining)
            } catch GoogleDriveFailure.changed where !trail.isEmpty {
                incomplete = true
                continue
            } catch GoogleDriveFailure.unsupportedItem where !trail.isEmpty {
                incomplete = true
                continue
            }
            foldersChecked += 1
            incomplete = incomplete || branch.incomplete
            for row in branch.rows {
                if row.isFolder {
                    if (source.sharedDriveID == nil || row.capabilities?.canListChildren == true),
                       knownFolders.count < folderLimit, source.depth + trail.count < Self.maximumFolderDepth,
                       knownFolders.insert(row.id).inserted {
                        pending.append(trail + [.init(id: row.id, name: row.name)])
                    } else { incomplete = true }
                }
                guard (!page.starredOnly || row.starred == true), Self.name(row.name, startsWith: prefix) else { continue }
                guard seenMatches.insert(row.id).inserted else {
                    incomplete = true
                    repeatedMatches.insert(row.id)
                    continue
                }
                guard matches.count < matchLimit else { incomplete = true; continue }
                matches.append(.init(id: row.id, name: row.name, isFolder: row.isFolder, page: page.id, connection: source.generation,
                    trail: trail, prefix: prefix))
            }
        }
        switch source {
        case .personal(let origin, let live, let current):
            try await validateBrowserRoute(origin, connection: live, generation: current)
        case .shared:
            guard try await observeSearchFolder([], source: source) == sharedRoot else { throw GoogleDriveFailure.changed }
        }
        return .init(matches: matches.filter { !repeatedMatches.contains($0.id) }, foldersChecked: foldersChecked,
                     isIncomplete: incomplete || !pending.isEmpty)
    }

    private func searchBranch(_ trail: [GoogleDriveFolderNameMatch.Segment], source: DriveNameSearch,
                              constraints: [String], deadline: ContinuousClock.Instant, pagesRemaining: inout Int)
        async throws -> (rows: [Metadata], incomplete: Bool) {
        let before = try await observeSearchFolder(trail, source: source)
        var cursor = FolderCursor(), incomplete = false, rows: [Metadata] = []
        var fields = "id,name,mimeType,parents,driveId,trashed,isAppAuthorized,starred"
        if source.sharedDriveID != nil { fields += ",capabilities(canListChildren)" }
        while pagesRemaining > 0, .now < deadline {
            pagesRemaining -= 1
            let page = try await listChildren(of: before.id, constraints: constraints, fields: fields,
                token: cursor.token, grant: source.grant, sharedDriveID: source.sharedDriveID)
            try checkSearchVisit(source)
            let checked = try Self.checkedChildren(page, of: before.id, access: source.grant.access, sharedDrive: source.sharedDriveID)
            if source.sharedDriveID != nil, checked.count != (page.files?.count ?? 0) { incomplete = true }
            rows += checked
            incomplete = incomplete || page.incompleteSearch == true
            guard let next = page.nextPageToken else {
                guard try await observeSearchFolder(trail, source: source) == before else { throw GoogleDriveFailure.changed }
                return (rows, incomplete)
            }
            guard cursor.accepts(next) else { throw GoogleDriveFailure.changed }
            cursor = try cursor.next(next)
        }
        guard try await observeSearchFolder(trail, source: source) == before else { throw GoogleDriveFailure.changed }
        return (rows, true)
    }

    private func checkSearchVisit(_ source: DriveNameSearch) throws {
        switch source {
        case .personal(let origin, _, let current): try checkFolderSelection(origin, generation: current)
        case .shared(let read, _): try requireSharedDriveRead(read)
        }
    }

    private func observeSearchFolder(_ trail: [GoogleDriveFolderNameMatch.Segment], source: DriveNameSearch,
                                     requiringPrivateCopy: Bool = false) async throws -> DriveSearchFolder {
        switch source {
        case .personal(let origin, let live, let current):
            let folder = try await searchFolder(trail, from: origin, connection: live, generation: current,
                requiringPrivateCopy: requiringPrivateCopy)
            guard let version = folder.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
            return .init(id: folder.id, name: folder.name, versions: [version])
        case .shared(let read, let live):
            guard !requiringPrivateCopy else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            let full = read.shown.route.trail + trail.map { FolderComponent(id: $0.id, name: $0.name) }
            guard let folder = full.last, Set(full.map(\.id)).count == full.count else { throw GoogleDriveFailure.changed }
            try requireSharedDriveRead(read)
            let versions = try await observeSharedDrive(full, grant: live.grant) { try requireSharedDriveRead(read) }
            return .init(id: folder.id, name: folder.name, versions: versions)
        }
    }

    private func searchFolder(_ trail: [GoogleDriveFolderNameMatch.Segment], from origin: FolderListing,
                              connection: Connection, generation current: UUID, requiringPrivateCopy: Bool = false) async throws -> Metadata {
        guard var folder = try await validateBrowserRoute(origin, connection: connection, generation: current) else {
            throw GoogleDriveFailure.changed
        }
        for segment in trail {
            let child = try await metadata(segment.id, grant: connection.grant,
                for: requiringPrivateCopy ? .folderCopySource : .listFolder, in: folder.id)
            try checkFolderSelection(origin, generation: current)
            guard child.isFolder, child.name.utf8.elementsEqual(segment.name.utf8) else { throw GoogleDriveFailure.changed }
            if requiringPrivateCopy {
                guard child.hasPrivateCopyAccess, child.capabilities?.canListChildren == true
                else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            }
            folder = child
        }
        return folder
    }

    public func revealContainingFolder(of match: GoogleDriveFolderNameMatch, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser {
            let (route, ancestors) = try await prepareSharedDriveReveal(match, in: page)
            let prefix = Self.validNamePrefix(match.name) ? match.name : match.prefix
            return try await readSharedDrive(route, cursor: .init(namePrefix: prefix, starredOnly: page.starredOnly),
                registering: ancestors, revealing: match)
        }
        let current = generation
        guard match.connection == current, match.page == page.id,
              let origin = listing(for: page), let root = origin.current.browserLocation, let captured = connection,
              let browser = browsers[root.browserID], browser.accountBinding == captured.binding else { throw GoogleDriveFailure.changed }
        let connection = try await prepareConnection(captured, generation: current)
        let containing = try await searchFolder(match.trail, from: origin, connection: connection, generation: current)
        let item = try await metadata(match.id, grant: connection.grant, for: .star, in: containing.id)
        try checkFolderSelection(origin, generation: current)
        guard item.name.utf8.elementsEqual(match.name.utf8), item.isFolder == match.isFolder,
              !page.starredOnly || item.starred == true else { throw GoogleDriveFailure.changed }

        var location = root
        var path = FolderPath(id: origin.current.id, ancestors: origin.ancestors)
        var prior = origin.current
        var relatedPaths: [UUID: FolderPath] = [:]
        for segment in match.trail {
            path = .init(id: segment.id, ancestors: path.ancestors + [prior])
            let routeID = Self.existingPathID(for: path, in: browser.paths) ?? UUID()
            location = .init(browserID: root.browserID, id: routeID, name: segment.name)
            relatedPaths[routeID] = path
            prior = .init(id: path.id, name: segment.name, browserLocation: location)
        }
        let prefix = Self.validNamePrefix(match.name) ? match.name : match.prefix
        return try await readBrowserFolder(location, path: path, cursor: .init(namePrefix: prefix, starredOnly: page.starredOnly),
            browser: browser, connection: connection, generation: current, registering: relatedPaths)
    }

    private func prepareSharedDriveReveal(_ match: GoogleDriveFolderNameMatch, in page: GoogleDriveFolderPage)
        async throws -> (SharedDriveRoute, [UUID: SharedDriveRoute]) {
        guard match.connection == generation, match.page == page.id, GoogleDriveDesktopPicker.validFileID(match.id) else {
            throw GoogleDriveFailure.changed
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let search = DriveNameSearch.shared(read, live)
        let before = try await observeSearchFolder(match.trail, source: search)
        let fields = Self.sharedDriveFileFacts + (page.starredOnly ? ",starred" : "")
        let url = Self.fileURL(match.id, query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: fields),
        ])
        let bytes = try await send(url, grant: live.grant, limit: 32 << 10)
        try requireSharedDriveRead(read)
        guard let item = try? JSONDecoder().decode(Metadata.self, from: bytes), item.isVisible(to: .account),
              item.id == match.id, item.name.utf8.elementsEqual(match.name.utf8), item.isFolder == match.isFolder,
              item.isChild(of: before.id, inSharedDrive: read.drive.id),
              !page.starredOnly || item.starred == true else { throw GoogleDriveFailure.changed }
        guard try await observeSearchFolder(match.trail, source: search) == before,
              let browser = sharedDriveBrowsers[read.browserID] else { throw GoogleDriveFailure.changed }
        var route = read.shown.route
        var additions: [UUID: SharedDriveRoute] = [:]
        for segment in match.trail {
            let ids = route.trail.map(\.id) + [segment.id]
            let existing = browser.routes.values.first { $0.trail.map(\.id) == ids }
            let location = GoogleDriveFolderLocation(browserID: read.browserID, id: existing?.location.id ?? UUID(), name: segment.name)
            route = .init(location: location, trail: route.trail + [.init(id: segment.id, name: segment.name, browserLocation: location)])
            additions[location.id] = route
        }
        return (route, additions)
    }

    private struct CollectionReadSelection: Sendable {
        let page: GoogleDriveFolderPage
        let row: Metadata
        let collection: GoogleDriveAccountCollection
    }
    private struct FileReadSelection: Sendable {
        let item: GoogleDriveSelectedItem
        let folder: FolderListing?
        var collection: CollectionReadSelection? = nil
        var parent: String? { folder?.current.id }
        func presenting(_ fresh: Metadata) -> GoogleDriveSelectedItem {
            if let collection { return fresh.item(in: collection.collection) }
            return fresh.item
        }
    }

    private func itemForRead(id: String, in page: GoogleDriveFolderPage?,
                             connection: Connection, allowingCollection: Bool = false) throws -> FileReadSelection {
        if let page {
            if let collection = page.accountCollection {
                guard allowingCollection, page.isReadOnlyCollection, connection.grant.access == .account,
                      let root = page.browserPath.last,
                      accountCollections[root.browserID]?.accountBinding == connection.binding,
                      let row = accountCollectionPage(for: page)?.records[id] else { throw GoogleDriveFailure.changed }
                return .init(item: row.item(in: collection), folder: nil,
                    collection: .init(page: page, row: row, collection: collection))
            }
            guard let folder = listing(for: page),
                  let item = folder.page.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
            if let location = folder.current.browserLocation {
                guard let browser = browsers[location.browserID], browser.accountBinding == connection.binding,
                      browser.pending == nil else { throw GoogleDriveFailure.changed }
            }
            return .init(item: item, folder: folder)
        }
        guard let item = connection.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.unsupportedItem }
        return .init(item: item, folder: nil)
    }

    private func checkReadSelection(_ target: FileReadSelection, generation current: UUID) throws {
        try checkFolderSelection(target.folder, generation: current)
        if let collection = target.collection, accountCollectionPage(for: collection.page) == nil {
            throw GoogleDriveFailure.changed
        }
    }

    private func observeReadItem(_ target: FileReadSelection, grant: Grant, for use: MetadataUse = .snapshot,
                                 generation current: UUID) async throws -> Metadata {
        try checkReadSelection(target, generation: current)
        let file = try await metadata(target.item.id, grant: grant, for: use, in: target.parent,
                                      observingCollection: target.collection)
        try checkReadSelection(target, generation: current)
        return file
    }

    private func checkFolderSelection(_ folder: FolderListing?, generation current: UUID) throws {
        try check(generation: current)
        guard let folder else { return }
        guard listing(for: folder.page) != nil else { throw GoogleDriveFailure.changed }
        if let location = folder.current.browserLocation, browsers[location.browserID]?.pending != nil {
            throw GoogleDriveFailure.changed
        }
    }

    /// A direct parent alone cannot prove that the displayed route is still
    /// inside the explicitly shared folder. Check every admitted edge.
    @discardableResult
    private func validateBrowserRoute(_ folder: FolderListing?, connection: Connection,
                                      generation current: UUID) async throws -> Metadata? {
        try checkFolderSelection(folder, generation: current)
        guard let folder, let location = folder.current.browserLocation,
              let browser = browsers[location.browserID] else { return nil }
        let trail = folder.ancestors + [folder.current]
        let observed = try await browserAncestors(trail, selectedParent: browser.selectedParent,
            connection: connection, generation: current) {
            try self.checkFolderSelection(folder, generation: current)
        }
        try checkFolderSelection(folder, generation: current)
        guard observed.components == trail else { throw GoogleDriveFailure.changed }
        return observed.finalFolder
    }

    private func directParent(of folder: FolderListing?) -> String? {
        if let parent = folder?.ancestors.last { return parent.id }
        if let location = folder?.current.browserLocation { return browsers[location.browserID]?.selectedParent }
        return nil
    }

    public func selectCopyDestination(_ picker: GoogleDriveDesktopPicker,
                                      callback: GoogleDriveDesktopPicker.Callback,
                                      clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil,
                                      verificationOnly: Bool = false) async throws -> GoogleDriveCopyDestination {
        guard picker.selection == .folder, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let observed = try await metadata(callback.fileID, grant: admitted.grant, for: .copyFolder)
        try check(generation: current)
        guard observed.isFolder, observed.driveId == nil, let version = observed.version, !version.isEmpty,
              verificationOnly || observed.canCreateDraft else { throw GoogleDriveFailure.unsupportedItem }
        connection = admitted
        return .init(name: observed.name, fileID: observed.id, version: version,
                     accountBinding: admitted.binding, session: current, allowsPublication: !verificationOnly)
    }

    public func publishNewTextCopy(_ contents: TextDocumentValue, named name: String,
                                   in destination: GoogleDriveCopyDestination,
                                   history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        try await publishNewItem(.text(contents.encoded), named: name, in: destination, history: history)
    }

    /// Keep the exact route across a draft or a group of publications. A
    /// new provider write still needs fresh admission to this same folder.
    public func capturePublicationFolder(in page: GoogleDriveFolderPage) -> GoogleDrivePublicationFolder? {
        guard pending == nil, let connection, let shown = listing(for: page), shown.destination != nil,
              let location = shown.current.browserLocation, let browser = browsers[location.browserID],
              browser.accountBinding == connection.binding, browser.pending == nil else { return nil }
        return .init(location: location, trail: shown.ancestors + [shown.current],
            accountBinding: connection.binding, session: generation)
    }

    public func observePublicationDestination(_ folder: GoogleDrivePublicationFolder) async throws -> GoogleDriveCopyDestination {
        guard pending == nil, let captured = connection, folder.session == generation,
              folder.accountBinding == captured.binding, browsers[folder.location.browserID] != nil else {
            throw GoogleDriveFailure.changed
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await validatePublicationFolder(folder, connection: connection, generation: current)
        guard observed.canCreateDraft, let version = observed.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
        return .init(name: observed.name, fileID: observed.id, version: version, accountBinding: connection.binding,
            session: current, allowsPublication: true, boundFolder: folder)
    }

    private func validatePublicationFolder(_ folder: GoogleDrivePublicationFolder, connection: Connection,
                                     generation current: UUID) async throws -> Metadata {
        let opened = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        func requireRoute() throws {
            let browser = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
            guard browser.selectedParent == opened.selectedParent else { throw GoogleDriveFailure.changed }
        }
        let result = try await browserAncestors(folder.trail, selectedParent: opened.selectedParent,
            connection: connection, generation: current, checkRoute: requireRoute)
        try requireRoute()
        guard let selected = result.finalFolder, result.components == folder.trail,
              zip(result.components, folder.trail).allSatisfy({ live, captured in live.name.utf8.elementsEqual(captured.name.utf8) }) else {
            throw GoogleDriveFailure.changed
        }
        return selected
    }

    private func registeredPublicationBrowser(for folder: GoogleDrivePublicationFolder, connection: Connection,
                                             generation current: UUID) throws -> BrowserFolders {
        try check(generation: current)
        let location = folder.location
        guard folder.session == current, folder.accountBinding == connection.binding,
              let browser = browsers[location.browserID], browser.accountBinding == connection.binding,
              browser.pending == nil, let path = browser.paths[location.id], path.id == folder.trail.last?.id,
              path.ancestors.map(\.id) == folder.trail.dropLast().map(\.id) else { throw GoogleDriveFailure.changed }
        return browser
    }

    public func publishNewTextCopy(_ contents: TextDocumentValue, named name: String, in page: GoogleDriveFolderPage,
                                   history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.text(contents.encoded)
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(item, named: name, in: page, history: history) }
        return try await publishNewItem(item, named: name, on: page, history: history)
    }

    public func createFolder(named name: String, in page: GoogleDriveFolderPage,
                             history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(.folder, named: name, in: page, history: history) }
        return try await publishNewItem(.folder, named: name, on: page, history: history)
    }

    private func createSharedDriveItem(_ item: NewItem, named name: String, in page: GoogleDriveFolderPage,
                                       history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        return try await createSharedDriveItem(item, named: name, in: .init(read: read), live: live, history: history)
    }

    private func createSharedDriveItem(_ item: NewItem, named name: String, in folder: SharedDrivePublicationFolder,
                                       live: Connection, history: GoogleDriveCopyHistory,
                                       expectingFolderVersions: [String]? = nil,
                                       recordVerified: ((GoogleDriveCopyIntent, SharedDrivePublicationVerification) -> Void)? = nil)
        async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = folder.read
        let admitsFile = read.shown.page.canUploadFileToSharedDrive
        switch item {
        case .folder, .folderSource:
            guard folder.created == nil, read.shown.page.canCreateSharedDriveFolder else { throw GoogleDriveFailure.unsupportedItem }
        case .text(let bytes):
            guard folder.created == nil, admitsFile, bytes.count <= Self.maximumTextBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .localFile(let selected, _, _):
            guard folder.created == nil, admitsFile,
                  selected.byteCount <= GoogleDriveLocalUpload.maximumBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .folderChild(let selected, _, _, _):
            guard folder.created != nil, admitsFile,
                  selected.byteCount <= GoogleDriveLocalUpload.maximumBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .driveFile, .checkedFolder, .checkedFileCopy: throw GoogleDriveFailure.unsupportedItem
        }
        func inspectTarget() async throws -> SharedDriveObservation {
            let current = try await inspectSharedPublicationFolder(folder, grant: live.grant)
            guard current.canAddChildren, item.kind == .folder || current.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            return current
        }
        let before = try await inspectTarget()
        if let expectingFolderVersions, before.folderVersions != expectingFolderVersions { throw GoogleDriveFailure.changed }
        try await requireVacantSharedDriveName(name, in: read, grant: live.grant, folderID: folder.id)
        let data: Data?
        switch item {
        case .text(let bytes): data = bytes
        case .localFile(let selected, let fileSystem, let lifetime),
             .folderChild(let selected, _, let fileSystem, let lifetime):
            data = try await fileSystem.readGoogleDriveUpload(selected, retaining: lifetime)
        default: data = nil
        }
        try requireSharedDriveRead(read)
        let fileID = try await allocateFileID(grant: live.grant)
        try requireSharedDriveRead(read)
        guard !folder.trail.contains(where: { $0.id == fileID }) else { throw GoogleDriveFailure.changed }
        let bytes = data ?? Data()
        let intent = GoogleDriveCopyIntent(version: 2, id: UUID(), accountBinding: live.binding,
            folderID: folder.id, fileID: fileID, name: name, byteCount: bytes.count, digest: Data(SHA256.hash(data: bytes)),
            kind: item.kind, sharedDriveID: read.drive.id)
        let request = try Self.newItemRequest(intent, contents: data)
        return try await submitSharedDriveCreation(intent, in: folder, grant: live.grant, request: request,
                                                   history: history, recordVerified: recordVerified) {
            switch item {
            case .localFile(let selected, let fileSystem, let lifetime):
                try await fileSystem.validateGoogleDriveUpload(selected, retaining: lifetime)
            case .folderSource(let selection, let fileSystem, let lifetime),
                 .folderChild(_, let selection, let fileSystem, let lifetime):
                try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime)
            default: break
            }
            try await requireVacantSharedDriveName(name, in: read, grant: live.grant, folderID: folder.id)
            let ready = try await inspectTarget()
            guard ready.folderVersions == before.folderVersions else { throw GoogleDriveFailure.changed }
        }
    }

    private func inspectSharedPublicationFolder(_ folder: SharedDrivePublicationFolder, grant: Grant) async throws -> SharedDriveObservation {
        try requireSharedDriveRead(folder.read)
        let observed = try await inspectSharedDrive(folder.trail, grant: grant) { try requireSharedDriveRead(folder.read) }
        if let created = folder.created {
            let exact = try await publicationMetadata(created, grant: grant)
            try requireSharedDriveRead(folder.read)
            guard exact.matches(created), let version = exact.sharedDriveVersion, observed.folderVersions.last == version else {
                throw GoogleDriveFailure.changed
            }
        }
        return observed
    }

    private func submitSharedDriveCreation(_ intent: GoogleDriveCopyIntent, in folder: SharedDrivePublicationFolder, grant: Grant,
                                           request: URLRequest, history: GoogleDriveCopyHistory,
                                           recordVerified: ((GoogleDriveCopyIntent, SharedDrivePublicationVerification) -> Void)? = nil,
                                           revalidate: () async throws -> Void) async throws -> GoogleDriveCopyOutcome {
        let review = GoogleDriveCopyReview(intent: intent)
        let authorizedRequest = try authorized(request, grant: grant)
        let receipt = try await history.add(intent)
        do {
            try await revalidate()
            try requireSharedDriveRead(folder.read)
            guard grant.isCurrent else { throw GoogleDriveFailure.changed }
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notCreatedWithPendingRecord(review) }
            throw error
        }
        // The reserved file ID and marker are the only authority for a
        // possibly acknowledged output. A failing response never resubmits.
        _ = try? await transport.send(authorizedRequest, limit: 32 << 10)
        let verified: SharedDrivePublicationVerification
        do { verified = try await verifySharedDriveCreation(intent, in: folder, grant: grant) }
        catch { return .needsReview(review) }
        recordVerified?(intent, verified)
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }

    private func requireVacantSharedDriveName(_ name: String, in read: SharedDriveRead, grant: Grant, folderID: String? = nil) async throws {
        try requireSharedDriveRead(read)
        let parent = folderID ?? read.folder.id
        let predicate = "name = '\(Self.escapedQueryText(name))'"
        let response = try await listChildren(of: parent, constraints: [predicate], fields: Self.sharedDriveFileFacts,
            token: nil, grant: grant, sharedDriveID: read.drive.id)
        try requireSharedDriveRead(read)
        guard let returned = response.files, response.incompleteSearch != true, response.nextPageToken == nil else {
            throw GoogleDriveFailure.changed
        }
        let matches = try Self.checkedChildren(response, of: parent, access: .account, sharedDrive: read.drive.id) {
            $0.name.utf8.elementsEqual(name.utf8)
        }
        guard matches.count == returned.count else { throw GoogleDriveFailure.changed }
        guard matches.isEmpty else { throw GoogleDriveFailure.copyNameTaken }
    }

    private func verifySharedDriveCreation(_ intent: GoogleDriveCopyIntent, in folder: SharedDrivePublicationFolder, grant: Grant)
        async throws -> SharedDrivePublicationVerification {
        let read = folder.read
        try requireSharedDriveRead(read)
        try intent.validate()
        guard intent.sharedDriveID == read.drive.id, intent.folderID == folder.id,
              intent.accountBinding == read.connection.binding else { throw GoogleDriveFailure.changed }
        let before = try await inspectSharedPublicationFolder(folder, grant: grant)
        let version = try await verify(intent, grant: grant, generation: read.generation)
        let after = try await inspectSharedPublicationFolder(folder, grant: grant)
        guard before.folderVersions == after.folderVersions else { throw GoogleDriveFailure.changed }
        return .init(parentVersions: after.folderVersions, itemVersion: version)
    }

    public func createTextFile(named name: String, in page: GoogleDriveFolderPage,
                               history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.text(Data())
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(item, named: name, in: page, history: history) }
        return try await publishNewItem(item, named: name, on: page, history: history)
    }

    public func uploadLocalFile(_ selection: GoogleDriveLocalUpload, named name: String, in page: GoogleDriveFolderPage,
                                history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                retaining lifetime: (any Sendable)?,
                                requiringVacantName: Bool = false,
                                activeCloudRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.localFile(selection, fileSystem, lifetime)
        if page.isSharedDriveBrowser {
            guard activeCloudRoots == nil else { throw GoogleDriveFailure.unsupportedItem }
            return try await createSharedDriveItem(item, named: name, in: page, history: history)
        }
        return try await publishNewItem(item, named: name, on: page, history: history,
            uploadedBytes: uploadedBytes, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
    }

    public func uploadLocalFilesToSharedDrive(_ files: [GoogleDriveLocalUpload], in page: GoogleDriveFolderPage,
                                              history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                              retaining lifetime: (any Sendable)?,
                                              beforeFile: (@Sendable (Int) async throws -> Void)? = nil)
        async throws -> GoogleDriveFilesUploadOutcome {
        let names = files.map(\.name)
        guard (2...GoogleDriveLocalUpload.maximumGroupCount).contains(files.count),
              Set(names).count == names.count, names.allSatisfy(GoogleDriveCopyHistory.validName),
              files.allSatisfy({ $0.byteCount <= GoogleDriveLocalUpload.maximumBytes }) else {
            throw GoogleDriveFailure.localUploadUnavailable
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        guard read.shown.page.canUploadFileToSharedDrive else { throw GoogleDriveFailure.unsupportedItem }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let folder = SharedDrivePublicationFolder(read: read)
        for file in files {
            try await fileSystem.validateGoogleDriveUpload(file, retaining: lifetime)
            try requireSharedDriveRead(read)
        }
        let initial = try await inspectSharedPublicationFolder(folder, grant: live.grant)
        var versions = initial.folderVersions
        var outcomes: [GoogleDriveCopyOutcome] = []
        for (index, file) in files.enumerated() {
            do {
                try await beforeFile?(index)
                try requireSharedDriveRead(read)
                let result = try await createSharedDriveItem(.localFile(file, fileSystem, lifetime), named: file.name,
                    in: folder, live: live, history: history, expectingFolderVersions: versions,
                    recordVerified: { _, verified in versions = verified.parentVersions })
                outcomes.append(result)
                if case .created(_, _, false) = result { continue }
                break
            } catch {
                return .init(items: outcomes, interruption: error)
            }
        }
        return .init(items: outcomes, interruption: nil)
    }

    public func uploadLocalFile(_ selection: GoogleDriveLocalUpload, named name: String, in destination: GoogleDriveCopyDestination,
                                on page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                retaining lifetime: (any Sendable)?) async throws -> GoogleDriveCopyOutcome {
        guard let folder = destination.boundFolder, let shown = listing(for: page), shown.destination != nil,
              shown.current.browserLocation == folder.location else { throw GoogleDriveFailure.changed }
        return try await publishNewItem(.localFile(selection, fileSystem, lifetime), named: name,
            in: destination, history: history, shown: shown)
    }

    public func uploadLocalFolder(_ selection: GoogleDriveLocalFolderUpload, named name: String, in page: GoogleDriveFolderPage,
                                  history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                  retaining lifetime: (any Sendable)?, requiringVacantName: Bool = false,
                                  activeCloudRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                  filesVerified: (@Sendable (Int, Int) async -> Void)? = nil)
        async throws -> GoogleDriveFolderUploadOutcome {
        if page.isSharedDriveBrowser {
            guard selection.depth == 0 else { throw GoogleDriveFailure.localFolderUploadUnavailable }
            return try await uploadLocalFolderToSharedDrive(selection, named: name, in: page, history: history,
                using: fileSystem, retaining: lifetime, filesVerified: filesVerified)
        }
        guard page.canOpenChild, let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        guard selection.depth == 0 || shown.page.showsAccountDrive && containing.trail.count + 1 + selection.depth <= Self.maximumFolderDepth
        else { throw GoogleDriveFailure.localFolderUploadUnavailable }
        let current = generation
        try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime, excluding: try await activeCloudRoots?() ?? [])
        let target = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: current)
        var intent: GoogleDriveCopyIntent?
        let folder = try await publishNewItem(.folderSource(selection, fileSystem, lifetime), named: name, in: target,
            history: history, shown: shown, localUploadRoots: activeCloudRoots,
            requiringVacantName: requiringVacantName, recordVerified: { intent = $0 })
        func childDestination(_ intents: [GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination {
            try checkFolderSelection(shown, generation: current)
            let uploaded = GoogleDriveUploadedFolder(publications: intents, parent: containing)
            return try await observeUploadedFolderDestination(uploaded, shown: shown, generation: current)
        }
        if !selection.subfolders.isEmpty {
            return await finishNestedFolderUpload(folder, intent: intent, source: selection, filesVerified: filesVerified,
                in: shown, to: childDestination, history: history, using: fileSystem, retaining: lifetime,
                requiringVacantName: requiringVacantName, activeCloudRoots: activeCloudRoots)
        }
        return await finishFolderUpload(folder, intent: intent, files: selection.files, witness: (), filesVerified: filesVerified,
            publishChild: { _, file, intent, _ in
                let child = try await childDestination([intent])
                let outcome = try await publishNewItem(.folderChild(file, selection, fileSystem, lifetime), named: file.name,
                    in: child, history: history, shown: shown, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
                return (outcome, ())
            }, checkCreatedFolder: { _, intent, _ in _ = try await childDestination([intent]) })
    }

    public func copyFolderFromNextcloud(_ source: NextcloudFolderCopySource, named name: String, in page: GoogleDriveFolderPage,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.canReceiveConnectedCopy, source.destinationPage == page.id, source.maximumSubfolderDepth == 0,
              let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent) { index, deadline in
            if let index { return try await source.readFile(at: index, before: deadline, confirming: isCurrent) }
            try await source.validate(before: deadline, confirming: isCurrent)
            return nil
        }
        return try await copyCheckedFolder(copy, files: source.files.map(\.name), named: name, in: shown,
            to: containing, history: history, filesVerified: filesVerified)
    }

    public func copyFromOneDrive(_ source: OneDriveGoogleDriveCopy, named name: String, in page: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveConnectedCopyOutcome {
        guard page.canReceiveConnectedCopy, source.destinationPage == page.id, source.destinationItem == child?.id,
              GoogleDriveCopyHistory.validName(name),
              let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.changed
        }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent) { index, deadline in
            try await source.check(index, deadline, isCurrent)
        }
        if source.isFolder {
            guard child == nil, page.canReceiveConnectedFolderCopy(withSubfolders: source.containsSubfolders) else {
                throw GoogleDriveFailure.changed
            }
            return .folder(try await copyCheckedFolder(copy, files: source.files.map(\.name), named: name, in: shown,
                to: containing, history: history, filesVerified: filesVerified,
                subfolders: source.subfolders.map { ($0.name, $0.files.map(\.source)) }))
        }
        let active = generation
        try await copy.requireCurrent()
        if let child {
            guard page.allowsConnectedDropIntoFolder(child), let chosen = shown.page.items.first(where: { $0.id == child.id }),
                  let version = chosen.folderDownloadVersion else { throw GoogleDriveFailure.changed }
            let opened = try await openChildInSeparateBrowser(id: chosen.id, from: page)
            guard let location = opened.browserPath.last else { throw GoogleDriveFailure.changed }
            defer { closeBrowser(location.browserID) }
            try await copy.requireCurrent()
            try checkFolderSelection(shown, generation: active)
            guard opened.canReceiveConnectedCopy, let childListing = listing(for: opened),
                  let folder = capturePublicationFolder(in: opened) else { throw GoogleDriveFailure.changed }
            let destination = try await observePublicationDestination(folder)
            guard destination.fileID == chosen.id, destination.name.utf8.elementsEqual(chosen.name.utf8),
                  destination.version == version else { throw GoogleDriveFailure.changed }
            try checkFolderSelection(shown, generation: active)
            return .file(try await publishNewItem(.checkedFileCopy(copy, 0), named: name, in: destination,
                history: history, shown: childListing))
        }
        let destination = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: active)
        return .file(try await publishNewItem(.checkedFileCopy(copy, 0), named: name, in: destination,
            history: history, shown: shown))
    }

    public func duplicateFolder(_ review: GoogleDriveFolderCopyReview, named name: String, in page: GoogleDriveFolderPage,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.items.contains(where: { $0.id == review.original.itemID && page.allowsFolderDuplicate($0) })
        else { throw GoogleDriveFailure.changed }
        return try await copyPrivateFolder(review, named: name, from: page, to: page, history: history,
            confirming: isCurrent, filesVerified: filesVerified)
    }

    public func copyFolderToOtherBrowser(_ review: GoogleDriveFolderCopyReview, named name: String,
        from page: GoogleDriveFolderPage, to otherPage: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
        confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.items.contains(where: { $0.id == review.original.itemID && otherPage.allowsReceivingMyDriveFolderCopy($0, from: page) })
        else { throw GoogleDriveFailure.changed }
        return try await copyPrivateFolder(review, named: name, from: page, to: otherPage, history: history,
            confirming: isCurrent, filesVerified: filesVerified)
    }

    private func copyPrivateFolder(_ review: GoogleDriveFolderCopyReview, named name: String,
        from page: GoogleDriveFolderPage, to receiver: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
        confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)?) async throws -> GoogleDriveFolderUploadOutcome {
        let original = review.original
        guard original.pageID == page.id, review.destinationPage == receiver.id, original.generation == generation,
              let shown = listing(for: receiver), let containing = capturePublicationFolder(in: receiver),
              !containing.trail.contains(where: { $0.id == original.itemID }) else { throw GoogleDriveFailure.changed }
        guard GoogleDriveCopyHistory.validName(name), !review.requiresDifferentName || !original.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.invalidCopyName
        }
        let identifiers = Set(original.snapshot.files.map(\.id) + [original.itemID])
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent, sourceIDs: identifiers) { [self] index, deadline in
            try await checkPrivateFolderSource(original.snapshot, id: original.itemID, in: page,
                generation: original.generation, member: index, deadline: deadline,
                requiringCopyCapability: true, confirming: isCurrent)
        }
        return try await copyCheckedFolder(copy, files: original.snapshot.files.map(\.revision.name), named: name,
            in: shown, to: containing, history: history, filesVerified: filesVerified)
    }

    private func copyCheckedFolder(_ copy: CheckedCopy, files: [String], named name: String, in shown: FolderListing,
        to containing: GoogleDrivePublicationFolder, history: GoogleDriveCopyHistory,
        filesVerified: (@Sendable (Int, Int) async -> Void)?,
        subfolders: [(name: String, members: [Int])] = []) async throws -> GoogleDriveFolderUploadOutcome {
        let current = generation
        try checkFolderSelection(shown, generation: current)
        try await copy.requireCurrent()
        let target = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: current)
        var intent: GoogleDriveCopyIntent?
        let folder = try await publishNewItem(.checkedFolder(copy), named: name, in: target, history: history,
            shown: shown, recordVerified: { intent = $0 })
        func destination(_ trail: [GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination {
            try await copy.requireCurrent()
            return try await observeUploadedFolderDestination(.init(publications: trail, parent: containing),
                shown: shown, generation: current)
        }
        func upload(_ members: [Int], in group: GoogleDriveCopyOutcome, intent: GoogleDriveCopyIntent?,
                    below parents: [GoogleDriveCopyIntent], reporting offset: Int) async -> GoogleDriveFolderUploadOutcome {
            await finishFolderUpload(group, intent: intent, files: members, witness: (),
                filesVerified: { count, _ in await filesVerified?(offset + count, files.count) },
                publishChild: { _, index, intent, _ in
                    let child = try await destination(parents + [intent])
                    let outcome = try await publishNewItem(.checkedFileCopy(copy, index), named: files[index],
                        in: child, history: history, shown: shown)
                    return (outcome, ())
                }, checkCreatedFolder: { _, intent, _ in
                    _ = try await destination(parents + [intent])
                    try await copy.validate()
                })
        }
        guard !subfolders.isEmpty else { return await upload(Array(files.indices), in: folder, intent: intent, below: [], reporting: 0) }
        var completed = 0, foldersCompleted = 0
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption? = nil) -> GoogleDriveFolderUploadOutcome {
            .init(folder: folder, filesVerified: completed, totalFiles: files.count, interruption: interruption,
                subfoldersVerified: foldersCompleted, totalSubfolders: subfolders.count)
        }
        guard case .created(_, _, false) = folder, let intent else { return result() }
        let nested = Set(subfolders.flatMap(\.members))
        let direct = await upload(files.indices.filter { !nested.contains($0) }, in: folder, intent: intent, below: [], reporting: 0)
        completed = direct.filesVerified
        if let interruption = direct.interruption { return result(interruption) }
        do {
            for child in subfolders {
                let parent = try await destination([intent])
                var childIntent: GoogleDriveCopyIntent?
                let outcome = try await publishNewItem(.checkedFolder(copy), named: child.name, in: parent,
                    history: history, shown: shown, recordVerified: { childIntent = $0 })
                guard case .created(_, _, let pending) = outcome, let childIntent else { return result(.checkChildActivity) }
                foldersCompleted += 1
                guard !pending else { return result(.checkChildActivity) }
                let content = await upload(child.members, in: outcome, intent: childIntent, below: [intent], reporting: completed)
                completed += content.filesVerified
                if let interruption = content.interruption { return result(interruption) }
                if child.members.isEmpty { _ = try await destination([intent, childIntent]) }
            }
            try await copy.validate()
            _ = try await destination([intent])
            return result()
        } catch {
            return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
        }
    }

    private func uploadLocalFolderToSharedDrive(_ selection: GoogleDriveLocalFolderUpload, named name: String, in page: GoogleDriveFolderPage,
                                               history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                               retaining lifetime: (any Sendable)?, filesVerified: (@Sendable (Int, Int) async -> Void)?)
        async throws -> GoogleDriveFolderUploadOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        let shown = read.shown.page
        guard shown.canOpenChild, shown.canCreateSharedDriveFolder, shown.canUploadFileToSharedDrive else {
            throw GoogleDriveFailure.unsupportedItem
        }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime)
        try requireSharedDriveRead(read)
        var intent: GoogleDriveCopyIntent?
        var expectedFolderVersions: [String] = []
        let folder = try await createSharedDriveItem(.folderSource(selection, fileSystem, lifetime), named: name,
            in: .init(read: read), live: live, history: history, recordVerified: { verifiedIntent, verified in
                intent = verifiedIntent
                expectedFolderVersions = verified.parentVersions + [verified.itemVersion]
            })
        return await finishFolderUpload(folder, intent: intent, files: selection.files,
            witness: expectedFolderVersions, filesVerified: filesVerified,
            publishChild: { session, file, intent, versions in
                try await session.publishSharedDriveFolderChild(.folderChild(file, selection, fileSystem, lifetime), named: file.name,
                    in: .init(read: read, created: intent), live: live, history: history, expectingFolderVersions: versions)
            }, checkCreatedFolder: { session, intent, versions in
                let current = try await session.inspectSharedPublicationFolder(.init(read: read, created: intent), grant: live.grant)
                guard current.folderVersions == versions else { throw GoogleDriveFailure.changed }
            })
    }

    private func publishSharedDriveFolderChild(_ item: NewItem, named name: String, in folder: SharedDrivePublicationFolder,
        live: Connection, history: GoogleDriveCopyHistory, expectingFolderVersions versions: [String]) async throws
        -> (GoogleDriveCopyOutcome, [String]) {
        var nextVersions = versions
        let outcome = try await createSharedDriveItem(item, named: name, in: folder, live: live, history: history,
            expectingFolderVersions: versions, recordVerified: { _, verified in nextVersions = verified.parentVersions })
        return (outcome, nextVersions)
    }

    private func finishFolderUpload<File: Sendable, Witness: Sendable>(_ folder: GoogleDriveCopyOutcome,
        intent: GoogleDriveCopyIntent?, files: [File], witness initialWitness: Witness,
        filesVerified: (@Sendable (Int, Int) async -> Void)?,
        publishChild: (isolated GoogleDriveSession, File, GoogleDriveCopyIntent, Witness) async throws -> (GoogleDriveCopyOutcome, Witness),
        checkCreatedFolder: (isolated GoogleDriveSession, GoogleDriveCopyIntent, Witness) async throws -> Void)
        async -> GoogleDriveFolderUploadOutcome {
        let total = files.count
        var completed = 0
        var witness = initialWitness
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption? = nil) -> GoogleDriveFolderUploadOutcome {
            .init(folder: folder, filesVerified: completed, totalFiles: total, interruption: interruption)
        }
        // A publication needing review stops this group before any body can
        // be sent to a newly created folder.
        guard case .created(_, _, false) = folder, let intent else { return result() }
        if total > 0 { await filesVerified?(0, total) }
        for file in files {
            do {
                let (outcome, nextWitness) = try await publishChild(self, file, intent, witness)
                witness = nextWitness
                switch outcome {
                case .created(_, _, let privatePending):
                    completed += 1
                    await filesVerified?(completed, total)
                    if privatePending { return result(.checkChildActivity) }
                case .needsReview, .notCreatedWithPendingRecord: return result(.checkChildActivity)
                }
            } catch {
                return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
            }
        }
        if total > 0 {
            do {
                try await checkCreatedFolder(self, intent, witness)
            } catch {
                return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
            }
        }
        return result()
    }

    private func finishNestedFolderUpload(_ root: GoogleDriveCopyOutcome, intent: GoogleDriveCopyIntent?,
        source: GoogleDriveLocalFolderUpload, filesVerified: (@Sendable (Int, Int) async -> Void)?, in shown: FolderListing,
        to destination: ([GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination, history: GoogleDriveCopyHistory,
        using fileSystem: LocalFileSystem, retaining lifetime: (any Sendable)?, requiringVacantName: Bool,
        activeCloudRoots: (@MainActor @Sendable () throws -> [URL])?) async -> GoogleDriveFolderUploadOutcome {
        let total = source.fileNames.count, subfolderTotal = source.subfolderNames.count
        var completed = 0, subfoldersCompleted = 0
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption?) -> GoogleDriveFolderUploadOutcome {
            .init(folder: root, filesVerified: completed, totalFiles: total, interruption: interruption,
                subfoldersVerified: subfoldersCompleted, totalSubfolders: subfolderTotal)
        }
        guard case .created(_, _, false) = root, let intent else { return result(nil) }

        func populate(_ current: GoogleDriveLocalFolderUpload, in trail: [GoogleDriveCopyIntent],
                      isolation: isolated GoogleDriveSession) async throws
            -> GoogleDriveFolderUploadOutcome.Interruption? {
            for file in current.files {
                let target = try await destination(trail)
                let outcome = try await publishNewItem(.folderChild(file, source, fileSystem, lifetime), named: file.name,
                    in: target, history: history, shown: shown, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
                guard case .created(_, _, let pending) = outcome else { return .checkChildActivity }
                completed += 1
                await filesVerified?(completed, total)
                if pending { return .checkChildActivity }
            }
            for subfolder in current.subfolders {
                let target = try await destination(trail)
                var receipt: GoogleDriveCopyIntent?
                let outcome = try await publishNewItem(.folderSource(source, fileSystem, lifetime), named: subfolder.name,
                    in: target, history: history, shown: shown, localUploadRoots: activeCloudRoots,
                    requiringVacantName: requiringVacantName, recordVerified: { receipt = $0 })
                guard case .created(_, _, let pending) = outcome, let receipt else { return .checkChildActivity }
                subfoldersCompleted += 1
                if pending { return .checkChildActivity }
                if let interrupted = try await populate(subfolder, in: trail + [receipt], isolation: isolation) { return interrupted }
            }
            _ = try await destination(trail)
            return nil
        }

        if total > 0 { await filesVerified?(0, total) }
        do {
            let interruption = try await populate(source, in: [intent], isolation: self)
            return result(interruption)
        } catch {
            return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
        }
    }

    public func duplicateFile(id: String, named name: String, in page: GoogleDriveFolderPage,
                              history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser { return try await copySharedDriveFile(id: id, named: name, from: page, history: history) }
        guard let connection else { throw GoogleDriveFailure.unsupportedItem }
        let source = try itemForRead(id: id, in: page, connection: connection)
        guard source.item.canDuplicateFile, !source.item.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await publishNewItem(.driveFile(source), named: name, on: page, history: history)
    }

    private func copySharedDriveFile(id: String, named name: String, from page: GoogleDriveFolderPage,
                                     to otherPage: GoogleDriveFolderPage? = nil, history: GoogleDriveCopyHistory,
                                     requireCurrentPanes: () async throws -> Void = {}) async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let source = try beginSharedDriveItemRead(id: id, in: page)
        let scope = source.scope
        defer { finishSharedDriveRead(scope) }
        guard scope.shown.page.namePrefix == nil, !scope.shown.page.starredOnly,
              source.selected.canDuplicateFile,
              let revision = source.selected.storedRevision(inSharedDrive: scope.drive.id),
              let data = source.selected.downloadableRevision, let digest = data.digest else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let target: SharedDriveRead
        if let otherPage {
            guard otherPage.allowsReceivingSharedDriveCopy(from: scope.shown.page) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            target = try beginSharedDriveRead(in: otherPage)
        } else {
            target = scope
        }
        defer {
            if otherPage != nil { finishSharedDriveRead(target) }
            if pending == scope.attempt { pending = nil }
        }
        guard target.shown.page.canUploadFileToSharedDrive, target.drive.id == scope.drive.id,
              target.folder.id != scope.folder.id || !source.selected.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        pending = scope.attempt
        let live = try await prepareConnection(scope.connection, generation: scope.generation)
        let destination = SharedDrivePublicationFolder(read: target)

        func requireBothPages() throws {
            try requireSharedDriveRead(scope)
            try requireSharedDriveRead(target)
            try Task.checkCancellation()
        }

        func checkSource() async throws -> SharedDriveObservation {
            let folder = try await inspectSharedDrive(scope.shown.route.trail, grant: live.grant, requireAttempt: requireBothPages)
            guard folder.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            let selected = try await observeSharedDriveItem(source, grant: live.grant,
                fields: Self.sharedDriveFileFacts + ",headRevisionId,sha256Checksum,capabilities(canCopy,canDownload)")
            guard selected.canDuplicateFile, selected.storedRevision(inSharedDrive: scope.drive.id) == revision,
                  selected.downloadableRevision == data else { throw GoogleDriveFailure.changed }
            return folder
        }

        func checkDestination() async throws -> SharedDriveObservation {
            let folder = try await inspectSharedPublicationFolder(destination, grant: live.grant)
            guard folder.canAddChildren, folder.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            return folder
        }

        try await requireCurrentPanes()
        try requireBothPages()
        let before = try await checkSource()
        let targetBefore = if scope.browserID != target.browserID { try await checkDestination() } else { before }
        guard targetBefore.canAddChildren else { throw GoogleDriveFailure.authorizationRefused }
        try await requireVacantSharedDriveName(name, in: target, grant: live.grant)
        let newID = try await allocateFileID(grant: live.grant)
        try requireBothPages()
        guard newID != id, !scope.shown.route.trail.contains(where: { $0.id == newID }),
              !destination.trail.contains(where: { $0.id == newID }) else { throw GoogleDriveFailure.changed }
        let intent = GoogleDriveCopyIntent(version: 2, id: scope.attempt, accountBinding: live.binding,
            folderID: target.folder.id, fileID: newID, name: name, byteCount: data.byteCount, digest: digest, kind: .file,
            sharedDriveID: scope.drive.id)
        var request = URLRequest(url: Self.driveURL("/drive/v3/files/" + id + "/copy", query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "copyComments", value: "false"),
            .init(name: "ignoreDefaultVisibility", value: "true"), .init(name: "fields", value: "id")
        ]))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": newID, "name": name,
            "parents": [target.folder.id], "appProperties": [Self.copyMarker: intent.id.uuidString]])
        return try await submitSharedDriveCreation(intent, in: destination, grant: live.grant, request: request, history: history) {
            try await requireVacantSharedDriveName(name, in: target, grant: live.grant)
            let current = try await checkSource()
            let receiving = if scope.browserID != target.browserID { try await checkDestination() } else { current }
            guard receiving.canAddChildren, current.folderVersions == before.folderVersions,
                  receiving.folderVersions == targetBefore.folderVersions else { throw GoogleDriveFailure.changed }
            try await requireCurrentPanes()
            try requireBothPages()
        }
    }

    /// Create a verified new file in a second checked browser. The original
    /// and receiving page each retain their own provider route and lifetime.
    public func copyFileToOtherBrowser(id: String, named name: String, from page: GoogleDriveFolderPage,
                                       to otherPage: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
                                       requireCurrentPanes: @escaping @Sendable () async throws -> Void) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser {
            return try await copySharedDriveFile(id: id, named: name, from: page, to: otherPage, history: history,
                                                 requireCurrentPanes: requireCurrentPanes)
        }
        guard let connection, let from = page.browserPath.last, let to = otherPage.browserPath.last,
              from.browserID != to.browserID, let target = listing(for: otherPage), target.destination != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let source = try itemForRead(id: id, in: page, connection: connection)
        guard source.item.canDuplicateFile, let origin = source.folder?.current else { throw GoogleDriveFailure.unsupportedItem }
        if origin.id == target.current.id, source.item.name.utf8.elementsEqual(name.utf8) {
            throw GoogleDriveFailure.invalidCopyName
        }
        return try await publishNewItem(.driveFile(source, requireCurrentPanes: requireCurrentPanes),
            named: name, on: otherPage, history: history)
    }

    /// Copy one stored file across two account grants. Only the receiving
    /// session gets publication authority. The source supplies checked bytes.
    public func copyFileToOtherAccount(id: String, named name: String, from page: GoogleDriveFolderPage,
        to otherPage: GoogleDriveFolderPage, using receiver: GoogleDriveSession, history: GoogleDriveCopyHistory,
        confirming currentPanes: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveCopyOutcome {
        guard receiver !== self, pending == nil, let captured = connection, captured.grant.access == .account,
              page.showsAccountDrive, !page.isSharedDriveBrowser, !page.isAccountCollection,
              page.namePrefix == nil, !page.starredOnly, otherPage.canReceiveConnectedCopy,
              otherPage.reconnectIdentity != page.reconnectIdentity else { throw GoogleDriveFailure.unsupportedItem }
        let source = try itemForRead(id: id, in: page, connection: captured)
        guard source.item.canDuplicateFile, source.folder?.current.browserLocation != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let expected = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: currentPanes, sourceIDs: [id]) { [self] index, deadline in
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, await currentPanes() else { throw GoogleDriveFailure.changed }
            return try await readAcrossAccounts(source, connection: captured, generation: expected, reading: index != nil)
        }
        try await copy.requireCurrent()
        return try await receiver.receiveAcrossAccounts(copy, account: captured.account, named: name, in: otherPage, history: history)
    }

    private func readAcrossAccounts(_ source: FileReadSelection, connection captured: Connection, generation expected: UUID,
                                    reading: Bool) async throws -> Data? {
        let active = try await prepareConnection(captured, generation: expected)
        try await validateBrowserRoute(source.folder, connection: active, generation: expected)
        let checked = try await checkedDuplicateSource(source, grant: active.grant, generation: expected)
        guard reading else { return nil }
        let (body, fresh) = try await readBlob(checked, for: source, grant: active.grant, generation: expected,
            maximum: GoogleDriveLocalUpload.maximumBytes)
        guard fresh.canDuplicateFile else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(source.folder, connection: active, generation: expected)
        return body
    }

    private func receiveAcrossAccounts(_ copy: CheckedCopy, account sourceAccount: String, named name: String,
                                       in page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard let connection, connection.grant.access == .account, connection.account != sourceAccount,
              page.reconnectIdentity?.binding == connection.binding, page.canReceiveConnectedCopy
        else { throw GoogleDriveFailure.accountChanged }
        return try await publishNewItem(.checkedFileCopy(copy, 0), named: name, on: page, history: history, requiringVacantName: true)
    }

    public func observeMove(id: String, from page: GoogleDriveFolderPage,
                            to otherPage: GoogleDriveFolderPage) async throws -> GoogleDriveMoveSelection {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        let pair = try movePair(id: id, from: page, to: otherPage, connection: captured, generation: current)
        let intent = GoogleDriveMoveIntent(id: attempt, accountBinding: captured.binding, item: pair.item,
            sourceTrail: pair.source.map(\.id), destinationTrail: pair.destination.map(\.id))
        try intent.validate()
        offeredMove = nil
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let baseline = try await observeMoveBaseline(intent, pair: pair, connection: live)
        _ = try movePair(id: id, from: page, to: otherPage, connection: live, generation: current)
        try Task.checkCancellation()
        let reviewed = GoogleDriveMoveIntent(id: attempt, accountBinding: captured.binding, item: pair.item,
            sourceTrail: intent.sourceTrail, destinationTrail: intent.destinationTrail, folderContents: baseline.contents)
        try reviewed.validate()
        offeredMove = attempt
        return .init(intent: reviewed, sourceVersion: baseline.source, destinationVersion: baseline.destination,
                     sourcePage: page.id, destinationPage: otherPage.id, session: current)
    }

    public func moveItemToOtherBrowser(_ selection: GoogleDriveMoveSelection, from page: GoogleDriveFolderPage,
                                       to otherPage: GoogleDriveFolderPage, history: GoogleDriveMoveHistory,
                                       requireCurrentPanes: @escaping @Sendable () async throws -> Void) async throws -> GoogleDriveMoveOutcome {
        let intent = selection.intent, current = selection.session
        guard pending == nil, let captured = connection, captured.binding == intent.accountBinding,
              offeredMove == intent.id, page.id == selection.sourcePage, otherPage.id == selection.destinationPage else {
            throw GoogleDriveFailure.changed
        }
        let pair = try movePair(id: intent.item.id, from: page, to: otherPage, connection: captured, generation: current)
        guard pair.item == intent.item, pair.source.map(\.id) == intent.sourceTrail, pair.destination.map(\.id) == intent.destinationTrail,
              let source = intent.sourceTrail.last, let destination = intent.destinationTrail.last else { throw GoogleDriveFailure.changed }
        offeredMove = nil
        pending = intent.id
        defer { if pending == intent.id { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: [
            .init(name: "addParents", value: destination), .init(name: "removeParents", value: source),
            .init(name: "fields", value: "id,parents,version")
        ]))
        request.httpMethod = "PATCH"
        let authorizedRequest = try authorized(request, grant: live.grant)
        try await requireCurrentPanes()
        _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
        let receipt = try await history.add(intent)
        do {
            let baseline = try await observeMoveBaseline(intent, pair: pair, connection: live)
            guard baseline.source == selection.sourceVersion, baseline.destination == selection.destinationVersion,
                  baseline.contents == intent.folderContents, live.grant.isCurrent else { throw GoogleDriveFailure.changed }
            try await requireCurrentPanes()
            _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
            try Task.checkCancellation()
        } catch {
            if await Self.moveRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }
        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            try await requireCurrentPanes()
            _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
            return try await verifyRecordedMove(receipt, in: page, connection: live, generation: current, history: history,
                checkingFolderContents: intent.item.isFolder)
        } catch { return .needsReview }
    }

    public func verifyMove(_ review: GoogleDriveMoveReview, in page: GoogleDriveFolderPage,
                           history: GoogleDriveMoveHistory) async throws -> GoogleDriveMoveOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let current = generation, attempt = UUID()
        try requireMoveReviewVisit(review.intent, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        return try await verifyRecordedMove(receipt, in: page, connection: live, generation: current, history: history)
    }

    private func verifyRecordedMove(_ receipt: GoogleDriveMoveHistory.Reservation, in page: GoogleDriveFolderPage,
                                    connection: Connection, generation current: UUID, history: GoogleDriveMoveHistory,
                                    checkingFolderContents: Bool = false)
        async throws -> GoogleDriveMoveOutcome {
        let intent = receipt.intent
        try requireMoveReviewVisit(intent, in: page, connection: connection, generation: current)
        _ = try await observeMoveFolders(intent, connection: connection)
        let item = try await metadata(intent.item.id, grant: connection.grant, for: .paneMove)
        try await requirePrivateMoveItem(item, connection: connection)
        if checkingFolderContents || intent.folderContents != nil {
            let observed = try await observeMoveFolderContents(item, connection: connection)
            guard observed?.count == intent.folderContents?.count,
                  observed?.contentsDigest == intent.folderContents?.contentsDigest else { return .needsReview }
            if intent.folderContents != nil { _ = try await observeMoveFolders(intent, connection: connection) }
        }
        try requireMoveReviewVisit(intent, in: page, connection: connection, generation: current)
        try Task.checkCancellation()
        guard let revision = item.renameObservation(), revision.identifiesSameItem(as: intent.item),
              revision.name.utf8.elementsEqual(intent.item.name.utf8), revision.version >= intent.item.version,
              let source = intent.sourceTrail.last, let target = intent.destinationTrail.last else { return .needsReview }
        if item.isChild(of: source) { return .originalFolderVisible }
        guard item.isChild(of: target), revision.version > intent.item.version else { return .needsReview }
        return .destinationVisible(privateRecordPending: await Self.moveRecordRemains(receipt, history: history))
    }

    private static func moveRecordRemains(_ receipt: GoogleDriveMoveHistory.Reservation, history: GoogleDriveMoveHistory) async -> Bool {
        let job = Task.detached(priority: .utility) { try await history.retire(receipt) }
        return (try? await job.value) == nil
    }

    private struct MovePair {
        let item: GoogleDriveItemRevision
        let source: [FolderComponent]
        let destination: [FolderComponent]
    }

    private func movePair(id: String, from page: GoogleDriveFolderPage, to otherPage: GoogleDriveFolderPage,
                          connection: Connection, generation current: UUID) throws -> MovePair {
        let source = try moveVisit(page, connection: connection, generation: current)
        let target = try moveVisit(otherPage, connection: connection, generation: current)
        guard source.current.id != target.current.id, source.current.browserLocation?.browserID != target.current.browserLocation?.browserID,
              source.destination != nil, target.destination != nil,
              let item = source.page.items.first(where: { $0.id == id })?.moveWitness else { throw GoogleDriveFailure.unsupportedItem }
        let origin = source.ancestors + [source.current], destination = target.ancestors + [target.current]
        guard !destination.contains(where: { $0.id == item.id }),
              !item.isFolder || !source.page.isIncomplete && !target.page.isIncomplete else { throw GoogleDriveFailure.unsupportedItem }
        return .init(item: item, source: origin, destination: destination)
    }

    private func moveVisit(_ page: GoogleDriveFolderPage, connection: Connection, generation current: UUID) throws -> FolderListing {
        _ = try requireConnection(connection.binding, generation: current)
        guard page.showsAccountDrive, !page.isAccountCollection, !page.isSharedDriveBrowser,
              page.namePrefix == nil, !page.starredOnly else { throw GoogleDriveFailure.unsupportedItem }
        guard let shown = listing(for: page), let location = shown.current.browserLocation,
              let browser = browsers[location.browserID], browser.accountBinding == connection.binding, browser.selectedParent == nil else {
            throw GoogleDriveFailure.changed
        }
        try checkFolderSelection(shown, generation: current)
        return shown
    }

    private func requireMoveReviewVisit(_ intent: GoogleDriveMoveIntent, in page: GoogleDriveFolderPage,
                                        connection: Connection, generation current: UUID) throws {
        guard intent.accountBinding == connection.binding else { throw GoogleDriveFailure.accountChanged }
        let shown = try moveVisit(page, connection: connection, generation: current)
        let trail = (shown.ancestors + [shown.current]).map(\.id)
        guard trail == intent.sourceTrail || trail == intent.destinationTrail else { throw GoogleDriveFailure.changed }
    }

    private func observeMoveBaseline(_ intent: GoogleDriveMoveIntent, pair: MovePair, connection: Connection)
        async throws -> (source: String, destination: String, contents: GoogleDriveMoveIntent.FolderContents?) {
        let folders = try await observeMoveFolders(intent, connection: connection)
        guard let source = pair.source.last, let target = pair.destination.last,
              (pair.source + pair.destination).allSatisfy({ prior in
                  folders[prior.id]?.name.utf8.elementsEqual(prior.name.utf8) == true
              }), let origin = folders[source.id], let receiver = folders[target.id],
              let originalVersion = origin.sharedDriveVersion, let targetVersion = receiver.sharedDriveVersion,
              origin.capabilities?.canRemoveChildren == true, receiver.canCreateDraft else {
            throw GoogleDriveFailure.authorizationRefused
        }
        do { try await requireVacantOwnedItemName(intent.item.name, in: target.id, grant: connection.grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.moveNameTaken }
        let item = try await metadata(intent.item.id, grant: connection.grant, for: .paneMove)
        guard item.isChild(of: source.id), item.moveObservation == intent.item,
              item.name.utf8.elementsEqual(intent.item.name.utf8) else { throw GoogleDriveFailure.changed }
        try await requirePrivateMoveItem(item, connection: connection)
        let contents = item.isFolder ? try await observeMoveFolderContents(item, connection: connection) : nil
        if contents != nil {
            let finalFolders = try await observeMoveFolders(intent, connection: connection)
            guard (pair.source + pair.destination).allSatisfy({ component in
                let folder = finalFolders[component.id]
                return folder?.name.utf8.elementsEqual(component.name.utf8) == true
                    && folder?.sharedDriveVersion == folders[component.id]?.sharedDriveVersion
            }), finalFolders[source.id]?.capabilities?.canRemoveChildren == true,
               finalFolders[target.id]?.canCreateDraft == true else { throw GoogleDriveFailure.changed }
            do { try await requireVacantOwnedItemName(intent.item.name, in: target.id, grant: connection.grant) }
            catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.moveNameTaken }
        }
        return (originalVersion, targetVersion, contents)
    }

    private func observeMoveFolderContents(_ folder: Metadata, connection: Connection)
        async throws -> GoogleDriveMoveIntent.FolderContents? {
        guard folder.isFolder, folder.capabilities?.canListChildren == true, let observed = folder.renameObservation() else {
            throw GoogleDriveFailure.moveFolderNotEmpty
        }
        let ids = try await moveFolderChildIDs(folder.id, connection: connection)
        var members: [GoogleDriveItemRevision] = []
        for start in stride(from: 0, to: ids.count, by: 4) {
            try Task.checkCancellation()
            let batch = ids[start..<min(start + 4, ids.count)]
            try await withThrowingTaskGroup(of: GoogleDriveItemRevision.self) { group in
                for id in batch {
                    group.addTask { try await self.checkedMoveFolderMember(id, in: folder.id, connection: connection) }
                }
                for try await member in group { members.append(member) }
            }
        }
        if !ids.isEmpty, try await moveFolderChildIDs(folder.id, connection: connection) != ids {
            throw GoogleDriveFailure.changed
        }
        let checked = try await metadata(folder.id, grant: connection.grant, for: .paneMove)
        guard checked.renameObservation() == observed, checked.parents == folder.parents,
              checked.name.utf8.elementsEqual(observed.name.utf8), checked.shared == false,
              checked.inheritedPermissionsDisabled == false, checked.capabilities?.canListChildren == true,
              checked.capabilities?.canMoveItemWithinDrive == folder.capabilities?.canMoveItemWithinDrive else {
            throw GoogleDriveFailure.changed
        }
        return members.isEmpty ? nil : try .init(members: members)
    }

    private func moveFolderChildIDs(_ folder: String, connection: Connection) async throws -> [String] {
        struct Inventory: Decodable {
            struct Child: Decodable { let id: String }
            let files: [Child]
            let nextPageToken: String?
            let incompleteSearch: Bool?
        }
        let limit = GoogleDriveMoveIntent.FolderContents.maximumFiles
        // Include trashed children, which are ineligible for the move.
        let url = Self.driveURL("/drive/v3/files", query: [
            .init(name: "q", value: "'\(folder)' in parents"), .init(name: "spaces", value: "drive"),
            .init(name: "fields", value: "nextPageToken,incompleteSearch,files(id)"), .init(name: "pageSize", value: String(limit + 1))
        ])
        let data = try await send(url, grant: connection.grant, limit: 4_096)
        guard let reply = try? JSONDecoder().decode(Inventory.self, from: data), reply.files.count <= limit,
              reply.nextPageToken == nil, reply.incompleteSearch != true else { throw GoogleDriveFailure.moveFolderNotEmpty }
        let ids = reply.files.map(\.id)
        guard Set(ids).count == ids.count, ids.allSatisfy({ $0 != folder && GoogleDriveDesktopPicker.validFileID($0) })
        else { throw GoogleDriveFailure.moveFolderNotEmpty }
        return ids.sorted()
    }

    private func checkedMoveFolderMember(_ id: String, in folder: String, connection: Connection) async throws -> GoogleDriveItemRevision {
        let item: Metadata
        do { item = try await metadata(id, grant: connection.grant, for: .paneMove) }
        catch GoogleDriveFailure.unsupportedItem { throw GoogleDriveFailure.moveFolderNotEmpty }
        guard item.isChild(of: folder), !item.isFolder, item.explicitlyTrashed != true,
              let revision = item.renameObservation() else { throw GoogleDriveFailure.moveFolderNotEmpty }
        try await requirePrivateMoveItem(item, connection: connection)
        let after = try await metadata(id, grant: connection.grant, for: .paneMove)
        guard after.isChild(of: folder), after.renameObservation() == revision, after.shared == false, after.explicitlyTrashed != true,
              after.name.utf8.elementsEqual(revision.name.utf8) else { throw GoogleDriveFailure.changed }
        return revision
    }

    private func observeMoveFolders(_ intent: GoogleDriveMoveIntent, connection: Connection) async throws -> [String: Metadata] {
        try intent.validate()
        let root = try await metadata("root", grant: connection.grant, for: .paneMove, resolvingAccountRoot: true)
        guard root.id == intent.sourceTrail.first, root.isFolder else { throw GoogleDriveFailure.changed }
        try await requirePrivateMoveItem(root, connection: connection)
        var observed = [root.id: root]
        for trail in [intent.sourceTrail, intent.destinationTrail] {
            for (parent, id) in zip(trail, trail.dropFirst()) {
                try Task.checkCancellation()
                if let folder = observed[id] {
                    guard folder.isChild(of: parent) else { throw GoogleDriveFailure.changed }
                    continue
                }
                let folder = try await metadata(id, grant: connection.grant, for: .paneMove)
                guard folder.isFolder, folder.isChild(of: parent) else { throw GoogleDriveFailure.changed }
                try await requirePrivateMoveItem(folder, connection: connection)
                observed[id] = folder
            }
        }
        return observed
    }

    private struct MovePermissions: Decodable {
        struct Permission: Decodable {
            let id: String
            let type: String
            let role: String
            let deleted: Bool?
            let view: String?
            let pendingOwner: Bool?
        }
        let permissions: [Permission]
        let nextPageToken: String?
    }

    private func requirePrivateMoveItem(_ item: Metadata, connection: Connection) async throws {
        guard item.shared == false, item.ownedByMe == true, item.driveId == nil,
              !item.isFolder || item.inheritedPermissionsDisabled == false else { throw GoogleDriveFailure.moveSharingUnconfirmed }
        let url = Self.driveURL("/drive/v3/files/\(item.id)/permissions", query: [
            .init(name: "fields", value: "permissions(id,type,role,deleted,view,pendingOwner),nextPageToken"),
            .init(name: "pageSize", value: "2"), .init(name: "includePermissionsForView", value: "published")
        ])
        let data = try await send(url, grant: connection.grant, limit: 4_096)
        guard let result = try? JSONDecoder().decode(MovePermissions.self, from: data),
              result.nextPageToken == nil, result.permissions.count == 1, let owner = result.permissions.first,
              owner.type == "user", owner.role == "owner", owner.id == connection.account,
              owner.deleted != true, owner.view == nil, owner.pendingOwner != true else { throw GoogleDriveFailure.moveSharingUnconfirmed }
    }

    private func publishNewItem(_ item: NewItem, named name: String, on page: GoogleDriveFolderPage,
                                history: GoogleDriveCopyHistory,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                requiringVacantName: Bool = false) async throws -> GoogleDriveCopyOutcome {
        guard let shown = listing(for: page), let destination = shown.destination else { throw GoogleDriveFailure.unsupportedItem }
        return try await publishNewItem(item, named: name, in: destination, history: history, shown: shown,
            uploadedBytes: uploadedBytes, localUploadRoots: localUploadRoots, requiringVacantName: requiringVacantName)
    }

    private struct CheckedCopy: Sendable {
        let deadline: ContinuousClock.Instant
        let isCurrent: @MainActor @Sendable () -> Bool
        let sourceIDs: Set<String>
        let recheck: @Sendable (Int?, ContinuousClock.Instant) async throws -> Data?

        init(deadline: ContinuousClock.Instant, isCurrent: @escaping @MainActor @Sendable () -> Bool,
             sourceIDs: Set<String> = [], recheck: @escaping @Sendable (Int?, ContinuousClock.Instant) async throws -> Data?) {
            self.deadline = deadline
            self.isCurrent = isCurrent
            self.sourceIDs = sourceIDs
            self.recheck = recheck
        }

        func requireCurrent() async throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, await isCurrent() else { throw GoogleDriveFailure.changed }
        }

        func validate() async throws {
            _ = try await recheck(nil, deadline)
        }

        func readFile(_ index: Int) async throws -> Data {
            guard let bytes = try await recheck(index, deadline) else { throw GoogleDriveFailure.changed }
            return bytes
        }
    }

    private enum NewItem {
        case text(Data), folder, localFile(GoogleDriveLocalUpload, LocalFileSystem, (any Sendable)?)
        case driveFile(FileReadSelection, requireCurrentPanes: (@Sendable () async throws -> Void)? = nil)
        case folderSource(GoogleDriveLocalFolderUpload, LocalFileSystem, (any Sendable)?)
        case folderChild(GoogleDriveLocalUpload, GoogleDriveLocalFolderUpload, LocalFileSystem, (any Sendable)?)
        case checkedFolder(CheckedCopy)
        case checkedFileCopy(CheckedCopy, Int)

        var checkedCopy: CheckedCopy? {
            switch self {
            case .checkedFolder(let copy), .checkedFileCopy(let copy, _): copy
            default: nil
            }
        }

        var kind: GoogleDriveCopyIntent.Kind {
            switch self {
            case .text: .text
            case .folder, .folderSource, .checkedFolder: .folder
            case .localFile(let selection, _, _): selection.byteCount > GoogleDriveLocalUpload.maximumBytes ? .largeFile : .file
            case .driveFile, .folderChild, .checkedFileCopy: .file
            }
        }
    }

    private enum NewItemBody {
        case folder, buffered(Data), staged(ProviderStagedTransferBody)

        var facts: (count: Int, digest: Data) {
            switch self {
            case .folder: (0, Data(SHA256.hash(data: Data())))
            case .buffered(let data): (data.count, Data(SHA256.hash(data: data)))
            case .staged(let body): (body.length, body.digest)
            }
        }

        func closeAndDrain() async {
            if case .staged(let body) = self { await body.closeAndDrain() }
        }
    }

    private func publishNewItem(_ item: NewItem, named name: String, in destination: GoogleDriveCopyDestination,
                                history: GoogleDriveCopyHistory, shown: FolderListing? = nil,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                requiringVacantName: Bool = false,
                                recordVerified: ((GoogleDriveCopyIntent) -> Void)? = nil)
        async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        guard destination.allowsPublication, let captured = connection, generation == destination.session, captured.binding == destination.accountBinding,
              pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let initial = try await observeCopyDestination(destination, shown: shown, connection: connection, generation: current)
        try checkFolderSelection(shown, generation: current)
        guard initial.matches(destination) else { throw GoogleDriveFailure.changed }
        let checkingName = requiringVacantName || item.checkedCopy != nil
        if checkingName {
            try await requireVacantOwnedItemName(name, in: destination.fileID, grant: connection.grant)
        }
        try await item.checkedCopy?.requireCurrent()
        let contents: NewItemBody
        switch item {
        case .text(let data): contents = .buffered(data)
        case .folder, .folderSource, .checkedFolder: contents = .folder
        case .localFile(let selection, let fileSystem, let lifetime):
            let roots = try await localUploadRoots?() ?? []
            if selection.byteCount > GoogleDriveLocalUpload.maximumBytes {
                let spool = try await ProviderTransferSpool.openGoogleDrive(in: history.stateDirectory, expectedBytes: selection.byteCount, for: .upload)
                do {
                    contents = .staged(try await fileSystem.captureGoogleDriveUpload(selection, in: spool, retaining: lifetime, excluding: roots))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            } else {
                contents = .buffered(try await fileSystem.readGoogleDriveUpload(selection, retaining: lifetime, excluding: roots))
            }
        case .driveFile(let source, let requireCurrentPanes):
            if let requireCurrentPanes {
                try await requireCurrentPanes()
                try await validateBrowserRoute(source.folder, connection: connection, generation: current)
            }
            let checked = try await checkedDuplicateSource(source, grant: connection.grant, generation: current)
            let (data, reread) = try await readBlob(checked, for: source, grant: connection.grant,
                generation: current, maximum: GoogleDriveLocalUpload.maximumBytes)
            guard reread.canDuplicateFile else { throw GoogleDriveFailure.changed }
            contents = .buffered(data)
        case .folderChild(let file, let folder, let fileSystem, let lifetime):
            if let localUploadRoots {
                try await fileSystem.validateGoogleDriveFolderUpload(folder, retaining: lifetime, excluding: try await localUploadRoots())
            }
            contents = .buffered(try await fileSystem.readGoogleDriveUpload(file, retaining: lifetime))
        case .checkedFileCopy(let copy, let index):
            contents = .buffered(try await copy.readFile(index))
        }
        do {
            let outcome = try await submitNewItem(item, body: contents, named: name, to: destination, in: shown,
                connection: connection, generation: current, attempt: attempt, history: history, uploadedBytes: uploadedBytes,
                localUploadRoots: localUploadRoots, checkingName: checkingName, recordVerified: recordVerified)
            await contents.closeAndDrain()
            return outcome
        } catch {
            await contents.closeAndDrain()
            throw error
        }
    }

    private func submitNewItem(_ item: NewItem, body: NewItemBody, named name: String, to destination: GoogleDriveCopyDestination,
                               in shown: FolderListing?, connection: Connection, generation current: UUID, attempt: UUID,
                               history: GoogleDriveCopyHistory, uploadedBytes: (@Sendable (Int, Int) async -> Void)?,
                               localUploadRoots: (@MainActor @Sendable () throws -> [URL])?,
                               checkingName: Bool,
                               recordVerified: ((GoogleDriveCopyIntent) -> Void)?)
        async throws -> GoogleDriveCopyOutcome {
        try checkFolderSelection(shown, generation: current)
        let fileID = try await allocateFileID(grant: connection.grant)
        try checkFolderSelection(shown, generation: current)
        if case .driveFile(let source, _) = item, fileID == source.item.id { throw GoogleDriveFailure.changed }
        guard item.checkedCopy?.sourceIDs.contains(fileID) != true else { throw GoogleDriveFailure.changed }
        let facts = body.facts
        let intent = GoogleDriveCopyIntent(version: 1, id: attempt, accountBinding: destination.accountBinding,
            folderID: destination.fileID, fileID: fileID, name: name,
            byteCount: facts.count, digest: facts.digest, kind: item.kind)
        let review = GoogleDriveCopyReview(intent: intent)
        let upload = switch body {
        case .folder: try Self.newItemRequest(intent, contents: nil)
        case .buffered(let data): try Self.newItemRequest(intent, contents: data)
        case .staged: try GoogleDriveResumableUpload.start(metadata: Self.newItemMetadata(intent), length: facts.count)
        }
        let receipt = try await history.add(intent)
        do {
            if checkingName {
                try await requireVacantOwnedItemName(name, in: destination.fileID, grant: connection.grant)
            }
            try await revalidateNewItem(item, in: destination, shown: shown, connection: connection, generation: current,
                localUploadRoots: localUploadRoots)
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notCreatedWithPendingRecord(review) }
            throw error
        }

        // The reserved provider ID is the only possible output of this call.
        // Any response failure is reconciled by reading that ID, never by
        // sending a second upload or searching for a matching name.
        if case .staged(let body) = body {
            try? await submitStagedUpload(body, starting: upload, fileID: fileID, item: item, destination: destination,
                shown: shown, connection: connection, generation: current, localUploadRoots: localUploadRoots, uploadedBytes: uploadedBytes)
        } else {
            _ = try? await send(upload, grant: connection.grant, limit: 32 << 10)
        }
        do {
            try check(generation: current)
            try await verify(intent, grant: connection.grant, generation: current)
        } catch { return .needsReview(review) }
        recordVerified?(intent)
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }

    private func acknowledgeVerifiedCreation(_ receipt: GoogleDriveCopyHistory.Reservation,
                                              history: GoogleDriveCopyHistory) async -> GoogleDriveCopyOutcome {
        let cleared = (try? await history.retire(receipt)) != nil
        let intent = receipt.intent
        return .created(id: intent.fileID, name: intent.name, privateRecordPending: !cleared)
    }

    private func revalidateNewItem(_ item: NewItem, in destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                   connection: Connection, generation current: UUID,
                                   localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil) async throws {
        try checkFolderSelection(shown, generation: current)
        let roots = try await localUploadRoots?() ?? []
        switch item {
        case .localFile(let selection, let fileSystem, let lifetime):
            try await fileSystem.validateGoogleDriveUpload(selection, retaining: lifetime, excluding: roots)
        case .driveFile(let source, let requireCurrentPanes):
            if requireCurrentPanes != nil { try await validateBrowserRoute(source.folder, connection: connection, generation: current) }
            _ = try await checkedDuplicateSource(source, grant: connection.grant, generation: current)
        case .folderSource(let folder, let fileSystem, let lifetime),
             .folderChild(_, let folder, let fileSystem, let lifetime):
            try await fileSystem.validateGoogleDriveFolderUpload(folder, retaining: lifetime, excluding: roots)
        case .folder, .text, .checkedFolder, .checkedFileCopy: break
        }
        let fresh = try await observeCopyDestination(destination, shown: shown, connection: connection, generation: current)
        if case .driveFile(let source, let requireCurrentPanes?) = item {
            try await requireCurrentPanes()
            try checkFolderSelection(source.folder, generation: current)
        }
        if let copy = item.checkedCopy {
            try await copy.validate()
            try await copy.requireCurrent()
        }
        if let localUploadRoots {
            let freshRoots = try await localUploadRoots()
            guard Set(freshRoots) == Set(roots) else { throw GoogleDriveFailure.localUploadChanged }
        }
        try checkFolderSelection(shown, generation: current)
        guard fresh.matches(destination), connection.grant.isCurrent else { throw GoogleDriveFailure.changed }
    }

    private func submitStagedUpload(_ body: ProviderStagedTransferBody, starting request: URLRequest, fileID: String,
                                    item: NewItem, destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                    connection: Connection, generation current: UUID,
                                    localUploadRoots: (@MainActor @Sendable () throws -> [URL])?,
                                    uploadedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        try checkFolderSelection(shown, generation: current)
        let opened = try await transport.resumableReply(authorized(request, grant: connection.grant))
        let session = try GoogleDriveResumableUpload(started: opened)
        var sentDigest = SHA256()
        for start in stride(from: 0, to: body.length, by: GoogleDriveResumableUpload.maximumChunkBytes) {
            try checkFolderSelection(shown, generation: current)
            let end = min(start + GoogleDriveResumableUpload.maximumChunkBytes, body.length)
            let data = try await body.readUploadPart(start..<end)
            sentDigest.update(data: data)
            if end == body.length, Data(sentDigest.finalize()) != body.digest { throw GoogleDriveFailure.changed }
            if start == 0 || end == body.length {
                try await revalidateNewItem(item, in: destination, shown: shown, connection: connection, generation: current,
                    localUploadRoots: localUploadRoots)
            }
            try checkFolderSelection(shown, generation: current)
            let request = try session.put(data, range: start..<end, total: body.length)
            let acknowledged = try await transport.resumableReply(authorized(request, grant: connection.grant))
            try checkFolderSelection(shown, generation: current)
            try session.requireAcknowledgement(acknowledged, through: end, total: body.length, reservedID: fileID)
            await uploadedBytes?(end, body.length)
        }
    }

    private func observeCopyDestination(_ destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                        connection: Connection, generation current: UUID) async throws -> Metadata {
        if let uploaded = destination.uploadedFolder {
            guard let shown else { throw GoogleDriveFailure.changed }
            return try await observeUploadedFolder(uploaded, shown: shown, connection: connection, generation: current)
        }
        if let folder = destination.boundFolder {
            return try await validatePublicationFolder(folder, connection: connection, generation: current)
        }
        if let currentFolder = try await validateBrowserRoute(shown, connection: connection, generation: current) {
            return currentFolder
        }
        return try await metadata(destination.fileID, grant: connection.grant, for: .copyFolder, in: directParent(of: shown))
    }

    private func observeUploadedFolderDestination(_ folder: GoogleDriveUploadedFolder, shown: FolderListing,
                                                  generation current: UUID) async throws -> GoogleDriveCopyDestination {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let fresh = try await observeUploadedFolder(folder, shown: shown, connection: connection, generation: current)
        guard let version = fresh.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
        return .init(name: fresh.name, fileID: fresh.id, version: version, accountBinding: connection.binding,
            session: current, allowsPublication: true, uploadedFolder: folder)
    }

    private func observeUploadedFolder(_ folder: GoogleDriveUploadedFolder, shown: FolderListing,
                                       connection: Connection, generation current: UUID) async throws -> Metadata {
        try checkFolderSelection(shown, generation: current)
        guard !folder.publications.isEmpty, folder.parent.trail.count + folder.publications.count <= Self.maximumFolderDepth else {
            throw GoogleDriveFailure.changed
        }
        var parent = try await validatePublicationFolder(folder.parent, connection: connection, generation: current)
        var visited = Set(folder.parent.trail.map(\.id) + [parent.id])
        for intent in folder.publications {
            guard intent.kind == .folder, intent.accountBinding == connection.binding,
                  parent.id == intent.folderID, parent.canCreateDraft, visited.insert(intent.fileID).inserted
            else { throw GoogleDriveFailure.changed }
            let child = try await metadata(intent.fileID, grant: connection.grant, for: .uploadedFolder, in: parent.id)
            try checkFolderSelection(shown, generation: current)
            guard child.canCreateDraft, child.matches(intent), child.name.utf8.elementsEqual(intent.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            parent = child
        }
        return parent
    }

    private func checkedDuplicateSource(_ source: FileReadSelection, grant: Grant,
                                        generation current: UUID) async throws -> Metadata {
        try checkFolderSelection(source.folder, generation: current)
        let fresh = try await metadata(source.item.id, grant: grant, in: source.parent)
        try checkFolderSelection(source.folder, generation: current)
        guard fresh.canDuplicateFile, fresh.name.utf8.elementsEqual(source.item.name.utf8),
              fresh.downloadableRevision == source.item.downloadableRevision else {
            throw GoogleDriveFailure.changed
        }
        return fresh
    }

    public func verifyCopy(_ review: GoogleDriveCopyReview, in destination: GoogleDriveCopyDestination,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard let connection, connection.binding == review.intent.accountBinding,
              connection.binding == destination.accountBinding, generation == destination.session else {
            throw GoogleDriveFailure.accountChanged
        }
        guard review.intent.sharedDriveID == nil, destination.fileID == review.intent.folderID else { throw GoogleDriveFailure.changed }
        return try await verifyRecordedCopy(review, connection: connection, history: history)
    }

    /// Local review records for this exact current folder and account.
    public func copyReviews(in page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        if page.isSharedDriveBrowser {
            guard let captured = connection, let shown = displayedSharedDrivePage(page, for: captured),
                  let drive = shown.route.trail.first, let folder = shown.route.trail.last else {
                throw GoogleDriveFailure.changed
            }
            let current = generation
            let records = try await history.pendingCopies()
            let live = try requireConnection(captured.binding, generation: current)
            guard displayedSharedDrivePage(page, for: live) != nil else { throw GoogleDriveFailure.changed }
            return records.filter { $0.intent.sharedDriveID == drive.id && $0.intent.folderID == folder.id
                && $0.intent.accountBinding == captured.binding }
        }
        guard let shown = listing(for: page), let connection, connection.grant.isCurrent || connection.signIn != nil else {
            throw GoogleDriveFailure.changed
        }
        let current = generation
        let available = try await history.pendingCopies()
        try checkFolderSelection(shown, generation: current)
        return available.filter { $0.intent.sharedDriveID == nil && $0.intent.folderID == shown.current.id
            && $0.intent.accountBinding == connection.binding }
    }

    /// Shows this connected account's local records without acquiring a
    /// provider browse or write slot, including from the collection pages.
    public func accountCopyActivity(in page: GoogleDriveFolderPage,
                                    history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let records = try await history.pendingCopies()
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return records.filter { $0.intent.accountBinding == live.binding }.map { review in
            .init(review: review, isInCurrentFolder: folder?.id == review.intent.folderID
                  && folder?.driveID == review.intent.sharedDriveID)
        }
    }

    public func accountRenameActivity(in page: GoogleDriveFolderPage,
                                      history: GoogleDriveRenameHistory) async throws -> [GoogleDriveRenameActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let available = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return available.map { .init(review: $0, isInCurrentFolder: folder?.driveID == $0.intent.sharedDriveID
                                     && folder?.id == $0.intent.folderID) }
    }

    public func accountTrashActivity(in page: GoogleDriveFolderPage,
                                     history: GoogleDriveTrashHistory) async throws -> [GoogleDriveTrashActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let available = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return available.map { review in
            let canVerify = if let drive = review.intent.sharedDriveID {
                page.namePrefix == nil && !page.starredOnly && folder?.driveID == drive && folder?.id == review.intent.folderID
            } else {
                page.isTrash || (review.action == .moveToTrash && folder?.driveID == nil && folder?.id == review.intent.folderID)
            }
            return .init(review: review, canVerify: canVerify)
        }
    }

    public func accountMoveActivity(in page: GoogleDriveFolderPage,
                                     history: GoogleDriveMoveHistory) async throws -> [GoogleDriveMoveActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let records = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        return records.map { review in
            let available = (try? requireMoveReviewVisit(review.intent, in: page, connection: live, generation: current)) != nil
            return .init(review: review, canVerify: available)
        }
    }

    public func forgetAccountMoveReview(_ review: GoogleDriveMoveReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveMoveHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountTrashReview(_ review: GoogleDriveTrashReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveTrashHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountRenameReview(_ review: GoogleDriveRenameReview, in page: GoogleDriveFolderPage,
                                          history: GoogleDriveRenameHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountCopyReview(_ review: GoogleDriveCopyReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveCopyHistory) async throws {
        try Task.checkCancellation()
        guard let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let receipt = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(receipt)
    }

    public func pickerCopyReviews(in scope: GoogleDrivePickerCopyScope,
                                  history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        let folder = try pickerCopyFolder(in: scope, connection: captured)
        let records = try await history.pendingCopies()
        let live = try requireConnection(captured.binding, generation: current)
        guard try pickerCopyFolder(in: scope, connection: live) == folder else { throw GoogleDriveFailure.changed }
        return records.filter { $0.intent.accountBinding == live.binding && $0.intent.sharedDriveID == nil && $0.intent.folderID == folder }
    }

    public func forgetPickerCopyReview(_ review: GoogleDriveCopyReview, in scope: GoogleDrivePickerCopyScope,
                                       history: GoogleDriveCopyHistory) async throws {
        try Task.checkCancellation()
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        let folder = try pickerCopyFolder(in: scope, connection: captured)
        guard review.intent.sharedDriveID == nil, folder == review.intent.folderID else { throw GoogleDriveFailure.changed }
        let receipt = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        guard try pickerCopyFolder(in: scope, connection: live) == folder else { throw GoogleDriveFailure.changed }
        try await history.retire(receipt)
    }

    private func pickerCopyFolder(in scope: GoogleDrivePickerCopyScope, connection: Connection) throws -> String {
        guard connection.grant.access == .picker, connection.grant.isCurrent else { throw GoogleDriveFailure.changed }
        switch scope {
        case .currentPage(let page):
            guard let shown = listing(for: page) else { throw GoogleDriveFailure.changed }
            try checkFolderSelection(shown, generation: generation)
            return shown.current.id
        case .selectedFolder(let selection):
            guard selection.boundFolder == nil, selection.session == generation, selection.accountBinding == connection.binding else {
                throw GoogleDriveFailure.changed
            }
            return selection.fileID
        }
    }

    private func accountCopyFolder(in page: GoogleDriveFolderPage, connection: Connection) throws
        -> (id: String, driveID: String?)? {
        guard page.showsAccountDrive, connection.grant.access == .account, let location = page.browserPath.last else {
            throw GoogleDriveFailure.changed
        }
        if page.isSharedDriveBrowser {
            guard let shown = displayedSharedDrivePage(page, for: connection) else { throw GoogleDriveFailure.changed }
            return shown.route.trail.last.map { ($0.id, shown.route.trail.first?.id) }
        }
        if page.isAccountCollection {
            guard let browser = accountCollections[location.browserID], browser.location == location,
                  browser.accountBinding == connection.binding, browser.displayed?.page.id == page.id else {
                throw GoogleDriveFailure.changed
            }
            return nil
        }
        guard browsers[location.browserID]?.accountBinding == connection.binding,
              let shown = listing(for: page), shown.current.browserLocation == location else { throw GoogleDriveFailure.changed }
        return (shown.current.id, nil)
    }

    /// Review the original editor destination even while its connected tab
    /// displays another folder. Listing receipts reads only private state.
    public func copyReviews(in folder: GoogleDrivePublicationFolder, history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        guard let connection, connection.grant.isCurrent || connection.signIn != nil,
              let folderID = folder.trail.last?.id else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        let records = try await history.pendingCopies()
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        return records.filter { $0.intent.sharedDriveID == nil && $0.intent.folderID == folderID
            && $0.intent.accountBinding == connection.binding }
    }

    public func verifyCopy(_ review: GoogleDriveCopyReview, in folder: GoogleDrivePublicationFolder,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard let connection, review.intent.accountBinding == connection.binding else { throw GoogleDriveFailure.accountChanged }
        guard review.intent.sharedDriveID == nil, review.intent.folderID == folder.trail.last?.id else { throw GoogleDriveFailure.changed }
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: generation)
        return try await verifyRecordedCopy(review, connection: connection, history: history, publicationFolder: folder)
    }

    /// Uses the current authorized folder when it is the recorded destination.
    /// A stale or different page needs a fresh folder selection.
    public func verifyCopy(_ review: GoogleDriveCopyReview, in page: GoogleDriveFolderPage,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome? {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
            guard review.intent.sharedDriveID == read.drive.id, review.intent.folderID == read.folder.id else { return nil }
            guard review.intent.accountBinding == read.connection.binding else { throw GoogleDriveFailure.accountChanged }
            pending = read.attempt
            let receipt = try await history.reserveReview(review)
            let live = try await prepareConnection(read.connection, generation: read.generation)
            _ = try await verifySharedDriveCreation(review.intent, in: .init(read: read), grant: live.grant)
            return await acknowledgeVerifiedCreation(receipt, history: history)
        }
        guard review.intent.sharedDriveID == nil, let shown = listing(for: page), shown.current.id == review.intent.folderID,
              let connection, connection.grant.isCurrent || connection.signIn != nil else { return nil }
        guard connection.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        return try await verifyRecordedCopy(review, connection: connection, history: history, shown: shown)
    }

    private func verifyRecordedCopy(_ review: GoogleDriveCopyReview, connection: Connection,
                                    history: GoogleDriveCopyHistory, shown: FolderListing? = nil,
                                    publicationFolder: GoogleDrivePublicationFolder? = nil) async throws -> GoogleDriveCopyOutcome {
        guard pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let connection = try await prepareConnection(connection, generation: current)
        func verifyRoute() async throws {
            if let publicationFolder {
                _ = try await validatePublicationFolder(publicationFolder, connection: connection, generation: current)
            } else {
                try await validateBrowserRoute(shown, connection: connection, generation: current)
            }
        }
        try await verifyRoute()
        try await verify(review.intent, grant: connection.grant, generation: current)
        try await verifyRoute()
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }

    public func readTextSnapshot(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> GoogleDriveTextSnapshot {
        try await readTextSnapshot(id: id, in: page, matchingStoredRevision: nil)
    }

    /// A pane comparison is tied to the revision in the displayed row.
    public func readStoredTextForComparison(id: String, in page: GoogleDriveFolderPage) async throws -> TextDocumentValue {
        let revision = try Self.comparisonRevision(id, in: page)
        return try await readTextSnapshot(id: id, in: page, matchingStoredRevision: revision).contents
    }

    /// Recheck the displayed selection after reading the other pane. This
    /// operation fetches only current membership and file metadata.
    public func validateStoredTextForComparison(id: String, in page: GoogleDriveFolderPage) async throws {
        let revision = try Self.comparisonRevision(id, in: page)
        if page.isSharedDriveBrowser {
            let (file, _) = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "sha256Checksum,capabilities(canDownload)")
            guard file.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
            return
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.item.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let file = try await observeReadItem(target, grant: live.grant, generation: current)
        guard file.downloadableRevision == revision, file.textRepresentation == .originalText else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
    }

    private static func comparisonRevision(_ id: String, in page: GoogleDriveFolderPage) throws -> DriveDownloadRevision {
        guard let item = page.items.first(where: { $0.id == id }), item.canCompareStoredText,
              let revision = item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        return revision
    }

    private func readTextSnapshot(id: String, in page: GoogleDriveFolderPage?, matchingStoredRevision expected: DriveDownloadRevision?)
        async throws -> GoogleDriveTextSnapshot {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard let selected = read.selected.textRepresentation else { throw GoogleDriveFailure.unsupportedItem }
            if let expected, selected != .originalText || read.selected.sharedDriveDownloadRevision != expected {
                throw GoogleDriveFailure.changed
            }
            let bytes: Data, item: Metadata
            if let mimeType = selected.exportMIME {
                (bytes, item) = try await readSharedDriveWorkspaceExport(read, as: mimeType, maximum: Self.maximumTextBytes)
            } else {
                guard let revision = read.selected.sharedDriveDownloadRevision else { throw GoogleDriveFailure.unsupportedItem }
                (bytes, item) = try await readSharedDriveBlob(read, matching: revision)
            }
            guard item.textRepresentation == selected else { throw GoogleDriveFailure.changed }
            return try .init(item: item.sharedDriveListingItem(includingContent: true), contents: TextDocumentValue.original(bytes),
                sharedDriveName: read.scope.drive.name)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard let selected = target.item.textRepresentation else { throw GoogleDriveFailure.unsupportedItem }
        if let expected, selected != .originalText || target.item.downloadableRevision != expected {
            throw GoogleDriveFailure.changed
        }
        let current = generation
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await observeReadItem(target, grant: connection.grant, generation: current)
        guard before.textRepresentation == selected else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if let expected, before.downloadableRevision != expected { throw GoogleDriveFailure.changed }
        let body: Data, after: Metadata
        if let exportMIME = selected.exportMIME {
            (body, after) = try await readWorkspaceExport(before, as: exportMIME, grant: connection.grant, maximum: Self.maximumTextBytes) {
                try await observeReadItem(target, grant: connection.grant, generation: current)
            }
        } else {
            (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Self.maximumTextBytes)
        }
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        try checkReadSelection(target, generation: current)
        guard after.textRepresentation == selected else { throw GoogleDriveFailure.changed }
        return try .init(item: target.presenting(after), contents: TextDocumentValue.original(body))
    }

    public func versionHistory(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveVersionHistory {
        try await withVersionRead(id, in: page) { read in
            let file = try await observeVersionFile(read)
            let limit = GoogleDriveRevisionMetadata.maximumPageSize
            let fields = file.isWorkspaceDocument ? GoogleDriveRevisionMetadata.workspaceFields : GoogleDriveRevisionMetadata.storedHistoryFields
            let maximumPages = file.isWorkspaceDocument ? GoogleDriveRevisionMetadata.maximumWorkspacePages : 1
            var cursor = FolderCursor()
            var revisions: [GoogleDriveRevisionMetadata] = [], seen: Set<String> = []
            var more = false
            for index in 0..<maximumPages {
                try Task.checkCancellation()
                try checkVersionRead(read)
                var query: [URLQueryItem] = [
                    .init(name: "pageSize", value: String(limit)),
                    .init(name: "fields", value: "nextPageToken,revisions(\(fields))"),
                ]
                if let token = cursor.token { query.append(.init(name: "pageToken", value: token)) }
                let url = Self.driveURL("/drive/v3/files/\(file.id)/revisions", query: query)
                let body = try await send(url, grant: read.connection.grant, limit: GoogleDriveRevisionMetadata.maximumResponse)
                let response = try JSONDecoder().decode(GoogleDriveRevisionMetadata.Page.self, from: body)
                let batch = response.revisions ?? []
                guard batch.count <= limit, batch.allSatisfy({ seen.insert($0.id).inserted }) else {
                    throw GoogleDriveFailure.serviceUnavailable
                }
                revisions.append(contentsOf: batch)
                more = response.nextPageToken?.isEmpty == false
                guard more, index + 1 < maximumPages, let token = response.nextPageToken else { break }
                guard cursor.accepts(token) else { throw GoogleDriveFailure.serviceUnavailable }
                cursor = try cursor.next(token)
            }
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            let maximum = page.isSharedDriveBrowser ? Self.maximumBufferedDownloadBytes : Self.maximumDownloadBytes
            let eligible = revisions.filter {
                GoogleDriveDesktopPicker.validFileID($0.id)
                    && (!file.isWorkspaceDocument || $0.mimeType == nil || $0.mimeType == file.mimeType)
            }
            let ordered = file.isWorkspaceDocument ? eligible.sorted {
                (GoogleDriveTimestamp.parse($0.modifiedTime) ?? .distantPast) > (GoogleDriveTimestamp.parse($1.modifiedTime) ?? .distantPast)
            } : Array(eligible.reversed())
            let rows = ordered.map { revision in
                GoogleDriveSavedVersion(isCurrent: file.headRevisionID == revision.id,
                    canViewText: file.allowsText(from: revision), canDownload: file.allowsDownload(from: revision, through: maximum),
                    canKeepForever: file.allowsKeeping(revision), metadata: revision)
            }
            return .init(versions: rows, hasMoreResults: more || rows.count != revisions.count,
                file: file, page: page.id, session: read.generation)
        }
    }

    public func workspaceVersionPDFAddress(id: String, from history: GoogleDriveVersionHistory,
                                           in page: GoogleDriveFolderPage) async throws -> URL {
        guard history.session == generation, history.page == page.id else { throw GoogleDriveFailure.changed }
        guard history.canExportWorkspaceVersion, let version = history.versions.first(where: { $0.id == id }) else {
            throw GoogleDriveFailure.workspaceVersionPDFUnavailable
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let request = Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(version.id)", query: [
                .init(name: "fields", value: GoogleDriveWorkspacePDFExport.fields)
            ])
            let bytes = try await send(request, grant: read.connection.grant, limit: 24 << 10)
            try checkVersionRead(read)
            guard let reply = try? JSONDecoder().decode(GoogleDriveWorkspacePDFExport.self, from: bytes),
                  let address = reply.address(for: file, revision: version) else {
                throw GoogleDriveFailure.workspaceVersionPDFUnavailable
            }
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            return address
        }
    }

    public func keepVersionForever(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveVersionRetention {
        guard history.session == generation, page.id == history.page else { throw GoogleDriveFailure.changed }
        guard let version = history.versions.first(where: { $0.id == id && $0.canKeepForever }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file, file.allowsKeeping(version.metadata), await current() else { throw GoogleDriveFailure.changed }
            _ = try await observeDriveRevision(version, of: file, read: read)
            try await validateVersionRoute(read)
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            _ = try await observeDriveRevision(version, of: file, read: read)
            guard await current() else { throw GoogleDriveFailure.changed }
            try checkVersionRead(read)
            var request = URLRequest(url: Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(id)", query: [
                .init(name: "fields", value: GoogleDriveRevisionMetadata.fields),
            ]))
            request.httpMethod = "PATCH"
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["keepForever": true])
            let retained = version.metadata.retained
            do {
                let response = try await send(request, grant: read.connection.grant, limit: 4 << 10)
                guard try JSONDecoder().decode(GoogleDriveRevisionMetadata.self, from: response).matchesRevision(retained),
                      try await readDriveRevision(id, of: file, read: read).matchesRevision(retained) else { return .unconfirmed }
                let after = try await observeVersionFile(read)
                guard after.id == file.id, after.name.utf8.elementsEqual(file.name.utf8), after.mimeType == file.mimeType,
                      after.headRevisionID == file.headRevisionID, after.canKeepVersions else { return .unconfirmed }
                try await validateVersionRoute(read)
                return .keptForever
            } catch {
                // A request may have reached Drive. The next Version History
                // read can check the same revision without replaying it.
                return .unconfirmed
            }
        }
    }

    public func readTextVersion(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage)
        async throws -> GoogleDriveHistoricalText {
        try await readVersionText(id: id, from: history, in: page, includingCurrent: false).saved
    }

    public func copyEarlierVersion(id: String, from versions: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
                                   named name: String, history: GoogleDriveCopyHistory,
                                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveCopyOutcome {
        guard versions.session == generation, versions.page == page.id else { throw GoogleDriveFailure.changed }
        guard page.showsAccountDrive, !page.isSharedDriveBrowser, page.canAddChildren, versions.canCopyAsNewFile(id),
              let revision = versions.versions.first(where: { $0.id == id })
        else { throw GoogleDriveFailure.unsupportedItem }
        guard !name.utf8.elementsEqual(versions.file.name.utf8) else { throw GoogleDriveFailure.invalidCopyName }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: current, sourceIDs: [versions.file.id]) {
            [self] index, deadline in
            try await verifyVersionCopySource(revision, from: versions, in: page, readContents: index == 0, before: deadline)
        }
        return try await publishNewItem(.checkedFileCopy(copy, 0), named: name, on: page, history: history, requiringVacantName: true)
    }

    private func verifyVersionCopySource(_ revision: GoogleDriveSavedVersion, from history: GoogleDriveVersionHistory,
                                         in page: GoogleDriveFolderPage, readContents: Bool,
                                         before deadline: ContinuousClock.Instant) async throws -> Data? {
        guard let live = connection, live.grant.access == .account, generation == history.session,
              pending != nil, ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: history.file.id, in: page, connection: live)
        let read = DriveVersionRead(source: .personal(target), connection: live, generation: history.session)
        try await validateVersionRoute(read)
        let file = try await observeVersionFile(read)
        guard file == history.file, file.canCopyEarlierVersions,
              file.allowsDownload(from: revision.metadata, through: GoogleDriveLocalUpload.maximumBytes)
        else { throw GoogleDriveFailure.changed }
        let retained = try await observeDriveRevision(revision, of: file, read: read)
        guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        let bytes = if readContents { try await readVersionMedia(retained, of: file, read: read) } else { nil as Data? }
        if readContents { _ = try await observeDriveRevision(revision, of: file, read: read) }
        guard try await observeVersionFile(read) == file, ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        try await validateVersionRoute(read)
        return bytes
    }

    public func compareTextVersion(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage)
        async throws -> GoogleDriveVersionComparison {
        let pair = try await readVersionText(id: id, from: history, in: page, includingCurrent: true)
        guard let current = pair.current else { throw GoogleDriveFailure.changed }
        return .init(saved: pair.saved, current: current)
    }

    public func prepareVersionDownload(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard history.session == generation, page.id == history.page else { throw GoogleDriveFailure.changed }
        guard destination.isFileURL, let version = history.versions.first(where: { $0.id == id && $0.canDownload }),
              let count = version.byteCount else { throw GoogleDriveFailure.unsupportedItem }
        if count > Self.maximumBufferedDownloadBytes, stateDirectory == nil { throw GoogleDriveFailure.downloadStorageUnavailable }
        return try await withVersionRead(history.file.id, in: page) { read in
            defer { withExtendedLifetime(access) {} }
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            let name = destination.lastPathComponent
            try await operations.checkLocalDownloadDestinations(directory, names: [name])
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let revision = try await observeDriveRevision(version, of: file, read: read)
            guard await current() else { throw GoogleDriveFailure.changed }
            try checkVersionRead(read)
            let producer: CloudDownloadProducer
            if count > Self.maximumBufferedDownloadBytes, let stateDirectory {
                let body = try await stageVersion(revision, of: file, read: read, in: stateDirectory, receivedBytes: receivedBytes)
                producer = .init(staged: body, access: access)
            } else {
                producer = .init(body: try await readVersionMedia(revision, of: file, read: read), access: access)
            }
            return try await prepareLocalDownload(producer, in: directory, name: name, using: operations, before: {
                _ = try await observeDriveRevision(version, of: file, read: read)
                guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
                try await validateVersionRoute(read)
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkVersionRead(read)
            }, after: {
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkVersionRead(read)
            })
        }
    }

    private func readVersionText(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
                                 includingCurrent: Bool) async throws -> (saved: GoogleDriveHistoricalText, current: TextDocumentValue?) {
        guard history.session == generation, page.id == history.page else {
            throw GoogleDriveFailure.changed
        }
        if includingCurrent && !history.canCompareCurrentText { throw GoogleDriveFailure.unsupportedItem }
        guard let version = history.versions.first(where: { $0.id == id && $0.canViewText }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let before = try await observeDriveRevision(version, of: file, read: read)
            let bytes = try await readVersionMedia(before, of: file, read: read)
            let saved = try GoogleDriveHistoricalText(fileName: file.name, version: version, contents: TextDocumentValue.original(bytes))
            let text = includingCurrent ? try await readCurrentVersionText(file, read: read) : nil
            _ = try await observeDriveRevision(version, of: file, read: read)
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            return (saved, text)
        }
    }

    private func readVersionMedia(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile,
                                  read: DriveVersionRead) async throws -> Data {
        guard let count = revision.byteCount, count <= Self.maximumBufferedDownloadBytes,
              let checksum = revision.md5Checksum else { throw GoogleDriveFailure.unsupportedItem }
        let bytes = try await send(Self.versionMediaURL(revision, of: file), grant: read.connection.grant, limit: count)
        try checkVersionRead(read)
        guard bytes.count == count,
              Insecure.MD5.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == checksum.lowercased() else {
            throw GoogleDriveFailure.changed
        }
        return bytes
    }

    private func stageVersion(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile, read: DriveVersionRead,
                              in stateDirectory: URL, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws
        -> ProviderStagedTransferBody {
        guard case .personal = read.source, let count = revision.byteCount, let md5 = revision.md5Checksum else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let spool = try await ProviderTransferSpool.openGoogleDrive(in: stateDirectory, expectedBytes: count,
            for: .retainedRevision(md5: md5.lowercased()))
        do {
            try checkVersionRead(read)
            var request = URLRequest(url: Self.versionMediaURL(revision, of: file))
            request.httpMethod = "GET"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            try await transport.receiveMedia(authorized(request, grant: read.connection.grant), exactBytes: count) { data, offset in
                try await self.checkVersionRead(read)
                try await spool.append(data, offset: offset)
                let written = offset + data.count
                if written == count || (written >> 20) != (offset >> 20) { await receivedBytes?(written, count) }
            }
            try checkVersionRead(read)
            return try await spool.seal(expectedSHA256: nil)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    private static func versionMediaURL(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile) -> URL {
        driveURL("/drive/v3/files/\(file.id)/revisions/\(revision.id)", query: [.init(name: "alt", value: "media")])
    }

    private func withVersionRead<Result: Sendable>(_ id: String, in page: GoogleDriveFolderPage,
        perform: (DriveVersionRead) async throws -> Result) async throws -> Result {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard read.selected.canBrowseSharedDriveVersions else { throw GoogleDriveFailure.unsupportedItem }
            let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
            try requireSharedDriveRead(read.scope)
            let versions = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
            return try await perform(.init(source: .shared(read, folderVersions: versions), connection: live, generation: read.scope.generation))
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.item.canBrowseVersions && target.folder != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let read = DriveVersionRead(source: .personal(target), connection: live, generation: current)
        try await validateVersionRoute(read)
        return try await perform(read)
    }

    private func checkVersionRead(_ read: DriveVersionRead) throws {
        switch read.source {
        case .personal(let target): try checkReadSelection(target, generation: read.generation)
        case .shared(let target, _): try requireSharedDriveRead(target.scope)
        }
    }

    private func validateVersionRoute(_ read: DriveVersionRead) async throws {
        switch read.source {
        case .personal(let target):
            try await validateBrowserRoute(target.folder, connection: read.connection, generation: read.generation)
        case .shared(let target, let folderVersions):
            let live = try await observeSharedDrive(target.scope.shown.route.trail, grant: read.connection.grant) {
                try requireSharedDriveRead(target.scope)
            }
            guard live == folderVersions else { throw GoogleDriveFailure.changed }
        }
        try checkVersionRead(read)
    }

    private func observeVersionMetadata(_ read: DriveVersionRead, use: MetadataUse = .versions) async throws -> Metadata {
        switch read.source {
        case .personal(let target):
            let file = try await observeReadItem(target, grant: read.connection.grant, for: use, generation: read.generation)
            guard file.canBrowseVersions, file.name.utf8.elementsEqual(target.item.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            return file
        case .shared(let target, _):
            let file = try await observeSharedDriveItem(target, grant: read.connection.grant,
                fields: Self.sharedDriveFileFields + ",headRevisionId")
            guard file.canBrowseSharedDriveVersions else { throw GoogleDriveFailure.changed }
            return file
        }
    }

    private func observeVersionFile(_ read: DriveVersionRead) async throws -> GoogleDriveVersionFile {
        let file = try await observeVersionMetadata(read)
        guard let version = file.version, (1...128).contains(version.utf8.count) else { throw GoogleDriveFailure.changed }
        let head = file.headRevisionId.flatMap { GoogleDriveDesktopPicker.validFileID($0) ? $0 : nil }
        let mayKeepVersions: Bool, mayCopyVersions: Bool
        if case .personal(let target) = read.source, let page = target.folder?.page {
            let privateStoredFile = read.connection.grant.access == .account && page.namePrefix == nil && !page.starredOnly
                && file.hasPrivateCopyAccess && file.canDownloadStoredVersion
            mayKeepVersions = privateStoredFile && file.capabilities?.canModifyContent == true
                && !file.hasReadOnlyContent
            mayCopyVersions = privateStoredFile && page.canAddChildren && file.capabilities?.canCopy == true
        } else {
            mayKeepVersions = false
            mayCopyVersions = false
        }
        let text: GoogleDriveVersionFile.CurrentText?
        if head != nil, file.textRepresentation == .originalText, let revision = file.downloadableRevision {
            text = .init(bytes: revision.byteCount, sha256: revision.sha256)
        } else { text = nil }
        return .init(id: file.id, name: file.name, mimeType: file.mimeType, version: version, headRevisionID: head,
            canDownload: file.canDownloadStoredVersion,
            canExportWorkspaceVersion: read.connection.grant.access == .account && file.capabilities?.canDownload == true
                && GoogleDriveVersionFile.supportsWorkspaceHistory(for: file.mimeType),
            canKeepVersions: mayKeepVersions, canCopyEarlierVersions: mayCopyVersions, currentText: text)
    }

    private func readCurrentVersionText(_ file: GoogleDriveVersionFile, read: DriveVersionRead) async throws -> TextDocumentValue {
        let metadata = try await observeVersionMetadata(read, use: .snapshot)
        guard metadata.version == file.version, metadata.name.utf8.elementsEqual(file.name.utf8),
              metadata.mimeType == file.mimeType, metadata.textRepresentation == .originalText,
              let revision = metadata.downloadableRevision, let sealed = file.currentText,
              revision.sha256 == sealed.sha256, revision.byteCount == sealed.bytes else { throw GoogleDriveFailure.changed }
        let data: Data
        switch read.source {
        case .personal(let target):
            (data, _) = try await readBlob(metadata, for: target, grant: read.connection.grant,
                generation: read.generation, maximum: Self.maximumTextBytes)
        case .shared(let target, _):
            guard target.selected.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
            (data, _) = try await readSharedDriveMedia(target, matching: revision, grant: read.connection.grant)
        }
        return try TextDocumentValue.original(data)
    }

    private func observeDriveRevision(_ version: GoogleDriveSavedVersion, of file: GoogleDriveVersionFile,
        read: DriveVersionRead) async throws -> GoogleDriveRevisionMetadata {
        let live = try await readDriveRevision(version.id, of: file, read: read)
        guard live.matchesRevision(version.metadata) else { throw GoogleDriveFailure.changed }
        return live
    }

    private func readDriveRevision(_ id: String, of file: GoogleDriveVersionFile, read: DriveVersionRead)
        async throws -> GoogleDriveRevisionMetadata {
        let url = Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(id)", query: [
            .init(name: "fields", value: GoogleDriveRevisionMetadata.fields),
        ])
        let response = try await send(url, grant: read.connection.grant, limit: 4 << 10)
        try checkVersionRead(read)
        return try JSONDecoder().decode(GoogleDriveRevisionMetadata.self, from: response)
    }

    public func readImageSnapshot(id: String, in page: GoogleDriveFolderPage? = nil,
                                  asWorkspacePDF: Bool = false) async throws -> GoogleDriveImageSnapshot {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            let body: Data, item: Metadata, filename: String
            if asWorkspacePDF {
                (body, item) = try await readSharedDriveWorkspaceExport(read, as: "application/pdf", maximum: Self.maximumWorkspaceExportBytes)
                filename = "Google Drive.pdf"
            } else {
                guard read.selected.canPreviewImage, let revision = read.selected.sharedDriveDownloadRevision else {
                    throw GoogleDriveFailure.unsupportedItem
                }
                (body, item) = try await readSharedDriveBlob(read, matching: revision)
                filename = item.name
            }
            let preview = try await Self.decodeDriveImage(body, filename: filename)
            try requireSharedDriveRead(read.scope)
            return .init(item: item.sharedDriveListingItem(includingContent: true), preview: preview,
                pdf: RasterPDFSnapshot(bytes: body, preview: preview), workspacePDFBytes: asWorkspacePDF ? body : nil)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard asWorkspacePDF ? target.item.canPreviewWorkspacePDF : target.item.canPreviewImage else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await metadata(id, grant: connection.grant, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        let body: Data, after: Metadata, filename: String
        if asWorkspacePDF {
            guard let selected = target.item.workspaceExportRevision, before.workspaceExportRevision == selected else {
                throw GoogleDriveFailure.changed
            }
            (body, after) = try await readWorkspaceExport(before, as: "application/pdf", grant: connection.grant, maximum: Self.maximumWorkspaceExportBytes) {
                try await observeReadItem(target, grant: connection.grant, generation: current)
            }
            guard after.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
            filename = "Google Drive.pdf"
        } else {
            guard before.canPreviewImage, before.name == target.item.name else { throw GoogleDriveFailure.changed }
            guard before.sha256Checksum != nil else { throw GoogleDriveFailure.imageChecksumUnavailable }
            (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Int(ArchiveImagePreview.maximumSourceBytes))
            guard after.canPreviewImage else { throw GoogleDriveFailure.changed }
            filename = after.name
        }
        let preview = try await Self.decodeDriveImage(body, filename: filename)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        return .init(item: after.item, preview: preview, pdf: RasterPDFSnapshot(bytes: body, preview: preview),
                     workspacePDFBytes: asWorkspacePDF ? body : nil)
    }

    private static func decodeDriveImage(_ body: Data, filename: String) async throws -> ArchiveImagePreview {
        let decode = Task.detached(priority: .userInitiated) {
            do { return try ArchiveImagePreview.decode(body, filename: filename, check: Task.checkCancellation) }
            catch is ArchiveImagePreviewFailure { throw GoogleDriveFailure.imagePreviewUnavailable }
        }
        return try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
    }

    private func readWorkspaceExport(_ before: Metadata, as mimeType: String, grant: Grant, maximum: Int,
                                     reobserve: () async throws -> Metadata) async throws -> (Data, Metadata) {
        guard before.capabilities?.canDownload == true, let version = before.version, !version.isEmpty else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let url = Self.driveURL("/drive/v3/files/" + before.id + "/export", query: [.init(name: "mimeType", value: mimeType)])
        let body = try await send(url, grant: grant, limit: maximum)
        let after = try await reobserve()
        guard after.capabilities?.canDownload == true, after.version == version,
              after.mimeType == before.mimeType, after.name == before.name else { throw GoogleDriveFailure.changed }
        return (body, after)
    }

    private func readSharedDriveWorkspaceExport(_ read: SharedDriveItemRead, as mimeType: String,
                                               maximum: Int) async throws -> (Data, Metadata) {
        guard let selected = read.selected.workspaceExportRevision else { throw GoogleDriveFailure.unsupportedItem }
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        let item = try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFields)
        guard item.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
        let result = try await readWorkspaceExport(item, as: mimeType, grant: live.grant, maximum: maximum) {
            try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFields)
        }
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard after == before, result.1.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
        return result
    }

    /// Prepare one validated Workspace PDF and keep its source authority
    /// separate from the local received-file plan.
    public func prepareWorkspacePDFExport(id: String, in page: GoogleDriveFolderPage?, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable) async throws -> ReceivedFilePlan {
        try await prepareWorkspaceExport(.pdf, id: id, in: page, to: url, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access)
    }

    public func prepareWorkspaceExport(_ format: GoogleDriveWorkspaceExport, id: String, in page: GoogleDriveFolderPage?, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable) async throws -> ReceivedFilePlan {
        guard url.isFileURL, url.pathExtension.lowercased() == format.filenameExtension else { throw FileOperationFailure.invalidRequest }
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        func checkedRevision() throws -> WorkspaceExportRevision {
            let live = try requireConnection(captured.binding, generation: current)
            guard pending == nil else { throw GoogleDriveFailure.changed }
            let item: GoogleDriveSelectedItem
            if let page, page.isSharedDriveBrowser {
                guard let shown = displayedSharedDrivePage(page, for: live),
                      sharedDriveBrowsers[shown.route.location.browserID]?.pending == nil,
                      let listed = shown.page.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
                item = listed
            } else {
                item = try itemForRead(id: id, in: page, connection: live).item
            }
            guard let revision = item.workspaceExportRevision, format == .pdf || item.officeExport == format else {
                throw GoogleDriveFailure.unsupportedItem
            }
            return revision
        }
        let expected = try checkedRevision()
        let name = url.lastPathComponent
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: [name], observing: nil)
        guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
        let body: Data
        if format == .pdf {
            let snapshot = try await readImageSnapshot(id: id, in: page, asWorkspacePDF: true)
            guard snapshot.item.workspaceExportRevision == expected, snapshot.preview.pdfPageCount != nil,
                  let bytes = snapshot.workspacePDFBytes else { throw GoogleDriveFailure.changed }
            body = bytes
        } else {
            body = try await readWorkspaceOfficeExport(format, id: id, in: page, expecting: expected)
            try await format.checkOfficePackage(body)
        }
        guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
        let plan = try await operations.prepareLocalDownload(directory, name: name) { check in
            try check()
            return CloudDownloadProducer(body: body, access: access)
        }
        do {
            guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    private func readWorkspaceOfficeExport(_ format: GoogleDriveWorkspaceExport, id: String, in page: GoogleDriveFolderPage?,
        expecting expected: WorkspaceExportRevision) async throws -> Data {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard read.selected.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
            let result = try await readSharedDriveWorkspaceExport(read, as: format.mediaType, maximum: Self.maximumWorkspaceExportBytes)
            return result.0
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let before = try await observeReadItem(target, grant: live.grant, generation: current)
        guard before.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
        let result = try await readWorkspaceExport(before, as: format.mediaType, grant: live.grant,
            maximum: Self.maximumWorkspaceExportBytes) {
            try await observeReadItem(target, grant: live.grant, generation: current)
        }
        guard result.1.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        try checkReadSelection(target, generation: current)
        return result.0
    }

    /// Preflight the selected local destination before asking Drive for any
    /// bytes. The resulting plan holds that destination and the checked blob.
    public func inspectFolderDownload(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderDownload {
        try await withDownloadFolder(id: id, in: page) { source, root in
            let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60))
            return .init(pageID: page.id, generation: source.generation, itemID: id, snapshot: snapshot)
        }
    }

    public func inspectFolderDuplicate(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard page.items.contains(where: { $0.id == id && page.allowsFolderDuplicate($0) }) else {
            throw GoogleDriveFailure.folderDuplicateUnavailable
        }
        return try await inspectPrivateFolderCopy(id: id, from: page, to: page)
    }

    public func inspectFolderCopyToOtherBrowser(id: String, from page: GoogleDriveFolderPage,
        to otherPage: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard page.items.contains(where: { $0.id == id && otherPage.allowsReceivingMyDriveFolderCopy($0, from: page) })
        else { throw GoogleDriveFailure.folderDuplicateUnavailable }
        return try await inspectPrivateFolderCopy(id: id, from: page, to: otherPage)
    }

    private func inspectPrivateFolderCopy(id: String, from page: GoogleDriveFolderPage,
        to receiver: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard let from = listing(for: page), let to = listing(for: receiver), to.destination != nil,
              !(to.ancestors + [to.current]).contains(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
        do {
            return try await withDownloadFolder(id: id, in: page) { source, root in
                let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60),
                    requiringPrivateCopy: true, requiringCopyCapability: true)
                let files = snapshot.files.enumerated().map { index, file in
                    CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index)
                }
                guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                    matches: { $0.utf8.elementsEqual($1.utf8) }) else { throw GoogleDriveFailure.folderDuplicateUnavailable }
                try checkFolderSelection(to, generation: source.generation)
                let original = GoogleDriveFolderDownload(pageID: page.id, generation: source.generation, itemID: id, snapshot: snapshot)
                return .init(original: original, destinationPage: receiver.id, requiresDifferentName: from.current.id == to.current.id)
            }
        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
            throw GoogleDriveFailure.folderDuplicateUnavailable
        }
    }

    public func nextcloudFolderCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: WebDAVFolderPage)
        async throws -> NextcloudIncomingFolderCopy {
        guard expected.items.contains(where: { $0.id == id && expected.allowsFolderCopyToNextcloud($0) }),
              destination.canCreateFolder, destination.canCreateFileCopy
        else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
        return try await withDownloadFolder(id: id, in: expected) { source, root in
            let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60), requiringPrivateCopy: true)
            let files = snapshot.files.enumerated().map { index, file in
                CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index)
            }
            guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: WebDAVFolderIntent.validName,
                matches: WebDAVFolderIntent.matchesName) else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            let captured = source.generation
            return .init(provider: .googleDrive, destinationPage: destination.id, files: files,
                recheck: { [self] member, deadline, current in
                    try await checkPrivateFolderSource(snapshot, id: id, in: expected,
                        generation: captured, member: member, deadline: deadline, confirming: current)
                }, name: root.name)
        }
    }

    public func oneDriveFileCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: OneDrivePage,
        into child: OneDriveItem? = nil,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveOneDriveFileCopy {
        guard let connection, connection.grant.access == .account, destination.canCreateFolder,
              child.map(destination.canUploadIntoFolder) != false else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: id, in: expected, connection: connection)
        guard !selected.item.isFolder, expected.allowsCopyToOneDrive(selected.item), selected.folder?.current.browserLocation != nil,
              let revision = selected.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation
        let check: @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data? = { [self] read, ready in
            try await checkOneDriveFileSource(selected, revision: revision, generation: current, reading: read, confirming: ready)
        }
        _ = try await check(false, present)
        return .init(destinationPage: destination.id, destinationItem: child?.id, name: revision.name, check: check)
    }

    private func checkOneDriveFileSource(_ selected: FileReadSelection, revision: DriveDownloadRevision, generation current: UUID,
        reading: Bool, confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        try checkReadSelection(selected, generation: current)
        guard await present(), let captured = connection else { throw GoogleDriveFailure.changed }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)
        func observe() async throws -> Metadata {
            let file = try await observeReadItem(selected, grant: live.grant, for: .folderCopySource, generation: current)
            guard file.hasPrivateCopyAccess, file.downloadableRevision == revision,
                  file.name.utf8.elementsEqual(revision.name.utf8), await present() else { throw GoogleDriveFailure.changed }
            try checkReadSelection(selected, generation: current)
            try Task.checkCancellation()
            return file
        }
        let before = try await observe()
        guard reading else { return nil }
        let (body, _) = try await readBlob(before, for: selected, grant: live.grant, generation: current,
            maximum: OneDriveUploadSelection.maximumBytes)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)
        _ = try await observe()
        return body
    }

    public func oneDriveFolderCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: OneDrivePage)
        async throws -> GoogleDriveOneDriveFolderCopy {
        guard destination.canUploadFolder, expected.items.contains(where: {
            $0.id == id && $0.isFolder && expected.allowsCopyToOneDrive($0)
        }) else { throw OneDriveFailure.invalidConnectedFolder }
        do {
            return try await withDownloadFolder(id: id, in: expected) { source, root in
                let childLimit = GoogleDriveOneDriveFolderCopy.maximumChildFolders
                let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60),
                    requiringPrivateCopy: true, privateChildFolderLimit: childLimit)
                let directories: [GoogleDriveOneDriveFolderCopy.Directory] = try snapshot.folders.map { folder in
                    let name = folder == root ? nil : folder.name
                    let files: [CloudUploadGroup.File<Int>] = snapshot.files.enumerated().compactMap { index, file in
                        file.parent == folder ? CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index) : nil
                    }
                    guard name.map(OneDriveSession.acceptsName) != false, files.allSatisfy({ $0.bytes > 0 }),
                          CloudUploadGroup.valid(files, minimum: 0,
                            acceptsName: OneDriveSession.acceptsName, matches: OneDrivePublicationIntent.matches)
                    else { throw OneDriveFailure.invalidConnectedFolder }
                    return .init(name: name, files: files)
                }
                let depth = directories.count > 1 ? 2 : 1
                guard OneDrivePublicationIntent.supportsFolderUpload(destination.folder, creatingLevels: depth)
                else { throw OneDriveFailure.invalidConnectedFolder }
                let captured = source.generation
                return .init(destinationPage: destination.id, name: root.name, directories: directories,
                    check: { [self] member, deadline, current in
                        do {
                            return try await checkPrivateFolderSource(snapshot, id: id, in: expected,
                                generation: captured, member: member, deadline: deadline,
                                privateChildFolderLimit: childLimit, confirming: current)
                        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
                            throw OneDriveFailure.invalidConnectedFolder
                        }
                    })
            }
        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
            throw OneDriveFailure.invalidConnectedFolder
        }
    }

    private func checkPrivateFolderSource(_ snapshot: GoogleDriveFolderTreeSnapshot, id: String, in expected: GoogleDriveFolderPage,
        generation captured: UUID, member: Int?, deadline: ContinuousClock.Instant,
        requiringCopyCapability: Bool = false, privateChildFolderLimit: Int = 0,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        guard generation == captured, member.map(snapshot.files.indices.contains) != false, await current()
        else { throw GoogleDriveFailure.changed }
        return try await withDownloadFolder(id: id, in: expected) { source, root in
            try Task.checkCancellation()
            guard source.generation == captured, ContinuousClock.now < deadline, await current(),
                  try await captureDownloadTree(root, source: source, deadline: deadline, requiringPrivateCopy: true,
                    requiringCopyCapability: requiringCopyCapability, privateChildFolderLimit: privateChildFolderLimit) == snapshot,
                  await current() else { throw GoogleDriveFailure.changed }
            guard let member else { return nil }
            let bytes = try await readDownloadTreeFile(snapshot.files[member], source: source,
                requiringPrivateCopy: true, requiringCopyCapability: requiringCopyCapability)
            guard ContinuousClock.now < deadline, await current() else { throw GoogleDriveFailure.changed }
            return bytes
        }
    }

    public func prepareFolderDownload(_ download: GoogleDriveFolderDownload, in page: GoogleDriveFolderPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL, download.pageID == page.id, download.generation == generation else {
            throw GoogleDriveFailure.changed
        }
        return try await withDownloadFolder(id: download.itemID, in: page) { source, root in
            let name = destination.lastPathComponent
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw GoogleDriveFailure.changed }
                guard try await captureDownloadTree(root, source: source, deadline: deadline) == download.snapshot else {
                    throw GoogleDriveFailure.changed
                }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw GoogleDriveFailure.changed }
                guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.serviceUnavailable }
                let bytes = try await readDownloadTreeFile(file, source: source)
                contents.append(.init(body: bytes, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            let producer = CloudFolderDownloadProducer(manifest: download.snapshot.manifest, contents: contents, access: access)
            let plan = try await operations.prepareLocalFolderDownload(directory, name: name) { check in
                try check()
                return producer
            }
            do {
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkSearchVisit(source)
                return plan
            } catch {
                await operations.discardUnusedReceivedDirectory(plan)
                throw error
            }
        }
    }

    private func withDownloadFolder<Value: Sendable>(id: String, in expected: GoogleDriveFolderPage,
        _ reader: (DriveNameSearch, GoogleDriveFolderTreeSnapshot.Folder) async throws -> Value) async throws -> Value {
        let source: DriveNameSearch, displayed: GoogleDriveFolderPage
        if expected.isSharedDriveBrowser {
            let read = try beginSharedDriveRead(in: expected)
            defer { finishSharedDriveRead(read) }
            let live = try await prepareConnection(read.connection, generation: read.generation)
            let root = try downloadRoot(id, in: read.shown.page)
            try requireSharedDriveRead(read)
            return try await reader(.shared(read, live), root)
        } else {
            guard let origin = listing(for: expected), origin.current.browserLocation != nil,
                  let captured = connection, captured.grant.access == .account else { throw GoogleDriveFailure.changed }
            displayed = origin.page
            let current = generation
            let live = try await prepareConnection(captured, generation: current)
            source = .personal(origin, live, generation: current)
        }
        let root = try downloadRoot(id, in: displayed)
        try checkSearchVisit(source)
        return try await reader(source, root)
    }

    private func downloadRoot(_ id: String, in displayed: GoogleDriveFolderPage) throws -> GoogleDriveFolderTreeSnapshot.Folder {
        guard let item = displayed.items.first(where: { $0.id == id }), displayed.allowsFolderDownload(item),
              let version = item.folderDownloadVersion else { throw GoogleDriveFailure.folderDownloadUnavailable }
        return .init(trail: [.init(id: item.id, name: item.name)], version: version)
    }

    private func captureDownloadTree(_ root: GoogleDriveFolderTreeSnapshot.Folder, source: DriveNameSearch,
        deadline: ContinuousClock.Instant, requiringPrivateCopy: Bool = false,
        requiringCopyCapability: Bool = false, privateChildFolderLimit: Int = 0) async throws -> GoogleDriveFolderTreeSnapshot {
        let limits = CloudFolderDownloadProducer.self
        let rowLimit = requiringPrivateCopy ? CloudUploadGroupReport.maximumFiles + privateChildFolderLimit
            : limits.maximumFiles + limits.maximumFolders
        let fileLimit = requiringPrivateCopy ? CloudUploadGroupReport.maximumFiles : limits.maximumFiles
        let fields = Self.downloadTreeFields + (requiringPrivateCopy ? ",ownedByMe,shared" : "")
        let unavailable: GoogleDriveFailure = requiringPrivateCopy ? .folderCopyToNextcloudUnavailable : .folderDownloadUnavailable
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [GoogleDriveFolderTreeSnapshot.Folder] = []
        var files: [GoogleDriveFolderTreeSnapshot.File] = []
        var remaining = CloudDownloadProducer.maximumBufferedBytes
        var knownIDs: Set<String> = [source.folder.id, root.id]

        func check() throws {
            try Task.checkCancellation()
            try checkSearchVisit(source)
            guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.serviceUnavailable }
        }
        func checkFolder(_ folder: GoogleDriveFolderTreeSnapshot.Folder) async throws -> DriveSearchFolder {
            try check()
            let observed = try await observeSearchFolder(folder.trail, source: source, requiringPrivateCopy: requiringPrivateCopy)
            guard observed.id == folder.id, observed.name.utf8.elementsEqual(folder.name.utf8),
                  observed.versions.last == folder.version else { throw GoogleDriveFailure.changed }
            return observed
        }
        func visit(_ folder: GoogleDriveFolderTreeSnapshot.Folder, relative: [Data]) async throws {
            guard relative.count <= limits.maximumDepth, folders.count <= limits.maximumFolders,
                  source.depth + folder.trail.count <= Self.maximumFolderDepth else { throw unavailable }
            let before = try await checkFolder(folder)
            var cursor = FolderCursor(), rows: [Metadata] = []
            while true {
                try check()
                let page = try await listChildren(of: folder.id, constraints: [], fields: fields,
                    token: cursor.token, grant: source.grant, sharedDriveID: source.sharedDriveID)
                try check()
                guard page.incompleteSearch != true, let wire = page.files, rows.count + wire.count <= rowLimit else {
                    throw unavailable
                }
                let children = try Self.checkedChildren(page, of: folder.id, access: source.grant.access, sharedDrive: source.sharedDriveID)
                guard children.count == wire.count else { throw unavailable }
                rows += children
                guard let next = page.nextPageToken else { break }
                guard cursor.number < 2, cursor.accepts(next) else { throw unavailable }
                cursor = try cursor.next(next)
            }
            guard relative.count < limits.maximumDepth || rows.isEmpty else { throw unavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in rows.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil, knownIDs.insert(row.id).inserted else {
                    throw unavailable
                }
                if requiringPrivateCopy, !row.hasPrivateCopyAccess { throw unavailable }
                let path = relative + [name]
                if row.isFolder, let version = row.sharedDriveVersion {
                    if requiringPrivateCopy, !relative.isEmpty || folders.count > privateChildFolderLimit { throw unavailable }
                    let trail = folder.trail + [.init(id: row.id, name: row.name)]
                    try await visit(.init(trail: trail, version: version), relative: path)
                } else {
                    guard files.count < fileLimit, let revision = row.downloadableRevision,
                          revision.byteCount <= remaining, row.sharedDriveVersion != nil,
                          !requiringCopyCapability || row.capabilities?.canCopy == true,
                          !requiringPrivateCopy || revision.byteCount <= CloudUploadGroupReport.maximumFileBytes else {
                        throw unavailable
                    }
                    remaining -= revision.byteCount
                    nodes.append(.init(components: path, size: UInt64(revision.byteCount)))
                    files.append(.init(id: row.id, parent: folder, revision: revision))
                }
            }
            guard try await checkFolder(folder) == before else { throw GoogleDriveFailure.changed }
        }
        try await visit(root, relative: [])
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw unavailable }
        return .init(manifest: manifest, root: root, folders: folders, files: files)
    }

    private func readDownloadTreeFile(_ file: GoogleDriveFolderTreeSnapshot.File, source: DriveNameSearch,
        requiringPrivateCopy: Bool = false, requiringCopyCapability: Bool = false) async throws -> Data {
        func validate() async throws {
            try checkSearchVisit(source)
            let parent = try await observeSearchFolder(file.parent.trail, source: source, requiringPrivateCopy: requiringPrivateCopy)
            guard parent.id == file.parent.id, parent.name.utf8.elementsEqual(file.parent.name.utf8),
                  parent.versions.last == file.parent.version else { throw GoogleDriveFailure.changed }
            let live: Metadata
            if let sharedDrive = source.sharedDriveID {
                let metadata = Self.fileURL(file.id, query: [.init(name: "supportsAllDrives", value: "true"),
                                                            .init(name: "fields", value: Self.downloadTreeFields)])
                let bytes = try await send(metadata, grant: source.grant, limit: 32 << 10)
                guard let value = try? JSONDecoder().decode(Metadata.self, from: bytes),
                      value.isVisible(to: .account), value.id == file.id, value.isChild(of: parent.id, inSharedDrive: sharedDrive)
                else { throw GoogleDriveFailure.changed }
                live = value
            } else {
                live = try await metadata(file.id, grant: source.grant, for: requiringPrivateCopy ? .folderCopySource : .snapshot,
                    in: parent.id)
            }
            try checkSearchVisit(source)
            if requiringPrivateCopy, !live.hasPrivateCopyAccess { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            guard live.downloadableRevision == file.revision, live.name.utf8.elementsEqual(file.revision.name.utf8),
                  !requiringCopyCapability || live.capabilities?.canCopy == true else {
                throw GoogleDriveFailure.changed
            }
        }
        try await validate()
        var query = [URLQueryItem(name: "alt", value: "media")]
        if source.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        let media = Self.fileURL(file.id, query: query)
        let bytes = try await send(media, grant: source.grant, limit: file.revision.byteCount)
        guard bytes.count == file.revision.byteCount, Data(SHA256.hash(data: bytes)) == file.revision.digest else {
            throw GoogleDriveFailure.changed
        }
        try await validate()
        return bytes
    }

    public func prepareDownload(id: String, in page: GoogleDriveFolderPage? = nil, to url: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable,
                                observing expectedParent: FileOperationSelection? = nil, stagingIn stateDirectory: URL? = nil,
                                receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> ReceivedFilePlan {
        guard let captured = connection, pending == nil, url.isFileURL else { throw GoogleDriveFailure.unsupportedItem }
        if let page, page.isSharedDriveBrowser {
            return try await prepareSharedDriveDownload(id: id, in: page, to: url, using: operations,
                chosenCloudRoots: chosenCloudRoots, retaining: access, observing: expectedParent)
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard let selected = target.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        defer { withExtendedLifetime(access) {} }
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: [url.lastPathComponent], observing: expectedParent)
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        return try await prepareDownloadFile(target, matching: selected, into: directory, name: url.lastPathComponent,
            using: operations, retaining: access, connection: connection, generation: current,
            stagingIn: stateDirectory, receivedBytes: receivedBytes)
    }

    private func prepareSharedDriveDownload(id: String, in page: GoogleDriveFolderPage, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing expectedParent: FileOperationSelection?) async throws -> ReceivedFilePlan {
        let read = try beginSharedDriveItemRead(id: id, in: page)
        defer { finishSharedDriveRead(read.scope); withExtendedLifetime(access) {} }
        guard let revision = read.selected.sharedDriveDownloadRevision else { throw GoogleDriveFailure.unsupportedItem }
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        let name = url.lastPathComponent
        try await operations.checkLocalDownloadDestinations(directory, names: [name], observing: expectedParent)
        let (body, _) = try await readSharedDriveBlob(read, matching: revision)
        let plan = try await operations.prepareLocalDownload(directory, name: name) { check in
            try check()
            return CloudDownloadProducer(body: body, access: access)
        }
        do {
            try requireSharedDriveRead(read.scope)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    private func readSharedDriveBlob(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision) async throws -> (Data, Metadata) {
        try requireSharedDriveRead(read.scope)
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        try await checkSharedDriveBlob(read, matching: revision, grant: live.grant)
        let stored = try await readSharedDriveMedia(read, matching: revision, grant: live.grant)
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard before == after else { throw GoogleDriveFailure.changed }
        return stored
    }

    private func checkSharedDriveBlob(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision, grant: Grant) async throws {
        let live = try await observeSharedDriveItem(read, grant: grant, fields: Self.sharedDriveFileFields)
        guard live.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
    }

    private func readSharedDriveMedia(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision,
                                      grant: Grant) async throws -> (Data, Metadata) {
        try requireSharedDriveRead(read.scope)
        let mediaURL = Self.fileURL(read.selected.id, query: [.init(name: "supportsAllDrives", value: "true"), .init(name: "alt", value: "media")])
        let body = try await send(mediaURL, grant: grant, limit: revision.byteCount)
        let latest = try await observeSharedDriveItem(read, grant: grant, fields: Self.sharedDriveFileFields)
        guard latest.sharedDriveDownloadRevision == revision, body.count == revision.byteCount,
              SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() == revision.sha256 else {
            throw GoogleDriveFailure.changed
        }
        return (body, latest)
    }

    public static func downloadGroupBytes(_ items: [GoogleDriveSelectedItem]) -> Int? {
        guard (2...maximumDownloadGroupCount).contains(items.count), Set(items.map(\.id)).count == items.count else { return nil }
        var total = 0
        for item in items {
            guard let revision = item.downloadableRevision, GoogleDriveCopyHistory.validName(item.name),
                  revision.byteCount <= maximumBufferedDownloadBytes - total else { return nil }
            total += revision.byteCount
        }
        return total
    }

    /// Prepare all checked snapshots before a local file appears. Each plan
    /// owns one output and its own recorded Undo.
    public func prepareDownloads(ids: [String], in page: GoogleDriveFolderPage, to parent: URL,
                                 using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                 retaining access: any Sendable,
                                 observing expectedParent: FileOperationSelection? = nil) async throws -> [ReceivedFilePlan] {
        guard (2...Self.maximumDownloadGroupCount).contains(ids.count), Set(ids).count == ids.count, parent.isFileURL else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if page.isSharedDriveBrowser {
            return try await prepareSharedDriveDownloads(ids, in: page, to: parent, using: operations,
                chosenCloudRoots: chosenCloudRoots, retaining: access, observing: expectedParent)
        }
        guard let captured = connection, pending == nil, let folder = listing(for: page),
              folder.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let targets = try ids.map { try itemForRead(id: $0, in: page, connection: captured) }
        let items = targets.map(\.item)
        guard Self.downloadGroupBytes(items) != nil else { throw GoogleDriveFailure.unsupportedItem }
        let downloads = try targets.map { target in
            guard let revision = target.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
            return (target, revision)
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        defer { withExtendedLifetime(access) {} }
        let directory = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: items.map(\.name), observing: expectedParent)
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        var plans: [ReceivedFilePlan] = []
        do {
            for (target, revision) in downloads {
                try checkFolderSelection(folder, generation: current)
                let plan = try await prepareDownloadFile(target, matching: revision, into: directory, name: target.item.name,
                    using: operations, retaining: access, connection: connection, generation: current)
                plans.append(plan)
            }
            for (target, revision) in downloads {
                let fresh = try await metadata(target.item.id, grant: connection.grant, in: target.parent)
                try checkFolderSelection(folder, generation: current)
                guard fresh.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
            }
            try await validateBrowserRoute(folder, connection: connection, generation: current)
            try await operations.checkLocalDownloadDestinations(directory, names: items.map(\.name), observing: expectedParent)
            try checkFolderSelection(folder, generation: current)
            return plans
        } catch {
            for plan in plans { await operations.discardUnusedReceivedFile(plan) }
            throw error
        }
    }

    private func prepareSharedDriveDownloads(_ ids: [String], in page: GoogleDriveFolderPage, to parent: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing expectedParent: FileOperationSelection?) async throws -> [ReceivedFilePlan] {
        let anchor = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(anchor); withExtendedLifetime(access) {} }
        let targets = try ids.map { try anchor.selecting($0) }
        let items = targets.map { $0.selected.sharedDriveListingItem(includingContent: true) }
        guard Self.downloadGroupBytes(items) != nil else { throw GoogleDriveFailure.unsupportedItem }
        let downloads = try zip(targets, items).map { target, item in
            guard let revision = item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
            return (target, revision)
        }
        let directory = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        let names = items.map(\.name)
        try await operations.checkLocalDownloadDestinations(directory, names: names, observing: expectedParent)
        try requireSharedDriveRead(anchor)
        let live = try await prepareConnection(anchor.connection, generation: anchor.generation)
        try requireSharedDriveRead(anchor)
        let before = try await observeSharedDrive(anchor.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(anchor) }
        var plans: [ReceivedFilePlan] = []
        do {
            for (target, revision) in downloads {
                try await checkSharedDriveBlob(target, matching: revision, grant: live.grant)
                let (body, _) = try await readSharedDriveMedia(target, matching: revision, grant: live.grant)
                let plan = try await operations.prepareLocalDownload(directory, name: target.selected.name) { check in
                    try check()
                    return CloudDownloadProducer(body: body, access: access)
                }
                plans.append(plan)
            }
            try await operations.checkLocalDownloadDestinations(directory, names: names, observing: expectedParent)
            for (target, revision) in downloads {
                try await checkSharedDriveBlob(target, matching: revision, grant: live.grant)
            }
            let after = try await observeSharedDrive(anchor.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(anchor) }
            guard before == after else { throw GoogleDriveFailure.changed }
            return plans
        } catch {
            for plan in plans { await operations.discardUnusedReceivedFile(plan) }
            throw error
        }
    }

    private func prepareDownloadFile(_ target: FileReadSelection, matching selected: DriveDownloadRevision,
                                     into directory: LocalFilePublicationDirectory, name: String,
                                     using operations: RecoverableFileOperations, retaining access: any Sendable,
                                     connection: Connection, generation current: UUID, stagingIn stateDirectory: URL? = nil,
                                     receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> ReceivedFilePlan {
        let before = try await metadata(target.item.id, grant: connection.grant, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        guard before.downloadableRevision == selected else { throw GoogleDriveFailure.changed }
        let producer: CloudDownloadProducer
        if selected.byteCount <= Self.maximumBufferedDownloadBytes {
            let (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Self.maximumBufferedDownloadBytes)
            guard after.downloadableRevision == selected else { throw GoogleDriveFailure.changed }
            producer = .init(body: body, access: access)
        } else {
            guard let stateDirectory else { throw GoogleDriveFailure.downloadStorageUnavailable }
            let body = try await stageDownload(selected, id: before.id, target: target, connection: connection,
                generation: current, stateDirectory: stateDirectory, receivedBytes: receivedBytes)
            producer = .init(staged: body, access: access)
        }
        return try await prepareLocalDownload(producer, in: directory, name: name, using: operations, before: {
            try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        }, after: {
            try checkFolderSelection(target.folder, generation: current)
        })
    }

    private func prepareLocalDownload(_ producer: CloudDownloadProducer, in directory: LocalFilePublicationDirectory, name: String,
        using operations: RecoverableFileOperations, before: () async throws -> Void, after: () async throws -> Void)
        async throws -> ReceivedFilePlan {
        let plan: ReceivedFilePlan
        do {
            try await before()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            try await after()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    private func stageDownload(_ revision: DriveDownloadRevision, id: String, target: FileReadSelection,
        connection: Connection, generation current: UUID, stateDirectory: URL,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws -> ProviderStagedTransferBody {
        let spool = try await ProviderTransferSpool.openGoogleDrive(in: stateDirectory, expectedBytes: revision.byteCount)
        do {
            try checkFolderSelection(target.folder, generation: current)
            let mediaURL = Self.fileURL(id, query: [.init(name: "alt", value: "media")])
            var request = URLRequest(url: mediaURL)
            request.httpMethod = "GET"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            try await transport.receiveMedia(authorized(request, grant: connection.grant), exactBytes: revision.byteCount) { data, offset in
                try await self.checkFolderSelection(target.folder, generation: current)
                try await spool.append(data, offset: offset)
                let written = offset + data.count
                if written == revision.byteCount || (written >> 20) != (offset >> 20) {
                    await receivedBytes?(written, revision.byteCount)
                }
            }
            try checkFolderSelection(target.folder, generation: current)
            let body = try await spool.seal(expectedSHA256: revision.sha256)
            let after = try await metadata(id, grant: connection.grant, in: target.parent)
            try checkFolderSelection(target.folder, generation: current)
            guard after.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
            return body
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    private func readBlob(_ before: Metadata, for target: FileReadSelection, grant: Grant, generation current: UUID,
                          maximum: Int) async throws -> (Data, Metadata) {
        guard let count = before.byteCount, (0...maximum).contains(count),
              let version = before.version, !version.isEmpty, before.capabilities?.canDownload == true else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let body = try await send(Self.fileURL(before.id, query: [.init(name: "alt", value: "media")]), grant: grant, limit: count)
        let after = try await observeReadItem(target, grant: grant, generation: current)
        guard after.capabilities?.canDownload == true, after.name == before.name, after.version == version,
              after.mimeType == before.mimeType, after.size == before.size, after.sha256Checksum == before.sha256Checksum,
              body.count == count else { throw GoogleDriveFailure.changed }
        if let digest = before.sha256Checksum {
            let received = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            guard received == digest.lowercased() else { throw GoogleDriveFailure.changed }
        }
        return (body, after)
    }

    /// Changes one user-specific flag on the file represented by a native row.
    /// A lost response is reconciled with a metadata read, never a second PATCH.
    public func setStarred(_ starred: Bool, id: String, in page: GoogleDriveFolderPage,
                           confirming present: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> GoogleDriveStarOutcome {
        let current = generation
        guard activeStarChanges[id] == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let fromStarred = page.isStarredCollection && !starred
        let selected = try itemForRead(id: id, in: page, connection: captured, allowingCollection: fromStarred)
        guard fromStarred || selected.folder?.current.browserLocation != nil,
              page.allowsChangingStar(selected.item),
              let original = selected.item.starred, original != starred else { throw GoogleDriveFailure.unsupportedItem }
        activeStarChanges[id] = current
        defer { if activeStarChanges[id] == current { activeStarChanges[id] = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let before = try await observeReadItem(selected, grant: connection.grant, for: .star, generation: current)
        guard before.name.utf8.elementsEqual(selected.item.name.utf8), before.isFolder == selected.item.isFolder,
              let prior = before.starred else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        if prior == starred { return .confirmed }

        var request = URLRequest(url: Self.fileURL(id, query: [.init(name: "fields", value: "id,starred")]))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["starred": starred])
        let authorizedRequest = try authorized(request, grant: connection.grant)
        guard await present() else { throw GoogleDriveFailure.changed }
        try checkReadSelection(selected, generation: current)
        _ = try? await transport.send(authorizedRequest, limit: 4_096)

        do {
            try checkReadSelection(selected, generation: current)
            let after = try await metadata(id, grant: connection.grant, for: fromStarred ? .starRemovalReadback : .star, in: selected.parent)
            try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
            try checkReadSelection(selected, generation: current)
            // A successful removal leaves the Starred listing; match the same
            // non-Shared-Drive item and check the new flag directly.
            if fromStarred, after.driveId != nil || after.sharedDriveVersion == nil { return .needsRefresh }
            guard after.name.utf8.elementsEqual(before.name.utf8), after.mimeType == before.mimeType,
                  after.starred == starred else { return .needsRefresh }
            return .confirmed
        } catch { return .needsRefresh }
    }

    public func inspectFolderColors(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderColorReview {
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard page.allowsChangingFolderColor(selected.item), let revision = selected.item.folderColorRevision,
              selected.folder?.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        let prior = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard prior.folderColorRevision == revision, prior.name.utf8.elementsEqual(selected.item.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        let palette = try await folderColorPalette(for: connection)
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        let after = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard pending == nil, after.folderColorRevision == revision, after.name.utf8.elementsEqual(prior.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        let offer = UUID()
        offeredFolderColor = offer
        return .init(currentColor: revision.color, palette: palette, revision: revision, id: offer, itemID: id,
            pageID: page.id, account: connection.binding, generation: current)
    }

    /// A color-only change never retries a PATCH. A separate GET checks the
    /// folder's current color, including when the server response was lost.
    public func changeFolderColor(_ color: GoogleDriveFolderColor, from review: GoogleDriveFolderColorReview,
        in page: GoogleDriveFolderPage, confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        guard offeredFolderColor == review.id else { throw GoogleDriveFailure.changed }
        offeredFolderColor = nil
        guard let captured = connection, captured.grant.access == .account, captured.binding == review.account,
              generation == review.generation, page.id == review.pageID, pending == nil,
              review.palette.contains(color), review.currentColor != color else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: review.itemID, in: page, connection: captured)
        guard page.allowsChangingFolderColor(selected.item), selected.item.folderColorRevision == review.revision else {
            throw GoogleDriveFailure.changed
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
        let before = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
        guard before.folderColorRevision == review.revision, before.name.utf8.elementsEqual(selected.item.name.utf8)
        else { throw GoogleDriveFailure.changed }
        var request = URLRequest(url: Self.fileURL(review.itemID, query: [.init(name: "fields", value: "id,folderColorRgb")]))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["folderColorRgb": color.hex])
        let authorizedRequest = try authorized(request, grant: connection.grant)
        guard await present(), pending == attempt else { throw GoogleDriveFailure.changed }
        try checkReadSelection(selected, generation: current)
        _ = try? await transport.send(authorizedRequest, limit: 4_096)

        do {
            try await validateBrowserRoute(selected.folder, connection: connection, generation: current)
            let after = try await observeReadItem(selected, grant: connection.grant, for: .folderColor, generation: current)
            return after.folderColorRevision?.color == color && after.name.utf8.elementsEqual(before.name.utf8)
        } catch { return false }
    }

    private func folderColorPalette(for connection: Connection) async throws -> [GoogleDriveFolderColor] {
        struct Reply: Decodable {
            struct User: Decodable { let permissionId: String }
            let user: User
            let folderColorPalette: [String]
        }
        let url = Self.driveURL("/drive/v3/about", query: [.init(name: "fields", value: "user(permissionId),folderColorPalette")])
        let body = try await send(url, grant: connection.grant, limit: 8 << 10)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body), (1...48).contains(reply.folderColorPalette.count)
        else { throw GoogleDriveFailure.folderColorsUnavailable }
        guard reply.user.permissionId == connection.account else { throw GoogleDriveFailure.accountChanged }
        let colors = reply.folderColorPalette.compactMap(GoogleDriveFolderColor.init)
        guard colors.count == reply.folderColorPalette.count, Set(colors).count == colors.count
        else { throw GoogleDriveFailure.folderColorsUnavailable }
        return colors
    }

    public func observeRename(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveRenameSelection {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard page.namePrefix == nil, !page.starredOnly,
                  let listed = read.selected.renameObservation(inSharedDrive: read.scope.drive.id, requiringPermission: true) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
            try await requireSharedRenameBaseline(listed, in: read, grant: live.grant)
            return .init(item: listed, folderID: read.scope.folder.id, sharedDriveID: read.scope.drive.id,
                         accountBinding: live.binding, page: page.id, session: read.scope.generation)
        }
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard let listed = target.item.renameWitness, let parent = target.parent,
              page.showsAccountDrive, !page.isSharedDriveBrowser, !page.isAccountCollection,
              page.namePrefix == nil, !page.starredOnly, target.folder?.current.browserLocation != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        try await requireRenameBaseline(listed, for: target, connection: live, generation: current)
        return .init(item: listed, folderID: parent, sharedDriveID: nil, accountBinding: live.binding, page: page.id, session: current)
    }

    public func rename(_ selection: GoogleDriveRenameSelection, to name: String, in page: GoogleDriveFolderPage,
                       history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameOutcome {
        guard GoogleDriveCopyHistory.validName(name), name != selection.name else { throw GoogleDriveFailure.invalidRenameName }
        if selection.sharedDriveID != nil { return try await renameSharedDriveItem(selection, to: name, in: page, history: history) }
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              captured.binding == selection.accountBinding, generation == selection.session, page.id == selection.page else {
            throw GoogleDriveFailure.changed
        }
        let target = try itemForRead(id: selection.item.id, in: page, connection: captured)
        guard target.parent == selection.folderID, target.item.renameWitness == selection.item else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let intent = GoogleDriveRenameIntent(id: attempt, accountBinding: live.binding,
            folderID: selection.folderID, item: selection.item, name: name, sharedDriveID: nil)
        try await requireVacantOwnedItemName(intent.name, in: intent.folderID, grant: live.grant)
        try checkReadSelection(target, generation: current)
        return try await submitRename(intent, grant: live.grant, history: history) {
            try await validateBrowserRoute(target.folder, connection: live, generation: current)
            try await requireVacantOwnedItemName(intent.name, in: intent.folderID, grant: live.grant)
            try await requireRenameBaseline(intent.item, for: target, connection: live, generation: current)
        } observe: {
            try await checkRecordedRename(intent, in: target.folder, connection: live, generation: current)
        }
    }

    private func renameSharedDriveItem(_ selection: GoogleDriveRenameSelection, to name: String, in page: GoogleDriveFolderPage,
                                       history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameOutcome {
        let read = try beginSharedDriveItemRead(id: selection.item.id, in: page)
        defer { finishSharedDriveRead(read.scope) }
        let scope = read.scope
        guard page.namePrefix == nil, !page.starredOnly, page.id == selection.page, scope.generation == selection.session,
              scope.connection.binding == selection.accountBinding, scope.drive.id == selection.sharedDriveID,
              scope.folder.id == selection.folderID,
              read.selected.renameObservation(inSharedDrive: scope.drive.id, requiringPermission: true) == selection.item else {
            throw GoogleDriveFailure.changed
        }
        let live = try await prepareConnection(scope.connection, generation: scope.generation)
        let intent = GoogleDriveRenameIntent(id: scope.attempt, accountBinding: live.binding,
            folderID: selection.folderID, item: selection.item, name: name, sharedDriveID: scope.drive.id)
        try await requireVacantSharedDriveName(name, in: scope, grant: live.grant)
        return try await submitRename(intent, grant: live.grant, history: history) {
            try await requireVacantSharedDriveName(name, in: scope, grant: live.grant)
            try await requireSharedRenameBaseline(intent.item, in: read, grant: live.grant)
        } observe: {
            try await checkRecordedSharedRename(intent, in: scope, grant: live.grant)
        }
    }

    private func submitRename(_ intent: GoogleDriveRenameIntent, grant: Grant, history: GoogleDriveRenameHistory,
                              revalidate: () async throws -> Void,
                              observe: () async throws -> RecordedRenameState) async throws -> GoogleDriveRenameOutcome {
        var query: [URLQueryItem] = [.init(name: "fields", value: "id,name,version")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: query))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["name": intent.name])
        let authorizedRequest = try authorized(request, grant: grant)
        let receipt = try await history.add(intent)
        do {
            try await revalidate()
            guard grant.isCurrent else { throw GoogleDriveFailure.changed }
            try Task.checkCancellation()
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notSubmittedWithPendingRecord }
            throw error
        }

        // Update the name of this ID once. Drive permits duplicate names and
        // does not document a version precondition for this metadata request.
        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            let state = try await observe()
            guard state == .requestedName else { return .needsReview }
            return .requestedNameVisible(privateRecordPending: await retireKnownRename(receipt, history: history))
        } catch { return .needsReview }
    }

    public func verifyRename(_ review: GoogleDriveRenameReview, in page: GoogleDriveFolderPage,
                             history: GoogleDriveRenameHistory) async throws -> GoogleDriveRenameReviewOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let intent = review.intent
        if let drive = intent.sharedDriveID {
            let scope = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(scope) }
            guard scope.drive.id == drive, scope.folder.id == intent.folderID else { throw GoogleDriveFailure.changed }
            let record = try await history.reserveReview(review)
            let live = try await prepareConnection(scope.connection, generation: scope.generation)
            switch try await checkRecordedSharedRename(intent, in: scope, grant: live.grant) {
            case .requestedName:
                return .requestedNameVisible(privateRecordPending: await retireKnownRename(record, history: history))
            case .priorName: return .originalNameVisible
            case .uncertain: return .needsReview
            }
        }
        guard !page.isSharedDriveBrowser, !page.isAccountCollection, let listed = listing(for: page),
              try accountCopyFolder(in: page, connection: captured)?.id == intent.folderID else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let record = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        switch try await checkRecordedRename(intent, in: listed, connection: live, generation: current) {
        case .requestedName:
            return .requestedNameVisible(privateRecordPending: await retireKnownRename(record, history: history))
        case .priorName: return .originalNameVisible
        case .uncertain: return .needsReview
        }
    }

    private func requireVacantOwnedItemName(_ name: String, in folderID: String, grant: Grant) async throws {
        let predicate = "name = '\(Self.escapedQueryText(name))'"
        let response = try await listChildren(of: folderID, constraints: [predicate],
            fields: "id,name,mimeType,parents,driveId,trashed,isAppAuthorized", token: nil, grant: grant)
        guard let returned = response.files, response.nextPageToken == nil, response.incompleteSearch != true else {
            throw GoogleDriveFailure.changed
        }
        let matches = try Self.checkedChildren(response, of: folderID, access: .account) {
            $0.name.utf8.elementsEqual(name.utf8)
        }
        guard matches.count == returned.count else { throw GoogleDriveFailure.changed }
        guard matches.isEmpty else { throw GoogleDriveFailure.copyNameTaken }
    }

    private func requireRenameBaseline(_ listed: GoogleDriveItemRevision, for target: FileReadSelection, connection: Connection,
                                       generation current: UUID) async throws {
        let file = try await observeReadItem(target, grant: connection.grant, for: .rename, generation: current)
        guard file.renameObservation(requiringPermission: true) == listed,
              file.name.utf8.elementsEqual(listed.name.utf8) else { throw GoogleDriveFailure.changed }
    }

    private func requireSharedRenameBaseline(_ listed: GoogleDriveItemRevision, in read: SharedDriveItemRead,
                                             grant: Grant) async throws {
        let scope = read.scope
        try requireSharedDriveRead(scope)
        let before = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        let item = try await observeSharedDriveItem(read, grant: grant,
            fields: Self.sharedDriveFileFacts + ",headRevisionId,capabilities(canRename)")
        let after = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        guard before == after, item.renameObservation(inSharedDrive: scope.drive.id, requiringPermission: true) == listed,
              item.name.utf8.elementsEqual(listed.name.utf8) else { throw GoogleDriveFailure.changed }
    }

    private enum RecordedRenameState { case requestedName, priorName, uncertain }

    private func checkRecordedRename(_ intent: GoogleDriveRenameIntent, in folder: FolderListing?,
                                     connection: Connection, generation current: UUID) async throws -> RecordedRenameState {
        guard folder?.current.id == intent.folderID, connection.binding == intent.accountBinding else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        let live = try await metadata(intent.item.id, grant: connection.grant, for: .rename, in: intent.folderID)
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        try checkFolderSelection(folder, generation: current)
        return Self.recordedRenameState(intent, item: live.renameObservation())
    }

    private func checkRecordedSharedRename(_ intent: GoogleDriveRenameIntent, in scope: SharedDriveRead,
                                           grant: Grant) async throws -> RecordedRenameState {
        guard scope.drive.id == intent.sharedDriveID, scope.folder.id == intent.folderID,
              scope.connection.binding == intent.accountBinding else { throw GoogleDriveFailure.changed }
        try requireSharedDriveRead(scope)
        let before = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        let url = Self.fileURL(intent.item.id, query: [.init(name: "supportsAllDrives", value: "true"),
            .init(name: "fields", value: Self.sharedDriveFileFacts + ",headRevisionId")])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(scope)
        let file = try JSONDecoder().decode(Metadata.self, from: bytes)
        guard file.isVisible(to: .account), file.id == intent.item.id,
              file.isChild(of: scope.folder.id, inSharedDrive: scope.drive.id) else { return .uncertain }
        let after = try await observeSharedDrive(scope.shown.route.trail, grant: grant) { try requireSharedDriveRead(scope) }
        guard before == after else { return .uncertain }
        return Self.recordedRenameState(intent, item: file.renameObservation(inSharedDrive: scope.drive.id))
    }

    private static func recordedRenameState(_ intent: GoogleDriveRenameIntent,
                                            item: GoogleDriveItemRevision?) -> RecordedRenameState {
        guard let item, item.identifiesSameItem(as: intent.item) else { return .uncertain }
        if item.name.utf8.elementsEqual(intent.name.utf8), item.version > intent.item.version { return .requestedName }
        if item.name.utf8.elementsEqual(intent.item.name.utf8), item.version >= intent.item.version { return .priorName }
        return .uncertain
    }

    /// Reports any private record still needing review after a verified name.
    private func retireKnownRename(_ receipt: GoogleDriveRenameHistory.Reservation, history: GoogleDriveRenameHistory) async -> Bool {
        do { try await history.retire(receipt); return false }
        catch { return true }
    }

    public func selectedBrowserLink(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> URL {
        if let page, page.isSharedDriveBrowser {
            let observed = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "webViewLink")
            return try Self.checkedBrowserLink(observed.file)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let file = try await observeReadItem(target, grant: connection.grant, for: .browserLink, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        guard file.isFolder == target.item.isFolder else { throw GoogleDriveFailure.browserLinkUnavailable }
        return try Self.checkedBrowserLink(file)
    }

    private static func checkedBrowserLink(_ file: Metadata) throws -> URL {
        guard file.mimeType != "application/vnd.google-apps.shortcut", let value = file.webViewLink,
              let link = browserLink(value, for: file.id, isFolder: file.isFolder) else {
            throw GoogleDriveFailure.browserLinkUnavailable
        }
        return link
    }

    public func selectedItemProperties(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveItemProperties {
        if page.isSharedDriveBrowser { return try await selectedSharedDriveProperties(id: id, in: page) }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard target.collection != nil || target.folder?.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let includesMedia = connection.grant.access == .account && target.collection == nil && target.item.sharingVersion != nil
        let file = try await observeReadItem(target, grant: connection.grant,
            for: includesMedia ? .propertiesWithMedia : .properties, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let starred: Bool? = switch target.collection?.collection {
        case .starred: true
        case .sharedWithMe, .recent, .trash: nil
        case nil: file.starred
        }
        let item = file.propertiesItem(starred: starred, collection: target.collection?.collection)
        guard item.name.utf8.elementsEqual(target.item.name.utf8), item.isFolder == target.item.isFolder,
              item.workspaceKind == target.item.workspaceKind else { throw GoogleDriveFailure.changed }
        return .init(item: item, containingFolder: page.path, mediaType: file.displayedMediaType, reportedSHA256: file.storedSHA256,
            createdAt: file.createdAt, ownedByAccount: file.ownedByMe, canDownload: file.capabilities?.canDownload,
            canAddChildren: target.collection == nil ? file.capabilities?.canAddChildren : nil,
            accountCollection: target.collection?.collection, media: includesMedia && file.sharedDriveVersion == target.item.sharingVersion
                ? file.reportedMedia : nil)
    }

    private func selectedSharedDriveProperties(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveItemProperties {
        let (file, driveName) = try await inspectSharedDriveItem(id: id, in: page,
            additionalFields: "createdTime,sha256Checksum,\(Self.itemStorageFields),capabilities(canDownload),\(GoogleDriveItemProperties.Media.fields)")
        return .init(item: file.propertiesItem(starred: nil), containingFolder: page.path, mediaType: file.displayedMediaType,
            reportedSHA256: file.storedSHA256,
            createdAt: file.createdAt, ownedByAccount: nil, canDownload: file.capabilities?.canDownload,
            canAddChildren: nil, sharedDriveName: driveName, media: file.sharedDriveVersion == nil ? nil : file.reportedMedia)
    }

    public func selectedItemSharing(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveSharingReport {
        let report = try await selectedItemReport(id: id, in: page, unavailable: .sharingDetailsUnavailable) { grant, inSharedDrive in
            try await sharingPage(for: id, grant: grant, inSharedDrive: inSharedDrive)
        }
        return try .decode(report.data, inheritedPermissionsDisabled: report.inheritedPermissionsDisabled,
                           canCheckAccessRequests: report.canShare)
    }

    public func selectedItemAccessRequests(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveAccessRequests {
        let report = try await selectedItemReport(id: id, in: page, unavailable: .accessRequestsUnavailable,
                                                  requiresSharing: true) { grant, _ in
            let url = Self.driveURL("/drive/v3/files/\(id)/accessproposals", query: [
                .init(name: "fields", value: GoogleDriveAccessRequests.fields),
                .init(name: "pageSize", value: String(GoogleDriveAccessRequests.pageSize))
            ])
            return try await send(url, grant: grant, limit: GoogleDriveAccessRequests.maximumBytes)
        }
        return try .decode(report.data, fileID: id)
    }

    public func selectedItemComments(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveCommentReport {
        guard let item = page.items.first(where: { $0.id == id }), page.canReadComments(on: item) else {
            throw GoogleDriveFailure.commentsUnavailable
        }
        let report = try await selectedItemReport(id: id, in: page, unavailable: .commentsUnavailable) { grant, _ in
            let url = Self.driveURL("/drive/v3/files/\(id)/comments", query: [
                .init(name: "fields", value: GoogleDriveCommentReport.fields),
                .init(name: "includeDeleted", value: "false"),
                .init(name: "pageSize", value: String(GoogleDriveCommentReport.maximumEntries))
            ])
            return try await send(url, grant: grant, limit: GoogleDriveCommentReport.maximumBytes)
        }
        return try .decode(report.data)
    }

    private func selectedItemReport(id: String, in page: GoogleDriveFolderPage, unavailable: GoogleDriveFailure, requiresSharing: Bool = false,
                                    fetch: (Grant, Bool) async throws -> Data) async throws
        -> (data: Data, inheritedPermissionsDisabled: Bool?, canShare: Bool) {
        guard pending == nil, let item = page.items.first(where: { $0.id == id }),
              page.canReadSharing(of: item), let version = item.sharingVersion,
              let captured = connection, captured.grant.access == .account else {
            throw unavailable
        }
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            let scope = read.scope
            defer { finishSharedDriveRead(scope) }
            let live = try await prepareConnection(scope.connection, generation: scope.generation)
            let trail = scope.shown.route.trail
            let fields = Self.sharedDriveFileFacts + ",inheritedPermissionsDisabled,capabilities(canShare)"
            let before = try await observeSharedDrive(trail, grant: live.grant) { try requireSharedDriveRead(scope) }
            let file = try await observeSharedDriveItem(read, grant: live.grant, fields: fields)
            if requiresSharing, file.capabilities?.canShare != true { throw unavailable }
            let data = try await fetch(live.grant, true)
            let after = try await observeSharedDrive(trail, grant: live.grant) { try requireSharedDriveRead(scope) }
            let checked = try await observeSharedDriveItem(read, grant: live.grant, fields: fields)
            guard before == after, file.inheritedPermissionsDisabled == checked.inheritedPermissionsDisabled else {
                throw GoogleDriveFailure.changed
            }
            let canShare = file.capabilities?.canShare == true && checked.capabilities?.canShare == true
            if requiresSharing, !canShare { throw unavailable }
            return (data, checked.inheritedPermissionsDisabled, canShare)
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.folder?.current.browserLocation != nil, target.item.sharingVersion == version else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        func observe() async throws -> Metadata {
            let file = try await observeReadItem(target, grant: live.grant, for: .sharingDetails, generation: current)
            guard file.sharedDriveVersion == version, file.name.utf8.elementsEqual(item.name.utf8),
                  file.isFolder == item.isFolder, file.item.workspaceKind == item.workspaceKind
            else { throw GoogleDriveFailure.changed }
            return file
        }
        let before = try await observe()
        if requiresSharing, before.capabilities?.canShare != true { throw unavailable }
        let data = try await fetch(live.grant, false)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let after = try await observe()
        guard before.inheritedPermissionsDisabled == after.inheritedPermissionsDisabled, before.mimeType == after.mimeType else {
            throw GoogleDriveFailure.changed
        }
        let canShare = before.capabilities?.canShare == true && after.capabilities?.canShare == true
        if requiresSharing, !canShare { throw unavailable }
        return (data, after.inheritedPermissionsDisabled, canShare)
    }

    private func sharingPage(for id: String, grant: Grant, inSharedDrive: Bool) async throws -> Data {
        var query: [URLQueryItem] = [
            .init(name: "fields", value: "permissions(id,type,role,displayName,emailAddress,domain,allowFileDiscovery,expirationTime,permissionDetails(inherited),deleted,view,pendingOwner),nextPageToken"),
            .init(name: "includePermissionsForView", value: "published"),
            .init(name: "pageSize", value: String(GoogleDriveSharingReport.pageSize))
        ]
        if inSharedDrive { query.append(.init(name: "supportsAllDrives", value: "true")) }
        let url = Self.driveURL("/drive/v3/files/\(id)/permissions", query: query)
        return try await send(url, grant: grant, limit: GoogleDriveSharingReport.maximumBytes)
    }

    private func inspectSharedDriveItem(id: String, in page: GoogleDriveFolderPage,
                                        additionalFields: String) async throws -> (file: Metadata, driveName: String) {
        let read = try beginSharedDriveItemRead(id: id, in: page)
        defer { finishSharedDriveRead(read.scope) }
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        let file = try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFacts + "," + additionalFields)
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard after == before else { throw GoogleDriveFailure.changed }
        return (file, read.scope.drive.name)
    }

    private func beginSharedDriveItemRead(id: String, in page: GoogleDriveFolderPage) throws -> SharedDriveItemRead {
        let scope = try beginSharedDriveRead(in: page)
        do { return try scope.selecting(id) }
        catch {
            finishSharedDriveRead(scope)
            throw error
        }
    }

    private func beginSharedDriveRead(in page: GoogleDriveFolderPage) throws -> SharedDriveRead {
        guard pending == nil, let captured = connection, let shown = displayedSharedDrivePage(page, for: captured),
              sharedDriveBrowsers[shown.route.location.browserID]?.pending == nil else {
            throw GoogleDriveFailure.changed
        }
        guard let drive = shown.route.trail.first, let folder = shown.route.trail.last else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let attempt = UUID()
        sharedDriveBrowsers[shown.route.location.browserID]?.pending = attempt
        return .init(shown: shown, drive: drive, folder: folder, connection: captured,
                     generation: generation, attempt: attempt)
    }

    private func displayedSharedDrivePage(_ page: GoogleDriveFolderPage, for connection: Connection) -> SharedDrivePage? {
        guard connection.grant.access == .account, let location = page.browserPath.last,
              let browser = sharedDriveBrowsers[location.browserID], browser.accountBinding == connection.binding,
              let shown = browser.displayed, shown.page.id == page.id, shown.route.location == location else { return nil }
        return shown
    }

    private func requireSharedDriveRead(_ read: SharedDriveRead) throws {
        _ = try requireConnection(read.connection.binding, generation: read.generation)
        guard sharedDriveBrowsers[read.browserID]?.pending == read.attempt,
              sharedDriveBrowsers[read.browserID]?.displayed?.page.id == read.shown.page.id else { throw CancellationError() }
    }

    private func finishSharedDriveRead(_ read: SharedDriveRead) {
        if sharedDriveBrowsers[read.browserID]?.pending == read.attempt { sharedDriveBrowsers[read.browserID]?.pending = nil }
    }

    private func observeSharedDriveItem(_ read: SharedDriveItemRead, grant: Grant, fields: String) async throws -> Metadata {
        try requireSharedDriveRead(read.scope)
        let selected = read.selected
        let requiresStar = read.scope.shown.page.starredOnly
        let checkedFields = requiresStar && !fields.split(separator: ",").contains("starred") ? fields + ",starred" : fields
        let url = Self.fileURL(selected.id, query: [.init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: checkedFields)])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(read.scope)
        guard let file = try? JSONDecoder().decode(Metadata.self, from: bytes), file.isVisible(to: .account),
              file.id == selected.id, file.isChild(of: read.scope.folder.id, inSharedDrive: read.scope.drive.id),
              file.name.utf8.elementsEqual(selected.name.utf8), file.mimeType == selected.mimeType,
              file.sharedDriveVersion == selected.sharedDriveVersion,
              file.size == selected.size, file.modifiedTime == selected.modifiedTime,
              !requiresStar || file.starred == true else {
            throw GoogleDriveFailure.changed
        }
        return file
    }

    public func observeGoogleDocForEditing(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> GoogleDocsEditCapture {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.unsupportedItem }
        let target = try editableDocTarget(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await observeEditableDocument(target, connection: connection, generation: current)
        return .init(revision: observed.revision, session: current, accountBinding: connection.binding, page: page)
    }

    public func prepareGoogleDocInsertion(in capture: GoogleDocsEditCapture, text: String, atUTF16 offset: Int) throws -> GoogleDocsPreparedEdit {
        try offerGoogleDocEdit(in: capture) { try capture.revision.inserting(text, atUTF16: offset) }
    }

    public func prepareGoogleDocReplacement(in capture: GoogleDocsEditCapture, text: String) throws -> GoogleDocsPreparedEdit {
        try offerGoogleDocEdit(in: capture) { try capture.revision.replacingParagraph(with: text) }
    }

    private func offerGoogleDocEdit(in capture: GoogleDocsEditCapture,
        makeEdit: () throws -> GoogleDocsTextRevision.Edit) throws -> GoogleDocsPreparedEdit {
        guard pending == nil, let connection, generation == capture.session,
              connection.binding == capture.accountBinding else { throw GoogleDriveFailure.changed }
        _ = try editableDocTarget(id: capture.revision.documentID, in: capture.page, connection: connection)
        let edit = try makeEdit()
        let attempt = UUID()
        offeredDocumentEdit = attempt
        return .init(capture: capture, edit: edit, id: attempt)
    }

    public static func validGoogleDocInsertionText(_ text: String) -> Bool { GoogleDocsTextRevision.validInsertionText(text) }
    public static func validGoogleDocReplacementText(_ text: String) -> Bool { GoogleDocsTextRevision.validReplacementText(text) }

    public func applyGoogleDocInsertion(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        guard plan.edit.removedLength == nil else { throw GoogleDriveFailure.unsupportedItem }
        return try await applyGoogleDocEdit(plan, history: history)
    }

    public func applyGoogleDocReplacement(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        guard plan.edit.removedLength != nil else { throw GoogleDriveFailure.unsupportedItem }
        return try await applyGoogleDocEdit(plan, history: history)
    }

    private func applyGoogleDocEdit(_ plan: GoogleDocsPreparedEdit, history: GoogleDocsEditHistory) async throws -> GoogleDocsEditOutcome {
        let original = plan.capture.revision, edit = plan.edit
        guard pending == nil, let captured = connection, generation == plan.capture.session,
              captured.binding == plan.capture.accountBinding, offeredDocumentEdit == plan.id else { throw GoogleDriveFailure.changed }
        let target = try editableDocTarget(id: original.documentID, in: plan.capture.page, connection: captured)
        offeredDocumentEdit = nil
        let current = generation
        pending = plan.id
        defer { if pending == plan.id { pending = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let fresh = try await observeEditableDocument(target, connection: connection, generation: current)
        guard fresh.revision.revisionID == original.revisionID,
              fresh.revision.digest == edit.beforeDigest else { throw GoogleDriveFailure.changed }
        let request = try original.batchRequest(for: edit)
        let intent = GoogleDocsEditIntent(version: edit.removedLength == nil ? 1 : 2, id: plan.id, accountBinding: connection.binding,
            documentID: original.documentID, tabID: edit.tabID, beforeRevision: original.revisionID,
            index: edit.index, length: edit.text.utf16.count, beforeDigest: edit.beforeDigest, expectedDigest: edit.expectedDigest,
            removedLength: edit.removedLength)
        try await history.begin(intent)

        let authorizedRequest: URLRequest
        do {
            try checkFolderSelection(target.folder, generation: current)
            let beforeSend = try await metadata(original.documentID, grant: connection.grant, for: .documentEdit, in: target.parent)
            guard beforeSend.canEditDocument, beforeSend.name.utf8.elementsEqual(target.item.name.utf8),
                  beforeSend.version == fresh.version else { throw GoogleDriveFailure.changed }
            try await validateBrowserRoute(target.folder, connection: connection, generation: current)
            authorizedRequest = try authorized(request, grant: connection.grant)
        } catch {
            if await Self.clearEdit(intent, history: history) { throw error }
            return .rejected(privateReviewPending: true)
        }

        switch await transport.submitDocumentEdit(authorizedRequest) {
        case .rejected:
            return .rejected(privateReviewPending: !(await Self.clearEdit(intent, history: history)))
        case .unconfirmed:
            return .unconfirmed
        case .accepted(let response):
            guard let accepted = original.acknowledgedRevision(response, requestCount: edit.requestCount) else { return .acceptedNeedsReview }
            do {
                let record = Task.detached(priority: .utility) { try await history.acknowledge(intent, at: accepted) }
                try await record.value
                try check(generation: current)
                let observed = try await observeEditableDocument(target, connection: connection, generation: current).revision
                guard observed.revisionID == accepted, observed.tabID == intent.tabID, observed.digest == intent.expectedDigest else {
                    return .acceptedNeedsReview
                }
            } catch { return .acceptedNeedsReview }
            return .verified(privateReviewPending: !(await Self.clearEdit(intent, history: history)))
        }
    }

    public func reviewGoogleDocInsertion(id: String, in page: GoogleDriveFolderPage? = nil,
                                         history: GoogleDocsEditHistory) async throws -> GoogleDocsColdReview {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.unsupportedItem }
        let target = try editableDocTarget(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let record = try await history.find(accountBinding: captured.binding, documentID: id)
        try checkFolderSelection(target.folder, generation: current)
        guard let record else { return .noRecordedEdit }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await observeEditableDocument(target, connection: connection, generation: current).revision
        let intent = record.intent
        guard observed.tabID == intent.tabID else { return .needsReview }
        if observed.digest == intent.expectedDigest {
            guard let accepted = record.acceptedRevision else { return .expectedEditPresentUnconfirmed }
            guard observed.revisionID == accepted else { return .needsReview }
            return .verified(privateReviewPending: !(await Self.clearEdit(intent, history: history)))
        }
        if record.acceptedRevision == nil, observed.revisionID == intent.beforeRevision,
           observed.digest == intent.beforeDigest { return .priorRevisionStillVisible }
        return .needsReview
    }

    private func editableDocTarget(id: String, in page: GoogleDriveFolderPage?, connection: Connection) throws -> FileReadSelection {
        let target = try itemForRead(id: id, in: page, connection: connection)
        guard target.item.textRepresentation == .googleDocsMarkdown else { throw GoogleDriveFailure.unsupportedItem }
        return target
    }

    private func observeEditableDocument(_ target: FileReadSelection, connection: Connection,
                                         generation current: UUID) async throws -> (revision: GoogleDocsTextRevision, version: String) {
        let item = target.item, grant = connection.grant
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await metadata(item.id, grant: grant, for: .documentEdit, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        guard before.canEditDocument, before.name.utf8.elementsEqual(item.name.utf8),
              let version = before.version, !version.isEmpty else { throw GoogleDriveFailure.unsupportedItem }
        let data = try await send(GoogleDocsTextRevision.observationURL(documentID: item.id), grant: grant,
                                  limit: GoogleDocsTextRevision.maximumResponseBytes)
        try checkFolderSelection(target.folder, generation: current)
        let document = try GoogleDocsTextRevision.decode(data, expecting: item.id)
        let after = try await metadata(item.id, grant: grant, for: .documentEdit, in: target.parent)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        guard after.canEditDocument, after.version == version,
              after.name.utf8.elementsEqual(item.name.utf8) else { throw GoogleDriveFailure.changed }
        return (document, version)
    }

    private static func clearEdit(_ intent: GoogleDocsEditIntent, history: GoogleDocsEditHistory) async -> Bool {
        // Settling a known result is private bookkeeping. Cancellation of
        // the presentation must not turn it back into a possible submission.
        let job = Task.detached(priority: .utility) { try await history.retire(intent) }
        return (try? await job.value) != nil
    }

    public func disconnect() async {
        let closing = renewal
        closing?.task.cancel()
        generation = UUID()
        pending = nil
        offeredDocumentEdit = nil
        offeredTrashChange = nil
        offeredMove = nil
        offeredFolderColor = nil
        activeStarChanges.removeAll()
        connection = nil
        folder = nil
        browsers.removeAll()
        accountCollections.removeAll()
        sharedDriveBrowsers.removeAll()
        if let closing {
            _ = await closing.task.result
            if renewal?.id == closing.id { renewal = nil }
        }
    }

    private func check(generation expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let token_type: String
        let scope: String
        let expires_in: Int
        let refresh_token: String?
        let refresh_token_expires_in: Int?
    }
    private struct AccountResponse: Decodable {
        struct User: Decodable {
            let permissionId: String
            private let displayName: String?
            private let emailAddress: String?

            private enum CodingKeys: String, CodingKey {
                case permissionId, displayName, emailAddress
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                permissionId = try values.decode(String.self, forKey: .permissionId)
                displayName = try? values.decodeIfPresent(String.self, forKey: .displayName)
                emailAddress = try? values.decodeIfPresent(String.self, forKey: .emailAddress)
            }

            var displayLabel: String? {
                if let name = Self.visibleLabel(displayName) { return name }
                guard let email = Self.visibleLabel(emailAddress),
                      !email.unicodeScalars.contains(where: CharacterSet.whitespaces.contains) else { return nil }
                let parts = email.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
                return email
            }

            private static func visibleLabel(_ value: String?) -> String? {
                guard let value, (1...200).contains(value.utf8.count),
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        struct StorageQuota: Decodable {
            let usage: String?, limit: String?
            let usageInDrive: String?, usageInDriveTrash: String?

            private enum CodingKeys: String, CodingKey { case usage, limit, usageInDrive, usageInDriveTrash }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                usage = try values.decodeIfPresent(String.self, forKey: .usage)
                limit = try values.decodeIfPresent(String.self, forKey: .limit)
                usageInDrive = try? values.decode(String.self, forKey: .usageInDrive)
                usageInDriveTrash = try? values.decode(String.self, forKey: .usageInDriveTrash)
            }

            var summary: GoogleDriveStorageSummary? {
                func count(_ value: String?) -> UInt64? {
                    guard let value, (1...19).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
                          let bytes = Int64(value) else { return nil }
                    return UInt64(bytes)
                }
                let capacity = count(limit)
                guard let used = count(usage), limit == nil || capacity != nil else { return nil }
                return .init(usedBytes: used, limitBytes: capacity, driveBytes: count(usageInDrive),
                             trashedBytes: count(usageInDriveTrash))
            }
        }
        let user: User
        let storageQuota: StorageQuota?

        private enum CodingKeys: String, CodingKey { case user, storageQuota }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            user = try values.decode(User.self, forKey: .user)
            storageQuota = try? values.decode(StorageQuota.self, forKey: .storageQuota)
        }
    }

    private func authorize(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                           clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                           generation current: UUID) async throws -> Connection {
        guard connection?.grant.access != .account, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        guard picker.state == callback.attemptState else { throw GoogleDriveFailure.invalidCallback }
        let grant = try await exchange(picker.attempt, code: callback.code, access: .picker, clientSecret: clientSecret)
        try check(generation: current)
        let account: String
        do { account = try await accountProfile(grant).user.permissionId }
        catch GoogleDriveFailure.serviceUnavailable { throw GoogleDriveFailure.accountCheckUnavailable }
        catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.accountCheckUnavailable
        }
        try check(generation: current)
        if let connection, connection.account != account || connection.clientID != picker.clientID {
            throw GoogleDriveFailure.accountChanged
        }
        return .init(account: account, grant: grant, clientID: picker.clientID, items: connection?.items ?? [])
    }

    private func exchange(_ attempt: GoogleDriveOAuthAttempt, code: String, access: Access,
                          clientSecret: GoogleDriveDesktopPicker.ClientSecret?) async throws -> Grant {
        try await requestGrant(parameters: [
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "code", value: code),
            .init(name: "client_id", value: attempt.clientID),
            .init(name: "redirect_uri", value: attempt.redirectURL.absoluteString),
            .init(name: "code_verifier", value: attempt.verifier),
        ], access: access, clientSecret: clientSecret)
    }

    private func requestGrant(parameters input: [URLQueryItem], access: Access, clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                              retainingRefresh saved: GoogleDriveRememberedAccount? = nil) async throws -> Grant {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        var parameters = input
        if let clientSecret { parameters.append(.init(name: "client_secret", value: clientSecret.value)) }
        form.queryItems = parameters
        guard let fields = form.percentEncodedQuery else { throw GoogleDriveFailure.invalidConfiguration }
        request.httpBody = Data(fields.replacingOccurrences(of: "+", with: "%2B").utf8)
        let data: Data
        do { data = try await transport.send(request, limit: 16 << 10) }
        catch GoogleDriveFailure.serviceUnavailable { throw GoogleDriveFailure.authorizationExchangeUnavailable }
        catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.authorizationExchangeUnavailable
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !token.access_token.isEmpty, token.access_token.utf8.count <= 4_096,
              token.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              token.token_type.caseInsensitiveCompare("Bearer") == .orderedSame,
              GoogleDriveOAuthAttempt.includesExactly(access.scope, in: token.scope), (1...86_400).contains(token.expires_in) else {
            throw GoogleDriveFailure.authorizationRefused
        }
        var result = Grant(value: token.access_token, expires: .now + .seconds(token.expires_in), access: access)
        if access == .account {
            let refresh = token.refresh_token ?? saved?.refreshToken
            guard refresh.map({ (1...4_096).contains($0.utf8.count) && $0.utf8.allSatisfy({ (33...126).contains($0) }) }) ?? true,
                  token.refresh_token_expires_in.map({ (1...315_360_000).contains($0) }) ?? true else {
                throw GoogleDriveFailure.authorizationRefused
            }
            result.refreshToken = refresh
            result.refreshExpires = token.refresh_token_expires_in.map { Date().addingTimeInterval(Double($0)) }
                ?? saved?.expires
        }
        return result
    }

    private func accountProfile(_ grant: Grant, storageOnly: Bool = false) async throws -> AccountResponse {
        let fields = if grant.access != .account { "user(permissionId)" }
            else if storageOnly { "user(permissionId),storageQuota(usage,limit,usageInDrive,usageInDriveTrash)" }
            else { "user(permissionId,displayName,emailAddress),storageQuota(usage,limit)" }
        let url = Self.driveURL("/drive/v3/about", query: [.init(name: "fields", value: fields)])
        let data = try await send(url, grant: grant, limit: 16 << 10)
        guard let response = try? JSONDecoder().decode(AccountResponse.self, from: data),
              !response.user.permissionId.isEmpty, response.user.permissionId.utf8.count <= 256 else {
            throw GoogleDriveFailure.authorizationRefused
        }
        return response
    }

    private enum MetadataUse {
        case snapshot, copyFolder, copyOutput, browserLink, documentEdit, listFolder, star, starRemovalReadback
        case properties, propertiesWithMedia, versions, uploadedFolder
        case rename, fileActionListing, paneMove, shortcutTarget, shortcutFolder, shortcutFile, folderCopySource, myDriveLocation, folderColor, sharingDetails
        var fields: String {
            let common = "id,name,mimeType,version,isAppAuthorized,trashed"
            switch self {
            case .snapshot, .fileActionListing:
                let actionFields = self == .fileActionListing ? ",headRevisionId,ownedByMe,shared,explicitlyTrashed" : ""
                let actionCapabilities = self == .fileActionListing ? ",canRename,canTrash,canMoveItemWithinDrive,canListChildren,canEdit" : ""
                return common + ",size,modifiedTime,sha256Checksum\(actionFields),capabilities(canDownload,canCopy,canReadRevisions\(actionCapabilities))"
            case .copyFolder, .listFolder: return common + ",driveId,ownedByMe,capabilities(canAddChildren)"
            case .copyOutput: return common + ",driveId,ownedByMe,size,parents,appProperties,capabilities(canDownload)"
            case .browserLink: return common + ",webViewLink"
            case .documentEdit: return common + ",capabilities(canEdit,canModifyContent)"
            case .star: return common + ",starred"
            case .starRemovalReadback: return common + ",starred,driveId"
            case .properties: return common + ",size,createdTime,modifiedTime,starred,ownedByMe,sha256Checksum,folderColorRgb,\(GoogleDriveSession.itemStorageFields),capabilities(canDownload,canAddChildren)"
            case .propertiesWithMedia: return Self.properties.fields + "," + GoogleDriveItemProperties.Media.fields
            case .versions: return common + ",headRevisionId,size,sha256Checksum,ownedByMe,shared,driveId,contentRestrictions(readOnly),capabilities(canReadRevisions,canDownload,canModifyContent,canCopy)"
            case .uploadedFolder: return common + ",driveId,ownedByMe,size,parents,appProperties,capabilities(canAddChildren)"
            case .rename: return common + ",headRevisionId,ownedByMe,capabilities(canRename)"
            case .shortcutTarget: return common + ",shortcutDetails(targetId,targetMimeType)"
            case .shortcutFolder: return common + ",parents,driveId"
            case .shortcutFile: return common + ",parents,driveId,ownedByMe"
            case .myDriveLocation: return common + ",parents,ownedByMe"
            case .folderCopySource: return common + ",ownedByMe,shared,size,sha256Checksum,capabilities(canListChildren,canDownload,canCopy)"
            case .folderColor: return common + ",folderColorRgb,ownedByMe,shared,capabilities(canEdit)"
            case .sharingDetails: return common + ",inheritedPermissionsDisabled,capabilities(canShare)"
            case .paneMove:
                return common + ",headRevisionId,ownedByMe,shared,parents,driveId,inheritedPermissionsDisabled,explicitlyTrashed"
                    + ",capabilities(canMoveItemWithinDrive,canAddChildren,canRemoveChildren,canListChildren)"
            }
        }
    }

    private func metadata(_ id: String, grant: Grant, for use: MetadataUse = .snapshot, in parent: String? = nil,
                          resolvingAccountRoot: Bool = false, observingCollection: CollectionReadSelection? = nil) async throws -> Metadata {
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.unsupportedItem }
        if resolvingAccountRoot {
            guard id == "root", grant.access == .account, use == .listFolder || use == .paneMove, parent == nil else {
                throw GoogleDriveFailure.unsupportedItem
            }
        }
        var fields = use.fields
        if parent != nil {
            guard observingCollection == nil else { throw GoogleDriveFailure.changed }
            fields += (use == .listFolder || use == .copyFolder) ? ",parents" : ",parents,driveId"
        } else if let observingCollection {
            guard grant.access == .account else { throw GoogleDriveFailure.unsupportedItem }
            switch observingCollection.collection {
            case .sharedWithMe:
                fields += use == .properties ? ",driveId,sharedWithMeTime" : ",ownedByMe,driveId,sharedWithMeTime"
            case .starred: fields += use == .properties || use == .star ? ",driveId" : ",driveId,starred"
            case .recent: fields += ",driveId,viewedByMeTime"
            case .trash: throw GoogleDriveFailure.unsupportedItem
            }
        }
        let url = Self.fileURL(id, query: [.init(name: "fields", value: fields)])
        let data = try await send(url, grant: grant, limit: 32 << 10)
        guard let file = try? JSONDecoder().decode(Metadata.self, from: data), resolvingAccountRoot || file.id == id,
              file.isVisible(to: grant.access) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if let parent, !file.isChild(of: parent) { throw GoogleDriveFailure.changed }
        if let observingCollection, !file.matchesCollectionItem(observingCollection.row, in: observingCollection.collection) {
            throw GoogleDriveFailure.changed
        }
        return file
    }

    private func send(_ url: URL, grant: Grant, limit: Int) async throws -> Data {
        try await send(URLRequest(url: url), grant: grant, limit: limit)
    }

    private func send(_ input: URLRequest, grant: Grant, limit: Int) async throws -> Data {
        try await transport.send(authorized(input, grant: grant), limit: limit)
    }

    private func authorized(_ input: URLRequest, grant: Grant) throws -> URLRequest {
        guard grant.isCurrent else { throw GoogleDriveFailure.approvalExpired }
        var request = input
        request.setValue("Bearer " + grant.value, forHTTPHeaderField: "Authorization")
        return request
    }

    private func allocateFileID(grant: Grant) async throws -> String {
        struct IDs: Decodable { let ids: [String]; let space: String }
        let url = Self.driveURL("/drive/v3/files/generateIds", query: [
            .init(name: "count", value: "1"), .init(name: "space", value: "drive"), .init(name: "type", value: "files"),
        ])
        let data = try await send(url, grant: grant, limit: 4_096)
        guard let value = try? JSONDecoder().decode(IDs.self, from: data), value.space == "drive", value.ids.count == 1,
              let id = value.ids.first, GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.serviceUnavailable }
        return id
    }

    private static let copyMarker = "traverseDraftCopy"

    private static func newItemMetadata(_ intent: GoogleDriveCopyIntent) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": intent.fileID, "name": intent.name,
            "mimeType": intent.kind.mimeType,
            "parents": [intent.folderID], "appProperties": [copyMarker: intent.id.uuidString]])
    }

    private static func newItemRequest(_ intent: GoogleDriveCopyIntent, contents: Data?) throws -> URLRequest {
        try intent.validate()
        guard (intent.kind == .folder) == (contents == nil), contents?.count ?? 0 == intent.byteCount else {
            throw GoogleDriveFailure.changed
        }
        let metadata = try newItemMetadata(intent)
        var query = [URLQueryItem(name: "fields", value: "id")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        guard let contents else {
            var request = URLRequest(url: driveURL("/drive/v3/files", query: query))
            request.httpMethod = "POST"
            request.httpBody = metadata
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            return request
        }
        let boundary = "Traverse-" + intent.id.uuidString
        guard contents.range(of: Data(boundary.utf8)) == nil else { throw GoogleDriveFailure.unsupportedItem }
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(metadata)
        let mediaType = intent.kind == .text ? "text/plain; charset=UTF-8" : intent.kind.mimeType
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mediaType)\r\n\r\n".utf8))
        body.append(contents)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        query.append(contentsOf: [
            .init(name: "uploadType", value: "multipart"),
            .init(name: "useContentAsIndexableText", value: "false"),
        ])
        var request = URLRequest(url: driveURL("/upload/drive/v3/files", query: query))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/related; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        return request
    }

    @discardableResult private func verify(_ intent: GoogleDriveCopyIntent, grant: Grant, generation current: UUID) async throws -> String {
        let before = try await publicationMetadata(intent, grant: grant)
        try check(generation: current)
        guard before.matches(intent), let version = before.version, !version.isEmpty,
              intent.sharedDriveID == nil || before.sharedDriveVersion != nil else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        if intent.kind != .folder {
            var query = [URLQueryItem(name: "alt", value: "media")]
            if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
            let url = Self.fileURL(intent.fileID, query: query)
            let digest: Data
            if intent.kind == .largeFile {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let readback = ProviderStreamDigest(length: intent.byteCount, changed: GoogleDriveFailure.changed)
                try await transport.receiveMedia(authorized(request, grant: grant), exactBytes: intent.byteCount) { data, offset in
                    try await self.check(generation: current)
                    try await readback.append(data, at: offset)
                }
                digest = try await readback.digest()
            } else {
                let media = try await send(url, grant: grant, limit: intent.byteCount)
                guard media.count == intent.byteCount else { throw GoogleDriveFailure.copyNeedsReview }
                digest = Data(SHA256.hash(data: media))
            }
            try check(generation: current)
            guard digest == intent.digest else { throw GoogleDriveFailure.copyNeedsReview }
        }
        let after = try await publicationMetadata(intent, grant: grant)
        try check(generation: current)
        guard after.matches(intent), after.version == version, after.mimeType == before.mimeType else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        return version
    }

    private func publicationMetadata(_ intent: GoogleDriveCopyIntent, grant: Grant) async throws -> Metadata {
        guard let drive = intent.sharedDriveID else { return try await metadata(intent.fileID, grant: grant, for: .copyOutput) }
        guard grant.access == .account else { throw GoogleDriveFailure.unsupportedItem }
        let url = Self.fileURL(intent.fileID, query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: MetadataUse.copyOutput.fields),
        ])
        let data = try await send(url, grant: grant, limit: 32 << 10)
        guard let item = try? JSONDecoder().decode(Metadata.self, from: data), item.isVisible(to: .account),
              item.id == intent.fileID, item.isChild(of: intent.folderID, inSharedDrive: drive) else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        return item
    }

    private static func fileURL(_ id: String, query: [URLQueryItem]) -> URL {
        driveURL("/drive/v3/files/" + id, query: query)
    }

    private static func driveURL(_ path: String, query: [URLQueryItem]) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "www.googleapis.com"
        parts.path = path
        parts.queryItems = query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    private static func browserLink(_ value: String, for id: String, isFolder: Bool) -> URL? {
        guard value.utf8.count <= 2_048, let original = URLComponents(string: value), original.scheme == "https",
              let host = original.host?.lowercased(), original.user == nil, original.password == nil,
              original.port == nil || original.port == 443 else { return nil }
        let path = original.percentEncodedPath
        let fields = original.queryItems ?? []
        var query: [URLQueryItem] = []
        if isFolder {
            guard host == "drive.google.com", path == "/drive/folders/\(id)" else { return nil }
        } else if host == "drive.google.com", path == "/open" {
            guard fields.filter({ $0.name == "id" }).map(\.value) == [id] else { return nil }
            query.append(.init(name: "id", value: id))
        } else if host == "drive.google.com" {
            guard path == "/file/d/\(id)/view" else { return nil }
        } else if host == "docs.google.com" {
            let segments = path.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count == 5, segments[0].isEmpty, segments[2] == "d", segments[3] == id,
                  ["document", "spreadsheets", "presentation", "forms", "drawings"].contains(segments[1]),
                  segments[4] == "edit" || (segments[1] == "forms" && segments[4] == "viewform") else { return nil }
        } else { return nil }

        let keys = fields.filter { $0.name.lowercased() == "resourcekey" }
        if !keys.isEmpty {
            guard keys.count == 1, let key = keys[0].value, GoogleDriveDesktopPicker.validFileID(key) else { return nil }
            query.append(.init(name: "resourcekey", value: key))
        }
        var accepted = URLComponents()
        accepted.scheme = "https"
        accepted.host = host
        accepted.percentEncodedPath = path
        accepted.queryItems = query.isEmpty ? nil : query
        return accepted.url
    }

    private struct Metadata: Decodable, Sendable {
        struct ShortcutDetails: Decodable, Sendable {
            let targetId: String?
            let targetMimeType: String?
        }
        struct ContentRestriction: Decodable, Sendable { let readOnly: Bool? }
        struct Capabilities: Decodable, Sendable {
            let canDownload: Bool?
            let canCopy: Bool?
            let canShare: Bool?
            let canAddChildren: Bool?
            let canEdit: Bool?
            let canModifyContent: Bool?
            let canReadRevisions: Bool?
            let canListChildren: Bool?
            let canRename: Bool?
            let canTrash: Bool?
            let canUntrash: Bool?
            let canMoveItemWithinDrive: Bool?
            let canRemoveChildren: Bool?
        }
        let id: String
        let name: String
        let mimeType: String
        let size: String?
        let quotaBytesUsed: String?
        let folderColorRgb: String?
        let contentRestrictions: [ContentRestriction]?
        let createdTime: String?
        let modifiedTime: String?
        let version: String?
        let headRevisionId: String?
        let sha256Checksum: String?
        let isAppAuthorized: Bool?
        let trashed: Bool
        let explicitlyTrashed: Bool?
        let trashedTime: String?
        let driveId: String?
        let ownedByMe: Bool?
        let shared: Bool?
        let inheritedPermissionsDisabled: Bool?
        let sharedWithMeTime: String?
        let viewedByMeTime: String?
        let parents: [String]?
        let appProperties: [String: String]?
        let webViewLink: String?
        let starred: Bool?
        let shortcutDetails: ShortcutDetails?
        let capabilities: Capabilities?
        let imageMediaMetadata: GoogleDriveItemProperties.Media.Observation?
        let videoMediaMetadata: GoogleDriveItemProperties.Media.Observation?
        func isVisible(to access: Access) -> Bool {
            GoogleDriveDesktopPicker.validFileID(id) && (access == .account || isAppAuthorized == true)
                && !trashed && !name.isEmpty && name.utf8.count <= 1_024
        }
        var isAccountTrashItem: Bool {
            GoogleDriveDesktopPicker.validFileID(id) && trashed && explicitlyTrashed == true && ownedByMe == true && driveId == nil
                && !name.isEmpty && name.utf8.count <= 1_024 && workspaceKind != .shortcut
        }

        var hasPrivateCopyAccess: Bool { ownedByMe == true && shared == false && driveId == nil }
        var folderColor: GoogleDriveFolderColor? {
            guard isFolder, let folderColorRgb else { return nil }
            return .init(folderColorRgb)
        }
        var folderColorRevision: GoogleDriveFolderColorRevision? {
            guard hasPrivateCopyAccess, capabilities?.canEdit == true, let color = folderColor,
                  let version = sharedDriveVersion else { return nil }
            return .init(version: version, color: color)
        }

        var trashItem: GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: nil, canPreviewImage: false, isFolder: isFolder,
                downloadableRevision: nil, workspaceExportRevision: nil, modifiedAt: GoogleDriveTimestamp.parse(modifiedTime),
                canRestoreFromTrash: restorableParent != nil, snapshotOnly: true)
        }

        var restorableParent: String? {
            guard isAccountTrashItem, capabilities?.canUntrash == true, ownedTrashWitness != nil,
                  let parents, parents.count == 1, let parent = parents.first,
                  parent != id, GoogleDriveDesktopPicker.validFileID(parent) else { return nil }
            return parent
        }

        func sharedTrashRevision(in drive: String, parent: String) -> GoogleDriveStoredFileRevision? {
            guard isChild(of: parent, inSharedDrive: drive), id != drive, id != parent, trashed, explicitlyTrashed == true,
                  capabilities?.canUntrash == true else { return nil }
            return storedFileRevision
        }

        var ownedTrashWitness: GoogleDriveTrashWitness? {
            if let file = ownedFileRevision { return .file(file) }
            guard isFolder, hasPrivateCopyAccess, headRevisionId == nil,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let folder = GoogleDriveTrashFolderRevision(id: id, name: name, version: version)
            return folder.isValid ? .folder(folder) : nil
        }

        var trashObservation: GoogleDriveTrashWitness? {
            guard !trashed, explicitlyTrashed != true, capabilities?.canTrash == true else { return nil }
            return ownedTrashWitness
        }

        var moveObservation: GoogleDriveItemRevision? {
            guard !trashed, explicitlyTrashed != true, shared == false,
                  capabilities?.canMoveItemWithinDrive == true, !isFolder || capabilities?.canListChildren == true else { return nil }
            return renameObservation()
        }

        func matchesTrashBaseline(_ item: GoogleDriveTrashWitness, parent: String, action: GoogleDriveTrashAction) -> Bool {
            guard name.utf8.elementsEqual(item.name.utf8) else { return false }
            return switch action {
            case .moveToTrash: isChild(of: parent) && trashObservation == item
            case .restore: restorableParent == parent && ownedTrashWitness == item
            }
        }
        func isChild(of parent: String) -> Bool { driveId == nil && parents == [parent] }
        func isChild(of parent: String, inSharedDrive drive: String) -> Bool { driveId == drive && parents == [parent] }
        var sharedDriveVersion: String? {
            guard let version, (1...20).contains(version.utf8.count), version.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return version
        }
        var isDirectlyShared: Bool {
            ownedByMe == false && driveId == nil && sharedWithMeAt != nil
                && version?.isEmpty == false && workspaceKind != .shortcut
        }
        func isMember(of collection: GoogleDriveAccountCollection) -> Bool {
            if collection == .trash { return isAccountTrashItem }
            guard isVisible(to: .account) else { return false }
            if collection == .sharedWithMe { return isDirectlyShared }
            guard driveId == nil, sharedDriveVersion != nil, workspaceKind != .shortcut else { return false }
            if collection == .recent {
                return !isFolder && lastViewedAt.map { $0.timeIntervalSince1970 > 0 } == true
            }
            return starred == true
        }
        func matchesCollectionItem(_ listed: Self, in collection: GoogleDriveAccountCollection) -> Bool {
            isMember(of: collection) && id == listed.id && name.utf8.elementsEqual(listed.name.utf8)
                && mimeType == listed.mimeType && version == listed.version
                && (collection != .sharedWithMe || sharedWithMeTime == listed.sharedWithMeTime)
        }
        var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
        var lastViewedAt: Date? { GoogleDriveTimestamp.parse(viewedByMeTime) }
        var sharedWithMeAt: Date? { GoogleDriveTimestamp.parse(sharedWithMeTime) }
        var canBrowseVersions: Bool {
            capabilities?.canReadRevisions == true && !isFolder && workspaceKind != .shortcut && displayedMediaType != nil
        }
        var canBrowseSharedDriveVersions: Bool {
            canBrowseVersions && sharedDriveVersion != nil && (isStoredBlob || GoogleDriveVersionFile.supportsWorkspaceHistory(for: mimeType))
        }
        var canDownloadStoredVersion: Bool { isStoredBlob && capabilities?.canDownload == true }
        func renameObservation(inSharedDrive drive: String? = nil, requiringPermission: Bool = false) -> GoogleDriveItemRevision? {
            guard !trashed, driveId == drive, drive != nil || ownedByMe == true,
                  !requiringPermission || capabilities?.canRename == true, isFolder || isStoredBlob,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let item = GoogleDriveItemRevision(id: id, name: name, mimeType: mimeType, headRevisionID: headRevisionId, version: version)
            return item.isValid ? item : nil
        }
        func storedRevision(inSharedDrive drive: String, includingTrashed: Bool = false) -> GoogleDriveStoredFileRevision? {
            guard driveId == drive, includingTrashed || !trashed else { return nil }
            return storedFileRevision
        }
        var ownedFileRevision: GoogleDriveStoredFileRevision? {
            guard ownedByMe == true, driveId == nil else { return nil }
            return storedFileRevision
        }
        private var storedFileRevision: GoogleDriveStoredFileRevision? {
            guard isStoredBlob, let headRevisionId,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let witness = GoogleDriveStoredFileRevision(id: id, name: name, mimeType: mimeType, headRevisionID: headRevisionId, version: version)
            return witness.isValid ? witness : nil
        }
        var canEditDocument: Bool {
            mimeType == "application/vnd.google-apps.document" && capabilities?.canEdit == true && capabilities?.canModifyContent == true
        }
        var canCreateDraft: Bool {
            isFolder && capabilities?.canAddChildren == true && ownedByMe == true && driveId == nil
        }
        func matches(_ destination: GoogleDriveCopyDestination) -> Bool {
            canCreateDraft && id == destination.fileID && name == destination.name && version == destination.version
        }
        func matches(_ intent: GoogleDriveCopyIntent) -> Bool {
            guard id == intent.fileID, parents == [intent.folderID],
                  appProperties?[GoogleDriveSession.copyMarker] == intent.id.uuidString else { return false }
            if let drive = intent.sharedDriveID {
                guard driveId == drive, name.utf8.elementsEqual(intent.name.utf8) else { return false }
            } else {
                guard name == intent.name, ownedByMe == true, driveId == nil else { return false }
            }
            if intent.kind == .folder { return isFolder && (size == nil || byteCount == 0) }
            guard byteCount == intent.byteCount, capabilities?.canDownload == true else { return false }
            // Drive may report a more specific MIME type for an uploaded data file.
            return intent.kind.isUploadedFile ? isStoredBlob : mimeType == intent.kind.mimeType
        }
        private var isStoredBlob: Bool {
            let parts = mimeType.split(separator: "/", omittingEmptySubsequences: false)
            return mimeType.utf8.count <= 255 && !mimeType.lowercased().hasPrefix("application/vnd.google-apps.")
                && mimeType.utf8.allSatisfy { (33...126).contains($0) }
                && parts.count == 2 && parts.allSatisfy { !$0.isEmpty }
        }
        var byteCount: Int? { size.flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } }
        var driveQuotaBytes: UInt64? {
            guard !isFolder, workspaceKind != .shortcut, let quotaBytesUsed, let bytes = Int64(quotaBytesUsed) else { return nil }
            return UInt64(exactly: bytes)
        }
        var hasReadOnlyContent: Bool {
            !isFolder && workspaceKind != .shortcut && contentRestrictions?.contains { $0.readOnly == true } == true
        }
        var displayedMediaType: String? {
            guard mimeType.utf8.count <= 255, mimeType.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            return mimeType.isEmpty ? nil : mimeType
        }
        var reportedMedia: GoogleDriveItemProperties.Media? {
            guard isStoredBlob else { return nil }
            if mimeType.hasPrefix("image/") { return imageMediaMetadata?.report(isVideo: false) }
            if mimeType.hasPrefix("video/") { return videoMediaMetadata?.report(isVideo: true) }
            return nil
        }
        var createdAt: Date? { GoogleDriveTimestamp.parse(createdTime) }
        private var modifiedAt: Date? { GoogleDriveTimestamp.parse(modifiedTime) }
        private var workspaceKind: GoogleDriveSelectedItem.WorkspaceKind? {
            switch mimeType {
            case "application/vnd.google-apps.document": .document
            case "application/vnd.google-apps.spreadsheet": .spreadsheet
            case "application/vnd.google-apps.presentation": .presentation
            case "application/vnd.google-apps.drawing": .drawing
            case "application/vnd.google-apps.form": .form
            case "application/vnd.google-apps.shortcut": .shortcut
            default: nil
            }
        }
        var textRepresentation: GoogleDriveSelectedItem.TextRepresentation? {
            guard capabilities?.canDownload == true else { return nil }
            switch mimeType {
            case "application/vnd.google-apps.document": return .googleDocsMarkdown
            case "application/vnd.google-apps.spreadsheet": return .googleSheetsCSV
            case "application/vnd.google-apps.presentation": return .googleSlidesText
            default:
                guard let byteCount, (0...GoogleDriveSession.maximumTextBytes).contains(byteCount),
                      mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType == "application/xml" else { return nil }
                return .originalText
            }
        }
        var canPreviewImage: Bool {
            guard capabilities?.canDownload == true, let byteCount,
                  (1...Int(ArchiveImagePreview.maximumSourceBytes)).contains(byteCount),
                  ArchiveImagePreview.supportsFilename(name) else { return false }
            return mimeType == "application/pdf" || mimeType == "application/octet-stream" || mimeType.hasPrefix("image/")
        }
        var storedSHA256: String? {
            guard isStoredBlob, let sha256Checksum, sha256Checksum.utf8.count == 64,
                  sha256Checksum.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
            return sha256Checksum.lowercased()
        }
        var downloadableRevision: DriveDownloadRevision? {
            guard capabilities?.canDownload == true, let byteCount, (0...GoogleDriveSession.maximumDownloadBytes).contains(byteCount),
                  let version, !version.isEmpty, let storedSHA256 else { return nil }
            return .init(name: name, mimeType: mimeType, version: version, sha256: storedSHA256, byteCount: byteCount)
        }
        var canDuplicateFile: Bool {
            guard capabilities?.canCopy == true, let size = downloadableRevision?.byteCount else { return false }
            return size <= GoogleDriveLocalUpload.maximumBytes
        }
        var shortcutTarget: DriveShortcutTarget? {
            guard workspaceKind == .shortcut, driveId == nil, let details = shortcutDetails,
                  let kind = details.targetMimeType, kind != "application/vnd.google-apps.shortcut",
                  (3...255).contains(kind.utf8.count), kind.utf8.allSatisfy({ (33...126).contains($0) }),
                  kind.split(separator: "/", omittingEmptySubsequences: false).count == 2,
                  !kind.hasPrefix("/"), !kind.hasSuffix("/"), let target = details.targetId,
                  target != id, GoogleDriveDesktopPicker.validFileID(target), let version, !version.isEmpty else { return nil }
            return .init(targetID: target, version: version, mimeType: kind)
        }
        var workspaceExportRevision: WorkspaceExportRevision? {
            guard capabilities?.canDownload == true, let version, !version.isEmpty else { return nil }
            switch mimeType {
            case "application/vnd.google-apps.document", "application/vnd.google-apps.spreadsheet",
                "application/vnd.google-apps.presentation", "application/vnd.google-apps.drawing":
                return .init(name: name, mimeType: mimeType, version: version)
            default: return nil
            }
        }
        var item: GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: textRepresentation,
                  canPreviewImage: canPreviewImage, isFolder: isFolder, downloadableRevision: downloadableRevision,
                  workspaceExportRevision: workspaceExportRevision, modifiedAt: modifiedAt, workspaceKind: workspaceKind,
                  canDuplicateFile: canDuplicateFile, starred: starred, canBrowseVersions: canBrowseVersions,
                  driveQuotaBytes: driveQuotaBytes, hasReadOnlyContent: hasReadOnlyContent, folderColor: folderColor,
                  folderDownloadVersion: isFolder ? sharedDriveVersion : nil)
        }
        func propertiesItem(starred: Bool?, collection: GoogleDriveAccountCollection? = nil) -> GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: nil, canPreviewImage: false,
                isFolder: isFolder, downloadableRevision: nil, workspaceExportRevision: nil, modifiedAt: modifiedAt,
                lastViewedAt: collection == .recent ? lastViewedAt : nil, sharedWithMeAt: collection == .sharedWithMe ? sharedWithMeAt : nil,
                workspaceKind: workspaceKind, starred: starred, driveQuotaBytes: driveQuotaBytes,
                hasReadOnlyContent: hasReadOnlyContent, folderColor: folderColor, snapshotOnly: true)
        }
        func item(in collection: GoogleDriveAccountCollection) -> GoogleDriveSelectedItem {
            if collection == .trash { return trashItem }
            return .init(id: id, name: name, byteCount: byteCount, textRepresentation: textRepresentation,
                  canPreviewImage: false, isFolder: isFolder, downloadableRevision: nil,
                  workspaceExportRevision: nil, modifiedAt: modifiedAt, lastViewedAt: collection == .recent ? lastViewedAt : nil,
                  sharedWithMeAt: collection == .sharedWithMe ? sharedWithMeAt : nil, workspaceKind: workspaceKind,
                  starred: collection == .starred ? true : nil, snapshotOnly: true)
        }
        var sharedDriveDownloadRevision: DriveDownloadRevision? {
            guard sharedDriveVersion != nil, let revision = downloadableRevision,
                  revision.byteCount <= GoogleDriveSession.maximumBufferedDownloadBytes else { return nil }
            return revision
        }
        func sharedDriveListingItem(includingContent: Bool = false) -> GoogleDriveSelectedItem {
            let revision = includingContent ? sharedDriveDownloadRevision : nil
            let exported = includingContent && sharedDriveVersion != nil ? workspaceExportRevision : nil
            let text = revision != nil || exported != nil ? textRepresentation : nil
            var item = GoogleDriveSelectedItem(id: id, name: name, byteCount: byteCount, textRepresentation: text,
                canPreviewImage: revision != nil && canPreviewImage, isFolder: isFolder,
                downloadableRevision: revision, workspaceExportRevision: exported,
                modifiedAt: modifiedAt, workspaceKind: workspaceKind,
                canBrowseVersions: includingContent && canBrowseSharedDriveVersions,
                driveQuotaBytes: driveQuotaBytes, hasReadOnlyContent: hasReadOnlyContent)
            item.canEnterSharedDriveFolder = isFolder && capabilities?.canListChildren == true
            if includingContent, workspaceKind != .shortcut { item.sharingVersion = sharedDriveVersion }
            if includingContent && item.canEnterSharedDriveFolder { item.folderDownloadVersion = sharedDriveVersion }
            item.snapshotOnly = true
            return item
        }
    }
}

struct GoogleDriveHTTPTransport: Sendable {
    private static let maximumErrorBytes = 8 << 10

    struct Response: Sendable {
        let status: Int
        let body: Data
        let location: String?
        let range: String?
        let retryAfter: String?

        init(status: Int, body: Data, location: String? = nil, range: String? = nil, retryAfter: String? = nil) {
            self.status = status
            self.body = body
            self.location = location
            self.range = range
            self.retryAfter = retryAfter
        }
    }

    private let response: @Sendable (URLRequest, Int) async throws -> Response
    private let usesNativeTransport: Bool
    private let quotaPause: GoogleDriveQuotaPause

    init() {
        response = { request, limit in try await Self.request(request, limit: limit) }
        usesNativeTransport = true
        quotaPause = .init()
    }

    init(send: @escaping @Sendable (URLRequest, Int) async throws -> Data) {
        response = { request, limit in .init(status: 200, body: try await send(request, limit)) }
        usesNativeTransport = false
        quotaPause = .init()
    }

    init(monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         responding: @escaping @Sendable (URLRequest, Int) async throws -> Response) {
        response = responding
        usesNativeTransport = false
        quotaPause = .init(monotonicNow: monotonicNow)
    }

    func send(_ request: URLRequest, limit: Int) async throws -> Data {
        try requireRequestAvailable(request)
        let reply = try await response(request, limit)
        return try accept(reply, for: request)
    }

    func resumableReply(_ request: URLRequest) async throws -> Response {
        guard GoogleDriveResumableUpload.permitsRequest(request) else { throw GoogleDriveFailure.unsupportedItem }
        try requireRequestAvailable(request)
        let limit = GoogleDriveResumableUpload.responseBytes
        let reply = if usesNativeTransport { try await Self.request(request, limit: limit, readsResumableHeaders: true) }
            else { try await response(request, limit) }
        guard reply.body.count <= limit else { throw GoogleDriveFailure.responseLimit }
        try inspectQuota(reply, for: request)
        return reply
    }

    /// Single full-body stream from the authorized Drive API origin. Keep the
    /// generated transport injectable without teaching it about descriptors.
    func receiveMedia(_ request: URLRequest, exactBytes: Int,
                      consume: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard request.httpMethod == "GET", Self.isDriveAPI(request.url), request.url?.query == "alt=media",
              request.value(forHTTPHeaderField: "Range") == nil,
              (1...GoogleDriveSession.maximumDownloadBytes).contains(exactBytes) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        try requireRequestAvailable(request)
        if usesNativeTransport {
            let reply = try await Self.request(request, limit: exactBytes, streamMedia: consume)
            _ = try accept(reply, for: request)
            guard reply.status == 200 else { throw GoogleDriveFailure.changed }
        } else {
            let reply = try await response(request, exactBytes)
            let body = try accept(reply, for: request)
            guard reply.status == 200, body.count == exactBytes else { throw GoogleDriveFailure.changed }
            for offset in stride(from: 0, to: exactBytes, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                let end = min(offset + ProviderTransferSpool.chunkBytes, exactBytes)
                try await consume(body.subdata(in: offset..<end), offset)
            }
        }
        try Task.checkCancellation()
    }

    private func requireRequestAvailable(_ request: URLRequest) throws {
        try Task.checkCancellation()
        if Self.isDriveAPI(request.url) { try quotaPause.requireAvailable() }
    }

    private func inspectQuota(_ reply: Response, for request: URLRequest) throws {
        guard Self.isDriveAPI(request.url) else { return }
        if reply.status == 429 || reply.status == 403 && Self.isQuotaResponse(reply.body) {
            throw quotaPause.recordLimit(retryAfter: reply.retryAfter)
        }
        if (200...299).contains(reply.status) { quotaPause.recordSuccess() }
    }

    private func accept(_ reply: Response, for request: URLRequest) throws -> Data {
        try inspectQuota(reply, for: request)
        switch reply.status {
        case 200...299: return reply.body
        case 429: throw GoogleDriveFailure.rateLimited
        case _ where Self.isAuthorizationExchange(request): throw Self.authorizationFailure(reply)
        case 401: throw GoogleDriveFailure.approvalExpired
        case 403: throw GoogleDriveFailure.authorizationRefused
        default: throw GoogleDriveFailure.serviceUnavailable
        }
    }

    enum DocsSubmission: Sendable {
        case rejected, accepted(Data), unconfirmed
    }

    func submitDocumentEdit(_ request: URLRequest) async -> DocsSubmission {
        guard request.httpMethod == "POST", request.url?.scheme == "https", request.url?.host == "docs.googleapis.com",
              request.url?.path.hasSuffix(":batchUpdate") == true else { return .unconfirmed }
        guard let reply = try? await response(request, GoogleDocsTextRevision.maximumMutationResponse) else { return .unconfirmed }
        switch reply.status {
        case 400: return .rejected // Docs applies the batch only when all requests and the revision are valid.
        case 200...299: return .accepted(reply.body)
        default: return .unconfirmed
        }
    }

    private static func request(_ request: URLRequest, limit: Int,
                                streamMedia: (@Sendable (Data, Int) async throws -> Void)? = nil,
                                readsResumableHeaders: Bool = false) async throws -> Response {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = if streamMedia == nil { 25 }
            else if limit > 64 << 20 { 300 }
            else { 90 }
        let session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw GoogleDriveFailure.serviceUnavailable
        }
        if readsResumableHeaders {
            let body = if [200, 201, 308].contains(http.statusCode) {
                try await readBody(stream, length: http.expectedContentLength, limit: limit)
            } else if http.statusCode == 403 && isDriveAPI(request.url) {
                (try? await readBody(stream, length: http.expectedContentLength, limit: min(limit, maximumErrorBytes))) ?? Data()
            } else { Data() }
            try Task.checkCancellation()
            return .init(status: http.statusCode, body: body, location: http.value(forHTTPHeaderField: "Location"),
                range: http.value(forHTTPHeaderField: "Range"), retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        if (200...299).contains(http.statusCode) {
            if let streamMedia {
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                guard http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Range") == nil,
                      encoding == nil || encoding == "identity",
                      http.expectedContentLength < 0 || http.expectedContentLength == Int64(limit) else {
                    throw GoogleDriveFailure.changed
                }
                try await readMediaBody(stream, length: limit, consume: streamMedia)
                return .init(status: http.statusCode, body: Data())
            }
            let body = try await readBody(stream, length: http.expectedContentLength, limit: limit)
            return .init(status: http.statusCode, body: body)
        }
        let body: Data?
        if (400...403).contains(http.statusCode) && isAuthorizationExchange(request)
            || http.statusCode == 403 && isDriveAPI(request.url) {
            body = try? await readBody(stream, length: http.expectedContentLength, limit: maximumErrorBytes)
            try Task.checkCancellation()
        } else {
            body = nil
        }
        return .init(status: http.statusCode, body: body ?? Data(), retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
    }

    private static func isDriveAPI(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == "www.googleapis.com" else { return false }
        return url.path.hasPrefix("/drive/v3/") || url.path.hasPrefix("/upload/drive/v3/")
    }

    private static func isAuthorizationExchange(_ request: URLRequest) -> Bool {
        request.httpMethod == "POST" && request.url?.absoluteString == "https://oauth2.googleapis.com/token"
    }

    private static func authorizationFailure(_ response: Response) -> GoogleDriveFailure {
        struct ErrorBody: Decodable {
            let error: String
            let error_description: String?
        }
        guard (400...403).contains(response.status), response.body.count <= maximumErrorBytes,
              let failure = try? JSONDecoder().decode(ErrorBody.self, from: response.body) else {
            return .authorizationExchangeUnavailable
        }
        switch failure.error {
        case "invalid_client", "unauthorized_client": return .desktopClientRefused
        case "invalid_grant": return .authorizationCodeRejected
        case "invalid_request":
            let explanation = failure.error_description?.lowercased() ?? ""
            if explanation.contains("client_secret") && (explanation.contains("missing") || explanation.contains("required")) {
                return .desktopClientSecretRequired
            }
            return .authorizationExchangeUnavailable
        default: return .authorizationExchangeUnavailable
        }
    }

    private static func isQuotaResponse(_ body: Data) -> Bool {
        struct FailureEnvelope: Decodable {
            struct Failure: Decodable {
                struct Detail: Decodable { let reason: String }
                let code: Int
                let errors: [Detail]
            }
            let error: Failure
        }
        guard body.count <= maximumErrorBytes,
              let failure = try? JSONDecoder().decode(FailureEnvelope.self, from: body).error,
              failure.code == 403, !failure.errors.isEmpty else { return false }
        return failure.errors.allSatisfy { $0.reason == "rateLimitExceeded" || $0.reason == "userRateLimitExceeded" }
    }

    private static func readBody(_ stream: URLSession.AsyncBytes, length: Int64, limit: Int) async throws -> Data {
        guard length <= Int64(limit) else { throw GoogleDriveFailure.responseLimit }
        var data = Data()
        for try await byte in stream {
            try Task.checkCancellation()
            guard data.count < limit else { throw GoogleDriveFailure.responseLimit }
            data.append(byte)
        }
        return data
    }

    private static func readMediaBody(_ stream: URLSession.AsyncBytes, length: Int,
                                      consume: @Sendable (Data, Int) async throws -> Void) async throws {
        var offset = 0
        var chunk = Data()
        let maximumChunk = ProviderTransferSpool.chunkBytes
        chunk.reserveCapacity(maximumChunk)
        for try await byte in stream {
            guard offset + chunk.count < length else { throw GoogleDriveFailure.responseLimit }
            chunk.append(byte)
            if chunk.count == maximumChunk {
                try Task.checkCancellation()
                try await consume(chunk, offset)
                offset += chunk.count
                chunk.removeAll(keepingCapacity: true)
            }
        }
        guard offset + chunk.count == length else { throw GoogleDriveFailure.changed }
        if !chunk.isEmpty {
            try Task.checkCancellation()
            try await consume(chunk, offset)
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
