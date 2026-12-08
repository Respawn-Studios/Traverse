import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// An editor draft can return only to the provider route that originated it.
@MainActor final class GoogleDriveDraftOrigin {
    enum Destination {
        case myDrive(GoogleDrivePublicationFolder)
        case sharedDrive(GoogleDriveFolderLocation)
    }

    private(set) weak var tab: GoogleDriveBrowserTabController?
    let destination: Destination
    private let original: GoogleDriveSelectedItem?
    var folder: GoogleDriveFolderLocation {
        switch destination {
        case .myDrive(let folder): folder.location
        case .sharedDrive(let folder): folder
        }
    }

    fileprivate init(tab: GoogleDriveBrowserTabController, destination: Destination, original: GoogleDriveSelectedItem?) {
        self.tab = tab
        self.destination = destination
        self.original = original
    }

    func originalComparison() -> EditorDraftOriginal? {
        guard let original, original.canCompareStoredText else { return nil }
        let guidance = "Open the original folder in the connected Google Drive tab, then refresh the comparison."
        return .init(reference: .googleDrive(folder: folder.id, item: original.id), name: GoogleDriveFolderLocation.visibleName(original.name),
            unavailable: "Google Drive could not verify the original file. Refresh its folder and try again.", isAvailable: { [self] in
                tab?.draftOriginalSelection(original, in: folder) != nil
            }, read: { [self] in
                guard let checked = tab?.draftOriginalSelection(original, in: folder) else {
                    throw EditorComparisonLoadFailure.unavailable(guidance)
                }
                return try await checked.read()
            })
    }
}

/// A Drive tab uses the browser's native table and navigation. The session
/// owns Drive IDs and only returns the folder observations for this tab.
@MainActor final class GoogleDriveBrowserTabController: NSView, NSTableViewDataSource, NSTableViewDelegate, RemoteTransferSource, RemoteTransferReceiver {
    @MainActor struct TextComparisonSelection {
        let item: GoogleDriveSelectedItem
        let page: GoogleDriveFolderPage
        let session: GoogleDriveSession
        let isCurrent: () -> Bool

        var label: String {
            ([page.path.last, item.name].compactMap { $0 }).map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
        }

        func read() async throws -> TextDocumentValue {
            guard isCurrent() else { throw GoogleDriveFailure.changed }
            let snapshot = try await session.readStoredTextForComparison(id: item.id, in: page)
            guard isCurrent() else { throw GoogleDriveFailure.changed }
            return snapshot
        }

        func validate() async throws {
            guard isCurrent() else { throw GoogleDriveFailure.changed }
            try await session.validateStoredTextForComparison(id: item.id, in: page)
            guard isCurrent() else { throw GoogleDriveFailure.changed }
        }
    }

    enum VersionChoice: Sendable, Equatable {
        case open(String), compare(String), download(String), keepForever(String), editLocalCopy(String)

        var revisionID: String {
            switch self {
            case .open(let id), .compare(let id), .download(let id), .keepForever(let id), .editLocalCopy(let id): id
            }
        }
    }

    let root: GoogleDriveFolderLocation
    let session: GoogleDriveSession
    private(set) var savedConnectionID: UUID?
    let table = RemoteFileTableView()
    let scroll = NSScrollView()
    private let first = NSButton(title: "First Page", target: nil, action: nil)
    private let previous = NSButton(title: "Previous Page", target: nil, action: nil)
    private let next = NSButton(title: "Next Page", target: nil, action: nil)
    private let pages = NSStackView()
    private weak var browser: BrowserViewController?
    private struct FolderDelivery {
        let page: GoogleDriveFolderPage
        var selectedID: String? = nil
    }
    private var delivery: FolderDelivery?
    private var listing: Task<Void, Never>?
    private var fileAction: Task<Void, Never>?
    private var draining: Task<Void, Never>?
    private var selectionRevision: UInt64 = 0
    private var versionHistorySummary: (page: UUID, selection: UInt64, count: Int, isPartial: Bool, retained: Int?)?
    private var commentSummary: (page: UUID, selection: UInt64, open: Int, total: Int, partial: Bool)?
    private var accessRequestSummary: (page: UUID, selection: UInt64, count: Int, partial: Bool)?
    private var mediaSummary: (page: UUID, selection: UInt64, text: String)?
    private var restoringSortedSelection = false
    private var actionTracksSelection = false
    private var acceptedDrops: [LocalFileDropKey] = []
    private struct ChildDrop {
        enum Source: Equatable { case local(LocalFileDropKey), oneDrive(UUID) }
        let source: Source
        let page: UUID
        let row: Int
        let folder: GoogleDriveSelectedItem
    }
    private var checkedChildDrop: ChildDrop?
    private var preparedDownloadDrag: RemoteDownloadDragOffer?
    private var activeDownloadDrag: (offer: RemoteDownloadDragOffer, sequence: Int)?
    private var documents: [String: NativeTextSnapshotController] = [:]
    private var historicalDocument: NativeTextSnapshotController?
    private var comparison: EditorComparisonWindow?
    private var raster: NativeRasterSnapshotWindow?
    private let localFiles = LocalFileSystem(activityGate: ApplicationFileActivity.gate)
    private var visibleItems: [GoogleDriveSelectedItem] = []
    #if DEBUG
    var chooseDownloadFolderForVerification: (() async -> URL?)?
    var folderCopyDestinationForVerification: (() -> URL?)?
    var chooseVersionForVerification: ((GoogleDriveVersionHistory, NSView) -> VersionChoice?)?
    var chooseEarlierCopyVersionForVerification: ((GoogleDriveVersionHistory, NSView) -> String?)?
    var chooseFolderColorForVerification: ((GoogleDriveFolderColorReview, NSView) -> GoogleDriveFolderColor?)?
    var workspaceHistoryAlertForVerification: ((NSAlert) -> Void)?
    var workspacePDFChoiceForVerification: ((GoogleDriveVersionHistory, NSView) -> String?)?
    var workspacePDFLaunchForVerification: ((URL) -> Bool)?
    var commentsAlertForVerification: ((NSAlert) -> Void)?
    var versionDownloadDestinationForVerification: (() -> URL?)?
    var versionDownloadStagingForVerification: URL?
    var confirmVersionRetentionForVerification: ((NSAlert) -> Bool)?
    var chooseNamePrefixForVerification: (() -> String?)?
    var reviewHistoryForVerification: GoogleDriveCopyHistory?
    var uploadNameForVerification: String?
    var newItemNameForVerification: String?
    var renameHistoryForVerification: GoogleDriveRenameHistory?
    var renameNameForVerification: String?
    var activityReviewForVerification: UUID?
    var trashHistoryForVerification: GoogleDriveTrashHistory?
    var acceptsTrashChangeForVerification = false
    var moveHistoryForVerification: GoogleDriveMoveHistory?
    var acceptsMoveForVerification = false
    var observeActivityReviewForVerification: (([String], String?) -> Void)?
    #endif
    private(set) var loadedNameQuery = ""
    var displayedCount: Int { visibleItems.count }
    var canFilterPage: Bool { isConnected && page != nil && failure == nil }
    private var isSharedDriveBrowser: Bool { page?.isSharedDriveBrowser == true }
    var isTrash: Bool { page?.isTrash == true }
    var hasAccountPage: Bool { page?.showsAccountDrive == true }
    var canSearchNames: Bool {
        hasCurrentPage && page?.isAccountCollection == false && (!isSharedDriveBrowser || page?.canGoUp == true)
    }
    var canBrowseDriveCollections: Bool { canSearchNames && !isSharedDriveBrowser && hasAccountPage }
    var offersSharedDriveTrash: Bool {
        isSharedDriveBrowser && (page?.path.count ?? 0) >= 2 && page?.namePrefix == nil && page?.starredOnly != true
    }
    private var offersStarredFilter: Bool {
        page?.isAccountCollection == false && (!isSharedDriveBrowser || page?.canGoUp == true)
    }
    var sharedDriveTrashTitle: String { page?.path.count == 2 ? "Trash in This Shared Drive…" : "Trash in This Folder…" }
    var canReviewSharedDriveTrash: Bool { offersSharedDriveTrash && hasCurrentPage }
    private(set) var page: GoogleDriveFolderPage?
    private(set) var reconnectIdentity: GoogleDriveReconnectIdentity?
    private(set) var busy = false
    private(set) var failure: String?
    private(set) var actionStatus: String?
    private var actionProgress: BrowserViewController.StatusContextProgress?
    private var publicationReviewFolder: GoogleDriveFolderLocation?
    private var reviewObservation: (id: UUID, task: Task<Void, Never>)?
    private struct AccountStorageCheck {
        let account: GoogleDriveReconnectIdentity
        let summary: GoogleDriveStorageSummary?
    }
    private var checkedAccountStorage: AccountStorageCheck?
    private var currentAccountStorageCheck: AccountStorageCheck? {
        guard isConnected, let check = checkedAccountStorage, check.account == page?.reconnectIdentity else { return nil }
        return check
    }
    private var metadataChangeAwaitingRefresh: UUID?
    private(set) var isConnected = true
    var checking: Bool { busy || fileAction != nil }
    var statusProgress: BrowserViewController.StatusContextProgress? { fileAction?.isCancelled == false ? actionProgress : nil }
    var checkedAccountStorageText: String? {
        guard let check = currentAccountStorageCheck else { return nil }
        return check.summary.map(Self.storageUsageText) ?? "Storage unavailable"
    }

    var accountStorageForFooter: BrowserStorageUsage? {
        let summary = if let check = currentAccountStorageCheck { check.summary }
            else { page?.accountStorage }
        guard let summary else { return nil }
        return .init(used: summary.usedBytes, limit: summary.limitBytes)
    }

    fileprivate var checkedAccountStorageDetails: [String] {
        guard let summary = currentAccountStorageCheck?.summary else { return [] }
        var details: [String] = []
        if let drive = summary.driveBytes { details.append("In Drive · " + FileSizeText.unsigned(drive)) }
        if let trash = summary.trashedBytes { details.append("In Drive Trash · " + FileSizeText.unsigned(trash)) }
        return details
    }

    fileprivate static func storageUsageText(_ summary: GoogleDriveStorageSummary) -> String {
        let used = FileSizeText.unsigned(summary.usedBytes)
        if let limit = summary.limitBytes { return "\(used) of \(FileSizeText.unsigned(limit)) used" }
        return "\(used) used"
    }

    var hasPendingPublicationReview: Bool {
        guard let folder = publicationReviewFolder, let page, Self.acceptsPublicationReview(page) else { return false }
        return isConnected && page.browserPath.last == folder && browser?.location == .googleDrive(folder)
    }

    private static func acceptsPublicationReview(_ page: GoogleDriveFolderPage) -> Bool {
        page.showsAccountDrive || !page.isAccountCollection && !page.isSharedDriveBrowser
    }

    var statusAction: BrowserViewController.StatusContextAction? {
        guard let browser else { return nil }
        if !isConnected, browser.canOpenGoogleDrive {
            let matchesAccount = reconnectIdentity != nil
            return browser.currentStatusAction(title: matchesAccount ? "Reconnect…" : "Connect…",
                description: matchesAccount ? "Reconnect the same Google account" : "Open a new Google Drive connection") { [weak self] browser in
                guard let self, browser.currentGoogleDriveTab === self, !isConnected else { return }
                browser.reconnectGoogleDrive()
            }
        }
        if fileAction?.isCancelled == false {
            return browser.currentStatusAction(title: "Stop", description: "Stop the current Google Drive activity") { [weak self] browser in
                guard let self, browser.currentGoogleDriveTab === self, fileAction?.isCancelled == false else { return }
                stop()
            }
        }
        if isConnected, !checking, failure != nil {
            return browser.currentStatusAction(title: "Refresh", description: "Refresh the Google Drive listing") { [weak self] browser in
                guard let self, browser.currentGoogleDriveTab === self, isConnected, !checking, failure != nil else { return }
                refresh()
            }
        }
        if isConnected, !checking, let page, metadataChangeAwaitingRefresh == page.id {
            return browser.currentStatusAction(title: "Refresh", description: "Check the current Google Drive metadata") { [weak self] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == page.id,
                      metadataChangeAwaitingRefresh == page.id, !checking else { return }
                refresh()
            }
        }
        if hasCurrentPage, hasPendingPublicationReview {
            let description = page?.showsAccountDrive == true ? "Review this account’s local Google Drive activity"
                : "Review Google Drive activity in this folder"
            return browser.currentStatusAction(title: "Review…", description: description) {
                [weak self, folder = publicationReviewFolder] browser in
                guard let self, browser.currentGoogleDriveTab === self, hasPendingPublicationReview,
                      publicationReviewFolder == folder else { return }
                reviewPublications()
            }
        }
        if canSearchNames, let page, page.namePrefix != nil {
            return browser.currentStatusAction(title: "Clear Search", description: "Clear the Google Drive name search") {
                [weak self, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID else { return }
                clearNameSearch()
            }
        }
        if canRestoreSelectedItem, let item = selected {
            let kind = item.isFolder ? "folder" : "file"
            return browser.currentStatusAction(title: "Restore…", description: "Restore the selected Google Drive \(kind)") {
                [weak self, revision = selectionRevision] browser in
                guard let self, browser.currentGoogleDriveTab === self, selectionRevision == revision, selected?.id == item.id else { return }
                restoreSelectedItem()
            }
        }
        if canReadComments, reportedWorkspaceComments != nil, let item = selected, let page {
            return browser.currentStatusAction(title: "Comments…", description: "Read comments on the selected Google document") {
                [weak self, observation = selectionRevision, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID,
                      selectionRevision == observation, selected?.id == item.id else { return }
                showComments()
            }
        }
        if canBrowseVersions, let item = selected, let page {
            return browser.currentStatusAction(title: "Version History…", description: "Show earlier versions of the selected Drive file") {
                [weak self, observation = selectionRevision, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID,
                      selectionRevision == observation, selected?.id == item.id else { return }
                browseVersions()
            }
        }
        if canChangeFolderColor, let item = selected, let page {
            return browser.currentStatusAction(title: "Folder Color…", description: "Choose a Google Drive color for the selected folder") {
                [weak self, observation = selectionRevision, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID,
                      selectionRevision == observation, selected?.id == item.id else { return }
                chooseFolderColor()
            }
        }
        if canReadSharing, let item = selected, let page {
            return browser.currentStatusAction(title: "Sharing Details…", description: "Check sharing reported for this Google Drive item") {
                [weak self, observation = selectionRevision, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID,
                      selectionRevision == observation, selected?.id == item.id else { return }
                showSharingDetails()
            }
        }
        if isConnected, !checking, ApplicationGoogleDrive.shared.canSwitchAccount(from: self) {
            return browser.currentStatusAction(title: "Switch Account…", description: "Sign in to another Google account") { [weak self] _ in
                self?.switchAccount()
            }
        }
        if canCheckAccountStorage, let page {
            return browser.currentStatusAction(title: "Check Storage", description: "Check storage usage across Google services") {
                [weak self, pageID = page.id] browser in
                guard let self, browser.currentGoogleDriveTab === self, self.page?.id == pageID else { return }
                checkAccountStorage()
            }
        }
        return nil
    }

    init(root: GoogleDriveFolderLocation, session: GoogleDriveSession, initialPage: GoogleDriveFolderPage? = nil,
         reconnectIdentity: GoogleDriveReconnectIdentity? = nil, savedConnectionID: UUID? = nil,
         revealing itemID: String? = nil) {
        self.root = root
        self.session = session
        self.savedConnectionID = savedConnectionID
        self.reconnectIdentity = initialPage?.reconnectIdentity ?? reconnectIdentity
        super.init(frame: .zero)
        if let initialPage, initialPage.browserPath.last == root { delivery = .init(page: initialPage, selectedID: itemID) }

        for field in [BrowserColumn.name, .modified, .kind, .size] {
            let column = NSTableColumn(identifier: .init(field.rawValue))
            column.title = field.title
            column.width = field.width
            column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: true)
            table.addTableColumn(column)
        }
        table.headerView = FileTableHeaderView(frame: .init(x: 0, y: 0, width: 800, height: 28))
        table.style = .plain
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.setAccessibilityLabel("Files in the Google Drive folder")
        InterfaceMetrics.setRowHeight(table, base: 24)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.doubleAction = #selector(activateSelection)
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onShortcut = { [weak self] in self?.browser?.routeBrowserShortcut($0) ?? false }
        table.nameClickRenameEnabled = { [weak self] in
            guard let self, let browser else { return false }
            return browser.settings.renamesSelectedNameOnClick && canRenameSelectedItem
        }
        table.onNameClickRename = { [weak self] in self?.renameSelectedItem() }
        table.onPaste = { [weak self] in self?.pasteLocalCopies() }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFiles == true }
        table.contextMenuProvider = { [weak self] in self?.selectionMenu() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.onRename = { [weak self] in self?.renameSelectedItem() }
        table.onTrash = { [weak self] in self?.moveSelectedItemToTrash() }
        table.onPermanentDelete = { [weak self] in self?.moveSelectedItemToTrash() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.onFocus = { [weak self] in
            guard let browser = self?.browser, !browser.isActiveCommandPane else { return }
            browser.workspace?.activate(browser, focus: false)
        }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for (button, action) in [(first, #selector(firstPage)), (previous, #selector(previousPage)), (next, #selector(nextPage))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            pages.addArrangedSubview(button)
        }
        pages.alignment = .centerY
        pages.spacing = 8
        pages.edgeInsets = .init(top: 3, left: 12, bottom: 3, right: 12)
        let content = stack([scroll, pages], orientation: .vertical, spacing: 0)
        content.alignment = .leading
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        table.marquee = TableMarqueeSelection(table: table, scroll: scroll, parent: self,
            revision: { [weak table] in table?.marqueeRevision ?? 0 },
            pointerBehavior: { [weak table] in table?.behavior ?? .mac })
        table.marquee?.onBegin = { [weak table] in table?.onFocus?() }
        syncControls()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        table.marquee?.layout()
    }

    var selected: GoogleDriveSelectedItem? {
        guard table.numberOfSelectedRows == 1, visibleItems.indices.contains(table.selectedRow) else { return nil }
        return visibleItems[table.selectedRow]
    }

    var selectedFileSizeTotal: String? {
        guard table.numberOfSelectedRows > 1 else { return nil }
        let sizes = table.selectedRowIndexes.lazy.map { index -> Int64? in
            guard self.visibleItems.indices.contains(index), !self.visibleItems[index].isFolder else { return nil }
            return self.visibleItems[index].byteCount.flatMap { Int64(exactly: $0) }
        }
        return FileSizeText.completeTotal(of: sizes)
    }

    private var selectedIDs: Set<String> {
        Set(table.selectedRowIndexes.compactMap { visibleItems.indices.contains($0) ? visibleItems[$0].id : nil })
    }

    var selectedTextForPaneComparison: TextComparisonSelection? {
        guard hasCurrentPage, let page, let item = selected, item.canCompareStoredText,
              let browser, browser.currentGoogleDriveTab === self, !browser.isBrowserSuspended else { return nil }
        let visit = browser.sessionID, revision = selectionRevision
        return .init(item: item, page: page, session: session) { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return hasCurrentPage && self.page?.id == page.id && selectionRevision == revision && selected?.id == item.id
                && browser.sessionID == visit && browser.currentGoogleDriveTab === self && !browser.isBrowserSuspended
        }
    }

    fileprivate func draftOriginalSelection(_ original: GoogleDriveSelectedItem, in folder: GoogleDriveFolderLocation)
        -> TextComparisonSelection? {
        guard hasCurrentPage, let page, page.browserPath.last == folder, let browser,
              browser.currentGoogleDriveTab === self, browser.location == .googleDrive(folder), !browser.isBrowserSuspended,
              let item = page.items.first(where: {
                  $0.id == original.id && $0.name.utf8.elementsEqual(original.name.utf8) && $0.canCompareStoredText
              }) else { return nil }
        let visit = browser.locationVisitID
        return .init(item: item, page: page, session: session) { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return hasCurrentPage && self.page?.id == page.id && browser.locationVisitID == visit
                && browser.currentGoogleDriveTab === self && !browser.isBrowserSuspended
        }
    }

    private var hasCurrentPage: Bool { isConnected && !checking && failure == nil && page != nil }
    private var canCheckAccountStorage: Bool { hasCurrentPage && page?.canCheckAccountStorage == true }
    private var canOpenFolder: Bool { hasCurrentPage && selected.map { page?.allowsOpeningFolder($0) == true } == true }
    private var canFollowFolderShortcut: Bool {
        hasCurrentPage && selected?.canFollowFolderShortcut == true && browser?.canOpenBrowserTab == true
    }
    var canShowFileShortcutTarget: Bool {
        hasCurrentPage && selected?.canShowFileShortcutTarget == true && browser?.canOpenBrowserTab == true
    }
    var canOpenSelection: Bool {
        if page?.isReadOnlyCollection == true { return canCopyDriveLink }
        return canOpenFolder || canFollowFolderShortcut || canShowFileShortcutTarget
            || (hasCurrentPage && selected.map { $0.canViewText || $0.canPreviewImage || $0.canPreviewWorkspacePDF } == true)
    }
    var canOpenFolderInNewTab: Bool { canFollowFolderShortcut || canOpenFolder && browser?.canOpenBrowserTab == true }
    private var canDownload: Bool {
        hasCurrentPage && selected?.canDownloadFile == true && browser?.recoverableFileOperations != nil
            && browser?.canRunExclusiveFileCommand == true
    }

    private var canExportWorkspaceCopy: Bool {
        hasCurrentPage && page?.isAccountCollection != true
            && browser?.recoverableFileOperations != nil && browser?.canRunExclusiveFileCommand == true
    }

    var canDownloadSelection: Bool { canDownload || downloadGroupItems != nil }

    var canDownloadFolder: Bool {
        hasCurrentPage && selected.map { page?.allowsFolderDownload($0) == true } == true
            && browser?.recoverableFileOperations != nil && browser?.canRunExclusiveFileCommand == true
            && browser?.isReadOnlyFileSession == false && RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
    }

    var canCopyFolderToLocalPane: Bool {
        guard canDownloadFolder, let selected, let browser, browser.isActiveCommandPane else { return false }
        return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser)
    }

    var canCopyFolderToNextcloudPane: Bool {
        guard hasCurrentPage, let selected, page?.allowsFolderCopyToNextcloud(selected) == true,
              let browser, browser.isActiveCommandPane, browser.isReadOnlyFileSession == false,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: true).isEmpty
    }

    var canCopyToOneDrivePane: Bool {
        guard hasCurrentPage, let selected, page?.allowsCopyToOneDrive(selected) == true,
              let browser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return !OneDriveTabController.copyDestinations(from: browser, in: window) { !selected.isFolder || $0.canUploadFolder }.isEmpty
    }

    var copyToOneDrivePaneTitle: String {
        selected?.isFolder == true ? "Copy Folder to OneDrive Pane…" : "Copy to OneDrive Pane…"
    }

    var canCopyToDropboxPane: Bool {
        guard hasCurrentPage, let selected, page?.allowsCopyToDropbox(selected) == true,
              let browser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return !DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true).isEmpty
    }

    var canCopyToNextcloudPane: Bool {
        guard hasCurrentPage, let selected, page?.allowsCopyToNextcloud(selected) == true,
              let browser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window).isEmpty
    }

    private enum OfficePane { case oneDrive, dropbox, nextcloud }

    private func canExportOfficeCopy(to pane: OfficePane) -> Bool {
        guard hasCurrentPage, let selected, page?.allowsWorkspaceOfficePaneCopy(selected) == true,
              let browser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return switch pane {
        case .oneDrive: !OneDriveTabController.copyDestinations(from: browser, in: window).isEmpty
        case .nextcloud: !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window).isEmpty
        case .dropbox: !DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true).isEmpty
        }
    }

    typealias ConnectedCopyDestination = CloudPaneCopyDestination<GoogleDriveFolderPage>

    private var canReceiveConnectedCopy: Bool {
        hasCurrentPage && page?.canReceiveConnectedCopy == true && reviewHistory != nil
            && browser?.isReadOnlyFileSession == false
    }

    static func connectedCopyDestinations(from browser: BrowserViewController, in window: NSWindow) -> [ConnectedCopyDestination] {
        ConnectedCopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentGoogleDriveTab, receiver.canReceiveConnectedCopy,
                  let page = receiver.page else { return nil }
            return (page, page.path.map(GoogleDriveFolderLocation.visibleName))
        }
    }

    static func connectedCopyReceiver(_ destination: ConnectedCopyDestination, from browser: BrowserViewController,
                                      in window: NSWindow) -> GoogleDriveBrowserTabController? {
        guard let peer = destination.currentBrowser(from: browser, in: window), let receiver = peer.currentGoogleDriveTab,
              receiver.canReceiveConnectedCopy, receiver.page?.id == destination.page.id else { return nil }
        return receiver
    }

    private var downloadGroupItems: [GoogleDriveSelectedItem]? {
        guard hasCurrentPage, browser?.recoverableFileOperations != nil, browser?.canRunExclusiveFileCommand == true,
              (2...GoogleDriveSession.maximumDownloadGroupCount).contains(table.numberOfSelectedRows) else { return nil }
        let items = table.selectedRowIndexes.compactMap { visibleItems.indices.contains($0) ? visibleItems[$0] : nil }
        guard items.count == table.numberOfSelectedRows, GoogleDriveSession.downloadGroupBytes(items) != nil else { return nil }
        return items
    }

    private var downloadPanes: [LocalPaneDestination] {
        let single = canDownload && selected.map { GoogleDriveCopyHistory.validName($0.name) } == true
        guard let browser, browser.isActiveCommandPane, let engine = browser.recoverableFileOperations,
              single || downloadGroupItems != nil else { return [] }
        let cloudRoots = browser.chosenCloudRoots
        return LocalPaneDestination.available(from: browser).filter {
            !KnownCloudLocation.contains($0.directory, including: cloudRoots)
                && browser.workspace?.browsers[$0.pane]?.recoverableFileOperations === engine
        }
    }

    var canCopyFilesToLocalPane: Bool { !downloadPanes.isEmpty }
    var canAddItems: Bool { hasCurrentPage && page?.canAddChildren == true && AppStorageLocations.stateDirectory != nil }
    var canCreateFolder: Bool { hasCurrentPage && page?.canCreateFolder == true && reviewHistory != nil }
    var canCreateTextFile: Bool { hasCurrentPage && page?.canCreateTextFile == true && reviewHistory != nil }
    var offersSharedDriveFileUpload: Bool { page?.canUploadFileToSharedDrive == true }
    var canUploadFiles: Bool { canAddItems || (hasCurrentPage && offersSharedDriveFileUpload && reviewHistory != nil) }
    var canReviewDriveActivity: Bool { hasCurrentPage && page.map(Self.acceptsPublicationReview) == true && reviewHistory != nil }
    var canUploadLocalFolder: Bool { canUploadFiles && canCreateFolder && page?.canOpenChild == true }
    var canPasteLocalFiles: Bool { canUploadFiles && browser?.canPasteLocalCopies == true && browser?.view.window?.attachedSheet == nil }
    var canDuplicateFile: Bool {
        if isSharedDriveBrowser { return hasCurrentPage && reviewHistory != nil && selected?.canDuplicateWithinSharedDrive == true }
        return canAddItems && selected?.canDuplicateFile == true
    }
    var canDuplicateFolder: Bool {
        guard hasCurrentPage, let page, let selected, reviewHistory != nil else { return false }
        return page.allowsFolderDuplicate(selected)
    }
    var canRenameSelectedItem: Bool { hasCurrentPage && selected?.canRename == true && renameHistory != nil }
    var canRestoreSelectedItem: Bool { hasCurrentPage && isTrash && selected?.canRestoreFromTrash == true && trashHistory != nil }
    var restoreSelectionMenuTitle: String {
        selected?.isFolder == true ? "Restore Google Drive Folder…" : "Restore Google Drive File…"
    }
    var canMoveSelectedItemToTrash: Bool { hasCurrentPage && selected?.canMoveToDriveTrash == true && trashHistory != nil }
    var canCopyDriveLink: Bool {
        hasCurrentPage && !isTrash && (!isSharedDriveBrowser || page?.canGoUp == true) && selected.map { $0.workspaceKind != .shortcut } == true
    }
    var canShowProperties: Bool { hasCurrentPage && !isTrash && selected != nil && (!isSharedDriveBrowser || page?.canGoUp == true) }
    private var canReadSharing: Bool {
        guard canShowProperties, let page, let selected else { return false }
        return page.canReadSharing(of: selected)
    }
    var canReadComments: Bool {
        guard canShowProperties, let page, let selected else { return false }
        return page.canReadComments(on: selected)
    }
    var canBrowseVersions: Bool { hasCurrentPage && selected?.canBrowseVersions == true && page?.isAccountCollection == false }
    var canCopyEarlierVersion: Bool {
        canBrowseVersions && canAddItems && page?.showsAccountDrive == true && !isSharedDriveBrowser
            && browser?.isReadOnlyFileSession == false
    }
    private var canChangeFolderColor: Bool {
        guard hasCurrentPage, let page, let selected, metadataChangeAwaitingRefresh != page.id,
              browser?.isReadOnlyFileSession == false else { return false }
        return page.allowsChangingFolderColor(selected)
    }

    @objc func activateSelection() {
        guard canOpenSelection, let item = selected else { return }
        if page?.isReadOnlyCollection == true, !item.canViewText { openSelectedInBrowser(); return }
        if item.canFollowFolderShortcut { openSelectedFolderInNewTab() }
        else if item.canShowFileShortcutTarget { showSelectedInMyDrive() }
        else if item.isFolder { navigate(.child(item.id)) }
        else if item.canViewText {
            if canEditLocalCopy, browser?.settings.cloudTextOpenMode == .editable {
                editLocalCopy()
            } else {
                openText(item)
            }
        }
        else { previewImage(item, asWorkspacePDF: item.canPreviewWorkspacePDF) }
    }

    func showFolderActions(at anchor: NSView) {
        guard let browser, browser.isActiveCommandPane, browser.currentGoogleDriveTab === self,
              browser.view.window?.isKeyWindow == true, browser.view.window?.attachedSheet == nil,
              let menu = selectionMenu(includingSelection: false) else { return }
        menu.popUp(positioning: nil, at: .init(x: 0, y: anchor.bounds.maxY), in: anchor)
    }

    private func selectionMenu(includingSelection: Bool = true) -> NSMenu? {
        guard isConnected else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        @discardableResult func add(_ title: String, _ action: Selector, enabled: Bool = false) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            return item
        }
        if isTrash {
            if includingSelection, selected?.canRestoreFromTrash == true {
                add("Restore…", #selector(restoreSelectedItem), enabled: canRestoreSelectedItem)
            }
            if fileAction != nil { add("Stop", #selector(stop), enabled: true) }
            else { add("Review Drive Activity…", #selector(reviewPublications), enabled: canReviewDriveActivity) }
            add("Refresh", #selector(refresh), enabled: !checking)
            if ApplicationGoogleDrive.shared.canSwitchAccount(from: self) {
                add("Switch Account…", #selector(switchAccount), enabled: !checking)
            }
            add("Disconnect Google Drive", #selector(disconnect), enabled: !checking)
            return menu
        }
        func addFolderDestinations() {
            add("Open Folder in New Tab", #selector(openSelectedFolderInNewTab), enabled: canOpenFolderInNewTab)
            if canOpenFolder, let browser {
                addPaneMenu("Open Folder in Other Pane", to: menu, action: #selector(openSelectedFolderInOtherPane(_:)),
                    for: availablePaneVisits(from: browser))
            }
        }
        func addFolderDownload(for item: GoogleDriveSelectedItem) {
            guard page?.allowsFolderDownload(item) == true else { return }
            add("Download Folder…", #selector(downloadFolderSelection), enabled: canDownloadFolder)
            if canCopyFolderToLocalPane {
                add("Copy Folder to Local Pane…", #selector(copyFolderToLocalPane), enabled: true)
            }
            if canCopyFolderToNextcloudPane {
                add("Copy Folder to Nextcloud Pane…", #selector(copyFolderToNextcloudPane), enabled: true)
            }
        }
        func addWorkspaceExports(for item: GoogleDriveSelectedItem) {
            guard item.canPreviewWorkspacePDF, page?.isAccountCollection != true else { return }
            add("Export PDF Copy…", #selector(exportWorkspacePDF), enabled: canExportWorkspaceCopy)
            if let office = item.officeExport {
                add("Export \(office.displayName) Copy…", #selector(exportWorkspaceOfficeCopy), enabled: canExportWorkspaceCopy)
                if canExportOfficeCopy(to: .oneDrive) {
                    add("Export \(office.displayName) Copy to OneDrive Pane…", #selector(exportOfficeCopyToOneDrivePane), enabled: true)
                }
                if canExportOfficeCopy(to: .nextcloud) {
                    add("Export \(office.displayName) Copy to Nextcloud Pane…", #selector(exportOfficeCopyToNextcloudPane), enabled: true)
                }
                if canExportOfficeCopy(to: .dropbox) {
                    add("Export \(office.displayName) Copy to Dropbox Pane…", #selector(exportOfficeCopyToDropboxPane), enabled: true)
                }
            }
        }
        if isSharedDriveBrowser {
            if includingSelection, let item = selected {
                if item.isFolder {
                    add("Open Folder", #selector(activateSelection), enabled: canOpenFolder)
                    addFolderDestinations()
                    addFolderDownload(for: item)
                } else if item.canViewText || item.canPreviewImage || item.canPreviewWorkspacePDF {
                    add("Open Snapshot", #selector(activateSelection), enabled: canOpenSelection)
                }
                if item.canViewText && item.canPreviewWorkspacePDF {
                    add("Preview PDF", #selector(previewSelectedWorkspacePDF), enabled: hasCurrentPage)
                }
                addWorkspaceExports(for: item)
                if item.canViewText && documents[item.id]?.capturedContents != nil {
                    add("Compare with Latest…", #selector(compareWithLatest), enabled: hasCurrentPage)
                }
                if item.canBrowseVersions {
                    add("Version History…", #selector(browseVersions), enabled: canBrowseVersions)
                }
                if item.canDownloadFile {
                    add("Download…", #selector(downloadSelection), enabled: canDownload)
                    if !downloadPanes.isEmpty { add("Download to Other Pane…", #selector(downloadToPane), enabled: canDownload) }
                }
                if item.canRename { add("Rename…", #selector(renameSelectedItem), enabled: canRenameSelectedItem) }
                if item.canDuplicateWithinSharedDrive { add("Duplicate…", #selector(duplicateFile), enabled: canDuplicateFile) }
                if item.canCopyWithinSharedDrive {
                    addPaneMenu("Copy to Other Drive Pane…", to: menu, action: #selector(copySelectedItemToOtherPane(_:)), for: paneCopyChoices)
                }
                if page?.canGoUp == true {
                    add("Open in Browser", #selector(openSelectedInBrowser), enabled: canCopyDriveLink)
                    add("Copy Drive Link", #selector(copyDriveLink), enabled: canCopyDriveLink)
                    if canReadSharing { add("Sharing Details…", #selector(showSharingDetails), enabled: true) }
                    if canReadComments { add("Comments…", #selector(showComments), enabled: true) }
                    add("Properties…", #selector(showProperties), enabled: canShowProperties)
                }
                menu.addItem(.separator())
            }
        } else if includingSelection, let item = selected {
            if item.canFollowFolderShortcut {
                add("Open Shortcut Target in New Tab", #selector(openSelectedFolderInNewTab), enabled: canFollowFolderShortcut)
            } else if item.canShowFileShortcutTarget {
                add("Show Shortcut Target in My Drive", #selector(showSelectedInMyDrive), enabled: canShowFileShortcutTarget)
            } else if page?.isReadOnlyCollection != true || item.canViewText {
                add(item.isFolder ? "Open Folder" : "Open", #selector(activateSelection), enabled: canOpenSelection)
            }
            if page?.allowsShowingInMyDrive(item) == true {
                add("Show in My Drive", #selector(showSelectedInMyDrive),
                    enabled: hasCurrentPage && browser?.canOpenBrowserTab == true)
            }
            if item.isFolder, page?.isAccountCollection == false { addFolderDestinations() }
            if item.isFolder {
                addFolderDownload(for: item)
                addPaneMenu("Copy to Other Drive Pane…", to: menu, action: #selector(copySelectedItemToOtherPane(_:)), for: paneCopyChoices)
                addPaneMenu(moveToOtherPaneTitle, to: menu, action: #selector(moveSelectedItemToOtherPane(_:)), for: paneMoveChoices)
            }
            if item.isFolder, page?.allowsFolderDuplicate(item) == true {
                add("Duplicate…", #selector(duplicateFolder), enabled: canDuplicateFolder)
            }
            if item.canViewText && item.canPreviewWorkspacePDF {
                add("Preview PDF", #selector(previewSelectedWorkspacePDF), enabled: hasCurrentPage)
            }
            addWorkspaceExports(for: item)
            if item.canViewText {
                if page?.isAccountCollection != true, let title = item.localDraftActionTitle {
                    add(title, #selector(editLocalCopy), enabled: hasCurrentPage && browser?.recoverableFileOperations != nil)
                }
                if documents[item.id]?.capturedContents != nil {
                    add("Compare with Latest…", #selector(compareWithLatest), enabled: hasCurrentPage)
                }
            }
            if page?.isAccountCollection != true, item.workspaceKind == .document {
                let available = hasCurrentPage && AppStorageLocations.stateDirectory != nil
                if ApplicationGoogleDrive.allowsGoogleDocInsertion {
                    add("Add Text to Google Doc…", #selector(appendGoogleDocText), enabled: available)
                }
                if ApplicationGoogleDrive.allowsGoogleDocReplacement {
                    add("Edit Google Doc Text…", #selector(replaceGoogleDocText), enabled: available)
                }
                if ApplicationGoogleDrive.allowsGoogleDocInsertion || ApplicationGoogleDrive.allowsGoogleDocReplacement {
                    add("Review Google Doc Edit", #selector(reviewGoogleDocEdit), enabled: available)
                }
            }
            if item.canRename { add("Rename…", #selector(renameSelectedItem), enabled: canRenameSelectedItem) }
            if canChangeFolderColor { add("Folder Color…", #selector(chooseFolderColor), enabled: true) }
            if item.canMoveToDriveTrash {
                add("Move to Google Drive Trash…", #selector(moveSelectedItemToTrash), enabled: canMoveSelectedItemToTrash)
            }
            if !item.isFolder, page?.isAccountCollection != true {
                add("Download…", #selector(downloadSelection), enabled: canDownload)
                if !downloadPanes.isEmpty { add("Download to Other Pane…", #selector(downloadToPane), enabled: canDownload) }
                if item.canDuplicateFile {
                    add("Duplicate…", #selector(duplicateFile), enabled: canDuplicateFile)
                    addPaneMenu("Copy to Other Drive Pane…", to: menu, action: #selector(copySelectedItemToOtherPane(_:)), for: paneCopyChoices)
                }
                if item.canMoveInMyDrive {
                    addPaneMenu(moveToOtherPaneTitle, to: menu, action: #selector(moveSelectedItemToOtherPane(_:)), for: paneMoveChoices)
                }
            }
            if canCopyToOneDrivePane {
                add(copyToOneDrivePaneTitle, #selector(copyToOneDrivePane), enabled: true)
            }
            if canCopyToNextcloudPane { add("Copy to Nextcloud Pane…", #selector(copyToNextcloudPane), enabled: true) }
            if canCopyToDropboxPane { add("Copy to Dropbox Pane…", #selector(copyToDropboxPane), enabled: true) }
            add("Open in Browser", #selector(openSelectedInBrowser), enabled: canCopyDriveLink)
            add("Copy Drive Link", #selector(copyDriveLink), enabled: canCopyDriveLink)
            if canReadSharing { add("Sharing Details…", #selector(showSharingDetails), enabled: true) }
            if canReadComments { add("Comments…", #selector(showComments), enabled: true) }
            if item.canBrowseVersions && page?.isAccountCollection == false {
                add("Version History…", #selector(browseVersions), enabled: canBrowseVersions)
                if canCopyEarlierVersion { add("Copy Earlier Version…", #selector(copyEarlierVersion), enabled: true) }
            }
            add("Properties…", #selector(showProperties), enabled: canShowProperties)
            if let page, page.allowsChangingStar(item), let starred = item.starred {
                add(starred ? "Remove Star" : "Star in Google Drive", #selector(changeStar),
                    enabled: hasCurrentPage && metadataChangeAwaitingRefresh != page.id)
            }
            menu.addItem(.separator())
        }
        if includingSelection, page?.isAccountCollection != true, table.numberOfSelectedRows > 1 {
            let ready = downloadGroupItems != nil
            add("Download Files…", #selector(downloadSelection), enabled: ready)
            if !downloadPanes.isEmpty { add("Download Files to Other Pane…", #selector(downloadToPane), enabled: ready) }
            let trashable = selectedTrashableItems
            if !trashable.isEmpty {
                add("Move \(trashable.count) Items to Google Drive Trash…", #selector(moveSelectedItemToTrash), enabled: true)
            }
            menu.addItem(.separator())
        }
        if includingSelection, selectedTextForPaneComparison != nil, browser?.canCompareTextFiles == true {
            add("Compare Text with Other Pane…", #selector(compareTextWithOtherPane), enabled: true)
        }
        if fileAction != nil { add("Stop", #selector(stop), enabled: true) }
        else {
            if canSearchNames {
                add("Find by Name…", #selector(findNames), enabled: true)
                if page?.namePrefix != nil { add("Clear Name Search", #selector(clearNameSearch), enabled: true) }
            }
            if offersStarredFilter {
                add("Only Starred Items", #selector(toggleStarredOnly), enabled: hasCurrentPage).state = page?.starredOnly == true ? .on : .off
            }
            if page?.isAccountCollection != true && !isSharedDriveBrowser {
                if page?.showsAccountDrive == true {
                    add("Open Recently Viewed", #selector(openRecent), enabled: canBrowseDriveCollections)
                    add("Open Starred", #selector(openStarred), enabled: canBrowseDriveCollections)
                    add("Open Shared with Me", #selector(openSharedItems), enabled: canBrowseDriveCollections)
                    add("Open Shared Drives", #selector(openSharedDrives), enabled: canBrowseDriveCollections)
                    add("Open Drive Trash", #selector(openTrash), enabled: canBrowseDriveCollections)
                    if page?.canCheckAccountStorage == true {
                        add("Check Storage", #selector(checkAccountStorage), enabled: canCheckAccountStorage)
                    }
                }
            }
            if offersSharedDriveTrash {
                add(sharedDriveTrashTitle, #selector(showSharedDriveTrash), enabled: canReviewSharedDriveTrash)
            }
            if page?.canCreateFolder == true { add("New Folder…", #selector(createFolder), enabled: canCreateFolder) }
            if page?.canCreateTextFile == true { add("New File…", #selector(createTextFile), enabled: canCreateTextFile) }
            if page?.canAddChildren == true {
                add("Upload Files…", #selector(uploadLocalFiles), enabled: canAddItems)
                add("Upload Folder…", #selector(uploadLocalFolder), enabled: canUploadLocalFolder)
                add("Paste Local Files…", #selector(pasteLocalCopies), enabled: canPasteLocalFiles)
                menu.addItem(.separator())
            } else if offersSharedDriveFileUpload {
                add("Upload Files…", #selector(uploadLocalFiles), enabled: canUploadFiles)
        menu.addItem(.separator())
        add("Connection Preferences…", #selector(openConnectionPreferences), enabled: true)
                if page?.canOpenChild == true {
                    add("Upload Folder…", #selector(uploadLocalFolder), enabled: canUploadLocalFolder)
                }
                add("Paste Local Files…", #selector(pasteLocalCopies), enabled: canPasteLocalFiles)
            }
            if let page, Self.acceptsPublicationReview(page) {
                add("Review Drive Activity…", #selector(reviewPublications), enabled: canReviewDriveActivity)
            }
            add("Refresh", #selector(refresh), enabled: !busy)
            add("Disconnect Google Drive", #selector(disconnect), enabled: !busy)
            if ApplicationGoogleDrive.shared.canSwitchAccount(from: self) {
                add("Switch Account…", #selector(switchAccount), enabled: !checking)
            }
            if page?.showsAccountDrive == true && ApplicationGoogleDrive.shared.usesSavedSignIn(self) {
                add("Forget Connection…", #selector(signOut), enabled: !busy)
            }
        }
        return menu
    }

    private struct PaneVisit: Equatable, Sendable {
        let pane: UUID, tab: UUID, visit: UUID
        let title: String
    }

    private func availablePaneVisits(from origin: BrowserViewController) -> [PaneVisit] {
        guard let workspace = origin.workspace, !workspace.isClosing, workspace.browsers[origin.paneID] === origin else { return [] }
        return workspace.layout.paneIDs.enumerated().compactMap { index, id in
            guard id != origin.paneID, let peer = workspace.browsers[id], peer.canOpenBrowserTab,
                  !peer.hasExclusiveBrowserOperation, peer.cutPreparationTask == nil, peer.currentGoogleDriveTab?.checking != true,
                  let window = origin.viewIfLoaded?.window, peer.viewIfLoaded?.window === window else { return nil }
            return .init(pane: id, tab: peer.activeID, visit: peer.locationVisitID,
                title: "Pane \(index + 1) — \(peer.location.displayName)")
        }
    }

    private func addPaneMenu(_ title: String, to menu: NSMenu, action: Selector, for choices: [PaneVisit]) {
        func add(_ title: String, to menu: NSMenu, for destination: PaneVisit) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = destination
        }
        if choices.count == 1, let destination = choices.first {
            add(title, to: menu, for: destination)
        } else if !choices.isEmpty {
            let parent = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            submenu.autoenablesItems = false
            for destination in choices { add(destination.title, to: submenu, for: destination) }
            parent.submenu = submenu
        }
    }

    @objc func openSelectedFolderInNewTab() { openSelectedFolder(in: nil) }

    var canOpenCurrentFolderInNewTab: Bool {
        guard hasCurrentPage, let page, page.canOpenCurrentFolderInNewTab, let location = page.browserPath.last,
              let browser, browser.currentGoogleDriveTab === self, browser.isActiveCommandPane, browser.canOpenBrowserTab,
              browser.location == .googleDrive(location), let window = browser.viewIfLoaded?.window else { return false }
        return window.isKeyWindow || browser.isControlledVerification
    }

    @discardableResult func openCurrentFolderInNewTab() -> Bool {
        guard canOpenCurrentFolderInNewTab else { return false }
        return beginAction(message: "Opening a new Google Drive tab…") { [self] context in
            try context.requirePresentation()
            let opened = try await session.openCurrentFolderInNewTab(from: context.page)
            guard let location = opened.browserPath.last else { throw GoogleDriveFailure.changed }
            do {
                try context.requirePresentation()
                let browser = context.browser
                let nickname = browser.tabs[browser.activeIndex].connectionName(for: browser.location)
                guard browser.canOpenBrowserTab, ApplicationGoogleDrive.shared.installDriveFolderTab(
                    opened, relatedTo: self, from: browser, in: browser, nickname: nickname) else { throw GoogleDriveFailure.changed }
                browser.focusBrowserContent()
            } catch {
                await session.closeBrowser(location.browserID)
                throw error
            }
            return nil
        }
    }

    @objc func showSelectedInMyDrive() {
        guard hasCurrentPage, let item = selected,
              item.canShowFileShortcutTarget || page?.allowsShowingInMyDrive(item) == true,
              browser?.canOpenBrowserTab == true else { return }
        let isShortcut = item.canShowFileShortcutTarget
        beginAction(for: item, message: isShortcut ? "Checking the file shortcut in My Drive…" : "Checking the item’s folder in My Drive…") {
            [self] context in
            let target = if isShortcut { try await session.showFileShortcutTarget(id: item.id, from: context.page) }
                else { (page: try await session.openCollectionItemInMyDrive(id: item.id, from: context.page), itemID: item.id) }
            let opened = target.page
            guard let location = opened.browserPath.last else { throw GoogleDriveFailure.changed }
            do {
                try context.requirePresentation()
                guard context.browser.canOpenBrowserTab, ApplicationGoogleDrive.shared.installDriveFolderTab(
                    opened, relatedTo: self, from: context.browser, in: context.browser, revealing: target.itemID)
                else { throw GoogleDriveFailure.changed }
            } catch {
                await session.closeBrowser(location.browserID)
                throw error
            }
            context.browser.focusBrowserContent()
            return nil
        }
    }

    @objc private func openSelectedFolderInOtherPane(_ sender: NSMenuItem) {
        guard let destination = sender.representedObject as? PaneVisit else { return }
        openSelectedFolder(in: destination)
    }

    private func openSelectedFolder(in destination: PaneVisit?) {
        guard let folder = selected else { return }
        let shortcut = folder.canFollowFolderShortcut
        guard shortcut ? destination == nil && canFollowFolderShortcut : canOpenFolder else { return }
        beginAction(for: folder, message: shortcut ? "Checking the Google Drive shortcut…"
            : "Checking the selected Google Drive folder…") { [self] context in
            @MainActor func currentDestination() -> BrowserViewController? {
                let origin = context.browser
                guard let destination else { return origin.canOpenBrowserTab ? origin : nil }
                guard availablePaneVisits(from: origin).contains(destination) else { return nil }
                return origin.workspace?.browsers[destination.pane]
            }
            guard let peer = currentDestination() else { throw GoogleDriveFailure.changed }
            let opened = if shortcut { try await session.openFolderShortcut(id: folder.id, from: context.page) }
                else { try await session.openChildInSeparateBrowser(id: folder.id, from: context.page) }
            guard let root = opened.browserPath.last else { throw GoogleDriveFailure.changed }
            do {
                try context.requirePresentation()
                guard currentDestination() === peer,
                      ApplicationGoogleDrive.shared.installDriveFolderTab(opened, relatedTo: self, from: context.browser, in: peer) else {
                    throw GoogleDriveFailure.changed
                }
            } catch {
                await session.closeBrowser(root.browserID)
                throw error
            }
            if peer !== context.browser { peer.workspace?.activate(peer, focus: true) }
            else { peer.focusBrowserContent() }
            return nil
        }
    }

    private func receivingDrive(in visit: PaneVisit, from origin: BrowserViewController,
                                allowsOtherAccount: Bool = false) -> GoogleDriveBrowserTabController? {
        guard let peer = origin.workspace?.browsers[visit.pane], peer.activeID == visit.tab, peer.locationVisitID == visit.visit,
              !peer.isBrowserSuspended, let destination = peer.currentGoogleDriveTab else { return nil }
        if destination.session !== session {
            guard allowsOtherAccount, let source = page, source.showsAccountDrive,
                  !source.isSharedDriveBrowser, !source.isAccountCollection, source.namePrefix == nil, !source.starredOnly,
                  let identity = source.reconnectIdentity, let received = destination.page?.reconnectIdentity, received != identity,
                  destination.canReceiveConnectedCopy, !peer.isReadOnlyFileSession else { return nil }
            return destination
        }
        if let page, page.isSharedDriveBrowser {
            guard destination.hasCurrentPage, destination.page?.allowsReceivingSharedDriveCopy(from: page) == true else { return nil }
        } else {
            guard destination.canAddItems else { return nil }
        }
        return destination
    }

    private var paneCopyChoices: [PaneVisit] {
        guard hasCurrentPage, page?.isAccountCollection == false, reviewHistory != nil, let selected, let browser else { return [] }
        return availablePaneVisits(from: browser).filter { copyReceiver(for: selected, in: $0, from: browser) != nil }
    }

    var canCopyToOtherDrivePane: Bool { !paneCopyChoices.isEmpty }

    private func copyReceiver(for item: GoogleDriveSelectedItem, in visit: PaneVisit,
                              from origin: BrowserViewController) -> GoogleDriveBrowserTabController? {
        guard reviewHistory != nil, let receiver = receivingDrive(in: visit, from: origin, allowsOtherAccount: true) else { return nil }
        if receiver.session !== session {
            if !item.isFolder { return item.canDuplicateFile ? receiver : nil }
            guard let page, receiver.page?.allowsReceivingFolderCopyAcrossAccounts(item, from: page) == true else { return nil }
            return receiver
        }
        if item.isFolder {
            guard let page, receiver.browser?.isReadOnlyFileSession == false,
                  receiver.page?.allowsReceivingMyDriveFolderCopy(item, from: page) == true else { return nil }
        } else if !item.canDuplicateFile && !item.canCopyWithinSharedDrive { return nil }
        return receiver
    }

    private var showsMoveFolder: Bool {
        guard let page else { return false }
        return page.showsAccountDrive && !page.isSharedDriveBrowser && !page.isAccountCollection
            && page.namePrefix == nil && !page.starredOnly && loadedNameQuery.isEmpty
    }

    private var paneMoveChoices: [PaneVisit] {
        guard hasCurrentPage, showsMoveFolder, selected?.canMoveInMyDrive == true, moveHistory != nil, let browser else { return [] }
        return availablePaneVisits(from: browser).filter { receivingDrive(in: $0, from: browser)?.showsMoveFolder == true }
    }

    var canMoveToOtherDrivePane: Bool { !paneMoveChoices.isEmpty }
    var moveToOtherPaneTitle: String {
        selected?.isFolder == true ? "Move Folder to Other Drive Pane…" : "Move to Other Drive Pane…"
    }

    func copySelectedItemToOtherPane() {
        if let source = selected { copySelectedItem(source, to: paneCopyChoices) }
    }

    @objc private func copySelectedItemToOtherPane(_ sender: NSMenuItem) {
        guard let destination = sender.representedObject as? PaneVisit, paneCopyChoices.contains(destination),
              let source = selected else { return }
        copySelectedItem(source, to: [destination])
    }

    @discardableResult private func copySelectedItem(_ source: GoogleDriveSelectedItem, to destinations: [PaneVisit]) -> Bool {
        if !source.isFolder { return copySelectedFile(source, to: destinations) }
        guard !destinations.isEmpty else { return false }
        return beginAction(for: source, message: "Checking the Google Drive folder…") { [self] context in
            let title = "Copy Folder to Other Google Drive Pane"
            guard let visit = try await choosePane(destinations, title: title, in: context) else { return nil }
            guard let receiver = copyReceiver(for: source, in: visit, from: context.browser), let page = receiver.page else {
                throw GoogleDriveFailure.changed
            }
            let peerIsCurrent: @MainActor () -> Bool = { [weak self, weak receiver] in
                guard let self, let receiver else { return false }
                return copyReceiver(for: source, in: visit, from: context.browser) === receiver && receiver.page?.id == page.id
            }
            let target = publicationTarget(context, verifyingPublication: true, confirmingPeer: peerIsCurrent)
            let otherAccount = receiver.session === session ? nil : receiver.session
            guard let copied = try await GoogleDriveNewItems.copyFolder(source, in: target, to: (page, otherAccount))
            else { return nil }
            let message = Self.folderTransferMessage(copied, copying: true)
            if peerIsCurrent() {
                if copied.interruption == .checkChildActivity { receiver.updatePublicationReview(true, on: page) }
                receiver.showIncomingCopy(copied.folder, in: page, reporting: message)
            }
            return message
        }
    }

    private func choosePane(_ destinations: [PaneVisit], title: String, in context: ActionContext) async throws -> PaneVisit? {
        guard destinations.count > 1 else { return destinations.first }
        let choices = destinations.map { NativeChoiceSheet<PaneVisit>.Row(title: $0.title, detail: "", value: $0) }
        let sheet = NativeChoiceSheet(title: title, heading: "Choose a destination pane", confirm: "Choose Pane", rows: choices)
        guard let choice = await sheet.choose(in: context.parent) else { return nil }
        try context.requirePresentation()
        return choice
    }

    @discardableResult private func copySelectedFile(_ source: GoogleDriveSelectedItem, to destinations: [PaneVisit]) -> Bool {
        guard source.canDuplicateFile || source.canCopyWithinSharedDrive, !destinations.isEmpty else { return false }
        return beginAction(for: source, message: "Checking the other Google Drive pane…") { [self] context in
            guard let destination = try await choosePane(destinations, title: "Copy to Other Google Drive Pane", in: context) else { return nil }
            guard let receiver = copyReceiver(for: source, in: destination, from: context.browser), let page = receiver.page else {
                throw GoogleDriveFailure.changed
            }
            let crossAccount = receiver.session !== session
            let path = page.path.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
            let account = page.accountNickname ?? page.accountDisplayName ?? "Other Google Drive account"
            let folder = crossAccount ? account + " · " + path : path
            let sameDisplayPath = !crossAccount && context.page.path == page.path
            let sourceName = source.name as NSString
            let ext = sourceName.pathExtension
            let suggested = sameDisplayPath ? sourceName.deletingPathExtension + " copy" + (ext.isEmpty ? "" : "." + ext) : source.name
            let initial = GoogleDriveCopyHistory.validName(suggested) ? suggested : "Drive Copy"
            let hasConflict = page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let connectionKey = "google-drive:" + (page.accountDisplayName ?? root.browserID.uuidString)
            guard let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: "Copy to Other Google Drive Pane",
                detail: "Create a new copy of \(GoogleDriveFolderLocation.visibleName(source.name)) in \(folder). The copy inherits that folder’s sharing settings.",
                fieldLabel: "Copy name",
                confirmTitle: "Create Copy",
                in: context.browser,
                window: context.parent,
                connectionKey: connectionKey,
                hasConflict: hasConflict,
                acceptsName: GoogleDriveCopyHistory.validName
            ) else { return nil }
            let panesAreCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak receiver] in
                guard let self, let receiver, (try? context.requirePresentation()) != nil else { return false }
                return copyReceiver(for: source, in: destination, from: context.browser) === receiver && receiver.page?.id == page.id
            }
            guard panesAreCurrent() else { throw GoogleDriveFailure.changed }
            guard let history = reviewHistory else { throw GoogleDriveFailure.receiptUnavailable }
            let outcome = if crossAccount {
                try await session.copyFileToOtherAccount(id: source.id, named: name, from: context.page, to: page,
                    using: receiver.session, history: history, confirming: panesAreCurrent)
            } else {
                try await session.copyFileToOtherBrowser(id: source.id, named: name, from: context.page, to: page,
                    history: history, requireCurrentPanes: {
                        guard await panesAreCurrent() else { throw GoogleDriveFailure.changed }
                    })
            }
            if copyReceiver(for: source, in: destination, from: context.browser) === receiver, receiver.page?.id == page.id {
                receiver.showIncomingCopy(outcome, in: page)
            }
            if case .created(_, _, false) = outcome {
                return "Verified \(GoogleDriveFolderLocation.visibleName(name)) in \(folder)."
            }
            return GoogleDriveNewItems.message(for: outcome) + " Review Drive Activity in the receiving folder."
        }
    }

    func moveSelectedItemToOtherPane() { moveSelectedItem(to: paneMoveChoices) }

    @objc private func moveSelectedItemToOtherPane(_ sender: NSMenuItem) {
        guard let visit = sender.representedObject as? PaneVisit, paneMoveChoices.contains(visit) else { return }
        moveSelectedItem(to: [visit])
    }

    private func moveSelectedItem(to choices: [PaneVisit]) {
        guard let item = selected, item.canMoveInMyDrive, !choices.isEmpty, let history = moveHistory else { return }
        beginAction(for: item, message: "Checking both Google Drive folders…") { [self] context in
            let title = item.isFolder ? "Move Folder to Other Google Drive Pane" : "Move to Other Google Drive Pane"
            guard let visit = try await choosePane(choices, title: title, in: context) else { return nil }
            guard let receiver = receivingDrive(in: visit, from: context.browser), receiver.showsMoveFolder, let page = receiver.page else {
                throw GoogleDriveFailure.changed
            }
            let requireCurrentPanes: @Sendable () async throws -> Void = { @MainActor [weak self, weak receiver] in
                try context.requirePresentation()
                guard let self, let receiver, showsMoveFolder, receiver.showsMoveFolder,
                      availablePaneVisits(from: context.browser).contains(visit),
                      receivingDrive(in: visit, from: context.browser) === receiver,
                      receiver.page?.id == page.id else { throw GoogleDriveFailure.changed }
            }
            let selection = try await session.observeMove(id: item.id, from: context.page, to: page)
            try await requireCurrentPanes()
            guard await confirmMove(selection, to: page, in: context) else { return nil }
            try await requireCurrentPanes()
            actionStatus = item.isFolder ? "Moving the folder to the other Google Drive pane…" : "Moving the file to the other Google Drive pane…"
            syncControls()
            let outcome = try await session.moveItemToOtherBrowser(selection, from: context.page, to: page, history: history,
                requireCurrentPanes: requireCurrentPanes)
            if receivingDrive(in: visit, from: context.browser) === receiver, receiver.page?.id == page.id {
                if case .destinationVisible(let pending) = outcome {
                    if pending { receiver.updatePublicationReview(true, on: page) }
                    receiver.run(revealing: item.id) { try await self.session.navigate(from: page, to: .currentPage) }
                } else if case .needsReview = outcome {
                    receiver.updatePublicationReview(true, on: page)
                }
            }
            return await finishMove(outcome, name: selection.name, isFolder: selection.isFolder, from: context)
        }
    }

    private func confirmMove(_ selection: GoogleDriveMoveSelection, to page: GoogleDriveFolderPage,
                             in context: ActionContext) async -> Bool {
        #if DEBUG
        if context.browser.isControlledVerification { return acceptsMoveForVerification }
        #endif
        let alert = NSAlert()
        let name = GoogleDriveFolderLocation.visibleName(selection.name)
        let destination = page.path.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
        alert.messageText = "Move \(name) to the other Drive pane?"
        let change: String
        if !selection.isFolder { change = "The file will move to \(destination)." }
        else if selection.filesInFolder == 0 { change = "The empty folder will move to \(destination)." }
        else {
            let count = selection.filesInFolder.formatted()
            let files = selection.filesInFolder == 1 ? "file" : "files"
            change = "The folder and its \(count) \(files) will move to \(destination)."
        }
        alert.informativeText = change + " Google Drive applies the receiving folder’s sharing settings to the moved items."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move")
        return await ApplicationGoogleDrive.presentSheet(alert, in: context.parent) == .alertSecondButtonReturn && !Task.isCancelled
    }

    private func finishMove(_ outcome: GoogleDriveMoveOutcome, name: String, isFolder: Bool, from context: ActionContext) async -> String {
        let item = isFolder ? "folder" : "file"
        switch outcome {
        case .destinationVisible(let pending):
            if pending { retainDriveReview(in: context) }
            let shown = GoogleDriveFolderLocation.visibleName(name)
            let message = "Google Drive shows “\(shown)” in the receiving folder." + (pending ? " A local review record remains." : "")
            guard context.isCurrent(), let refreshed = try? await session.navigate(from: context.page, to: .firstPage), context.isCurrent() else {
                return message + " Refresh to update this listing."
            }
            actionTracksSelection = false
            present(refreshed)
            actionStatus = message
            return message
        case .originalFolderVisible:
            retainDriveReview(in: context)
            return "Google Drive still shows the \(item) in its original location. Review Drive Activity to check the move."
        case .notSubmittedWithPendingRecord:
            retainDriveReview(in: context)
            return "Move stopped before submission. Review Drive Activity to clear its local record."
        case .needsReview:
            retainDriveReview(in: context)
            return "Google Drive’s move result is uncertain. Open Review Drive Activity to check the \(item)."
        }
    }

    private func showIncomingCopy(_ outcome: GoogleDriveCopyOutcome, in page: GoogleDriveFolderPage, reporting message: String? = nil) {
        if GoogleDriveNewItems.requiresReview(outcome) { updatePublicationReview(true, on: page) }
        if case .created(let id, _, _) = outcome {
            run(revealing: id, reporting: message) { try await self.session.navigate(from: page, to: .currentPage) }
        } else {
            actionStatus = message ?? GoogleDriveNewItems.message(for: outcome)
            syncControls()
        }
    }

    func attach(to browser: BrowserViewController, location: GoogleDriveFolderLocation) {
        self.browser = browser
        table.behavior = browser.settings.behavior
        if let delivery, delivery.page.browserPath.last == location, isConnected {
            self.delivery = nil
            present(delivery.page, revealing: delivery.selectedID)
            return
        }
        delivery = nil
        guard isConnected, root.browserID == location.browserID else { connectionDidClose(); return }
        if let page, page.browserPath.last == location, page.namePrefix != nil || page.starredOnly {
            run { try await self.session.navigate(from: page, to: .firstPage) }
        } else {
            if page?.browserPath.last != location {
                page = nil
                loadedNameQuery = ""
                displayCurrentPage(preserving: [])
            }
            run { try await self.session.browse(location) }
        }
    }

    @objc private func firstPage() { navigate(.firstPage) }
    @objc private func previousPage() { navigate(.previousPage) }
    @objc private func nextPage() { navigate(.nextPage) }
    @objc private func refresh() { browser?.refresh(nil) }
    @objc private func stop() {
        guard fileAction?.isCancelled == false else { return }
        fileAction?.cancel()
        actionStatus = "Stopping Google Drive activity…"
        syncControls()
    }
    @objc private func disconnect() { ApplicationGoogleDrive.shared.disconnect(tab: self) }
    @objc private func switchAccount() {
        guard !checking, let browser else { return }
        ApplicationGoogleDrive.shared.switchAccount(from: self, in: browser)
    }
    @objc private func clearNameSearch() {
        guard page?.namePrefix != nil else { return }
        navigate(.clearNameSearch)
    }

    @objc private func checkAccountStorage() {
        guard canCheckAccountStorage else { return }
        beginAction(message: "Checking Google storage…") { [self] context in
            guard let account = context.page.reconnectIdentity else { throw GoogleDriveFailure.changed }
            let summary = try await session.checkAccountStorage(in: context.page)
            try context.requirePresentation()
            checkedAccountStorage = .init(account: account, summary: summary)
            return nil
        }
    }

    @objc private func toggleStarredOnly() {
        guard offersStarredFilter, hasCurrentPage, let page else { return }
        navigate(.starredOnly(!page.starredOnly))
    }

    @objc private func compareTextWithOtherPane() { browser?.compareTextFiles(nil) }

    @objc func findNames() {
        guard canSearchNames else { return }
        beginAction(message: "Choose a name to find in Google Drive.") { [self] context in
            guard let choice = await chooseNamePrefix(in: context) else { return nil }
            try context.requirePresentation()
            if choice.includeSubfolders { return try await findDescendantNames(choice.prefix, from: context) }
            actionStatus = "Checking names in this Google Drive folder…"
            syncControls()
            let found = try await session.navigate(from: context.page, to: .namePrefix(choice.prefix))
            guard context.isCurrent() else { return nil }
            actionStatus = nil
            present(found)
            return nil
        }
    }

    private func chooseNamePrefix(in context: ActionContext) async -> (prefix: String, includeSubfolders: Bool)? {
        #if DEBUG
        if context.browser.isControlledVerification { return chooseNamePrefixForVerification?().map { ($0, false) } }
        #endif
        let descendants = NSButton(checkboxWithTitle: "Include Subfolders", target: nil, action: nil)
        InterfaceMetrics.setFont(descendants, base: .systemFont(ofSize: NSFont.systemFontSize))
        let message = context.page.isSharedDriveBrowser ? "Find names that start with the text you enter in this Shared Drive."
            : "Find files and folders whose names start with the text you enter."
        let sheet = NativeTextInputSheet(title: "Find by Name in Google Drive", confirmTitle: "Find", message: message,
            initial: context.page.namePrefix ?? "", fieldLabel: "Name starts with", additionalControl: descendants) { value in
                GoogleDriveSession.validNamePrefix(value) ? nil : "Enter a name prefix of up to 256 UTF-8 bytes."
            }
        guard let prefix = await sheet.choose(in: context.parent) else { return nil }
        return (prefix, descendants.state == .on)
    }

    private func findDescendantNames(_ prefix: String, from context: ActionContext) async throws -> String? {
        actionStatus = "Checking names in this Drive folder and its subfolders…"
        syncControls()
        let report = try await session.findNamesInFolderTree(startingWith: prefix, in: context.page)
        try context.requirePresentation()
        guard !report.matches.isEmpty else {
            return report.isIncomplete ? "No matches in the folders checked · Partial search." : "No matching names in this folder tree."
        }
        let heading = report.matches.count == 1 ? "1 Match in the Folders Checked" : "\(report.matches.count.formatted()) Matches in the Folders Checked"
        let rows = report.matches.map { match -> NativeChoiceSheet<GoogleDriveFolderNameMatch>.Row in
            let path = match.containingFolder.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
            let detail = [path.isEmpty ? "This folder" : path, match.isFolder ? "Folder" : "File"].joined(separator: " · ")
            return .init(title: GoogleDriveFolderLocation.visibleName(match.name), detail: detail, value: match)
        }
        let count = report.foldersChecked.formatted()
        let note = report.isIncomplete ? "Partial search · \(count) folders checked" : "\(count) folders checked"
        let results = NativeChoiceSheet(title: "Google Drive Search Results", heading: heading, confirm: "Open Containing Folder",
            rows: rows, note: note, filterPrompt: rows.count > 8 ? "Filter names or folders" : nil)
        guard let match = await results.choose(in: context.parent) else { return nil }
        try await revealNameMatch(match, during: context)
        return nil
    }

    private func revealNameMatch(_ match: GoogleDriveFolderNameMatch, during context: ActionContext) async throws {
        try context.requirePresentation()
        actionStatus = "Checking the matching Drive item and its folder…"
        syncControls()
        let folder = try await session.revealContainingFolder(of: match, in: context.page)
        guard context.isCurrent() else { return }
        deliver(.init(page: folder, selectedID: match.id), to: context.browser)
    }
    @objc private func signOut() {
        let application = ApplicationGoogleDrive.shared
        guard !checking, let browser, browser.isActiveCommandPane, browser.view.window?.isKeyWindow == true,
              let shortcut = application.savedShortcuts.first(where: { $0.id == savedConnectionID }) else { return }
        application.forgetSaved(shortcut, from: browser)
    }

    private func navigate(_ destination: GoogleDriveFolderPage.Destination) {
        guard hasCurrentPage, let page else { return }
        run { try await self.session.navigate(from: page, to: destination) }
    }

    private func run(revealing id: String? = nil, reporting message: String? = nil,
                     _ operation: @escaping @MainActor () async throws -> GoogleDriveFolderPage) {
        guard let browser, browser.currentGoogleDriveTab === self, !browser.isBrowserSuspended else { return }
        let visit = browser.sessionID
        let prior = browser.listingTask
        let priorDriveListing = listing, stoppingAction = fileAction?.isCancelled == true ? fileAction : nil
        prior?.cancel()
        priorDriveListing?.cancel()
        busy = true
        failure = nil
        actionStatus = nil
        syncControls()
        let task = Task { [weak self, weak browser] in
            guard let self, let browser else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && isConnected && browser.sessionID == visit && browser.currentGoogleDriveTab === self
                    && !browser.isBrowserSuspended
            }
            await prior?.value
            await priorDriveListing?.value
            await stoppingAction?.value
            guard isCurrent() else { return }
            do {
                let loaded = try await operation()
                guard isCurrent() else { return }
                browser.listingTask = nil
                listing = nil
                deliver(.init(page: loaded, selectedID: id), to: browser)
                if let message, page?.id == loaded.id {
                    actionStatus = message
                    syncControls()
                }
            } catch {
                guard isCurrent() else { return }
                browser.listingTask = nil
                listing = nil
                busy = false
                failure = (error as? GoogleDriveFailure)?.userMessage ?? GoogleDriveFailure.folderListingUnavailable.userMessage
                syncControls()
            }
        }
        listing = task
        browser.listingTask = task
    }

    private func deliver(_ folder: FolderDelivery, to browser: BrowserViewController) {
        guard let location = folder.page.browserPath.last else { return }
        if browser.location == .googleDrive(location) { present(folder.page, revealing: folder.selectedID) }
        else {
            delivery = folder
            browser.navigate(to: .googleDrive(location))
        }
    }

    private func present(_ page: GoogleDriveFolderPage, revealing id: String? = nil) {
        let selection = selectedIDs
        let accountLabelChanged = self.page?.accountDisplayName != page.accountDisplayName
        if let check = checkedAccountStorage, check.account != page.reconnectIdentity { checkedAccountStorage = nil }
        if self.page?.browserPath.last != page.browserPath.last || self.page?.namePrefix != page.namePrefix { loadedNameQuery = "" }
        self.page = page
        if accountLabelChanged, let browser { browser.tabStrip.update(tabs: browser.tabs, activeID: browser.activeID) }
        table.tableColumn(withIdentifier: .init("modified"))?.title = if page.isRecentCollection { "Date Viewed" }
            else if page.isSharedWithMe { "Date Shared" } else { "Date Modified" }
        reconnectIdentity = page.reconnectIdentity
        busy = false
        failure = nil
        displayCurrentPage(preserving: selection)
        if let id {
            if revealVisibleItems([id]) == 1 {
                actionStatus = nil
            } else {
                actionStatus = page.hasNextPage ? "Match not shown on this page. Use Next Page to continue." : "The matching item is no longer shown. Refresh to check again."
            }
        }
        syncControls()
        browser?.updateBreadcrumbs()
        browser?.updateCanvasTransition()
        restoreActivityReview(on: page)
    }

    private var reviewHistory: GoogleDriveCopyHistory? {
        #if DEBUG
        if browser?.isControlledVerification == true, let reviewHistoryForVerification { return reviewHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { GoogleDriveCopyHistory(stateDirectory: $0) }
    }

    private var renameHistory: GoogleDriveRenameHistory? {
        #if DEBUG
        if browser?.isControlledVerification == true { return renameHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { .init(stateDirectory: $0) }
    }

    private var trashHistory: GoogleDriveTrashHistory? {
        #if DEBUG
        if browser?.isControlledVerification == true { return trashHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { .init(stateDirectory: $0) }
    }

    private var moveHistory: GoogleDriveMoveHistory? {
        #if DEBUG
        if browser?.isControlledVerification == true { return moveHistoryForVerification }
        #endif
        guard ApplicationGoogleDrive.available else { return nil }
        return AppStorageLocations.stateDirectory.map { .init(stateDirectory: $0) }
    }

    private enum ActivityRecord {
        case copy(GoogleDriveCopyReview), rename(GoogleDriveRenameReview), trash(GoogleDriveTrashReview)
        case move(GoogleDriveMoveReview)

        var id: UUID {
            switch self {
            case .copy(let copy): copy.id
            case .rename(let rename): rename.id
            case .trash(let change): change.id
            case .move(let move): move.id
            }
        }

        var name: String {
            switch self {
            case .copy(let copy): copy.name
            case .rename(let rename): rename.requestedName
            case .trash(let change): change.name
            case .move(let move): move.name
            }
        }

        func entry(canVerify: Bool) -> GoogleDriveNewItems.ReviewEntry<Self> {
            let title: String
            switch self {
            case .copy(let copy):
                let kind = copy.isFolder ? "Folder" : copy.isUploadedFile ? "Upload" : "Text copy"
                title = GoogleDriveFolderLocation.visibleName(copy.name) + " · " + kind
            case .rename(let rename):
                let source = GoogleDriveFolderLocation.visibleName(rename.originalName)
                let target = GoogleDriveFolderLocation.visibleName(rename.requestedName)
                title = "Rename \(source) → \(target)"
            case .trash(let change):
                let verb = change.action == .restore ? "Restore" : "Move to Trash"
                title = "\(verb) · \(GoogleDriveFolderLocation.visibleName(change.name))"
            case .move(let move):
                title = "Move · \(GoogleDriveFolderLocation.visibleName(move.name))"
            }
            return .init(record: self, title: title, canVerify: canVerify)
        }
    }

    private struct ActivityReport {
        let entries: [GoogleDriveNewItems.ReviewEntry<ActivityRecord>]
        var notice: String? = nil
        var requiresReview: Bool { !entries.isEmpty || notice != nil }
    }

    private func activityReviews(on page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory) async throws -> ActivityReport {
        guard page.showsAccountDrive else {
            let entries = try await session.copyReviews(in: page, history: history).map { ActivityRecord.copy($0).entry(canVerify: true) }
            return .init(entries: entries)
        }
        var entries: [GoogleDriveNewItems.ReviewEntry<ActivityRecord>] = []
        var notices: [String] = []
        do {
            let copies = try await session.accountCopyActivity(in: page, history: history)
            entries = copies.map { ActivityRecord.copy($0.review).entry(canVerify: $0.isInCurrentFolder) }
        } catch GoogleDriveFailure.receiptUnavailable {
            notices.append("Couldn’t read local create and upload records.")
        }
        try Task.checkCancellation()
        if let renameHistory {
            do {
                let renames = try await session.accountRenameActivity(in: page, history: renameHistory)
                entries += renames.map { ActivityRecord.rename($0.review).entry(canVerify: $0.isInCurrentFolder) }
            } catch GoogleDriveFailure.receiptUnavailable {
                notices.append("Couldn’t read local rename records.")
            }
        }
        if let trashHistory {
            try Task.checkCancellation()
            do {
                let changes = try await session.accountTrashActivity(in: page, history: trashHistory)
                entries += changes.map { ActivityRecord.trash($0.review).entry(canVerify: $0.canVerify) }
            } catch GoogleDriveFailure.receiptUnavailable {
                notices.append("Couldn’t read local Trash records.")
            }
        }
        if let moveHistory {
            try Task.checkCancellation()
            do {
                let moves = try await session.accountMoveActivity(in: page, history: moveHistory)
                entries += moves.map { ActivityRecord.move($0.review).entry(canVerify: $0.canVerify) }
            } catch GoogleDriveFailure.receiptUnavailable {
                notices.append("Couldn’t read local move records.")
            }
        }
        return .init(entries: entries, notice: notices.isEmpty ? nil : notices.joined(separator: " "))
    }

    private func updatePublicationReview(_ pending: Bool, on page: GoogleDriveFolderPage) {
        reviewObservation?.task.cancel()
        publicationReviewFolder = pending ? page.browserPath.last : nil
    }

    private func restoreActivityReview(on page: GoogleDriveFolderPage) {
        guard let browser, browser.currentGoogleDriveTab === self, let folder = page.browserPath.last,
              Self.acceptsPublicationReview(page), let history = reviewHistory else { return }
        let visit = browser.locationVisitID, id = UUID(), prior = reviewObservation?.task
        prior?.cancel()
        let task = Task { [weak self, weak browser] in
            defer { if self?.reviewObservation?.id == id { self?.reviewObservation = nil } }
            await prior?.value
            guard !Task.isCancelled, let self, let observation = try? await activityReviews(on: page, history: history),
                  let browser, !Task.isCancelled, isConnected, !browser.isBrowserSuspended,
                  browser.currentGoogleDriveTab === self, browser.locationVisitID == visit, self.page?.id == page.id,
                  browser.location == .googleDrive(folder) else { return }
            let pendingFolder = observation.requiresReview ? folder : nil
            if publicationReviewFolder != pendingFolder {
                publicationReviewFolder = pendingFolder
                syncControls()
            }
        }
        reviewObservation = (id, task)
    }

    private func revealVisibleItems(_ ids: Set<String>) -> Int {
        let rows = IndexSet(visibleItems.indices.filter { ids.contains(visibleItems[$0].id) })
        guard let first = rows.first else { return 0 }
        table.selectRowIndexes(rows, byExtendingSelection: false)
        table.scrollRowToVisible(first)
        return rows.count
    }

    func filterPage(_ query: String) {
        guard canFilterPage, !loadedNameQuery.utf8.elementsEqual(query.utf8) else { return }
        let selection = selectedIDs
        loadedNameQuery = query
        displayCurrentPage(preserving: selection)
        syncControls()
    }

    private func displayedDate(for item: GoogleDriveSelectedItem) -> Date? {
        if page?.isRecentCollection == true { return item.lastViewedAt }
        if page?.isSharedWithMe == true { return item.sharedWithMeAt }
        return item.modifiedAt
    }

    private func displayCurrentPage(preserving selection: Set<String>) {
        let loaded = page?.items ?? []
        let shown = loadedNameQuery.isEmpty ? loaded : loaded.filter {
            $0.name.range(of: loadedNameQuery, options: .caseInsensitive) != nil
        }
        if let order = table.sortDescriptors.first {
            let values = shown.map { item in
                CloudFileListingView.Row(name: GoogleDriveFolderLocation.visibleName(item.name), isFolder: item.isFolder,
                    byteCount: item.byteCount.map(Int64.init), modifiedAt: displayedDate(for: item), kindLabel: item.browserKind.label)
            }
            visibleItems = CloudFileListingView.sorted(Array(shown.indices), in: values, by: order).map { shown[$0] }
        } else { visibleItems = shown }
        table.reloadData()
        let rows = IndexSet(visibleItems.indices.filter { selection.contains(visibleItems[$0].id) })
        if rows.isEmpty { table.deselectAll(nil) }
        else { table.selectRowIndexes(rows, byExtendingSelection: false) }
    }

    private struct ActionContext: Sendable {
        let page: GoogleDriveFolderPage
        let parent: NSWindow
        let browser: BrowserViewController
        let ownsVisit: @MainActor @Sendable () -> Bool

        @MainActor func isCurrent() -> Bool { !Task.isCancelled && ownsVisit() }

        @MainActor func requirePresentation() throws {
            try Task.checkCancellation()
            guard isCurrent(), parent.attachedSheet == nil,
                  parent.isKeyWindow || browser.isControlledVerification else { throw GoogleDriveFailure.changed }
        }
    }

    @discardableResult
    private func beginAction(for item: GoogleDriveSelectedItem? = nil, tracksSelection: Bool = false,
                             requiresActivePane: Bool = true, requiresKeyWindow: Bool = true, message: String,
                             perform: @escaping @MainActor (ActionContext) async throws -> String?) -> Bool {
        guard hasCurrentPage, let page, let browser, browser.currentGoogleDriveTab === self,
              (!requiresActivePane || browser.isActiveCommandPane), !browser.isBrowserSuspended, let parent = browser.view.window,
              parent.attachedSheet == nil, (!requiresKeyWindow || parent.isKeyWindow || browser.isControlledVerification) else { return false }
        let visit = browser.sessionID, revision = selectionRevision
        let needsSelection = item != nil || tracksSelection
        let context = ActionContext(page: page, parent: parent, browser: browser) { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return isConnected && self.page?.id == page.id
                && (!needsSelection || selectionRevision == revision) && (item == nil || selected?.id == item?.id)
                && browser.sessionID == visit && browser.currentGoogleDriveTab === self
                && (!requiresActivePane || browser.isActiveCommandPane) && !browser.isBrowserSuspended && browser.view.window === parent
        }
        actionTracksSelection = needsSelection
        actionStatus = message
        fileAction = Task { [self] in
            defer {
                actionProgress = nil
                fileAction = nil
                actionTracksSelection = false
                syncControls()
            }
            do {
                let result = try await perform(context)
                if context.ownsVisit() { actionStatus = result ?? (Task.isCancelled ? "Stopped." : nil) }
            } catch {
                if context.ownsVisit() {
                    actionStatus = Task.isCancelled ? "Stopped." : (error as? GoogleDriveFailure)?.userMessage
                        ?? (error as? FileOperationFailure)?.userMessage ?? GoogleDriveFailure.serviceUnavailable.userMessage
                }
            }
        }
        syncControls()
        return true
    }

    private func openText(_ item: GoogleDriveSelectedItem) {
        beginAction(for: item, message: "Reading the selected Google Drive file…") { [self] context in
            let result = try await session.readTextSnapshot(id: item.id, in: context.page)
            try context.requirePresentation()
            if let prior = documents[item.id] {
                await prior.closeAndDrain()
                try context.requirePresentation()
            }
            guard documents.count < 3 else { return "Close another Google Drive snapshot to open this file." }
            let switchToEdit: (() -> Void)? = self.canEditLocalCopy ? { [weak self] in self?.editLocalCopy() } : nil
            let snapshot = ApplicationGoogleDrive.makeTextSnapshot(result, settings: context.browser.settings,
                                                                   onSwitchToEditMode: switchToEdit)
            documents[item.id] = snapshot
            snapshot.didClose = { [weak self, weak snapshot] _ in
                guard let self, documents[item.id] === snapshot else { return }
                documents.removeValue(forKey: item.id)
            }
            snapshot.show(visible: !context.browser.isControlledVerification)
            return "Opened a read-only Google Drive snapshot."
        }
    }

    @objc func browseVersions() {
        guard canBrowseVersions, let item = selected else { return }
        versionHistorySummary = nil
        beginAction(for: item, message: "Checking Google Drive version history…") { [self] context in
            let roots = context.browser.chosenCloudRoots
            let report = try await session.versionHistory(id: item.id, in: context.page)
            try context.requirePresentation()
            versionHistorySummary = (context.page.id, selectionRevision, report.versions.count, report.hasMoreResults,
                report.isWorkspaceHistory ? nil : report.versions.count(where: \.isRetained))
            syncControls()
            if report.isWorkspaceHistory {
                let alert = Self.workspaceHistoryAlert(report)
                let exportsVersion: Bool
                #if DEBUG
                if context.browser.isControlledVerification {
                    workspaceHistoryAlertForVerification?(alert)
                    exportsVersion = workspacePDFChoiceForVerification != nil && report.canExportWorkspaceVersion
                } else { exportsVersion = await alert.beginSheetModal(for: context.parent) == .alertSecondButtonReturn }
                #else
                exportsVersion = await alert.beginSheetModal(for: context.parent) == .alertSecondButtonReturn
                #endif
                guard exportsVersion else { return nil }
                try context.requirePresentation()
                return try await exportWorkspacePDF(from: report, in: context)
            }
            guard !report.versions.isEmpty else { return "Google Drive didn’t return any versions for this file." }
            guard let choice = await chooseVersion(from: report, in: context) else { return nil }
            try context.requirePresentation()
            if case .download(let id) = choice {
                return try await downloadEarlierVersion(id, from: report, in: context, initialRoots: roots)
            }
            if case .keepForever(let id) = choice {
                return try await keepVersionForever(id, from: report, in: context)
            }
            if case .compare(let id) = choice {
                let pair = try await session.compareTextVersion(id: id, from: report, in: context.page)
                try context.requirePresentation()
                return presentVersionComparison(pair, in: context)
            }
            if case .editLocalCopy = choice, !canEditHistoricalDraft(from: report, id: choice.revisionID, in: context) {
                throw GoogleDriveFailure.unsupportedItem
            }
            let saved = try await session.readTextVersion(id: choice.revisionID, from: report, in: context.page)
            try context.requirePresentation()
            if case .editLocalCopy = choice {
                let origin = await draftOrigin(on: context.page, original: item)
                try context.requirePresentation()
                return try await ApplicationGoogleDrive.editHistoricalLocalCopy(saved, of: item,
                    from: context.browser, in: context.parent, origin: origin, whileCurrent: context.isCurrent)
            }
            await historicalDocument?.closeAndDrain()
            try context.requirePresentation()
            let name = GoogleDriveFolderLocation.visibleName(saved.fileName)
            let date = saved.version.modifiedAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
            let caption = ["Read-only saved version", date, saved.version.modifiedBy].compactMap { $0 }.joined(separator: " · ")
            let snapshot = NativeTextSnapshotController(contents: saved.contents, filename: name, title: name + " — Saved Version",
                location: .remoteSnapshot(server: "Google Drive", path: name, captured: Date()),
                status: caption, settings: context.browser.settings)
            historicalDocument = snapshot
            snapshot.didClose = { [weak self, weak snapshot] _ in
                if self?.historicalDocument === snapshot { self?.historicalDocument = nil }
            }
            snapshot.show(visible: !context.browser.isControlledVerification)
            return "Opened the saved Google Drive version read only."
        }
    }

    fileprivate var reportedVersions: String? {
        guard isConnected, let summary = versionHistorySummary, summary.page == page?.id,
              summary.selection == selectionRevision else { return nil }
        guard summary.count > 0 else { return summary.isPartial ? "Version history incomplete" : "No versions reported" }
        let count = summary.count == 1 ? "1 version shown" : "\(summary.count.formatted()) versions shown"
        let retained = summary.retained.flatMap { $0 > 0 ? "\($0.formatted()) marked Keep Forever" : nil }
        return [count, summary.isPartial ? "Partial history" : nil, retained].compactMap { $0 }.joined(separator: " · ")
    }

    private static func workspaceHistoryAlert(_ report: GoogleDriveVersionHistory) -> NSAlert {
        let name = GoogleDriveFolderLocation.visibleName(String(report.fileName.prefix(120)))
        let alert = NSAlert()
        alert.messageText = "Google Workspace Version History"
        alert.addButton(withTitle: "Done")
        if report.canExportWorkspaceVersion { alert.addButton(withTitle: "Export a Version as PDF…") }
        var details = [report.versions.isEmpty ? "Google Drive returned no versions for “\(name)”." :
            "Reported versions of “\(name)”, newest shown first."]
        if report.hasMoreResults { details.append("This report shows part of the available history.") }
        details.append("The Google editor may show older versions.")
        alert.informativeText = details.joined(separator: "\n")
        guard !report.versions.isEmpty else { return alert }
        let lines = report.versions.map { version -> String in
            let date = version.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Date unavailable"
            let published = switch version.isPublished {
            case true?: version.publishedOutsideOrganization ? "Published outside organization" : "Published"
            case false?: "Not published"
            case nil: "Publishing status unavailable"
            }
            let facts = [date, version.modifiedBy].compactMap { $0 } + [published]
                + (version.publishesRevisionsAutomatically ? ["Automatically republishes"] : [])
            return facts.joined(separator: " · ")
        }
        alert.accessoryView = readOnlyReportText(lines.joined(separator: "\n\n"), label: "Reported Google Workspace versions",
            height: CGFloat(min(290, max(85, lines.count * 37))))
        return alert
    }

    private func exportWorkspacePDF(from report: GoogleDriveVersionHistory, in context: ActionContext) async throws -> String? {
        let rows = report.versions.map { version in
            NativeChoiceSheet<String>.Row(title: version.modifiedAt?.formatted(date: .abbreviated, time: .shortened)
                ?? "Date unavailable", detail: version.modifiedBy ?? "", value: version.id)
        }
        let sheet = NativeChoiceSheet(title: "Export Google Workspace Version",
            heading: GoogleDriveFolderLocation.visibleName(String(report.fileName.prefix(120))),
            confirm: "Open PDF in Browser", rows: rows,
            note: "Google opens the PDF export in your browser using the browser’s signed-in account.")
        let chosen: String?
        #if DEBUG
        if context.browser.isControlledVerification {
            chosen = sheet.contentForVerification.flatMap { workspacePDFChoiceForVerification?(report, $0) }
        } else { chosen = await sheet.choose(in: context.parent) }
        #else
        chosen = await sheet.choose(in: context.parent)
        #endif
        guard let chosen, rows.contains(where: { $0.value == chosen }) else { return nil }
        if sheet.isReturningKeyFocus { context.parent.makeKeyAndOrderFront(nil) }
        try context.requirePresentation()
        let address = try await session.workspaceVersionPDFAddress(id: chosen, from: report, in: context.page)
        try context.requirePresentation()
        let opened: Bool
        #if DEBUG
        if context.browser.isControlledVerification { opened = workspacePDFLaunchForVerification?(address) == true }
        else { opened = NSWorkspace.shared.open(address) }
        #else
        opened = NSWorkspace.shared.open(address)
        #endif
        return opened ? "Opened the selected version’s PDF export in your browser." : "Your browser could not be opened."
    }

    @objc func copyEarlierVersion() {
        guard canCopyEarlierVersion, let item = selected else { return }
        beginAction(for: item, message: "Checking earlier Google Drive versions…") { [self] context in
            let report = try await session.versionHistory(id: item.id, in: context.page)
            try context.requirePresentation()
            let rows = report.versions.filter { report.canCopyAsNewFile($0.id) }.map { version in
                NativeChoiceSheet<String>.Row(
                    title: version.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Date unavailable",
                    detail: version.byteCount.map { FileSizeText.unsigned(UInt64($0)) } ?? "", value: version.id)
            }
            guard !rows.isEmpty else { return "No eligible Keep Forever versions up to 4 MiB were reported for this file." }
            let sheet = NativeChoiceSheet(title: "Copy Earlier Google Drive Version",
                heading: GoogleDriveFolderLocation.visibleName(report.fileName), confirm: "Choose Version", rows: rows,
                note: report.hasMoreResults ? "Google Drive reported more versions beyond this page." : nil)
            let chosen: String?
            #if DEBUG
            if context.browser.isControlledVerification {
                chosen = sheet.contentForVerification.flatMap { chooseEarlierCopyVersionForVerification?(report, $0) }
            } else { chosen = await sheet.choose(in: context.parent) }
            #else
            chosen = await sheet.choose(in: context.parent)
            #endif
            guard let chosen, rows.contains(where: { $0.value == chosen }) else { return nil }
            if sheet.isReturningKeyFocus { context.parent.makeKeyAndOrderFront(nil) }
            try context.requirePresentation()
            guard let outcome = try await GoogleDriveNewItems.copyEarlierVersion(chosen, from: report,
                to: publicationTarget(context, verifyingPublication: true)) else { return nil }
            return await finishPublication(outcome, from: context)
        }
    }

    private func canEditHistoricalDraft(from report: GoogleDriveVersionHistory, id: String, in context: ActionContext) -> Bool {
        AppFeatureAvailability.policy.edition == .development && !context.browser.isReadOnlyFileSession
            && context.browser.recoverableFileOperations != nil && context.browser.canRunExclusiveFileCommand
            && report.versions.contains { $0.id == id && $0.canViewText && !$0.isCurrent && $0.isRetained }
    }

    private func chooseVersion(from report: GoogleDriveVersionHistory, in context: ActionContext) async -> VersionChoice? {
        let allowsDownload = !context.browser.isReadOnlyFileSession && context.browser.recoverableFileOperations != nil
            && context.browser.canRunExclusiveFileCommand
        let hasText = report.versions.contains(where: \.canViewText)
        let hasDownload = allowsDownload && report.versions.contains(where: \.canDownload)
        let allowsKeeping = !context.browser.isReadOnlyFileSession
        let hasKeeping = allowsKeeping && report.versions.contains(where: \.canKeepForever)
        let rows = report.versions.map { version in
            let date = version.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Date unavailable"
            let canKeep = allowsKeeping && version.canKeepForever
            let kind = if version.isCurrent { "Current version" }
                else if version.canViewText { "Saved text version" }
                else if hasDownload && version.canDownload { "Saved version · Download only" }
                else if version.isRetained { "Saved version · Preview unavailable" }
                else if canKeep { "Eligible for Keep Forever" }
                else { "Version info only" }
            let size = version.byteCount.map { FileSizeText.unsigned(UInt64($0)) }
            let detail = [kind, version.modifiedBy, size].compactMap { $0 }.joined(separator: " · ")
            return NativeChoiceSheet<VersionChoice>.Row(title: date, detail: detail, value: .open(version.id),
                isEnabled: version.canViewText || (hasDownload && version.canDownload) || canKeep,
                confirmationTitle: !hasText && canKeep ? "Keep Forever…" : nil,
                additionalTitle: hasText && canKeep ? "Keep Forever…" : nil)
        }
        let note = report.hasMoreResults
            ? "Showing the first page returned by Google Drive. Open the file in your browser for more history."
            : "Google Drive may omit older versions. It only allows downloads of versions marked Keep Forever."
        typealias Button = NativeChoiceSheet<VersionChoice>.Button
        let canOpen: (VersionChoice) -> Bool = { choice in
            report.versions.contains { $0.id == choice.revisionID && $0.canViewText }
        }
        let open = Button(title: "Open Version", admits: canOpen) { choice, _ in .open(choice.revisionID) }
        let compare: Button? = hasText && report.canCompareCurrentText
            ? .init(title: "Compare to Current", identifier: "drive-compare-current-version", admits: canOpen) { choice, _ in
                .compare(choice.revisionID)
            } : nil
        func downloadOrKeep(_ choice: VersionChoice) -> VersionChoice? {
            guard let version = report.versions.first(where: { $0.id == choice.revisionID }) else { return nil }
            if allowsDownload, version.canDownload { return .download(version.id) }
            if allowsKeeping, version.canKeepForever { return .keepForever(version.id) }
            return nil
        }
        let versionAction: Button? = hasDownload || hasKeeping
            ? .init(title: hasDownload ? "Download Version…" : "Keep Forever…", identifier: "drive-version-action",
                admits: { downloadOrKeep($0) != nil }) { choice, _ in downloadOrKeep(choice) ?? choice } : nil
        let editableCopy: Button? = report.versions.contains(where: { canEditHistoricalDraft(from: report, id: $0.id, in: context) })
            ? .init(title: "Edit a Local Copy…", identifier: "drive-edit-earlier-version-copy",
                admits: { [weak self] in self?.canEditHistoricalDraft(from: report, id: $0.revisionID, in: context) == true }) { choice, _ in
                .editLocalCopy(choice.revisionID)
            } : nil
        let sheet = NativeChoiceSheet(title: "Google Drive Version History",
            heading: GoogleDriveFolderLocation.visibleName(report.fileName), rows: rows,
            primary: hasText ? open : versionAction ?? open, alternate: compare, additional: hasText ? versionAction : nil, note: note,
            selectionAction: editableCopy, size: .init(width: hasText && versionAction != nil ? 660 : 568,
                height: editableCopy == nil ? 365 : 401))
        #if DEBUG
        if context.browser.isControlledVerification {
            guard let view = sheet.contentForVerification, let choice = chooseVersionForVerification?(report, view) else { return nil }
            switch choice {
            case .open: return open.canChoose(choice) ? choice : nil
            case .compare: return compare?.canChoose(choice) == true ? choice : nil
            case .editLocalCopy: return editableCopy?.canChoose(choice) == true ? choice : nil
            case .download, .keepForever:
                guard versionAction?.canChoose(choice) == true, downloadOrKeep(choice) == choice else { return nil }
                return choice
            }
        }
        #endif
        let choice = await sheet.choose(in: context.parent)
        if choice != nil, context.isCurrent(), sheet.isReturningKeyFocus { context.parent.makeKeyAndOrderFront(nil) }
        return choice
    }

    private func keepVersionForever(_ id: String, from report: GoogleDriveVersionHistory, in context: ActionContext) async throws -> String? {
        guard !context.browser.isReadOnlyFileSession,
              let version = report.versions.first(where: { $0.id == id && $0.canKeepForever }),
              let bytes = version.byteCount else { throw GoogleDriveFailure.unsupportedItem }
        let title = GoogleDriveFolderLocation.visibleName(report.fileName)
        let date = version.modifiedAt?.formatted(date: .abbreviated, time: .shortened)
        let details = [title, date, FileSizeText.unsigned(UInt64(bytes))].compactMap { $0 }.joined(separator: " · ")
        let alert = NSAlert()
        alert.messageText = "Keep this version on Google Drive?"
        alert.informativeText = details + "\n\nGoogle Drive counts this version toward storage and keeps it from being removed automatically."
        alert.addButton(withTitle: "Keep Forever")
        alert.addButton(withTitle: "Cancel")
        let accepted: Bool
        #if DEBUG
        if context.browser.isControlledVerification { accepted = confirmVersionRetentionForVerification?(alert) == true }
        else { accepted = await confirmVersionRetention(alert, in: context.parent) }
        #else
        accepted = await confirmVersionRetention(alert, in: context.parent)
        #endif
        guard accepted else { return nil }
        try context.requirePresentation()
        let previouslyRetained = versionHistorySummary?.retained
        versionHistorySummary?.retained = nil
        actionStatus = "Checking version retention with Google Drive…"
        syncControls()
        let outcome = try await session.keepVersionForever(id: id, from: report, in: context.page) {
            context.isCurrent() && !context.browser.isReadOnlyFileSession && context.parent.attachedSheet == nil
                && (context.parent.isKeyWindow || context.browser.isControlledVerification)
        }
        if outcome == .keptForever, context.isCurrent(), let previouslyRetained {
            versionHistorySummary?.retained = previouslyRetained + 1
        }
        return switch outcome {
        case .keptForever: "Google Drive will keep this version."
        case .unconfirmed: "Retention couldn’t be confirmed. Open Version History to check."
        }
    }

    private func confirmVersionRetention(_ alert: NSAlert, in parent: NSWindow) async -> Bool {
        let answer = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in
                if parent.attachedSheet === alert.window { parent.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        return answer == .alertFirstButtonReturn
    }

    private func downloadEarlierVersion(_ id: String, from report: GoogleDriveVersionHistory, in context: ActionContext,
                                        initialRoots: [URL]) async throws -> String? {
        let browser = context.browser
        guard !browser.isReadOnlyFileSession, browser.canRunExclusiveFileCommand else { throw FileOperationFailure.unavailable }
        let current: @MainActor @Sendable () -> Bool = { context.isCurrent() && !browser.isReadOnlyFileSession }
        let chooseDestination: (() -> URL?)?
        let staging: URL?
        #if DEBUG
        chooseDestination = versionDownloadDestinationForVerification
        staging = versionDownloadStagingForVerification ?? AppStorageLocations.stateDirectory
        #else
        chooseDestination = nil
        staging = AppStorageLocations.stateDirectory
        #endif
        actionStatus = "Choosing where to save the earlier version…"
        syncControls()
        let result = try await CloudDownloadPresentation.chooseAndPublish(
            named: CloudVersionPresentation.suggestedDownloadName(for: report.fileName), provider: "Google Drive",
            from: browser, in: context.parent, initialCloudRoots: initialRoots, current: current,
            chooseForVerification: chooseDestination) { [self] destination, operations, roots, access in
                actionStatus = "Downloading the earlier version…"
                syncControls()
                return try await session.prepareVersionDownload(id: id, from: report, in: context.page, to: destination,
                    using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                    receivedBytes: { @MainActor [weak self] received, total in
                        guard current(), let self else { return }
                        actionProgress = .init(completed: received, total: total)
                        syncControls()
                    }, confirming: current)
            }
        return result.map(CloudVersionPresentation.downloadStatus)
    }

    private func presentVersionComparison(_ pair: GoogleDriveVersionComparison, in context: ActionContext) -> String {
        let name = GoogleDriveFolderLocation.visibleName(pair.saved.fileName)
        let date = pair.saved.version.modifiedAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
        let before = ["Saved Version", date, pair.saved.version.modifiedBy].compactMap { $0 }.joined(separator: " · ")
        let settings = context.browser.settings
        let language = settings.editorPreferences.language(forFilename: name)
        let capture = EditorComparisonCapture(
            left: .init(text: pair.saved.contents.text, format: pair.saved.contents.format, language: language),
            right: .init(text: pair.current.text, format: pair.current.format, language: language))
        let labels = EditorComparisonWindow.Labels(title: "Google Drive Version Comparison", source: name,
            left: before, right: "Current on Google Drive",
            detail: "Read-only snapshots. Choose Version History again to check for further changes.", refresh: nil)
        let review = comparison ?? EditorComparisonWindow(relativeTo: context.parent, settings: settings,
            pointSize: CGFloat(settings.editorPreferences.basePointSize) * settings.interfaceSize.scale, labels: labels) {
                throw EditorComparisonLoadFailure.unavailable("Choose Version History again from Google Drive.")
            }
        comparison = review
        review.didClose = { [weak self, weak review] in
            if self?.comparison === review { self?.comparison = nil }
        }
        let opened = review.present(capture, labels: labels, visible: !context.browser.isControlledVerification)
        return opened ? "Opened the saved and current versions." : "The comparison is busy. Try again when it’s ready."
    }

    @objc private func compareWithLatest() {
        guard let item = selected, item.canViewText, let snapshot = documents[item.id],
              let baseline = snapshot.capturedContents else { return }
        beginAction(for: item, message: "Checking the selected Drive file for changes…") { [self] context in
            let latest = try await session.readTextSnapshot(id: item.id, in: context.page)
            try context.requirePresentation()
            guard documents[item.id] === snapshot, !snapshot.closed else { throw GoogleDriveFailure.changed }
            guard baseline.encoded != latest.contents.encoded else { return "The selected file still matches the open snapshot." }
            let (review, opened) = ApplicationGoogleDrive.showComparison(of: snapshot, baseline: baseline, latest: latest,
                in: context.parent, settings: context.browser.settings, reusing: comparison)
            comparison = review
            review.didClose = { [weak self, weak review] in
                if self?.comparison === review { self?.comparison = nil }
            }
            return opened ? "Opened the comparison." : "The comparison is busy. Try again when it’s ready."
        }
    }

    @objc private func previewSelectedWorkspacePDF() {
        guard let selected, selected.canPreviewWorkspacePDF else { return }
        previewImage(selected, asWorkspacePDF: true)
    }

    @objc private func exportWorkspacePDF() {
        guard canExportWorkspaceCopy, let selected, selected.canPreviewWorkspacePDF else { return }
        download(selected, to: nil, workspaceExport: .pdf)
    }

    @objc private func exportWorkspaceOfficeCopy() {
        guard canExportWorkspaceCopy, let selected, let office = selected.officeExport else { return }
        download(selected, to: nil, workspaceExport: office)
    }

    var canEditLocalCopy: Bool {
        page?.isAccountCollection != true && selected?.canEditLocalCopy == true && hasCurrentPage
            && browser?.recoverableFileOperations != nil
    }

    @objc func editLocalCopy() {
        guard page?.isAccountCollection != true, let item = selected, item.canEditLocalCopy,
              browser?.recoverableFileOperations != nil else { return }
        beginAction(for: item, message: "Reading the selected file for a local draft…") { [self] context in
            let result = try await session.readTextSnapshot(id: item.id, in: context.page)
            try context.requirePresentation()
            guard !context.browser.isControlledVerification else { return nil }
            let origin: GoogleDriveDraftOrigin? = if result.item.textRepresentation == .googleSheetsCSV { nil }
                else { await draftOrigin(on: context.page, original: result.item) }
            try context.requirePresentation()
            return try await ApplicationGoogleDrive.editLocalCopy(result, from: context.browser, in: context.parent,
                origin: origin, whileCurrent: context.isCurrent)
        }
    }

    @objc func openSharedItems() {
        openAccountCollection("Shared with Me", matches: \.isSharedWithMe) { [session] page in
            try await session.beginSharedBrowser(from: page)
        }
    }

    @objc func openStarred() {
        openAccountCollection("Starred", matches: \.isStarredCollection) { [session] page in
            try await session.beginStarredBrowser(from: page)
        }
    }

    @objc func openRecent() {
        openAccountCollection("Recently Viewed", matches: \.isRecentCollection) { [session] page in
            try await session.beginRecentBrowser(from: page)
        }
    }

    @objc func openSharedDrives() {
        openAccountCollection("Shared Drives", matches: \.isSharedDriveBrowser) { [session] page in
            try await session.beginSharedDrivesBrowser(from: page)
        }
    }

    @objc func openTrash() {
        openAccountCollection("Drive Trash", matches: \.isTrash) { [session] page in
            try await session.beginTrashBrowser(from: page)
        }
    }

    @objc func showSharedDriveTrash() {
        guard canReviewSharedDriveTrash else { return }
        beginAction(message: "Checking Shared Drive Trash…") { [self] context in
            let report = try await session.inspectSharedDriveTrash(in: context.page)
            try context.requirePresentation()
            guard let location = context.page.browserPath.last else { throw GoogleDriveFailure.changed }
            let alert = NSAlert()
            alert.messageText = report.folderName == nil ? "Shared Drive Trash" : "Trash in This Folder"
            let status: String
            let listing: CloudFileListingView?
            if report.items.isEmpty {
                status = report.isIncomplete ? "Some items could not be shown." : "Google reported no items in this Trash."
                listing = nil
            } else {
                let count = report.items.count
                status = (count == 1 ? "1 item" : "\(count.formatted()) items") + (report.isIncomplete ? " shown. This list is partial." : " shown.")
                let contents = CloudFileListingView()
                InterfaceMetrics.setRowHeight(contents.table, base: 25)
                contents.table.allowsMultipleSelection = false
                contents.show(report.items.map { item in
                    let reason = if let explicit = item.explicitlyTrashed { explicit ? "Moved to Trash" : "Parent in Trash" } else { "In Trash" }
                    return .init(name: item.name, isFolder: item.isFolder, byteCount: item.byteCount,
                        modifiedAt: item.trashedAt, location: reason)
                }, in: .googleDrive(location), locationTitle: "Status", dateTitle: "Date Trashed")
                contents.table.setAccessibilityLabel("Items in Shared Drive Trash")
                for (identifier, width) in [("name", 198.0), ("location", 128), ("size", 76), ("modified", 164)] {
                    contents.table.tableColumn(withIdentifier: .init(identifier))?.width = width
                }
                let table = contents.table
                let height = max(72, (table.rowHeight + table.intercellSpacing.height) * CGFloat(count) + 36)
                contents.setFrameSize(.init(width: 620, height: min(300, height)))
                alert.accessoryView = contents
                listing = contents
            }
            let offersRestore = trashHistory != nil && report.items.contains(where: \.canRestore)
            let detail = if offersRestore { "Select an eligible file to review restoring it to its original folder." }
                else { "Use Google Drive to restore items." }
            let locationName = [report.driveName, report.folderName].compactMap { $0 }.map(GoogleDriveFolderLocation.visibleName)
                .joined(separator: " › ")
            alert.informativeText = locationName + "\n" + status + (report.items.isEmpty ? "" : "\n\n" + detail)
            alert.addButton(withTitle: "Done")
            if offersRestore, let listing {
                let restore = alert.addButton(withTitle: "Review Restore…")
                restore.isEnabled = false
                listing.selectionDidChange = { [weak listing, weak restore] in
                    restore?.isEnabled = listing?.selectedSourceIndex.map { report.items[$0].canRestore } ?? false
                }
            }
            let response = await withTaskCancellationHandler {
                await alert.beginSheetModal(for: context.parent)
            } onCancel: {
                Task { @MainActor in
                    if context.parent.attachedSheet === alert.window { context.parent.endSheet(alert.window, returnCode: .cancel) }
                }
            }
            guard response == .alertSecondButtonReturn,
                  let index = listing?.selectedSourceIndex, let history = trashHistory, report.items[index].canRestore else { return nil }
            try context.requirePresentation()
            let selection = try await session.observeSharedDriveTrashRestore(report.items[index], in: context.page)
            try context.requirePresentation()
            guard await confirmTrashChange(selection, in: context) else { return nil }
            try context.requirePresentation()
            actionStatus = "Restoring the Shared Drive file…"
            syncControls()
            let outcome = try await session.applyTrashChange(selection, in: context.page, history: history)
            return await finishTrashChange(outcome, action: .restore, name: selection.name, isFolder: false, from: context)
        }
    }

    private func openAccountCollection(_ title: String, matches collection: KeyPath<GoogleDriveFolderPage, Bool>,
                                       register: @escaping @MainActor (GoogleDriveFolderPage) async throws -> GoogleDriveFolderLocation) {
        guard canBrowseDriveCollections else { return }
        beginAction(message: "Opening \(title)…") { [self] context in
            if let existing = context.browser.googleDriveTabs.first(where: { $0.value.session === session
                && $0.value.isConnected && $0.value.page?[keyPath: collection] == true }) {
                context.browser.selectTab(existing.key)
                return nil
            }
            let root = try await register(context.page)
            do {
                try context.requirePresentation()
                guard ApplicationGoogleDrive.shared.installRelatedDriveTab(root, relatedTo: self, in: context.browser) else {
                    throw GoogleDriveFailure.changed
                }
            } catch {
                await session.closeBrowser(root.browserID)
                throw error
            }
            return nil
        }
    }

    @objc func showProperties() {
        guard canShowProperties, let item = selected else { return }
        beginAction(for: item, message: "Checking Google Drive properties…") { [self] context in
            if mediaSummary != nil {
                mediaSummary = nil
                syncControls()
            }
            let properties = try await session.selectedItemProperties(id: item.id, in: context.page)
            try context.requirePresentation()
            if let media = properties.media {
                let summary = [GoogleDriveMediaPresentation.pixels(media), GoogleDriveMediaPresentation.duration(media)]
                    .compactMap { $0 }.joined(separator: " · ")
                if !summary.isEmpty { mediaSummary = (context.page.id, selectionRevision, summary) }
            }
            context.browser.showItemProperties(.drive(properties), relativeTo: context.parent,
                visible: !context.browser.isControlledVerification)
            return nil
        }
    }

    @objc private func showSharingDetails() {
        guard canReadSharing, let item = selected else { return }
        beginAction(for: item, message: "Checking Google Drive sharing…") { [self] context in
            let report = try await session.selectedItemSharing(id: item.id, in: context.page)
            try context.requirePresentation()
            let alert = Self.sharingAlert(for: item.name, report: report)
            let response = await alert.beginSheetModal(for: context.parent)
            guard report.canCheckAccessRequests, response == .alertSecondButtonReturn else { return nil }
            try context.requirePresentation()
            accessRequestSummary = nil
            actionStatus = "Checking Google Drive access requests…"
            syncControls()
            let requests = try await session.selectedItemAccessRequests(id: item.id, in: context.page)
            try context.requirePresentation()
            accessRequestSummary = (context.page.id, selectionRevision, requests.entries.count, requests.isPartial)
            syncControls()
            let requestsAlert = Self.accessRequestsAlert(for: item.name, report: requests)
            _ = await requestsAlert.beginSheetModal(for: context.parent)
            return nil
        }
    }

    @objc func showComments() {
        guard canReadComments, let item = selected else { return }
        beginAction(for: item, message: "Checking Google Drive comments…") { [self] context in
            commentSummary = nil
            syncControls()
            let report = try await session.selectedItemComments(id: item.id, in: context.page)
            try context.requirePresentation()
            let open = report.entries.count(where: { $0.resolved == false })
            commentSummary = (context.page.id, selectionRevision, open, report.entries.count, report.isPartial)
            let alert = Self.commentsAlert(for: item.name, report: report, open: open)
            #if DEBUG
            if context.browser.isControlledVerification {
                commentsAlertForVerification?(alert)
                return nil
            }
            #endif
            _ = await alert.beginSheetModal(for: context.parent)
            return nil
        }
    }

    fileprivate var reportedWorkspaceComments: String? {
        guard isConnected, let facts = commentSummary, facts.page == page?.id, facts.selection == selectionRevision
        else { return nil }
        if facts.partial { return "\(facts.total.formatted()) comments shown" }
        if facts.total == 0 { return "No comments reported" }
        if facts.open > 0 { return facts.open == 1 ? "1 open comment" : "\(facts.open.formatted()) open comments" }
        return facts.total == 1 ? "1 comment shown" : "\(facts.total.formatted()) comments shown"
    }

    fileprivate var reportedMediaMetrics: String? {
        guard isConnected, let mediaSummary, mediaSummary.page == page?.id, mediaSummary.selection == selectionRevision else { return nil }
        return mediaSummary.text
    }

    fileprivate var reportedAccessRequests: String? {
        guard isConnected, let facts = accessRequestSummary, facts.page == page?.id,
              facts.selection == selectionRevision else { return nil }
        if facts.count == 0 { return facts.partial ? "Access requests incomplete" : "No access requests reported" }
        let count = facts.count == 1 ? "1 access request" : "\(facts.count.formatted()) access requests"
        return facts.partial ? count + " shown" : count
    }

    private static func commentsAlert(for name: String, report: GoogleDriveCommentReport, open: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Google Drive Comments"
        alert.addButton(withTitle: "Done")
        let name = GoogleDriveFolderLocation.visibleName(String(name.prefix(120)))
        var details = if report.entries.isEmpty {
            [report.isPartial ? "There are no comments to show from this response." : "Google Drive reported no comments on “\(name)”."]
        } else {
            ["Top-level comments on “\(name)” · \(open.formatted()) open shown"]
        }
        if report.isPartial { details.append("Some comments could not be shown. Open the document in Google Drive for the full discussion.") }
        alert.informativeText = details.joined(separator: "\n")
        guard !report.entries.isEmpty else { return alert }
        let text = report.entries.map { entry in
            let date = entry.createdAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
            let status = entry.resolved.map { $0 ? "Resolved" : "Open" }
            let heading = [entry.author ?? "Unknown author", date, status].compactMap { $0 }.joined(separator: " · ")
            return heading + "\n" + entry.text
        }.joined(separator: "\n\n")
        alert.accessoryView = readOnlyReportText(text, label: "Reported Google Drive comments",
            height: CGFloat(min(280, max(105, report.entries.count * 72))))
        return alert
    }

    private static func sharingAlert(for name: String, report: GoogleDriveSharingReport) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Google Drive Sharing"
        alert.addButton(withTitle: "Done")
        if report.canCheckAccessRequests { alert.addButton(withTitle: "Access Requests…") }
        let name = GoogleDriveFolderLocation.visibleName(String(name.prefix(120)))
        var details = [report.entries.isEmpty ? "Google Drive returned no entries to show for \(name)."
            : "Access reported by Google Drive for \(name)."]
        if report.isIncomplete { details.append("This view shows part of the sharing list. Open the item in Google Drive for more.") }
        if report.inheritedPermissionsDisabled == true { details.append("Google reports that permission inheritance is disabled.") }
        alert.informativeText = details.joined(separator: "\n")
        guard !report.entries.isEmpty else { return alert }
        alert.accessoryView = readOnlyReportText(report.entries.map(Self.sharingRow).joined(separator: "\n\n"),
            label: "Reported Google Drive access", height: CGFloat(min(260, max(85, report.entries.count * 51))))
        return alert
    }

    private static func accessRequestsAlert(for name: String, report: GoogleDriveAccessRequests) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Google Drive Access Requests"
        alert.addButton(withTitle: "Done")
        let name = GoogleDriveFolderLocation.visibleName(String(name.prefix(120)))
        alert.informativeText = if report.isPartial {
            "This view shows part of the pending requests for “\(name)”. Open the item in Google Drive to review all requests."
        } else if report.entries.isEmpty {
            "Google Drive reported no pending access requests for “\(name)”."
        } else {
            "View pending requests for “\(name)”. Open the item in Google Drive to respond."
        }
        if !report.entries.isEmpty {
            let text = report.entries.map { entry in
                let roles = entry.roles.map { role in
                    let name = switch role.kind {
                    case .writer: "Editor"
                    case .commenter: "Commenter"
                    case .reader: "Viewer"
                    }
                    return role.isPublishedView ? name + " in Published View" : name
                }.joined(separator: ", ")
                let recipient = entry.recipient.flatMap { $0 == entry.requester ? nil : "For " + $0 }
                let date = entry.createdAt.map { $0.formatted(date: .abbreviated, time: .shortened) }
                let detail = [recipient, date, roles].compactMap { $0 }.joined(separator: " · ")
                return (entry.requester ?? "Unknown requester") + "\n" + detail
            }.joined(separator: "\n\n")
            alert.accessoryView = readOnlyReportText(text, label: "Pending Google Drive access requests",
                height: CGFloat(min(260, max(85, report.entries.count * 55))))
        }
        return alert
    }

    private static func readOnlyReportText(_ contents: String, label: String, height: CGFloat) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = .init(x: 0, y: 0, width: InterfaceMetrics.points(430), height: InterfaceMetrics.points(height))
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isRichText = false
            text.importsGraphics = false
            text.isAutomaticLinkDetectionEnabled = false
            text.font = .systemFont(ofSize: InterfaceMetrics.points(13))
            text.textContainerInset = .init(width: 7, height: 6)
            text.string = contents
            text.setAccessibilityLabel(label)
        }
        return scroll
    }

    private static func sharingRow(_ entry: GoogleDriveSharingReport.Entry) -> String {
        let person = [entry.displayName, entry.emailAddress == entry.displayName ? nil : entry.emailAddress]
            .compactMap { $0 }.joined(separator: " · ")
        let audience = switch entry.audience {
        case .user: person.isEmpty ? "Google account" : person
        case .group: person.isEmpty ? "Google group" : "Group · " + person
        case .domain: entry.domain ?? "Google Workspace domain"
        case .anyone: entry.searchable == false ? "Anyone with the link" : "Anyone"
        }
        let role = switch entry.role {
        case .owner: "Owner"
        case .organizer: "Manager"
        case .fileOrganizer: "Content manager"
        case .writer: "Editor"
        case .commenter: "Commenter"
        case .reader: "Viewer"
        }
        var facts = [role]
        if entry.searchable == true { facts.append("Discoverable in search") }
        if entry.audience == .domain, entry.searchable == false { facts.append("With the link") }
        if let grant = entry.grant {
            let source = switch grant {
            case .inherited: "Inherited"
            case .direct: "Direct"
            case .mixed: "Direct and inherited"
            }
            facts.append(source)
        }
        if let view = entry.view { facts.append(view == .published ? "Published view" : "Metadata view") }
        if entry.pendingOwner { facts.append("Ownership transfer pending") }
        if let expires = entry.expiresAt { facts.append("Expires " + expires.formatted(date: .abbreviated, time: .shortened)) }
        return audience + "\n" + facts.joined(separator: " · ")
    }

    @objc private func appendGoogleDocText() {
        guard ApplicationGoogleDrive.allowsGoogleDocInsertion, let item = selected, item.workspaceKind == .document,
              let state = AppStorageLocations.stateDirectory else { return }
        beginAction(for: item, message: "Checking the selected Google Doc…") { [self] context in
            let capture: GoogleDocsEditCapture
            do { capture = try await session.observeGoogleDocForEditing(id: item.id, in: context.page) }
            catch GoogleDriveFailure.unsupportedItem {
                return "This Google Doc doesn’t support adding text in Traverse. Use Edit a Local Copy or Open in Browser."
            }
            try context.requirePresentation()
            guard capture.canInsertText else { return "Use Edit Google Doc Text to select a paragraph." }
            let title = GoogleDriveFolderLocation.visibleName(String(capture.title.prefix(120)))
            let ending = GoogleDriveFolderLocation.visibleName(String(capture.text.suffix(72)))
            let message = capture.text.isEmpty ? "Add text to “\(title)”." : "Add text at the end of “\(title)”.\n\nCurrent ending “\(ending)”"
            let sheet = NativeTextInputSheet(title: "Add Text to Google Doc", confirmTitle: "Add Text",
                message: message, initial: "",
                fieldLabel: "Text to add", hint: "Basic Latin text, up to 128 characters.", validate: { input in
                    GoogleDriveSession.validGoogleDocInsertionText(input) ? nil : "Enter 1–128 basic Latin characters on one line."
                })
            guard let addition = await sheet.choose(in: context.parent) else { return nil }
            try context.requirePresentation()
            let plan = try await session.prepareGoogleDocInsertion(in: capture, text: addition, atUTF16: capture.text.utf16.count)
            try context.requirePresentation()
            actionStatus = "Adding text to Google Docs…"
            syncControls()
            let outcome = try await session.applyGoogleDocInsertion(plan, history: .init(stateDirectory: state))
            return Self.docEditMessage(outcome, confirmed: "Added text to Google Docs.")
        }
    }

    @objc private func replaceGoogleDocText() {
        guard ApplicationGoogleDrive.allowsGoogleDocReplacement, let item = selected, item.workspaceKind == .document,
              let state = AppStorageLocations.stateDirectory else { return }
        beginAction(for: item, message: "Checking the selected Google Doc…") { [self] context in
            let capture: GoogleDocsEditCapture
            do { capture = try await session.observeGoogleDocForEditing(id: item.id, in: context.page) }
            catch GoogleDriveFailure.unsupportedItem {
                return "Use Edit a Local Copy or Open in Browser for this Google Doc."
            }
            try context.requirePresentation()
            let title = GoogleDriveFolderLocation.visibleName(String(capture.title.prefix(120)))
            let paragraphs = capture.paragraphTexts
            let choices = paragraphs.indices.filter { capture.canReplaceParagraph(at: $0) }
            guard let first = choices.first else {
                return "This document has no short paragraph Traverse can edit. Use Edit a Local Copy or Open in Browser."
            }
            let index: Int
            if paragraphs.count == 1 { index = first }
            else {
                let rows = choices.map { index in
                    let text = paragraphs[index]
                    let summary = text.isEmpty ? "Empty paragraph" : GoogleDriveFolderLocation.visibleName(String(text.prefix(80)))
                    return NativeChoiceSheet<Int>.Row(title: "Paragraph \(index + 1)", detail: summary, value: index)
                }
                let chooser = NativeChoiceSheet(title: "Edit Google Doc Text", heading: "Choose a paragraph in “\(title)”",
                    confirm: "Edit Paragraph", rows: rows)
                guard let selected = await chooser.choose(in: context.parent) else { return nil }
                if chooser.isReturningKeyFocus { context.parent.makeKeyAndOrderFront(nil) }
                try context.requirePresentation()
                index = selected
            }
            let current = paragraphs[index]
            let canClear = capture.canClearParagraph(at: index)
            let hint = canClear ? "Enter one short line, or leave it empty to clear the text." : "Enter one short line."
            let sheet = NativeTextInputSheet(title: "Edit Google Doc Text", confirmTitle: "Save to Google Docs",
                message: "Edit the paragraph in “\(title)”. Google Docs checks the opened revision before saving.",
                initial: current, fieldLabel: "Paragraph text", hint: hint) { input in
                    if input.utf8.elementsEqual(current.utf8) { return "Change the paragraph to continue." }
                    if input.isEmpty && !canClear { return "This paragraph’s formatting needs at least one character." }
                    return GoogleDriveSession.validGoogleDocReplacementText(input) ? nil : "Use a single short line of text."
                }
            guard let replacement = await sheet.choose(in: context.parent) else { return nil }
            try context.requirePresentation()
            let plan = try await session.prepareGoogleDocReplacement(in: capture, text: replacement, paragraph: index)
            try context.requirePresentation()
            actionStatus = "Saving text to Google Docs…"
            syncControls()
            let outcome = try await session.applyGoogleDocReplacement(plan, history: .init(stateDirectory: state))
            return Self.docEditMessage(outcome, confirmed: "Saved text to Google Docs.")
        }
    }

    private static func docEditMessage(_ outcome: GoogleDocsEditOutcome, confirmed: String) -> String {
        switch outcome {
        case .verified(false): confirmed
        case .verified(true): confirmed + " A local review record remains."
        case .rejected(false): "Google Docs declined the change. Check the latest document before trying again."
        case .rejected(true): "The change was declined. Open Review Google Doc Edit to check the local record."
        case .acceptedNeedsReview, .unconfirmed: "Check Review Google Doc Edit before making another change."
        }
    }

    @objc private func reviewGoogleDocEdit() {
        guard ApplicationGoogleDrive.allowsGoogleDocInsertion || ApplicationGoogleDrive.allowsGoogleDocReplacement,
              let item = selected, item.workspaceKind == .document,
              let state = AppStorageLocations.stateDirectory else { return }
        beginAction(for: item, message: "Reviewing the recorded Google Docs edit…") { [self] context in
            let history = GoogleDocsEditHistory(stateDirectory: state)
            let result = try await session.reviewGoogleDocInsertion(id: item.id, in: context.page, history: history)
            switch result {
            case .noRecordedEdit: return "There’s no pending edit for this Google Doc."
            case .editInProgress: return "The previous edit is still finishing. Check again when it completes."
            case .verified(false): return "Verified the edit against Google Docs."
            case .verified(true): return "Verified the edit against Google Docs. A local review record remains."
            case .expectedEditPresentUnconfirmed: return "The expected text is present. Google’s response is still unconfirmed."
            case .priorRevisionStillVisible: return "Google Docs still shows the previous revision. The edit remains unresolved."
            case .needsReview: return "The checked document doesn’t match the recorded edit. Open it in Google Docs to review."
            case .dismissalAvailable(let offer):
                try context.requirePresentation()
                let alert = NSAlert()
                alert.messageText = "Dismiss the pending Google Docs edit?"
                alert.informativeText = "Google Docs shows a different revision. Dismissing clears this Mac’s pending edit record. Review the document before editing again."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Dismiss Local Record")
                guard await ApplicationGoogleDrive.presentSheet(alert, in: context.parent) == .alertSecondButtonReturn else { return nil }
                try context.requirePresentation()
                actionStatus = "Rechecking the current Google Docs revision…"
                syncControls()
                try await session.dismissGoogleDocEdit(offer, in: context.page, history: history)
                return "Dismissed the local edit record."
            }
        }
    }

    func draftOrigin(on page: GoogleDriveFolderPage, original: GoogleDriveSelectedItem? = nil) async -> GoogleDriveDraftOrigin? {
        guard isConnected, self.page?.id == page.id else { return nil }
        let destination: GoogleDriveDraftOrigin.Destination
        if page.canUploadFileToSharedDrive, let folder = page.browserPath.last {
            destination = .sharedDrive(folder)
        } else {
            guard page.canAddChildren, let folder = await session.capturePublicationFolder(in: page),
                  isConnected, self.page?.id == page.id else { return nil }
            destination = .myDrive(folder)
        }
        let listed = original.flatMap { original in
            page.items.first { $0.id == original.id && $0.name.utf8.elementsEqual(original.name.utf8) && $0.canCompareStoredText }
        }
        return .init(tab: self, destination: destination, original: listed)
    }

    func draftDestination(in editor: NSWindow, matching folder: GoogleDriveFolderLocation? = nil,
                          isConnected hostCurrent: @escaping @MainActor () -> Bool) -> GoogleDriveNewItems.Target? {
        guard canUploadFiles, let page, folder == nil || page.browserPath.last == folder,
              let browser, !browser.isBrowserSuspended, browser.currentGoogleDriveTab === self else { return nil }
        let visit = browser.sessionID
        return .init(page: page, session: session, parent: editor, isCurrent: { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return hostCurrent() && canUploadFiles && self.page?.id == page.id && browser.sessionID == visit
                && !browser.isBrowserSuspended && browser.currentGoogleDriveTab === self
        }, report: { _, _ in })
    }

    var copyReviewPage: GoogleDriveFolderPage? {
        guard hasCurrentPage, let page, !page.isAccountCollection,
              !page.isSharedDriveBrowser || page.browserPath.count >= 2, let browser,
              browser.currentGoogleDriveTab === self, !browser.isBrowserSuspended else { return nil }
        return page
    }

    func presentEditorPublication(_ outcome: GoogleDriveCopyOutcome, in folder: GoogleDriveFolderLocation,
                                  reviewedOnlyRecord: Bool = false) {
        guard let page = copyReviewPage, page.browserPath.last == folder else { return }
        if reviewedOnlyRecord, !GoogleDriveNewItems.requiresReview(outcome), !page.showsAccountDrive {
            updatePublicationReview(false, on: page)
        }
        showIncomingCopy(outcome, in: page)
    }

    private func previewImage(_ item: GoogleDriveSelectedItem, asWorkspacePDF: Bool) {
        beginAction(for: item, message: "Preparing the Google Drive preview…") { [self] context in
            let result = try await session.readImageSnapshot(id: item.id, in: context.page, asWorkspacePDF: asWorkspacePDF)
            try context.requirePresentation()
            if !context.browser.isControlledVerification {
                let view = raster ?? NativeRasterSnapshotWindow(settings: context.browser.settings, relativeTo: context.parent)
                raster = view
                view.onClose = { [weak self, weak view] in
                    if self?.raster === view { self?.raster = nil }
                }
                ApplicationGoogleDrive.present(result, asWorkspacePDF: asWorkspacePDF, in: view)
            }
            return "Opened a read-only Google Drive preview."
        }
    }

    @objc func downloadSelection() {
        if canDownload, let selected { download(selected, to: nil) }
        else if let items = downloadGroupItems { downloadGroup(items, to: nil) }
    }

    @objc func downloadFolderSelection() { publishFolderSelection(copyToPane: false) }
    @objc func copyFolderToLocalPane() { publishFolderSelection(copyToPane: true) }

    @objc func copyFolderToNextcloudPane() {
        guard canCopyFolderToNextcloudPane, let selected else { return }
        beginAction(for: selected, message: "Checking the Google Drive folder…") { [self] context in
            let destinations = WebDAVTabController.nextcloudCopyDestinations(from: context.browser,
                in: context.parent, requiringFolder: true)
            let current: @MainActor @Sendable () -> Bool = {
                context.isCurrent() && !context.browser.isReadOnlyFileSession && context.parent.attachedSheet == nil
                    && (context.parent.isKeyWindow || context.browser.isControlledVerification)
            }
            do {
                return try await WebDAVTabController.reviewIncomingFolderCopy(from: context.browser, window: context.parent,
                    destinations: destinations, confirming: current) { destination in
                    try await session.nextcloudFolderCopySource(id: selected.id, in: context.page, to: destination)
                }
            } catch let failure as WebDAVFailure { return failure.userMessage }
        }
    }

    @objc func copyToOneDrivePane() {
        guard canCopyToOneDrivePane, let selected else { return }
        beginCopyToOneDrivePane(selected)
    }

    @objc private func exportOfficeCopyToOneDrivePane() {
        guard canExportOfficeCopy(to: .oneDrive), let selected, let format = selected.officeExport else { return }
        beginCopyToOneDrivePane(selected, exporting: format)
    }

    @discardableResult
    private func beginCopyToOneDrivePane(_ selected: GoogleDriveSelectedItem,
                                    dropping into: OneDriveTabController.CopyDestination? = nil,
                                    child: OneDriveItem? = nil, exporting office: GoogleDriveWorkspaceExport? = nil) -> Bool {
        let title = office.map { "Export \($0.displayName) Copy to OneDrive Pane" }
            ?? (selected.isFolder ? "Copy Folder to OneDrive Pane" : "Copy to OneDrive Pane")
        return beginAction(for: selected, message: "Checking the Google Drive selection…") { [self] context in
            let browser = context.browser, window = context.parent
            let targets = into.map { [$0] }
                ?? OneDriveTabController.copyDestinations(from: browser, in: window) { !selected.isFolder || $0.canUploadFolder }
            guard let destination = await OneDriveTabController.CopyDestination.choose(targets, title: title, in: window) else { return nil }
            try context.requirePresentation()
            let current: @MainActor @Sendable () -> Bool = {
                context.isCurrent() && !browser.isReadOnlyFileSession && window.attachedSheet == nil
                    && (window.isKeyWindow || browser.isControlledVerification)
            }
            guard current(), OneDriveTabController.copyReceiver(destination, from: browser, in: window) != nil
            else { return OneDriveFailure.changed.userMessage }
            do {
                if selected.isFolder {
                    let source = try await session.oneDriveFolderCopySource(id: selected.id, in: context.page, to: destination.page)
                    try context.requirePresentation()
                    guard let name = await CloudUploadPresentation.reviewFolder(Self.oneDriveCopyName(source.name, fallback: "Drive Folder"),
                        names: source.itemNames, bytes: source.byteCount, title: title, destination: destination.title, in: browser,
                        window: window, copying: true, sharingNotice: "The copy uses the destination folder’s sharing settings.",
                        includesSubfolders: source.containsSubfolders, acceptsName: OneDriveSession.acceptsName) else { return nil }
                    guard current(), let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window)
                    else { throw OneDriveFailure.changed }
                    actionStatus = "Copying the folder to OneDrive…"
                    syncControls()
                    let report = try await receiver.receiveGoogleDriveFolderCopy(source, named: name, in: destination.page,
                        whileSourceIsCurrent: current)
                    return OneDriveTabController.folderCopyFeedback(report).message
                }
                let source = if office != nil {
                    try await session.oneDriveWorkspaceOfficeCopySource(id: selected.id, in: context.page, to: destination.page,
                        confirming: current)
                } else {
                    try await session.oneDriveFileCopySource(id: selected.id, in: context.page, to: destination.page,
                        into: child, confirming: current)
                }
                try context.requirePresentation()
                let initial = Self.oneDriveCopyName(source.name, fallback: Self.paneCopyFallback(exporting: office))
                let location = child.map { destination.title + " › " + $0.name } ?? destination.title
                let hasConflict = child == nil && destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
                let connectionKey = "onedrive:" + (destination.page.accountDisplayName ?? destination.page.folder.connectionID.uuidString)
                let name = await CloudUploadPresentation.resolveSingleUploadName(
                    suggestedName: initial,
                    title: title,
                    detail: Self.paneCopyReview(for: office, location: location),
                    fieldLabel: "Name in OneDrive",
                    confirmTitle: office == nil ? "Create Copy" : "Export Copy",
                    in: browser,
                    window: window,
                    connectionKey: connectionKey,
                    hasConflict: hasConflict,
                    acceptsName: { candidate in
                        if let office, !office.matchesFilename(candidate) { return false }
                        return OneDriveSession.acceptsName(candidate)
                    }
                )
                guard let name else { return nil }
                guard current(), let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window)
                else { throw OneDriveFailure.changed }
                actionStatus = office == nil ? "Copying the file to OneDrive…" : "Exporting the Office copy to OneDrive…"
                syncControls()
                switch try await receiver.receiveConnectedCopy(.googleDrive(source), named: name, in: destination.page,
                    into: child, whileSourceIsCurrent: current) {
                case .created: return child.map { "Copied to “\($0.name)” in OneDrive." } ?? "Copied from Google Drive to OneDrive."
                case .createdWithLocalRecord: return "Copied to OneDrive. A local record remains in OneDrive Activity."
                case .nameInUse: return OneDriveFailure.nameInUse.userMessage
                case .needsReview, .stoppedWithLocalRecord: return "Check OneDrive Activity before trying this copy again."
                }
            } catch let failure as OneDriveFailure { return failure.userMessage }
        }
    }

    private static func oneDriveCopyName(_ name: String, fallback: String) -> String {
        OneDriveSession.acceptsName(name) ? name : fallback
    }

    @objc func copyToDropboxPane() {
        guard canCopyToDropboxPane, let selected else { return }
        beginCopyToDropboxPane(selected)
    }

    @objc private func exportOfficeCopyToDropboxPane() {
        guard canExportOfficeCopy(to: .dropbox), let selected, let format = selected.officeExport else { return }
        beginCopyToDropboxPane(selected, exporting: format)
    }

    @discardableResult private func beginCopyToDropboxPane(_ selected: GoogleDriveSelectedItem,
        dropping into: DropboxTabController.CopyDestination? = nil, exporting office: GoogleDriveWorkspaceExport? = nil) -> Bool {
        let title = office.map { "Export \($0.displayName) Copy to Dropbox Pane" } ?? "Copy to Dropbox Pane"
        return beginAction(for: selected, message: "Checking the Google Drive file…") { [self] context in
            let browser = context.browser, window = context.parent
            let targets = into.map { [$0] }
                ?? DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true)
            guard let target = await DropboxTabController.CopyDestination.choose(targets, title: title, in: window) else { return nil }
            try context.requirePresentation()
            let current: @MainActor @Sendable () -> Bool = {
                context.isCurrent() && !browser.isReadOnlyFileSession && window.attachedSheet == nil
                    && (window.isKeyWindow || browser.isControlledVerification)
            }
            guard current(), DropboxTabController.copyReceiver(target, from: browser, in: window, includingPersonalFiles: true) != nil
            else { return DropboxFailure.changed.userMessage }
            let source = if office != nil {
                try await session.dropboxWorkspaceOfficeCopySource(id: selected.id, in: context.page, to: target.page, confirming: current)
            } else {
                try await session.dropboxFileCopySource(id: selected.id, in: context.page, to: target.page, confirming: current)
            }
            try context.requirePresentation()
            let initial = DropboxSession.acceptsNewName(source.name, kind: .uploadedFile) ? source.name : Self.paneCopyFallback(exporting: office)
            let hasConflict = target.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let connectionKey = "dropbox:" + (target.page.accountDisplayName ?? target.page.folder.connectionID.uuidString)
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: Self.paneCopyReview(for: office, location: target.title),
                fieldLabel: "Name in Dropbox",
                confirmTitle: office == nil ? "Create Copy" : "Export Copy",
                in: browser,
                window: window,
                connectionKey: connectionKey,
                hasConflict: hasConflict,
                acceptsName: { candidate in
                    if let office, !office.matchesFilename(candidate) { return false }
                    return DropboxSession.acceptsNewName(candidate, kind: .uploadedFile)
                }
            )
            guard let name else { return nil }
            guard current(),
                  let receiver = DropboxTabController.copyReceiver(target, from: browser, in: window, includingPersonalFiles: true)
            else { return DropboxFailure.changed.userMessage }
            actionStatus = office == nil ? "Copying the file to Dropbox…" : "Exporting the Office copy to Dropbox…"
            syncControls()
            do {
                switch try await receiver.receiveGoogleDriveCopy(source, named: name, in: target.page, whileSourceIsCurrent: current) {
                case .created: return "Copied to Dropbox."
                case .createdWithLocalRecord: return "Copied to Dropbox. A local record remains in Dropbox Activity."
                case .nameInUse: return DropboxFailure.nameInUse.userMessage
                case .needsReview, .refusedWithLocalRecord: return "Check Dropbox Activity before trying this copy again."
                }
            } catch let issue as DropboxFailure {
                return issue.userMessage
            }
        }
    }

    @objc func copyToNextcloudPane() {
        guard canCopyToNextcloudPane, let selected else { return }
        beginCopyToNextcloudPane(selected)
    }

    @objc private func exportOfficeCopyToNextcloudPane() {
        guard canExportOfficeCopy(to: .nextcloud), let selected, let format = selected.officeExport else { return }
        beginCopyToNextcloudPane(selected, exporting: format)
    }

    @discardableResult
    private func beginCopyToNextcloudPane(_ selected: GoogleDriveSelectedItem,
        dropping into: WebDAVTabController.CopyDestination? = nil, exporting office: GoogleDriveWorkspaceExport? = nil) -> Bool {
        let title = office.map { "Export \($0.displayName) Copy to Nextcloud Pane" } ?? "Copy to Nextcloud Pane"
        return beginAction(for: selected, message: "Checking the Google Drive file…") { [self] context in
            let browser = context.browser, window = context.parent
            let targets = into.map { [$0] } ?? WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window)
            guard let target = await WebDAVTabController.CopyDestination.choose(targets, title: title, in: window) else { return nil }
            try context.requirePresentation()
            let current: @MainActor @Sendable () -> Bool = {
                context.isCurrent() && !browser.isReadOnlyFileSession && window.attachedSheet == nil
                    && (window.isKeyWindow || browser.isControlledVerification)
            }
            guard current(), WebDAVTabController.nextcloudCopyReceiver(target, from: browser, in: window) != nil
            else { return WebDAVFailure.changed.userMessage }
            let source = try await session.nextcloudFileCopySource(id: selected.id, in: context.page, to: target.page,
                exporting: office, confirming: current)
            try context.requirePresentation()
            let initial = WebDAVSession.acceptsFileCopyName(source.name) ? source.name : Self.paneCopyFallback(exporting: office)
            let hasConflict = target.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let connectionKey = "webdav:" + target.page.folder.connectionID.uuidString
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: Self.paneCopyReview(for: office, location: target.title),
                fieldLabel: "Name in Nextcloud",
                confirmTitle: office == nil ? "Create Copy" : "Export Copy",
                in: browser,
                window: window,
                connectionKey: connectionKey,
                hasConflict: hasConflict,
                acceptsName: { candidate in
                    if let office, !office.matchesFilename(candidate) { return false }
                    return WebDAVSession.acceptsFileCopyName(candidate)
                }
            )
            guard let name else { return nil }
            guard current(), let receiver = WebDAVTabController.nextcloudCopyReceiver(target, from: browser, in: window)
            else { return WebDAVFailure.changed.userMessage }
            actionStatus = office == nil ? "Copying the file to Nextcloud…" : "Exporting the Office copy to Nextcloud…"
            syncControls()
            do {
                let outcome = try await receiver.receiveGoogleDriveCopy(source, named: name, in: target.page,
                    whileSourceIsCurrent: current)
                return WebDAVTabController.paneCopyMessage(outcome, from: "Google Drive")
            } catch let failure as WebDAVFailure { return failure.userMessage }
        }
    }

    private static func paneCopyFallback(exporting office: GoogleDriveWorkspaceExport?) -> String {
        "Drive Copy" + (office.map { ".\($0.filenameExtension)" } ?? "")
    }

    private static func paneCopyReview(for office: GoogleDriveWorkspaceExport?, location: String) -> String {
        if let office {
            return "Export a \(office.displayName) copy into \(location). The Google Drive original stays in place. Anyone with access to the destination may see the copy."
        }
        return "Create a copy in \(location). Anyone with access to the destination may see the copy."
    }

    @discardableResult private func publishFolderSelection(copyToPane: Bool, to pane: LocalPaneDestination? = nil,
                                                          dropping drop: ArchiveExtractionDestination? = nil) -> Bool {
        guard canDownloadFolder, !copyToPane || canCopyFolderToLocalPane, let selected, let browser else { return false }
        let panes: [LocalPaneDestination]? = if let pane { [pane] }
            else if copyToPane { CloudDownloadPresentation.paneDestinations(from: browser) }
            else { nil }
        return beginAction(for: selected, requiresActivePane: drop == nil, message: "Checking the Google Drive folder…") { [self] context in
            let initialCloudRoots = context.browser.chosenCloudRoots
            let download = try await session.inspectFolderDownload(id: selected.id, in: context.page)
            try context.requirePresentation()
            let current: @MainActor @Sendable () -> Bool = {
                context.isCurrent() && !context.browser.isReadOnlyFileSession
            }
            let destination: (() -> URL?)?
            #if DEBUG
            destination = folderCopyDestinationForVerification
            #else
            destination = nil
            #endif
            let result = try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "Google Drive",
                files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: context.browser,
                in: context.parent, initialCloudRoots: initialCloudRoots, current: current, copyingTo: panes, dropping: drop,
                chooseForVerification: destination) { url, operations, roots, access, expected, ready in
                    actionStatus = "Downloading the checked Google Drive folder…"
                    if download.fileCount > 0 { actionProgress = .init(completed: 0, total: download.fileCount) }
                    syncControls()
                    return try await session.prepareFolderDownload(download, in: context.page, to: url, using: operations,
                        chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self] completed in
                            guard ready(), let self else { return }
                            actionProgress = .init(completed: completed, total: download.fileCount)
                            if completed == download.fileCount { actionStatus = "Verifying the downloaded folder…" }
                            syncControls()
                        }, confirming: ready)
                }
            guard let result else { return nil }
            return CloudDownloadPresentation.status(for: result, completed:
                copyToPane ? "Copied the folder to the local pane." : "Folder downloaded from Google Drive.")
        }
    }

    @objc func downloadToPane() {
        guard let browser, let pageID = page?.id else { return }
        let revision = selectionRevision
        guard let pane = LocalPaneDestination.choose(downloadPanes, from: browser, in: table, title: "Download to Pane"),
              page?.id == pageID, selectionRevision == revision, downloadPanes.contains(pane) else { return }
        if canDownload, let item = selected { download(item, to: pane) }
        else if let items = downloadGroupItems { downloadGroup(items, to: pane) }
    }

    @discardableResult private func download(_ item: GoogleDriveSelectedItem, to pane: LocalPaneDestination?,
                                             dropped: ArchiveExtractionDestination? = nil,
                                             workspaceExport: GoogleDriveWorkspaceExport? = nil) -> Bool {
        beginAction(for: item, requiresActivePane: dropped == nil,
                    message: workspaceExport.map { "Choosing where to save the \($0.displayName) copy…" }
                        ?? (pane == nil ? "Choosing where to download…" : "Checking the other pane…")) { [self] context in
            try await ApplicationGoogleDrive.download(item, in: context.page, using: session, from: context.browser,
                in: context.parent, toPane: pane, dropped: dropped, dropTask: dropped == nil ? nil : fileAction,
                workspaceExport: workspaceExport, isCurrent: context.isCurrent, status: { [self] message, _, progress in
                    guard context.isCurrent() else { return }
                    actionStatus = message
                    actionProgress = progress
                    syncControls()
                })
        }
    }

    struct DownloadDragSelection {
        let items: [GoogleDriveSelectedItem]
        let page: UUID
        let visit: UUID
        let revision: UInt64
        var singleItem: GoogleDriveSelectedItem? { items.count == 1 ? items.first : nil }
    }

    private var downloadDragItems: [GoogleDriveSelectedItem]? {
        if canDownload, let selected, GoogleDriveCopyHistory.validName(selected.name) { return [selected] }
        if let selected, selected.isFolder, canCopyFolderToLocalPane || canCopyToOtherDrivePane || canCopyToOneDrivePane {
            return [selected]
        }
        return downloadGroupItems
    }

    func isCurrentDownloadDrag(_ source: DownloadDragSelection) -> Bool {
        guard let browser, browser.currentGoogleDriveTab === self, browser.isActiveCommandPane, !browser.isBrowserSuspended,
              table.window === browser.view.window, browser.view.window?.attachedSheet == nil,
              browser.sessionID == source.visit, page?.id == source.page, selectionRevision == source.revision,
              let items = downloadDragItems else { return false }
        return items.map(\.id) == source.items.map(\.id)
    }

    func downloadDragDestination(_ directory: URL, in receiver: BrowserViewController) -> LocalPaneDestination? {
        guard let browser, receiver !== browser, let workspace = browser.workspace, receiver.workspace === workspace,
              let window = browser.view.window, receiver.view.window === window,
              let engine = browser.recoverableFileOperations, receiver.recoverableFileOperations === engine,
              selected?.isFolder != true || canCopyFolderToLocalPane,
              !KnownCloudLocation.contains(directory, including: browser.chosenCloudRoots) else { return nil }
        return LocalPaneDestination.available(from: browser).first { $0.pane == receiver.paneID && $0.directory == directory }
    }

    func downloadDroppedItems(_ source: DownloadDragSelection, to destination: ArchiveExtractionDestination,
                             in receiver: BrowserViewController) -> Bool {
        guard isCurrentDownloadDrag(source), destination.matchesObservedDirectory,
              let pane = downloadDragDestination(destination.directory, in: receiver) else { return false }
        if let item = source.singleItem {
            if item.isFolder { return publishFolderSelection(copyToPane: true, to: pane, dropping: destination) }
            return download(item, to: pane, dropped: destination)
        }
        return downloadGroup(source.items, to: pane, dropped: destination)
    }

    private func paneCopyDestination(_ source: DownloadDragSelection, in receiver: GoogleDriveBrowserTabController) -> PaneVisit? {
        guard isCurrentDownloadDrag(source), let item = source.singleItem, let browser,
              browser.viewIfLoaded?.window?.isKeyWindow == true, let target = receiver.browser, receiver !== self,
              target.currentGoogleDriveTab === receiver else { return nil }
        return availablePaneVisits(from: browser).first { $0.pane == target.paneID && copyReceiver(for: item, in: $0, from: browser) === receiver }
    }

    func allowsDraggedCopy(_ source: DownloadDragSelection, to receiver: GoogleDriveBrowserTabController) -> Bool {
        paneCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: DownloadDragSelection, to receiver: GoogleDriveBrowserTabController) -> Bool {
        guard let item = source.singleItem, let destination = paneCopyDestination(source, in: receiver) else { return false }
        return copySelectedItem(item, to: [destination])
    }

    private func oneDriveDestination(_ source: DownloadDragSelection, in receiver: OneDriveTabController, into child: OneDriveItem?)
        -> OneDriveTabController.CopyDestination? {
        guard isCurrentDownloadDrag(source), let item = source.singleItem, page?.allowsCopyToOneDrive(item) == true,
              let browser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              window.isKeyWindow || browser.isControlledVerification else { return nil }
        return OneDriveTabController.copyDestinations(from: browser, in: window) { page in
            if let child { return !item.isFolder && page.canUploadIntoFolder(child) }
            return !item.isFolder || page.canUploadFolder
        }
            .first { OneDriveTabController.copyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: DownloadDragSelection, to receiver: OneDriveTabController, into child: OneDriveItem? = nil) -> Bool {
        oneDriveDestination(source, in: receiver, into: child) != nil
    }

    func copyDraggedItem(_ source: DownloadDragSelection, to receiver: OneDriveTabController, into child: OneDriveItem? = nil) -> Bool {
        guard let item = source.singleItem, let destination = oneDriveDestination(source, in: receiver, into: child) else { return false }
        return beginCopyToOneDrivePane(item, dropping: destination, child: child)
    }

    private func dropboxDestination(_ source: DownloadDragSelection, in receiver: DropboxTabController)
        -> DropboxTabController.CopyDestination? {
        guard isCurrentDownloadDrag(source), let item = source.singleItem, page?.allowsCopyToDropbox(item) == true,
              let browser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return nil }
        return DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true)
            .first { DropboxTabController.copyReceiver($0, from: browser, in: window, includingPersonalFiles: true) === receiver }
    }

    func allowsDraggedCopy(_ source: DownloadDragSelection, to receiver: DropboxTabController) -> Bool {
        dropboxDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: DownloadDragSelection, to receiver: DropboxTabController) -> Bool {
        guard let item = source.singleItem, let destination = dropboxDestination(source, in: receiver) else { return false }
        return beginCopyToDropboxPane(item, dropping: destination)
    }

    private func nextcloudDestination(_ source: DownloadDragSelection, in receiver: WebDAVTabController)
        -> WebDAVTabController.CopyDestination? {
        guard isCurrentDownloadDrag(source), let item = source.singleItem, page?.allowsCopyToNextcloud(item) == true,
              let browser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return nil }
        return WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window)
            .first { WebDAVTabController.nextcloudCopyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: DownloadDragSelection, to receiver: WebDAVTabController) -> Bool {
        nextcloudDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: DownloadDragSelection, to receiver: WebDAVTabController) -> Bool {
        guard let item = source.singleItem, let target = nextcloudDestination(source, in: receiver) else { return false }
        return beginCopyToNextcloudPane(item, dropping: target)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard tableView === table, let browser, let page, let items = downloadDragItems,
              table.selectedRowIndexes.contains(row) else { return nil }
        let rows = table.selectedRowIndexes
        let source = DownloadDragSelection(items: items, page: page.id, visit: browser.sessionID, revision: selectionRevision)
        guard isCurrentDownloadDrag(source) else { return nil }
        if let preparedDownloadDrag, preparedDownloadDrag.isCurrent() { return preparedDownloadDrag.markerWriter(for: row) }
        let prepared = RemoteDownloadDragOffer(browser: browser, owner: self, rows: rows, selection: source)
        preparedDownloadDrag = prepared
        return prepared.markerWriter(for: row)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        guard tableView === table else { return }
        defer { preparedDownloadDrag = nil }
        if let offer = preparedDownloadDrag, offer.rows == rowIndexes, RemoteDownloadDrag.begin(offer, session: session) {
            activeDownloadDrag = (offer, session.draggingSequenceNumber)
        }
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard tableView === table, activeDownloadDrag?.sequence == session.draggingSequenceNumber else { return }
        finishDownloadDrag()
    }

    private func finishDownloadDrag() {
        if let drag = activeDownloadDrag { RemoteDownloadDrag.end(table: table, sequence: drag.sequence) }
        activeDownloadDrag = nil
        preparedDownloadDrag = nil
    }

    @discardableResult private func downloadGroup(_ items: [GoogleDriveSelectedItem], to pane: LocalPaneDestination?,
                                                  dropped: ArchiveExtractionDestination? = nil) -> Bool {
        beginAction(tracksSelection: true, requiresActivePane: dropped == nil,
                    message: pane == nil ? "Choosing where to download the files…" : "Checking the other pane…") { [self] context in
            var choose: (() async -> URL?)?
            #if DEBUG
            if context.browser.isControlledVerification { choose = chooseDownloadFolderForVerification }
            #endif
            return try await ApplicationGoogleDrive.downloadGroup(items, in: context.page, using: session,
                from: context.browser, in: context.parent, toPane: pane, dropped: dropped, dropTask: dropped == nil ? nil : fileAction,
                isCurrent: context.isCurrent,
                status: { message, progress in
                    guard context.isCurrent() else { return }
                    actionStatus = message
                    actionProgress = progress
                    syncControls()
                }, chooseFolder: choose)
        }
    }

    @objc private func openSelectedInBrowser() {
        guard canCopyDriveLink, let selected else { return }
        beginAction(for: selected, message: "Checking the Google Drive browser link…") { [self] context in
            let link = try await session.selectedBrowserLink(id: selected.id, in: context.page)
            try context.requirePresentation()
            guard !context.browser.isControlledVerification else { return nil }
            return NSWorkspace.shared.open(link) ? "Opened the selected item in your browser." : "Your browser could not be opened."
        }
    }

    @objc func copyDriveLink() {
        guard canCopyDriveLink, let selected, let browser else { return }
        let board = browser.transferPasteboard
        let version = board.changeCount, intent = browser.clipboardState.revision
        beginAction(for: selected, message: "Checking the Google Drive link…") { [self] context in
            let link = try await session.selectedBrowserLink(id: selected.id, in: context.page)
            try context.requirePresentation()
            guard context.browser.transferPasteboard === board, board.changeCount == version,
                  context.browser.clipboardState.revision == intent else {
                return "The clipboard changed while checking the Drive link. Choose Copy Drive Link again."
            }
            guard case .text = context.browser.clipboardWriter(link.absoluteString, []) else { return "Couldn’t copy the Google Drive link." }
            context.browser.clipboardState.clear()
            return "Copied the Google Drive link."
        }
    }

    @objc private func changeStar() {
        guard let page, metadataChangeAwaitingRefresh != page.id, let selected,
              page.allowsChangingStar(selected), let previous = selected.starred else { return }
        let desired = !previous
        beginAction(for: selected, message: "Updating the Google Drive star…") { [self] context in
            try context.requirePresentation()
            metadataChangeAwaitingRefresh = context.page.id
            let outcome = try await session.setStarred(desired, id: selected.id, in: context.page) {
                (try? context.requirePresentation()) != nil
            }
            guard outcome == .confirmed else { return "Couldn’t confirm the star change. Refresh to check its current state." }
            let message = desired ? "Starred in Google Drive." : "Removed from Starred in Google Drive."
            guard context.isCurrent(), let refreshed = try? await session.navigate(from: context.page, to: .currentPage),
                  context.isCurrent() else { return message + " Refresh to update this page." }
            actionTracksSelection = false
            present(refreshed)
            actionStatus = message
            return message
        }
    }

    @objc private func chooseFolderColor() {
        guard canChangeFolderColor, let selected else { return }
        beginAction(for: selected, message: "Checking Google Drive’s folder colors…") { [self] context in
            let report = try await session.inspectFolderColors(id: selected.id, in: context.page)
            try context.requirePresentation()
            let rows = report.palette.map { color in
                NativeChoiceSheet<GoogleDriveFolderColor>.Row(title: color.hex.uppercased(),
                    detail: color == report.currentColor ? "Current color" : "", value: color,
                    isEnabled: color != report.currentColor, icon: color.swatch)
            }
            guard let index = rows.firstIndex(where: \.isEnabled) else { return "Google Drive didn’t offer another folder color." }
            let sheet = NativeChoiceSheet(title: "Google Drive Folder Color",
                heading: GoogleDriveFolderLocation.visibleName(selected.name), confirm: "Apply Color", rows: rows,
                initialSelection: index, size: .init(width: InterfaceMetrics.points(415), height: InterfaceMetrics.points(390)))
            let color: GoogleDriveFolderColor?
            #if DEBUG
            if context.browser.isControlledVerification, let chooseFolderColorForVerification, let view = sheet.contentForVerification {
                color = chooseFolderColorForVerification(report, view)
            } else { color = await sheet.choose(in: context.parent) }
            #else
            color = await sheet.choose(in: context.parent)
            #endif
            guard let color else { return nil }
            if sheet.isReturningKeyFocus { context.parent.makeKeyAndOrderFront(nil) }
            try context.requirePresentation()
            metadataChangeAwaitingRefresh = context.page.id
            let confirmed = try await session.changeFolderColor(color, from: report, in: context.page) {
                (try? context.requirePresentation()) != nil && !context.browser.isReadOnlyFileSession
            }
            guard confirmed else { return "Couldn’t confirm the folder color. Refresh to check." }
            let message = "Google Drive shows the new folder color."
            guard context.isCurrent(), let refreshed = try? await session.navigate(from: context.page, to: .currentPage),
                  context.isCurrent() else { return message + " Refresh to update this page." }
            actionTracksSelection = false
            present(refreshed, revealing: selected.id)
            actionStatus = message
            return message
        }
    }

    @objc func duplicateFile() {
        guard canDuplicateFile, let selected else { return }
        beginAction(for: selected, message: "Choosing a name for the Google Drive copy…") { [self] context in
            guard let published = try await GoogleDriveNewItems.duplicate(selected, in: publicationTarget(context)) else { return nil }
            return await finishPublication(published, from: context)
        }
    }

    @objc func duplicateFolder() {
        guard canDuplicateFolder, let selected else { return }
        beginAction(for: selected, message: "Checking the Google Drive folder…") { [self] context in
            guard let copied = try await GoogleDriveNewItems.copyFolder(selected, in: publicationTarget(context, verifyingPublication: true))
            else { return nil }
            if copied.interruption == .checkChildActivity, context.ownsVisit() {
                updatePublicationReview(true, on: context.page)
            }
            return await finishFolderUpload(copied, from: context, copying: true)
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    @objc func quickLookSelection() {
        guard let item = selected, !item.isFolder, let browser else { return }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "gdrive:\(root.browserID.uuidString):\(item.id):\(item.modifiedAt?.timeIntervalSince1970 ?? 0)"
        let filename = item.canPreviewWorkspacePDF && !item.name.lowercased().hasSuffix(".pdf") ? item.name + ".pdf" : item.name
        beginAction(for: item, message: "Preparing Quick Look for “\(item.name)”…") { [self, weak browser] context in
            let url = try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: filename) { [session] in
                try await session.readPreviewBytes(id: item.id, in: context.page)
            }
            try context.requirePresentation()
            browser?.quickLook.previewStagedURL(url)
            return nil
        }
    }

    @objc func renameSelectedItem() {
        guard canRenameSelectedItem, let item = selected, let history = renameHistory else { return }
        let kind = item.isFolder ? "folder" : "file"
        beginAction(for: item, message: "Checking the Google Drive \(kind)…") { [self] context in
            let selection = try await session.observeRename(id: item.id, in: context.page)
            try context.requirePresentation()
            guard let name = await chooseRename(selection, in: context) else { return nil }
            try context.requirePresentation()
            actionStatus = "Renaming the Google Drive \(kind)…"
            syncControls()
            let result = try await session.rename(selection, to: name, in: context.page, history: history)
            switch result {
            case .requestedNameVisible(let pending):
                return await finishRename(item: item.id, name: name, recordPending: pending, from: context)
            case .notSubmittedWithPendingRecord:
                retainDriveReview(in: context)
                return "The rename stopped before submission. Open Review Drive Activity to clear its local record."
            case .needsReview:
                retainDriveReview(in: context)
                return "Google Drive’s result is uncertain. Open Review Drive Activity to check the \(kind)."
            }
        }
    }

    private func chooseRename(_ selection: GoogleDriveRenameSelection, in context: ActionContext) async -> String? {
        #if DEBUG
        if context.browser.isControlledVerification { return renameNameForVerification }
        #endif
        if table.selectedRow >= 0 {
            if let proposed = await inlineRename.prompt(in: table, row: table.selectedRow, currentName: selection.name, isFolder: selection.isFolder),
               GoogleDriveCopyHistory.validName(proposed), proposed != selection.name {
                return proposed
            }
            return nil
        }
        let shown = GoogleDriveFolderLocation.visibleName(selection.name)
        let folder = context.page.path.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
        let kind = selection.isFolder ? "Folder" : "File"
        let sheet = NativeTextInputSheet(title: "Rename Google Drive \(kind)", confirmTitle: "Rename",
            message: "Rename “\(shown)” in \(folder). Traverse sends only the new name to Google Drive.",
            initial: selection.name, fieldLabel: "\(kind) name") { name in
                GoogleDriveCopyHistory.validName(name) && name != selection.name ? nil : "Enter a different, valid name."
            }
        return await sheet.choose(in: context.parent)
    }

    private func retainDriveReview(in context: ActionContext) {
        if context.ownsVisit() { updatePublicationReview(true, on: context.page) }
    }

    private func finishRename(item id: String, name: String, recordPending: Bool, from context: ActionContext) async -> String {
        if recordPending { retainDriveReview(in: context) }
        else if context.ownsVisit() { restoreActivityReview(on: context.page) }
        let shown = GoogleDriveFolderLocation.visibleName(name)
        let message = "Google Drive shows the name “\(shown)”." + (recordPending ? " A local review record remains." : "")
        return await refreshRevealingItems([id], message: message, from: context)
    }

    @objc func restoreSelectedItem() {
        guard canRestoreSelectedItem else { return }
        requestTrashChange(.restore)
    }

    private var selectedTrashableItems: [GoogleDriveSelectedItem] {
        guard page != nil, trashHistory != nil, hasCurrentPage,
              let browser, !browser.isReadOnlyFileSession, browser.isActiveCommandPane else { return [] }
        return table.selectedRowIndexes.compactMap { row -> GoogleDriveSelectedItem? in
            guard visibleItems.indices.contains(row) else { return nil }
            let item = visibleItems[row]
            return item.canMoveToDriveTrash ? item : nil
        }
    }

    @objc func moveSelectedItemToTrash() {
        let items = selectedTrashableItems
        if items.count > 1, let page, let history = trashHistory, let browser, let window = browser.viewIfLoaded?.window {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if browser.settings.confirmCloudTrash {
                    let alert = NSAlert()
                    alert.messageText = "Move \(items.count) items to Google Drive Trash?"
                    alert.informativeText = "You can restore them from Google Drive Trash before Google removes them."
                    let move = alert.addButton(withTitle: "Move to Trash")
                    move.hasDestructiveAction = true
                    move.keyEquivalent = "\r"
                    let cancel = alert.addButton(withTitle: "Cancel")
                    cancel.keyEquivalent = "\u{1b}"
                    let response = await ApplicationGoogleDrive.presentSheet(alert, in: window)
                    guard response == .alertFirstButtonReturn else { return }
                }
                var moved = 0, failed = 0
                for item in items {
                    actionStatus = "Moving “\(GoogleDriveFolderLocation.visibleName(item.name))” to Trash (\(moved + 1) of \(items.count))…"
                    syncControls()
                    do {
                        let selection = try await session.observeTrashChange(.moveToTrash, id: item.id, in: page)
                        let outcome = try await session.applyTrashChange(selection, in: page, history: history)
                        if case .requestedStateVisible = outcome { moved += 1 } else { failed += 1 }
                    } catch { failed += 1 }
                }
                if moved > 0, let updated = try? await session.navigate(from: page, to: .firstPage) {
                    present(updated)
                }
                actionStatus = failed == 0
                    ? "Moved \(moved) items to Google Drive Trash."
                    : "Moved \(moved) of \(moved + failed) items to Google Drive Trash."
                syncControls()
            }
            return
        }
        guard canMoveSelectedItemToTrash else { return }
        requestTrashChange(.moveToTrash)
    }

    private func requestTrashChange(_ action: GoogleDriveTrashAction) {
        guard let item = selected, let history = trashHistory else { return }
        let restoring = action == .restore
        let kind = item.isFolder ? "folder" : "file"
        let check = restoring ? "Checking the original location…" : "Checking the selected Google Drive \(kind)…"
        beginAction(for: item, message: check) { [self] context in
            let selection = try await session.observeTrashChange(action, id: item.id, in: context.page)
            try context.requirePresentation()
            guard await confirmTrashChange(selection, in: context) else { return nil }
            try context.requirePresentation()
            actionStatus = restoring ? "Restoring the Google Drive \(kind)…" : "Moving the \(kind) to Google Drive Trash…"
            syncControls()
            let outcome = try await session.applyTrashChange(selection, in: context.page, history: history)
            return await finishTrashChange(outcome, action: action, name: selection.name, isFolder: selection.isFolder, from: context)
        }
    }

    private func confirmTrashChange(_ selection: GoogleDriveTrashSelection, in context: ActionContext) async -> Bool {
        #if DEBUG
        if context.browser.isControlledVerification { return acceptsTrashChangeForVerification }
        #endif
        let restoring = selection.action == .restore
        if !restoring && !context.browser.settings.confirmCloudTrash {
            return true
        }
        let name = GoogleDriveFolderLocation.visibleName(selection.name)
        let kind = selection.isFolder ? "folder" : "file"
        let alert = NSAlert()
        alert.messageText = restoring ? "Restore \(name)?" : "Move \(name) to Google Drive Trash?"
        alert.informativeText = restoring
            ? "Google Drive will return the \(kind) to \(GoogleDriveFolderLocation.visibleName(selection.folderName))."
            : (selection.isFolder ? "This folder and its contents will leave this location. " : "The file will leave this folder. ")
                + "You can restore it from Google Drive Trash before Google removes it."
        let primary = alert.addButton(withTitle: restoring ? "Restore" : "Move to Trash")
        primary.keyEquivalent = "\r"
        if !restoring { primary.hasDestructiveAction = true }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        return await ApplicationGoogleDrive.presentSheet(alert, in: context.parent) == .alertFirstButtonReturn && !Task.isCancelled
    }

    private func finishTrashChange(_ outcome: GoogleDriveTrashOutcome, action: GoogleDriveTrashAction,
                                   name: String, isFolder: Bool, from context: ActionContext) async -> String {
        let restoring = action == .restore
        let kind = isFolder ? "folder" : "file"
        switch outcome {
        case .requestedStateVisible(let pending):
            if pending { retainDriveReview(in: context) }
            let shown = GoogleDriveFolderLocation.visibleName(name)
            let place = restoring ? "its original folder" : "Trash"
            let message = "Google Drive shows “\(shown)” in \(place)." + (pending ? " A local review record remains." : "")
            guard context.isCurrent(), let updated = try? await session.navigate(from: context.page, to: .firstPage), context.isCurrent() else {
                return message + " Refresh to update this listing."
            }
            actionTracksSelection = false
            present(updated)
            actionStatus = message
            return message
        case .earlierStateVisible:
            retainDriveReview(in: context)
            let place = restoring ? "Trash" : "its original folder"
            return "Google Drive still shows the \(kind) in \(place). Open Review Drive Activity to check its record."
        case .notSubmittedWithPendingRecord:
            retainDriveReview(in: context)
            let verb = restoring ? "Restore" : "Move to Trash"
            return "\(verb) stopped before submission. Open Review Drive Activity to clear its local record."
        case .needsReview:
            retainDriveReview(in: context)
            let verb = restoring ? "restore" : "move to Trash"
            return "Google Drive’s \(verb) result is uncertain. Open Review Drive Activity to check the \(kind)."
        }
    }

    @objc func createFolder() { create(.folder) }
    @objc func createTextFile() { create(.textFile) }
    @objc func uploadLocalFiles() { requestUpload() }
    @objc func uploadLocalFolder() {
        guard canUploadLocalFolder else { return }
        beginAction(message: "Choosing a local folder to upload…") { [self] context in
            guard let uploaded = try await GoogleDriveNewItems.uploadFolder(to: publicationTarget(context),
                localFiles: localFiles, cloudRoots: { context.browser.chosenCloudRoots }) else { return nil }
            return await finishFolderUpload(uploaded, from: context)
        }
    }

    func receiveNextcloudFolderCopy(_ source: NextcloudFolderCopySource, named name: String, in expected: GoogleDriveFolderPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        try await receiveConnectedCopy(from: "Nextcloud", folder: true, in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current, progress in
            .folder(try await session.copyFolderFromNextcloud(source, named: name, in: expected, history: history,
                confirming: current, filesVerified: progress))
        }
    }

    func receiveOneDriveCopy(_ source: OneDriveGoogleDriveCopy, named name: String, in expected: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        try await receiveConnectedCopy(from: "OneDrive", folder: source.isFolder, in: expected, into: child,
            whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current, progress in
            try await session.copyFromOneDrive(source, named: name, in: expected, into: child, history: history,
                confirming: current, filesVerified: progress)
        }
    }

    private func receiveConnectedCopy(from provider: String, folder: Bool, in expected: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        submitting submit: @escaping (GoogleDriveSession, GoogleDriveCopyHistory, @escaping @MainActor @Sendable () -> Bool,
            @escaping @Sendable (Int, Int) async -> Void) async throws -> GoogleDriveConnectedCopyOutcome) async throws -> String {
        guard canReceiveConnectedCopy, page?.id == expected.id, let history = reviewHistory, let browser,
              let window = browser.viewIfLoaded?.window, whileSourceIsCurrent() else { throw GoogleDriveFailure.changed }
        let visit = browser.locationVisitID
        let context = ActionContext(page: expected, parent: window, browser: browser) { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return isConnected && page?.id == expected.id && browser.currentGoogleDriveTab === self
                && browser.locationVisitID == visit && !browser.isBrowserSuspended && !browser.isReadOnlyFileSession
                && browser.viewIfLoaded?.window === window
        }
        try context.requirePresentation()
        let current: @MainActor @Sendable () -> Bool = {
            (try? context.requirePresentation()) != nil && whileSourceIsCurrent()
        }
        let transfer = Task { [weak self, session] in
            try await submit(session, history, current) { [weak self] completed, total in
                await MainActor.run {
                    guard let self, current() else { return }
                    self.actionProgress = .init(completed: completed, total: total)
                    self.actionStatus = "Copying from \(provider) to Google Drive…"
                    self.syncControls()
                }
            }
        }
        actionStatus = folder ? "Receiving a folder from \(provider)…" : "Receiving a file from \(provider)…"
        fileAction = Task { [self] in
            defer { fileAction = nil; actionProgress = nil; syncControls() }
            let result = await withTaskCancellationHandler { await transfer.result } onCancel: { transfer.cancel() }
            guard context.ownsVisit() else { return }
            switch result {
            case .success(.folder(let outcome)):
                if outcome.interruption == .checkChildActivity { updatePublicationReview(true, on: expected) }
                let message = await finishFolderUpload(outcome, from: context, copying: true)
                if context.ownsVisit() { actionStatus = message }
            case .success(.file(let outcome)):
                if let child {
                    if GoogleDriveNewItems.requiresReview(outcome) { updatePublicationReview(true, on: expected) }
                    actionStatus = Self.message(for: outcome, inside: child)
                } else {
                    let message = await finishPublication(outcome, from: context)
                    if context.ownsVisit() { actionStatus = message }
                }
            case .failure(let error):
                actionStatus = if error is CancellationError { "Copy stopped." }
                    else if let issue = error as? WebDAVFailure { issue.userMessage }
                    else if let issue = error as? OneDriveFailure { issue.userMessage }
                    else { (error as? GoogleDriveFailure ?? .serviceUnavailable).userMessage }
            }
        }
        syncControls()
        let outcome = try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() }
        return switch outcome {
        case .file(let file):
            if let child { Self.message(for: file, inside: child) } else { GoogleDriveNewItems.message(for: file) }
        case .folder(let folder): Self.folderTransferMessage(folder, copying: true)
        }
    }
    @objc func pasteLocalCopies() {
        guard canPasteLocalFiles, let browser else { return }
        guard let offer = browser.captureLocalCopyOffer(upTo: GoogleDriveNewItems.maximumUploadCount) else {
            actionStatus = "Copy up to four different local files to upload here."
            syncControls()
            return
        }
        requestUpload(offer: offer, message: "Checking the copied files…")
    }

    private static func message(for outcome: GoogleDriveCopyOutcome, inside child: GoogleDriveSelectedItem) -> String {
        if case .created(_, let name, false) = outcome {
            return "Verified \(GoogleDriveFolderLocation.visibleName(name)) in \(GoogleDriveFolderLocation.visibleName(child.name))."
        }
        return GoogleDriveNewItems.message(for: outcome)
    }

    private func create(_ kind: GoogleDriveNewItems.Kind) {
        guard kind.isFolder ? canCreateFolder : canCreateTextFile else { return }
        beginAction(message: kind.isFolder ? "Choosing a folder name…" : "Choosing a file name…") { [self] context in
            let target: GoogleDriveNewItems.Target
            #if DEBUG
            if context.browser.isControlledVerification, let newItemNameForVerification, let reviewHistoryForVerification {
                var generated = publicationTarget(context)
                generated.nameReviewForVerification = (newItemNameForVerification, reviewHistoryForVerification)
                target = generated
            } else { target = publicationTarget(context) }
            #else
            target = publicationTarget(context)
            #endif
            guard let result = try await GoogleDriveNewItems.create(kind, to: target) else { return nil }
            return await finishPublication(result, from: context)
        }
    }

    @discardableResult private func requestUpload(offer: BrowserLocalCopyOffer? = nil, allowsDroppedFolder: Bool = false,
                                                 fromStagedTransfer: Bool = false,
                                                 message: String = "Choosing local files to upload…") -> Bool {
        let shared = offersSharedDriveFileUpload
        guard canUploadFiles else { return false }
        return beginAction(requiresKeyWindow: !fromStagedTransfer, message: message) { [self] context in
            let result: GoogleDriveNewItems.UploadOutcome?
            do {
                let target = publicationTarget(context, verifyingPublication: offer != nil)
                result = try await GoogleDriveNewItems.upload(to: target, localFiles: localFiles,
                    cloudRoots: { context.browser.chosenCloudRoots }, allowsMultiple: true, allowsLargeSingleFile: !shared,
                    offer: offer, allowsDroppedFolder: allowsDroppedFolder)
            } catch is BrowserLocalCopyOffer.Changed { return BrowserLocalCopyOffer.changedMessage }
            guard let result else { return nil }
            switch result {
            case .file(let publication): return await finishPublication(publication, from: context)
            case .folder(let folder): return await finishFolderUpload(folder, from: context)
            case .group(let group):
                if group.requiresReview && context.ownsVisit() { updatePublicationReview(true, on: context.page) }
                return await refreshRevealingItems(group.verifiedIDs, message: group.message, from: context)
            }
        }
    }

    private func requestUpload(_ offer: BrowserLocalCopyOffer, into child: GoogleDriveSelectedItem,
                               fromStagedTransfer: Bool = false) -> Bool {
        guard canUploadFiles, page?.allowsLocalDropIntoFolder(child) == true else { return false }
        return beginAction(requiresKeyWindow: !fromStagedTransfer, message: "Checking the receiving Google Drive folder…") { [self] context in
            if !fromStagedTransfer { try context.requirePresentation() }
            guard context.page.allowsLocalDropIntoFolder(child) else { throw GoogleDriveFailure.changed }
            let folder = try await session.openChildInSeparateBrowser(id: child.id, from: context.page)
            guard let location = folder.browserPath.last else { throw GoogleDriveFailure.changed }
            let result: GoogleDriveNewItems.UploadOutcome?
            do {
                if !fromStagedTransfer { try context.requirePresentation() }
                guard folder.showsAccountDrive, !folder.isIncomplete, folder.canAddChildren else {
                    throw GoogleDriveFailure.unsupportedItem
                }
                let target = publicationTarget(context, page: folder, verifyingPublication: true)
                result = try await GoogleDriveNewItems.upload(to: target, localFiles: localFiles,
                    cloudRoots: { context.browser.chosenCloudRoots }, allowsLargeSingleFile: true, offer: offer,
                    allowsDroppedFolder: folder.canOpenChild, requiringVacantName: true)
            } catch {
                await session.closeBrowser(location.browserID)
                if error is BrowserLocalCopyOffer.Changed { return BrowserLocalCopyOffer.changedMessage }
                throw error
            }
            await session.closeBrowser(location.browserID)
            switch result {
            case .file(let outcome):
                if GoogleDriveNewItems.requiresReview(outcome) && context.ownsVisit() {
                    updatePublicationReview(true, on: context.page)
                }
                return Self.message(for: outcome, inside: child)
            case .folder(let uploaded):
                if context.ownsVisit() && (GoogleDriveNewItems.requiresReview(uploaded.folder) || uploaded.interruption == .checkChildActivity) {
                    updatePublicationReview(true, on: context.page)
                }
                return Self.folderTransferMessage(uploaded, copying: false)
            case .group, nil: return nil
            }
        }
    }

    private func admissibleDrop(_ info: NSDraggingInfo) -> LocalFileDropSource? {
        guard canUploadFiles, let browser, browser.currentGoogleDriveTab === self,
              browser.view.window?.isKeyWindow == true || browser.isControlledVerification, browser.view.window?.attachedSheet == nil,
              let source = BrowserDragDropController.captureLocalFileDropSource(info),
              (1...GoogleDriveNewItems.maximumUploadCount).contains(source.urls.count),
              source.urls.count == 1 || !source.urls.contains(where: \.hasDirectoryPath),
              !offersSharedDriveFileUpload || canUploadLocalFolder || source.urls.first?.hasDirectoryPath == false,
              !acceptedDrops.contains(source.key) else { return nil }
        return source
    }

    private func allowsCopyDrop(_ info: NSDraggingInfo) -> Bool {
        BrowserDragDropController.operation(internalSource: false, sameFileSystem: false, modifiers: NSEvent.modifierFlags,
            allowed: info.draggingSourceOperationMask, controlAliases: table.behavior.controlAliasesEnabled) == .copy
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        checkedChildDrop = nil
        guard tableView === table, allowsCopyDrop(info) else { return [] }
        if let remote = RemoteDownloadDrag.capture(info) {
            if operation == .on, visibleItems.indices.contains(row), visibleItems[row].isFolder,
               let page, page.showsAccountDrive, !page.isSharedDriveBrowser,
               page.allowsLocalDropIntoFolder(visibleItems[row]),
               remote.allowsUniversalTransfer(to: self, intoFolderRow: row) {
                let child = visibleItems[row]
                checkedChildDrop = .init(source: .oneDrive(remote.token), page: page.id, row: row, folder: child)
                tableView.setDropRow(row, dropOperation: .on)
                return .copy
            }
            guard remote.allowsUniversalTransfer(to: self, intoFolderRow: nil) else { return [] }
        } else {
            guard let source = admissibleDrop(info) else { return [] }
            if operation == .on, visibleItems.indices.contains(row), visibleItems[row].isFolder,
               let page, page.showsAccountDrive, !page.isSharedDriveBrowser {
                let folder = visibleItems[row]
                guard source.urls.count == 1, page.allowsLocalDropIntoFolder(folder) else { return [] }
                checkedChildDrop = .init(source: .local(source.key), page: page.id, row: row, folder: folder)
                tableView.setDropRow(row, dropOperation: .on)
                return .copy
            }
        }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        let child = checkedChildDrop
        checkedChildDrop = nil
        guard tableView === table, dropOperation == .on, allowsCopyDrop(info) else { return false }
        if let remote = RemoteDownloadDrag.capture(info) {
            let targetRow: Int?
            if let child {
                guard matchesChildDrop(child, source: .oneDrive(remote.token), row: row) else { return false }
                targetRow = row
            } else {
                guard row == -1 else { return false }
                targetRow = nil
            }
            return remote.admitUniversalTransfer(to: self, intoFolderRow: targetRow) { [weak self] msg in
                self?.actionStatus = msg
                self?.syncControls()
            }
        }
        guard let source = admissibleDrop(info), let browser else { return false }
        let childFolder: GoogleDriveSelectedItem?
        if let child {
            guard matchesChildDrop(child, source: .local(source.key), row: row) else { return false }
            childFolder = child.folder
        } else {
            guard row == -1 else { return false }
            childFolder = nil
        }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        if let childFolder {
            guard requestUpload(offer, into: childFolder) else { return false }
        } else {
            guard requestUpload(offer: offer, allowsDroppedFolder: canUploadLocalFolder,
                                message: "Checking the dropped items…") else { return false }
        }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    private func matchesChildDrop(_ child: ChildDrop, source: ChildDrop.Source, row: Int) -> Bool {
        child.source == source && child.row == row && child.page == page?.id
            && visibleItems.indices.contains(row) && visibleItems[row].id == child.folder.id
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, on pageID: UUID) -> Bool {
        guard page?.id == pageID, canUploadFiles, offer.isCurrent else { return false }
        if let browser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        return requestUpload(offer: offer, allowsDroppedFolder: canUploadLocalFolder,
                             message: "Uploading local items to Google Drive…")
    }

    var transferProviderID: String { "gdrive:\(root.browserID.uuidString)" }
    var transferProviderName: String { "Google Drive" }
    var transferHostBrowser: BrowserViewController? { browser }
    func clearTransferNotice() {
        actionStatus = nil
        syncControls()
    }

    func canExportSelectedItems() -> RemoteTransferDescriptor? {
        let items = table.selectedRowIndexes.compactMap { visibleItems.indices.contains($0) ? visibleItems[$0] : nil }
            .filter { !$0.isFolder }
        guard !items.isEmpty else { return nil }
        return RemoteTransferDescriptor(providerName: transferProviderName, itemCount: items.count, includesFolders: false)
    }

    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL] {
        let items = table.selectedRowIndexes.compactMap { visibleItems.indices.contains($0) ? visibleItems[$0] : nil }
            .filter { !$0.isFolder }
        var staged: [URL] = []
        for item in items {
            progress("Staging “\(item.name)” from Google Drive…")
            let data = try await session.readPreviewBytes(id: item.id, in: page)
            let filename = item.canPreviewWorkspacePDF && !item.name.lowercased().hasSuffix(".pdf") ? item.name + ".pdf" : item.name
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: filename) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        guard fileCount > 0, !includesFolders, canUploadFiles else { return false }
        if let intoFolderRow {
            guard fileCount == 1, visibleItems.indices.contains(intoFolderRow),
                  page?.allowsLocalDropIntoFolder(visibleItems[intoFolderRow]) == true else { return false }
        }
        return true
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard !urls.isEmpty, canUploadFiles else { return false }
        if let browser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        let started: Bool
        if let intoFolderRow, urls.count == 1, visibleItems.indices.contains(intoFolderRow),
           page?.allowsLocalDropIntoFolder(visibleItems[intoFolderRow]) == true {
            started = requestUpload(offer, into: visibleItems[intoFolderRow], fromStagedTransfer: true)
        } else {
            started = requestUpload(offer: offer, allowsDroppedFolder: false, fromStagedTransfer: true,
                                    message: "Uploading transferred items…")
        }
        guard started else { return false }
        let activeTask = fileAction
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    @objc func openConnectionPreferences() {
        guard let browser, let window = browser.viewIfLoaded?.window else { return }
        let label = page?.accountNickname ?? page?.accountDisplayName ?? "Google Drive"
        let key = "google-drive:" + (page?.accountDisplayName ?? root.browserID.uuidString)
        CloudConnectionPreferencesSheet.present(
            connectionKey: key,
            displayName: label,
            providerMark: .googleDrive,
            settings: browser.settings,
            in: window
        )
    }

    private func publicationTarget(_ context: ActionContext, page: GoogleDriveFolderPage? = nil,
                                   verifyingPublication: Bool = false, confirmingPeer: (@MainActor () -> Bool)? = nil) -> GoogleDriveNewItems.Target {
        let activePage = page ?? context.page
        let key = "google-drive:" + (activePage.accountDisplayName ?? root.browserID.uuidString)
        var target = GoogleDriveNewItems.Target(page: activePage, session: session, parent: context.parent,
            isCurrent: { context.isCurrent() && confirmingPeer?() != false }, report: { [weak self] message, progress in
            guard let self, context.isCurrent() else { return }
            actionStatus = message
            actionProgress = progress
            syncControls()
        })
        target.confirmsAdditiveUpload = context.browser.settings.cloudPreferences.confirmsAdditiveUploads(for: key)
        #if DEBUG
        if verifyingPublication, context.browser.isControlledVerification, let uploadNameForVerification, let reviewHistoryForVerification {
            var generated = target
            generated.nameReviewForVerification = (uploadNameForVerification, reviewHistoryForVerification)
            return generated
        }
        #endif
        return target
    }

    private func finishPublication(_ result: GoogleDriveCopyOutcome, from context: ActionContext) async -> String? {
        let message = GoogleDriveNewItems.message(for: result)
        if GoogleDriveNewItems.requiresReview(result) && context.ownsVisit() {
            updatePublicationReview(true, on: context.page)
        }
        guard case .created(let id, _, _) = result else { return message }
        return await refreshRevealingItems([id], message: message, from: context)
    }

    private func finishFolderUpload(_ uploaded: GoogleDriveFolderUploadOutcome, from context: ActionContext,
                                    copying: Bool = false) async -> String? {
        guard case .created(let id, _, false) = uploaded.folder else {
            return await finishPublication(uploaded.folder, from: context)
        }
        return await refreshRevealingItems([id], message: Self.folderTransferMessage(uploaded, copying: copying), from: context)
    }

    private static func folderTransferMessage(_ uploaded: GoogleDriveFolderUploadOutcome, copying: Bool) -> String {
        guard case .created(_, let name, false) = uploaded.folder else { return GoogleDriveNewItems.message(for: uploaded.folder) }
        let shownName = GoogleDriveFolderLocation.visibleName(name)
        let files = "\(uploaded.filesVerified.formatted()) of \(uploaded.totalFiles.formatted()) files"
        var message = if uploaded.totalSubfolders > 0 {
            "Verified \(files) and \(uploaded.subfoldersVerified.formatted()) of \(uploaded.totalSubfolders.formatted()) subfolders in \(shownName)."
        } else if uploaded.totalFiles == 0 { "Created \(shownName) in Google Drive." }
        else { "Verified \(files) in \(shownName)." }
        switch uploaded.interruption {
        case .stopped: message += copying ? " Copy stopped." : " Upload stopped."
        case .sourceOrFolderChanged:
            let allVerified = uploaded.filesVerified == uploaded.totalFiles && uploaded.subfoldersVerified == uploaded.totalSubfolders
            message += allVerified ? " Check the new folder’s location in Drive."
                : (copying ? " The remaining items could not be copied." : " The remaining items could not be uploaded.")
        case .checkChildActivity: message += " Check Drive Activity for the affected item."
        case nil: break
        }
        return message
    }

    private func refreshRevealingItems(_ ids: Set<String>, message: String, from context: ActionContext) async -> String {
        guard !ids.isEmpty, context.isCurrent() else { return message }
        guard let updated = try? await session.navigate(from: context.page, to: .currentPage), context.isCurrent() else {
            return message + (ids.count == 1 ? " Refresh this folder to locate the item." : " Refresh this folder to locate the items.")
        }
        actionTracksSelection = false
        present(updated)
        let matched = revealVisibleItems(ids)
        let result = if matched == ids.count { message }
            else if ids.count == 1 { message + " The item is outside the current page or filter." }
            else { message + " Some items are outside the current page or filter." }
        actionStatus = result
        return result
    }

    @objc func reviewPublications() {
        guard canReviewDriveActivity else { return }
        beginAction(message: "Checking Google Drive activity…") { [self] context in
            guard let history = reviewHistory else { throw GoogleDriveFailure.receiptUnavailable }
            let report = try await activityReviews(on: context.page, history: history)
            let accountWide = context.page.showsAccountDrive
            try context.requirePresentation()
            updatePublicationReview(report.requiresReview, on: context.page)
            guard !report.entries.isEmpty else {
                return report.notice ?? (accountWide ? "No local Drive activity for this account needs review."
                    : "No Google Drive activity in this folder needs review.")
            }
            guard let choice = await chooseDriveActivity(report, in: context, accountWide: accountWide) else { return nil }
            try context.requirePresentation()
            if choice.forget {
                guard accountWide, await GoogleDriveNewItems.confirmForgetting(name: choice.record.name, in: context.parent) else { return nil }
                try context.requirePresentation()
                switch choice.record {
                case .copy(let copy): try await session.forgetAccountCopyReview(copy, in: context.page, history: history)
                case .rename(let rename):
                    guard let renameHistory else { throw GoogleDriveFailure.receiptUnavailable }
                    try await session.forgetAccountRenameReview(rename, in: context.page, history: renameHistory)
                case .trash(let change):
                    guard let trashHistory else { throw GoogleDriveFailure.receiptUnavailable }
                    try await session.forgetAccountTrashReview(change, in: context.page, history: trashHistory)
                case .move(let move):
                    guard let moveHistory else { throw GoogleDriveFailure.receiptUnavailable }
                    try await session.forgetAccountMoveReview(move, in: context.page, history: moveHistory)
                }
                if context.ownsVisit() { restoreActivityReview(on: context.page) }
                return "Forgot the local verification record."
            }
            switch choice.record {
            case .copy(let copy):
                guard let result = try await session.verifyCopy(copy, in: context.page, history: history) else {
                    throw GoogleDriveFailure.changed
                }
                if report.entries.count == 1 && report.notice == nil && !GoogleDriveNewItems.requiresReview(result) && context.ownsVisit() {
                    updatePublicationReview(false, on: context.page)
                }
                return await finishPublication(result, from: context)
            case .rename(let rename):
                guard let renameHistory else { throw GoogleDriveFailure.receiptUnavailable }
                switch try await session.verifyRename(rename, in: context.page, history: renameHistory) {
                case .requestedNameVisible(let pending):
                    return await finishRename(item: rename.itemID, name: rename.requestedName, recordPending: pending, from: context)
                case .originalNameVisible: return "Drive still shows the earlier name. This record remains for review."
                case .needsReview: return "The current name or version differs from the recorded rename. Review this file in Google Drive."
                }
            case .trash(let change):
                guard let trashHistory else { throw GoogleDriveFailure.receiptUnavailable }
                let result = try await session.verifyTrashChange(change, in: context.page, history: trashHistory)
                return await finishTrashChange(result, action: change.action, name: change.name, isFolder: change.isFolder, from: context)
            case .move(let move):
                guard let moveHistory else { throw GoogleDriveFailure.receiptUnavailable }
                let result = try await session.verifyMove(move, in: context.page, history: moveHistory)
                return await finishMove(result, name: move.name, isFolder: move.isFolder, from: context)
            }
        }
    }

    private func chooseDriveActivity(_ report: ActivityReport, in context: ActionContext,
                                     accountWide: Bool) async -> (record: ActivityRecord, forget: Bool)? {
        #if DEBUG
        if context.browser.isControlledVerification {
            observeActivityReviewForVerification?(report.entries.map(\.title), report.notice)
            guard let chosen = activityReviewForVerification else { return nil }
            let matching = report.entries.first { $0.canVerify && $0.record.id == chosen }
            return matching.map { ($0.record, false) }
        }
        #endif
        return await GoogleDriveNewItems.chooseReview(report.entries, in: context.parent, canForget: accountWide,
                                                      accountWide: accountWide, notice: report.notice)
    }

    #if DEBUG
    func beginDownloadDragForVerification(board: NSPasteboard, sequence: Int) -> Bool {
        guard browser?.isControlledVerification == true else { return false }
        defer { preparedDownloadDrag = nil }
        guard let offer = preparedDownloadDrag, RemoteDownloadDrag.beginForVerification(offer, board: board, sequence: sequence) else {
            return false
        }
        activeDownloadDrag = (offer, sequence)
        return true
    }

    var selectedSnapshotForVerification: NativeTextSnapshotController? {
        selected.flatMap { documents[$0.id] }
    }

    var historicalSnapshotForVerification: NativeTextSnapshotController? { historicalDocument }
    var versionComparisonForVerification: EditorComparisonWindow? { comparison }

    @discardableResult func revealNameMatchForVerification(_ match: GoogleDriveFolderNameMatch) -> Bool {
        guard browser?.isControlledVerification == true else { return false }
        return beginAction(message: "Checking a generated Drive match…") { [self] context in
            try await revealNameMatch(match, during: context)
            return nil
        }
    }

    @discardableResult func createFolderForVerification(named name: String, history: GoogleDriveCopyHistory) -> Bool {
        guard browser?.isControlledVerification == true else { return false }
        return beginAction(message: "Creating a generated Drive folder…") { [self] context in
            let result = try await session.createFolder(named: name, in: context.page, history: history)
            return await finishPublication(result, from: context)
        }
    }

    #endif

    /// The old context stops delivering immediately; keep its tasks owned
    /// until they have returned. Closing the window can then join them.
    @discardableResult
    func connectionDidClose() -> Task<Void, Never> {
        if let draining { return draining }
        finishDownloadDrag()
        let action = fileAction, load = listing, observation = reviewObservation?.task
        action?.cancel()
        load?.cancel()
        observation?.cancel()
        isConnected = false
        busy = false
        page = nil
        if let browser { browser.tabStrip.update(tabs: browser.tabs, activeID: browser.activeID) }
        delivery = nil
        loadedNameQuery = ""
        actionStatus = nil
        checkedAccountStorage = nil
        publicationReviewFolder = nil
        failure = reconnectIdentity == nil ? "Google Drive is disconnected. Choose Connect to open a new tab."
            : "Google Drive is disconnected. Choose Reconnect to open it again."
        displayCurrentPage(preserving: [])
        syncControls()
        browser?.refreshGoogleDriveLocations()
        let textViews = Array(documents.values) + [historicalDocument].compactMap { $0 }, imageView = raster, review = comparison
        documents.removeAll()
        historicalDocument = nil
        raster = nil
        comparison = nil
        let drain = Task {
            await load?.value
            await action?.value
            await observation?.value
            for view in textViews { await view.closeAndDrain() }
            await imageView?.closeAndDrain()
            await review?.closeAndDrain()
        }
        draining = drain
        return drain
    }

    func forgetSavedConnection(id: UUID) {
        guard savedConnectionID == id, !isConnected else { return }
        savedConnectionID = nil
        reconnectIdentity = nil
        failure = "Google Drive connection forgotten on this Mac."
        syncControls()
    }

    func retire() {
        browser = nil
        let draining = connectionDidClose()
        Task { [session, root] in
            await session.closeBrowser(root.browserID)
            await draining.value
        }
    }

    func leaveVisit() {
        finishDownloadDrag()
        checkedChildDrop = nil
        fileAction?.cancel()
        reviewObservation?.task.cancel()
        actionStatus = nil
        if let folder = publicationReviewFolder, browser?.location != .googleDrive(folder) {
            publicationReviewFolder = nil
        }
    }

    func rebind(to browser: BrowserViewController) {
        guard self.browser !== browser else { return }
        leaveVisit()
        listing?.cancel()
        removeFromSuperview()
        self.browser = browser
    }

    private func syncControls() {
        first.isEnabled = hasCurrentPage && (page?.number ?? 0) > 1
        previous.isEnabled = hasCurrentPage && page?.canGoToPreviousPage == true
        next.isEnabled = hasCurrentPage && page?.hasNextPage == true
        pages.isHidden = page?.hasNextPage != true && (page?.number ?? 0) < 2
        if let browser, browser.currentGoogleDriveTab === self {
            browser.renderGoogleDriveStatus()
            browser.folderFilter.synchronize()
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !restoringSortedSelection { selectedRowsDidChange() }
    }

    private func selectedRowsDidChange() {
        selectionRevision &+= 1
        if actionTracksSelection { fileAction?.cancel() }
        if fileAction == nil || actionTracksSelection { actionStatus = nil }
        syncControls()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        let selection = selectedIDs
        finishDownloadDrag()
        restoringSortedSelection = true
        displayCurrentPage(preserving: selection)
        restoringSortedSelection = false
        if selectedIDs != selection { selectedRowsDidChange() }
        else { syncControls() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleItems.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard visibleItems.indices.contains(row), let key = column?.identifier.rawValue else { return nil }
        let item = visibleItems[row]
        let text: String
        switch key {
        case "name": text = GoogleDriveFolderLocation.visibleName(item.name)
        case "modified":
            text = displayedDate(for: item)?.formatted(date: .abbreviated, time: .shortened) ?? "—"
        case "kind": text = item.browserKind.label
        case "size": text = item.browserSize ?? "—"
        default: return nil
        }
        let cell = FileTableCell.remote(in: tableView, column: key, text: text, role: key == "name" ? item.browserKind.icon : nil)
        if let name = cell as? FileNameCellView {
            var facts = [text]
            if item.starred == true {
                name.showNameBadge("★", color: .systemOrange)
                facts.append("starred")
            }
            if let color = item.folderColor {
                name.imageView?.contentTintColor = color.nativeColor
                name.toolTip = "Google Drive folder color \(color.hex.uppercased())"
                facts.append("folder color \(color.hex.uppercased())")
            }
            name.setAccessibilityLabel(facts.joined(separator: ", "))
        }
        return cell
    }
}

@MainActor private extension GoogleDriveFolderColor {
    var nativeColor: NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    var swatch: NSImage {
        let fill = nativeColor
        return NSImage(size: .init(width: 18, height: 18), flipped: false) { bounds in
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
            fill.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.stroke()
            return true
        }
    }
}

extension GoogleDriveSelectedItem {
    var localDraftActionTitle: String? {
        guard canEditLocalCopy else { return nil }
        return textRepresentation == .googleSheetsCSV ? "Edit First Sheet as CSV…" : "Edit a Local Copy…"
    }

    var browserKind: (label: String, icon: FileIconRole) {
        switch workspaceKind {
        case .document: ("Google Docs", .document)
        case .spreadsheet: ("Google Sheets", .spreadsheet)
        case .presentation: ("Google Slides", .presentation)
        case .drawing: ("Google Drawings", .image)
        case .form: ("Google Forms", .configuration)
        case .shortcut: ("Drive shortcut", .symbolicLink)
        case nil: (
            FileKindText.string(name: GoogleDriveFolderLocation.visibleName(name), kind: isFolder ? "directory" : "file"),
            FileIconRole.classify(name: name, kind: isFolder ? "directory" : "file")
        )
        }
    }

    var browserSize: String? { byteCount.flatMap { UInt64(exactly: $0) }.map(FileSizeText.unsigned) }
}

struct GoogleDriveReconnectVisit: Equatable {
    let location: GoogleDriveFolderLocation
    let identity: GoogleDriveReconnectIdentity
    let savedConnectionID: UUID?
    private let tab: UUID, visit: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .googleDrive(let location) = browser.location,
              let owner = browser.currentGoogleDriveTab, !owner.isConnected,
              owner.root.browserID == location.browserID, let identity = owner.reconnectIdentity else { return nil }
        self.location = location
        self.identity = identity
        savedConnectionID = owner.savedConnectionID
        tab = browser.activeID
        visit = browser.sessionID
    }

    @MainActor func isCurrent(in browser: BrowserViewController) -> Bool {
        browser.isActiveCommandPane && Self(from: browser) == self
    }
}

@MainActor extension BrowserViewController {
    func installGoogleDriveTab(_ owner: GoogleDriveBrowserTabController, replacing disconnected: GoogleDriveReconnectVisit? = nil,
                               nickname: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var admittedNickname = nickname
        if let disconnected {
            guard owner.isConnected, owner.reconnectIdentity == disconnected.identity, disconnected.isCurrent(in: self),
                  let previous = currentGoogleDriveTab else { return false }
            admittedNickname = nickname ?? tabs[activeIndex].connectionName(for: .googleDrive(previous.root))
            guard tabs[activeIndex].replaceDisconnectedDriveLocation(disconnected.location, with: owner.root) else { return false }
            googleDriveTabs[activeID] = owner
            previous.retire()
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .googleDrive(owner.root))
            googleDriveTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let admittedNickname { tabs[activeIndex].nameCurrentConnection(admittedNickname) }
        loadLocation(animatingTab: disconnected == nil)
        refreshGoogleDriveLocations()
        return true
    }

    func loadGoogleDriveLocation(_ location: GoogleDriveFolderLocation) {
        isLoading = false
        folderLoadingFeedbackTask?.cancel(); folderLoadingFeedbackTask = nil
        overlay.isHidden = true
        guard let owner = currentGoogleDriveTab, owner.root.browserID == location.browserID else {
            googleDriveHost.subviews.forEach { $0.removeFromSuperview() }
            renderGoogleDriveStatus()
            return
        }
        if owner.superview !== googleDriveHost {
            googleDriveHost.subviews.forEach { $0.removeFromSuperview() }
            owner.removeFromSuperview()
            pin(owner, inside: googleDriveHost)
        }
        owner.attach(to: self, location: location)
    }

    @objc func downloadDriveSelection(_ sender: Any?) { currentGoogleDriveTab?.downloadSelection() }
    @objc func downloadDriveFolderSelection(_ sender: Any?) { currentGoogleDriveTab?.downloadFolderSelection() }
    @objc func uploadDriveFiles(_ sender: Any?) { currentGoogleDriveTab?.uploadLocalFiles() }
    @objc func uploadDriveFolder(_ sender: Any?) { currentGoogleDriveTab?.uploadLocalFolder() }
    @objc func reviewDriveActivity(_ sender: Any?) { currentGoogleDriveTab?.reviewPublications() }
    @objc func openDriveFolderInNewTab(_ sender: Any?) { currentGoogleDriveTab?.openSelectedFolderInNewTab() }
    @objc func showDriveFileShortcutTarget(_ sender: Any?) { currentGoogleDriveTab?.showSelectedInMyDrive() }
    @objc func copyDriveItemToOtherPane(_ sender: Any?) { currentGoogleDriveTab?.copySelectedItemToOtherPane() }
    @objc func openSharedDriveItems(_ sender: Any?) { currentGoogleDriveTab?.openSharedItems() }
    @objc func openGoogleStarred(_ sender: Any?) { currentGoogleDriveTab?.openStarred() }
    @objc func openGoogleRecent(_ sender: Any?) { currentGoogleDriveTab?.openRecent() }
    @objc func openGoogleSharedDrives(_ sender: Any?) { currentGoogleDriveTab?.openSharedDrives() }
    @objc func openGoogleDriveTrash(_ sender: Any?) { currentGoogleDriveTab?.openTrash() }
    @objc func showGoogleSharedDriveTrash(_ sender: Any?) { currentGoogleDriveTab?.showSharedDriveTrash() }
    @objc func restoreGoogleDriveSelection(_ sender: Any?) { currentGoogleDriveTab?.restoreSelectedItem() }
    @objc func showDriveVersions(_ sender: Any?) { currentGoogleDriveTab?.browseVersions() }
    @objc func showDriveComments(_ sender: Any?) { currentGoogleDriveTab?.showComments() }
    @objc func copyEarlierDriveVersion(_ sender: Any?) { currentGoogleDriveTab?.copyEarlierVersion() }

    func renderGoogleDriveStatus() {
        let owner = currentGoogleDriveTab
        loadingIndicator.show(owner?.checking == true, delayingFor: sessionID)
        let message: String
        if let failure = owner?.failure { message = failure }
        else if let action = owner?.actionStatus { message = action }
        else if owner?.busy == true { message = "Checking the Google Drive folder…" }
        else if let page = owner?.page {
            let selection = owner?.table.numberOfSelectedRows ?? 0
            let count = page.items.count.formatted()
            var facts = [owner?.loadedNameQuery.isEmpty == false
                ? "\((owner?.displayedCount ?? 0).formatted()) of \(count) shown"
                : (page.items.count == 1 ? "1 item" : "\(count) items"), "Page \(page.number.formatted())"]
            if selection > 0 { facts.append("\(selection.formatted()) selected") }
            if let item = owner?.selected {
                facts.append(item.browserKind.label)
                if let size = item.browserSize { facts.append(size) }
                if let quota = item.driveQuotaBytes, item.byteCount.flatMap(UInt64.init(exactly:)) != quota {
                    facts.append(FileSizeText.unsigned(quota) + " in Drive storage")
                }
                if item.hasReadOnlyContent { facts.append("Content locked") }
                if item.starred == true { facts.append("Starred") }
            } else if let total = owner?.selectedFileSizeTotal {
                facts.append(total)
            }
            if let prefix = page.namePrefix { facts.append("Name starts with \(GoogleDriveFolderLocation.visibleName(prefix))") }
            if page.starredOnly { facts.append("Starred items only") }
            if page.isIncomplete { facts.append("Partial listing") }
            message = facts.joined(separator: " · ")
        } else { message = "Google Drive is disconnected." }
        status.stringValue = message
        status.toolTip = message
        let scope = if owner?.page?.isTrash == true { "Trash" }
            else if owner?.page?.isSharedWithMe == true { "Shared with Me" }
            else if owner?.page?.isStarredCollection == true { "Starred" }
            else if owner?.page?.isRecentCollection == true { "Recently Viewed" }
            else if let page = owner?.page, page.isSharedDriveBrowser {
                page.path.dropFirst().first.map(GoogleDriveFolderLocation.visibleName) ?? "Shared Drives"
            }
            else { owner?.page?.showsAccountDrive == true ? "My Drive" : "Selected folder" }
        var facts = ["Google Drive"]
        var metrics: [String] = []
        if owner?.isConnected == true {
            if let account = owner?.page?.accountDisplayName { facts.append("Connected as \(account)") }
            facts.append(scope)
            if let versions = owner?.reportedVersions { metrics.append(versions) }
            if let comments = owner?.reportedWorkspaceComments { metrics.append(comments) }
            if let requests = owner?.reportedAccessRequests { metrics.append(requests) }
            if let media = owner?.reportedMediaMetrics { metrics.append(media) }
            if owner?.failure != nil { facts.append("Listing needs refresh") }
            if owner?.page?.namePrefix != nil { facts.append("Name Search") }
            if owner?.hasPendingPublicationReview == true { facts.append("Activity needs review") }
        } else { facts.append("Disconnected") }
        showStatusContext(facts.joined(separator: " · "), action: owner?.statusAction, progress: owner?.statusProgress,
                          storage: owner?.isConnected == true ? owner?.accountStorageForFooter : nil,
                          metrics: metrics.joined(separator: " · "))
        updateGoogleDriveConnectionStatus()
        validateNavigationButtons()
    }

    func updateGoogleDriveConnectionStatus() {
        let owner = currentGoogleDriveTab
        let connected = owner?.isConnected == true
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if owner?.failure != nil { .attention }
            else if owner?.page == nil { .connecting }
            else { .connected }
        connectionIndicator.contextAction = { [weak self, weak owner] in
            guard let self else { return }
            if connected { owner?.showFolderActions(at: connectionIndicator) }
            else { reconnectGoogleDrive() }
        }
        var detail = ["Google Drive · \(phase.title)", location.displayName]
        if let page = owner?.page {
            if let account = page.accountDisplayName { detail.append("Connected as \(account)") }
            if let usage = owner?.checkedAccountStorageText {
                detail.append("Last checked Google storage · " + usage)
                detail.append(contentsOf: owner?.checkedAccountStorageDetails ?? [])
            } else if let storage = page.accountStorage {
                detail.append("Google storage at sign-in or renewal · " + GoogleDriveBrowserTabController.storageUsageText(storage))
            }
            if owner?.checkedAccountStorageText != nil || page.accountStorage != nil {
                detail.append("Usage includes Google services. Workspace accounts with pooled storage may show organization totals.")
            }
            let access = if page.canAddChildren { "Read and add new items" }
                else if page.canUploadFileToSharedDrive { "Can add files and folders" }
                else { page.canCreateFolder ? "Can create folders" : "Read only" }
            detail.append("Access: " + access)
            detail.append("Items: \(page.items.count.formatted()) on this page")
        }
        detail.append(owner?.failure ?? (connected ? "Click for folder actions." : "Click to connect again."))
        connectionIndicator.configure(phase, detail: detail.joined(separator: "\n"), motion: settings.motion)
    }

    func updateGoogleDriveBreadcrumbs() -> Bool {
        guard case .googleDrive(let location) = location else { return false }
        let trail = currentGoogleDriveTab?.page?.browserPath ?? [location]
        breadcrumbLocations = trail.map(BrowserLocation.googleDrive)
        let items = trail.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.googleDrive.image(maximumSize: 15) }
            return item
        }
        pathControl.setBreadcrumbs(items: items, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder in this Google Drive path."
        return true
    }

    private var googleDrivePanes: [BrowserViewController] {
        workspace.map { workspace in workspace.layout.paneIDs.compactMap { workspace.browsers[$0] } } ?? [self]
    }

    var googleDriveLocationRows: [SidebarNode] { googleDriveLocationRows(hidingSaved: []) }

    func googleDriveLocationRows(hidingSaved: Set<UUID>) -> [SidebarNode] {
        googleDrivePanes.filter { !$0.isBrowserSuspended }.flatMap { browser in
            browser.tabs.compactMap { tab in
                guard let owner = browser.googleDriveTabs[tab.id], owner.isConnected,
                      owner.savedConnectionID.map(hidingSaved.contains) != true else { return nil }
                let root = BrowserLocation.googleDrive(owner.root)
                let name = tab.connectionName(for: root) ?? owner.page?.accountDisplayName ?? "Google Drive"
                return SidebarNode(name, location: root, icon: "cloud", children: [],
                                   detail: "Google Drive · \(owner.root.name)")
            }
        }
    }

    func refreshGoogleDriveLocations() {
        for browser in googleDrivePanes where browser.isViewLoaded && !browser.isBrowserSuspended { browser.updateSidebarVolumes() }
    }

    @discardableResult
    func focusGoogleDriveLocation(_ root: GoogleDriveFolderLocation) -> Bool {
        for browser in googleDrivePanes where !browser.isBrowserSuspended {
            guard let tab = browser.tabs.first(where: { tab in
                guard let owner = browser.googleDriveTabs[tab.id] else { return false }
                return owner.root == root && owner.isConnected
            }) else { continue }
            workspace?.activate(browser, focus: false)
            browser.selectTab(tab.id)
            if !browser.isGoogleDriveLocation { browser.navigate(to: .googleDrive(root)) }
            browser.focusBrowserContent()
            return true
        }
        return false
    }

    func focusConnectedGoogleDrive(matching identity: GoogleDriveReconnectIdentity? = nil) -> Bool {
        let panes = [self] + googleDrivePanes.filter { $0 !== self }
        for pane in panes where !pane.isBrowserSuspended {
            for tab in pane.tabs {
                guard let owner = pane.googleDriveTabs[tab.id], owner.isConnected else { continue }
                if let identity {
                    guard owner.reconnectIdentity == identity, let page = owner.page,
                          page.showsAccountDrive, !page.isAccountCollection, !page.isSharedDriveBrowser else { continue }
                }
                return focusGoogleDriveLocation(owner.root)
            }
        }
        return false
    }

    func savedGoogleDriveMenu(_ shortcut: GoogleDriveAccountVault.SavedShortcut) -> NSMenu {
        let application = ApplicationGoogleDrive.shared
        let menu = NSMenu()
        menu.autoenablesItems = false
        let item = BrowserMenus.item("Open Google Drive", #selector(openGoogleDriveShortcut(_:)), target: self)
        item.isEnabled = application.canManage(shortcut) && canOpenGoogleDrive
        item.representedObject = shortcut
        menu.addItem(item)
        let manage = NSMenu()
        manage.autoenablesItems = false
        for (title, action) in [("Rename Connection…", #selector(renameGoogleDriveShortcut(_:))),
                                ("Switch Account…", #selector(switchGoogleDriveShortcut(_:))),
                                ("Forget Connection…", #selector(forgetGoogleDriveShortcut(_:)))] {
            let actionItem = BrowserMenus.item(title, action, target: self)
            actionItem.representedObject = shortcut
            actionItem.isEnabled = application.canManage(shortcut)
            manage.addItem(actionItem)
        }
        let management = NSMenuItem(title: "Manage Connection", action: nil, keyEquivalent: "")
        management.submenu = manage
        menu.addItem(management)
        return menu
    }

    func isCurrentGoogleDriveManagementVisit(_ visit: UUID, in window: NSWindow) -> Bool {
        !Task.isCancelled && !isBrowserSuspended && isActiveCommandPane && locationVisitID == visit
            && viewIfLoaded?.window === window && window.isKeyWindow && window.attachedSheet == nil
    }

    func updateSavedGoogleDriveName(_ name: String?, id: UUID) {
        var changed = false
        for index in tabs.indices {
            guard let owner = googleDriveTabs[tabs[index].id], owner.savedConnectionID == id else { continue }
            tabs[index].setConnectionDisplayName(name, for: .googleDrive(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func clearForgottenGoogleDriveTabs(id: UUID) {
        for index in tabs.indices {
            guard let owner = googleDriveTabs[tabs[index].id], owner.savedConnectionID == id else { continue }
            owner.forgetSavedConnection(id: id)
            tabs[index].setConnectionDisplayName(nil, for: .googleDrive(owner.root))
        }
        tabStrip.update(tabs: tabs, activeID: activeID)
    }

    @objc private func openGoogleDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? GoogleDriveAccountVault.SavedShortcut else { return }
        ApplicationGoogleDrive.shared.openSaved(shortcut, from: self)
    }

    @objc private func renameGoogleDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? GoogleDriveAccountVault.SavedShortcut else { return }
        ApplicationGoogleDrive.shared.renameSaved(shortcut, from: self)
    }

    @objc private func switchGoogleDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? GoogleDriveAccountVault.SavedShortcut,
              ApplicationGoogleDrive.shared.canManage(shortcut) else { return }
        ApplicationGoogleDrive.shared.chooseSavedAccount(excluding: shortcut.id, from: self)
    }

    @objc private func forgetGoogleDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? GoogleDriveAccountVault.SavedShortcut else { return }
        ApplicationGoogleDrive.shared.forgetSaved(shortcut, from: self)
    }
}
