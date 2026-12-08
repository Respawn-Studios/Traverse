import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class WebDAVTabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    enum VersionAction: Sendable { case open, draft, compare, download }

    private enum LinkDestination { case browser, clipboard }

    private enum NextcloudReportKind: Sendable { case comments, itemActivity }

    private enum NextcloudFileReport {
        case comments(NextcloudComments)
        case itemActivity(NextcloudItemActivity)
    }

    private enum VersionChoice: Sendable {
        case open(WebDAVVersion)
        case draft(WebDAVVersion)
        case compare(WebDAVVersion)
        case download(WebDAVVersion)

        var version: WebDAVVersion {
            switch self { case .open(let version), .draft(let version), .compare(let version), .download(let version): version }
        }
    }

    private enum VersionResult {
        case empty(partial: Bool)
        case snapshot(WebDAVVersion, TextDocumentValue)
        case draft(String)
        case comparison(WebDAVVersion, WebDAVVersionComparison)
        case download(RecoverableOperationResult)
    }

    private enum FileCopyRequest {
        case upload(BrowserLocalCopyOffer?)
        case emptyText
        case duplicate(WebDAVItem)

        func title(for provider: WebDAVProvider) -> String {
            switch self {
            case .upload: "Upload a Copy to \(provider.name)"
            case .emptyText: "New File in \(provider.name)"
            case .duplicate: "Duplicate in \(provider.name)"
            }
        }
    }

    let root: WebDAVFolderLocation
    let serverName: String
    let reconnectIdentity: WebDAVReconnectIdentity
    let isReadOnly: Bool
    let savedNickname: String?
    fileprivate(set) var savedShortcut: WebDAVSavedConnections.SavedShortcut?
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    private let session: WebDAVSession
    private weak var browser: BrowserViewController?
    private var prepared: WebDAVFolderPage?
    private var preparedFolderSelection: (page: UUID, item: UUID)?
    private static let stopReadNotice = "Request stopped."
    private static let stopCopyNotice = "Stopping. Copy Activity can check an unconfirmed copy."
    private static let stopOriginalWriteNotice = "Stopping. Original Save Activity can check a submitted update."
    private var draftStopRevision = UUID()
    private var request: (id: UUID, task: Task<Void, Never>, stopNotice: String)?
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private var itemActivitySummary: (selection: UUID, count: Int, partial: Bool)?
    private var versionCount: CloudVersionPresentation.ReportedCount?
    private var unconfirmedCommentPosts: Set<UUID> = []
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private let rasters = CloudRasterPresentation()
    private var versionComparison: EditorComparisonWindow?
    private var favoriteAwaitingRefresh: UUID?
    private var acceptedDrops: [LocalFileDropKey] = []
    private var checkedDriveDrop: (token: UUID, page: UUID)?
    private var checkedStandardDrop: (source: LocalFileDropKey, page: UUID, visit: UUID)?
    private(set) var page: WebDAVFolderPage?
    private(set) var failure: String?
    private(set) var actionStatus: String?
    private(set) var hasFolderActivity = false
    private(set) var hasCopyActivity = false
    private(set) var hasRenameActivity = false
    private(set) var hasOriginalSaveActivity = false
    private(set) var hasOwnCloudRestoreActivity = false
    private(set) var activityUnavailable = false
    private(set) var storageStatus: WebDAVStorageStatus?
    private(set) var downloadProgress: BrowserViewController.StatusContextProgress?
    private(set) var isConnected = true
    var isLoading: Bool { request?.task.isCancelled == false }

    init(session: WebDAVSession, page: WebDAVFolderPage, initiallySelecting selection: UUID? = nil,
         savedShortcut: WebDAVSavedConnections.SavedShortcut? = nil) {
        self.session = session
        root = page.folder
        serverName = page.serverName
        reconnectIdentity = page.reconnectIdentity
        isReadOnly = (page.folder.provider == .nextcloud || page.folder.provider == .ownCloudServer) && page.serverChanges == .readOnly
        savedNickname = page.savedNickname
        self.savedShortcut = savedShortcut
        prepared = page
        preparedFolderSelection = selection.map { (page.id, $0) }
        super.init(frame: .zero)
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.setAccessibilityLabel("Files in the current \(root.provider.name) folder")
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.nameClickRenameEnabled = { [weak self] in self?.canRenameSelection == true }
        table.onNameClickRename = { [weak self] in self?.renameSelection() }
        table.onRename = { [weak self] in self?.renameSelection() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopy() }
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        listing.allowsFileDrop = { [weak self] in self?.validateDrop($0) == true }
        listing.acceptFileDrop = { [weak self] in self?.acceptDrop($0) == true }
        table.onShortcut = { [weak self] event in
            guard event.keyCode == 53, self?.isLoading == true else { return false }
            self?.stop()
            return true
        }
        table.onFocus = { [weak self] in
            if let browser = self?.browser { browser.workspace?.activate(browser) }
        }
        table.contextMenuProvider = { [weak self] in self?.menu() }
        localFileDrag.install()
        listing.selectionDidChange = { [weak self] in
            guard let self else { return }
            itemActivitySummary = nil
            if !isLoading { actionStatus = nil }
            currentBrowser?.renderWebDAVStatus()
        }
        pin(listing, inside: self)
    }

    required init?(coder: NSCoder) { nil }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing,
            browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, isConnected, let page, page.folder.isFiles, let selected,
                      canDownloadItem(selected) || selected.isFolder && canDownloadFolder
                else { return nil }
                return .init(page: page.id, item: selected.id, name: selected.name, isFolder: selected.isFolder)
            }, selectedItems: { [weak self] in
                guard let self, isConnected, let page, page.folder.isFiles else { return [] }
                return listing.selectedSourceIndices.compactMap { idx -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(idx) else { return nil }
                    let item = page.items[idx]
                    guard canDownloadItem(item) || item.isFolder && canDownloadFolder else { return nil }
                    return .init(page: page.id, item: item.id, name: item.name, isFolder: item.isFolder)
                }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && failure == nil
            }, hasConnectedDestination: { [weak self] in
                self?.canCopyToOneDrivePane == true || self?.canCopyToDropboxPane == true
            }, submit: { [weak self] file, observed, publish in
                guard let self, let page, let selected, page.id == file.page, selected.id == file.item else { return false }
                read(message: "Copying to the local pane…", deliveringAfterStop: true,
                    { [weak self] current in
                        guard let self else { throw WebDAVFailure.changed }
                        return try await publish(current) { url, operations, roots, access, admit in
                            try await self.prepareSelectedDownload(selected, in: page, to: url, using: operations,
                                roots: roots, access: access, observing: observed, confirming: admit)
                        }
                    }) { [weak self] result, _ in
                        if let status = CloudLocalFileDrag.status(result) { self?.actionStatus = status }
                    }
                return true
            }, submitFolder: { [weak self] folder, peer, drop in
                guard let self, page?.id == folder.page, page?.folder.isFiles == true, selected?.id == folder.item else { return false }
                return publishFolderSelection(copyToPane: true, to: peer, dropping: drop)
            })
    }

    var canOpenSelection: Bool {
        guard canShowProperties, let selected else { return false }
        if page?.folder.isMetadataSearch == true { return true }
        return selected.folder != nil || selected.canPreviewImage || snapshots.count < 8 && canOpenText(selected)
    }
    var canOpenFolderInNewTab: Bool {
        guard canShowProperties, request == nil, let page, let selected, page.canOpenFolderInNewTab(selected),
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        return browser.canOpenBrowserTab && canPresentCopy(in: window)
    }
    var canOpenCurrentFolderInNewTab: Bool {
        guard isConnected, request == nil, failure == nil, let page, page.canOpenCurrentFolderInNewTab,
              let browser = currentBrowser, browser.location == .webDAV(page.folder), browser.canOpenBrowserTab,
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentCopy(in: window)
    }
    var openFolderTabTitle: String {
        if let page, let selected, page.canOpenTrashFormerFolder(selected) { return "Open Former Folder in New Tab" }
        return page?.folder.isSearch == true && selected?.isFolder != true ? "Show in Folder in New Tab" : "Open Folder in New Tab"
    }
    var canShowProperties: Bool { currentBrowser != nil && selected != nil && !isLoading && failure == nil }
    var isShowingTrash: Bool { page?.folder.isTrash == true }
    var canDownloadNextcloudTrashCopy: Bool {
        guard canShowProperties, request == nil, isShowingTrash, let selected, selected.canDownloadTrashCopy,
              !selected.requiresTrashDownloadStaging || page?.isIncomplete == false && transferStagingDirectory != nil,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentCopy(in: window)
    }
    var canCopyFromTrashToFormerFolder: Bool {
        guard canShowProperties, request == nil, let selected, page?.canCopyTrashToFormerFolder(selected) == true,
              storedFileCopyHistory != nil, let browser = currentBrowser, browser.isActiveCommandPane,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return false }
        return canPresentCopy(in: window)
    }
    var canRestoreOwnCloudSelection: Bool {
        canReviewOwnCloudRestores && canShowProperties && currentBrowser?.isReadOnlyFileSession == false
            && selected.map { page?.canRestoreOwnCloudTrashFile($0) == true } == true
    }
    var canRestoreOwnCloudSelectionWithDifferentName: Bool {
        canRestoreOwnCloudSelection && selected.map { page?.canRestoreOwnCloudTrashFileWithDifferentName($0) == true } == true
    }
    var canReviewOwnCloudRestores: Bool {
        guard isConnected, request == nil, failure == nil, page?.canReviewOwnCloudRestores == true,
              ownCloudRestoreHistory != nil, let window = currentBrowser?.viewIfLoaded?.window else { return false }
        return canPresentCopy(in: window)
    }

    private var ownCloudRestoreHistory: OwnCloudTrashRestoreHistory? {
        guard page?.canReviewOwnCloudRestores == true else { return nil }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return ownCloudRestoreHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { .init(stateDirectory: $0) }
    }
    var canDownload: Bool {
        if canShowProperties, let selected, canDownloadItem(selected) { return true }
        return request == nil && failure == nil && currentBrowser?.recoverableFileOperations != nil && downloadGroup != nil
    }

    private func canDownloadItem(_ item: WebDAVItem) -> Bool {
        item.canDownload && (!item.requiresDownloadStaging || transferStagingDirectory != nil)
    }

    private var transferStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }
    var canDownloadFolder: Bool {
        guard isConnected, request == nil, failure == nil, let selected, page?.canDownloadFolder(selected) == true,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil else { return false }
        return RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
    }
    var canCopyToLocalPane: Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return false }
        if canDownloadFolder, let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        guard canDownload else { return false }
        if let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        return !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty
    }
    var localPaneCopyTitle: String { selected?.isFolder == true ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }
    var downloadFolderTitle: String { isShowingTrash ? "Download a Folder Copy from Trash…" : "Download Folder…" }
    var copyToOneDrivePaneTitle: String { selected?.isFolder == true ? "Copy Folder to OneDrive Pane…" : "Copy to OneDrive Pane…" }
    var canCopyToOneDrivePane: Bool {
        guard canShowProperties, request == nil, let selected, let page,
              (selected.isFolder ? page.canCopyFolderToOneDrive(selected) : page.canCopyToOneDrive(selected)),
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !OneDriveTabController.copyDestinations(from: browser, in: window,
            accepting: { !selected.isFolder || $0.canUploadFolder }).isEmpty
    }
    var canCopyToAmazonS3Pane: Bool {
        guard isConnected, canShowProperties, request == nil, let selected, page?.canCopyToAmazonS3(selected) == true,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !S3BucketTabController.copyDestinations(from: browser, in: window).isEmpty
    }
    var copyToDropboxPaneTitle: String { selected?.isFolder == true ? "Copy Folder to Dropbox Pane…" : "Copy to Dropbox Pane…" }
    var canCopyToDropboxPane: Bool {
        guard isConnected, canShowProperties, request == nil, let selected, let page,
              (selected.isFolder ? page.canCopyFolderToDropbox(selected) : page.canCopyToDropbox(selected)),
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !DropboxTabController.copyDestinations(from: browser, in: window,
            includingPersonalFiles: !selected.isFolder,
            accepting: { !selected.isFolder || $0.canCreateItems }).isEmpty
    }
    var canCopyFolderToGoogleDrivePane: Bool {
        guard isConnected, canShowProperties, request == nil, let selected, page?.canCopyFolderToGoogleDrive(selected) == true,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !GoogleDriveBrowserTabController.connectedCopyDestinations(from: browser, in: window).isEmpty
    }
    var copyToNextcloudPaneTitle: String {
        if isShowingTrash { return "Copy from Trash to Nextcloud Pane…" }
        return selected?.isFolder == true ? "Copy Folder to Nextcloud Pane…" : "Copy to Nextcloud Pane…"
    }
    var canCopyToNextcloudPane: Bool {
        guard isConnected, canShowProperties, request == nil, let selected, let page,
              let browser = currentBrowser, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !Self.nextcloudCopyDestinations(for: selected, from: page, browser: browser, in: window).isEmpty
    }
    var canCopyToOwnCloudPane: Bool {
        guard root.provider == .ownCloudServer, isConnected, canShowProperties, request == nil, let selected, let page,
              let browser = currentBrowser, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !Self.ownCloudCopyDestinations(for: selected, from: page, browser: browser, in: window).isEmpty
    }
    var canMoveToWebDAVPane: Bool {
        guard root.provider.usesClassicFileAPIs, canReviewRenames, canShowProperties, !isLoading, let selected, let page, let browser = currentBrowser,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return !Self.moveDestinations(for: selected, from: page, browser: browser, in: window).isEmpty
    }
    var canOpenInNextcloud: Bool {
        isConnected && canShowProperties && request == nil && root.provider == .nextcloud && selected?.canOpenInNextcloud == true
            && currentBrowser?.isActiveCommandPane == true
    }
    var canOpenFolderInNextcloud: Bool {
        isConnected && failure == nil && request == nil && page?.canOpenFolderInNextcloud == true
            && currentBrowser?.isActiveCommandPane == true
    }
    var canOpenNextcloudTrashInBrowser: Bool {
        isConnected && failure == nil && request == nil && page?.canOpenNextcloudTrashInBrowser == true
            && currentBrowser?.isActiveCommandPane == true
    }
    var canShowInNextcloudTrash: Bool {
        canOpenNextcloudTrashInBrowser && canShowProperties && selected.map { page?.canShowInNextcloudTrash($0) == true } == true
    }
    var canOpenSelectedPersonalSpaceLink: Bool {
        guard isConnected, canShowProperties, request == nil, currentBrowser?.isActiveCommandPane == true,
              let page, let selected else { return false }
        return page.canOpenPersonalSpaceLink(for: selected)
    }
    var canOpenCurrentPersonalSpaceLink: Bool {
        isConnected && failure == nil && request == nil && currentBrowser?.isActiveCommandPane == true
            && page?.canOpenPersonalSpaceLink(for: nil) == true
    }
    var canInspectNextcloudSharing: Bool { canOpenInNextcloud && page?.folder.isFiles == true }
    var canReadNextcloudComments: Bool { canReadNextcloudFileReport(.comments) }
    var canReadNextcloudItemActivity: Bool { canReadNextcloudFileReport(.itemActivity) }
    var canPostNextcloudComment: Bool {
        guard canReadNextcloudComments, let item = selected, currentBrowser?.isReadOnlyFileSession == false,
              !unconfirmedCommentPosts.contains(item.id) else { return false }
        return page?.canPostNextcloudComment(on: item) == true
    }

    private func canReadNextcloudFileReport(_ kind: NextcloudReportKind) -> Bool {
        guard isConnected, !isLoading, let page, let selected, let window = currentBrowser?.viewIfLoaded?.window,
              canPresentNextcloudFileReport(kind, in: window) else { return false }
        switch kind {
        case .comments: return page.canReadNextcloudComments(of: selected)
        case .itemActivity: return page.canReadNextcloudItemActivity(of: selected)
        }
    }
    fileprivate var reportedItemActivity: String? {
        guard isConnected, let summary = itemActivitySummary, summary.selection == listing.selectionRevision else { return nil }
        let count = summary.count == 1 ? "1 recent event" : "\(summary.count) recent events"
        return summary.partial ? count + " shown" : count
    }
    fileprivate var reportedVersions: String? {
        versionCount?.caption(for: page?.id, selection: listing.selectionRevision)
    }
    fileprivate var nextcloudReportStatusAction: BrowserViewController.StatusContextAction? {
        guard let browser = currentBrowser, let item = selected, let page else { return nil }
        let kind: NextcloudReportKind = !unconfirmedCommentPosts.contains(item.id) && reportedItemActivity != nil
            && canReadNextcloudItemActivity ? .itemActivity : .comments
        guard canReadNextcloudFileReport(kind) else { return nil }
        let title = kind == .comments ? "Comments…" : "Item Activity…"
        let description = kind == .comments ? "Read Nextcloud comments on the selected file" : "Read Nextcloud activity on the selected file"
        return browser.currentStatusAction(title: title, description: description) {
            [weak self, revision = listing.selectionRevision] browser in
            guard let self, browser.currentWebDAVTab === self, self.page?.id == page.id,
                  selected?.id == item.id, listing.selectionRevision == revision else { return }
            showNextcloudFileReport(kind)
        }
    }
    var canCopyExistingPublicLink: Bool {
        guard isConnected, canShowProperties, request == nil, currentBrowser?.isActiveCommandPane == true,
              let page, let selected else { return false }
        return page.canCopyExistingPublicLink(for: selected)
    }
    var canInspectOpenCloudSharing: Bool {
        guard isConnected, canShowProperties, request == nil, currentBrowser?.isActiveCommandPane == true,
              let page, let selected else { return false }
        return page.canInspectOpenCloudSharing(of: selected)
    }
    var canEditLocalCopy: Bool {
        guard canShowProperties, request == nil, let browser = currentBrowser, browser.hasFileCommandFocus,
              !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView), let selected else { return false }
        return LocalTextEditorFeature.ordinaryEnabled && selected.canReadText
            && EditorOpeningSupport.supportsExplicitTextDraft(forFilename: selected.name)
    }
    var canCheckStorage: Bool { currentBrowser != nil && page?.canCheckStorage == true && !isLoading && failure == nil }
    var canCreateFolder: Bool {
        canReviewFolderActivity && page?.canCreateFolder == true && failure == nil && currentBrowser?.isReadOnlyFileSession == false
    }
    var canReviewFolderActivity: Bool {
        currentBrowser != nil && page?.canReviewFolderActivity == true && page?.folder.isFiles == true
            && !isLoading && folderHistory != nil
    }
    var canReviewCopies: Bool {
        currentBrowser != nil && page?.canReviewFileCopies == true && request == nil && fileCopyHistory != nil
    }
    var offersFileCopies: Bool { page?.allowsFileCopies == true }
    var offersOwnCloudUploads: Bool { page?.allowsOwnCloudUploads == true }
    var canCreateFileCopy: Bool {
        canReceiveFileCopy && currentBrowser?.isActiveCommandPane == true
    }
    var canCreateEmptyTextFile: Bool {
        isConnected && canReviewCopies && page?.canCreateEmptyTextFile == true && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false && currentBrowser?.isActiveCommandPane == true
    }
    var canUploadLocalFile: Bool {
        canCreateFileCopy || canReceiveStandardFile && currentBrowser?.isActiveCommandPane == true
            || isConnected && canReviewCopies && page?.canUploadOwnCloudFile == true && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false && currentBrowser?.isActiveCommandPane == true
    }
    private var canReceiveStandardFile: Bool {
        isConnected && canReviewCopies && page?.canCreateStandardRootFile == true && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false
    }
    func canReceiveLocalPaneFiles(_ count: Int) -> Bool {
        (1...CloudUploadGroupReport.maximumFiles).contains(count)
            && (canReceiveFileCopy || count == 1 && canReceiveStandardFile)
    }
    var canReceiveFileCopy: Bool {
        isConnected && canReviewCopies && page?.canCreateFileCopy == true && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false
    }
    var canPasteLocalFile: Bool {
        canReceiveLocalPaneFiles(1) && currentBrowser?.isActiveCommandPane == true && currentBrowser?.canPasteLocalCopies == true
    }
    var canUploadLocalFolder: Bool { canReceiveLocalFolder && currentBrowser?.isActiveCommandPane == true }
    private var canReceiveLocalFolder: Bool {
        canCreateFolder && (canReceiveFileCopy || canReceiveOwnCloudCopy && page?.canUploadOwnCloudFolder == true)
    }
    var uploadFolderTitle: String { "Upload Folder to \(root.provider.name)" }
    var canDuplicateSelection: Bool {
        guard isConnected, canReviewCopies, failure == nil, let page, let selected, let browser = currentBrowser,
              !browser.isReadOnlyFileSession, browser.isActiveCommandPane, browser.hasFileCommandFocus else { return false }
        if selected.isFolder { return canCreateFileCopy && folderHistory != nil && page.canDuplicateNextcloudFolder(selected) }
        return page.canDuplicateFile(selected)
    }
    var canCopyEarlierVersionOnServer: Bool {
        canUploadLocalFile && selected.map { page?.canCopyEarlierVersionOnServer(of: $0) == true } == true
            && currentBrowser?.hasFileCommandFocus == true
    }
    var canRestoreEarlierNextcloudVersion: Bool {
        guard canReviewOriginalSaves, let page, let selected, failure == nil, let browser = currentBrowser,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        return page.canRestoreEarlierNextcloudText(of: selected)
    }
    var copyEarlierVersionTitle: String { "Copy Earlier Version in \(root.provider.name)" }
    var canReviewRenames: Bool {
        isConnected && request == nil && page?.canReviewFileRenames == true
            && currentBrowser?.isActiveCommandPane == true && renameHistory != nil
    }
    var canReviewOriginalSaves: Bool {
        isConnected && request == nil && currentBrowser?.isActiveCommandPane == true && originalSaveHistory != nil
    }
    var canCheckLocalActivity: Bool {
        !isLoading && isConnected && (folderHistory != nil || fileCopyHistory != nil || renameHistory != nil
            || originalSaveHistory != nil || ownCloudRestoreHistory != nil)
    }
    var canRenameSelection: Bool {
        guard canReviewRenames, failure == nil, let page, let selected,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView) else { return false }
        return page.canRenameFile(selected)
    }
    var canOpenFavorites: Bool {
        root.provider.usesClassicFileAPIs && currentBrowser != nil && isConnected && page?.folder.isFiles == true
            && request == nil && failure == nil
    }
    var offersProjectSpaces: Bool { page?.canBrowseProjectSpaces == true }
    var canBrowseProjectSpaces: Bool {
        guard isConnected, request == nil, failure == nil, offersProjectSpaces,
              let browser = currentBrowser else { return false }
        return browser.isActiveCommandPane && browser.canOpenBrowserTab
    }
    var offersClassicIncomingShares: Bool { page?.canBrowseClassicIncomingShares == true }
    var canBrowseIncomingShares: Bool {
        guard isConnected, request == nil, failure == nil, offersClassicIncomingShares,
              let browser = currentBrowser else { return false }
        return browser.isActiveCommandPane && browser.canOpenBrowserTab
    }
    var incomingSharesTitle: String { "Shared with Me in \(root.provider.name)" }
    var offersOpenCloudIncomingShares: Bool { page?.canBrowseOpenCloudIncomingShares == true }
    var canBrowseOpenCloudIncomingShares: Bool {
        isConnected && request == nil && failure == nil && offersOpenCloudIncomingShares
            && currentBrowser?.isActiveCommandPane == true
    }
    var canOpenTrash: Bool {
        currentBrowser != nil && isConnected && page?.canBrowseTrash == true && request == nil && failure == nil
    }
    var canSearchNextcloudNames: Bool {
        page?.canSearchNames == true && request == nil && failure == nil && currentBrowser?.isActiveCommandPane == true
    }
    var canSearchAccountNames: Bool {
        (page?.canSearchSpaceNames == true || page?.canSearchOwnCloudNames == true)
            && request == nil && failure == nil && currentBrowser?.isActiveCommandPane == true
    }
    var accountNameSearchTitle: String { "Find by Name in \(root.provider.name)…" }
    var canBrowseNextcloudTags: Bool {
        page?.canBrowseTags == true && request == nil && failure == nil && currentBrowser?.isActiveCommandPane == true
    }
    var canEditNextcloudTags: Bool {
        guard canShowProperties, let selected, let browser = currentBrowser, browser.isActiveCommandPane,
              !browser.isReadOnlyFileSession else { return false }
        return page?.canEditTags(for: selected) == true
    }
    var favoriteActionTitle: String { selected?.isFavorite == true ? "Remove from Favorites" : "Add to Favorites" }
    var canChangeFavorite: Bool {
        guard let page, let selected else { return false }
        return canShowProperties && request == nil && page.canSetFavorite(selected) && favoriteAwaitingRefresh != page.id
            && currentBrowser?.isReadOnlyFileSession == false
    }
    var canBrowseWebDAVVersions: Bool {
        guard canShowProperties, request == nil, let selected, currentBrowser?.isActiveCommandPane == true else { return false }
        return page?.canBrowseVersions(of: selected) == true
    }

    var canReviewVersionLabels: Bool {
        isConnected && !isLoading && currentBrowser?.isActiveCommandPane == true && versionLabelHistory != nil
    }

    var canLabelEarlierVersion: Bool {
        guard canReviewVersionLabels, canBrowseWebDAVVersions, let selected,
              currentBrowser?.isReadOnlyFileSession == false else { return false }
        return page?.canLabelNextcloudVersions(of: selected) == true
    }

    private var versionLabelHistory: NextcloudVersionLabelHistory? {
        guard page?.canReviewNextcloudVersionLabels == true else { return nil }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return versionLabelHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(NextcloudVersionLabelHistory.init(stateDirectory:))
    }

    private var folderHistory: WebDAVFolderHistory? {
        guard page?.canReviewFolderActivity == true else { return nil }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let folderHistoryForVerification { return folderHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { WebDAVFolderHistory(stateDirectory: $0) }
    }

    private var fileCopyHistory: WebDAVFileCopyHistory? {
        page?.canReviewFileCopies == true ? storedFileCopyHistory : nil
    }

    private var storedFileCopyHistory: WebDAVFileCopyHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return fileCopyHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { directory in
            switch root.provider {
            case .ownCloudServer: .ownCloudServer(stateDirectory: directory)
            case .standard: .standardRoot(stateDirectory: directory)
            default: .init(stateDirectory: directory)
            }
        }
    }

    private var renameHistory: WebDAVFileRenameHistory? {
        guard page?.canReviewFileRenames == true else { return nil }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let renameHistoryForVerification { return renameHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { directory in
            root.provider == .ownCloudServer ? .ownCloudServer(stateDirectory: directory) : .init(stateDirectory: directory)
        }
    }

    private var originalSaveHistory: WebDAVOriginalSaveHistory? {
        guard ApplicationWebDAV.allowsOriginalSave(on: root.provider), page?.allowsOriginalSaveActivity == true else { return nil }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return originalSaveHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { directory in
            switch root.provider {
            case .ownCloudServer: .ownCloudServer(stateDirectory: directory)
            case .openCloud: .openCloud(stateDirectory: directory)
            default: .init(stateDirectory: directory)
            }
        }
    }

    private var currentBrowser: BrowserViewController? {
        guard let browser, !browser.isBrowserSuspended, browser.currentWebDAVTab === self,
              case .webDAV(let folder) = browser.location, folder.connectionID == root.connectionID else { return nil }
        return browser
    }

    private var selected: WebDAVItem? {
        guard let index = listing.selectedSourceIndex, let items = page?.items, items.indices.contains(index) else { return nil }
        return items[index]
    }

    private func canOpenText(_ item: WebDAVItem) -> Bool {
        guard item.canReadText, let key = EditorOpeningSupport.key(forFilename: item.name) else { return false }
        return EditorOpeningSupport.extensions.contains(key)
    }

    var selectedTextForPaneComparison: ConnectedTextComparisonSelection? {
        guard canShowProperties, request == nil, let page, page.folder.isFiles, let selected, canOpenText(selected),
              let browser = currentBrowser else { return nil }
        return .init(name: selected.name, provider: root.provider.name, folderName: page.folder.isRoot ? nil : page.folder.name,
            isCurrent: listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.canShowProperties == true && self?.page?.id == page.id && self?.selected?.id == selected.id
            }, read: { [session] in try await session.readText(selected, in: page) },
            validate: { [session] in try await session.validateTextSelection(selected, in: page) })
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func attach(to browser: BrowserViewController, location: WebDAVFolderLocation) {
        self.browser = browser
        if page?.folder != location {
            hasFolderActivity = false
            hasCopyActivity = false
            hasRenameActivity = false
            hasOriginalSaveActivity = false
            hasOwnCloudRestoreActivity = false
            activityUnavailable = false
        }
        table.behavior = browser.settings.behavior
        InterfaceMetrics.setRowHeight(table, base: 25)
        if let prepared, prepared.folder == location {
            self.prepared = nil
            let selected = preparedFolderSelection.flatMap { $0.page == prepared.id ? $0.item : nil }
            preparedFolderSelection = nil
            apply(prepared, selecting: selected.map { Set([$0]) } ?? [])
        } else {
            prepared = nil
            preparedFolderSelection = nil
            page = nil
            storageStatus = nil
            listing.clear(whileLoading: isConnected ? .webDAV(location) : nil)
            if isConnected { load(location) }
            else { browser.renderWebDAVStatus() }
        }
    }

    func leaveVisit() {
        localFileDrag.retire()
        request?.task.cancel()
        activityRead?.task.cancel()
        acceptedDrops.removeAll()
        checkedDriveDrop = nil
        checkedStandardDrop = nil
    }

    func disconnect(reason: String? = nil) -> Task<Void, Never> {
        localFileDrag.retire()
        let pending = request?.task
        pending?.cancel()
        let activity = activityRead?.task
        activity?.cancel()
        let documents = Array(snapshots.values)
        snapshots.removeAll()
        let comparison = versionComparison
        versionComparison = nil
        let raster = rasters.takeWindow()
        isConnected = false
        page = nil
        prepared = nil
        preparedFolderSelection = nil
        failure = reason
        actionStatus = nil
        hasFolderActivity = false
        hasCopyActivity = false
        hasRenameActivity = false
        hasOriginalSaveActivity = false
        hasOwnCloudRestoreActivity = false
        activityUnavailable = false
        storageStatus = nil
        listing.clear()
        currentBrowser?.renderWebDAVStatus()
        browser?.refreshCloudStorageLocations()
        return Task { [session] in
            await session.disconnect()
            await pending?.value
            await activity?.value
            for document in documents { await document.closeAndDrain() }
            await comparison?.closeAndDrain()
            await raster?.closeAndDrain()
        }
    }

    @objc func refresh() {
        guard let browser = currentBrowser, case .webDAV(let folder) = browser.location, isConnected else { return }
        load(folder, preservingSelection: true)
    }

    private func load(_ folder: WebDAVFolderLocation, preservingSelection: Bool = false) {
        storageStatus = nil
        let previous = preservingSelection ? page : nil
        let selected: Set<UUID> = if let previous {
            Set(listing.selectedSourceIndices.compactMap { previous.items.indices.contains($0) ? previous.items[$0].id : nil })
        } else { [] }
        let revision = listing.selectionRevision
        read({ [session] _ in try await session.list(folder) }) { [weak self] page, _ in
            guard let self else { return }
            let surviving = if let previous, self.page?.id == previous.id, listing.selectionRevision == revision {
                page.survivingSelection(selected, from: previous)
            } else { Set<UUID>() }
            apply(page, selecting: surviving)
        }
    }

    @objc func checkStorage() {
        guard canCheckStorage, let page else { return }
        storageStatus = nil
        read(message: "Checking server storage…", { [session] _ in try await session.checkStorage(in: page) }) { [weak self] report, _ in
            guard let self, self.page?.id == page.id else { return }
            storageStatus = report
        }
    }

    @objc func openFavorites() {
        guard canOpenFavorites, let page, currentBrowser?.isActiveCommandPane == true else { return }
        read(message: "Reading \(root.provider.name) favorites…", { [session] _ in
            try await session.showFavorites(from: page)
        }) { [weak self] next, browser in
            self?.prepared = next
            browser.navigate(to: .webDAV(next.folder))
        }
    }

    @objc func downloadNextcloudTrashCopy() {
        guard canDownloadNextcloudTrashCopy, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let roots = browser.chosenCloudRoots
        let staging = transferStagingDirectory
        let fixture: (() -> URL?)?
        #if DEBUG
        fixture = browser.isControlledVerification ? downloadDestinationForVerification : nil
        #else
        fixture = nil
        #endif
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(matching: (page.id, selected.id), message: "Checking the selected Nextcloud Trash file…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { current() && selection() && browser.viewIfLoaded?.window === window }
                return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: "Nextcloud Trash",
                    from: browser, in: window, initialCloudRoots: roots, current: admit, chooseForVerification: fixture) {
                        destination, operations, roots, access in
                        try await session.prepareTrashCopy(selected, in: page, to: destination, using: operations,
                            chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                            receivedBytes: { @MainActor [weak self] received, total in
                                guard admit() else { return }
                                self?.showDownloadProgress(received, total: total, message: "Checking bytes from Nextcloud Trash")
                            }, confirming: admit)
                    }
             }) { [weak self] result, _ in
                if let result {
                    self?.actionStatus = CloudDownloadPresentation.status(for: result, completed: "Saved a local copy from Nextcloud Trash.")
                }
             }
    }

    @objc func openSelectedFolderInNewTab() {
        guard canOpenFolderInNewTab, let selected else { return }
        openFolderInNewTab(selected)
    }

    @discardableResult func openCurrentFolderInNewTab() -> Bool {
        canOpenCurrentFolderInNewTab && openFolderInNewTab(nil)
    }

    @discardableResult private func openFolderInNewTab(_ selected: WebDAVItem?) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let folderIsCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return self.page?.id == page.id && (selected == nil || self.selected?.id == selected?.id)
                && browser.canOpenBrowserTab && canPresentCopy(in: window)
        }
        let remainsCurrent = selected == nil ? folderIsCurrent : listing.selectionIsCurrent(in: browser, matching: folderIsCurrent)
        read(matching: selected.map { (page.id, $0.id) }, message: "Opening a new \(root.provider.name) tab…",
             { [session, weak browser] current in
                 let confirm: @MainActor @Sendable () -> Bool = { current() && remainsCurrent() }
                 let opened: (session: WebDAVSession, page: WebDAVFolderPage, selectedID: UUID?)
                 if let selected {
                     opened = try await session.openFolderInNewTab(selected, in: page, confirming: confirm)
                 } else {
                     let branch = try await session.openCurrentFolderInNewTab(from: page, confirming: confirm)
                     opened = (branch.session, branch.page, nil)
                 }
                 guard confirm(), let browser,
                       ApplicationWebDAV.shared.installFolderTab(opened.session, page: opened.page, from: page,
                        selected: selected, marking: opened.selectedID, in: browser) else {
                     await opened.session.disconnect()
                     throw WebDAVFailure.changed
                 }
             }) { _, _ in }
        return true
    }

    @objc func copyFromTrashToFormerFolder() {
        guard canCopyFromTrashToFormerFolder, let page, let item = selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let history = storedFileCopyHistory else { return }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the former Nextcloud folder…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let target = try await session.observeTrashFormerFolder(item, in: page, confirming: admit)
            guard admit() else { throw WebDAVFailure.changed }
            let title = "Copy to Former Folder"
            let destination = target.pathNames.joined(separator: " › ")
            let initial = WebDAVSession.acceptsFileCopyName(item.name) ? item.name : "Recovered File"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Create a file in \(destination), the location reported by Nextcloud. The deleted item stays in Trash.",
                    initial: initial, fieldLabel: "Filename") {
                        WebDAVSession.acceptsFileCopyName($0) ? nil : "Enter a valid filename."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard admit() else { throw WebDAVFailure.changed }
            let result = try await session.copyTrashFile(item, to: target, named: name, in: page, history: history, confirming: admit)
            return switch result {
            case .created: "Copied the file to \(destination)."
            case .createdWithLocalRecord: "Copied the file to \(destination). Open Nextcloud Files to review Copy Activity."
            case .needsReview, .stoppedWithLocalRecord: "Open Nextcloud Files to review Copy Activity before trying again."
            }
        }) { [weak self] notice, _ in self?.actionStatus = notice }
    }

    @objc func restoreOwnCloudSelection() { restoreSelectedOwnCloudFile(changingName: false) }
    @objc func restoreOwnCloudSelectionWithDifferentName() { restoreSelectedOwnCloudFile(changingName: true) }

    private func restoreSelectedOwnCloudFile(changingName: Bool) {
        guard (changingName ? canRestoreOwnCloudSelectionWithDifferentName : canRestoreOwnCloudSelection),
              let page, let item = selected, let destination = item.originalLocation,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window, let history = ownCloudRestoreHistory else { return }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the ownCloud restore…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (OwnCloudTrashRestoreOutcome, WebDAVFolderPage?)? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && selection() && canPresentCopy(in: window) && !browser.isReadOnlyFileSession
            }
            guard admit() else { throw WebDAVFailure.changed }
            let outcome: OwnCloudTrashRestoreOutcome
            if changingName {
                let offer = try await session.observeOwnCloudTrashRestore(item, in: page, confirming: admit)
                guard admit() else { throw WebDAVFailure.changed }
                let title = "Restore With a Different Name"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, item.name) }
                else {
                    let sheet = NativeTextInputSheet(title: title, confirmTitle: "Restore File",
                        message: "Restore “\(item.name)” to \(offer.folderName). If the chosen name is taken, the file stays in Trash.",
                        initial: item.name, fieldLabel: "New filename") {
                            WebDAVSession.acceptsUnusedSiblingName($0, differingFrom: item.name) ? nil : "Enter a different filename."
                        }
                    name = await sheet.choose(in: window)
                    if name != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                }
                guard let name else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                outcome = try await session.restoreOwnCloudTrashFile(item, named: name, using: offer, in: page,
                    history: history, confirming: admit)
            } else {
                guard await CloudTrashPresentation.confirmRestore(file: item.name, to: destination, from: browser, in: window)
                else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                outcome = try await session.restoreOwnCloudTrashFile(item, in: page, history: history, confirming: admit)
            }
            switch outcome {
            case .restored, .restoredWithLocalRecord:
                let refreshed = current() ? try? await session.list(page.folder) : nil
                return (outcome, refreshed)
            case .needsReview, .stoppedWithLocalRecord:
                return (outcome, nil)
            }
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed) = result else { return }
            if let refreshed { apply(refreshed) }
            if outcome != .restored { hasOwnCloudRestoreActivity = true }
            actionStatus = switch outcome {
            case .restored: refreshed == nil ? "Restored in ownCloud. Refresh Trash to update the list." : "Restored in ownCloud."
            case .restoredWithLocalRecord: "Restored in ownCloud. A local record remains in Restore Activity."
            case .needsReview: "The restore is unconfirmed. Check Restore Activity before trying again."
            case .stoppedWithLocalRecord: "The restore stopped. A local record remains in Restore Activity."
            }
        }
    }

    @objc func reviewOwnCloudRestores() {
        guard canReviewOwnCloudRestores, let page, let history = ownCloudRestoreHistory,
              let window = currentBrowser?.viewIfLoaded?.window else { return }
        read(message: "Opening Restore Activity…", { [weak self, weak window, session] current -> (Bool, String?) in
            let records = try await session.pendingOwnCloudTrashRestores(in: page, history: history)
            guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            guard !records.isEmpty else { return (false, "There are no locally recorded ownCloud restores for this account.") }
            let choice = await CloudActivitySheet.choose(title: "ownCloud Restore Activity", names: records.map(\.displayName),
                message: "Check the recorded destination and Trash, or clear Traverse’s local record.", checkTitle: "Check Restore", in: window)
            guard let choice else { return (true, nil) }
            guard current(), canPresentCopy(in: window), records.indices.contains(choice.index) else { throw WebDAVFailure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                try await session.forgetOwnCloudTrashRestore(record, in: page, history: history)
                return (records.count > 1, "Local record cleared.")
            }
            let state = try await session.checkOwnCloudTrashRestore(record, in: page, history: history)
            let notice = switch state {
            case .restored: "The recorded file version is at the destination shown in Restore Activity."
            case .stillInTrash: "The recorded file version is still in Trash."
            case .changed: "Traverse couldn’t verify the recorded file version at either location."
            }
            return (true, notice)
        }) { [weak self] result, _ in
            self?.hasOwnCloudRestoreActivity = result.0
            self?.actionStatus = result.1
        }
    }

    @objc func browseProjectSpaces() {
        guard canBrowseProjectSpaces, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentCopy(in: window) else { return }
        read(message: "Reading Project Spaces…", { [weak self, weak browser, weak window, session] current -> String? in
            let catalog = try await session.projectSpaces(from: page)
            guard let self, let browser, let window, current(), canPresentCopy(in: window), browser.canOpenBrowserTab else {
                throw WebDAVFailure.changed
            }
            guard !catalog.projects.isEmpty else {
                return catalog.isIncomplete ? "No Project Space could be confirmed in this list." : "No Project Spaces are available to this account."
            }
            guard let choice = await chooseProjectSpace(catalog, in: window) else { return nil }
            guard current(), canPresentCopy(in: window), browser.canOpenBrowserTab else { throw WebDAVFailure.changed }
            let opened = try await session.openProjectSpace(choice, from: catalog, in: page)
            guard current(), canPresentCopy(in: window), browser.canOpenBrowserTab,
                  ApplicationWebDAV.shared.installProjectSpace(opened.session, page: opened.page, in: browser) else {
                await opened.session.disconnect()
                throw WebDAVFailure.changed
            }
            return nil
        }) { [weak self] notice, _ in self?.actionStatus = notice }
    }

    @objc func browseIncomingShares() {
        guard canBrowseIncomingShares, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentCopy(in: window) else { return }
        let provider = page.folder.provider.name
        read(message: "Reading \(provider) shares…", { [weak self, weak browser, weak window, session] current -> String? in
            let report = try await session.incomingClassicShares(in: page)
            guard let self, let browser, let window else { return nil }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && self.page?.id == page.id && browser.canOpenBrowserTab && self.canPresentCopy(in: window)
            }
            guard stillCurrent() else { return nil }
            guard !report.items.isEmpty else {
                return report.isIncomplete ? "No eligible direct \(provider) shares could be shown." : "No direct \(provider) shares are available to this account."
            }
            let rows = report.items.map { item in
                NativeChoiceSheet<UUID>.Row(title: item.name, detail: item.containingFolder, value: item.id,
                    icon: symbol(item.isFolder ? "folder" : "doc", item.isFolder ? "Folder" : "File"))
            }
            let sheet = NativeChoiceSheet(title: incomingSharesTitle, heading: "Choose a Share",
                confirm: "Open Read-Only Tab", rows: rows, note: report.isIncomplete ? "Showing eligible direct shares only." : nil,
                filterPrompt: rows.count > 8 ? "Find a share" : nil)
            guard let id = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification),
                  let item = report.items.first(where: { $0.id == id }) else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard stillCurrent() else { throw WebDAVFailure.changed }
            let opened = try await session.openIncomingClassicShare(id, in: report, from: page, confirming: stillCurrent)
            guard stillCurrent(), ApplicationWebDAV.shared.installIncomingShareTab(opened.session, page: opened.page, from: page,
                item: item, marking: opened.selectedID, in: browser) else {
                await opened.session.disconnect()
                throw WebDAVFailure.changed
            }
            return nil
        }) { [weak self] notice, _ in self?.actionStatus = notice }
    }

    @objc func browseOpenCloudIncomingShares() {
        guard canBrowseOpenCloudIncomingShares, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window), canOpenBrowserLink(in: window) else { return }
        read(message: "Reading OpenCloud shares…", { [weak self, weak browser, weak window, session] current -> (URL?, String?) in
            let report = try await session.incomingOpenCloudShares(in: page)
            guard let self, let browser, let window else { return (nil, nil) }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && self.page?.id == page.id && self.canPresentCopy(in: window) && self.canOpenBrowserLink(in: window)
            }
            guard stillCurrent() else { return (nil, nil) }
            guard !report.items.isEmpty else {
                let notice = report.isIncomplete ? "No eligible direct OpenCloud shares could be shown."
                    : "No direct OpenCloud shares are available to this account."
                return (nil, notice)
            }
            let rows = report.items.map { item in
                let detail = item.isFolder ? "Folder" : item.byteCount.map(FileSizeText.string) ?? "File"
                return NativeChoiceSheet<UUID>.Row(title: item.name, detail: detail, value: item.id,
                    icon: symbol(item.isFolder ? "folder" : "doc", item.isFolder ? "Folder" : "File"))
            }
            let sheet = NativeChoiceSheet(title: "Shared with Me in OpenCloud", heading: "Choose a Share",
                confirm: "Open in Browser", rows: rows, note: report.isIncomplete ? "Showing eligible direct shares only." : nil,
                filterPrompt: rows.count > 8 ? "Find a share" : nil)
            guard let choice = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification) else {
                return (nil, nil)
            }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard stillCurrent() else { throw WebDAVFailure.changed }
            let address = try await session.openCloudShareBrowserAddress(choice, in: report, from: page, confirming: stillCurrent)
            return (address, nil)
        }) { [weak self, weak window] result, browser in
            guard let self, let window, self.page?.id == page.id,
                  canPresentCopy(in: window), canOpenBrowserLink(in: window) else { return }
            if let address = result.0 { openWebDAVLink(address, from: browser) }
            else { actionStatus = result.1 }
        }
    }

    private func chooseProjectSpace(_ catalog: PersonalSpaceProjectCatalog, in window: NSWindow) async -> UUID? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return projectChoiceForVerification?(catalog) }
        #endif
        let counts = Dictionary(grouping: catalog.projects, by: \.name)
        let rows = catalog.projects.map { project in
            NativeChoiceSheet<UUID>.Row(title: project.name, detail: counts[project.name, default: []].count > 1
                ? "Space ID ending in \(project.shortIdentifier)" : "", value: project.id)
        }
        return await NativeChoiceSheet(title: "Project Spaces", heading: "\(root.provider.name) Project Spaces", confirm: "Open in New Tab", rows: rows,
            note: catalog.isIncomplete ? "The server returned a partial list of spaces." : nil,
            filterPrompt: rows.count > 8 ? "Filter Project Spaces" : nil).choose(in: window)
    }

    @objc func openTrash() {
        guard canOpenTrash, let page, currentBrowser?.isActiveCommandPane == true else { return }
        read(message: "Reading \(root.provider.name) Trash…", { [session] _ in try await session.showTrash(from: page) }) { [weak self] next, browser in
            self?.prepared = next
            browser.navigate(to: .webDAV(next.folder))
        }
    }

    @objc func findNextcloudNames() {
        guard canSearchNextcloudNames else { return }
        findNames()
    }

    @objc func findAccountNames() {
        guard canSearchAccountNames else { return }
        findNames()
    }

    @objc func showRecentFiles() {
        guard canSearchNextcloudNames, let page else { return }
        read(message: "Finding recently modified files…", { [session] _ in
            try await session.showRecentFiles(from: page)
        }) { [weak self] next, browser in
            self?.prepared = next
            browser.navigate(to: .webDAV(next.folder))
        }
    }

    private func findNames() {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { return }
        let provider = root.provider
        read(message: "Searching \(provider.name) by name…", { [weak self, weak window, session] current -> WebDAVFolderPage? in
            guard let self, let window, current(), self.page?.id == page.id else { return nil }
            guard let query = await chooseFilenameQuery(in: window, provider: provider, project: page.isProjectSpace),
                  current(), self.page?.id == page.id,
                  let browser = currentBrowser, browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
                  window.isKeyWindow || browser.isControlledVerification else { return nil }
            if provider.usesPersonalSpace { return try await session.searchSpaceNames(query, from: page) }
            return try await session.searchNames(query, from: page)
        }) { [weak self] next, browser in
            guard let self, let next else { return }
            prepared = next
            browser.navigate(to: .webDAV(next.folder))
        }
    }

    @objc func browseNextcloudTags() {
        guard canBrowseNextcloudTags, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentCopy(in: window) else { return }
        read(message: "Reading assigned Nextcloud tags…", { [weak self, weak window, session] current -> (WebDAVFolderPage?, String?) in
            let catalog = try await session.assignedTags(in: page)
            guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            if catalog.tags.isEmpty { return (nil, "Nextcloud returned no assigned tags to show.") }
            let selection = await chooseTag(in: catalog, window: window, whileCurrent: current)
            guard let selection else { return (nil, nil) }
            guard current(), self.page?.id == page.id, canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            return (try await session.showTaggedFiles(selection, from: catalog, in: page), nil)
        }) { [weak self] result, browser in
            guard let self else { return }
            if let next = result.0 {
                prepared = next
                browser.navigate(to: .webDAV(next.folder))
            } else { actionStatus = result.1 }
        }
    }

    @objc func editNextcloudTags() {
        guard canEditNextcloudTags, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        read(matching: (page.id, selected.id), message: "Checking Nextcloud tags…", deliveringAfterStop: true,
            { [weak self, weak window, session] current -> String? in
                let review = try await session.inspectEditableTags(for: selected, in: page)
                guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
                guard !review.tags.isEmpty else { return "Nextcloud returned no editable tags for this file." }
                guard let tag = await chooseEditableTag(from: review, in: window, current: current) else { return nil }
                guard current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
                let result = try await session.changeTag(tag.id, from: review, in: page) { [weak self, weak window] in
                    guard let self, let window else { return false }
                    return current() && currentBrowser?.isReadOnlyFileSession == false && canPresentCopy(in: window)
                }
                return switch result {
                case .updated: tag.isAssigned ? "Removed the Nextcloud tag." : "Applied the Nextcloud tag."
                case .changed: "The file or tag changed. Reopen Edit Nextcloud Tags to check the current tags."
                case .needsRefresh: "The Nextcloud tag change is unconfirmed. Reopen Edit Nextcloud Tags to check it."
                }
            }) { [weak self] message, _ in self?.actionStatus = message }
    }

    private func chooseEditableTag(from review: NextcloudFileTagReview, in window: NSWindow, current: () -> Bool)
        async -> NextcloudFileTagReview.Entry? {
        let rows = review.tags.map { entry in
            NativeChoiceSheet<NextcloudFileTagReview.Entry>.Row(title: entry.name, detail: entry.isAssigned ? "Applied" : "Available",
                value: entry, confirmationTitle: entry.isAssigned ? "Remove Tag" : "Apply Tag")
        }
        let sheet = NativeChoiceSheet(title: "Edit Nextcloud Tags", heading: review.fileName, rows: rows,
            primary: .init(title: "Apply Tag", identifier: "webdav-update-tag") { selected, _ in selected },
            note: "Tag changes may run rules configured on your Nextcloud server.",
            filterPrompt: "Filter tags", size: .init(width: 490, height: 370))
        #if DEBUG
        if currentBrowser?.isControlledVerification == true {
            guard let content = sheet.contentForVerification, let id = editTagForVerification?(review, content) else { return nil }
            return review.tags.first { $0.id == id }
        }
        #endif
        let choice = await sheet.choose(in: window)
        if choice != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return choice
    }

    private func chooseTag(in catalog: NextcloudTagCatalog, window: NSWindow, whileCurrent current: () -> Bool) async -> UUID? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return tagChoiceForVerification?(catalog) }
        #endif
        let rows = catalog.tags.map { NativeChoiceSheet<UUID>.Row(title: $0.name, detail: "", value: $0.id) }
        let sheet = NativeChoiceSheet(title: "Nextcloud Tags", heading: "Assigned Tags", rows: rows,
            primary: .init(title: "Show Tagged Files") { id, _ in id },
            note: catalog.isIncomplete ? "Some tags could not be shown." : nil,
            filterPrompt: "Filter tags", size: .init(width: 440, height: 330))
        let selection = await sheet.choose(in: window)
        if selection != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return selection
    }

    private func chooseFilenameQuery(in window: NSWindow, provider: WebDAVProvider, project: Bool) async -> String? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return filenameQueryForVerification?() }
        #endif
        let message = if provider == .ownCloudServer {
            "Search from this account’s root. The server may also search indexed content. Traverse shows only matching names."
        } else if provider.usesPersonalSpace {
            project ? "Search file and folder names in this Project Space." : "Search file and folder names in this Personal space."
        } else { "Search file and folder names in this folder and its subfolders." }
        let sheet = NativeTextInputSheet(title: "Find by Name in \(provider.name)", confirmTitle: "Find", message: message,
            initial: "", fieldLabel: "Name contains") { query in
                if provider.usesPersonalSpace {
                    return WebDAVSession.acceptsSpaceFilenameQuery(query) ? nil : "Enter up to 128 UTF-8 bytes without wildcards, double quotes or backslashes."
                }
                return WebDAVSession.acceptsFilenameQuery(query) ? nil : "Enter part of a name, up to 128 UTF-8 bytes."
            }
        return await sheet.choose(in: window)
    }

    @objc func changeFavorite() {
        guard canChangeFavorite, let page, let selected, let wasFavorite = selected.isFavorite,
              currentBrowser?.isActiveCommandPane == true else { return }
        favoriteAwaitingRefresh = page.id
        let newValue = !wasFavorite
        let message = newValue ? "Adding to Favorites…" : "Removing from Favorites…"
        read(matching: (page.id, selected.id), message: message, deliveringAfterStop: true, { [session] current in
            let outcome = try await session.setFavorite(newValue, on: selected, in: page, confirming: current)
            let refreshed: WebDAVFolderPage?
            if outcome == .updated, current() { refreshed = try? await session.list(page.folder) }
            else { refreshed = nil }
            return (outcome, refreshed)
        }) { [weak self] result, _ in
            guard let self else { return }
            if let refreshed = result.1 { apply(refreshed) }
            actionStatus = switch result.0 {
            case .updated:
                (newValue ? "Added to Favorites." : "Removed from Favorites.") + (result.1 == nil ? " Refresh the listing." : "")
            case .changed: "The item changed. Refresh before changing its favorite status."
            case .needsRefresh: "The favorite change is unconfirmed. Refresh to check its current state."
            }
        }
    }

    @objc func activateSelection() {
        guard canOpenSelection, let selected, let page else { return }
        if page.folder.isMetadataSearch {
            read(matching: (page.id, selected.id), message: "Checking the item’s folder…", { [session] _ in
                if page.folder.isSpaceNameSearch { return try await session.openSpaceSearchLocation(for: selected, in: page) }
                return try await session.openClassicSearchLocation(for: selected, in: page)
            }) { [weak self] next, browser in
                    guard let self else { return }
                    prepared = next.page
                    preparedFolderSelection = next.file.map { (next.page.id, $0) }
                    browser.navigate(to: .webDAV(next.page.folder))
                }
        } else if selected.isFolder {
            read(matching: (page.id, selected.id), { [session] _ in try await session.openFolder(selected, from: page) }) { [weak self] next, browser in
                self?.prepared = next
                browser.navigate(to: .webDAV(next.folder))
            }
        } else if selected.canPreviewImage {
            guard let browser = currentBrowser, let parent = browser.viewIfLoaded?.window,
                  CloudRasterPresentation.canPresent(in: parent, from: browser) else { return }
            read(matching: (page.id, selected.id), message: "Preparing the \(root.provider.name) preview…",
                { [session] _ in try await session.readImage(selected, in: page) }) { [weak self, weak parent] snapshot, browser in
                    guard let self, let parent else { return }
                    rasters.present(snapshot, named: selected.name, provider: root.provider.name, in: parent, from: browser)
                }
        } else if canEditLocalCopy, currentBrowser?.settings.cloudTextOpenMode == .editable {
            editLocalCopy()
        } else {
            read(matching: (page.id, selected.id), message: "Opening a checked text snapshot…",
                { [session] _ in try await session.readText(selected, in: page) }) { [weak self] text, browser in
                    self?.showSnapshot(text, named: selected.name, from: browser)
                }
        }
    }

    private func read<Value>(matching selection: (page: UUID, item: UUID)? = nil, message: String? = nil,
                             trackingCopy: Bool = false, deliveringAfterStop: Bool = false, requiresActiveSelectionPane: Bool = true,
                             stopNotice: String? = nil,
                             _ readValue: @escaping @MainActor (@escaping @MainActor @Sendable () -> Bool) async throws -> Value,
                             showing deliver: @escaping @MainActor (Value, BrowserViewController) -> Void) {
        guard let browser = currentBrowser, isConnected else { return }
        let prior = request?.task, id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        prior?.cancel()
        activityRead?.task.cancel()
        failure = nil
        actionStatus = message
        downloadProgress = nil
        let task = Task { [weak self, weak browser] in
            let ownsVisit: @MainActor @Sendable () -> Bool = {
                guard let self, let browser, self.currentBrowser === browser, self.request?.id == id,
                      self.isConnected, browser.activeID == tab, browser.locationVisitID == visit else { return false }
                if let selection {
                    return (!requiresActiveSelectionPane || browser.isActiveCommandPane)
                        && self.page?.id == selection.page && self.selected?.id == selection.item
                }
                return true
            }
            let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && ownsVisit() }
            defer {
                if let self, request?.id == id {
                    request = nil
                    downloadProgress = nil
                    if let message, actionStatus == message { actionStatus = nil }
                    currentBrowser?.renderWebDAVStatus()
                }
            }
            await prior?.value
            guard current() else { return }
            do {
                let result = try await readValue(current)
                if current() || deliveringAfterStop && ownsVisit(), let self, let browser {
                    actionStatus = nil
                    deliver(result, browser)
                }
            } catch {
                guard current(), let self else { return }
                if error as? WebDAVFailure == .signInRequired {
                    ApplicationWebDAV.shared.disconnect(self, reason: "Your \(root.provider.name) sign-in has ended. Reconnect to return to this account.")
                    return
                }
                let status = (error as? WebDAVFailure)?.userMessage
                    ?? (error as? FileOperationFailure)?.userMessage
                    ?? (error as? BrowserLocalCopyOffer.Changed)?.message
                    ?? CloudRasterPresentation.failureMessage(error)
                    ?? WebDAVFailure.unavailable.userMessage
                if message == nil { failure = status }
                else { actionStatus = status }
                if error as? WebDAVFailure == .folderNeedsReview { hasFolderActivity = true }
                if error as? WebDAVFailure == .fileCopyNeedsReview { hasCopyActivity = true }
                if error as? WebDAVFailure == .renameNeedsReview { hasRenameActivity = true }
            }
        }
        request = (id, task, stopNotice ?? (trackingCopy ? Self.stopCopyNotice : Self.stopReadNotice))
        browser.renderWebDAVStatus()
    }

    func stop() {
        draftStopRevision = UUID()
        request?.task.cancel()
        actionStatus = request?.stopNotice ?? Self.stopReadNotice
        currentBrowser?.renderWebDAVStatus()
    }

    private func showSnapshot(_ value: TextDocumentValue, named name: String, from browser: BrowserViewController,
                              version: WebDAVVersion? = nil) {
        let title = version.map { _ in name + " — Saved Version" }
        let status = version.map { "Read-only saved version · " + $0.timestamp.formatted(date: .abbreviated, time: .shortened) }
            ?? "Read-only snapshot · \(root.provider.name)"
        let switchToEdit: (() -> Void)? = (version == nil && canEditLocalCopy) ? { [weak self] in self?.editLocalCopy() } : nil
        let document = NativeTextSnapshotController(contents: value, filename: name, title: title,
            location: .remoteSnapshot(server: root.provider.name, path: name, captured: .now),
            status: status, settings: browser.settings, onSwitchToEditMode: switchToEdit)
        snapshots[document.id] = document
        document.didClose = { [weak self] id in
            self?.snapshots.removeValue(forKey: id)
            self?.currentBrowser?.validateNavigationButtons()
        }
        document.show(visible: !browser.isControlledVerification)
    }

    @objc func openInNextcloud() {
        guard canOpenInNextcloud, let selected else { return }
        handoffWebDAVLink(for: selected, to: .browser)
    }

    @objc func copyNextcloudLink() {
        guard canOpenInNextcloud, let selected else { return }
        handoffWebDAVLink(for: selected, to: .clipboard)
    }

    @objc func openNextcloudFolderInBrowser() {
        guard canOpenFolderInNextcloud else { return }
        handoffWebDAVLink(for: nil, to: .browser)
    }

    @objc func openNextcloudTrashInBrowser() {
        guard canOpenNextcloudTrashInBrowser else { return }
        handoffWebDAVLink(for: nil, to: .browser)
    }

    @objc func showInNextcloudTrash() {
        guard canShowInNextcloudTrash, let selected else { return }
        handoffWebDAVLink(for: selected, to: .browser)
    }

    @objc func copyNextcloudFolderLink() {
        guard canOpenFolderInNextcloud else { return }
        handoffWebDAVLink(for: nil, to: .clipboard)
    }

    @objc func openSelectedPersonalSpaceLink() {
        guard canOpenSelectedPersonalSpaceLink, let selected else { return }
        handoffWebDAVLink(for: selected, to: .browser)
    }

    @objc func copySelectedPersonalSpaceLink() {
        guard canOpenSelectedPersonalSpaceLink, let selected else { return }
        handoffWebDAVLink(for: selected, to: .clipboard)
    }

    @objc func openCurrentPersonalSpaceLink() {
        guard canOpenCurrentPersonalSpaceLink else { return }
        handoffWebDAVLink(for: nil, to: .browser)
    }

    private func handoffWebDAVLink(for item: WebDAVItem?, to destination: LinkDestination) {
        guard let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canOpenBrowserLink(in: window) else { return }
        let board = destination == .clipboard ? browser.transferPasteboard : nil
        let version = board?.changeCount, intent = browser.clipboardState.revision
        let selection = listing.selectionRevision
        let provider = root.provider
        read(matching: item.map { (page.id, $0.id) }, message: "Checking the \(provider.name) link…", { [session] _ in
            if provider == .nextcloud {
                if page.canOpenNextcloudTrashInBrowser { return try await session.nextcloudTrashAddress(highlighting: item, in: page) }
                if let item { return try await session.nextcloudBrowserAddress(for: item, in: page) }
                return try await session.nextcloudFolderAddress(in: page)
            }
            return try await session.personalSpaceBrowserAddress(for: item, in: page)
        }) { [weak self, weak window] address, browser in
            guard let self, let window, self.page?.id == page.id, canOpenBrowserLink(in: window),
                  item == nil || listing.selectionRevision == selection else { return }
            if destination == .browser {
                openWebDAVLink(address, from: browser)
                return
            }
            guard let board, browser.transferPasteboard === board, board.changeCount == version,
                  browser.clipboardState.revision == intent else {
                actionStatus = "The clipboard changed while checking the \(provider.name) link. Copy the link again."
                return
            }
            guard case .text = browser.clipboardWriter(address.absoluteString, []) else {
                actionStatus = "Couldn’t copy the \(provider.name) link."
                return
            }
            browser.clipboardState.clear()
            actionStatus = "Copied the \(provider.name) link."
        }
    }

    private func openWebDAVLink(_ address: URL, from browser: BrowserViewController) {
        #if DEBUG
        if browser.isControlledVerification {
            browserLinkForVerification?(address)
            return
        }
        #endif
        if !NSWorkspace.shared.open(address) { actionStatus = "Traverse couldn’t open the \(root.provider.name) link in your browser." }
    }

    @objc func showNextcloudSharing() {
        guard canInspectNextcloudSharing, let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window, canPresentSharing(in: window) else { return }
        read(matching: (page.id, item.id), message: "Checking Nextcloud details…",
            { [session] _ in try await session.sharingDetails(for: item, in: page) }) { [weak self, weak window] details, _ in
                guard let self, let window, canPresentSharing(in: window) else { return }
                #if DEBUG
                if let observe = sharingDetailsForVerification, currentBrowser?.isControlledVerification == true {
                    observe(details)
                    return
                }
                #endif
                Self.makeSharingAlert(details, for: item.name).beginSheetModal(for: window)
            }
    }

    @objc func showNextcloudComments() { showNextcloudFileReport(.comments) }
    @objc func showNextcloudItemActivity() { showNextcloudFileReport(.itemActivity) }

    @objc func postNextcloudComment() {
        guard canPostNextcloudComment, let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window else { return }
        let selection = listing.selectionRevision
        read(matching: (page.id, item.id), message: "Adding a Nextcloud comment…", deliveringAfterStop: true,
            { [weak self, weak window, session] current -> NextcloudComments.PostOutcome? in
                guard let self, let window, current(), listing.selectionRevision == selection,
                      canPresentNextcloudFileReport(.comments, in: window) else { return nil }
                let prompt = NativeTextInputSheet(title: "Add Nextcloud Comment", confirmTitle: "Post Comment",
                    message: "Post to “\(item.name)”. Nextcloud may mark the thread read and notify people with access.",
                    initial: "", fieldLabel: "Comment") {
                        NextcloudComments.acceptsPost($0) ? nil : "Enter one line of text, up to \(NextcloudComments.maximumMessageBytes) UTF-8 bytes."
                    }
                guard let message = await prompt.choose(in: window) else { return nil }
                if prompt.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                let result = try await session.postNextcloudComment(message, on: item, in: page) { [weak window] in
                    guard let window else { return false }
                    return current() && self.listing.selectionRevision == selection && self.currentBrowser?.isReadOnlyFileSession == false
                        && self.canPresentNextcloudFileReport(.comments, in: window)
                }
                if result == .unconfirmed && self.page?.id == page.id { unconfirmedCommentPosts.insert(item.id) }
                return result
            }) { [weak self] result, _ in
                switch result {
                case .confirmed?: self?.actionStatus = "Posted the comment in Nextcloud."
                case .unconfirmed?: self?.actionStatus = "Comment unconfirmed. Check Comments before posting again."
                case nil: break
                }
            }
    }

    private func showNextcloudFileReport(_ kind: NextcloudReportKind) {
        guard canReadNextcloudFileReport(kind), let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window else { return }
        let selection = listing.selectionRevision
        if kind == .itemActivity { itemActivitySummary = nil }
        let message = kind == .comments ? "Checking Nextcloud comments…" : "Checking Nextcloud file activity…"
        read(matching: (page.id, item.id), message: message,
            { [weak self, weak window, session] current in
                let confirming: @MainActor @Sendable () -> Bool = {
                    guard let self, let window else { return false }
                    return current() && self.listing.selectionRevision == selection && self.canPresentNextcloudFileReport(kind, in: window)
                }
                switch kind {
                case .comments: return NextcloudFileReport.comments(try await session.nextcloudComments(for: item, in: page, confirming: confirming))
                case .itemActivity: return .itemActivity(try await session.nextcloudItemActivity(for: item, in: page, confirming: confirming))
                }
            }) {
                [weak self, weak window] report, _ in
                guard let self, let window, listing.selectionRevision == selection,
                      canPresentNextcloudFileReport(kind, in: window) else { return }
                if case .itemActivity(let activity) = report {
                    itemActivitySummary = (selection, activity.events.count, activity.isPartial)
                }
                let alert = Self.nextcloudFileReportAlert(for: item.name, report: report)
                let awaitingReview = kind == .comments && unconfirmedCommentPosts.contains(item.id)
                if awaitingReview {
                    alert.informativeText += " Check whether your comment appears here before posting again."
                }
                #if DEBUG
                let observe = kind == .comments ? commentsAlertForVerification : itemActivityAlertForVerification
                if currentBrowser?.isControlledVerification == true, let observe {
                    observe(alert)
                    return
                }
                #endif
                alert.beginSheetModal(for: window) { [weak self] response in
                    guard let self else { return }
                    if awaitingReview, response == .alertFirstButtonReturn, self.page?.id == page.id,
                       listing.selectionRevision == selection {
                        unconfirmedCommentPosts.remove(item.id)
                    }
                    currentBrowser?.renderWebDAVStatus()
                }
            }
    }

    private func canPresentNextcloudFileReport(_ kind: NextcloudReportKind, in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
              window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification {
            return (kind == .comments ? commentsAlertForVerification : itemActivityAlertForVerification) != nil
        }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private static func nextcloudFileReportAlert(for name: String, report: NextcloudFileReport) -> NSAlert {
        let alert = NSAlert()
        alert.addButton(withTitle: "Done")
        let lines: [String], accessibility: String
        switch report {
        case .comments(let comments):
            alert.messageText = "Nextcloud Comments"
            accessibility = "Reported Nextcloud comments"
            alert.informativeText = if comments.comments.isEmpty { "Nextcloud reported no comments on “\(name)”." }
                else if comments.hasMore { "Showing \(comments.comments.count) comments on “\(name)”. More are available in Nextcloud." }
                else { "Comments on “\(name)”" }
            lines = comments.comments.map { comment in
                var metadata = [comment.author ?? "Unknown author"]
                if let date = comment.date { metadata.append(date.formatted(date: .abbreviated, time: .shortened)) }
                if comment.isReply { metadata.append("Reply") }
                if comment.unread == true { metadata.append("Unread") }
                return metadata.joined(separator: " · ") + "\n" + comment.message
            }
        case .itemActivity(let activity):
            alert.messageText = "Nextcloud File Activity"
            accessibility = "Reported Nextcloud file events"
            alert.informativeText = if activity.events.isEmpty && !activity.isPartial { "Nextcloud reported no recent events for “\(name)”." }
                else { "Recent events reported for “\(name)”. Nextcloud may have older events." }
            if activity.isPartial { alert.informativeText += " Some events could not be shown." }
            lines = activity.events.map { event in
                guard let date = event.date else { return event.subject }
                return date.formatted(date: .abbreviated, time: .shortened) + "\n" + event.subject
            }
        }
        guard !lines.isEmpty else { return alert }
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: InterfaceMetrics.points(400), height: InterfaceMetrics.points(210))
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isRichText = false
            text.importsGraphics = false
            text.isAutomaticLinkDetectionEnabled = false
            text.font = .systemFont(ofSize: InterfaceMetrics.points(13))
            text.textContainerInset = .init(width: 6, height: 6)
            text.string = lines.joined(separator: "\n\n")
            text.setAccessibilityLabel(accessibility)
        }
        alert.accessoryView = scroll
        return alert
    }

    @objc func copyExistingPublicLink() {
        guard canCopyExistingPublicLink, let item = selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        let providerName = root.provider.name
        let board = browser.transferPasteboard, changeCount = board.changeCount, clipboardRevision = browser.clipboardState.revision
        let selection = listing.selectionRevision
        read(matching: (page.id, item.id), message: "Checking \(providerName) public links…",
            { [weak self, weak window, weak browser, session] current -> PublicLinkReview? in
                let report = try await session.classicPublicLinkChoices(for: item, in: page)
                guard let self, let browser, let window, current(), listing.selectionRevision == selection,
                      canPresentCopy(in: window) else { throw WebDAVFailure.changed }
                guard !report.entries.isEmpty else { return .noLinks }
                let rows = report.entries.enumerated().map { index, entry in
                    NativeChoiceSheet<UUID>.Row(title: entry.name ?? "Public Link \(index + 1)",
                        detail: entry.expiration.map { "Expires \($0) · reported by \(providerName)" } ?? "No expiry reported",
                        value: entry.id)
                }
                let note = report.hasMore ? "Showing the first eight view-only links." : "\(providerName) may require a password to open a link."
                let sheet = NativeChoiceSheet(title: "\(providerName) Public Links", heading: item.name,
                    confirm: "Copy Link", rows: rows, note: note)
                guard let choice = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification)
                else { return nil }
                if current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                guard current(), listing.selectionRevision == selection, canPresentCopy(in: window) else { throw WebDAVFailure.changed }
                return .address(try await session.classicPublicLink(choice, from: report, for: item, in: page))
            }) { [weak self, weak window] result, browser in
                guard let self, let window, let result, listing.selectionRevision == selection, canPresentCopy(in: window) else { return }
                switch result {
                case .noLinks:
                    actionStatus = "\(providerName) didn’t report a view-only public link for this file."
                case .address(let address):
                    guard browser.transferPasteboard === board, board.changeCount == changeCount,
                          browser.clipboardState.revision == clipboardRevision else {
                        actionStatus = "The clipboard changed. Choose the public link again to copy it."
                        return
                    }
                    guard case .text = browser.clipboardWriter(address.absoluteString, []) else {
                        actionStatus = "Couldn’t copy the public link."
                        return
                    }
                    browser.clipboardState.clear()
                    actionStatus = "Copied the public link."
                }
            }
    }

    private enum PublicLinkReview { case noLinks, address(URL) }

    @objc func showOpenCloudSharing() {
        guard canInspectOpenCloudSharing, let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window, canPresentSharing(in: window) else { return }
        read(matching: (page.id, item.id), message: "Checking OpenCloud sharing…",
            { [session] _ in try await session.openCloudSharingDetails(for: item, in: page) }) { [weak self, weak window] report, _ in
                guard let self, let window, canPresentSharing(in: window) else { return }
                let alert = Self.makeOpenCloudSharingAlert(report)
                #if DEBUG
                if let observe = openCloudSharingAlertForVerification, currentBrowser?.isControlledVerification == true {
                    observe(alert)
                    return
                }
                #endif
                alert.beginSheetModal(for: window)
            }
    }

    private static func makeOpenCloudSharingAlert(_ report: OpenCloudReportedSharing) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "OpenCloud Sharing Details"
        alert.informativeText = "These counts reflect what the server reports for each location. Inherited or unreported access can also apply."
        let rows: [[NSView]] = report.locations.map { location in
            let name = label(location.name)
            name.lineBreakMode = .byTruncatingMiddle
            name.toolTip = location.name
            let description = location.grants.map { grants in
                var parts = ["\(grants.total.formatted()) \(grants.total == 1 ? "grant" : "grants") reported"]
                if grants.links > 0 { parts.append("\(grants.links.formatted()) \(grants.links == 1 ? "link" : "links")") }
                if grants.usersAndGroups > 0 { parts.append("\(grants.usersAndGroups.formatted()) user or group") }
                if grants.other > 0 { parts.append("\(grants.other.formatted()) other") }
                return parts.joined(separator: " · ")
            } ?? "Unavailable"
            return [name, label(description, color: .secondaryLabelColor)]
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 7
        grid.columnSpacing = 16
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 0).width = 230
        grid.column(at: 1).xPlacement = .leading
        grid.setFrameSize(grid.fittingSize)
        alert.accessoryView = grid
        alert.addButton(withTitle: "Done")
        return alert
    }

    private func canPresentSharing(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification {
            return root.provider == .openCloud ? openCloudSharingAlertForVerification != nil : sharingDetailsForVerification != nil
        }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    static func makeSharingAlert(_ details: NextcloudSharingDetails, for name: String) -> NSAlert {
        let valueWidth: CGFloat = 234
        var rows: [[NSView]] = []
        func show(_ label: String, _ value: String) {
            let text = NSTextField(wrappingLabelWithString: value)
            text.maximumNumberOfLines = 4
            text.setAccessibilityLabel(label)
            text.preferredMaxLayoutWidth = valueWidth
            text.toolTip = value
            rows.append([NSTextField(labelWithString: label), text])
        }
        if let owner = details.owner { show("Reported owner", owner) }
        if let location = details.location {
            let label = switch location {
            case .account: "Account files"
            case .received: "Shared with this account"
            case .group: "Group folder"
            case .external: "External storage"
            case .externalSession: "External session storage"
            }
            show("Location", label)
        }
        if let kinds = details.kinds {
            let labels: [String] = kinds.map { kind in
                switch kind {
                case .person: "People"
                case .group: "Groups"
                case .link: "Public links"
                case .email: "Email"
                case .federated: "Federated users"
                case .circle: "Circles"
                case .guest: "Guests"
                case .remoteGroup: "Federated groups"
                case .talk: "Talk conversations"
                case .deck: "Deck"
                case .scienceMesh: "Science Mesh"
                case .other: "Other"
                }
            }
            show("Sharing types", labels.isEmpty ? "None reported for this item" : labels.joined(separator: ", "))
        } else { show("Sharing types", "Unavailable") }
        switch details.accountShares {
        case .reported(let total, let links, let expiring):
            show("Shares from this account", total.formatted())
            if links > 0 {
                let expiry = expiring.map { "\($0.formatted()) with an expiry" } ?? "expiry information unavailable"
                show("Public links from this account", "\(links.formatted()) · \(expiry)")
            }
        case .unavailable: show("Shares from this account", "Couldn’t check")
        case nil: break
        }
        if let permissions = details.sharePermissions {
            typealias Permission = NextcloudSharingDetails.SharePermissions
            let labels: [(Permission, String)] = [(.read, "Read"), (.update, "Update"), (.create, "Create"),
                (.delete, "Delete"), (.share, "Share")]
            let enabled = labels.compactMap { permissions.contains($0.0) ? $0.1 : nil }
            show("Share permissions", enabled.isEmpty ? "None" : enabled.joined(separator: ", "))
        }
        if let tags = details.systemTags { show("System tags", tags.isEmpty ? "None visible" : tags.joined(separator: " · ")) }
        else { show("System tags", "Unavailable") }
        switch details.fileLock {
        case .unlocked: show("Lock status", "Unlocked")
        case .locked(let kind, let owner, let created, let expiration):
            let status = switch kind {
            case .person: "Locked by a user"
            case .app: "Locked by an app"
            case .webDAV: "Locked through WebDAV"
            case nil: "Locked"
            }
            show("Lock status", owner.map { status + " · " + $0 } ?? status)
            if let created { show("Locked at", created.formatted(date: .abbreviated, time: .shortened)) }
            switch expiration {
            case .at(let date): show("Reported expiration", date.formatted(date: .abbreviated, time: .shortened))
            case .noExpiry: show("Reported expiration", "Does not expire")
            case nil: show("Reported expiration", "Unavailable")
            }
        case nil: show("Lock status", "Unavailable")
        }
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.column(at: 1).width = valueWidth
        grid.columnSpacing = 12
        grid.rowSpacing = 6
        grid.setFrameSize(grid.fittingSize)
        let sheet = NSAlert()
        sheet.messageText = "Nextcloud Details"
        sheet.informativeText = name
        sheet.accessoryView = grid
        sheet.addButton(withTitle: "Done")
        return sheet
    }

    private func canOpenBrowserLink(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return browserLinkForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func showVersions() {
        guard canBrowseWebDAVVersions, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentVersions(in: window) else { return }
        let provider = root.provider.name
        let roots = browser.chosenCloudRoots
        let selection = listing.selectionRevision
        versionCount = nil
        read(matching: (page.id, selected.id), message: "Checking \(provider) version history…", deliveringAfterStop: true,
            { [weak self, weak window, weak browser, session] current -> VersionResult? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let window, let browser, current(), listing.selectionRevision == selection,
                      canPresentVersions(in: window) else { throw WebDAVFailure.changed }
                versionCount = .init(page: page.id, selection: selection, count: report.versions.count,
                    isIncomplete: report.isIncomplete)
                browser.renderWebDAVStatus()
                guard !report.versions.isEmpty else { return .empty(partial: report.isIncomplete) }
                let canDownload = browser.recoverableFileOperations != nil && !browser.isReadOnlyFileSession
                let canDraft = canDownload && LocalTextEditorFeature.ordinaryEnabled && page.canDraftEarlierVersion(of: selected)
                let staging = transferStagingDirectory
                guard let choice = await chooseVersion(in: report, window: window, canDownload: canDownload, canDraft: canDraft,
                    stagingAvailable: staging != nil, current: current)
                else { return nil }
                guard current(), canPresentVersions(in: window) else { throw WebDAVFailure.changed }
                switch choice {
                case .open(let version):
                    guard snapshots.count < 8 else { return nil }
                    return .snapshot(version, try await session.readTextVersion(id: version.id, from: report, in: page))
                case .draft(let version):
                    guard canDraft, !browser.isReadOnlyFileSession else { throw WebDAVFailure.fileCopyUnavailable }
                    let draft = try await session.readVersionForLocalDraft(id: version.id, from: report, in: page)
                    guard current(), canPresentVersions(in: window) else { throw WebDAVFailure.changed }
                    let binding = connectedDraft(for: selected, in: page.folder, original: draft.original, allowsOriginalSave: false)
                    let notice = try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents,
                        suggestedName: CloudDownloadPresentation.earlierVersionName(for: selected.name), from: browser, in: window, connectedDraft: binding,
                        copyMessage: "Save a new local draft of this earlier \(provider) version.", whileCurrent: current)
                    return notice.map(VersionResult.draft)
                case .compare(let version):
                    return .comparison(version, try await session.compareTextVersion(id: version.id, from: report, in: page))
                case .download(let version):
                    guard canDownload, !browser.isReadOnlyFileSession else { throw WebDAVFailure.changed }
                    let name = CloudDownloadPresentation.earlierVersionName(for: selected.name)
                    let choose: (() -> URL?)?
                    #if DEBUG
                    choose = chooseVersionDestinationForVerification
                    #else
                    choose = nil
                    #endif
                    actionStatus = "Downloading the earlier version…"
                    browser.renderWebDAVStatus()
                    let result = try await CloudDownloadPresentation.chooseAndPublish(named: name, provider: provider,
                        from: browser, in: window, initialCloudRoots: roots, current: current, chooseForVerification: choose) {
                        destination, operations, currentRoots, access in
                        try await session.prepareVersionDownload(id: version.id, from: report, in: page,
                            to: destination, using: operations, chosenCloudRoots: currentRoots, retaining: access, stagingIn: staging,
                            receivedBytes: { @MainActor [weak self] received, total in
                                guard current() else { return }
                                self?.showDownloadProgress(received, total: total, message: "Checking the earlier version")
                            }, confirming: current)
                    }
                    return result.map(VersionResult.download)
                }
            }) { [weak self, weak window] result, browser in
                guard let self else { return }
                if case .download(let settled) = result {
                    actionStatus = CloudVersionPresentation.downloadStatus(for: settled)
                    return
                }
                guard !Task.isCancelled, let window, canPresentVersions(in: window), let result else { return }
                switch result {
                case .empty(let partial):
                    actionStatus = partial ? "The server returned no supported version rows." : "The server returned no earlier versions."
                case .snapshot(let version, let text):
                    showSnapshot(text, named: selected.name, from: browser, version: version)
                    actionStatus = "Opened a read-only \(root.provider.name) version."
                case .draft(let notice): actionStatus = notice
                case .comparison(let version, let pair):
                    showVersionComparison(pair, name: selected.name, version: version, in: window, from: browser)
                case .download: break
                }
            }
    }

    @objc func copyEarlierVersionOnServer() {
        guard canCopyEarlierVersionOnServer, let selected, let page, let history = fileCopyHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        let provider = root.provider.name, title = copyEarlierVersionTitle
        read(matching: (page.id, selected.id), message: "Checking \(provider) version history…", trackingCopy: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (WebDAVFileCopyOutcome?, WebDAVFolderPage?, String)? in
            let versions = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            guard !versions.isIncomplete else { return (nil, nil, "The server returned an incomplete version history.") }
            let rows = versions.versions.filter(\.canCopyOnServer).map { version in
                let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
                let detail = [version.label == nil ? nil : date, version.byteCount.map(FileSizeText.string)]
                    .compactMap { $0 }.joined(separator: " · ")
                return NativeChoiceSheet<WebDAVVersion>.Row(title: version.label ?? date, detail: detail, value: version)
            }
            guard !rows.isEmpty else { return (nil, nil, "There are no eligible earlier versions up to 4 MiB.") }
            let sheet = NativeChoiceSheet(title: title, heading: selected.name, confirm: "Choose Version", rows: rows)
            let version: WebDAVVersion?
            #if DEBUG
            if browser.isControlledVerification, let choose = versionCopyChoiceForVerification,
               let view = sheet.contentForVerification {
                version = choose(versions, view).flatMap { id in rows.first { $0.value.id == id }?.value }
            } else { version = await sheet.choose(in: window) }
            #else
            version = await sheet.choose(in: window)
            #endif
            guard let version else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            let proposed = CloudDownloadPresentation.earlierVersionName(for: selected.name)
            let initial = WebDAVSession.acceptsUnusedSiblingName(proposed, differingFrom: selected.name) ? proposed : "Earlier Version"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Save the earlier contents as a new file in this \(provider) folder.",
                    initial: initial, fieldLabel: "New filename") {
                        WebDAVSession.acceptsUnusedSiblingName($0, differingFrom: selected.name) ? nil : "Enter an unused filename."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && !browser.isReadOnlyFileSession && canPresentCopy(in: window)
            }
            guard admit() else { throw WebDAVFailure.changed }
            actionStatus = "Checking and copying the earlier version…"
            downloadProgress = .init(completed: 0, total: 1)
            browser.renderWebDAVStatus()
            let outcome = try await session.copyEarlierVersionOnServer(id: version.id, from: versions, named: name, in: page,
                history: history, confirming: admit)
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && current() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed, message) = result else { return }
            if let refreshed { apply(refreshed, selecting: refreshed.survivingSelection([selected.id], from: page)) }
            switch outcome {
            case nil: actionStatus = message
            case .created: actionStatus = "Created “\(message)” from the earlier version." + (refreshed == nil ? " Refresh to see it." : "")
            case .createdWithLocalRecord:
                hasCopyActivity = true
                actionStatus = "Created “\(message)”. A record remains in Copy Activity."
            case .needsReview, .stoppedWithLocalRecord:
                hasCopyActivity = true
                actionStatus = "Check Copy Activity before using this name again."
            }
        }
    }

    @objc func restoreEarlierNextcloudVersion() {
        guard canRestoreEarlierNextcloudVersion, let selected, let page, let history = originalSaveHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let revision = listing.selectionRevision
        read(matching: (page.id, selected.id), message: "Checking Nextcloud version history…", deliveringAfterStop: true,
             stopNotice: Self.stopOriginalWriteNotice, { [weak self, weak browser, weak window, session] current
                -> (WebDAVOriginalSaveOutcome?, WebDAVFolderPage?)? in
            let report = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && self.listing.selectionRevision == revision && !browser.isReadOnlyFileSession && self.canPresentCopy(in: window)
            }
            guard admit() else { throw WebDAVFailure.changed }
            let rows = report.versions.filter { report.canRestoreText($0) }.map { version in
                let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
                let detail = [version.label == nil ? nil : date, version.byteCount.map(FileSizeText.string)]
                    .compactMap { $0 }.joined(separator: " · ")
                return NativeChoiceSheet<WebDAVVersion>.Row(title: version.label ?? date, detail: detail, value: version)
            }
            guard !rows.isEmpty else { return (nil, nil) }
            let note = "Make these earlier contents current in “\(page.folder.name)”. Traverse checks the original and requests a short server lock. Nextcloud manages which earlier versions remain available."
            let sheet = NativeChoiceSheet(title: "Restore Earlier Nextcloud Version", heading: selected.name,
                confirm: "Restore Version", rows: rows, note: note)
            let version: WebDAVVersion?
            #if DEBUG
            if browser.isControlledVerification, let choose = versionRestoreChoiceForVerification, let view = sheet.contentForVerification {
                version = choose(report, view).flatMap { id in rows.first { $0.value.id == id }?.value }
            } else { version = await sheet.choose(in: window) }
            #else
            version = await sheet.choose(in: window)
            #endif
            guard let version else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard admit() else { throw WebDAVFailure.changed }
            actionStatus = "Checking and restoring the earlier Nextcloud version…"
            browser.renderWebDAVStatus()
            let outcome = try await session.restoreEarlierNextcloudText(id: version.id, from: report, in: page, history: history, confirming: admit)
            let saved = outcome == .saved || outcome == .savedWithLocalRecord
            return (outcome, saved && current() ? try? await session.list(page.folder) : nil)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed) = result else { return }
            if let refreshed { apply(refreshed, selecting: refreshed.survivingSelection([selected.id], from: page)) }
            switch outcome {
            case nil: actionStatus = "No eligible earlier text versions are available in this history."
            case .noChanges: actionStatus = "The selected earlier version already matches the original."
            case .saved: actionStatus = "Restored the earlier Nextcloud contents." + (refreshed == nil ? " Refresh to update the listing." : "")
            case .savedWithLocalRecord:
                hasOriginalSaveActivity = true
                actionStatus = "Restored the earlier contents. A record remains in Original Save Activity."
            case .needsReview:
                hasOriginalSaveActivity = true
                actionStatus = "Check Original Save Activity before trying this restore again."
            }
        }
    }

    private func canPresentVersions(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification && versionChoiceForVerification != nil { return true }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func labelEarlierVersion() {
        guard canLabelEarlierVersion, let page, let selected, let records = versionLabelHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentVersionLabels(in: window) else { return }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self, weak browser] in
            self?.page?.id == page.id && self?.selected?.id == selected.id && browser?.isReadOnlyFileSession == false
        }
        read(matching: (page.id, selected.id), message: "Checking earlier Nextcloud versions…", deliveringAfterStop: true,
             { [weak self, weak window, weak browser, session] current -> NextcloudVersionLabelOutcome? in
            guard let self, let window, let browser else { return nil }
            let available = try await session.versionHistory(for: selected, in: page)
            let versions = available.versions.filter(available.canLabel)
            guard current(), selection(), canPresentVersionLabels(in: window) else { return nil }
            guard !versions.isEmpty else { throw WebDAVFailure.versionLabelUnavailable }
            let rows = versions.map { version in
                let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
                return NativeChoiceSheet<WebDAVVersion>.Row(title: version.label ?? date,
                    detail: [version.label == nil ? nil : date, version.byteCount.map(FileSizeText.string)].compactMap { $0 }.joined(separator: " · "),
                    value: version)
            }
            let picker = NativeChoiceSheet(title: "Label Earlier Nextcloud Version", heading: selected.name,
                confirm: "Continue", rows: rows)
            let version: WebDAVVersion?
            #if DEBUG
            if let chooser = versionLabelChoiceForVerification, browser.isControlledVerification, let view = picker.contentForVerification {
                version = chooser(versions, view).flatMap { id in versions.first { $0.id == id } }
            } else { version = await picker.choose(in: window) }
            #else
            version = await picker.choose(in: window)
            #endif
            if picker.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard let version, current(), selection(), canPresentVersionLabels(in: window) else { return nil }
            let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
            let valid: (String) -> Bool = { label in
                NextcloudVersionLabelHistory.acceptsLabel(label)
                    && version.label?.utf8.elementsEqual(label.utf8) != true
            }
            let prompt = NativeTextInputSheet(title: "Set Version Label", confirmTitle: "Save Label",
                message: "Label the earlier version from \(date). Nextcloud may keep labelled versions beyond its usual expiry.",
                initial: version.label ?? "", fieldLabel: "Version label") {
                valid($0) ? nil : "Enter a different label up to 96 UTF-8 bytes."
            }
            let label: String?
            #if DEBUG
            if browser.isControlledVerification, let promptForVerification = browser.operationNamePrompt {
                label = await promptForVerification("Set Version Label", version.label ?? "")
            } else { label = await prompt.choose(in: window) }
            #else
            label = await prompt.choose(in: window)
            #endif
            guard let label, valid(label), current(), selection(), canPresentVersionLabels(in: window) else { return nil }
            return try await session.labelNextcloudVersion(id: version.id, from: available, in: page, as: label, recording: records,
                confirming: { current() && selection() && self.canPresentVersionLabels(in: window) })
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            actionStatus = switch result {
            case .verified: "Saved the label on the earlier Nextcloud version."
            case .verifiedWithLocalRecord: "Saved the label. A local record remains in Version Label Activity."
            case .changed: "Nextcloud refused the changed version. Check Version History before trying again."
            case .needsReview: "The label could not be confirmed. Check Version Label Activity before trying again."
            case .notSubmittedWithLocalRecord: "The version label was not submitted. Check its local record in Version Label Activity."
            }
        }
    }

    @objc func reviewVersionLabels() {
        guard canReviewVersionLabels, let page, let history = versionLabelHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentVersionLabels(in: window) else { return }
        read(message: "Opening Version Label Activity…", { [weak self, weak window, session] current -> String? in
            let records = try await session.pendingNextcloudVersionLabels(in: page, history: history)
            guard let self, let window, current(), canPresentVersionLabels(in: window) else { throw WebDAVFailure.changed }
            if records.isEmpty { return "There are no local version label records here." }
            guard let choice = await CloudActivitySheet.choose(title: "Nextcloud Version Label Activity", names: records.map(\.displayName),
                message: "Check the recorded Nextcloud version or clear its local activity record.", checkTitle: "Check Version Label", in: window)
            else { return nil }
            guard current(), canPresentVersionLabels(in: window), records.indices.contains(choice.index) else { throw WebDAVFailure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                try await session.clearNextcloudVersionLabel(record, in: page, history: history)
                return "Local version label record cleared."
            }
            return switch try await session.checkNextcloudVersionLabel(record, in: page, history: history) {
            case .matchingLabel: "Nextcloud reports the requested label on the recorded version."
            case .differentLabel: "Nextcloud reports a different label on the recorded version."
            case .originalUnavailable: "Nextcloud could no longer confirm the original file and version."
            case .openOriginalFolder: "Open the original Nextcloud folder and check this record there."
            }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    private func canPresentVersionLabels(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return versionLabelHistoryForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private func chooseVersion(in history: WebDAVVersionHistory, window: NSWindow, canDownload: Bool, canDraft: Bool, stagingAvailable: Bool,
                               current: @escaping @MainActor () -> Bool) async -> VersionChoice? {
        let isText = EditorOpeningSupport.key(forFilename: history.fileName).map(EditorOpeningSupport.extensions.contains) == true
        let hasText = isText && history.versions.contains(where: \.canReadText)
        let offersDraft = canDraft && hasText && history.canCompare
        let permitsDownload: (WebDAVVersion) -> Bool = { canDownload && history.canDownload($0, stagingAvailable: stagingAvailable) }
        let hasDownload = history.versions.contains(where: permitsDownload)
        let rows = history.versions.map { version in
            let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
            let open = version.canReadText && isText, download = permitsDownload(version)
            let detail = [version.label == nil ? nil : date, version.byteCount.map(FileSizeText.string),
                open ? nil : download ? "Download only" : "Unavailable"].compactMap { $0 }.joined(separator: " · ")
            return NativeChoiceSheet<VersionChoice>.Row(title: version.label ?? date, detail: detail,
                value: .open(version), isEnabled: open || download)
        }
        typealias Button = NativeChoiceSheet<VersionChoice>.Button
        let open = Button(title: "Open Version", isEnabled: snapshots.count < 8,
            admits: { isText && $0.version.canReadText }) { choice, draft in
                offersDraft && draft ? .draft(choice.version) : choice
            }
        let compare: Button? = hasText && history.canCompare
            ? .init(title: "Compare to Current", identifier: "webdav-compare-current-version", admits: { $0.version.canReadText }) {
                choice, _ in .compare(choice.version)
            } : nil
        let download: Button? = hasDownload
            ? .init(title: "Download Version…", identifier: "webdav-download-version", admits: { permitsDownload($0.version) }) {
                choice, _ in .download(choice.version)
            } : nil
        let sheet = NativeChoiceSheet(title: "\(root.provider.name) Version History", heading: history.fileName, rows: rows,
            primary: hasText ? open : download ?? open, alternate: compare, additional: hasText ? download : nil,
            option: offersDraft ? .init(title: "Open as an editable local draft",
                help: "Applies to Open Version. Save the earlier text to a new local draft.", initial: false) : nil,
            note: history.isIncomplete ? "Some versions could not be shown." : nil,
            size: .init(width: hasText && hasDownload ? 660 : 560, height: 320))
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let versionChoiceForVerification {
            guard let root = sheet.contentForVerification, let offered = versionChoiceForVerification(history, root),
                  let row = rows.first(where: { $0.value.version.id == offered.id && $0.isEnabled }) else { return nil }
            switch offered.action {
            case .open: return open.canChoose(row.value) ? row.value : nil
            case .draft: return offersDraft && open.canChoose(row.value) ? open.resolve(row.value, true) : nil
            case .compare: return compare?.canChoose(row.value) == true ? .compare(row.value.version) : nil
            case .download: return download?.canChoose(row.value) == true ? .download(row.value.version) : nil
            }
        }
        #endif
        let choice = await sheet.choose(in: window)
        if choice != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return choice
    }

    private func showVersionComparison(_ pair: WebDAVVersionComparison, name: String, version: WebDAVVersion,
                                       in window: NSWindow, from browser: BrowserViewController) {
        let settings = browser.settings
        let language = settings.editorPreferences.language(forFilename: name)
        let capture = EditorComparisonCapture(
            left: .init(text: pair.saved.text, format: pair.saved.format, language: language),
            right: .init(text: pair.current.text, format: pair.current.format, language: language))
        let before = version.label ?? version.timestamp.formatted(date: .abbreviated, time: .shortened)
        let provider = root.provider.name
        let labels = EditorComparisonWindow.Labels(title: "\(provider) Version Comparison", source: name,
            left: "Saved Version · " + before, right: "Current on \(provider)",
            detail: "Read-only snapshots. Open Version History again to check for changes.", refresh: nil)
        let view = versionComparison ?? EditorComparisonWindow(relativeTo: window, settings: settings,
            pointSize: CGFloat(settings.editorPreferences.basePointSize) * settings.interfaceSize.scale, labels: labels) {
                throw EditorComparisonLoadFailure.unavailable("Open Version History again from \(provider).")
            }
        versionComparison = view
        view.didClose = { [weak self, weak view] in
            if self?.versionComparison === view { self?.versionComparison = nil }
        }
        let opened = view.present(capture, labels: labels, visible: !browser.isControlledVerification)
        actionStatus = opened ? "Opened the saved and current \(provider) versions." : "The comparison is busy."
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let browser = currentBrowser, let page, let selected,
              let window = browser.viewIfLoaded?.window else { return }
        let provider = root.provider.name
        read(matching: (page.id, selected.id), message: "Reading the selected \(provider) file…",
            { [weak self, weak browser, weak window, session] current in
                let snapshot = try await session.readTextForEditing(selected, in: page)
                guard current(), let self, let browser, let window, browser.viewIfLoaded?.window === window else { throw WebDAVFailure.changed }
                let draft = connectedDraft(for: selected, in: page.folder, original: snapshot.draft)
                return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: snapshot.contents, suggestedName: selected.name,
                    from: browser, in: window, connectedDraft: draft,
                    copyMessage: "Save a local draft of this \(provider) file to edit in Traverse.", whileCurrent: current)
            }) { [weak self] message, _ in self?.actionStatus = message }
    }

    func connectedDraft(for item: WebDAVItem, in folder: WebDAVFolderLocation,
                        original exact: WebDAVEditorDraft? = nil, allowsOriginalSave: Bool = true) -> EditorConnectedDraft? {
        guard folder.isFiles else { return nil }
        let provider = root.provider.name
        let unavailable = "Open the original folder in the connected \(provider) tab and refresh it."
        var revision = exact
        var rememberedConfirmation: DraftSaveVisit?
        var confirmationRevision = UUID()
        let original = EditorDraftOriginal(reference: .connectedOriginal(UUID()), name: item.name, unavailable: unavailable,
            isAvailable: { [weak self] in self?.draftOriginalReader(item, in: folder, original: revision) != nil },
            read: { [weak self] in
                guard let read = self?.draftOriginalReader(item, in: folder, original: revision) else {
                    throw EditorComparisonLoadFailure.unavailable(unavailable)
                }
                return try await read()
            })
        let publication: EditorConnectedDraft.Publication?
        let publicationProvider: EditorConnectedDraftProvider? = switch root.provider {
        case .nextcloud: .nextcloud
        case .ownCloudServer where page?.allowsOwnCloudUploads == true: .ownCloudServer
        case .standard where page?.canCreateStandardRootFile == true: .webDAV
        default: nil
        }
        if let publicationProvider, exact != nil, fileCopyHistory != nil {
            publication = .init(provider: publicationProvider, folderName: folder.name,
                isAvailable: { [weak self] in revision.map { self?.canPublishDraft($0) == true } == true },
                publish: { [weak self] contents, window, suffix, current in
                    guard let self, let revision else { throw WebDAVFailure.changed }
                    return try await publishDraft(contents, of: revision, in: window, suggestedExtension: suffix, whileCurrent: current)
                })
        } else { publication = nil }
        let originalSave: EditorConnectedDraft.OriginalSave? = if allowsOriginalSave, exact != nil, originalSaveHistory != nil {
            .init(isAvailable: { [weak self] in revision.map { self?.canSaveDraftOriginal($0) == true } == true },
                save: { [weak self] contents, window, current in
                    let remembered = rememberedConfirmation
                    rememberedConfirmation = nil
                    let attempt = UUID()
                    confirmationRevision = attempt
                    guard let self, let captured = revision, let visit = draftSaveVisit(in: window) else { throw WebDAVFailure.changed }
                    let result = try await saveDraftOriginal(contents, of: captured, in: window, skippingConfirmation: remembered == visit,
                                                             whileCurrent: current)
                    guard let result else { return nil }
                    if let rebound = result.rebound { revision = rebound }
                    if result.rememberConfirmation, confirmationRevision == attempt, current(), draftSaveVisit(in: window) == visit,
                       let revision, canSaveDraftOriginal(revision) {
                        rememberedConfirmation = visit
                    }
                    return result.message
                }, resetConfirmation: {
                    rememberedConfirmation = nil
                    confirmationRevision = UUID()
                })
        } else { nil }
        return .init(providerName: provider, original: original, publication: publication, originalSave: originalSave)
    }

    private func draftOriginalReader(_ original: WebDAVItem, in folder: WebDAVFolderLocation, original exact: WebDAVEditorDraft?)
        -> (@MainActor () async throws -> TextDocumentValue)? {
        guard isConnected, request == nil, failure == nil, let browser = currentBrowser,
              let page, page.folder == folder, exact?.showsCurrentOriginal(in: page) != false,
              let item = page.items.first(where: { $0.matchesDraftOriginal(original) })
        else { return nil }
        let visit = browser.locationVisitID
        return { [weak self, weak browser, session] in
            @MainActor func ownsPage() -> Bool {
                guard let self, let browser else { return false }
                return self.currentBrowser === browser && self.isConnected && self.page?.id == page.id && browser.locationVisitID == visit
            }
            guard let self, let browser, ownsPage(), request == nil else { throw WebDAVFailure.changed }
            let reading = CloudDraftRead {
                if let exact { return try await session.readDraftOriginal(exact, in: page) }
                return try await session.readText(item, in: page)
            }
            let message = "Checking the \(root.provider.name) original…"
            request = (reading.id, reading.drain, Self.stopReadNotice)
            actionStatus = message
            browser.renderWebDAVStatus()
            defer {
                if request?.id == reading.id {
                    request = nil
                    if actionStatus == message { actionStatus = nil }
                    currentBrowser?.renderWebDAVStatus()
                }
            }
            let text = try await reading.result()
            guard ownsPage(), request?.id == reading.id, !reading.drain.isCancelled else { throw WebDAVFailure.changed }
            return text
        }
    }

    private func canPublishDraft(_ draft: WebDAVEditorDraft) -> Bool {
        isConnected && canUploadLocalFile && page.map(draft.showsOriginal) == true
    }

    private func canSaveDraftOriginal(_ draft: WebDAVEditorDraft) -> Bool {
        if root.provider == .openCloud {
            return isConnected && request == nil && failure == nil && currentBrowser?.isReadOnlyFileSession == false
                && currentBrowser?.isActiveCommandPane == true && originalSaveHistory != nil
                && page.map(draft.canReviewOriginalSave) == true
        }
        let canUseWriter = root.provider == .ownCloudServer
            ? canReceiveOwnCloudCopy && currentBrowser?.isActiveCommandPane == true : canCreateFileCopy
        return canUseWriter && originalSaveHistory != nil && page.map(draft.canReviewOriginalSave) == true
    }

    private struct DraftSaveVisit: Equatable {
        let location: UUID
        let stopRevision: UUID
        let window: ObjectIdentifier
    }

    private func draftSaveVisit(in window: NSWindow) -> DraftSaveVisit? {
        currentBrowser.map { .init(location: $0.locationVisitID, stopRevision: draftStopRevision, window: ObjectIdentifier(window)) }
    }

    private func saveDraftOriginal(_ contents: TextDocumentValue, of original: WebDAVEditorDraft, in window: NSWindow,
        skippingConfirmation: Bool, whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (message: String, rebound: WebDAVEditorDraft?, rememberConfirmation: Bool)? {
        guard canSaveDraftOriginal(original), let browser = currentBrowser, let page, let history = originalSaveHistory,
              current(), window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { throw WebDAVFailure.changed }
        guard contents.encoded.count <= WebDAVSession.maximumTextBytes else { throw WebDAVFailure.unsupportedText }
        let visit = browser.locationVisitID, stopRevision = draftStopRevision, id = UUID()
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return self.isConnected && self.currentBrowser === browser && self.page?.id == page.id
                && browser.locationVisitID == visit && !browser.isReadOnlyFileSession
        }
        let editorIsCurrent: @MainActor @Sendable () -> Bool = { [weak window, weak browser] in
            guard let window, let browser, browser.isActiveCommandPane else { return false }
            return current() && window.attachedSheet == nil && (window.isKeyWindow || browser.isControlledVerification)
        }
        let provider = root.provider.name
        let remember: Bool
        if skippingConfirmation { remember = true }
        else {
            guard let choice = try await confirmDraftOriginalSave(original, in: page.folder, window: window) else { return nil }
            remember = choice
        }
        try Task.checkCancellation()
        guard ownsVisit(), editorIsCurrent(), draftStopRevision == stopRevision, canSaveDraftOriginal(original) else { throw WebDAVFailure.changed }

        let caption = "Saving the checked \(provider) original…"
        let task = Task { [weak self, session] in
            let result = try await session.saveOriginalDraft(contents, of: original, in: page, history: history) {
                ownsVisit() && editorIsCurrent() && self?.request?.id == id && !Task.isCancelled
            }
            let saved = result.outcome == .saved || result.outcome == .savedWithLocalRecord
            let refreshed = saved && ownsVisit() && self?.request?.id == id && !Task.isCancelled ? try? await session.list(page.folder) : nil
            return (result, refreshed)
        }
        let drain: Task<Void, Never> = Task {
            await withTaskCancellationHandler { _ = await task.result } onCancel: { task.cancel() }
        }
        activityRead?.task.cancel()
        request = (id, drain, Self.stopOriginalWriteNotice)
        actionStatus = caption
        downloadProgress = .init(completed: 0, total: 1)
        browser.renderWebDAVStatus()
        defer {
            if request?.id == id {
                request = nil
                downloadProgress = nil
                if actionStatus == caption { actionStatus = nil }
                currentBrowser?.renderWebDAVStatus()
                checkLocalActivity()
            }
        }
        let (result, refreshed) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        let stillOwnsRequest = ownsVisit() && request?.id == id
        let rebound: WebDAVEditorDraft? = if result.outcome == .saved, stillOwnsRequest, editorIsCurrent(), !Task.isCancelled,
                                             let draft = result.continuingDraft, refreshed.map(draft.canReviewOriginalSave) != false {
            draft
        } else { nil }
        let message = switch result.outcome {
        case .saved where rebound != nil && refreshed == nil:
            "Saved and verified “\(original.name)”. Refresh its \(provider) folder before saving another edit."
        case .saved where rebound != nil: "Saved and verified “\(original.name)” in \(provider)."
        case .saved: "Saved and verified “\(original.name)”. Reopen the draft for another original save."
        case .savedWithLocalRecord: "Saved and verified “\(original.name)”. A local record remains in Original Save Activity."
        case .noChanges: "There are no draft changes to send."
        case .needsReview: "Check Original Save Activity before trying again. Your local draft is still here."
        }
        if stillOwnsRequest {
            if let refreshed { apply(refreshed) }
            hasOriginalSaveActivity = hasOriginalSaveActivity || result.outcome == .savedWithLocalRecord || result.outcome == .needsReview
            actionStatus = message
        }
        let remembersVerifiedSave = result.outcome == .saved && refreshed != nil && rebound != nil && remember
        let remembersUnchanged = result.outcome == .noChanges && skippingConfirmation
        return (message, rebound, remembersVerifiedSave || remembersUnchanged)
    }

    private func confirmDraftOriginalSave(_ original: WebDAVEditorDraft, in folder: WebDAVFolderLocation, window: NSWindow) async throws -> Bool? {
        let alert = NSAlert()
        alert.messageText = "Save to \(root.provider.name) Original?"
        alert.informativeText = "Replace the checked version of “\(original.name)” in “\(folder.name)” with this draft. Traverse requests a short server lock. Your local draft stays available."
        if root.provider == .openCloud {
            alert.informativeText += " OpenCloud manages access to the updated file."
        }
        alert.addButton(withTitle: "Save to Original")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Skip this confirmation for this draft"
        alert.suppressionButton?.state = .off
        alert.window.initialFirstResponder = cancel
        let choice = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        try Task.checkCancellation()
        guard choice == .alertFirstButtonReturn else { return nil }
        return alert.suppressionButton?.state == .on
    }

    private func publishDraft(_ contents: TextDocumentValue, of original: WebDAVEditorDraft, in window: NSWindow,
                              suggestedExtension: String?, whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard canPublishDraft(original), let browser = currentBrowser, let page, let history = fileCopyHistory,
              window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { throw WebDAVFailure.changed }
        guard contents.encoded.count <= WebDAVSession.maximumTextBytes else { throw WebDAVFailure.unsupportedText }
        let visit = browser.locationVisitID, id = UUID()
        let provider = root.provider.name
        let title = "Publish New \(provider) Copy"
        let suggested = FilenamePrompt.addingSuggestedExtension(suggestedExtension, to: original.name)
        let initial = Self.suggestedCopyName(suggested, fallback: "Draft Copy.txt")
        let message = "Create a new file in “\(page.folder.name)” from the current editor text. Your draft stays on this Mac."
        let name: String?
        if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
        else {
            let sheet = NativeTextInputSheet(title: title, confirmTitle: "Publish Copy", message: message,
                initial: initial, fieldLabel: "Filename") {
                    WebDAVSession.acceptsUnusedSiblingName($0, differingFrom: original.name) ? nil : "Enter a different, unused filename."
                }
            name = await sheet.choose(in: window)
            if name != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        }
        guard let name else { return nil }
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return self.isConnected && self.currentBrowser === browser && self.page?.id == page.id && browser.locationVisitID == visit
                && !browser.isReadOnlyFileSession
        }
        let editorIsCurrent: @MainActor @Sendable () -> Bool = { [weak window, weak browser] in
            guard let window else { return false }
            return current() && window.attachedSheet == nil && (window.isKeyWindow || browser?.isControlledVerification == true)
        }
        try Task.checkCancellation()
        guard ownsVisit(), editorIsCurrent(), canPublishDraft(original) else { throw WebDAVFailure.changed }

        let caption = "Publishing a draft copy to \(provider)…"
        let task = Task { [weak self, session] in
            let result = try await session.publishDraftCopy(contents, named: name, of: original, in: page, history: history) {
                ownsVisit() && editorIsCurrent() && self?.request?.id == id && !Task.isCancelled
            }
            let created = result == .created || result == .createdWithLocalRecord
            let refreshed = created && ownsVisit() && self?.request?.id == id && !Task.isCancelled ? try? await session.list(page.folder) : nil
            return (result, refreshed)
        }
        let drain: Task<Void, Never> = Task {
            await withTaskCancellationHandler { _ = await task.result } onCancel: { task.cancel() }
        }
        activityRead?.task.cancel()
        request = (id, drain, Self.stopCopyNotice)
        actionStatus = caption
        downloadProgress = .init(completed: 0, total: 1)
        browser.renderWebDAVStatus()
        defer {
            if request?.id == id {
                request = nil
                downloadProgress = nil
                if actionStatus == caption { actionStatus = nil }
                currentBrowser?.renderWebDAVStatus()
            }
        }
        let (result, refreshed) = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        let needsReview = result == .needsReview || result == .stoppedWithLocalRecord
        let notice = switch result {
        case .created: "Published “\(name)” to \(provider). Your editor stays on the local draft."
        case .createdWithLocalRecord: "Published “\(name)”. A local record remains in Copy Activity."
        case .needsReview, .stoppedWithLocalRecord: "Check Copy Activity before using this name again. Your draft is still here."
        }
        if ownsVisit(), request?.id == id {
            if let refreshed { apply(refreshed) }
            hasCopyActivity = hasCopyActivity || needsReview || result == .createdWithLocalRecord
            actionStatus = notice
        }
        return notice
    }

    private static func suggestedCopyName(_ name: String, fallback: String) -> String {
        let file = name as NSString
        let proposed = file.deletingPathExtension + " Copy" + (file.pathExtension.isEmpty ? "" : "." + file.pathExtension)
        return WebDAVSession.acceptsUnusedSiblingName(proposed, differingFrom: name) ? proposed : fallback
    }

    @objc func downloadSelection() { publishSelection(copyToPane: false) }
    @objc func copyToLocalPane() {
        if selected?.isFolder == true { publishFolderSelection(copyToPane: true) }
        else { publishSelection(copyToPane: true) }
    }

    @objc func downloadFolderSelection() { publishFolderSelection(copyToPane: false) }

    @discardableResult private func publishFolderSelection(copyToPane: Bool, to peer: LocalPaneDestination? = nil,
                                                           dropping drop: ArchiveExtractionDestination? = nil) -> Bool {
        guard canDownloadFolder, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        let provider = page.folder.isTrash ? "Nextcloud Trash" : root.provider.name
        let roots = browser.chosenCloudRoots
        let panes = copyToPane ? (peer.map { [$0] } ?? CloudDownloadPresentation.paneDestinations(from: browser)) : nil
        if copyToPane, !CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) { return false }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(matching: (page.id, selected.id), message: "Checking the \(provider) folder…",
            deliveringAfterStop: true, requiresActiveSelectionPane: drop == nil,
            { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let staging = transferStagingDirectory
                let download = try await session.inspectFolderDownload(selected, in: page, allowingStaging: staging != nil)
                let stillSelected: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                }
                guard stillSelected(), window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification
                else { throw WebDAVFailure.changed }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = folderDownloadDestinationForVerification
                #else
                verification = nil
                #endif
                @MainActor func prepare(target: URL, using operations: RecoverableFileOperations, roots: [URL], access: FolderAccessLease,
                    observing directory: FileOperationSelection?, confirming ready: @escaping @MainActor @Sendable () -> Bool)
                    async throws -> ReceivedDirectoryPlan {
                    actionStatus = "Downloading the checked folder…"
                    if download.requiresStaging { downloadProgress = .init(completed: 0, total: Int(download.logicalBytes)) }
                    else if download.fileCount > 0 { downloadProgress = .init(completed: 0, total: download.fileCount) }
                    browser.renderWebDAVStatus()
                    return try await session.prepareFolderDownload(download, in: page, to: target, using: operations,
                        chosenCloudRoots: roots, retaining: access, observing: directory, stagingIn: staging,
                        progress: { [weak self, weak browser] count in
                            guard ready(), let self else { return }
                            if !download.requiresStaging { downloadProgress = .init(completed: count, total: download.fileCount) }
                            if count == download.fileCount { actionStatus = "Verifying the downloaded folder…" }
                            browser?.renderWebDAVStatus()
                        }, receivedBytes: { @MainActor [weak self] received, total in
                            guard ready() else { return }
                            self?.showDownloadProgress(received, total: total, message: "Downloading the checked folder")
                        }, confirming: ready)
                }
                return try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: provider,
                    files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser, in: window,
                    initialCloudRoots: roots, current: stillSelected, copyingTo: panes, dropping: drop,
                    chooseForVerification: verification) { url, operations, roots, access, expected, ready in
                        try await prepare(target: url, using: operations, roots: roots, access: access, observing: expected, confirming: ready)
                    }
            }) { [weak self] result, _ in
                guard let result else { return }
                self?.actionStatus = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied the folder to the local pane."
                        : page.folder.isTrash ? "Saved a local folder copy from Nextcloud Trash." : "Folder downloaded.")
            }
        return true
    }

    private func canPresentCopy(in window: NSWindow, requiresActivePane: Bool = true) -> Bool {
        guard let browser = currentBrowser, !requiresActivePane || browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
              window.attachedSheet == nil, !(window.firstResponder is NSTextView) else { return false }
        return browser.isControlledVerification || window.isKeyWindow && window.isVisible
    }

    typealias CopyDestination = CloudPaneCopyDestination<WebDAVFolderPage>

    private var canReceiveOwnCloudCopy: Bool {
        isConnected && canReviewCopies && page?.canReceiveOwnCloudFileCopy == true && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false
    }

    private static func ownCloudCopyDestinations(for item: WebDAVItem, from source: WebDAVFolderPage,
        browser: BrowserViewController, in window: NSWindow) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentWebDAVTab, receiver.canReceiveOwnCloudCopy, let page = receiver.page,
                  source.canCopyToOwnCloudFolder(item, destination: page) else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    private static func ownCloudCopyReceiver(_ destination: CopyDestination, from browser: BrowserViewController,
        in window: NSWindow) -> WebDAVTabController? {
        guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentWebDAVTab,
              receiver.canReceiveOwnCloudCopy, receiver.page?.id == destination.page.id else { return nil }
        return receiver
    }

    private var canReceiveMove: Bool {
        isConnected && !isLoading && failure == nil && page?.canReceiveMovedFile == true && currentBrowser?.isReadOnlyFileSession == false
    }

    private static func moveDestinations(for item: WebDAVItem, from source: WebDAVFolderPage, browser: BrowserViewController,
                                          in window: NSWindow) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentWebDAVTab, receiver.canReceiveMove, let page = receiver.page,
                  source.canMoveFile(item, to: page) else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    private static func moveReceiver(_ destination: CopyDestination, from browser: BrowserViewController,
                                      in window: NSWindow) -> WebDAVTabController? {
        guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentWebDAVTab,
              receiver.canReceiveMove, receiver.page?.id == destination.page.id else { return nil }
        return receiver
    }

    static func nextcloudCopyDestinations(from browser: BrowserViewController, in window: NSWindow,
                                          requiringStaging: Bool = false, requiringFolder: Bool = false) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentWebDAVTab, receiver.canReceiveFileCopy, let page = receiver.page,
                  !requiringStaging || receiver.transferStagingDirectory != nil,
                  !requiringFolder || page.canCreateFolder && receiver.folderHistory != nil else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    private static func nextcloudCopyDestinations(for item: WebDAVItem, from page: WebDAVFolderPage,
        browser: BrowserViewController, in window: NSWindow) -> [CopyDestination] {
        nextcloudCopyDestinations(from: browser, in: window).filter { destination in
            if page.folder.isTrash { return page.canCopyTrashToNextcloudFolder(item, destination: destination.page) }
            if item.isFolder {
                return page.canCopyFolderToNextcloudFolder(item, destination: destination.page)
                    && nextcloudCopyReceiver(destination, from: browser, in: window)?.folderHistory != nil
            }
            guard page.canCopyToNextcloudFolder(item, destination: destination.page) else { return false }
            return (item.byteCount ?? 0) <= Int64(NextcloudUploadSource.maximumBytes)
                || nextcloudCopyReceiver(destination, from: browser, in: window)?.transferStagingDirectory != nil
        }
    }

    static func nextcloudCopyReceiver(_ destination: CopyDestination, from browser: BrowserViewController,
                                      in window: NSWindow, requiringStaging: Bool = false, requiringFolder: Bool = false) -> WebDAVTabController? {
        guard let peer = destination.currentBrowser(from: browser, in: window), let receiver = peer.currentWebDAVTab,
              receiver.page?.id == destination.page.id, receiver.canReceiveFileCopy,
              !requiringStaging || receiver.transferStagingDirectory != nil,
              !requiringFolder || destination.page.canCreateFolder && receiver.folderHistory != nil else { return nil }
        return receiver
    }

    func receiveGoogleDriveCopy(_ source: GoogleDriveNextcloudFileCopy, named name: String, in expected: WebDAVFolderPage,
                                 whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await receivePaneCopy(from: "Google Drive", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromGoogleDrive(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    func receiveOneDriveCopy(_ source: OneDriveNextcloudSource, named name: String, in expected: WebDAVFolderPage,
                             whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await receivePaneCopy(from: "OneDrive", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromOneDrive(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    func receiveDropboxCopy(_ source: DropboxCopySource, named name: String, in expected: WebDAVFolderPage,
                             whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await receivePaneCopy(from: "Dropbox", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromDropbox(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    func receiveAmazonS3Copy(_ source: S3NextcloudCopySource, named name: String, in expected: WebDAVFolderPage,
                            whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let staging = transferStagingDirectory
        guard !source.requiresStaging || staging != nil else { throw WebDAVFailure.uploadStagingUnavailable }
        return try await receivePaneCopy(from: "Amazon S3", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            [weak self] session, history, current in
            try await session.copyFromAmazonS3(source, named: name, in: expected, history: history, stagingIn: staging,
                reporting: { completed, total in
                    if current() { self?.reportCopyProgress(completed, total: total, provider: "Amazon S3") }
                }, confirming: current)
        }
    }

    func receiveNextcloudCopy(_ source: WebDAVCopySource, named name: String, in expected: WebDAVFolderPage,
                              whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let staging = transferStagingDirectory
        guard !source.requiresNextcloudCopyStaging || staging != nil else { throw WebDAVFailure.uploadStagingUnavailable }
        return try await receivePaneCopy(from: "Nextcloud", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            [weak self] session, history, current in
            try await session.copyFromNextcloud(source, named: name, in: expected, history: history, stagingIn: staging,
                reporting: { completed, total in
                    if current() { self?.reportCopyProgress(completed, total: total, provider: "Nextcloud") }
                }, confirming: current)
        }
    }

    private func reportCopyProgress(_ completed: Int, total: Int, provider: String) {
        let oneFile = total / 3
        actionStatus = if completed < oneFile { "Reading from \(provider)…" }
            else if completed < 2 * oneFile { "Uploading the new Nextcloud copy…" }
            else { "Verifying the new Nextcloud copy…" }
        downloadProgress = .init(completed: completed, total: total)
        currentBrowser?.renderWebDAVStatus()
    }

    private func receiveNextcloudTrashCopy(_ source: NextcloudTrashCopySource, named name: String, in expected: WebDAVFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await receivePaneCopy(from: "Nextcloud Trash", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromNextcloudTrash(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    private func receivePaneCopy(from provider: String, in expected: WebDAVFolderPage,
        permitsOwnCloudCopy: Bool = false,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        publishing copy: @escaping (WebDAVSession, WebDAVFileCopyHistory, @escaping @MainActor @Sendable () -> Bool)
            async throws -> WebDAVFileCopyOutcome) async throws -> WebDAVFileCopyOutcome {
        guard let history = fileCopyHistory else { throw WebDAVFailure.changed }
        let destination = expected.folder.provider.name
        let status = provider == "Nextcloud" ? "Receiving a Nextcloud copy…" : "Receiving a copy from \(provider)…"
        return try await receivePanePublication(in: expected, status: status, permitsOwnCloudCopy: permitsOwnCloudCopy,
            whileSourceIsCurrent: whileSourceIsCurrent,
            refreshes: { $0 == .created || $0 == .createdWithLocalRecord }, settling: { [weak self] outcome in
                guard let self else { return }
                hasCopyActivity = hasCopyActivity || outcome != .created
                actionStatus = Self.paneCopyMessage(outcome, from: provider, to: destination)
            }, publishing: { session, current in try await copy(session, history, current) })
    }

    func receivePCloudCopy(_ source: PCloudRESTCopySource, named name: String, in expected: WebDAVFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await receivePaneCopy(from: "pCloud", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromPCloud(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    private func receiveNextcloudFolderCopy(_ source: NextcloudFolderCopySource, named name: String, in expected: WebDAVFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudFolderUploadReport {
        try await receiveFolderCopy(from: "Nextcloud", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, folders, copies, current, progress in
            try await session.copyFolderFromNextcloud(source, named: name, in: expected, folders: folders, copies: copies,
                confirming: current, reporting: progress)
        }
    }

    static func reviewIncomingFolderCopy(from browser: BrowserViewController, window: NSWindow, destinations: [CopyDestination],
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        preparing sourceFor: (WebDAVFolderPage) async throws -> NextcloudIncomingFolderCopy) async throws -> String? {
        let title = "Copy Folder to Nextcloud Pane"
        guard current(), let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
        guard current(), nextcloudCopyReceiver(destination, from: browser, in: window, requiringFolder: true) != nil
        else { throw WebDAVFailure.changed }
        let source = try await sourceFor(destination.page)
        guard current() else { throw WebDAVFailure.changed }
        let initial = WebDAVSession.acceptsFolderName(source.name) ? source.name : "\(source.providerName) Folder Copy"
        guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
            title: title, destination: destination.title, in: browser, window: window, copying: true,
            acceptsName: WebDAVSession.acceptsFolderName) else { return nil }
        guard current(), let receiver = nextcloudCopyReceiver(destination, from: browser, in: window, requiringFolder: true)
        else { throw WebDAVFailure.changed }
        let result = try await receiver.receiveIncomingFolderCopy(source, named: name, in: destination.page, whileSourceIsCurrent: current)
        return folderCopyFeedback(result).message
    }

    private func receiveIncomingFolderCopy(_ source: NextcloudIncomingFolderCopy, named name: String, in expected: WebDAVFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudFolderUploadReport {
        try await receiveFolderCopy(from: source.providerName, in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, folders, copies, current, progress in
            try await session.copyIncomingFolder(source, named: name, in: expected, folders: folders, copies: copies,
                confirming: current, reporting: progress)
        }
    }

    private func receiveFolderCopy(from provider: String, in expected: WebDAVFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        publishing copy: @escaping (WebDAVSession, WebDAVFolderHistory, WebDAVFileCopyHistory,
            @escaping @MainActor @Sendable () -> Bool, @escaping @MainActor @Sendable (Int, Int) -> Void)
            async throws -> NextcloudFolderUploadReport) async throws -> NextcloudFolderUploadReport {
        guard let folders = folderHistory, let copies = fileCopyHistory, expected.canCreateFolder else { throw WebDAVFailure.changed }
        return try await receivePanePublication(in: expected, status: "Receiving a folder from \(provider)…",
            whileSourceIsCurrent: whileSourceIsCurrent, refreshes: { $0.folder == .created || $0.folder == .createdWithLocalRecord },
            settling: { [weak self] outcome in
                guard let self else { return }
                let feedback = Self.folderCopyFeedback(outcome)
                hasFolderActivity = hasFolderActivity || feedback.folderReview
                hasCopyActivity = hasCopyActivity || feedback.fileReview
                actionStatus = feedback.message
            }, publishing: { [weak self] session, current in
                try await copy(session, folders, copies, current) { completed, total in
                        guard current(), let self else { return }
                        self.downloadProgress = .init(completed: completed, total: total)
                        self.actionStatus = "Copying item \(completed + 1) of \(total)…"
                        self.currentBrowser?.renderWebDAVStatus()
                }
            })
    }

    private func receivePanePublication<Outcome: Sendable>(in expected: WebDAVFolderPage, status: String,
        permitsOwnCloudCopy: Bool = false,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool, refreshes: @escaping (Outcome) -> Bool,
        settling: @escaping (Outcome) -> Void,
        publishing copy: @escaping (WebDAVSession, @escaping @MainActor @Sendable () -> Bool) async throws -> Outcome) async throws -> Outcome {
        guard permitsOwnCloudCopy ? canReceiveOwnCloudCopy : canReceiveFileCopy, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, page?.id == expected.id, whileSourceIsCurrent() else { throw WebDAVFailure.changed }
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let ownsDestination: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return isConnected && currentBrowser === browser && request?.id == id && browser.activeID == tab
                && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                && !browser.isReadOnlyFileSession && page?.id == expected.id
        }
        let transfer = Task { [session] in
            let outcome = try await copy(session) {
                !Task.isCancelled && ownsDestination() && whileSourceIsCurrent()
            }
            let refreshed = refreshes(outcome) && !Task.isCancelled && ownsDestination() ? try? await session.list(expected.folder) : nil
            return (outcome, refreshed)
        }
        let drain = Task { [weak self, weak browser] in
            let result = await withTaskCancellationHandler { await transfer.result } onCancel: { transfer.cancel() }
            guard let self, request?.id == id else { return }
            let canDeliver = ownsDestination()
            request = nil
            downloadProgress = nil
            guard canDeliver, let browser else { return }
            switch result {
            case .success(let (outcome, refreshed)):
                if let refreshed { apply(refreshed) }
                settling(outcome)
            case .failure(let error):
                actionStatus = if error is CancellationError { "Copy stopped." }
                    else if let issue = error as? OneDriveFailure { issue.userMessage }
                    else if let issue = error as? DropboxFailure { issue.userMessage }
                    else if let issue = error as? S3Failure { issue.userMessage }
                    else { (error as? WebDAVFailure ?? .unavailable).userMessage }
            }
            browser.renderWebDAVStatus()
            checkLocalActivity()
        }
        activityRead?.task.cancel()
        request = (id, drain, Self.stopCopyNotice)
        actionStatus = status
        downloadProgress = .init(completed: 0, total: 1)
        browser.renderWebDAVStatus()
        return try await withTaskCancellationHandler { try await transfer.value.0 } onCancel: { transfer.cancel() }
    }

    static func paneCopyMessage(_ outcome: WebDAVFileCopyOutcome, from provider: String, to destination: String = "Nextcloud") -> String {
        switch outcome {
        case .created: provider == destination ? "Copied to this \(destination) folder." : "Copied from \(provider) to \(destination)."
        case .createdWithLocalRecord: "Copied to \(destination). A local record remains in Copy Activity."
        case .needsReview, .stoppedWithLocalRecord: "Check \(destination) Copy Activity before trying this copy again."
        }
    }

    @objc func copyToOwnCloudPane() {
        guard canCopyToOwnCloudPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = Self.ownCloudCopyDestinations(for: selected, from: page, browser: browser, in: window)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        let provider = page.folder.provider.name
        let title = "Copy to \(provider) Folder"
        read(matching: (page.id, selected.id), message: "Preparing an \(provider) copy…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            guard canSubmit(), let target = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard canSubmit(), Self.ownCloudCopyReceiver(target, from: browser, in: window) != nil else { throw WebDAVFailure.changed }
            let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "File Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy “\(selected.name)” to \(target.title). The original stays in its folder. The copy uses the receiving folder’s access.",
                    initial: initial, fieldLabel: "New file name") {
                        WebDAVSession.acceptsFileCopyName($0) ? nil : "Enter a valid filename."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            let source = try await session.ownCloudPaneCopySource(selected, in: page, to: target.page)
            guard canSubmit(), let receiver = Self.ownCloudCopyReceiver(target, from: browser, in: window) else { throw WebDAVFailure.changed }
            actionStatus = "Copying to the \(provider) folder…"
            browser.renderWebDAVStatus()
            let outcome = try await receiver.receivePaneCopy(from: provider, in: target.page, permitsOwnCloudCopy: true,
                whileSourceIsCurrent: canSubmit) {
                session, history, current in
                try await session.copyFromOwnCloud(source, named: name, in: target.page, history: history, confirming: current)
            }
            return Self.paneCopyMessage(outcome, from: provider, to: provider)
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    @objc func copyToNextcloudPane() {
        guard canCopyToNextcloudPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = Self.nextcloudCopyDestinations(for: selected, from: page, browser: browser, in: window)
        let fromTrash = page.folder.isTrash
        if selected.isFolder && !fromTrash {
            copyFolderToNextcloudPane(selected, in: page, from: browser, window: window, destinations: destinations)
            return
        }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(matching: (page.id, selected.id), message: "Preparing a Nextcloud copy…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let title = fromTrash ? "Copy from Nextcloud Trash" : "Copy to Nextcloud Folder"
            guard canSubmit(), let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard canSubmit(), Self.nextcloudCopyReceiver(destination, from: browser, in: window) != nil else { throw WebDAVFailure.changed }
            let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "Nextcloud Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let original = fromTrash ? "The original stays in Trash." : "The original stays in its folder."
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy “\(selected.name)” to \(destination.title). \(original) The new file uses the receiving folder’s access.",
                    initial: initial, fieldLabel: "New file name") {
                        WebDAVSession.acceptsFileCopyName($0) ? nil : "Enter a valid Nextcloud filename."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard canSubmit() else { throw WebDAVFailure.changed }
            if fromTrash {
                let source = try await session.nextcloudTrashCopySource(selected, in: page, to: destination.page)
                guard canSubmit(), let receiver = Self.nextcloudCopyReceiver(destination, from: browser, in: window) else {
                    return "The receiving Nextcloud folder changed. Choose it again."
                }
                actionStatus = "Copying from Nextcloud Trash…"
                browser.renderWebDAVStatus()
                let outcome = try await receiver.receiveNextcloudTrashCopy(source, named: name, in: destination.page,
                    whileSourceIsCurrent: canSubmit)
                return Self.paneCopyMessage(outcome, from: "Nextcloud Trash")
            }
            let source = try await session.nextcloudCopySource(selected, in: page, to: destination.page)
            guard canSubmit(), let receiver = Self.nextcloudCopyReceiver(destination, from: browser, in: window) else {
                return "The receiving Nextcloud folder changed. Choose it again."
            }
            actionStatus = "Copying to the Nextcloud folder…"
            browser.renderWebDAVStatus()
            let outcome = try await receiver.receiveNextcloudCopy(source, named: name, in: destination.page, whileSourceIsCurrent: canSubmit)
            return Self.paneCopyMessage(outcome, from: "Nextcloud")
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    static func folderCopyFeedback(_ report: NextcloudFolderUploadReport)
        -> (message: String, folderReview: Bool, fileReview: Bool) {
        if let files = report.contents {
            let detail = CloudUploadPresentation.message(for: files,
                reviewName: report.needsSubfolderReview ? "Folder Activity" : "Copy Activity", copying: true)
            return (files.stop == nil ? "Copied the folder to Nextcloud." : "Folder created. " + detail.message,
                report.needsSubfolderReview, detail.review && !report.needsSubfolderReview)
        }
        switch report.folder {
        case .nameInUse: return (WebDAVFailure.nameInUse.userMessage, false, false)
        case .created: return ("Created the empty Nextcloud folder.", false, false)
        default: return ("Check Folder Activity before trying this folder copy again.", true, false)
        }
    }

    private func copyFolderToNextcloudPane(_ item: WebDAVItem, in page: WebDAVFolderPage, from browser: BrowserViewController,
                                           window: NSWindow, destinations: [CopyDestination]) {
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the Nextcloud folder…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let title = "Copy Folder to Nextcloud Pane"
            guard maySend(), let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard maySend(), Self.nextcloudCopyReceiver(destination, from: browser, in: window) != nil else { throw WebDAVFailure.changed }
            let source = try await session.nextcloudFolderCopySource(item, in: page, to: destination.page)
            guard maySend() else { throw WebDAVFailure.changed }
            let initial = WebDAVSession.acceptsFolderName(source.name) ? source.name : "Nextcloud Folder Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let detail = CloudDownloadPresentation.folderSummary(files: source.fileCount, folders: source.folderCount, bytes: source.logicalBytes)
                name = await NativeTextInputSheet(title: title, confirmTitle: "Copy Folder",
                    message: "Create a new folder in \(destination.title). \(detail). Completed items stay in Nextcloud if the copy stops.",
                    initial: initial, fieldLabel: "New folder name") {
                        WebDAVSession.acceptsFolderName($0) ? nil : "Enter a valid Nextcloud folder name."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard maySend(), let receiver = Self.nextcloudCopyReceiver(destination, from: browser, in: window) else { throw WebDAVFailure.changed }
            let result = try await receiver.receiveNextcloudFolderCopy(source, named: name, in: destination.page, whileSourceIsCurrent: maySend)
            return Self.folderCopyFeedback(result).message
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    @objc func copyToOneDrivePane() {
        _ = beginCopyToOneDrivePane()
    }

    private func oneDriveCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: OneDriveTabController)
        -> OneDriveTabController.CopyDestination? {
        guard localFileDrag.isCurrent(source), canCopyToOneDrivePane, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return nil }
        return OneDriveTabController.copyDestinations(from: browser, in: window, accepting: { !selected.isFolder || $0.canUploadFolder })
            .first { OneDriveTabController.copyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        oneDriveCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        guard let destination = oneDriveCopyDestination(source, in: receiver) else { return false }
        return beginCopyToOneDrivePane(dropping: destination)
    }

    private func beginCopyToOneDrivePane(dropping into: OneDriveTabController.CopyDestination? = nil) -> Bool {
        guard canCopyToOneDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        if selected.isFolder {
            copyFolderToOneDrivePane(selected, in: page, from: browser, window: window, dropping: into)
            return true
        }
        let provider = root.provider.name
        let destinations = into.map { [$0] } ?? OneDriveTabController.copyDestinations(from: browser, in: window)
        read(matching: (page.id, selected.id), message: "Preparing a copy to OneDrive…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            guard let destination = await OneDriveTabController.CopyDestination.choose(destinations, title: "Copy to OneDrive", in: window)
            else { return nil as String? }
            guard current(), canPresentCopy(in: window), OneDriveTabController.copyReceiver(destination, from: browser, in: window) != nil else {
                return "The receiving OneDrive folder changed. Choose it again."
            }
            let initial = OneDriveSession.acceptsName(selected.name) ? selected.name : "\(provider) Copy"
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: "Copy to OneDrive",
                detail: "Copy \(selected.name) to \(destination.title). Anyone with access to that folder may see the copy.",
                fieldLabel: "Name in OneDrive",
                confirmTitle: "Create Copy",
                in: browser,
                window: window,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid OneDrive filename.",
                acceptsName: OneDriveSession.acceptsName
            )
            guard let name else { return nil }
            guard current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            let source = try await session.oneDriveCopySource(selected, in: page)
            guard current(), canPresentCopy(in: window),
                  let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window) else {
                return "The receiving OneDrive folder changed. Choose it again."
            }
            actionStatus = "Copying from \(provider) to OneDrive…"
            browser.renderWebDAVStatus()
            do {
                let outcome = try await receiver.receiveConnectedCopy(.webDAV(source), named: name, in: destination.page,
                    whileSourceIsCurrent: current)
                return switch outcome {
                case .created: "Copied to OneDrive."
                case .createdWithLocalRecord: "Copied to OneDrive. A local record remains in OneDrive Activity."
                case .nameInUse: OneDriveFailure.nameInUse.userMessage
                case .needsReview, .stoppedWithLocalRecord: "Check OneDrive Activity before trying this copy again."
                }
            } catch let issue as OneDriveFailure { return issue.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
        return true
    }

    private func copyFolderToOneDrivePane(_ item: WebDAVItem, in page: WebDAVFolderPage, from browser: BrowserViewController,
                                         window: NSWindow, dropping into: OneDriveTabController.CopyDestination? = nil) {
        let destinations = into.map { [$0] } ?? OneDriveTabController.copyDestinations(from: browser, in: window, accepting: \.canUploadFolder)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the Nextcloud folder…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let title = "Copy Folder to OneDrive Pane"
            guard maySend(), let destination = await OneDriveTabController.CopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard maySend(), OneDriveTabController.copyReceiver(destination, from: browser, in: window) != nil else {
                throw OneDriveFailure.changed
            }
            do {
                let source = try await session.oneDriveFolderCopySource(item, in: page, to: destination.page)
                guard maySend() else { throw WebDAVFailure.changed }
                let initial = OneDriveSession.acceptsName(source.name) ? source.name : "Nextcloud Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
                    title: title, destination: destination.title, in: browser, window: window, copying: true,
                    acceptsName: OneDriveSession.acceptsName) else { return nil }
                guard maySend(), let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window) else {
                    throw OneDriveFailure.changed
                }
                let report = try await receiver.receiveNextcloudFolderCopy(source, named: name, in: destination.page, whileSourceIsCurrent: maySend)
                return OneDriveTabController.folderCopyFeedback(report).message
            } catch let failure as OneDriveFailure { return failure.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    @objc func copyFolderToGoogleDrivePane() {
        guard canCopyFolderToGoogleDrivePane, let item = selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        typealias Receiver = GoogleDriveBrowserTabController
        let destinations = Receiver.connectedCopyDestinations(from: browser, in: window)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the Nextcloud folder…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let title = "Copy Folder to Google Drive Pane"
            guard maySend(), let destination = await Receiver.ConnectedCopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard maySend(), Receiver.connectedCopyReceiver(destination, from: browser, in: window) != nil
            else { throw GoogleDriveFailure.changed }
            do {
                let source = try await session.googleDriveFolderCopySource(item, in: page, to: destination.page)
                guard maySend() else { throw WebDAVFailure.changed }
                let initial = GoogleDriveCopyHistory.validName(source.name) ? source.name : "Nextcloud Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial,
                    names: source.fileNames.map(GoogleDriveFolderLocation.visibleName), bytes: Int(source.logicalBytes),
                    title: title, destination: destination.title, in: browser, window: window, copying: true,
                    sharingNotice: "The new folder uses the receiving Google Drive folder’s sharing settings.",
                    acceptsName: GoogleDriveCopyHistory.validName) else { return nil }
                guard maySend(), let receiver = Receiver.connectedCopyReceiver(destination, from: browser, in: window)
                else { throw GoogleDriveFailure.changed }
                return try await receiver.receiveNextcloudFolderCopy(source, named: name, in: destination.page,
                    whileSourceIsCurrent: maySend)
            } catch let failure as GoogleDriveFailure { return failure.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    @objc func copyToDropboxPane() {
        _ = beginCopyToDropboxPane()
    }

    private func dropboxCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: DropboxTabController)
        -> DropboxTabController.CopyDestination? {
        guard localFileDrag.isCurrent(source), canCopyToDropboxPane, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return nil }
        return DropboxTabController.copyDestinations(from: browser, in: window,
            includingPersonalFiles: !selected.isFolder,
            accepting: { !selected.isFolder || $0.canCreateItems })
            .first { DropboxTabController.copyReceiver($0, from: browser, in: window, includingPersonalFiles: !selected.isFolder) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        dropboxCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        guard let destination = dropboxCopyDestination(source, in: receiver) else { return false }
        return beginCopyToDropboxPane(dropping: destination)
    }

    private func beginCopyToDropboxPane(dropping into: DropboxTabController.CopyDestination? = nil) -> Bool {
        guard canCopyToDropboxPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        if selected.isFolder {
            copyFolderToDropboxPane(selected, in: page, from: browser, window: window, dropping: into)
            return true
        }
        let choices = into.map { [$0] } ?? DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true)
        let title = "Copy to Dropbox"
        read(matching: (page.id, selected.id), message: "Preparing a copy to Dropbox…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            guard let destination = await DropboxTabController.CopyDestination.choose(choices, title: title, in: window)
            else { return nil }
            guard current(), canPresentCopy(in: window),
                  DropboxTabController.copyReceiver(destination, from: browser, in: window, includingPersonalFiles: true) != nil
            else { throw WebDAVFailure.changed }
            let initial = DropboxSession.acceptsNewName(selected.name, kind: .uploadedFile) ? selected.name : "Nextcloud Copy"
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: "Copy the data of “\(selected.name)” to \(destination.title). The new file uses the receiving folder’s access rules.",
                fieldLabel: "Name in Dropbox",
                confirmTitle: "Create Copy",
                in: browser,
                window: window,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid Dropbox filename.",
                acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }
            )
            guard let name else { return nil }
            guard current(), canPresentCopy(in: window),
                  let receiver = DropboxTabController.copyReceiver(destination, from: browser, in: window, includingPersonalFiles: true)
            else { throw WebDAVFailure.changed }
            let source = try await session.dropboxCopySource(selected, in: page)
            actionStatus = "Copying from Nextcloud to Dropbox…"
            browser.renderWebDAVStatus()
            do {
                let outcome = try await receiver.receiveNextcloudCopy(source, named: name, in: destination.page) {
                    current() && self.canPresentCopy(in: window)
                }
                return switch outcome {
                case .created: "Copied to Dropbox."
                case .createdWithLocalRecord: "Copied to Dropbox. A local record remains in Dropbox Activity."
                case .nameInUse: DropboxFailure.nameInUse.userMessage
                case .needsReview, .refusedWithLocalRecord: "Check Dropbox Activity before trying this copy again."
                }
            } catch let issue as DropboxFailure { return issue.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
        return true
    }

    private func copyFolderToDropboxPane(_ item: WebDAVItem, in page: WebDAVFolderPage, from browser: BrowserViewController,
                                         window: NSWindow, dropping into: DropboxTabController.CopyDestination? = nil) {
        let destinations = into.map { [$0] } ?? DropboxTabController.copyDestinations(from: browser, in: window, accepting: \.canCreateItems)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(matching: (page.id, item.id), message: "Checking the Nextcloud folder…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresentCopy(in: window)
            }
            let title = "Copy Folder to Dropbox Pane"
            guard maySend(), let destination = await DropboxTabController.CopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard maySend(), DropboxTabController.copyReceiver(destination, from: browser, in: window) != nil else {
                throw DropboxFailure.changed
            }
            let acceptsName: (String) -> Bool = { DropboxSession.acceptsNewName($0, kind: .folder) }
            do {
                let source = try await session.dropboxFolderCopySource(item, in: page, to: destination.page)
                guard maySend() else { throw WebDAVFailure.changed }
                let initial = acceptsName(source.name) ? source.name : "Nextcloud Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames,
                    bytes: Int(source.logicalBytes), title: title, destination: destination.title, in: browser, window: window,
                    copying: true, acceptsName: acceptsName) else { return nil }
                guard maySend(), let receiver = DropboxTabController.copyReceiver(destination, from: browser, in: window) else {
                    throw DropboxFailure.changed
                }
                let report = try await receiver.receiveNextcloudFolderCopy(source, named: name, in: destination.page,
                    whileSourceIsCurrent: maySend)
                if let files = report.files, files.stop != nil {
                    return "Folder created. " + CloudUploadPresentation.message(for: files, reviewName: "Dropbox Activity", copying: true).message
                }
                return switch report.folder {
                case .created: "Copied the folder to Dropbox."
                case .createdWithLocalRecord: "Created the folder. Check Dropbox Activity before copying its contents."
                case .nameInUse: DropboxFailure.nameInUse.userMessage
                case .needsReview, .refusedWithLocalRecord: "Check Dropbox Activity before trying this copy again."
                }
            } catch let issue as DropboxFailure { return issue.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    @objc func copyToAmazonS3Pane() {
        guard canCopyToAmazonS3Pane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = S3BucketTabController.copyDestinations(from: browser, in: window)
        read(matching: (page.id, selected.id), message: "Preparing a copy to Amazon S3…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            let title = "Copy to Amazon S3"
            guard let destination = await S3BucketTabController.CopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard current(), canPresentCopy(in: window),
                  S3BucketTabController.copyReceiver(destination, from: browser, in: window) != nil
            else { throw WebDAVFailure.changed }
            let initial = S3BucketSession.acceptsUploadName(selected.name) ? selected.name : "Nextcloud Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy the data of “\(selected.name)” to \(destination.title). The new object uses the bucket’s access rules.",
                    initial: initial, fieldLabel: "Object name") {
                        S3BucketSession.acceptsUploadName($0) ? nil : "Enter a valid object name."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            let source = try await session.amazonS3CopySource(selected, in: page)
            guard current(), canPresentCopy(in: window),
                  let receiver = S3BucketTabController.copyReceiver(destination, from: browser, in: window) else {
                return "The receiving Amazon S3 prefix changed. Choose it again."
            }
            actionStatus = "Copying from Nextcloud to Amazon S3…"
            browser.renderWebDAVStatus()
            do {
                let outcome = try await receiver.receiveNextcloudCopy(source, named: name, in: destination.page) {
                    current() && self.canPresentCopy(in: window)
                }
                return switch outcome {
                case .created: "Copied to Amazon S3."
                case .createdWithLocalRecord: "Copied to Amazon S3. A record remains in S3 Activity."
                case .nameInUse: S3Failure.nameInUse.userMessage
                case .needsReview, .stoppedWithLocalRecord: "Check S3 Activity before trying this copy again."
                }
            } catch let issue as S3Failure { return issue.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    private func publishSelection(copyToPane: Bool) {
        guard canDownload, let browser = currentBrowser, let page, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification, !copyToPane || canCopyToLocalPane,
              browser.recoverableFileOperations != nil else { return }
        let initialCloudRoots = browser.chosenCloudRoots
        let provider = root.provider.name
        if let group = downloadGroup {
            let paneChoices = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
            let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.page?.id == page.id && self?.downloadGroup?.ids == group.ids
            }
            read(message: "Downloading selected \(provider) files…", deliveringAfterStop: true,
                { [weak self, weak browser, weak window] current in
                    guard let self, let browser, let window else { return nil as RemoteDownloadBatchPresentation? }
                    return try await CloudDownloadPresentation.publishGroup(group, provider: provider, from: browser,
                        in: window, paneChoices: paneChoices, initialCloudRoots: initialCloudRoots,
                        current: { current() && selectionIsCurrent() },
                        progress: { [weak self] progress in
                            self?.downloadProgress = progress
                            browser.renderWebDAVStatus()
                        }) { item, destination, engine, roots, access, observed, admit in
                            try await self.prepareSelectedDownload(item, in: page, to: destination, using: engine,
                                roots: roots, access: access, observing: observed, confirming: admit)
                        }
                }) { [weak self] batch, browser in
                    guard let batch else { return }
                    self?.actionStatus = batch.summary
                    browser.recordRemoteDownloadBatch(batch, reloadingParent: false)
                }
            return
        }
        guard let selected else { return }
        let destinations = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : []
        let message = copyToPane ? "Copying to the local pane…" : "Downloading from \(provider)…"
        read(matching: (page.id, selected.id), message: message,
            { [weak self, weak browser, weak window] current in
                guard let self, let browser, let window else { return nil as RecoverableOperationResult? }
                let prepare: CloudDownloadPresentation.Prepare = { destination, operations, roots, access in
                    try await self.prepareSelectedDownload(selected, in: page, to: destination,
                        using: operations, roots: roots, access: access, confirming: current)
                }
                if copyToPane {
                    return try await CloudDownloadPresentation.copyToPane(named: selected.name, from: browser,
                        in: window, destinations: destinations, initialCloudRoots: initialCloudRoots,
                        current: current, preparing: prepare)
                }
                var fixture: (() -> URL?)?
                #if DEBUG
                if browser.isControlledVerification { fixture = downloadDestinationForVerification }
                #endif
                return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: provider,
                    from: browser, in: window, initialCloudRoots: initialCloudRoots, current: current,
                    chooseForVerification: fixture, preparing: prepare)
            }) { [weak self] result, _ in
                if let result {
                    self?.actionStatus = CloudDownloadPresentation.status(for: result, completed:
                        copyToPane ? "Copied to the local pane." : "Downloaded from \(provider).")
                }
            }
    }

    private func prepareSelectedDownload(_ item: WebDAVItem, in page: WebDAVFolderPage, to url: URL,
        using operations: RecoverableFileOperations, roots: [URL], access: any Sendable,
        observing parent: FileOperationSelection? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        let provider = root.provider.name
        return try await session.prepareDownload(item, in: page, to: url, using: operations, chosenCloudRoots: roots,
            retaining: access, observing: parent, stagingIn: transferStagingDirectory,
            receivedBytes: { @MainActor [weak self] received, total in
                guard current() else { return }
                self?.showDownloadProgress(received, total: total, message: "Downloading from \(provider)")
            }, confirming: current)
    }

    private func showDownloadProgress(_ received: Int, total: Int, message: String) {
        downloadProgress = .init(completed: received, total: total)
        actionStatus = "\(message) · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
        currentBrowser?.renderWebDAVStatus()
    }

    private var downloadGroup: CloudDownloadGroup<WebDAVItem>? {
        listing.downloadGroup(from: page?.items ?? [], maximumFileBytes: Int64(WebDAVSession.maximumStagedDownloadBytes),
            accepting: canDownloadItem)
    }

    @objc func createFolder() {
        guard canCreateFolder, let page, let browser = currentBrowser, let history = folderHistory,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let provider = root.provider.name
        read(message: "Creating a folder in \(provider)…", deliveringAfterStop: true, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let title = "New \(provider) Folder"
            let name: String?
            if let prompt = browser.operationNamePrompt {
                name = await prompt(title, "Untitled Folder")
            } else {
                let detail = page.folder.isRoot ? "Create an empty folder at the top of your \(provider) files."
                    : "Create an empty folder in \(page.folder.name)."
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Folder",
                    message: detail, initial: "Untitled Folder",
                    fieldLabel: "Folder name") { entry in
                        WebDAVSession.acceptsFolderName(entry) ? nil : "Enter a valid folder name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (WebDAVFolderCreationOutcome, WebDAVFolderPage?)? }
            guard current(), browser.isActiveCommandPane, self.canPresent(in: window) else { throw WebDAVFailure.changed }
            let outcome = try await session.createFolder(named: name, in: page, history: history) {
                current() && browser.isActiveCommandPane && self.canPresent(in: window) && self.page?.id == page.id
            }
            let updated: WebDAVFolderPage?
            if outcome.canRefreshFolder, current() {
                updated = try? await session.list(page.folder)
            } else { updated = nil }
            return (outcome, updated)
        }) { [weak self] result, _ in
            guard let self, let (outcome, updated) = result else { return }
            if let updated { apply(updated) }
            switch outcome {
            case .created:
                actionStatus = "Folder created in \(provider)." + (updated == nil ? " Refresh to see it." : "")
            case .createdWithLocalRecord:
                hasFolderActivity = true
                actionStatus = "Folder created. A local record remains in Folder Activity."
            case .acceptedByServer(let retained):
                hasFolderActivity = hasFolderActivity || retained
                actionStatus = "\(provider) accepted the request and a folder was visible at the chosen name."
                    + (retained ? " A local record remains in Folder Activity." : "")
                    + (updated == nil ? " Refresh to update the list." : "")
            case .nameInUse:
                actionStatus = WebDAVFailure.nameInUse.userMessage
            case .refusedWithLocalRecord:
                hasFolderActivity = true
                actionStatus = "Folder creation was refused. A local record remains in Folder Activity."
            case .needsReview:
                hasFolderActivity = true
                actionStatus = "The folder request is unconfirmed. Check Folder Activity before trying again."
            }
        }
    }

    @objc func uploadFileCopy() { prepareFileCopy(.upload(nil)) }
    @objc func uploadLocalFolder() { prepareLocalFolderUpload() }

    @discardableResult private func prepareLocalFolderUpload(_ offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard canUploadLocalFolder, let page, let folders = folderHistory, let copies = fileCopyHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return false }
        let provider = page.folder.provider.name
        let title = uploadFolderTitle
        let originalRoots = browser.chosenCloudRoots
        read(message: offer == nil ? "Choosing a local folder to upload…" : "Checking the dropped folder…",
            trackingCopy: true, deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (NextcloudFolderUploadReport, WebDAVFolderPage?)? in
                guard let self, let browser, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
                let chosen = if let offer { offer.urls.first } else { await chooseUploadFolder(in: window) }
                guard let url = chosen else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && self.canPresentCopy(in: window) && !browser.isReadOnlyFileSession
                        && offer?.isCurrent != false
                        && !KnownCloudLocation.contains(url, including: originalRoots + browser.chosenCloudRoots)
                }
                guard admit() else { throw WebDAVFailure.localUploadUnavailable }
                let lease = try await FolderAccessLease.acquireWithoutMaterializing(url)
                guard admit() else { throw WebDAVFailure.changed }
                let source = try await NextcloudUploadFolder.observe(lease.url, excluding: originalRoots + browser.chosenCloudRoots,
                    retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
                guard admit() else { throw WebDAVFailure.changed }
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, source.name) }
                else {
                    let list = source.entryPaths.map { $0.count > 100 ? String($0.prefix(100)) + "…" : $0 }.joined(separator: "\n")
                    let detail = list.isEmpty ? "Create an empty folder using an unused name." :
                        "Create a new folder using an unused name, then upload these items. If stopped, completed items stay in \(provider).\n\n" + list
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Upload Folder", message: detail,
                        initial: source.name, fieldLabel: "Folder name") {
                            WebDAVSession.acceptsFolderName($0) ? nil : "Enter a valid folder name."
                        }.choose(in: window)
                }
                guard let name else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                actionStatus = "Creating the new \(provider) folder…"
                browser.renderWebDAVStatus()
                let result = try await session.uploadLocalFolder(source, named: name, in: page,
                    excluding: originalRoots + browser.chosenCloudRoots, folders: folders, copies: copies, confirming: admit,
                    reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        downloadProgress = .init(completed: completed, total: total)
                        actionStatus = "Uploading \(completed + 1) of \(total) items to \(provider)…"
                        browser.renderWebDAVStatus()
                    })
                let refresh = result.contents != nil && current() ? try? await session.list(page.folder) : nil
                return (result, refresh)
            }) { [weak self] reply, _ in
                guard let self, let (result, refreshed) = reply else { return }
                if let refreshed { apply(refreshed) }
                if result.folder == .createdWithLocalRecord || result.folder == .refusedWithLocalRecord || result.folder == .needsReview {
                    hasFolderActivity = true
                }
                if let contents = result.contents {
                    let feedback = CloudUploadPresentation.message(for: contents, reviewName: result.needsSubfolderReview ? "Folder Activity" : "Copy Activity")
                    if result.needsSubfolderReview { hasFolderActivity = hasFolderActivity || feedback.review }
                    else { hasCopyActivity = hasCopyActivity || feedback.review }
                    actionStatus = contents.stop == nil ? "Uploaded the folder to \(provider)." : "Folder created. " + feedback.message
                } else {
                    actionStatus = result.folder == .nameInUse ? WebDAVFailure.nameInUse.userMessage :
                        "Check Folder Activity before trying this folder again."
                }
            }
        return true
    }

    private func chooseUploadFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadFolderForVerification }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
            message: "Choose a local folder with up to eight files of 4 MiB each and four subfolders across two levels.")
    }
    @objc func createTextFile() { prepareFileCopy(.emptyText) }
    @objc func duplicateSelection() {
        guard canDuplicateSelection, let selected else { return }
        if selected.isFolder { duplicateFolder(selected) }
        else { prepareFileCopy(.duplicate(selected)) }
    }

    private func duplicateFolder(_ item: WebDAVItem) {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window, canPresentCopy(in: window),
              let folders = folderHistory, let copies = fileCopyHistory else { return }
        let selected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        typealias Result = (name: String, report: NextcloudFolderUploadReport, refreshed: WebDAVFolderPage?)
        read(matching: (page.id, item.id), message: "Checking the Nextcloud folder…", trackingCopy: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> Result? in
            guard let self, let browser, let window else { throw WebDAVFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selected() && canPresentCopy(in: window)
            }
            let source = try await session.nextcloudFolderDuplicationSource(item, in: page)
            guard maySend() else { throw WebDAVFailure.changed }
            let title = "Duplicate Nextcloud Folder"
            let proposed = source.name + " Copy"
            let initial = WebDAVSession.acceptsFolderName(proposed) ? proposed : "Folder Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let summary = CloudDownloadPresentation.folderSummary(files: source.fileCount, folders: source.folderCount, bytes: source.logicalBytes)
                name = await NativeTextInputSheet(title: title, confirmTitle: "Duplicate",
                    message: "Create a new folder here. \(summary). Completed items stay in Nextcloud if the copy stops.",
                    initial: initial, fieldLabel: "New folder name") {
                        WebDAVSession.acceptsUnusedSiblingName($0, differingFrom: source.name) ? nil : "Enter a different folder name."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard maySend() else { throw WebDAVFailure.changed }
            let result = try await session.copyFolderFromNextcloud(source, named: name, in: page, folders: folders, copies: copies,
                confirming: maySend, reporting: { [weak self, weak browser] completed, total in
                    guard maySend(), let self, let browser else { return }
                    self.downloadProgress = .init(completed: completed, total: total)
                    self.actionStatus = "Duplicating item \(completed + 1) of \(total)…"
                    browser.renderWebDAVStatus()
                })
            let created = result.folder == .created || result.folder == .createdWithLocalRecord
            let updated = created && current() ? try? await session.list(page.folder) : nil
            return (name, result, updated)
        }) { [weak self] settlement, _ in
            guard let self, let (name, report, updated) = settlement else { return }
            if let updated { apply(updated, selecting: updated.survivingSelection([item.id], from: page)) }
            let feedback = Self.folderCopyFeedback(report)
            hasFolderActivity = hasFolderActivity || feedback.folderReview
            hasCopyActivity = hasCopyActivity || feedback.fileReview
            actionStatus = report.contents.map({ $0.stop == nil }) == true ? "Duplicated as “\(name)”." : feedback.message
        }
    }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let browser = currentBrowser else { return }
        let single = root.provider == .standard
        guard let offer = browser.captureLocalCopyOffer(upTo: single ? 1 : CloudUploadGroupReport.maximumFiles) else {
            actionStatus = single ? "Copy one local file to upload here." : "Copy up to eight local files to upload here."
            browser.renderWebDAVStatus()
            return
        }
        prepareFileCopy(.upload(offer))
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard canReceiveLocalPaneFiles(offer.urls.count), page?.id == pageID, offer.isCurrent else { return false }
        return prepareFileCopy(.upload(offer))
    }

    private func validateDrop(_ info: NSDraggingInfo) -> Bool {
        checkedDriveDrop = nil
        checkedStandardDrop = nil
        if let offer = RemoteDownloadDrag.capture(info) {
            guard letsDriveCopyDrop(info), let page,
                  offer.allowsUniversalTransfer(to: self, intoFolderRow: nil) else { return false }
            checkedDriveDrop = (offer.token, page.id)
            return true
        }
        if root.provider == .standard {
            guard let page, let browser = currentBrowser, let source = checkedLocalDrop(info) else { return false }
            checkedStandardDrop = (source.key, page.id, browser.locationVisitID)
            return true
        }
        return checkedLocalDrop(info) != nil
    }

    private func acceptDrop(_ info: NSDraggingInfo) -> Bool {
        let proposal = checkedDriveDrop
        checkedDriveDrop = nil
        if let proposal {
            guard letsDriveCopyDrop(info), let offer = RemoteDownloadDrag.capture(info),
                  offer.token == proposal.token, page?.id == proposal.page else { return false }
            return offer.admitUniversalTransfer(to: self, intoFolderRow: nil) { [weak self] msg in
                self?.actionStatus = msg
                self?.currentBrowser?.renderWebDAVStatus()
            }
        }
        if root.provider == .standard {
            let stdProposal = checkedStandardDrop
            checkedStandardDrop = nil
            guard let stdProposal, stdProposal.page == page?.id, stdProposal.visit == currentBrowser?.locationVisitID,
                  checkedLocalDrop(info)?.key == stdProposal.source else { return false }
            return acceptLocalDrop(info)
        }
        guard RemoteDownloadDrag.capture(info) == nil else { return false }
        return acceptLocalDrop(info)
    }

    private func letsDriveCopyDrop(_ info: NSDraggingInfo) -> Bool {
        BrowserDragDropController.operation(internalSource: false, sameFileSystem: false, modifiers: NSEvent.modifierFlags,
            allowed: info.draggingSourceOperationMask, controlAliases: table.behavior.controlAliasesEnabled) == .copy
    }

    private func checkedLocalDrop(_ dragging: NSDraggingInfo) -> LocalFileDropSource? {
        let single = root.provider == .standard
        guard canReceiveFileCopy || canReceiveLocalFolder || canReceiveStandardFile,
              !single || RemoteDownloadDrag.capture(dragging) == nil,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentCopy(in: window, requiresActivePane: false), let source = BrowserDragDropController.captureLocalFileCopies(dragging,
                upTo: single ? 1 : CloudUploadGroupReport.maximumFiles,
                excluding: browser.chosenCloudRoots, controlAliases: table.behavior.controlAliasesEnabled,
                allowingSingleFolder: canReceiveLocalFolder),
              source.urls.first?.hasDirectoryPath == true || canReceiveFileCopy || canReceiveStandardFile,
              !acceptedDrops.contains(source.key) else { return nil }
        return source
    }

    private func acceptLocalDrop(_ dragging: NSDraggingInfo) -> Bool {
        guard let source = checkedLocalDrop(dragging), let browser = currentBrowser else { return false }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        let accepted = source.urls.first?.hasDirectoryPath == true ? prepareLocalFolderUpload(offer) : prepareFileCopy(.upload(offer))
        guard accepted else { return false }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    var transferProviderID: String { "webdav:\(root.connectionID.uuidString)" }
    var transferProviderName: String { root.provider.name }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        actionStatus = nil
        currentBrowser?.renderWebDAVStatus()
    }

    func canExportSelectedItems() -> RemoteTransferDescriptor? {
        guard let page else { return nil }
        let items = listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0] : nil }
            .filter { !$0.isFolder }
        guard !items.isEmpty else { return nil }
        return RemoteTransferDescriptor(providerName: transferProviderName, itemCount: items.count, includesFolders: false)
    }

    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL] {
        guard let page else { return [] }
        let items = listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0] : nil }
            .filter { !$0.isFolder }
        var staged: [URL] = []
        for item in items {
            progress("Staging “\(item.name)” from \(transferProviderName)…")
            let data = try await session.readPreviewBytes(item, in: page)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        guard fileCount > 0, !includesFolders else { return false }
        if root.provider == .standard {
            return fileCount == 1 && canReceiveStandardFile
        }
        return canReceiveFileCopy
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard !urls.isEmpty, canAcceptStagedTransfer(fileCount: urls.count, includesFolders: false, intoFolderRow: intoFolderRow) else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        guard prepareFileCopy(.upload(offer), fromStagedTransfer: true) else { return false }
        let activeTask = request?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    @discardableResult private func prepareFileCopy(_ copy: FileCopyRequest, fromStagedTransfer: Bool = false) -> Bool {
        let allowed = switch copy {
        case .duplicate(let item): canDuplicateSelection && selected?.id == item.id
        case .upload: fromStagedTransfer ? (canReceiveFileCopy || canReceiveStandardFile) : canUploadLocalFile
        case .emptyText: canCreateEmptyTextFile
        }
        guard allowed, let history = fileCopyHistory, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let presentable = fromStagedTransfer
            ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
            : canPresentCopy(in: window)
        guard presentable else { return false }
        let initialRoots = browser.chosenCloudRoots
        let revision = listing.selectionRevision
        let provider = page.folder.provider
        let classicUpload = provider == .ownCloudServer
        let standardUpload = provider == .standard
        let title = copy.title(for: provider)
        typealias Result = CloudUploadPresentation.Result<(WebDAVFileCopyOutcome, String), WebDAVFolderPage>
        read(message: "Preparing the \(provider.name) copy…", trackingCopy: true, deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> Result? in
                guard let self, let browser, let window else { throw WebDAVFailure.changed }
                let files: [URL], offer: BrowserLocalCopyOffer?, original: WebDAVItem?
                switch copy {
                case .upload(let offered):
                    offer = offered
                    original = nil
                    try offer?.requireCurrent()
                    let selected = if let offer { offer.urls } else { await chooseUpload(in: window, provider: provider) }
                    guard let selected else { return nil }
                    let limit = classicUpload || standardUpload ? 1 : CloudUploadGroupReport.maximumFiles
                    guard (1...limit).contains(selected.count), Set(selected).count == selected.count
                    else { throw WebDAVFailure.invalidUploadGroup }
                    files = selected
                case .emptyText:
                    offer = nil
                    original = nil
                    files = []
                case .duplicate(let item):
                    offer = nil
                    original = item
                    files = []
                }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && canPresentCopy(in: window) && !browser.isReadOnlyFileSession
                        && offer?.isCurrent != false
                        && !files.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) })
                        && (original == nil || self.selected?.id == original?.id && self.listing.selectionRevision == revision)
                }
                let staging = files.count == 1 && !standardUpload ? transferStagingDirectory : nil
                let sources: [NextcloudUploadSource]
                if case .upload = copy {
                    sources = try await CloudUploadPresentation.observe(files, from: offer, in: browser,
                        excluding: initialRoots, whileCurrent: admit) { url, roots, access, selection, row in
                            try await NextcloudUploadSource.observe(url, excluding: roots, retaining: access, matching: selection,
                                listedRow: row, allowingChunked: staging != nil)
                        }
                    guard !sources.isEmpty else { throw WebDAVFailure.localUploadUnavailable }
                    if classicUpload, let source = sources.first {
                        let maximum = staging == nil ? WebDAVSession.maximumOwnCloudUploadBytes : WebDAVSession.maximumOwnCloudSingleUploadBytes
                        guard (1...maximum).contains(source.byteCount) else { throw WebDAVFailure.responseLimit }
                    }
                    if standardUpload, let source = sources.first, source.byteCount > WebDAVSession.maximumStandardRootUploadBytes {
                        throw WebDAVFailure.responseLimit
                    }
                } else { sources = [] }
                guard admit() else { throw WebDAVFailure.changed }
                let whereTo = page.folder.isRoot ? "your \(provider.name) files" : "“\(page.folder.name)”"
                if sources.count > 1 {
                    guard sources.allSatisfy({ $0.byteCount <= CloudUploadGroupReport.maximumFileBytes }) else {
                        throw WebDAVFailure.invalidUploadGroup
                    }
                    guard await CloudUploadPresentation.review(sources.map(\.name), bytes: sources.map(\.byteCount),
                        destination: whereTo, in: browser, window: window,
                        connectionKey: connectionPreferenceKey) else { return nil }
                    try offer?.requireCurrent()
                    guard admit() else { throw WebDAVFailure.changed }
                    let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                    let report = try await session.uploadFileCopies(sources, in: page, excluding: roots, history: history,
                        confirming: admit, reporting: { [weak self, weak browser] completed, total in
                            guard let self, let browser, admit() else { return }
                            downloadProgress = .init(completed: completed, total: total)
                            actionStatus = "Uploading \(completed + 1) of \(total) files to Nextcloud…"
                            browser.renderWebDAVStatus()
                        })
                    let refreshed = report.verified > 0 && current() ? try? await session.list(page.folder) : nil
                    return .group(report, refreshed)
                }
                let source = sources.first
                let initial = original.map { Self.suggestedCopyName($0.name, fallback: "Copy") } ?? source?.name ?? FilenamePrompt.newFileDefaultName
                let name: String?
                if case .upload = copy {
                    let hasConflict = source.map { s in page.items.contains { $0.name.caseInsensitiveCompare(s.name) == .orderedSame } } ?? false
                    name = await CloudUploadPresentation.resolveSingleUploadName(
                        suggestedName: initial,
                        title: title,
                        detail: "Create a new file in \(whereTo) using an unused name.",
                        fieldLabel: "Filename",
                        confirmTitle: "Upload Copy",
                        in: browser,
                        window: window,
                        connectionKey: connectionPreferenceKey,
                        hasConflict: hasConflict,
                        acceptsName: WebDAVSession.acceptsFileCopyName
                    )
                } else if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
                else {
                    let message = "Create a new file in \(whereTo) using an unused name." + (source == nil && original == nil ? " " + FilenamePrompt.newFileInstructions : "")
                    let confirm = switch copy {
                    case .upload: "Upload Copy"
                    case .duplicate: "Duplicate"
                    case .emptyText: "Create File"
                    }
                    name = await NativeTextInputSheet(title: title, confirmTitle: confirm,
                        message: message, initial: initial, fieldLabel: "Filename") { value in
                            switch copy {
                            case .upload, .emptyText: WebDAVSession.acceptsFileCopyName(value) ? nil : "Enter a valid filename."
                            case .duplicate(let item):
                                WebDAVSession.acceptsUnusedSiblingName(value, differingFrom: item.name) ? nil : "Enter a different filename."
                            }
                        }.choose(in: window)
                }
                guard let name else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                let bufferedLimit = classicUpload ? WebDAVSession.maximumOwnCloudUploadBytes : NextcloudUploadSource.maximumBytes
                let needsStaging = source.map { $0.byteCount > bufferedLimit } == true
                actionStatus = switch copy {
                case .upload: needsStaging ? "Preparing the local file for upload…" : "Uploading one checked copy…"
                case .emptyText: "Creating the empty text file…"
                case .duplicate: "Checking the file and its duplicate…"
                }
                if let source, classicUpload || source.byteCount > NextcloudUploadSource.maximumBytes {
                    downloadProgress = .init(completed: 0, total: source.byteCount)
                } else if source != nil || original != nil { downloadProgress = .init(completed: 0, total: 1) }
                browser.renderWebDAVStatus()
                let outcome: WebDAVFileCopyOutcome
                if let source {
                    let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                    outcome = try await session.uploadFileCopy(source, named: name, in: page, excluding: roots, history: history,
                        stagingIn: staging, reporting: { [weak self, weak browser] sent, total in
                            guard let self, let browser, admit() else { return }
                            downloadProgress = .init(completed: sent, total: total)
                            if sent == total { actionStatus = "Finishing and checking the \(provider.name) upload…" }
                            else if needsStaging { actionStatus = "Uploading to \(provider.name)…" }
                            browser.renderWebDAVStatus()
                        }, confirming: admit)
                } else if let original {
                    outcome = try await session.duplicateFile(original, named: name, in: page, history: history, confirming: admit)
                } else {
                    outcome = try await session.createEmptyTextFile(named: name, in: page, history: history, confirming: admit)
                }
                let created = outcome == .created || outcome == .createdWithLocalRecord
                let refreshed = created && current() ? try? await session.list(page.folder) : nil
                return .single((outcome, name), refreshed)
            }) { [weak self] result, _ in
                guard let self, let result else { return }
                let refreshed = switch result {
                case .single(_, let page), .group(_, let page): page
                }
                if let refreshed {
                    let surviving = Set(listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0].id : nil })
                    apply(refreshed, selecting: refreshed.survivingSelection(surviving, from: page))
                }
                if case .group(let report, _) = result {
                    let feedback = CloudUploadPresentation.message(for: report, reviewName: "Copy Activity")
                    hasCopyActivity = hasCopyActivity || feedback.review
                    actionStatus = feedback.message
                    return
                }
                guard case .single(let (outcome, name), _) = result else { return }
                switch outcome {
                case .created:
                    let verb = switch copy {
                    case .upload: "Uploaded"
                    case .emptyText: "Created"
                    case .duplicate: "Duplicated as"
                    }
                    actionStatus = "\(verb) “\(name)”." + (refreshed == nil ? " Refresh to see it." : "")
                case .createdWithLocalRecord:
                    hasCopyActivity = true
                    actionStatus = "Created “\(name)”. A local record remains in Copy Activity."
                case .stoppedWithLocalRecord, .needsReview:
                    hasCopyActivity = true
                    actionStatus = "Check Copy Activity before using this name again."
                }
            }
        return true
    }

    private func chooseUpload(in window: NSWindow, provider: WebDAVProvider) async -> [URL]? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadSourceForVerification.map { [$0] } }
        #endif
        if provider == .standard {
            return await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose File",
                message: "Choose one local file up to 4 MiB.", allowsMultiple: false)
        }
        if provider == .ownCloudServer {
            let maximum = transferStagingDirectory == nil ? WebDAVSession.maximumOwnCloudUploadBytes : WebDAVSession.maximumOwnCloudSingleUploadBytes
            return await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose File",
                message: "Choose one nonempty local file up to \(maximum >> 20) MiB.", allowsMultiple: false)
        }
        let singleLimit = transferStagingDirectory == nil ? NextcloudUploadSource.maximumBytes : NextcloudUploadSource.maximumSingleFileBytes
        return await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose Files",
            message: "Choose one local file up to \(singleLimit >> 20) MiB, or up to eight of 4 MiB each.", allowsMultiple: true)
    }

    @objc func reviewCopies() {
        guard canReviewCopies, let page, let history = fileCopyHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        let provider = page.folder.provider
        read(message: "Opening Copy Activity…", { [weak self, weak window, session] current -> (Bool, String?)? in
            let records = try await session.pendingFileCopies(in: page, history: history)
            guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            if records.isEmpty { return (false, "There are no locally recorded \(provider.name) copies here.") }
            let choice = await CloudActivitySheet.choose(title: "\(provider.name) Copy Activity", names: records.map(\.displayName), in: window)
            guard let choice else { return (true, nil) }
            guard current(), canPresentCopy(in: window), records.indices.contains(choice.index) else { throw WebDAVFailure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                try await session.clearFileCopy(record, in: page, history: history)
                return (records.count > 1, "Local record cleared.")
            }
            let state = try await session.checkFileCopy(record, in: page, history: history)
            let status = switch state {
            case .matchingBytes: "The file now has the expected bytes. The original copy request is still unconfirmed."
            case .otherItem: "Another item or different bytes use this name."
            case .nameVacant: "No item was visible at the recorded name during this check."
            case .parentNotOpen: "Open the folder named in the record before checking the file."
            }
            return (true, status)
        }) { [weak self] result, _ in
            guard let self, let (hasRecords, message) = result else { return }
            hasCopyActivity = hasRecords
            actionStatus = message
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    @objc func quickLookSelection() {
        guard let selected, !selected.isFolder, let page, let browser = currentBrowser else { return }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "webdav:\(root.connectionID.uuidString):\(selected.id.uuidString):\(selected.modifiedAt?.timeIntervalSince1970 ?? 0)"
        read(message: "Preparing Quick Look for “\(selected.name)”…", { [session] _ in
            try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: selected.name) {
                try await session.readPreviewBytes(selected, in: page)
            }
        }) { [weak browser] url, _ in
            guard let browser else { return }
            browser.quickLook.previewStagedURL(url)
        }
    }

    @objc func renameSelection() {
        guard canRenameSelection, let selected, let page, let history = renameHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        let revision = listing.selectionRevision
        let provider = root.provider
        read(message: "Preparing the \(provider.name) rename…", deliveringAfterStop: true,
            { [weak self, weak window, weak browser, session] current -> (WebDAVFileRenameOutcome, WebDAVFolderPage?, String)? in
                guard let self, let browser, let window else { throw WebDAVFailure.changed }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && self.selected?.id == selected.id
                        && self.listing.selectionRevision == revision && self.canPresentCopy(in: window) && !browser.isReadOnlyFileSession
                }
                guard admit() else { throw WebDAVFailure.changed }
                let title = "Rename \(provider.name) File"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, selected.name) }
                else if !browser.isControlledVerification, table.selectedRow >= 0 {
                    let proposed = await inlineRename.prompt(in: table, row: table.selectedRow, currentName: selected.name, isFolder: selected.isFolder)
                    if let proposed, WebDAVSession.acceptsUnusedSiblingName(proposed, differingFrom: selected.name) {
                        name = proposed
                    } else {
                        name = nil
                    }
                } else {
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Rename", message: "Choose an unused name in this folder.",
                        initial: selected.name, fieldLabel: "Filename") { name in
                            WebDAVSession.acceptsUnusedSiblingName(name, differingFrom: selected.name) ? nil : "Enter a different filename."
                        }.choose(in: window)
                }
                guard let name, name != selected.name else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                actionStatus = "Renaming the selected \(provider.name) file…"
                browser.renderWebDAVStatus()
                let outcome = try await session.renameFile(selected, to: name, in: page, history: history, confirming: admit)
                let renamed = outcome == .renamed || outcome == .renamedWithLocalRecord
                let refreshed = renamed && current() ? try? await session.list(page.folder) : nil
                return (outcome, refreshed, name)
            }) { [weak self] result, _ in
                guard let self, let (outcome, refreshed, name) = result else { return }
                if let refreshed {
                    let oldSelection = Set(listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0].id : nil })
                    let renamed = refreshed.items.first { $0.matchesRenamedFile(selected, named: name, on: provider) }
                    let selection = listing.selectionRevision == revision ? Set(renamed.map { [$0.id] } ?? [])
                        : refreshed.survivingSelection(oldSelection, from: page)
                    apply(refreshed, selecting: selection)
                }
                switch outcome {
                case .renamed: actionStatus = "Renamed to “\(name)”." + (refreshed == nil ? " Refresh to see it." : "")
                case .renamedWithLocalRecord:
                    hasRenameActivity = true
                    actionStatus = "Renamed to “\(name)”. A local record remains in File Change Activity."
                case .stoppedWithLocalRecord, .needsReview:
                    hasRenameActivity = true
                    actionStatus = "Check File Change Activity before using either name again."
                }
            }
    }

    @objc func moveToWebDAVPane() {
        guard canMoveToWebDAVPane, let selected, let page, let history = renameHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let provider = page.folder.provider.name
        let destinations = Self.moveDestinations(for: selected, from: page, browser: browser, in: window)
        let selectedNow = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(matching: (page.id, selected.id), message: "Preparing the \(provider) move…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (WebDAVFileRenameOutcome, WebDAVFolderPage?, CopyDestination)? in
                guard let self, let browser, let window, current(), selectedNow(), canPresentCopy(in: window) else { return nil }
                guard let destination = await CopyDestination.choose(destinations, title: "Move to \(provider) Pane", in: window) else { return nil }
                let admit: @MainActor @Sendable () -> Bool = {
                    current() && selectedNow() && self.canPresentCopy(in: window) && !browser.isReadOnlyFileSession
                        && Self.moveReceiver(destination, from: browser, in: window) != nil
                }
                guard admit() else { throw WebDAVFailure.changed }
                let review = NSAlert()
                review.messageText = "Move File to \(provider) Pane?"
                review.informativeText = "Move “\(selected.name)” to \(destination.title) under the same name. Traverse checks that both locations are owned and unshared before moving. \(provider) controls access to the file."
                review.addButton(withTitle: "Move File")
                review.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                let answer = await withTaskCancellationHandler {
                    await review.beginSheetModal(for: window)
                } onCancel: {
                    Task { @MainActor in
                        if window.attachedSheet === review.window { window.endSheet(review.window, returnCode: .cancel) }
                    }
                }
                guard answer == .alertFirstButtonReturn else { return nil }
                guard admit() else { throw WebDAVFailure.changed }
                actionStatus = "Moving the selected \(provider) file…"
                browser.renderWebDAVStatus()
                let outcome = try await session.moveFile(selected, in: page, to: destination.page, history: history, confirming: admit)
                let followed = outcome == .renamed || outcome == .renamedWithLocalRecord
                let refreshed = followed && current() ? try? await session.list(page.folder) : nil
                return (outcome, refreshed, destination)
            }) { [weak self, weak window] result, browser in
                guard let self, let window, let (outcome, refreshed, destination) = result else { return }
                if let refreshed { apply(refreshed) }
                let peer = Self.moveReceiver(destination, from: browser, in: window)
                switch outcome {
                case .renamed, .renamedWithLocalRecord:
                    if outcome == .renamedWithLocalRecord { hasRenameActivity = true }
                    peer?.refresh()
                    let note = outcome == .renamedWithLocalRecord ? " A local record remains in File Change Activity." : ""
                    actionStatus = "Moved “\(selected.name)” to the other \(provider) folder." + note
                case .stoppedWithLocalRecord, .needsReview:
                    hasRenameActivity = true
                    peer?.checkLocalActivity()
                    actionStatus = "Check File Change Activity before trying this move again."
                }
            }
    }

    @objc func reviewRenames() {
        guard canReviewRenames, let page, let history = renameHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        let provider = root.provider.name
        read(message: "Opening File Change Activity…", { [weak self, weak window, session] current -> (Bool, String?)? in
            let records = try await session.pendingFileRenames(in: page, history: history)
            guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            if records.isEmpty { return (false, "There are no locally recorded file changes for \(provider) here.") }
            let choice = await CloudActivitySheet.choose(title: "\(provider) File Change Activity", names: records.map(\.displayName), in: window)
            guard let choice else { return (true, nil) }
            guard current(), canPresentCopy(in: window), records.indices.contains(choice.index) else { throw WebDAVFailure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                try await session.clearFileRename(record, in: page, history: history)
                return (records.count > 1, "Local record cleared.")
            }
            let state = try await session.checkFileRename(record, in: page, history: history)
            let notice = switch state {
            case .originalVisible: record.isMove ? "The checked file is visible in its original folder." : "The checked file is visible under its previous name."
            case .newNameVisible: record.isMove ? "The checked file is visible in the receiving folder." : "The checked file is visible under its new name."
            case .changed: "The server’s current items could not be matched to this record."
            case .parentNotOpen: "Open a folder named in the record before checking the file."
            }
            return (true, notice)
        }) { [weak self] result, _ in
            guard let self, let (hasRecords, message) = result else { return }
            hasRenameActivity = hasRecords
            actionStatus = message
        }
    }

    @objc func reviewOriginalSaves() {
        guard canReviewOriginalSaves, let page, let history = originalSaveHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentCopy(in: window) else { return }
        read(message: "Opening Original Save Activity…", { [weak self, weak window, session] current -> (Bool, String?)? in
            let records = try await session.pendingOriginalSaves(in: page, history: history)
            guard let self, let window, current(), canPresentCopy(in: window) else { throw WebDAVFailure.changed }
            if records.isEmpty { return (false, "There are no locally recorded original saves here.") }
            let choice = await CloudActivitySheet.choose(title: "\(root.provider.name) Original Save Activity", names: records.map(\.displayName),
                message: "Check the original’s current contents and lock, or clear Traverse’s local record after resolving the result.",
                checkTitle: "Check Original", in: window)
            guard let choice else { return (true, nil) }
            guard current(), canPresentCopy(in: window), records.indices.contains(choice.index) else { throw WebDAVFailure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                try await session.clearOriginalSave(record, in: page, history: history)
                return (records.count > 1, "Local record cleared.")
            }
            let state = try await session.checkOriginalSave(record, in: page, history: history)
            let notice = switch state {
            case .matchesDraft:
                record.isVersionRestore ? "The unlocked original matches the selected earlier version." : "The unlocked original currently matches the submitted draft."
            case .matchesOpenedVersion:
                record.isVersionRestore ? "The unlocked original matches the pre-restore version." : "The unlocked original currently matches the version opened in the editor."
            case .locked: "\(root.provider.name) currently reports a lock on the original."
            case .changed: "The current original could not be matched to this save."
            case .parentNotOpen: "Open the folder named in the record to check the original."
            }
            return (true, notice)
        }) { [weak self] result, _ in
            guard let self, let (hasRecords, message) = result else { return }
            hasOriginalSaveActivity = hasRecords
            actionStatus = message
        }
    }

    @objc func reviewFolderActivity() {
        guard canReviewFolderActivity, let page, let browser = currentBrowser, let history = folderHistory,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        read(message: "Opening Folder Activity…", { [weak self, weak browser, weak window, session] current in
            let activity = try await session.pendingFolderReviews(in: page, history: history)
            guard let self, let browser, let window, current(), self.canPresent(in: window),
                  browser.isActiveCommandPane else { throw WebDAVFailure.changed }
            if activity.isEmpty { return (false, "There are no locally recorded folder requests.") }
            let selected = await CloudActivitySheet.choose(title: "Folder Activity", names: activity.map(\.displayName), in: window)
            guard let selected, current(), self.canPresent(in: window), browser.isActiveCommandPane,
                  self.page?.id == page.id else {
                return (true, "")
            }
            let record = activity[selected.index]
            if selected.action == .clear {
                try await session.forgetFolderReview(record, in: page, history: history)
                return (activity.count > 1, "Local record cleared.")
            }
            let state = try await session.verifyFolderReview(record, in: page, history: history)
            guard current(), self.canPresent(in: window), browser.isActiveCommandPane,
                  self.page?.id == page.id else { throw WebDAVFailure.changed }
            let observed: String = switch state {
            case .folderVisible: "A folder currently uses this name."
            case .fileVisible: "A file currently uses this name."
            case .nameVacant: "The server did not report an item at this name."
            case .parentNotOpen:
                page.folder.provider == .standard ? "The server did not confirm the recorded collection."
                    : "Open the folder named in this record before checking it."
            }
            return (true, observed + " The original request is still unconfirmed.")
        }) { [weak self] report, _ in
            self?.hasFolderActivity = report.0
            self?.actionStatus = report.1.isEmpty ? nil : report.1
        }
    }

    private func canPresent(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil, currentBrowser?.viewIfLoaded?.window === window else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, folderHistoryForVerification != nil { return true }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private func apply(_ page: WebDAVFolderPage, selecting itemIDs: Set<UUID> = []) {
        if self.page?.id != page.id { unconfirmedCommentPosts.removeAll() }
        self.page = page
        favoriteAwaitingRefresh = nil
        storageStatus = nil
        failure = nil
        table.setAccessibilityLabel(page.folder.isTrash ? "Items in \(root.provider.name) Trash" : "Files in the current \(root.provider.name) folder")
        listing.show(page.items.map { item in
            let parents = item.containingFolderNames
            let location = if page.folder.isTrash { item.originalLocation }
                else if page.folder.isFavorites || page.folder.isSearch {
                    parents.isEmpty ? root.provider.name : parents.joined(separator: " › ")
                }
                else { nil as String? }
            return .init(name: item.name, isFolder: item.isFolder, byteCount: item.byteCount,
                modifiedAt: page.folder.isTrash ? item.deletedAt : item.modifiedAt, location: location)
        }, in: .webDAV(page.folder), locationTitle: page.folder.isTrash ? "Original Location"
            : page.folder.isFavorites || page.folder.isSearch ? "Folder" : nil,
           dateTitle: page.folder.isTrash ? "Date Deleted" : "Date Modified")
        if !itemIDs.isEmpty {
            listing.selectSourceIndices(Set(page.items.indices.filter { itemIDs.contains(page.items[$0].id) }))
        }
        currentBrowser?.updateNavigation()
        currentBrowser?.renderWebDAVStatus()
        currentBrowser?.refreshCloudStorageLocations()
        checkLocalActivity()
    }

    func checkLocalActivity() {
        guard isConnected, let page, let browser = currentBrowser else { return }
        let folders = folderHistory, copies = fileCopyHistory, renames = renameHistory, originalSaves = originalSaveHistory
        let restores = ownCloudRestoreHistory
        guard folders != nil || copies != nil || renames != nil || originalSaves != nil || restores != nil else { return }
        let prior = activityRead?.task
        prior?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let task = Task { [weak self, weak browser, session] in
            defer { if self?.activityRead?.id == id { self?.activityRead = nil } }
            await prior?.value
            guard !Task.isCancelled else { return }
            // These inventories read independent private records. One store
            // being unavailable must not hide the others or start a request.
            let folderRecords: [WebDAVFolderReview]? = if let folders {
                try? await session.pendingFolderReviews(in: page, history: folders)
            } else { nil }
            let copyRecords: [WebDAVFileCopyReview]? = if let copies {
                try? await session.pendingFileCopies(in: page, history: copies)
            } else { nil }
            let renameRecords: [WebDAVFileRenameReview]? = if let renames {
                try? await session.pendingFileRenames(in: page, history: renames)
            } else { nil }
            let originalRecords: [WebDAVOriginalSaveReview]? = if let originalSaves {
                try? await session.pendingOriginalSaves(in: page, history: originalSaves)
            } else { nil }
            let restoreRecords: [OwnCloudTrashRestoreReview]? = if let restores {
                try? await session.pendingOwnCloudTrashRestores(in: page, history: restores)
            } else { nil }
            guard let self, let browser, currentBrowser === browser, browser.activeID == tab, browser.locationVisitID == visit,
                  self.page?.id == page.id, activityRead?.id == id, request == nil, !Task.isCancelled else { return }
            if let folderRecords { hasFolderActivity = !folderRecords.isEmpty }
            if let copyRecords { hasCopyActivity = !copyRecords.isEmpty }
            if let renameRecords { hasRenameActivity = !renameRecords.isEmpty }
            if let originalRecords { hasOriginalSaveActivity = !originalRecords.isEmpty }
            if let restoreRecords { hasOwnCloudRestoreActivity = !restoreRecords.isEmpty }
            activityUnavailable = folders != nil && folderRecords == nil || copies != nil && copyRecords == nil
                || renames != nil && renameRecords == nil || originalSaves != nil && originalRecords == nil
                || restores != nil && restoreRecords == nil
            browser.renderWebDAVStatus()
        }
        activityRead = (id, task)
    }

    @objc func showProperties() {
        guard canShowProperties, let item = selected, let window = currentBrowser?.viewIfLoaded?.window,
              window.isKeyWindow, window.attachedSheet == nil else { return }
        let deletion = item.deletedAt?.formatted(date: .abbreviated, time: .shortened)
        let detail = [root.provider.name + (item.isFolder ? " folder" : " file"),
                      item.isFavorite == true ? "Favorite" : nil,
                      item.byteCount.map(FileSizeText.string),
                      deletion.map { "Deleted " + $0 },
                      item.originalLocation.map { "Original location · " + $0 },
                      item.modifiedAt?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }
        let alert = NSAlert()
        alert.messageText = item.name
        alert.informativeText = detail.joined(separator: "\n")
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }

    @objc private func disconnectSelection() { ApplicationWebDAV.shared.disconnect(self) }
    @objc private func reconnectSelection() {
        guard let browser = currentBrowser else { return }
        if reconnectIdentity.canReopenSameAccount { ApplicationWebDAV.shared.reconnect(from: browser) }
        else { browser.connectWebDAV(root.provider) }
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        if canOpenSelection {
            let title = if selected?.isFolder == true { "Open Folder" }
                else if page?.folder.isMetadataSearch == true { "Open Containing Folder" }
                else if selected?.canPreviewImage == true { "Preview" }
                else { "Open Read-Only" }
            menu.addItem(BrowserMenus.item(title,
                #selector(activateSelection), target: self))
        }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item(openFolderTabTitle, #selector(openSelectedFolderInNewTab), target: self))
        }
        if canDownload {
            menu.addItem(BrowserMenus.item(downloadGroup == nil ? "Download…" : "Download Selected Files…",
                #selector(downloadSelection), target: self))
        }
        if canDownloadNextcloudTrashCopy {
            menu.addItem(BrowserMenus.item("Download a Copy from Trash…", #selector(downloadNextcloudTrashCopy), target: self))
        }
        if canCopyFromTrashToFormerFolder {
            menu.addItem(BrowserMenus.item("Copy to Former Folder…", #selector(copyFromTrashToFormerFolder), target: self))
        }
        if canRestoreOwnCloudSelection {
            menu.addItem(BrowserMenus.item("Restore to Original Location…", #selector(restoreOwnCloudSelection), target: self))
        }
        if canRestoreOwnCloudSelectionWithDifferentName {
            menu.addItem(BrowserMenus.item("Restore With a Different Name…", #selector(restoreOwnCloudSelectionWithDifferentName), target: self))
        }
        if canDownloadFolder { menu.addItem(BrowserMenus.item(downloadFolderTitle, #selector(downloadFolderSelection), target: self)) }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToNextcloudPane { menu.addItem(BrowserMenus.item(copyToNextcloudPaneTitle, #selector(copyToNextcloudPane), target: self)) }
        if canCopyToOwnCloudPane { menu.addItem(BrowserMenus.item("Copy to ownCloud Server Pane…", #selector(copyToOwnCloudPane), target: self)) }
        if canMoveToWebDAVPane {
            menu.addItem(BrowserMenus.item("Move to \(root.provider.name) Pane…", #selector(moveToWebDAVPane), target: self))
        }
        if canCopyToOneDrivePane { menu.addItem(BrowserMenus.item(copyToOneDrivePaneTitle, #selector(copyToOneDrivePane), target: self)) }
        if canCopyToAmazonS3Pane { menu.addItem(BrowserMenus.item("Copy to Amazon S3 Pane…", #selector(copyToAmazonS3Pane), target: self)) }
        if canCopyToDropboxPane { menu.addItem(BrowserMenus.item(copyToDropboxPaneTitle, #selector(copyToDropboxPane), target: self)) }
        if canCopyFolderToGoogleDrivePane {
            menu.addItem(BrowserMenus.item("Copy Folder to Google Drive Pane…", #selector(copyFolderToGoogleDrivePane), target: self))
        }
        if canOpenInNextcloud {
            menu.addItem(BrowserMenus.item("Open in Browser", #selector(openInNextcloud), target: self))
            menu.addItem(BrowserMenus.item("Copy Nextcloud Link", #selector(copyNextcloudLink), target: self))
        } else if table.numberOfSelectedRows == 0, canOpenFolderInNextcloud {
            menu.addItem(BrowserMenus.item("Open This Folder in Nextcloud", #selector(openNextcloudFolderInBrowser), target: self))
            menu.addItem(BrowserMenus.item("Copy This Folder’s Nextcloud Link", #selector(copyNextcloudFolderLink), target: self))
        }
        if canShowInNextcloudTrash {
            menu.addItem(BrowserMenus.item("Show in Nextcloud Trash", #selector(showInNextcloudTrash), target: self))
        } else if table.numberOfSelectedRows == 0, canOpenNextcloudTrashInBrowser {
            menu.addItem(BrowserMenus.item("Open Trash in Nextcloud", #selector(openNextcloudTrashInBrowser), target: self))
        }
        if canCopyExistingPublicLink {
            menu.addItem(BrowserMenus.item("Copy Existing Public Link…", #selector(copyExistingPublicLink), target: self))
        }
        if canOpenSelectedPersonalSpaceLink {
            menu.addItem(BrowserMenus.item("Open in Browser", #selector(openSelectedPersonalSpaceLink), target: self))
            menu.addItem(BrowserMenus.item("Copy Private Link", #selector(copySelectedPersonalSpaceLink), target: self))
        } else if table.numberOfSelectedRows == 0, canOpenCurrentPersonalSpaceLink {
            menu.addItem(BrowserMenus.item("Open This Folder in \(root.provider.name)", #selector(openCurrentPersonalSpaceLink), target: self))
        }
        if canInspectNextcloudSharing {
            menu.addItem(BrowserMenus.item("Nextcloud Details…", #selector(showNextcloudSharing), target: self))
        }
        if canReadNextcloudComments {
            menu.addItem(BrowserMenus.item("Nextcloud Comments…", #selector(showNextcloudComments), target: self))
        }
        if canPostNextcloudComment {
            menu.addItem(BrowserMenus.item("Add Nextcloud Comment…", #selector(postNextcloudComment), target: self))
        }
        if canReadNextcloudItemActivity {
            menu.addItem(BrowserMenus.item("Nextcloud File Activity…", #selector(showNextcloudItemActivity), target: self))
        }
        if canInspectOpenCloudSharing {
            menu.addItem(BrowserMenus.item("OpenCloud Sharing Details…", #selector(showOpenCloudSharing), target: self))
        }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canRenameSelection { menu.addItem(BrowserMenus.item("Rename…", #selector(renameSelection), target: self)) }
        if canDuplicateSelection {
            menu.addItem(BrowserMenus.item(selected?.isFolder == true ? "Duplicate Folder…" : "Duplicate…",
                #selector(duplicateSelection), target: self))
        }
        if canShowProperties {
            menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self))
        }
        if canChangeFavorite { menu.addItem(BrowserMenus.item(favoriteActionTitle, #selector(changeFavorite), target: self)) }
        if canEditNextcloudTags { menu.addItem(BrowserMenus.item("Edit Nextcloud Tags…", #selector(editNextcloudTags), target: self)) }
        if canBrowseWebDAVVersions {
            menu.addItem(BrowserMenus.item("Version History…", #selector(showVersions), target: self))
        }
        if canLabelEarlierVersion { menu.addItem(BrowserMenus.item("Label Earlier Version…", #selector(labelEarlierVersion), target: self)) }
        if canReviewVersionLabels { menu.addItem(BrowserMenus.item("Version Label Activity…", #selector(reviewVersionLabels), target: self)) }
        if canCopyEarlierVersionOnServer {
            menu.addItem(BrowserMenus.item(copyEarlierVersionTitle + "…", #selector(copyEarlierVersionOnServer), target: self))
        }
        if canRestoreEarlierNextcloudVersion {
            menu.addItem(BrowserMenus.item("Restore Earlier Nextcloud Version…", #selector(restoreEarlierNextcloudVersion), target: self))
        }
        if isConnected {
            if canOpenFavorites { menu.addItem(BrowserMenus.item("Favorites", #selector(openFavorites), target: self)) }
            if canBrowseProjectSpaces { menu.addItem(BrowserMenus.item("Project Spaces…", #selector(browseProjectSpaces), target: self)) }
            if canBrowseIncomingShares {
                menu.addItem(BrowserMenus.item(incomingSharesTitle + "…", #selector(browseIncomingShares), target: self))
            }
            if canBrowseOpenCloudIncomingShares {
                menu.addItem(BrowserMenus.item("Shared with Me in OpenCloud…", #selector(browseOpenCloudIncomingShares), target: self))
            }
            if canSearchNextcloudNames {
                menu.addItem(BrowserMenus.item("Find by Name in Nextcloud…", #selector(findNextcloudNames), target: self))
                menu.addItem(BrowserMenus.item("Recently Modified", #selector(showRecentFiles), target: self))
            }
            if canSearchAccountNames { menu.addItem(BrowserMenus.item(accountNameSearchTitle, #selector(findAccountNames), target: self)) }
            if canBrowseNextcloudTags { menu.addItem(BrowserMenus.item("Browse Tags…", #selector(browseNextcloudTags), target: self)) }
            if canOpenTrash { menu.addItem(BrowserMenus.item("\(root.provider.name) Trash", #selector(openTrash), target: self)) }
            if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
            if canCreateEmptyTextFile {
                menu.addItem(BrowserMenus.item("New File…", #selector(createTextFile), target: self))
            }
            if canUploadLocalFile {
                menu.addItem(BrowserMenus.item("Upload a Copy…", #selector(uploadFileCopy), target: self))
            }
            if canUploadLocalFolder { menu.addItem(BrowserMenus.item(uploadFolderTitle + "…", #selector(uploadLocalFolder), target: self)) }
            if canPasteLocalFile { menu.addItem(BrowserMenus.item("Paste a Copy…", #selector(pasteLocalCopy), target: self)) }
            if canReviewCopies { menu.addItem(BrowserMenus.item("Copy Activity…", #selector(reviewCopies), target: self)) }
            if canReviewOwnCloudRestores {
                menu.addItem(BrowserMenus.item("Restore Activity…", #selector(reviewOwnCloudRestores), target: self))
            }
            if canReviewRenames { menu.addItem(BrowserMenus.item("File Change Activity…", #selector(reviewRenames), target: self)) }
            if canReviewOriginalSaves {
                menu.addItem(BrowserMenus.item("Original Save Activity…", #selector(reviewOriginalSaves), target: self))
            }
            if canReviewFolderActivity {
                menu.addItem(BrowserMenus.item("Folder Activity…", #selector(reviewFolderActivity), target: self))
            }
            if canCheckStorage { menu.addItem(BrowserMenus.item("Check Storage", #selector(checkStorage), target: self)) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
            menu.addItem(BrowserMenus.item("Refresh", #selector(refresh), target: self))
            menu.addItem(BrowserMenus.item("Disconnect \(root.provider.name)", #selector(disconnectSelection), target: self))
        } else if currentBrowser != nil {
            let title = reconnectIdentity.canReopenSameAccount ? "Reconnect…" : "Connect…"
            menu.addItem(BrowserMenus.item(title, #selector(reconnectSelection), target: self))
        }
        return menu
    }

    private var connectionPreferenceKey: String {
        "webdav:\(root.provider.rawValue):\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: root.provider.name,
            providerMark: .webDAV(root.provider),
            settings: browser.settings,
            in: window
        )
    }

    #if DEBUG
    var verifiedSnapshotContents: TextDocumentValue? { snapshots.values.first?.capturedContents }
    var verifiedRasterWindow: NSWindow? { rasters.verifiedWindow }
    var folderHistoryForVerification: WebDAVFolderHistory?
    var fileCopyHistoryForVerification: WebDAVFileCopyHistory?
    var renameHistoryForVerification: WebDAVFileRenameHistory?
    var ownCloudRestoreHistoryForVerification: OwnCloudTrashRestoreHistory?
    var originalSaveHistoryForVerification: WebDAVOriginalSaveHistory?
    var uploadSourceForVerification: URL?
    var uploadFolderForVerification: URL?
    var downloadStagingForVerification: URL?
    var downloadDestinationForVerification: (() -> URL?)?
    var versionChoiceForVerification: ((WebDAVVersionHistory, NSView) -> (id: String, action: VersionAction)?)?
    var versionCopyChoiceForVerification: ((WebDAVVersionHistory, NSView) -> String?)?
    var chooseVersionDestinationForVerification: (() -> URL?)?
    var folderDownloadDestinationForVerification: (() -> URL?)?
    var browserLinkForVerification: ((URL) -> Void)?
    var sharingDetailsForVerification: ((NextcloudSharingDetails) -> Void)?
    var openCloudSharingAlertForVerification: ((NSAlert) -> Void)?
    var commentsAlertForVerification: ((NSAlert) -> Void)?
    var itemActivityAlertForVerification: ((NSAlert) -> Void)?
    var versionRestoreChoiceForVerification: ((WebDAVVersionHistory, NSView) -> String?)?
    var versionLabelHistoryForVerification: NextcloudVersionLabelHistory?
    var versionLabelChoiceForVerification: (([WebDAVVersion], NSView) -> String?)?
    var filenameQueryForVerification: (() -> String?)?
    var tagChoiceForVerification: ((NextcloudTagCatalog) -> UUID?)?
    var editTagForVerification: ((NextcloudFileTagReview, NSView) -> UUID?)?
    var projectChoiceForVerification: ((PersonalSpaceProjectCatalog) -> UUID?)?
    var verifiedVersionComparison: EditorComparisonPlan? { versionComparison?.planForVerification }
    #endif


}

struct WebDAVReconnectVisit: Equatable {
    let location: WebDAVFolderLocation
    let identity: WebDAVReconnectIdentity
    let visit: UUID
    let isReadOnly: Bool
    let savedShortcut: WebDAVSavedConnections.SavedShortcut?
    private let tab: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .webDAV(let location) = browser.location,
              let owner = browser.currentWebDAVTab, owner.reconnectIdentity.canReopenSameAccount,
              !owner.isConnected, owner.root.connectionID == location.connectionID else { return nil }
        self.location = location
        identity = owner.reconnectIdentity
        isReadOnly = owner.isReadOnly
        savedShortcut = owner.savedShortcut
        visit = browser.locationVisitID
        tab = browser.activeID
    }

    @MainActor func isCurrent(in browser: BrowserViewController) -> Bool {
        browser.isActiveCommandPane && Self(from: browser) == self
    }
}

@MainActor extension BrowserViewController {
    func savedWebDAVMenu(_ shortcut: WebDAVSavedConnections.SavedShortcut) -> NSMenu {
        let enabled = canConnectWebDAV && ApplicationWebDAV.shared.savedShortcuts.contains(shortcut)
        let menu = savedCloudConnectionMenu(shortcut, title: "Open \(shortcut.provider.name)", open: #selector(openWebDAVShortcut(_:)),
            manage: #selector(manageWebDAVShortcut(_:)), enabled: enabled)
        let rename = BrowserMenus.item("Rename Connection…", #selector(renameWebDAVShortcut(_:)), target: self)
        rename.representedObject = shortcut
        rename.isEnabled = enabled
        menu.addItem(rename)
        return menu
    }

    @objc private func openWebDAVShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? WebDAVSavedConnections.SavedShortcut else { return }
        ApplicationWebDAV.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageWebDAVShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? WebDAVSavedConnections.SavedShortcut,
              canConnectWebDAV, ApplicationWebDAV.shared.savedShortcuts.contains(shortcut) else { return }
        ApplicationWebDAV.shared.manage(shortcut, from: self)
    }

    @objc private func renameWebDAVShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? WebDAVSavedConnections.SavedShortcut else { return }
        ApplicationWebDAV.shared.rename(shortcut, from: self)
    }

    func updateSavedWebDAVShortcut(_ updated: WebDAVSavedConnections.SavedShortcut,
                                  replacing prior: WebDAVSavedConnections.SavedShortcut) {
        var changed = false
        for index in tabs.indices {
            guard let owner = webDAVTabs[tabs[index].id], owner.savedShortcut == prior else { continue }
            owner.savedShortcut = updated
            tabs[index].setConnectionDisplayName(updated.nickname, for: .webDAV(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func installWebDAVTab(_ owner: WebDAVTabController, replacing disconnected: WebDAVReconnectVisit? = nil,
                          nickname title: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var nickname = title ?? owner.savedNickname ?? owner.savedShortcut?.nickname
        if let disconnected {
            guard owner.isConnected, owner.reconnectIdentity == disconnected.identity, disconnected.isCurrent(in: self),
                  !disconnected.isReadOnly || owner.isReadOnly else { return false }
            if let prior = currentWebDAVTab, nickname == nil {
                nickname = tabs[activeIndex].connectionName(for: .webDAV(prior.root))
            }
            guard tabs[activeIndex].replaceDisconnectedWebDAVLocation(disconnected.location, with: owner.root) else { return false }
            webDAVTabs[activeID] = owner
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .webDAV(owner.root))
            webDAVTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let nickname { tabs[activeIndex].nameCurrentConnection(nickname) }
        loadLocation(animatingTab: disconnected == nil)
        refreshCloudStorageLocations()
        return true
    }

    func loadWebDAVLocation(_ folder: WebDAVFolderLocation) {
        let owner = currentWebDAVTab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: webDAVHost) { renderWebDAVStatus() }
        owner?.attach(to: self, location: folder)
    }

    func renderWebDAVStatus() {
        guard case .webDAV(let folder) = location else { return }
        let provider = folder.provider
        let owner = currentWebDAVTab
        let busy = owner?.isLoading == true
        let connected = owner?.isConnected == true
        let storage = connected ? owner?.storageStatus : nil
        let storageUsage = storage.flatMap(Self.reportedWebDAVStorageUsage)
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if let failure = owner?.failure { caption = failure }
        else if let action = owner?.actionStatus { caption = action }
        else if busy { caption = "Reading \(provider.name)…" }
        else if let owner, let page = owner.page {
            var details = owner.listing.statusDetails
            if page.isIncomplete { details.append(page.folder.isSearch ? "Partial search" : "Partial listing") }
            caption = details.joined(separator: " · ")
        } else { caption = "\(provider.name) is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if owner?.failure != nil { .attention }
            else if busy { .connecting }
            else { .connected }
        let offersRenameReview = owner?.hasRenameActivity == true && owner?.canReviewRenames == true
        let offersOriginalReview = owner?.hasOriginalSaveActivity == true && owner?.canReviewOriginalSaves == true
        let offersRestoreReview = owner?.hasOwnCloudRestoreActivity == true && owner?.canReviewOwnCloudRestores == true
        let offersCopyReview = owner?.hasCopyActivity == true && owner?.canReviewCopies == true
        let offersReview = owner?.hasFolderActivity == true && owner?.canReviewFolderActivity == true
        let action = if busy {
            currentStatusAction(title: "Stop", description: "Stop the request") { $0.currentWebDAVTab?.stop() }
        } else if offersRestoreReview {
            currentStatusAction(title: "Review Restores…", description: "Review ownCloud restore records") { $0.currentWebDAVTab?.reviewOwnCloudRestores() }
        } else if offersOriginalReview {
            currentStatusAction(title: "Review Saves…", description: "Review saves to \(provider.name) originals") { $0.currentWebDAVTab?.reviewOriginalSaves() }
        } else if offersRenameReview {
            currentStatusAction(title: "Review File Changes…", description: "Review \(provider.name) file changes") { $0.currentWebDAVTab?.reviewRenames() }
        } else if offersCopyReview {
            currentStatusAction(title: "Review…", description: "Review \(provider.name) copies") { $0.currentWebDAVTab?.reviewCopies() }
        } else if offersReview {
            currentStatusAction(title: "Review…", description: "Review folder activity") { $0.currentWebDAVTab?.reviewFolderActivity() }
        } else if owner?.activityUnavailable == true && owner?.canCheckLocalActivity == true {
            currentStatusAction(title: "Check Again", description: "Check this Mac’s activity records") { $0.currentWebDAVTab?.checkLocalActivity() }
        } else if let report = owner?.nextcloudReportStatusAction {
            report
        } else if owner?.canCheckStorage == true {
            currentStatusAction(title: "Check Storage", description: "Read storage reported by the server") { $0.currentWebDAVTab?.checkStorage() }
        } else if connected {
            currentStatusAction(title: "Refresh", description: "Refresh the current folder") { $0.currentWebDAVTab?.refresh() }
        } else if owner?.reconnectIdentity.canReopenSameAccount == true {
            currentStatusAction(title: "Reconnect…", description: "Reconnect the \(provider.name) account in this tab") {
                ApplicationWebDAV.shared.reconnect(from: $0)
            }
        } else {
            currentStatusAction(title: "Connect…", description: "Connect to \(provider.name)") { $0.connectWebDAV(provider) }
        }
        let access: String? = switch owner?.page?.serverChanges {
        case .readOnly:
            if provider == .standard, !isReadOnlyFileSession, owner?.page?.canCreateStandardRootFile == true {
                "New File and New Folder available"
            } else if provider == .standard, !isReadOnlyFileSession, owner?.page?.canCreateFolder == true {
                "New Folder available"
            } else { "Read-only" }
        case .previewCheckedChanges:
            if owner?.page?.canCreateEmptyTextFile == true && owner?.page?.canCreateFolder == true { "Can create files and folders" }
            else if owner?.page?.canCreateEmptyTextFile == true { "Can create files" }
            else if owner?.page?.canCreateFolder == true { "Can create folders" }
            else if owner?.page?.hasFavoriteActions == true { "Can organize Favorites" }
            else { "Read-only" }
        default: nil
        }
        let detail = if !connected { "Disconnected" }
            else if busy && owner?.downloadProgress != nil { "File transfer" }
            else if folder.isTrash {
                owner?.page?.offersOwnCloudTrashRestore == true && !isReadOnlyFileSession ? "Trash · Can restore eligible files" : "Trash · Read-only"
            }
            else if folder.isFavorites { "Favorites" }
            else if folder.isTagSearch { "System tag" }
            else if folder.isRecentFiles { "Recently modified · Read-only" }
            else if folder.isOwnCloudNameSearch { "Name search · Read-only" }
            else if folder.isSearch { "Name search" }
            else if let storage {
                [access, Self.describeWebDAVStorage(storage, includesUsed: storageUsage == nil)].compactMap { $0 }.joined(separator: " · ")
            } else if provider.usesStandardDAV { access ?? "Read-only" }
            else if owner?.page?.isProjectSpace == true { "Project Space · Read-only" }
            else if provider.usesPersonalSpace { owner?.page?.canCreateFolder == true ? "Personal space · Can create folders" : "Personal space · Read-only" }
            else { access ?? "Browsing" }
        let server = connected ? owner?.serverName : nil
        let account = connected ? owner?.reconnectIdentity.classicAccountLabel.map { "Connected as " + $0 } : nil
        let activity = owner?.activityUnavailable == true ? "Some activity records unavailable" : nil
        let metrics = [owner?.reportedVersions, owner?.reportedItemActivity].compactMap { $0 }.joined(separator: " · ")
        showStatusContext([provider.name, server, account, detail, activity].compactMap { $0 }.joined(separator: " · "), action: action,
            progress: busy ? owner?.downloadProgress : nil, storage: storageUsage, metrics: connected ? metrics : nil)
        connectionIndicator.contextAction = { [weak self] in
            if connected { self?.currentWebDAVTab?.refresh() }
            else if let self, self.currentWebDAVTab?.reconnectIdentity.canReopenSameAccount == true {
                ApplicationWebDAV.shared.reconnect(from: self)
            }
            else { self?.connectWebDAV(provider) }
        }
        connectionIndicator.configure(phase, detail: provider.name + " · " + caption, motion: settings.motion)
        validateNavigationButtons()
    }

    private static func reportedWebDAVStorageUsage(_ storage: WebDAVStorageStatus) -> BrowserStorageUsage? {
        guard case .bytes(let available) = storage.available, let knownUsed = storage.usedBytes,
              let used = UInt64(exactly: knownUsed), let remaining = UInt64(exactly: available),
              used + remaining > 0 else { return nil }
        // The server can report capacity shared across resources. This is
        // the usage the current folder received, not necessarily the account quota.
        return .init(used: used, limit: used + remaining, title: "Reported folder storage")
    }

    private static func describeWebDAVStorage(_ storage: WebDAVStorageStatus, includesUsed: Bool) -> String {
        let available = switch storage.available {
        case .bytes(let amount): FileSizeText.string(amount) + " available"
        case .unlimited: "No quota limit reported"
        case .uncomputed: "Available space not calculated"
        case .unknown: "Available space unknown"
        }
        guard includesUsed, let used = storage.usedBytes else { return available }
        return available + " · " + FileSizeText.string(used) + " used"
    }

    func updateWebDAVBreadcrumbs() -> Bool {
        guard case .webDAV(let location) = location else { return false }
        let trail = currentWebDAVTab?.page?.path ?? [location]
        breadcrumbLocations = trail.map(BrowserLocation.webDAV)
        let items = trail.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.webDAV(location.provider).image(maximumSize: 15) ?? breadcrumbSymbol("cloud", location.provider.name) }
            return item
        }
        pathControl.setBreadcrumbs(items: items, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder in this \(location.provider.name) path."
        return true
    }

    @objc func downloadWebDAVSelection(_ sender: Any?) { currentWebDAVTab?.downloadSelection() }
    @objc func downloadNextcloudTrashCopy(_ sender: Any?) { currentWebDAVTab?.downloadNextcloudTrashCopy() }
    @objc func copyFromTrashToFormerFolder(_ sender: Any?) { currentWebDAVTab?.copyFromTrashToFormerFolder() }
    @objc func restoreOwnCloudSelection(_ sender: Any?) { currentWebDAVTab?.restoreOwnCloudSelection() }
    @objc func restoreOwnCloudSelectionWithDifferentName(_ sender: Any?) {
        currentWebDAVTab?.restoreOwnCloudSelectionWithDifferentName()
    }
    @objc func reviewOwnCloudRestores(_ sender: Any?) { currentWebDAVTab?.reviewOwnCloudRestores() }
    @objc func openWebDAVFolderInNewTab(_ sender: Any?) { currentWebDAVTab?.openSelectedFolderInNewTab() }
    @objc func downloadWebDAVFolderSelection(_ sender: Any?) { currentWebDAVTab?.downloadFolderSelection() }
    @objc func openWebDAVFavorites(_ sender: Any?) { currentWebDAVTab?.openFavorites() }
    @objc func browseWebDAVProjectSpaces(_ sender: Any?) { currentWebDAVTab?.browseProjectSpaces() }
    @objc func browseClassicIncomingShares(_ sender: Any?) { currentWebDAVTab?.browseIncomingShares() }
    @objc func browseOpenCloudIncomingShares(_ sender: Any?) { currentWebDAVTab?.browseOpenCloudIncomingShares() }
    @objc func findNamesInNextcloud(_ sender: Any?) { currentWebDAVTab?.findNextcloudNames() }
    @objc func showRecentlyModifiedInNextcloud(_ sender: Any?) { currentWebDAVTab?.showRecentFiles() }
    @objc func findNamesInWebDAVAccount(_ sender: Any?) { currentWebDAVTab?.findAccountNames() }
    @objc func browseNextcloudTags(_ sender: Any?) { currentWebDAVTab?.browseNextcloudTags() }
    @objc func openWebDAVTrash(_ sender: Any?) { currentWebDAVTab?.openTrash() }
    @objc func changeWebDAVFavorite(_ sender: Any?) { currentWebDAVTab?.changeFavorite() }
    @objc func editSelectedNextcloudTags(_ sender: Any?) { currentWebDAVTab?.editNextcloudTags() }
    @objc func showWebDAVVersionHistory(_ sender: Any?) { currentWebDAVTab?.showVersions() }
    @objc func restoreEarlierNextcloudVersion(_ sender: Any?) { currentWebDAVTab?.restoreEarlierNextcloudVersion() }
    @objc func labelEarlierNextcloudVersion(_ sender: Any?) { currentWebDAVTab?.labelEarlierVersion() }
    @objc func reviewNextcloudVersionLabels(_ sender: Any?) { currentWebDAVTab?.reviewVersionLabels() }
    @objc func copyEarlierVersionOnServer(_ sender: Any?) { currentWebDAVTab?.copyEarlierVersionOnServer() }
    @objc func openSelectionInNextcloud(_ sender: Any?) { currentWebDAVTab?.openInNextcloud() }
    @objc func copyNextcloudLink(_ sender: Any?) { currentWebDAVTab?.copyNextcloudLink() }
    @objc func openNextcloudFolderInBrowser(_ sender: Any?) { currentWebDAVTab?.openNextcloudFolderInBrowser() }
    @objc func openNextcloudTrashInBrowser(_ sender: Any?) { currentWebDAVTab?.openNextcloudTrashInBrowser() }
    @objc func copyNextcloudFolderLink(_ sender: Any?) { currentWebDAVTab?.copyNextcloudFolderLink() }
    @objc func openSelectedPersonalSpaceLink(_ sender: Any?) { currentWebDAVTab?.openSelectedPersonalSpaceLink() }
    @objc func copySelectedPersonalSpaceLink(_ sender: Any?) { currentWebDAVTab?.copySelectedPersonalSpaceLink() }
    @objc func openCurrentPersonalSpaceLink(_ sender: Any?) { currentWebDAVTab?.openCurrentPersonalSpaceLink() }
    @objc func showNextcloudSharing(_ sender: Any?) { currentWebDAVTab?.showNextcloudSharing() }
    @objc func showNextcloudComments(_ sender: Any?) { currentWebDAVTab?.showNextcloudComments() }
    @objc func postNextcloudComment(_ sender: Any?) { currentWebDAVTab?.postNextcloudComment() }
    @objc func showNextcloudItemActivity(_ sender: Any?) { currentWebDAVTab?.showNextcloudItemActivity() }
    @objc func copyExistingPublicLink(_ sender: Any?) { currentWebDAVTab?.copyExistingPublicLink() }
    @objc func showOpenCloudSharing(_ sender: Any?) { currentWebDAVTab?.showOpenCloudSharing() }
    @objc func uploadWebDAVFileCopy(_ sender: Any?) { currentWebDAVTab?.uploadFileCopy() }
    @objc func uploadWebDAVFolder(_ sender: Any?) { currentWebDAVTab?.uploadLocalFolder() }
    @objc func reviewNextcloudCopies(_ sender: Any?) { currentWebDAVTab?.reviewCopies() }
    @objc func reviewNextcloudRenames(_ sender: Any?) { currentWebDAVTab?.reviewRenames() }
}
