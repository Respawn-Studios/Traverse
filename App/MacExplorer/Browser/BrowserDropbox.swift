import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class DropboxTabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    let root: DropboxFolderLocation
    let reconnectIdentity: DropboxReconnectIdentity
    fileprivate(set) var savedShortcut: DropboxSavedConnection.SavedShortcut?
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    private let session: DropboxSession
    private weak var browser: BrowserViewController?
    private var prepared: DropboxPage?
    private var selectAfterNavigation: UUID?
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private var activityPage: UUID?
    private var request: (id: UUID, task: Task<Void, Never>)? {
        didSet { if request != nil { activityRead?.task.cancel() } }
    }
    private struct DraftResponse: Sendable {
        let outcome: DropboxTextUpdateOutcome
        let refreshed: DropboxPage?
    }
    struct DraftSaveVisit: Equatable {
        fileprivate let location: UUID
        fileprivate let stopRevision: UUID
    }
    private var draftStopRevision = UUID()
    private var draftRequest: (id: UUID, task: Task<DraftResponse, Error>)? {
        didSet { if draftRequest != nil { activityRead?.task.cancel() } }
    }
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private let versions = CloudVersionPresentation()
    private let rasters = CloudRasterPresentation()
    private var acceptedDrops: [LocalFileDropKey] = []
    private struct ChildDrop {
        let source: LocalFileDropKey
        let page: UUID
        let item: UUID
    }
    private var checkedChildDrop: ChildDrop?
    private var checkedRemoteDrop: (token: UUID, page: UUID)?
    private(set) var page: DropboxPage?
    private(set) var failure: String?
    private(set) var actionStatus: String?
    private(set) var uploadProgress: BrowserViewController.StatusContextProgress?
    private(set) var storageStatus: DropboxStorageStatus?
    private var checksumReport: DropboxChecksumComparison?
    private var sharingReport: DropboxFileSharingStatus?
    private var versionCount: CloudVersionPresentation.ReportedCount?
    private(set) var hasPublicationActivity = false
    private(set) var activityUnavailable = false
    private(set) var isConnected = true

    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    var isLoading: Bool { request?.task.isCancelled == false || draftRequest?.task.isCancelled == false }
    var canOpenSelection: Bool {
        guard canShowProperties, let selected else { return false }
        if page?.folder.nameSearch != nil { return selected.containingPath != nil }
        if selected.isFolder { return true }
        return selected.canPreviewImage || snapshots.count < 8 && selected.canReadText
            && EditorOpeningSupport.key(forFilename: selected.name).map(EditorOpeningSupport.extensions.contains) == true
    }
    var canShowProperties: Bool { currentBrowser != nil && selected != nil && !isLoading && failure == nil }
    var canCompareChecksum: Bool {
        canShowProperties && isConnected && request == nil && draftRequest == nil
            && currentBrowser?.isActiveCommandPane == true && selected.map { page?.canCompareChecksum($0) == true } == true
    }
    fileprivate var checksumSummary: String? {
        switch checksumReport {
        case .matches: "Checksum matches"
        case .differentSize: "Different file size"
        case .differentChecksum: "Checksums differ"
        case nil: nil
        }
    }
    fileprivate var reportedVersions: String? {
        guard isConnected, failure == nil else { return nil }
        return versionCount?.caption(for: page?.id, selection: listing.selectionRevision)
    }
    fileprivate var selectedLockCaption: String? {
        guard isConnected, failure == nil, let lock = selected?.fileLock else { return nil }
        switch lock.heldByYou {
        case true?: return "Locked by you"
        case false?: return "Locked by another account"
        case nil: return "Locked in Dropbox"
        }
    }
    private var canCheckSharing: Bool {
        canShowProperties && isConnected && request == nil && draftRequest == nil
            && currentBrowser?.isActiveCommandPane == true && selected?.canBrowseVersions == true
    }
    fileprivate var selectedSharingCaption: String? {
        guard isConnected, failure == nil, let selected else { return nil }
        if let sharingReport {
            return sharingReport.hasDirectMembers == true ? "Directly shared" : Self.sharedFolderCaption(sharingReport.sharedFolder)
        }
        return Self.sharedFolderCaption(selected.sharedFolder)
    }

    private static func sharedFolderCaption(_ folder: DropboxFileSharingStatus.SharedFolder?) -> String? {
        switch folder {
        case .readOnly: "Read-only shared folder"
        case .shared: "In a shared folder"
        case nil: nil
        }
    }
    var canFindNames: Bool {
        isConnected && currentBrowser?.isActiveCommandPane == true && page != nil && page?.folder.nameSearch == nil
            && request == nil && draftRequest == nil && failure == nil
    }
    var canDownload: Bool {
        if canShowProperties, let selected,
           selected.canDownload || selected.requiresDownloadStaging && downloadStagingDirectory != nil { return true }
        return currentBrowser != nil && request == nil && failure == nil && downloadGroup != nil
    }
    private var downloadStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }
    var canDownloadFolder: Bool {
        guard canShowProperties, isConnected, request == nil, draftRequest == nil, let selected,
              page?.canDownloadFolder(selected) == true, let browser = currentBrowser, browser.isActiveCommandPane,
              !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil else { return false }
        return RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
    }
    var canBrowseVersions: Bool {
        canShowProperties && request == nil && selected?.canBrowseVersions == true && currentBrowser?.isActiveCommandPane == true
    }
    var canReviewDeletedEntries: Bool { canFindNames }
    var canCopyEarlierVersion: Bool {
        canBrowseVersions && canCreateFiles && currentBrowser?.isReadOnlyFileSession == false
            && currentBrowser?.hasFileCommandFocus == true
    }
    var canRestoreEarlierVersion: Bool {
        guard canCopyEarlierVersion, let page, let selected else { return false }
        return page.canRestoreEarlierVersion(selected)
    }
    var canCopyToLocalPane: Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return false }
        if canDownloadFolder, let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        guard canDownload else { return false }
        if let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        return !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty
    }
    var localPaneCopyTitle: String { selected?.isFolder == true ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }
    var canEditLocalCopy: Bool {
        guard canShowProperties, request == nil, let browser = currentBrowser, browser.hasFileCommandFocus,
              !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView), let selected else { return false }
        return LocalTextEditorFeature.ordinaryEnabled && selected.canReadDraftText
            && EditorOpeningSupport.supportsExplicitTextDraft(forFilename: selected.name)
    }
    var canCreateItems: Bool { canReviewActivity && page?.canCreateItems == true && failure == nil }
    var canCreateFolder: Bool {
        canReviewActivity && page?.canCreateFolders == true && failure == nil && currentBrowser?.isReadOnlyFileSession == false
    }
    var canCreateFiles: Bool { canReviewActivity && page?.canCreateFiles == true && failure == nil }
    var addsOnePersonalFile: Bool { page?.canAddPersonalFiles == true }
    var canAddFiles: Bool {
        canCreateFiles || canReviewActivity && addsOnePersonalFile && failure == nil
            && currentBrowser?.isReadOnlyFileSession == false
    }
    var canUploadLocalFolder: Bool { canReceiveLocalFolder && currentBrowser?.isActiveCommandPane == true }
    private var canReceiveLocalFolder: Bool { canCreateItems && isConnected && currentBrowser?.isReadOnlyFileSession == false }
    var canRenameSelectedItem: Bool {
        (canCreateFiles || canAddFiles) && request == nil && selected?.canRename == true && currentBrowser?.isReadOnlyFileSession == false
    }
    var canDuplicateSelectedFile: Bool {
        guard canCreateFiles, selected?.canDuplicate == true, let browser = currentBrowser, browser.isActiveCommandPane,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView)
        else { return false }
        return canPresent(in: window)
    }
    var canDuplicateSelectedFolder: Bool {
        guard canCreateItems, let selected, page?.canDuplicateFolder(selected) == true, let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView) else { return false }
        return canPresent(in: window)
    }
    var canReceivePaneCopy: Bool {
        canReceivePaneCopy(includingPersonalFiles: false)
    }
    private func canReceivePaneCopy(includingPersonalFiles: Bool) -> Bool {
        (includingPersonalFiles ? canAddFiles : canCreateFiles)
            && isConnected && request == nil && draftRequest == nil && currentBrowser?.isReadOnlyFileSession == false
    }
    private var selectedTrashableItems: [DropboxItem] {
        guard (canCreateItems || canAddFiles), let page, currentBrowser?.isActiveCommandPane == true else { return [] }
        return listing.selectedSourceIndices.compactMap { index -> DropboxItem? in
            guard page.items.indices.contains(index) else { return nil }
            let item = page.items[index]
            return !item.isFolder && item.canRename ? item : nil
        }
    }
    var canMoveSelectedFileToTrash: Bool { !selectedTrashableItems.isEmpty }
    var canMoveToDropboxPane: Bool {
        guard isConnected, canRenameSelectedItem, let selected, let page, let browser = currentBrowser,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView),
              canPresent(in: window) else { return false }
        return !moveDestinations(for: selected, in: page, from: browser, window: window).isEmpty
    }
    private func moveDestinations(for item: DropboxItem, in page: DropboxPage,
                                  from browser: BrowserViewController, window: NSWindow) -> [CopyDestination] {
        Self.copyDestinations(from: browser, in: window) {
            item.isFolder ? page.canMoveEmptyFolder(item, to: $0) : page.canMoveFile(item, to: $0)
        }
    }
    var canPasteLocalFile: Bool { canAddFiles && currentBrowser?.canPasteLocalCopies == true }
    var canReviewActivity: Bool {
        guard currentBrowser != nil, let page, !isLoading, publicationHistory != nil else { return false }
        return page.reconnectIdentity.access == .appFolder || page.canCreateFolders || page.canAddPersonalFiles || page.canSaveOriginalText
            || hasPublicationActivity || activityUnavailable
    }
    func canSaveDraft(_ origin: DropboxTextEditOrigin) -> Bool {
        canReviewActivity && failure == nil && page.map(origin.matchesDisplayedRevision) == true && request == nil && draftRequest == nil && isConnected
            && currentBrowser?.isReadOnlyFileSession == false
    }

    var draftSaveVisit: DraftSaveVisit? {
        currentBrowser.map { .init(location: $0.locationVisitID, stopRevision: draftStopRevision) }
    }

    func canReviewDraft(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        #if DEBUG
        if let browser = currentBrowser, browser.isControlledVerification, browser.viewIfLoaded?.window === window { return true }
        #endif
        return window.isKeyWindow
    }
    var canCheckAccountStorage: Bool { currentBrowser != nil && isConnected && page != nil && failure == nil && request == nil }
    var canCopyToOneDrivePane: Bool {
        guard canShowProperties, selected?.canCopyToOneDrive == true, let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return false }
        return !OneDriveTabController.copyDestinations(from: browser, in: window).isEmpty
    }
    var copyToNextcloudPaneTitle: String { selected?.isFolder == true ? "Copy Folder to Nextcloud Pane…" : "Copy to Nextcloud Pane…" }

    var canCopyToNextcloudPane: Bool {
        guard canShowProperties, request == nil, let selected, let page,
              selected.isFolder ? page.canDownloadFolder(selected) : selected.canCopyToNextcloud,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window)
        else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: selected.isFolder).isEmpty
    }

    var selectedTextForPaneComparison: ConnectedTextComparisonSelection? {
        guard canShowProperties, request == nil, let page, let selected, selected.canReadText,
              let suffix = EditorOpeningSupport.key(forFilename: selected.name), EditorOpeningSupport.extensions.contains(suffix),
              let browser = currentBrowser else { return nil }
        return .init(name: selected.name, provider: "Dropbox", folderName: page.folder.name,
            isCurrent: listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.canShowProperties == true && self?.page?.id == page.id && self?.selected?.id == selected.id
            }, read: { [session] in try await session.readText(selected, in: page) },
            validate: { [session] in try await session.validateTextSelection(selected, in: page) })
    }

    private var publicationHistory: DropboxPublicationHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let publicationHistoryForVerification { return publicationHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { DropboxPublicationHistory(stateDirectory: $0) }
    }

    init(session: DropboxSession, page: DropboxPage, savedShortcut: DropboxSavedConnection.SavedShortcut? = nil) {
        self.session = session
        root = page.folder
        reconnectIdentity = page.reconnectIdentity
        self.savedShortcut = savedShortcut
        prepared = page
        super.init(frame: .zero)
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.setAccessibilityLabel("Files in the current Dropbox folder")
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.onRename = { [weak self] in self?.renameSelectedItem() }
        table.onTrash = { [weak self] in self?.moveSelectedFileToTrash() }
        table.onPermanentDelete = { [weak self] in self?.moveSelectedFileToTrash() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.nameClickRenameEnabled = { [weak self] in
            guard let self, let browser = currentBrowser else { return false }
            return browser.settings.renamesSelectedNameOnClick && canRenameSelectedItem
        }
        table.onNameClickRename = { [weak self] in self?.renameSelectedItem() }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopy() }
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        listing.targetedFileDrop = (validate: { [weak self] info, index in self?.validateDrop(info, into: index) == true },
            accept: { [weak self] info, index in self?.acceptDrop(info, into: index) == true })
        table.onFocus = { [weak self] in
            if let browser = self?.browser { browser.workspace?.activate(browser) }
        }
        table.onShortcut = { [weak self] event in
            guard event.keyCode == 53, self?.isLoading == true else { return false }
            self?.stop()
            return true
        }
        table.contextMenuProvider = { [weak self] in self?.menu() }
        localFileDrag.install()
        listing.selectionDidChange = { [weak self] in
            guard let self else { return }
            checksumReport = nil
            sharingReport = nil
            versionCount = nil
            if !isLoading { actionStatus = nil }
            currentBrowser?.renderDropboxStatus()
        }
        pin(listing, inside: self)
    }

    required init?(coder: NSCoder) { nil }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing,
            browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, isConnected, let page, page.folder.nameSearch == nil, let selected,
                      selected.canDownload || selected.isFolder && canDownloadFolder
                else { return nil }
                return .init(page: page.id, item: selected.id, name: selected.name, isFolder: selected.isFolder)
            }, selectedItems: { [weak self] in
                guard let self, isConnected, let page, page.folder.nameSearch == nil else { return [] }
                let rows = table.selectedRowIndexes.compactMap { row -> DropboxItem? in
                    guard let source = listing.sourceIndex(for: row), page.items.indices.contains(source) else { return nil }
                    return page.items[source]
                }
                guard !rows.isEmpty else { return [] }
                if rows.count == 1 {
                    let only = rows[0]
                    guard only.canDownload || (only.isFolder && canDownloadFolder) else { return [] }
                    return [.init(page: page.id, item: only.id, name: only.name, isFolder: only.isFolder)]
                }
                guard rows.allSatisfy({ !$0.isFolder && $0.canDownload }) else { return [] }
                return rows.map { .init(page: page.id, item: $0.id, name: $0.name, isFolder: false) }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && draftRequest == nil && failure == nil
            }, hasConnectedDestination: { [weak self] in
                guard let self, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
                if canCopyToOneDrivePane || canCopyToNextcloudPane { return true }
                return table.numberOfSelectedRows > 1 && !OneDriveTabController.copyDestinations(from: browser, in: window).isEmpty
            }, submit: { [weak self] file, observed, publish in
                guard let self, let page, let selected, page.id == file.page, selected.id == file.item else { return false }
                read(message: "Copying to the local pane…", deliveringAfterStop: true,
                    { [session] current in
                        try await publish(current) { url, operations, roots, access, admit in
                            try await session.prepareDownload(selected, in: page, to: url, using: operations,
                                chosenCloudRoots: roots, retaining: access, observing: observed, confirming: admit)
                        }
                    }) { [weak self] result, _ in
                        if let status = CloudLocalFileDrag.status(result) { self?.actionStatus = status }
                    }
                return true
            }, submitFolder: { [weak self] folder, peer, drop in
                guard let self, page?.id == folder.page, selected?.id == folder.item else { return false }
                return publishFolderSelection(copyToPane: true, to: peer, dropping: drop)
            }, submitBatch: { [weak self] items, peer, drop in
                guard let self, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
                let chosen = items.compactMap { dragItem in page.items.first { $0.id == dragItem.item && !$0.isFolder && $0.canDownload } }
                guard chosen.count == items.count, !chosen.isEmpty else { return false }
                let initialRoots = browser.chosenCloudRoots
                read(message: "Copying \(chosen.count) files to the local pane…", deliveringAfterStop: true,
                    { [weak self, weak browser, weak window, session] current -> String? in
                        guard let self, let browser, let window else { return nil }
                        var copied = 0
                        for (idx, item) in chosen.enumerated() {
                            guard current() else { break }
                            uploadProgress = .init(completed: idx, total: chosen.count)
                            actionStatus = "Copying \(idx + 1) of \(chosen.count) to the local pane…"
                            browser.renderDropboxStatus()
                            let result = try await CloudDownloadPresentation.copyToPane(named: item.name, from: browser, in: window,
                                destinations: [peer], initialCloudRoots: initialRoots, current: current, dropping: idx == 0 ? drop : nil) {
                                    url, operations, roots, access in
                                    try await session.prepareDownload(item, in: page, to: url, using: operations,
                                        chosenCloudRoots: roots, retaining: access, observing: idx == 0 ? drop.observation : nil, confirming: current)
                                }
                            if result != nil { copied += 1 } else { break }
                        }
                        uploadProgress = nil
                        return copied == chosen.count ? "Copied \(copied) files to the local pane." : "Copied \(copied) of \(chosen.count) files."
                    }) { [weak self] message, _ in self?.actionStatus = message }
                return true
            })
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func attach(to browser: BrowserViewController, location: DropboxFolderLocation) {
        self.browser = browser
        table.behavior = browser.settings.behavior
        InterfaceMetrics.setRowHeight(table, base: 25)
        let prepared = prepared
        self.prepared = nil
        if let prepared, prepared.folder == location { apply(prepared) }
        else {
            page = nil
            listing.clear(whileLoading: isConnected ? .dropbox(location) : nil)
            if isConnected { load(location) }
            else { browser.renderDropboxStatus() }
        }
    }

    func leaveVisit() {
        checkedChildDrop = nil
        checkedRemoteDrop = nil
        localFileDrag.retire()
        request?.task.cancel()
        draftRequest?.task.cancel()
        activityRead?.task.cancel()
    }

    func disconnect() -> Task<Void, Never> {
        localFileDrag.retire()
        let pending = request?.task
        pending?.cancel()
        let pendingDraft = draftRequest?.task
        pendingDraft?.cancel()
        let activity = activityRead?.task
        activity?.cancel()
        let documents = Array(snapshots.values)
        snapshots.removeAll()
        let comparison = versions.takeComparison()
        let raster = rasters.takeWindow()
        isConnected = false
        prepared = nil
        page = nil
        failure = nil
        actionStatus = nil
        uploadProgress = nil
        storageStatus = nil
        hasPublicationActivity = false
        activityUnavailable = false
        activityPage = nil
        listing.clear()
        currentBrowser?.renderDropboxStatus()
        browser?.refreshCloudStorageLocations()
        return Task { [session] in
            await session.disconnect()
            await pending?.value
            _ = await pendingDraft?.result
            await activity?.value
            for document in documents { await document.closeAndDrain() }
            await comparison?.closeAndDrain()
            await raster?.closeAndDrain()
        }
    }

    @objc func refresh() {
        guard let browser = currentBrowser, case .dropbox(let folder) = browser.location, isConnected else { return }
        load(folder)
    }

    @objc func checkAccountStorage() {
        guard canCheckAccountStorage, let page, currentBrowser?.isActiveCommandPane == true else { return }
        read(message: "Checking Dropbox storage…", { [session] _ in try await session.checkAccountStorage(in: page) }) { [weak self] status, _ in
            guard let self, self.page?.id == page.id else { return }
            storageStatus = status
        }
    }

    @objc func switchAccount() {
        guard let browser = currentBrowser else { return }
        ApplicationDropbox.shared.switchAccount(from: self, in: browser)
    }

    @objc func activateSelection() {
        guard canOpenSelection, let page, let selected else { return }
        if page.folder.nameSearch != nil {
            read(selected: selected.id, message: "Checking the Dropbox folder…",
                { [session] current in try await session.openContainingFolder(selected, in: page, confirming: current) }) { [weak self] result, browser in
                    self?.prepared = result.page
                    self?.selectAfterNavigation = result.selectedID
                    browser.navigate(to: .dropbox(result.page.folder))
                }
        } else if selected.isFolder {
            read(selected: selected.id, { [session] _ in try await session.openFolder(selected, from: page) }) { [weak self] next, browser in
                self?.prepared = next
                browser.navigate(to: .dropbox(next.folder))
            }
        } else if selected.canPreviewImage {
            guard let browser = currentBrowser, let parent = browser.viewIfLoaded?.window,
                  CloudRasterPresentation.canPresent(in: parent, from: browser) else { return }
            read(selected: selected.id, message: "Preparing the Dropbox preview…",
                { [session] _ in try await session.readImage(selected, in: page) }) { [weak self, weak parent] snapshot, browser in
                    guard let parent else { return }
                    self?.rasters.present(snapshot, named: selected.name, provider: "Dropbox", in: parent, from: browser)
                }
        } else if canEditLocalCopy, currentBrowser?.settings.cloudTextOpenMode == .editable {
            editLocalCopy()
        } else {
            read(selected: selected.id, message: "Opening a checked Dropbox snapshot…",
                { [session] _ in try await session.readText(selected, in: page) }) { [weak self] text, browser in
                    self?.showSnapshot(text, named: selected.name, from: browser)
                }
        }
    }

    var canOpenFolderInNewTab: Bool {
        guard canShowProperties, isConnected, request == nil, let selected,
              page?.canOpenFolderInNewTab(selected) == true, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(from: browser, in: window)
    }

    var canOpenCurrentFolderInNewTab: Bool {
        guard isConnected, request == nil, draftRequest == nil, failure == nil, let page, page.canOpenCurrentFolderInNewTab,
              let browser = currentBrowser, browser.location == .dropbox(page.folder),
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(from: browser, in: window)
    }

    private func canPresentFolderTab(from browser: BrowserViewController, in window: NSWindow) -> Bool {
        currentBrowser === browser && browser.isActiveCommandPane && browser.canOpenBrowserTab
            && browser.viewIfLoaded?.window === window && window.attachedSheet == nil
            && (browser.isControlledVerification || window.isKeyWindow)
    }

    @objc func openSelectedFolderInNewTab() {
        guard canOpenFolderInNewTab, let selected else { return }
        openFolderInNewTab(selected)
    }

    @discardableResult func openCurrentFolderInNewTab() -> Bool {
        canOpenCurrentFolderInNewTab && openFolderInNewTab(nil)
    }

    @discardableResult private func openFolderInNewTab(_ selected: DropboxItem?) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let tab = browser.activeID, visit = browser.sessionID
        let folderIsCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return browser.activeID == tab && browser.sessionID == visit
                && self.page?.id == page.id && (selected == nil || self.selected?.id == selected?.id)
                && canPresentFolderTab(from: browser, in: window)
        }
        let remainsCurrent = selected == nil ? folderIsCurrent : listing.selectionIsCurrent(in: browser, matching: folderIsCurrent)
        read(selected: selected?.id, message: "Opening a new Dropbox tab…", { [weak browser, session] current in
            let branch = try await session.openFolderInNewTab(selected, in: page) { current() && remainsCurrent() }
            guard current(), remainsCurrent(), let browser,
                  ApplicationDropbox.shared.installFolderTab(branch, from: page, selected: selected, in: browser) else {
                await branch.session.disconnect()
                throw DropboxFailure.changed
            }
        }) { _, _ in }
        return true
    }

    @objc func findNames() {
        guard canFindNames, let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        read(message: "Finding names in Dropbox…", { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            let query: String?
            if let prompt = browser.operationNamePrompt { query = await prompt("Find by Name in Dropbox", "") }
            else {
                query = await NativeTextInputSheet(title: "Find by Name in Dropbox", confirmTitle: "Find",
                    message: "Search file and folder names inside “\(page.folder.name)”.",
                    initial: "", fieldLabel: "Name contains") { text in
                        DropboxSession.acceptsNameSearch(text) ? nil : "Enter a valid part of a file or folder name."
                    }.choose(in: window)
            }
            guard let query else { return nil as DropboxPage? }
            guard current(), browser.isActiveCommandPane, self.page?.id == page.id, canPresent(in: window)
            else { throw DropboxFailure.changed }
            return try await session.findNames(query, in: page)
        }) { [weak self] result, browser in
            guard let result else { return }
            self?.prepared = result
            browser.navigate(to: .dropbox(result.folder))
        }
    }

    @objc func downloadSelection() { publishSelection(copyToPane: false) }
    @objc func downloadFolderSelection() { publishFolderSelection(copyToPane: false) }

    @discardableResult private func publishFolderSelection(copyToPane: Bool, to peer: LocalPaneDestination? = nil,
                                                           dropping drop: ArchiveExtractionDestination? = nil) -> Bool {
        guard canDownloadFolder, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return false }
        guard !copyToPane || canCopyToLocalPane else { return false }
        let panes = copyToPane ? peer.map { [$0] } ?? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let roots = browser.chosenCloudRoots
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking the Dropbox folder…", deliveringAfterStop: true, requiresActiveSelectionPane: drop == nil,
            { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let download = try await session.inspectFolderDownload(selected, in: page)
                let stillSelected: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                }
                guard stillSelected(), canPresent(in: window) else { throw DropboxFailure.changed }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = folderDownloadDestinationForVerification
                #else
                verification = nil
                #endif
                return try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "Dropbox",
                    files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser,
                    in: window, initialCloudRoots: roots, current: stillSelected, copyingTo: panes, dropping: drop,
                    chooseForVerification: verification) {
                        destination, operations, roots, access, expected, ready in
                        actionStatus = "Downloading the checked Dropbox folder…"
                        if download.fileCount > 0 { uploadProgress = .init(completed: 0, total: download.fileCount) }
                        browser.renderDropboxStatus()
                        return try await session.prepareFolderDownload(download, in: page, to: destination, using: operations,
                            chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self, weak browser] count in
                                guard ready(), let self else { return }
                                uploadProgress = .init(completed: count, total: download.fileCount)
                                if count == download.fileCount { actionStatus = "Verifying the downloaded folder…" }
                                browser?.renderDropboxStatus()
                            }, confirming: ready)
                    }
            }) { [weak self] result, _ in
                guard let result else { return }
                self?.actionStatus = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied the folder to the local pane." : "Folder downloaded from Dropbox.")
            }
        return true
    }
    @objc func copyToLocalPane() {
        if selected?.isFolder == true { publishFolderSelection(copyToPane: true) }
        else { publishSelection(copyToPane: true) }
    }

    private enum EarlierCopyResult: Sendable {
        case empty
        case settled(DropboxPublicationOutcome, DropboxPage?)
    }

    @objc func copyEarlierVersion() {
        guard canCopyEarlierVersion, let selected, let page, let history = publicationHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking Dropbox version history…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> EarlierCopyResult? in
            let report = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && self.canPresent(in: window)
            }
            guard admit() else { throw DropboxFailure.changed }
            let rows = report.versions.filter(\.canCopyToNewFile).map {
                NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                    detail: $0.byteCount.map(FileSizeText.string) ?? "", value: $0.id)
            }
            guard !rows.isEmpty else { return .empty }
            let title = "Copy Earlier Dropbox Version"
            let sheet = NativeChoiceSheet(title: title, heading: selected.name, confirm: "Choose Version", rows: rows,
                note: report.isIncomplete ? "Some versions could not be shown." : nil)
            let chosen: UUID?
            #if DEBUG
            if browser.isControlledVerification, let chooser = versionCopyChoiceForVerification, let view = sheet.contentForVerification {
                chosen = chooser(report, view).flatMap { id in rows.first { $0.value == id }?.value }
            } else { chosen = await sheet.choose(in: window) }
            #else
            chosen = await sheet.choose(in: window)
            #endif
            guard let version = chosen else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard admit() else { throw DropboxFailure.changed }
            guard let name = await chooseEarlierCopyName(from: selected.name, title: title, browser: browser, in: window)
            else { return nil }
            guard admit() else { throw DropboxFailure.changed }
            uploadProgress = .init(completed: 0, total: 1)
            actionStatus = "Checking and copying the earlier version…"
            browser.renderDropboxStatus()
            let outcome = try await session.copyEarlierVersion(version, from: report, named: name, in: page,
                history: history, confirming: admit)
            let verified = outcome == .created || outcome == .createdWithLocalRecord
            return .settled(outcome, verified && admit() ? try? await session.list(page.folder) : nil)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .empty: actionStatus = "There are no eligible earlier revisions from 1 byte through 4 MiB in this history."
            case .settled(let outcome, let refreshed):
                showPublication(outcome, refreshed: refreshed, success: "Copied the earlier version in Dropbox.")
            }
        }
    }

    private func chooseEarlierCopyName(from source: String, title: String, browser: BrowserViewController,
                                       in window: NSWindow) async -> String? {
        let suggested = CloudVersionPresentation.suggestedDownloadName(for: source)
        let initial = DropboxSession.acceptsRename(suggested, from: source) ? suggested : "Earlier Version Copy"
        if let prompt = browser.operationNamePrompt { return await prompt(title, initial) }
        let sheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
            message: "Create a new file from the selected version in this Dropbox folder.", initial: initial, fieldLabel: "Copy name") {
                DropboxSession.acceptsRename($0, from: source) ? nil : "Enter a different, valid file name."
            }
        let name = await sheet.choose(in: window)
        if !Task.isCancelled, sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return name
    }

    private enum EarlierRestoreResult: Sendable {
        case empty
        case settled(DropboxVersionRestoreOutcome, DropboxPage?)
    }

    @objc func restoreEarlierVersion() {
        guard canRestoreEarlierVersion, let selected, let page, let history = publicationHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking Dropbox version history…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> EarlierRestoreResult? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let browser, let window else { throw DropboxFailure.changed }
                let admit: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                        && self.canPresent(in: window)
                }
                guard admit() else { throw DropboxFailure.changed }
                let rows = report.versions.filter { page.canRestoreEarlierVersion($0) }.map {
                    NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                        detail: $0.byteCount.map(FileSizeText.string) ?? "", value: $0.id)
                }
                guard !rows.isEmpty else { return .empty }
                let note = "Make the selected contents current as a new Dropbox revision. Dropbox checks the current revision before writing."
                    + (page.reconnectIdentity.access == .personalDropbox ? " Both versions must be UTF-8 text up to 64 KiB." : "")
                let sheet = NativeChoiceSheet(title: "Restore Earlier Dropbox Version", heading: selected.name,
                    confirm: "Restore Version", rows: rows,
                    note: report.isIncomplete ? note + " Some versions could not be shown." : note)
                let version: UUID?
                #if DEBUG
                if browser.isControlledVerification, let choose = versionRestoreChoiceForVerification, let view = sheet.contentForVerification {
                    version = choose(report, view)
                } else {
                    version = await sheet.choose(in: window)
                }
                #else
                version = await sheet.choose(in: window)
                #endif
                guard let version else { return nil }
                if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                guard admit() else { throw DropboxFailure.changed }
                actionStatus = "Checking and restoring the earlier Dropbox version…"
                browser.renderDropboxStatus()
                let outcome = try await session.restoreEarlierVersion(version, from: report, in: page,
                    history: history, confirming: admit)
                let refreshed: DropboxPage?
                if case .restored = outcome, admit() { refreshed = try? await session.list(page.folder) }
                else { refreshed = nil }
                return .settled(outcome, refreshed)
            }) { [weak self] result, _ in
                guard let self, let result else { return }
                switch result {
                case .empty:
                    actionStatus = page.reconnectIdentity.access == .personalDropbox
                        ? "There are no eligible earlier text versions up to 64 KiB in this history."
                        : "There are no eligible earlier versions up to 4 MiB in this history."
                case .settled(let outcome, let refreshed):
                    if let refreshed { apply(refreshed) }
                    switch outcome {
                    case .unchanged: actionStatus = "The selected version has the same contents as the current file."
                    case .restored(let retained):
                        hasPublicationActivity = hasPublicationActivity || retained
                        actionStatus = retained ? "Restored the earlier version. A local record remains in Dropbox Activity."
                            : "Restored the earlier contents as a new Dropbox revision."
                    case .conflict: actionStatus = "The Dropbox file changed. Refresh and choose a version again."
                    case .needsReview, .stoppedWithLocalRecord:
                        hasPublicationActivity = true
                        actionStatus = "Check Dropbox Activity before trying the restore again."
                    }
                }
            }
    }

    private enum DeletedEntryResult: Sendable {
        case status(String)
        case copied(DropboxPublicationOutcome, DropboxPage?)
    }

    private enum DeletedCopyDestination: Sendable, Equatable { case local, dropbox }

    private func chooseDeletedCopyDestination(for version: DropboxDeletedVersion, in window: NSWindow) async -> DeletedCopyDestination? {
        let sheet = NativeChoiceSheet(title: "Copy Earlier Dropbox Version", heading: version.name, confirm: "Continue…", rows: [
            NativeChoiceSheet<DeletedCopyDestination>.Row(title: "Download a Copy", detail: "Save to a local folder.", value: .local),
            .init(title: "Save a New Dropbox Copy", detail: "Create a separate file in this Dropbox folder.", value: .dropbox)
        ])
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let choose = deletedCopyDestinationForVerification,
           let content = sheet.contentForVerification {
            return choose(content).map { $0 ? .dropbox : .local }
        }
        #endif
        let result = await sheet.choose(in: window)
        if !Task.isCancelled, sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return result
    }

    @objc func showDeletedEntries() {
        guard canReviewDeletedEntries, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let roots = browser.chosenCloudRoots
        read(message: "Checking removed Dropbox entries…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> DeletedEntryResult? in
                let report = try await session.deletedEntries(in: page)
                guard let self, let browser, let window else { throw DropboxFailure.changed }
                let stillCurrent: @MainActor @Sendable () -> Bool = {
                    current() && self.page?.id == page.id && browser.isActiveCommandPane && browser.viewIfLoaded?.window === window
                }
                guard stillCurrent(), canPresent(in: window) else { throw DropboxFailure.changed }
                guard !report.items.isEmpty else {
                    return .status(report.isIncomplete ? "No removed entries in the checked part of this folder."
                        : "Dropbox reported no removed entries in this folder.")
                }
                let rows = report.items.map { NativeChoiceSheet<UUID>.Row(title: $0.name, detail: "", value: $0.id) }
                let note = (report.isIncomplete ? "Showing part of this folder’s history. " : "")
                    + "Choose an entry to check for a previous version."
                let sheet = NativeChoiceSheet(title: "Dropbox Deleted Entries", heading: page.folder.name,
                    confirm: "Check Earlier Version…", rows: rows, note: note)
                let chosen: UUID?
                #if DEBUG
                if browser.isControlledVerification, let chooser = deletedEntryChoiceForVerification,
                   let content = sheet.contentForVerification { chosen = chooser(report, content) }
                else { chosen = await sheet.choose(in: window) }
                #else
                chosen = await sheet.choose(in: window)
                #endif
                guard let chosen else { return nil }
                if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                guard stillCurrent(), canPresent(in: window) else { throw DropboxFailure.changed }
                let version = try await session.inspectDeletedEntry(chosen, from: report, in: page)
                guard stillCurrent(), canPresent(in: window) else { throw DropboxFailure.changed }
                let checked = "Earlier version available" + (version.byteCount.map { " · " + FileSizeText.string($0) } ?? "")
                guard !browser.isReadOnlyFileSession else { return .status(checked) }
                let admitting: @MainActor @Sendable () -> Bool = { stillCurrent() && !browser.isReadOnlyFileSession }
                let history = page.canCreateFiles && version.canCopyToNewFile ? publicationHistory : nil
                let canDownload = browser.recoverableFileOperations != nil
                guard canDownload || history != nil else { return .status(checked) }
                if let history {
                    let choice: DeletedCopyDestination? = canDownload
                        ? await chooseDeletedCopyDestination(for: version, in: window) : .dropbox
                    guard let choice else { return nil }
                    guard admitting(), canPresent(in: window) else { throw DropboxFailure.changed }
                    if choice == .dropbox {
                        guard let name = await chooseEarlierCopyName(from: version.name, title: "Save a New Dropbox Copy",
                            browser: browser, in: window) else { return nil }
                        let canSubmit: @MainActor @Sendable () -> Bool = { admitting() && self.canPresent(in: window) }
                        guard canSubmit() else { throw DropboxFailure.changed }
                        actionStatus = "Checking and copying the removed version…"
                        uploadProgress = .init(completed: 0, total: 1)
                        browser.renderDropboxStatus()
                        let outcome = try await session.copyDeletedVersion(version, named: name, in: page, history: history,
                            confirming: canSubmit)
                        let verified = outcome == .created || outcome == .createdWithLocalRecord
                        return .copied(outcome, verified && canSubmit() ? try? await session.list(page.folder) : nil)
                    }
                }
                let destinationForVerification: (() -> URL?)?
                #if DEBUG
                destinationForVerification = versionDownloadDestinationForVerification
                #else
                destinationForVerification = nil
                #endif
                actionStatus = checked
                browser.renderDropboxStatus()
                let result = try await CloudDownloadPresentation.chooseAndPublish(
                    named: CloudVersionPresentation.suggestedDownloadName(for: version.name), provider: "Dropbox", from: browser,
                    in: window, initialCloudRoots: roots, current: admitting, chooseForVerification: destinationForVerification) {
                        destination, operations, roots, access in
                        try await session.prepareDeletedVersionDownload(version, in: page, to: destination, using: operations,
                            chosenCloudRoots: roots, retaining: access, confirming: admitting)
                    }
                return result.map { .status(CloudVersionPresentation.downloadStatus(for: $0)) }
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .status(let message): actionStatus = message
            case .copied(let outcome, let refreshed):
                showPublication(outcome, refreshed: refreshed, success: "Copied the removed version in Dropbox.")
            }
        }
    }

    @objc func showVersions() {
        guard canBrowseVersions, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let roots = browser.chosenCloudRoots
        let revision = listing.selectionRevision
        versionCount = nil
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking Dropbox version history…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> CloudVersionPresentation.Result? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let browser, let window else { throw DropboxFailure.changed }
                let choiceIsCurrent: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && browser.viewIfLoaded?.window === window
                }
                guard choiceIsCurrent(), canPresent(in: window) else { throw DropboxFailure.changed }
                versionCount = .init(page: page.id, selection: revision, count: report.versions.count, isIncomplete: report.isIncomplete)
                browser.renderDropboxStatus()
                guard !report.versions.isEmpty else { return .empty(isIncomplete: report.isIncomplete) }
                let canDownload = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
                let staging = downloadStagingDirectory
                guard let choice = await chooseVersion(in: report, window: window, canDownload: canDownload,
                    canStage: staging != nil, current: choiceIsCurrent) else { return nil }
                guard choiceIsCurrent(), canPresent(in: window),
                      let version = report.versions.first(where: { $0.id == choice.id })
                else { throw DropboxFailure.changed }
                switch choice.action {
                case .open:
                    guard snapshots.count < 8 else { return nil }
                    return .snapshot(version.timestamp, try await session.readTextVersion(version.id, from: report, in: page))
                case .compare:
                    return .comparison(version.timestamp, try await session.compareTextVersion(version.id, from: report, in: page))
                case .download:
                    guard canDownload, !browser.isReadOnlyFileSession, version.canDownload,
                          !version.requiresDownloadStaging || staging != nil else { throw DropboxFailure.changed }
                    let downloadIsCurrent: @MainActor @Sendable () -> Bool = {
                        choiceIsCurrent() && !browser.isReadOnlyFileSession
                    }
                    let destinationForVerification: (() -> URL?)?
                    #if DEBUG
                    destinationForVerification = versionDownloadDestinationForVerification
                    #else
                    destinationForVerification = nil
                    #endif
                    actionStatus = "Downloading the earlier version…"
                    browser.renderDropboxStatus()
                    let progress = downloadProgress("Downloading the earlier Dropbox version", confirming: downloadIsCurrent)
                    let result = try await CloudDownloadPresentation.chooseAndPublish(
                        named: CloudVersionPresentation.suggestedDownloadName(for: selected.name), provider: "Dropbox",
                        from: browser, in: window, initialCloudRoots: roots, current: downloadIsCurrent,
                        chooseForVerification: destinationForVerification) { destination, operations, roots, access in
                            try await session.prepareVersionDownload(version.id, from: report, in: page, to: destination,
                                using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                                receivedBytes: progress, confirming: downloadIsCurrent)
                        }
                    return result.map(CloudVersionPresentation.Result.download)
                }
            }) { [weak self, weak window] result, browser in
                guard let self, let result else { return }
                if case .download(let settled) = result {
                    actionStatus = CloudVersionPresentation.downloadStatus(for: settled)
                    return
                }
                guard !Task.isCancelled, selectionIsCurrent(), let window, canPresent(in: window) else { return }
                switch result {
                case .empty(let incomplete):
                    actionStatus = incomplete ? "Dropbox returned no earlier versions that Traverse could show."
                        : "Dropbox returned no earlier versions."
                case .snapshot(let date, let text):
                    showSnapshot(text, named: selected.name, from: browser, savedAt: date)
                    actionStatus = "Opened a read-only Dropbox version."
                case .comparison(let date, let pair):
                    let opened = versions.showComparison(pair, provider: "Dropbox", file: selected.name,
                        savedAt: date, in: window, from: browser)
                    actionStatus = opened ? "Opened the saved and current Dropbox versions." : "The comparison is busy."
                case .download: break
                }
            }
    }

    private func chooseVersion(in history: DropboxRevisionHistory, window: NSWindow, canDownload: Bool, canStage: Bool,
                               current: @escaping @MainActor () -> Bool) async -> CloudVersionPresentation.Choice? {
        let rows = history.versions.map {
            CloudVersionPresentation.Row(id: $0.id, timestamp: $0.timestamp, byteCount: $0.byteCount, canOpen: $0.canReadText,
                canDownload: $0.canDownload && (!$0.requiresDownloadStaging || canStage))
        }
        var verification: ((NSView) -> CloudVersionPresentation.Choice?)?
        #if DEBUG
        if currentBrowser?.isControlledVerification == true {
            verification = { [weak self] view in
                self?.versionChoiceForVerification?(history, view)
            }
        }
        #endif
        return await versions.choose(provider: "Dropbox", file: history.fileName, versions: rows,
            isIncomplete: history.isIncomplete, canCompare: history.canCompare, canOpenMore: snapshots.count < 8,
            canDownload: canDownload, in: window, whileCurrent: current, verification: verification)
    }

    private func publishSelection(copyToPane: Bool) {
        guard canDownload, let browser = currentBrowser, let page, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification, !copyToPane || canCopyToLocalPane,
              browser.recoverableFileOperations != nil else { return }
        let initialCloudRoots = browser.chosenCloudRoots
        if let group = downloadGroup {
            let paneChoices = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
            let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.page?.id == page.id && self?.downloadGroup?.ids == group.ids
            }
            read(message: "Downloading selected Dropbox files…", deliveringAfterStop: true,
                { [weak self, weak browser, weak window, session] current in
                    guard let browser, let window else { return nil as RemoteDownloadBatchPresentation? }
                    return try await CloudDownloadPresentation.publishGroup(group, provider: "Dropbox", from: browser,
                        in: window, paneChoices: paneChoices, initialCloudRoots: initialCloudRoots,
                        current: { current() && selectionIsCurrent() },
                        progress: { [weak self] progress in
                            self?.uploadProgress = progress
                            browser.renderDropboxStatus()
                        }) { item, destination, engine, roots, access, observed, admit in
                            try await session.prepareDownload(item, in: page, to: destination, using: engine,
                                chosenCloudRoots: roots, retaining: access, observing: observed, confirming: admit)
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
        let message = copyToPane ? "Copying to the local pane…" : "Downloading from Dropbox…"
        read(selected: selected.id, message: message,
            { [weak self, weak browser, weak window, session] current in
                guard let self, let browser, let window else { return nil as RecoverableOperationResult? }
                let staging = downloadStagingDirectory
                let progress = downloadProgress("Downloading from Dropbox", confirming: current)
                let prepare: CloudDownloadPresentation.Prepare = { destination, operations, roots, access in
                    try await session.prepareDownload(selected, in: page, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging, receivedBytes: progress,
                        confirming: current)
                }
                if copyToPane {
                    return try await CloudDownloadPresentation.copyToPane(named: selected.name, from: browser,
                        in: window, destinations: destinations, initialCloudRoots: initialCloudRoots,
                        current: current, preparing: prepare)
                }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = browser.isControlledVerification ? downloadDestinationForVerification : nil
                #else
                verification = nil
                #endif
                return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: "Dropbox",
                    from: browser, in: window, initialCloudRoots: initialCloudRoots, current: current,
                    chooseForVerification: verification, preparing: prepare)
            }) { [weak self] result, _ in
                if let result {
                    self?.actionStatus = CloudDownloadPresentation.status(for: result, completed:
                        copyToPane ? "Copied to the local pane." : "Downloaded from Dropbox.")
                }
            }
    }

    private func downloadProgress(_ message: String, confirming current: @escaping @MainActor @Sendable () -> Bool)
        -> @Sendable (Int, Int) async -> Void {
        { @MainActor [weak self] received, total in
            guard let self, current() else { return }
            uploadProgress = .init(completed: received, total: total)
            actionStatus = "\(message) · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
            currentBrowser?.renderDropboxStatus()
        }
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let browser = currentBrowser, let page, let selected,
              let window = browser.viewIfLoaded?.window else { return }
        read(selected: selected.id, message: "Reading the selected Dropbox file…", { [weak self, weak browser, weak window, session] current in
            let draft = try await session.readTextForLocalDraft(selected, in: page)
            guard current(), let self, let browser, let window, browser.viewIfLoaded?.window === window else {
                throw DropboxFailure.changed
            }
            let origin = DropboxDraftOrigin(tab: self, folder: page.folder, original: selected, origin: draft.origin)
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: selected.name,
                from: browser, in: window, dropboxOrigin: origin,
                copyMessage: "Save a local draft of this Dropbox file to edit in Traverse.", whileCurrent: current)
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    func draftOriginalReader(_ original: DropboxItem, in folder: DropboxFolderLocation)
        -> (@MainActor () async throws -> TextDocumentValue)? {
        guard request == nil, draftRequest == nil, isConnected, failure == nil, let browser = currentBrowser,
              let page, page.folder == folder, let item = page.items.first(where: { $0.matchesOriginalForComparison(original) })
        else { return nil }
        let visit = browser.locationVisitID
        return { [weak self, weak browser, session] in
            @MainActor func ownsPage() -> Bool {
                guard let self, let browser else { return false }
                return self.currentBrowser === browser && self.isConnected && self.page?.id == page.id && browser.locationVisitID == visit
            }
            guard let self, let browser, ownsPage(), request == nil, draftRequest == nil else { throw DropboxFailure.changed }
            let reading = CloudDraftRead { try await session.readTextForDraftComparison(item, in: page) }
            request = (reading.id, reading.drain)
            let message = "Checking the Dropbox original…"
            actionStatus = message
            browser.renderDropboxStatus()
            defer {
                if request?.id == reading.id {
                    request = nil
                    if actionStatus == message { actionStatus = nil }
                    currentBrowser?.renderDropboxStatus()
                }
            }
            let text = try await reading.result()
            guard ownsPage(), request?.id == reading.id, !reading.drain.isCancelled else { throw DropboxFailure.changed }
            return text
        }
    }

    func saveDraft(_ contents: TextDocumentValue, to origin: DropboxTextEditOrigin, from editor: NSWindow,
                   whileCurrent editorIsCurrent: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxTextUpdateOutcome {
        guard canSaveDraft(origin), let browser = currentBrowser, let page, let history = publicationHistory,
              editorIsCurrent(), canReviewDraft(in: editor) else { throw DropboxFailure.changed }
        let visit = browser.locationVisitID
        let id = UUID()
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == page.id && request == nil
                && draftRequest?.id == id
        }
        let worker = Task { [session, weak self, weak editor] in
            let outcome = try await session.saveTextChanges(contents, to: origin, in: page, history: history) {
                guard let self, let editor else { return false }
                return ownsVisit() && editorIsCurrent() && !Task.isCancelled && self.canReviewDraft(in: editor)
            }
            let refreshed: DropboxPage?
            if case .saved = outcome, ownsVisit(), !Task.isCancelled { refreshed = try? await session.list(page.folder) }
            else { refreshed = nil }
            return DraftResponse(outcome: outcome, refreshed: refreshed)
        }
        draftRequest = (id, worker)
        actionStatus = "Saving changes to Dropbox…"
        browser.renderDropboxStatus()
        defer {
            if draftRequest?.id == id { draftRequest = nil }
            if actionStatus == "Saving changes to Dropbox…" { actionStatus = nil }
            if self.page?.id != activityPage, activityRead?.task.isCancelled != false { checkLocalActivity() }
            currentBrowser?.renderDropboxStatus()
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        if ownsVisit() {
            switch result.outcome {
            case .saved(_, let retained):
                hasPublicationActivity = hasPublicationActivity || retained
                if let refreshed = result.refreshed { apply(refreshed) }
            case .needsReview, .stoppedWithLocalRecord: hasPublicationActivity = true
            case .conflict, .unchanged: break
            }
        }
        return result.outcome
    }

    private func showSnapshot(_ text: TextDocumentValue, named name: String, from browser: BrowserViewController, savedAt: Date? = nil) {
        let date = savedAt?.formatted(date: .abbreviated, time: .shortened)
        let switchToEdit: (() -> Void)? = (savedAt == nil && canEditLocalCopy) ? { [weak self] in self?.editLocalCopy() } : nil
        let document = NativeTextSnapshotController(contents: text, filename: name,
            title: date == nil ? nil : name + " — Saved Version",
            location: .remoteSnapshot(server: "Dropbox", path: name, captured: .now),
            status: ["Read-only snapshot · Dropbox", date].compactMap { $0 }.joined(separator: " · "), settings: browser.settings,
            onSwitchToEditMode: switchToEdit)
        snapshots[document.id] = document
        document.didClose = { [weak self] id in
            self?.snapshots.removeValue(forKey: id)
            self?.currentBrowser?.validateNavigationButtons()
        }
        document.show(visible: !browser.isControlledVerification)
    }

    @objc func createFolder() { create(.folder) }
    @objc func createTextFile() { create(.textFile) }

    private func create(_ kind: DropboxNewItemKind) {
        guard (kind == .folder ? canCreateFolder : canAddFiles), let page, let browser = currentBrowser,
              let history = publicationHistory, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let noun = kind == .folder ? "folder" : "file"
        read(message: "Creating a \(noun) in Dropbox…", deliveringAfterStop: page.reconnectIdentity.access == .personalDropbox,
            { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            let title = kind == .folder ? "New Dropbox Folder" : "New Dropbox File"
            let initial = kind == .folder ? "Untitled Folder" : FilenamePrompt.newFileDefaultName
            let folder = if page.folder.isRoot {
                page.reconnectIdentity.access == .personalDropbox ? "the top level of Dropbox" : "the Dropbox App Folder"
            }
                else { "“\(page.folder.name)”" }
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = "Create an empty \(noun) in \(folder)." + (kind == .folder ? "" : " " + FilenamePrompt.newFileInstructions)
                name = await NativeTextInputSheet(title: title, confirmTitle: kind == .folder ? "Create Folder" : "Create File",
                    message: message, initial: initial,
                    fieldLabel: kind == .folder ? "Folder name" : "File name") { entry in
                        guard !DropboxSession.acceptsNewName(entry, kind: kind) else { return nil }
                        return "Enter a valid Dropbox \(noun) name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (DropboxPublicationOutcome, DropboxPage?)? }
            guard current(), browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
                  self.canPresent(in: window) else { throw DropboxFailure.changed }
            let outcome = try await session.createNewItem(kind, named: name, in: page, history: history) {
                current() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && self.canPresent(in: window) && self.page?.id == page.id
            }
            let refreshed: DropboxPage?
            if (outcome == .created || outcome == .createdWithLocalRecord), current() {
                refreshed = try? await session.list(page.folder)
            } else { refreshed = nil }
            return (outcome, refreshed)
        }) { [weak self] result, _ in
            if let result { self?.showPublication(result.0, refreshed: result.1, success: "Created in Dropbox.") }
        }
    }

    @objc func uploadLocalFile() { requestUpload() }

    @objc func uploadLocalFolder() { prepareLocalFolderUpload() }

    @discardableResult private func prepareLocalFolderUpload(_ offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard canUploadLocalFolder, let browser = currentBrowser, let page, let history = publicationHistory,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return false }
        let initialRoots = browser.chosenCloudRoots
        read(message: offer == nil ? "Choosing a local folder to upload…" : "Checking the dropped folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (DropboxFolderUploadReport, DropboxPage?, String)? in
                guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
                let selected = if let offer { offer.urls.first } else { await chooseLocalFolder(in: window) }
                guard let folder = selected else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && browser.isActiveCommandPane
                        && self.canPresent(in: window) && !browser.isReadOnlyFileSession && offer?.isCurrent != false
                        && !KnownCloudLocation.contains(folder, including: initialRoots + browser.chosenCloudRoots)
                }
                guard admit() else { throw DropboxFailure.localUploadUnavailable }
                let lease = try await FolderAccessLease.acquireWithoutMaterializing(folder)
                guard admit() else { throw DropboxFailure.changed }
                let source = try await DropboxUploadFolder.observe(lease.url, excluding: initialRoots + browser.chosenCloudRoots,
                    retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
                guard admit() else { throw DropboxFailure.changed }
                guard let name = await CloudUploadPresentation.reviewFolder(source.name, names: source.fileNames, bytes: source.byteCount,
                    title: "Upload Folder to Dropbox", destination: "the Dropbox App Folder", in: browser, window: window,
                    acceptsName: { DropboxSession.acceptsNewName($0, kind: .folder) }) else { return nil }
                guard admit() else { throw DropboxFailure.changed }
                actionStatus = "Creating the new Dropbox folder…"
                browser.renderDropboxStatus()
                let result = try await session.uploadLocalFolder(source, named: name, excluding: initialRoots + browser.chosenCloudRoots,
                    in: page, history: history, confirming: admit, reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        self.uploadProgress = .init(completed: completed, total: total)
                        self.actionStatus = "Uploading \(completed + 1) of \(total) files to Dropbox…"
                        browser.renderDropboxStatus()
                    })
                let created = result.folder == .created || result.folder == .createdWithLocalRecord
                let updated = created && admit() ? try? await session.list(page.folder) : nil
                return (result, updated, name)
            }) { [weak self] reply, _ in
                guard let (result, refreshed, name) = reply else { return }
                self?.showFolderPublication(result, refreshed: refreshed, success: "Uploaded “\(name)” to Dropbox.",
                    emptySuccess: "Created “\(name)” in Dropbox.")
            }
        return true
    }

    private func showFolderPublication(_ report: DropboxFolderUploadReport, refreshed: DropboxPage?,
                                       success: String, emptySuccess: String, copying: Bool = false) {
        guard let files = report.files, files.total > 0 else {
            showPublication(report.folder, refreshed: refreshed, success: emptySuccess)
            return
        }
        if let refreshed { apply(refreshed) }
        let feedback = CloudUploadPresentation.message(for: files, reviewName: "Dropbox Activity", copying: copying)
        hasPublicationActivity = hasPublicationActivity || feedback.review
        actionStatus = files.stop == nil ? success : "Folder created. " + feedback.message
    }

    private func chooseLocalFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadFolderForVerification }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
            message: "Choose an empty folder or one with up to eight local files of at most 4 MiB each.")
    }

    @objc func duplicateSelectedFolder() {
        guard canDuplicateSelectedFolder, let selected, let page, let history = publicationHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let selectedRowIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking the Dropbox folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (DropboxFolderUploadReport, DropboxPage?, String)? in
                guard let self, let browser, let window else { throw DropboxFailure.changed }
                let admit: @MainActor @Sendable () -> Bool = {
                    current() && selectedRowIsCurrent() && self.canPresent(in: window) && !browser.isReadOnlyFileSession
                }
                guard admit() else { throw DropboxFailure.changed }
                let source = try await session.prepareFolderDuplicate(selected, in: page)
                guard admit() else { throw DropboxFailure.changed }
                let suggested = source.name + " Copy"
                let initial = DropboxSession.acceptsNewName(suggested, kind: .folder) ? suggested : "Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
                    title: "Duplicate Folder in Dropbox", destination: "the Dropbox App Folder", in: browser, window: window,
                    copying: true, acceptsName: { DropboxSession.acceptsNewName($0, kind: .folder) }) else { return nil }
                guard admit() else { throw DropboxFailure.changed }
                actionStatus = "Copying the selected Dropbox folder…"
                browser.renderDropboxStatus()
                let report = try await session.duplicateFolder(source, named: name, in: page, history: history,
                    confirming: admit, reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        self.uploadProgress = .init(completed: completed, total: total)
                        self.actionStatus = "Copying \(completed + 1) of \(total) files in Dropbox…"
                        browser.renderDropboxStatus()
                    })
                let created = report.folder == .created || report.folder == .createdWithLocalRecord
                let refreshed = created && admit() ? try? await session.list(page.folder) : nil
                return (report, refreshed, name)
            }) { [weak self] value, _ in
                guard let (report, refreshed, name) = value else { return }
                let success = "Duplicated “\(name)” in Dropbox."
                self?.showFolderPublication(report, refreshed: refreshed, success: success, emptySuccess: success, copying: true)
            }
    }

    @objc func duplicateSelectedFile() {
        guard canDuplicateSelectedFile, let selected, let page, let history = publicationHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let original = selected.name as NSString, ext = original.pathExtension
        let suggested = original.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = DropboxSession.acceptsRename(suggested, from: selected.name) ? suggested : "File Copy"
        read(selected: selected.id, message: "Preparing a Dropbox copy…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
            let title = "Duplicate in Dropbox"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Create a new copy of “\(selected.name)” in this folder.", initial: initial, fieldLabel: "File name") {
                        DropboxSession.acceptsRename($0, from: selected.name) ? nil : "Enter a different, valid file name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (DropboxPublicationOutcome, DropboxPage?)? }
            guard current(), canPresent(in: window), self.page?.id == page.id else { throw DropboxFailure.changed }
            actionStatus = "Copying the selected Dropbox revision…"
            browser.renderDropboxStatus()
            let outcome = try await session.duplicateFile(selected, named: name, in: page, history: history) {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let verified = outcome == .created || outcome == .createdWithLocalRecord
            return (outcome, verified && current() ? try? await session.list(page.folder) : nil)
        }) { [weak self] result, _ in
            if let result { self?.showPublication(result.0, refreshed: result.1, success: "Duplicated in Dropbox.") }
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    @objc func renameSelectedItem() {
        guard canRenameSelectedItem, let selected, let page, let browser = currentBrowser,
              browser.isActiveCommandPane, let history = publicationHistory, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return }
        if browser.operationNamePrompt == nil, table.selectedRow >= 0 {
            let started = inlineRename.begin(in: table, row: table.selectedRow, currentName: selected.name, isFolder: selected.isFolder) { [weak self] name in
                guard let self else { return }
                guard DropboxSession.acceptsRename(name, from: selected.name) else {
                    self.actionStatus = "Enter a valid new name that differs by more than capitalization."
                    self.currentBrowser?.renderDropboxStatus()
                    return
                }
                self.submitRename(selected, to: name, in: page, history: history, window: window)
            }
            if started { return }
        }
        read(selected: selected.id, message: "Renaming in Dropbox…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt("Rename in Dropbox", selected.name) }
            else {
                let parent = page.folder.isRoot ? "the Dropbox App Folder" : "“\(page.folder.name)” in Dropbox"
                let description = selected.isFolder ? "the folder and everything inside it" : "the original file"
                name = await NativeTextInputSheet(title: "Rename in Dropbox", confirmTitle: "Rename",
                    message: "Rename \(description) in \(parent).", initial: selected.name,
                    fieldLabel: selected.isFolder ? "Folder name" : "File name") { name in
                        guard !DropboxSession.acceptsRename(name, from: selected.name) else { return nil }
                        return "Enter a valid new name that differs by more than capitalization."
                    }.choose(in: window)
            }
            guard let name, !name.utf8.elementsEqual(selected.name.utf8) else {
                return nil as (DropboxPublicationOutcome, DropboxPage?, String)?
            }
            guard current(), self.canPresent(in: window), self.page?.id == page.id else { throw DropboxFailure.changed }
            let confirm: @MainActor @Sendable () -> Bool = {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let outcome = if selected.isFolder {
                try await session.renameFolder(selected, named: name, in: page, history: history, confirming: confirm)
            } else {
                try await session.renameFile(selected, named: name, in: page, history: history, confirming: confirm)
            }
            let refreshed: DropboxPage?
            if (outcome == .created || outcome == .createdWithLocalRecord), current() {
                refreshed = try? await session.list(page.folder)
            } else { refreshed = nil }
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed, name) = result else { return }
            showPublication(outcome, refreshed: refreshed, success: "Renamed in Dropbox.")
            if let refreshed, let index = refreshed.items.firstIndex(where: {
                $0.name.utf8.elementsEqual(name.utf8) && $0.matchesRenamedItem(from: selected)
            }) {
                listing.selectSourceIndex(index)
            }
        }
    }

    private func submitRename(_ selected: DropboxItem, to name: String, in page: DropboxPage,
                              history: DropboxPublicationHistory, window: NSWindow) {
        read(selected: selected.id, message: "Renaming in Dropbox…", deliveringAfterStop: true,
             { [weak self, weak window, session] current in
            guard let self, let window, current(), self.canPresent(in: window), self.page?.id == page.id else { throw DropboxFailure.changed }
            let confirm: @MainActor @Sendable () -> Bool = {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let outcome = if selected.isFolder {
                try await session.renameFolder(selected, named: name, in: page, history: history, confirming: confirm)
            } else {
                try await session.renameFile(selected, named: name, in: page, history: history, confirming: confirm)
            }
            let refreshed: DropboxPage?
            if (outcome == .created || outcome == .createdWithLocalRecord), current() {
                refreshed = try? await session.list(page.folder)
            } else { refreshed = nil }
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let self else { return }
            let (outcome, refreshed, name) = result
            showPublication(outcome, refreshed: refreshed, success: "Renamed in Dropbox.")
            if let refreshed, let index = refreshed.items.firstIndex(where: {
                $0.name.utf8.elementsEqual(name.utf8) && $0.matchesRenamedItem(from: selected)
            }) {
                listing.selectSourceIndex(index)
            }
        }
    }

    @objc func moveToDropboxPane() {
        guard canMoveToDropboxPane, let selected, let page, let browser = currentBrowser, let history = publicationHistory,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = moveDestinations(for: selected, in: page, from: browser, window: window)
        let type = selected.isFolder ? "Folder" : "File"
        let selectedNow = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Preparing the Dropbox move…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (DropboxPublicationOutcome, DropboxPage?, CopyDestination)? in
                guard let self, let browser, let window, current(), selectedNow(), canPresent(in: window) else { return nil }
                guard let destination = await CopyDestination.choose(destinations, title: "Move to Dropbox Pane", in: window) else { return nil }
                let mayMove: @MainActor @Sendable () -> Bool = {
                    current() && selectedNow() && browser.isActiveCommandPane && self.canPresent(in: window) && !browser.isReadOnlyFileSession
                        && Self.copyReceiver(destination, from: browser, in: window) != nil
                }
                guard mayMove() else { throw DropboxFailure.changed }
                let review = NSAlert()
                review.messageText = "Move \(type) to Dropbox Pane?"
                let checks = selected.isFolder
                    ? "Traverse checks that the folders are unshared and the selected folder is empty before submitting the move."
                    : "Traverse checks that both folders and the selected file are unshared."
                review.informativeText = "Move “\(selected.name)” to \(destination.title) under the same name. \(checks) Dropbox manages access."
                review.addButton(withTitle: "Move \(type)")
                review.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                let answer = await withTaskCancellationHandler {
                    await review.beginSheetModal(for: window)
                } onCancel: {
                    Task { @MainActor in
                        if window.attachedSheet === review.window { window.endSheet(review.window, returnCode: .cancel) }
                    }
                }
                guard answer == .alertFirstButtonReturn else { return nil }
                guard mayMove(), let receiving = Self.copyReceiver(destination, from: browser, in: window) else { throw DropboxFailure.changed }
                actionStatus = "Moving the selected Dropbox \(type.lowercased())…"
                browser.renderDropboxStatus()
                let outcome = if selected.isFolder {
                    try await session.moveEmptyFolder(selected, in: page, to: destination.page, using: receiving.session,
                        history: history, confirming: mayMove)
                } else {
                    try await session.moveFile(selected, in: page, to: destination.page, using: receiving.session,
                        history: history, confirming: mayMove)
                }
                let created = outcome == .created || outcome == .createdWithLocalRecord
                let refreshed = created && current() ? try? await session.list(page.folder) : nil
                return (outcome, refreshed, destination)
            }) { [weak self, weak window] result, browser in
                guard let self, let (outcome, refreshed, destination) = result else { return }
                if let window, let receiving = Self.copyReceiver(destination, from: browser, in: window) {
                    if outcome == .created || outcome == .createdWithLocalRecord { receiving.refresh() }
                    else if outcome == .needsReview || outcome == .refusedWithLocalRecord { receiving.checkLocalActivity() }
                }
                showPublication(outcome, refreshed: refreshed, success: "Moved “\(selected.name)” to the other Dropbox folder.")
            }
    }

    var canReceiveExternalStagedFile: Bool { canAddFiles }

    func uploadStagedExternalFiles(_ urls: [URL], into child: DropboxItem? = nil, fromStagedTransfer: Bool = false) -> Bool {
        guard canAddFiles, !urls.isEmpty else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        return requestUpload(offer: offer, into: child, fromStagedTransfer: fromStagedTransfer)
    }

    func canStageDraggedCopy(_ source: CloudLocalFileDrag.Selection) -> Bool {
        guard let page, source.items.allSatisfy({ $0.page == page.id }) else { return false }
        return source.items.allSatisfy { item in
            guard let id = item.item, let row = page.items.first(where: { $0.id == id }) else { return false }
            return !row.isFolder && row.canDownload
        }
    }

    func stageDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: PCloudAPITabController) -> Bool {
        guard canStageDraggedCopy(source), let page else { return false }
        let items = source.items.compactMap { item in item.item.flatMap { id in page.items.first(where: { $0.id == id }) } }
        guard !items.isEmpty else { return false }
        let jobID = UUID()
        read(selected: items.first?.id, message: "Staging \(items.count) Dropbox file(s) for pCloud…", { [session] _ in
            var staged: [URL] = []
            for item in items {
                let data = try await session.readPreviewBytes(item, in: page)
                let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                    try handle.write(contentsOf: data)
                }
                staged.append(url)
            }
            return staged
        }) { [weak receiver] urls, _ in
            guard let receiver, receiver.uploadStagedExternalFiles(urls, fromStagedTransfer: true) else {
                Task { await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID) }
                return
            }
        }
        return true
    }

    @objc func quickLookSelection() {
        guard let selected, !selected.isFolder, selected.canDownload, let page, let browser = currentBrowser else {
            if selected?.isFolder == false { activateSelection() }
            return
        }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "dropbox:\(root.connectionID.uuidString):\(selected.id.uuidString):\(selected.modifiedAt?.timeIntervalSince1970 ?? 0)"
        read(selected: selected.id, message: "Preparing Quick Look for “\(selected.name)”…", { [session] _ in
            try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: selected.name) {
                try await session.readPreviewBytes(selected, in: page)
            }
        }) { [weak browser] url, _ in
            guard let browser else { return }
            browser.quickLook.previewStagedURL(url)
        }
    }

    var transferProviderID: String { "dropbox:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "Dropbox" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        actionStatus = nil
        currentBrowser?.renderDropboxStatus()
    }

    func canExportSelectedItems() -> RemoteTransferDescriptor? {
        guard let page else { return nil }
        let items = listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0] : nil }
            .filter { !$0.isFolder && $0.canDownload }
        guard !items.isEmpty else { return nil }
        return RemoteTransferDescriptor(providerName: transferProviderName, itemCount: items.count, includesFolders: false)
    }

    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL] {
        guard let page else { return [] }
        let items = listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0] : nil }
            .filter { !$0.isFolder && $0.canDownload }
        var staged: [URL] = []
        for item in items {
            progress("Staging “\(item.name)” from Dropbox…")
            let data = try await session.readPreviewBytes(item, in: page)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        guard fileCount > 0, !includesFolders, canAddFiles else { return false }
        if page?.canAddPersonalFiles == true, fileCount > 1 { return false }
        if let intoFolderRow {
            guard fileCount == 1, listing.loadedNameQuery.isEmpty, let page,
                  page.items.indices.contains(intoFolderRow),
                  page.canUploadIntoFolder(page.items[intoFolderRow]) else { return false }
        }
        return true
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        let child: DropboxItem?
        if let intoFolderRow, let page, page.items.indices.contains(intoFolderRow),
           page.canUploadIntoFolder(page.items[intoFolderRow]) {
            child = page.items[intoFolderRow]
        } else {
            child = nil
        }
        guard uploadStagedExternalFiles(urls, into: child, fromStagedTransfer: true) else { return false }
        let activeTask = request?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    @objc func moveSelectedFileToTrash() {
        let items = selectedTrashableItems
        guard !items.isEmpty, let page, let browser = currentBrowser, let history = publicationHistory,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window) else { return }
        let destination = "Dropbox Deleted Files"
        if items.count > 1 {
            let label = "\(items.count) selected files"
            read(selected: nil, message: "Moving \(items.count) files to \(destination)…", deliveringAfterStop: true,
                 { [weak self, weak browser, weak window, session] current in
                guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
                guard await CloudTrashPresentation.confirm(file: label, destination: destination, from: browser, in: window)
                else { return nil as (Int, Int, DropboxPage?)? }
                guard current(), canPresent(in: window), self.page?.id == page.id else { throw DropboxFailure.changed }
                var moved = 0, failed = 0
                for item in items {
                    guard current() else { break }
                    actionStatus = "Moving “\(item.name)” to \(destination) (\(moved + 1) of \(items.count))…"
                    browser.renderDropboxStatus()
                    do {
                        let outcome = try await session.moveFileToDeletedFiles(item, in: page, history: history) {
                            current() && self.canPresent(in: window)
                        }
                        if case .moved = outcome { moved += 1 } else { failed += 1 }
                    } catch { failed += 1 }
                }
                let refreshed = moved > 0 && current() ? try? await session.list(page.folder) : nil
                return (moved, failed, refreshed)
            }) { [weak self] result, _ in
                guard let self, let (moved, failed, refreshed) = result else { return }
                if let refreshed { apply(refreshed) }
                actionStatus = failed == 0
                    ? "Moved \(moved) files to \(destination)."
                    : "Moved \(moved) of \(moved + failed) files to \(destination)."
            }
            return
        }
        guard let selected = items.first else { return }
        read(selected: selected.id, message: "Checking the selected Dropbox file…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
            guard await CloudTrashPresentation.confirm(file: selected.name, destination: destination, from: browser, in: window)
            else { return nil as (CloudFileTrashOutcome, DropboxPage?)? }
            guard current(), canPresent(in: window), self.page?.id == page.id else { throw DropboxFailure.changed }
            actionStatus = "Moving to \(destination)…"
            browser.renderDropboxStatus()
            let outcome = try await session.moveFileToDeletedFiles(selected, in: page, history: history) {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            if case .moved = outcome, current() { return (outcome, try? await session.list(page.folder)) }
            return (outcome, nil)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed) = result else { return }
            if let refreshed { apply(refreshed) }
            let feedback = CloudTrashPresentation.message(outcome, destination: destination, provider: "Dropbox", refreshed: refreshed != nil)
            hasPublicationActivity = hasPublicationActivity || feedback.review
            actionStatus = feedback.text
        }
    }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let browser = currentBrowser else { return }
        let personal = addsOnePersonalFile
        guard let offer = browser.captureLocalCopyOffer(upTo: personal ? 1 : CloudUploadGroupReport.maximumFiles) else {
            actionStatus = personal ? "Copy one local file to upload here." : "Copy up to eight local files to upload here."
            browser.renderDropboxStatus()
            return
        }
        requestUpload(offer: offer)
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard canReceivePaneCopy, page?.id == pageID, offer.isCurrent else { return false }
        return requestUpload(offer: offer)
    }

    private func checkedDrop(_ info: NSDraggingInfo) -> LocalFileDropSource? {
        guard canAddFiles, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window),
              let source = BrowserDragDropController.captureLocalFileCopies(info, upTo: addsOnePersonalFile ? 1 : CloudUploadGroupReport.maximumFiles,
                  excluding: browser.chosenCloudRoots,
                  controlAliases: table.behavior.controlAliasesEnabled, allowingSingleFolder: canReceiveLocalFolder),
              !acceptedDrops.contains(source.key) else { return nil }
        return source
    }

    private func validateDrop(_ info: NSDraggingInfo, into index: Int?) -> Bool {
        checkedChildDrop = nil
        checkedRemoteDrop = nil
        if let remote = RemoteDownloadDrag.capture(info) {
            guard allowsRemoteCopyDrop(info), let page,
                  remote.allowsUniversalTransfer(to: self, intoFolderRow: index) else { return false }
            checkedRemoteDrop = (remote.token, page.id)
            return true
        }
        guard let source = checkedDrop(info) else { return false }
        guard let index else { return true }
        guard source.urls.count == 1, source.urls.first?.hasDirectoryPath == false,
              listing.loadedNameQuery.isEmpty, let page, page.items.indices.contains(index),
              page.canUploadIntoFolder(page.items[index]) else { return false }
        checkedChildDrop = .init(source: source.key, page: page.id, item: page.items[index].id)
        return true
    }

    private func acceptDrop(_ info: NSDraggingInfo, into index: Int?) -> Bool {
        let proposal = checkedChildDrop
        let remoteProposal = checkedRemoteDrop
        checkedChildDrop = nil
        checkedRemoteDrop = nil
        if let remoteProposal {
            guard allowsRemoteCopyDrop(info), let remote = RemoteDownloadDrag.capture(info),
                  remote.token == remoteProposal.token, page?.id == remoteProposal.page else { return false }
            return remote.admitUniversalTransfer(to: self, intoFolderRow: index) { [weak self] msg in
                self?.actionStatus = msg
                self?.currentBrowser?.renderDropboxStatus()
            }
        }
        guard RemoteDownloadDrag.capture(info) == nil else { return false }
        guard let source = checkedDrop(info), let browser = currentBrowser else { return false }
        let child: DropboxItem?
        if let index {
            guard let proposal, proposal.source == source.key, let page, proposal.page == page.id,
                  page.items.indices.contains(index), page.items[index].id == proposal.item,
                  listing.loadedNameQuery.isEmpty, page.canUploadIntoFolder(page.items[index]) else { return false }
            child = page.items[index]
        } else {
            guard proposal == nil else { return false }
            child = nil
        }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        let accepted = source.urls.first?.hasDirectoryPath == true
            ? prepareLocalFolderUpload(offer) : requestUpload(offer: offer, into: child)
        guard accepted else { return false }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    private func allowsRemoteCopyDrop(_ info: NSDraggingInfo) -> Bool {
        BrowserDragDropController.operation(internalSource: false, sameFileSystem: false, modifiers: NSEvent.modifierFlags,
            allowed: info.draggingSourceOperationMask, controlAliases: table.behavior.controlAliasesEnabled) == .copy
    }

    @discardableResult private func requestUpload(offer: BrowserLocalCopyOffer? = nil, into child: DropboxItem? = nil,
                                                  fromStagedTransfer: Bool = false) -> Bool {
        guard canAddFiles, let page, let browser = currentBrowser, let history = publicationHistory,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window else { return false }
        let presentable = fromStagedTransfer
            ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
            : canPresent(in: window)
        guard presentable else { return false }
        if let child {
            guard offer?.urls.count == 1, listing.loadedNameQuery.isEmpty, page.canUploadIntoFolder(child) else { return false }
        }
        let initialRoots = browser.chosenCloudRoots
        let personal = page.canAddPersonalFiles
        let message = personal ? "Choose one local file up to 4 MiB."
            : "Choose one local file up to 64 MiB, or up to eight files up to 4 MiB each."
        typealias Outcome = CloudUploadPresentation.Result<DropboxPublicationOutcome, DropboxPage>
        read(message: "Preparing a Dropbox upload…", deliveringAfterStop: true, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            try offer?.requireCurrent()
            let chosen: [URL]?
            if let offer { chosen = offer.urls }
            else {
                chosen = await ResidentFileChooser.chooseFiles(in: window, prompt: personal ? "Choose File" : "Choose Files",
                    message: message, allowsMultiple: !personal)
            }
            guard let files = chosen else { return nil as Outcome? }
            guard (1...(personal ? 1 : CloudUploadGroupReport.maximumFiles)).contains(files.count), Set(files).count == files.count
            else { throw DropboxFailure.invalidUploadGroup }
            let hasCurrentVisit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession && self.canPresent(in: window) && self.page?.id == page.id
                    && offer?.isCurrent != false && (child == nil || self.listing.loadedNameQuery.isEmpty)
            }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                hasCurrentVisit() && !files.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) })
            }
            let allowsStagedFile = child == nil && !personal && files.count == 1
            let selections = try await CloudUploadPresentation.observe(files, from: offer, in: browser,
                excluding: initialRoots, whileCurrent: hasCurrentVisit) { file, roots, access, observed, row in
                    try await DropboxUploadSelection.observe(file, excluding: roots, retaining: access, matching: observed, listedRow: row,
                        allowsStagedFile: allowsStagedFile)
            }
            let destination = if let child { "“" + (page.path.map(\.name) + [child.name]).joined(separator: " › ") + "” in Dropbox" }
                else if page.folder.isRoot { personal ? "the top level of Dropbox" : "the Dropbox App Folder" }
                else { "“\(page.folder.name)”" }
            let connectionKey = "dropbox:" + (page.accountDisplayName ?? root.connectionID.uuidString)
            if selections.count > 1 {
                guard await CloudUploadPresentation.review(selections.map(\.name), bytes: selections.map(\.byteCount),
                    destination: destination, in: browser, window: window, connectionKey: connectionKey) else { return nil }
                try offer?.requireCurrent()
                guard canSubmit() else { throw DropboxFailure.changed }
                let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                let report = try await session.uploadNewFiles(selections, excluding: roots, in: page, history: history,
                    confirming: canSubmit) { [weak self, weak browser] completed, total in
                    guard let self, let browser, canSubmit() else { return }
                    uploadProgress = .init(completed: completed, total: total)
                    actionStatus = "Uploading \(completed + 1) of \(total) files to Dropbox…"
                    browser.renderDropboxStatus()
                }
                let refreshed = report.verified > 0 && canSubmit() ? try? await session.list(page.folder) : nil
                return .group(report, refreshed)
            }
            guard let source = selections.first else { return nil }
            let hasConflict = child == nil && page.items.contains { $0.name.caseInsensitiveCompare(source.name) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: source.name,
                title: "Upload to Dropbox",
                detail: "Upload a new \(FileSizeText.string(Int64(source.byteCount))) copy to \(destination).",
                fieldLabel: "Name in Dropbox",
                confirmTitle: "Upload File",
                in: browser,
                window: window,
                connectionKey: connectionKey,
                hasConflict: hasConflict,
                acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }
            )
            guard let name else { return nil }
            try offer?.requireCurrent()
            guard canSubmit() else { throw DropboxFailure.changed }
            actionStatus = source.byteCount > DropboxUploadSelection.maximumBytes
                ? "Preparing private storage for the Dropbox upload…" : "Uploading a copy to Dropbox…"
            browser.renderDropboxStatus()
            let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
            if let child {
                let outcome = try await session.uploadNewFile(source, named: name, into: child, in: page,
                    excluding: roots, history: history, confirming: canSubmit)
                return .single(outcome, nil)
            }
            let outcome = try await session.uploadNewFile(source, named: name, excluding: roots,
                in: page, history: history, confirming: canSubmit) { [weak self, weak browser] progress in
                    guard let self, let browser, canSubmit() else { return }
                    switch progress {
                    case .transmitting(let sent, let total):
                        guard uploadProgress?.completed != total else { return }
                        uploadProgress = .init(completed: sent, total: total)
                        actionStatus = "Uploading to Dropbox · \(FileSizeText.unsigned(UInt64(sent))) of \(FileSizeText.unsigned(UInt64(total)))"
                    case .verifying(let total):
                        uploadProgress = .init(completed: total, total: total)
                        actionStatus = "Checking the uploaded Dropbox copy…"
                    }
                    browser.renderDropboxStatus()
                }
            let refreshed = (outcome == .created || outcome == .createdWithLocalRecord) && canSubmit()
                ? try? await session.list(page.folder) : nil
            return .single(outcome, refreshed)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .single(let outcome, let refreshed):
                let success = child.map { "Copy uploaded to “\($0.name)” in Dropbox." } ?? "Uploaded to Dropbox."
                showPublication(outcome, refreshed: refreshed, success: success, offersRefresh: child == nil)
            case .group(let report, let refreshed):
                if let refreshed { apply(refreshed) }
                let status = CloudUploadPresentation.message(for: report, reviewName: "Dropbox Activity")
                hasPublicationActivity = hasPublicationActivity || status.review
                actionStatus = status.message
            }
        }
        return true
    }

    private func showPublication(_ outcome: DropboxPublicationOutcome, refreshed: DropboxPage?, success: String, offersRefresh: Bool = true) {
        if let refreshed { apply(refreshed) }
        switch outcome {
        case .created:
            actionStatus = success + (refreshed == nil && offersRefresh ? " Refresh to see the change." : "")
        case .createdWithLocalRecord:
            hasPublicationActivity = true
            actionStatus = success + " A local record remains in Dropbox Activity."
        case .nameInUse:
            actionStatus = DropboxFailure.nameInUse.userMessage
        case .refusedWithLocalRecord:
            hasPublicationActivity = true
            actionStatus = "The request stopped. A local record remains in Dropbox Activity."
        case .needsReview:
            hasPublicationActivity = true
            actionStatus = "The Dropbox request is unconfirmed. Check Dropbox Activity before trying again."
        }
    }

    @objc func reviewActivity() {
        guard canReviewActivity, let page, let browser = currentBrowser, let history = publicationHistory,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        read(message: "Opening Dropbox Activity…", { [weak self, weak browser, weak window, session] current in
            let activity = try await session.pendingPublications(in: page, history: history)
            guard let self, let browser, let window, current(), self.canPresent(in: window),
                  browser.isActiveCommandPane else { throw DropboxFailure.changed }
            if activity.isEmpty { return (false, "There are no locally recorded Dropbox requests.") }
            let selected = await CloudActivitySheet.choose(title: "Dropbox Activity", names: activity.map(\.title),
                message: "Check the recorded item or clear its local record. For a save or restore, checking can include recent versions.", in: window)
            guard let selected, current(), self.canPresent(in: window), browser.isActiveCommandPane else { return (true, "") }
            let record = activity[selected.index]
            if selected.action == .clear {
                try await session.clearPublication(record, in: page, history: history)
                return (activity.count > 1, "Local record cleared.")
            }
            let state = try await session.checkPublication(record, in: page, history: history, checkingEarlierRevisions: true)
            let observed: String = switch state {
            case .requestedShapeVisible: "An item with the requested details currently uses this name."
            case .differentItemVisible: "A different item currently uses this name."
            case .nameVacant: "The name is currently available."
            case .renamedFileVisible: "The checked file is currently at the new name."
            case .originalFileStillVisible: "The checked file is still at its previous name."
            case .renamedFolderVisible: "The checked folder is currently at the new name."
            case .originalFolderStillVisible: "The checked folder is still at its previous name."
            case .movedFileVisible: "The checked file is currently in the receiving folder."
            case .movedFolderVisible: "The checked folder is currently in the receiving folder."
            case .originalParentStillVisible: "The checked item is still in its original folder."
            case .locationUnconfirmed: "The item’s location or version couldn’t be confirmed."
            case .updatedRevisionVisible: "Dropbox currently reports a new revision with the recorded checksum."
            case .originalRevisionStillVisible: "Dropbox still reports the starting revision."
            case .matchingEarlierRevision: "Dropbox reports an earlier revision with the recorded checksum and size."
            case .folderUnconfirmed: "The recorded destination folder couldn’t be confirmed."
            case .trashSourceAbsent: "The recorded file is no longer visible. Check Deleted Files in Dropbox."
            }
            return (true, observed + " The original request is still unconfirmed.")
        }) { [weak self] report, _ in
            self?.hasPublicationActivity = report.0
            self?.activityUnavailable = false
            self?.actionStatus = report.1.isEmpty ? nil : report.1
        }
    }

    func checkLocalActivity() {
        guard isConnected, let page, let history = publicationHistory, let browser = currentBrowser,
              browser.location == .dropbox(page.folder) else { return }
        let prior = activityRead?.task
        prior?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        activityRead = (id, Task { [weak self, weak browser, session] in
            defer { if self?.activityRead?.id == id { self?.activityRead = nil } }
            await prior?.value
            guard !Task.isCancelled else { return }
            let state: Result<Bool, Error>
            do { state = .success(try await !session.pendingPublications(in: page, history: history).isEmpty) }
            catch { state = .failure(error) }
            guard let self, let browser, currentBrowser === browser, browser.activeID == tab, browser.locationVisitID == visit,
                  self.page?.id == page.id, activityRead?.id == id, !isLoading, !Task.isCancelled else { return }
            switch state {
            case .success(let hasRecords):
                hasPublicationActivity = hasRecords
                activityUnavailable = false
            case .failure(let error):
                guard error as? DropboxFailure == .activityUnavailable else { return }
                activityUnavailable = true
            }
            activityPage = page.id
            browser.renderDropboxStatus()
        })
    }

    @objc func copyToOneDrivePane() {
        _ = beginCopyToOneDrivePane()
    }

    private func oneDriveCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: OneDriveTabController)
        -> OneDriveTabController.CopyDestination? {
        guard localFileDrag.isCurrent(source), let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, !browser.isReadOnlyFileSession, canPresent(in: window) else { return nil }
        let items = source.items.compactMap { dragItem in page.items.first { $0.id == dragItem.item && $0.canCopyToOneDrive } }
        guard items.count == source.items.count, !items.isEmpty else { return nil }
        return OneDriveTabController.copyDestinations(from: browser, in: window)
            .first { OneDriveTabController.copyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        oneDriveCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        guard let destination = oneDriveCopyDestination(source, in: receiver) else { return false }
        if source.items.count > 1 {
            return beginBatchCopyToOneDrivePane(source.items, dropping: destination)
        }
        return beginCopyToOneDrivePane(dropping: destination)
    }

    private func beginBatchCopyToOneDrivePane(_ dragItems: [CloudLocalFileDrag.Item],
                                              dropping destination: OneDriveTabController.CopyDestination) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let items = dragItems.compactMap { d in page.items.first { $0.id == d.item && $0.canCopyToOneDrive } }
        guard items.count == dragItems.count, !items.isEmpty else { return false }
        read(message: "Copying \(items.count) files to OneDrive…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            var copied = 0
            for (idx, item) in items.enumerated() {
                guard current(), canPresent(in: window),
                      let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window),
                      let targetPage = receiver.page else { break }
                uploadProgress = .init(completed: idx, total: items.count)
                actionStatus = "Copying \(idx + 1) of \(items.count) to OneDrive…"
                browser.renderDropboxStatus()
                let initial = OneDriveSession.acceptsName(item.name) ? item.name : "Dropbox Copy"
                let hasConflict = targetPage.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
                guard let name = await CloudUploadPresentation.resolveSingleUploadName(
                    suggestedName: initial, title: "Copy to OneDrive",
                    detail: "Copy \(item.name) to \(destination.title).",
                    fieldLabel: "Name in OneDrive", confirmTitle: "Create Copy",
                    in: browser, window: window, hasConflict: hasConflict,
                    invalidNameMessage: "Enter a valid OneDrive filename.",
                    acceptsName: OneDriveSession.acceptsName) else { continue }
                let source = try await session.oneDriveCopySource(item, in: page)
                let outcome = try await receiver.receiveConnectedCopy(.dropbox(source), named: name, in: targetPage, whileSourceIsCurrent: current)
                if case .created = outcome { copied += 1 }
                else if case .createdWithLocalRecord = outcome { copied += 1 }
            }
            uploadProgress = nil
            return copied == items.count ? "Copied \(copied) files to OneDrive." : "Copied \(copied) of \(items.count) files to OneDrive."
        }) { [weak self] message, _ in self?.actionStatus = message }
        return true
    }

    private func beginCopyToOneDrivePane(dropping into: OneDriveTabController.CopyDestination? = nil) -> Bool {
        guard canCopyToOneDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let destinations = into.map { [$0] } ?? OneDriveTabController.copyDestinations(from: browser, in: window)
        guard !destinations.isEmpty else { return false }
        read(selected: selected.id, message: "Preparing a copy to OneDrive…",
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
            guard let destination = await OneDriveTabController.CopyDestination.choose(destinations, title: "Copy to OneDrive", in: window)
            else { return nil as String? }
            guard current(), canPresent(in: window), OneDriveTabController.copyReceiver(destination, from: browser, in: window) != nil else {
                return "The receiving OneDrive folder changed. Choose it again."
            }
            let initial = OneDriveSession.acceptsName(selected.name) ? selected.name : "Dropbox Copy"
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
            guard current(), canPresent(in: window) else { throw DropboxFailure.changed }
            let source = try await session.oneDriveCopySource(selected, in: page)
            guard current(), canPresent(in: window), let receiver = OneDriveTabController.copyReceiver(destination, from: browser, in: window) else {
                return "The receiving OneDrive folder changed. Choose it again."
            }
            actionStatus = "Copying from Dropbox to OneDrive…"
            browser.renderDropboxStatus()
            do {
                let outcome = try await receiver.receiveConnectedCopy(.dropbox(source), named: name, in: destination.page,
                    whileSourceIsCurrent: current)
                return switch outcome {
                case .created: "Copied to OneDrive."
                case .createdWithLocalRecord: "Copied to OneDrive. A local record remains in OneDrive Activity."
                case .nameInUse: OneDriveFailure.nameInUse.userMessage
                case .needsReview, .stoppedWithLocalRecord: "Check OneDrive Activity before trying this copy again."
                }
            } catch let issue as OneDriveFailure { return issue.userMessage }
        }) { [weak self] message, _ in
            self?.actionStatus = message
        }
        return true
    }

    @objc func copyToNextcloudPane() {
        _ = beginCopyToNextcloudPane()
    }

    private func nextcloudCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: WebDAVTabController)
        -> WebDAVTabController.CopyDestination? {
        guard localFileDrag.isCurrent(source), canCopyToNextcloudPane, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return nil }
        return WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: selected.isFolder)
            .first { WebDAVTabController.nextcloudCopyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: WebDAVTabController) -> Bool {
        nextcloudCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: WebDAVTabController) -> Bool {
        guard let destination = nextcloudCopyDestination(source, in: receiver) else { return false }
        return beginCopyToNextcloudPane(dropping: destination)
    }

    private func beginCopyToNextcloudPane(dropping into: WebDAVTabController.CopyDestination? = nil) -> Bool {
        guard canCopyToNextcloudPane, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        if selected.isFolder {
            copyFolderToNextcloudPane(selected, in: page, from: browser, window: window, dropping: into)
            return true
        }
        let choices = into.map { [$0] } ?? WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window)
        let title = "Copy to Nextcloud"
        read(selected: selected.id, message: "Preparing a copy to Nextcloud…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw DropboxFailure.changed }
            guard let destination = await WebDAVTabController.CopyDestination.choose(choices, title: title, in: window)
            else { return nil }
            guard current(), canPresent(in: window),
                  WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window) != nil
            else { throw DropboxFailure.changed }
            let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "Dropbox Copy"
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: "Copy the data of “\(selected.name)” to \(destination.title). The new file uses the receiving folder’s access rules.",
                fieldLabel: "Name in Nextcloud",
                confirmTitle: "Create Copy",
                in: browser,
                window: window,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid Nextcloud filename.",
                acceptsName: WebDAVSession.acceptsFileCopyName
            )
            guard let name else { return nil }
            guard current(), canPresent(in: window),
                  let receiver = WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window)
            else { throw DropboxFailure.changed }
            let source = try await session.nextcloudCopySource(selected, in: page)
            actionStatus = "Copying from Dropbox to Nextcloud…"
            browser.renderDropboxStatus()
            do {
                let outcome = try await receiver.receiveDropboxCopy(source, named: name, in: destination.page) {
                    current() && self.canPresent(in: window)
                }
                return WebDAVTabController.paneCopyMessage(outcome, from: "Dropbox")
            } catch let issue as WebDAVFailure { return issue.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
        return true
    }

    private func copyFolderToNextcloudPane(_ item: DropboxItem, in page: DropboxPage,
                                           from browser: BrowserViewController, window: NSWindow,
                                           dropping into: WebDAVTabController.CopyDestination? = nil) {
        let destinations = into.map { [$0] } ?? WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: true)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(selected: item.id, message: "Checking the Dropbox folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw DropboxFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && selection() && canPresent(in: window)
            }
            do {
                return try await WebDAVTabController.reviewIncomingFolderCopy(from: browser, window: window,
                    destinations: destinations, confirming: maySend) { destination in
                        try await session.nextcloudFolderCopySource(item, in: page, to: destination)
                    }
            } catch let failure as WebDAVFailure { return failure.userMessage }
        }) { [weak self] message, _ in self?.actionStatus = message }
    }

    typealias CopyDestination = CloudPaneCopyDestination<DropboxPage>

    static func copyDestinations(from browser: BrowserViewController, in window: NSWindow,
                                 includingPersonalFiles: Bool = false,
                                 accepting: (DropboxPage) -> Bool = { _ in true }) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let owner = peer.currentDropboxTab, owner.canReceivePaneCopy(includingPersonalFiles: includingPersonalFiles),
                  let page = owner.page, accepting(page)
            else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    static func copyReceiver(_ destination: CopyDestination, from browser: BrowserViewController, in window: NSWindow,
                             includingPersonalFiles: Bool = false)
        -> DropboxTabController? {
        guard let owner = destination.currentBrowser(from: browser, in: window)?.currentDropboxTab,
              owner.page?.id == destination.page.id, owner.canReceivePaneCopy(includingPersonalFiles: includingPersonalFiles)
        else { return nil }
        return owner
    }

    func receiveOneDriveCopy(_ source: OneDriveDropboxSource, named name: String, in expected: DropboxPage,
                             whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        try await receiveSinglePaneCopy(from: "OneDrive", in: expected, includingPersonalFiles: true,
            whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromOneDrive(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    func receiveGoogleDriveCopy(_ source: GoogleDriveDropboxFileCopy, named name: String, in expected: DropboxPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        try await receiveSinglePaneCopy(from: "Google Drive", in: expected, includingPersonalFiles: true,
            whileSourceIsCurrent: whileSourceIsCurrent) { session, history, current in
                try await session.copyFromGoogleDrive(source, named: name, in: expected, history: history, confirming: current)
            }
    }

    func receiveNextcloudCopy(_ source: WebDAVCopySource, named name: String, in expected: DropboxPage,
                              whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        try await receiveSinglePaneCopy(from: "Nextcloud", in: expected, includingPersonalFiles: true,
            whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current in
            try await session.copyFromNextcloud(source, named: name, in: expected, history: history, confirming: current)
        }
    }

    func receiveNextcloudFolderCopy(_ source: NextcloudFolderCopySource, named name: String, in expected: DropboxPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxFolderUploadReport {
        guard expected.canCreateItems else { throw DropboxFailure.newItemsUnavailable }
        return try await receivePaneCopy(from: "Nextcloud", in: expected, whileSourceIsCurrent: whileSourceIsCurrent,
            verified: { $0.folder == .created || $0.folder == .createdWithLocalRecord },
            publishing: { [weak self] session, history, current in
                try await session.copyFolderFromNextcloud(source, named: name, in: expected, history: history,
                    confirming: current, reporting: { [weak self] completed, total in
                        guard let self, let browser = currentBrowser, current() else { return }
                        uploadProgress = .init(completed: completed, total: total)
                        actionStatus = "Copying file \(completed + 1) of \(total) to Dropbox…"
                        browser.renderDropboxStatus()
                    })
            }, delivering: { owner, report, refreshed in
                owner.showFolderPublication(report, refreshed: refreshed, success: "Copied the folder to Dropbox.",
                    emptySuccess: "Copied the folder to Dropbox.", copying: true)
            })
    }

    private func receiveSinglePaneCopy(from provider: String, in expected: DropboxPage, includingPersonalFiles: Bool = false,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        publishing copy: @escaping (DropboxSession, DropboxPublicationHistory, @escaping @MainActor @Sendable () -> Bool)
            async throws -> DropboxPublicationOutcome) async throws -> DropboxPublicationOutcome {
        try await receivePaneCopy(from: provider, in: expected, includingPersonalFiles: includingPersonalFiles,
            whileSourceIsCurrent: whileSourceIsCurrent,
            verified: { $0 == .created || $0 == .createdWithLocalRecord }, publishing: copy,
            delivering: { owner, outcome, refreshed in
                owner.showPublication(outcome, refreshed: refreshed, success: "Copied from \(provider).")
            })
    }

    private func receivePaneCopy<Report: Sendable>(from provider: String, in expected: DropboxPage, includingPersonalFiles: Bool = false,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        verified: @escaping (Report) -> Bool,
        publishing copy: @escaping (DropboxSession, DropboxPublicationHistory, @escaping @MainActor @Sendable () -> Bool)
            async throws -> Report,
        delivering deliver: @escaping (DropboxTabController, Report, DropboxPage?) -> Void) async throws -> Report {
        guard canReceivePaneCopy(includingPersonalFiles: includingPersonalFiles), let history = publicationHistory,
              let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window), page?.id == expected.id,
              whileSourceIsCurrent() else { throw DropboxFailure.changed }
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let ownsDestination: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, currentBrowser === browser, request?.id == id,
                  browser.activeID == tab, browser.locationVisitID == visit, browser.viewIfLoaded?.window === window,
                  !browser.isReadOnlyFileSession, page?.id == expected.id else { return false }
            return true
        }
        let transfer = Task { [weak self, weak window, session] in
            let outcome = try await copy(session, history) {
                guard let self, let window else { return false }
                return !Task.isCancelled && ownsDestination() && self.canPresent(in: window) && whileSourceIsCurrent()
            }
            let refreshed = verified(outcome) && !Task.isCancelled && ownsDestination() ? try? await session.list(expected.folder) : nil
            return (outcome, refreshed)
        }
        let drain = Task { [weak self, weak browser] in
            let result = await withTaskCancellationHandler { await transfer.result } onCancel: { transfer.cancel() }
            guard let self, request?.id == id else { return }
            let canDeliver = ownsDestination()
            request = nil
            uploadProgress = nil
            guard canDeliver, let browser else { return }
            switch result {
            case .success(let (outcome, refreshed)):
                deliver(self, outcome, refreshed)
            case .failure(let error):
                actionStatus = if error is CancellationError { "Copy stopped. Review any unconfirmed request in Dropbox Activity." }
                    else if let issue = error as? OneDriveFailure { issue.userMessage }
                    else if let issue = error as? WebDAVFailure { issue.userMessage }
                    else if let issue = error as? GoogleDriveFailure { issue.userMessage }
                    else { (error as? DropboxFailure ?? .unavailable).userMessage }
            }
            browser.renderDropboxStatus()
        }
        request = (id, drain)
        actionStatus = "Receiving a copy from \(provider)…"
        browser.renderDropboxStatus()
        return try await withTaskCancellationHandler { try await transfer.value.0 } onCancel: { transfer.cancel() }
    }

    private func canPresent(in window: NSWindow) -> Bool {
        guard currentBrowser?.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true,
           publicationHistoryForVerification != nil || deletedEntryChoiceForVerification != nil
                || checksumAlertForVerification != nil || sharingAlertForVerification != nil { return true }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func showProperties() {
        guard canShowProperties, let selected, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { return }
        let alert = NSAlert()
        alert.messageText = selected.name
        var facts = [selected.isFolder ? "Dropbox folder" : "Dropbox file", selected.byteCount.map(FileSizeText.string),
                     selected.modifiedAt?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }
        if let share = selectedSharingCaption { facts.append(share) }
        if let lock = selected.fileLock, let caption = selectedLockCaption {
            facts.append(lock.heldByYou != true ? lock.holder.map { "Locked by " + $0 } ?? caption : caption)
            if let created = lock.createdAt {
                facts.append("Lock created " + created.formatted(date: .abbreviated, time: .shortened))
            }
        }
        alert.informativeText = facts.joined(separator: "\n")
        alert.addButton(withTitle: "Done")
        #if DEBUG
        if browser.isControlledVerification {
            propertiesAlertForVerification?(alert)
            return
        }
        #endif
        alert.beginSheetModal(for: window)
    }

    @objc private func showSharingStatus() {
        guard canCheckSharing, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        sharingReport = nil
        read(selected: selected.id, message: "Checking Dropbox sharing…", { [session] _ in
            try await session.checkFileSharing(selected, in: page)
        }) { [weak self, weak window] report, browser in
            guard let self, let window, stillSelected(), canPresent(in: window) else { return }
            sharingReport = report
            let alert = NSAlert()
            alert.messageText = "Dropbox Sharing Status"
            var facts = ["Sharing reported for “\(selected.name)”."]
            if let folder = Self.sharedFolderCaption(report.sharedFolder) { facts.append(folder) }
            let membership = switch report.hasDirectMembers {
            case true?: "Dropbox reports direct members."
            case false?: "Dropbox reports no direct members."
            case nil: "Direct membership is unreported."
            }
            facts.append(membership)
            alert.informativeText = facts.joined(separator: "\n")
            alert.addButton(withTitle: "Done")
            #if DEBUG
            if browser.isControlledVerification, let observe = sharingAlertForVerification {
                observe(alert)
                return
            }
            #endif
            alert.beginSheetModal(for: window)
        }
    }

    @objc func compareLocalChecksum() {
        guard canCompareChecksum, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        let initialRoots = browser.chosenCloudRoots
        checksumReport = nil
        read(selected: selected.id, message: "Checking the Dropbox checksum…",
            { [weak self, weak browser, weak window, session] current -> DropboxChecksumComparison? in
                guard let self, let browser, let window, current(), stillSelected(), canPresent(in: window),
                      let local = await chooseChecksumFile(in: window),
                      current(), stillSelected(), canPresent(in: window) else { return nil }
                let roots = initialRoots + browser.chosenCloudRoots
                guard !KnownCloudLocation.contains(local, including: roots) else { throw DropboxFailure.localChecksumUnavailable }
                let access = try await FolderAccessLease.acquireWithoutMaterializing(local)
                guard current(), stillSelected(), canPresent(in: window) else { return nil }
                return try await session.compareChecksum(selected, in: page, to: access.url,
                    excluding: roots + browser.chosenCloudRoots, retaining: access)
            }) { [weak self, weak window] result, browser in
                guard let self, let window, let result, stillSelected(), canPresent(in: window) else { return }
                checksumReport = result
                let alert = NSAlert()
                alert.messageText = checksumSummary ?? "Dropbox Checksum"
                alert.informativeText = switch result {
                case .matches: "The local file matches the content hash Dropbox reports for “\(selected.name)”."
                case .differentSize: "The local file has a different byte count from “\(selected.name)” in Dropbox."
                case .differentChecksum: "The local file has the same byte count, but its hash differs from the Dropbox content hash for “\(selected.name)”."
                }
                alert.addButton(withTitle: "Done")
                #if DEBUG
                if browser.isControlledVerification, let observe = checksumAlertForVerification {
                    observe(alert)
                    return
                }
                #endif
                alert.beginSheetModal(for: window)
            }
    }

    private func chooseChecksumFile(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return checksumFileForVerification?() }
        #endif
        return await ResidentFileChooser.choose(in: window, prompt: "Compare",
            message: "Choose a file on this Mac to compare with the content hash reported by Dropbox.")
    }

    #if DEBUG
    var propertiesAlertForVerification: ((NSAlert) -> Void)?
    var sharingAlertForVerification: ((NSAlert) -> Void)?
    var checksumFileForVerification: (() -> URL?)?
    var checksumAlertForVerification: ((NSAlert) -> Void)?
    #endif

    func stop() {
        if request != nil || draftRequest != nil {
            draftStopRevision = UUID()
            request?.task.cancel()
            draftRequest?.task.cancel()
            actionStatus = "Dropbox request stopped."
        }
        currentBrowser?.renderDropboxStatus()
    }

    private var selected: DropboxItem? {
        guard let index = listing.selectedSourceIndex, let rows = page?.items, rows.indices.contains(index) else { return nil }
        return rows[index]
    }

    private var downloadGroup: CloudDownloadGroup<DropboxItem>? { listing.downloadGroup(from: page?.items ?? []) }

    private var currentBrowser: BrowserViewController? {
        guard let browser, !browser.isBrowserSuspended, browser.currentDropboxTab === self,
              case .dropbox(let location) = browser.location, location.connectionID == root.connectionID else { return nil }
        return browser
    }

    private func load(_ folder: DropboxFolderLocation) {
        read({ [session] _ in try await session.list(folder) }) { [weak self] page, _ in self?.apply(page) }
    }

    private func read<Value>(selected selection: UUID? = nil, message: String? = nil, deliveringAfterStop: Bool = false,
                             requiresActiveSelectionPane: Bool = true,
                             _ work: @escaping (@escaping @MainActor @Sendable () -> Bool) async throws -> Value,
                             applying deliver: @escaping (Value, BrowserViewController) -> Void) {
        guard let browser = currentBrowser, isConnected else { return }
        let prior = request?.task
        let priorDraft = draftRequest?.task
        prior?.cancel()
        priorDraft?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        failure = nil
        actionStatus = message
        uploadProgress = nil
        request = (id, Task { [weak self, weak browser] in
            let ownsVisit: @MainActor @Sendable () -> Bool = {
                guard let self, let browser, self.currentBrowser === browser,
                      self.request?.id == id, browser.activeID == tab, browser.locationVisitID == visit else { return false }
                return selection == nil || ((!requiresActiveSelectionPane || browser.isActiveCommandPane) && self.selected?.id == selection)
            }
            let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && ownsVisit() }
            defer {
                if let self, request?.id == id {
                    request = nil
                    uploadProgress = nil
                    if let message, actionStatus == message { actionStatus = nil }
                    if page?.id != activityPage, activityRead?.task.isCancelled != false { checkLocalActivity() }
                    currentBrowser?.renderDropboxStatus()
                }
            }
            await prior?.value
            _ = await priorDraft?.result
            guard current() else { return }
            do {
                let response = try await work(current)
                if current() || deliveringAfterStop && ownsVisit(), let browser {
                    self?.actionStatus = nil
                    deliver(response, browser)
                }
            } catch {
                guard current(), let self else { return }
                if let message = CloudRasterPresentation.failureMessage(error) {
                    actionStatus = message
                    return
                }
                if let changed = error as? BrowserLocalCopyOffer.Changed {
                    actionStatus = changed.message
                    return
                }
                let actual = error as? DropboxFailure ?? .unavailable
                if message == nil || actual == .disconnected { failure = actual.userMessage }
                else { actionStatus = (error as? FileOperationFailure)?.userMessage ?? actual.userMessage }
                if actual == .publicationNeedsReview { hasPublicationActivity = true }
                if actual == .disconnected {
                    isConnected = false
                    page = nil
                    storageStatus = nil
                    hasPublicationActivity = false
                    activityUnavailable = false
                    activityPage = nil
                    listing.clear()
                    browser?.refreshCloudStorageLocations()
                    await session.disconnect()
                    await rasters.takeWindow()?.closeAndDrain()
                }
            }
        })
        browser.renderDropboxStatus()
    }

    private func apply(_ page: DropboxPage) {
        self.page = page
        checksumReport = nil
        sharingReport = nil
        if page.reconnectIdentity != reconnectIdentity { storageStatus = nil }
        failure = nil
        listing.show(page.items.map { .init(name: $0.name, isFolder: $0.isFolder,
            byteCount: $0.byteCount, modifiedAt: $0.modifiedAt, location: $0.containingPath) },
            in: .dropbox(page.folder), locationTitle: page.folder.nameSearch == nil ? nil : "Folder")
        if let selected = selectAfterNavigation {
            selectAfterNavigation = nil
            if let index = page.items.firstIndex(where: { $0.id == selected }) { listing.selectSourceIndex(index) }
        }
        currentBrowser?.updateNavigation()
        currentBrowser?.renderDropboxStatus()
        currentBrowser?.refreshCloudStorageLocations()
        checkLocalActivity()
    }

    @objc private func disconnectHere() { ApplicationDropbox.shared.disconnect(self) }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let label = page?.connectionNickname ?? page?.accountDisplayName ?? "Dropbox"
        let key = "dropbox:" + (page?.accountDisplayName ?? root.connectionID.uuidString)
        CloudConnectionPreferencesSheet.present(
            connectionKey: key,
            displayName: label,
            providerMark: .dropbox,
            settings: browser.settings,
            in: window
        )
    }

    @objc private func reconnectHere() { currentBrowser?.reconnectDropbox(nil) }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        if canOpenSelection {
            let title = if page?.folder.nameSearch != nil { "Show in Folder" }
                else if selected?.isFolder == true { "Open Folder" }
                else { selected?.canPreviewImage == true ? "Preview" : "Open Read-Only" }
            menu.addItem(BrowserMenus.item(title,
                #selector(activateSelection), target: self))
        }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item("Open Folder in New Tab", #selector(openSelectedFolderInNewTab), target: self))
        }
        if canDownloadFolder {
            menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self))
        }
        if canDownload {
            menu.addItem(BrowserMenus.item(downloadGroup == nil ? "Download…" : "Download Selected Files…",
                #selector(downloadSelection), target: self))
        }
        if canBrowseVersions { menu.addItem(BrowserMenus.item("Version History…", #selector(showVersions), target: self)) }
        if canCompareChecksum { menu.addItem(BrowserMenus.item("Compare Dropbox Checksum…", #selector(compareLocalChecksum), target: self)) }
        if canCopyEarlierVersion { menu.addItem(BrowserMenus.item("Copy Earlier Dropbox Version…", #selector(copyEarlierVersion), target: self)) }
        if canRestoreEarlierVersion {
            menu.addItem(BrowserMenus.item("Restore Earlier Dropbox Version…", #selector(restoreEarlierVersion), target: self))
        }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToOneDrivePane { menu.addItem(BrowserMenus.item("Copy to OneDrive Pane…", #selector(copyToOneDrivePane), target: self)) }
        if canCopyToNextcloudPane { menu.addItem(BrowserMenus.item(copyToNextcloudPaneTitle, #selector(copyToNextcloudPane), target: self)) }
        if canMoveToDropboxPane { menu.addItem(BrowserMenus.item("Move to Dropbox Pane…", #selector(moveToDropboxPane), target: self)) }
        if canMoveSelectedFileToTrash {
            let count = selectedTrashableItems.count
            let title = count > 1 ? "Move \(count) Files to Dropbox Deleted Files…" : "Move to Dropbox Deleted Files…"
            menu.addItem(BrowserMenus.item(title, #selector(moveSelectedFileToTrash), target: self))
        }
        if canDuplicateSelectedFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateSelectedFile), target: self)) }
        if canDuplicateSelectedFolder { menu.addItem(BrowserMenus.item("Duplicate Folder…", #selector(duplicateSelectedFolder), target: self)) }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canRenameSelectedItem { menu.addItem(BrowserMenus.item("Rename…", #selector(renameSelectedItem), target: self)) }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if canCheckSharing { menu.addItem(BrowserMenus.item("Sharing Status…", #selector(showSharingStatus), target: self)) }
        if isConnected {
            if canFindNames { menu.addItem(BrowserMenus.item("Find by Name in Dropbox…", #selector(findNames), target: self)) }
            if canCreateFolder {
                menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self))
            }
            if canUploadLocalFolder {
                menu.addItem(BrowserMenus.item("Upload Folder to Dropbox…", #selector(uploadLocalFolder), target: self))
            }
            if canAddFiles {
                menu.addItem(BrowserMenus.item("New File…", #selector(createTextFile), target: self))
                let upload = addsOnePersonalFile ? "Upload File…" : "Upload Files…"
                menu.addItem(BrowserMenus.item(upload, #selector(uploadLocalFile), target: self))
                if canPasteLocalFile {
                    menu.addItem(BrowserMenus.item("Paste Local File…", #selector(pasteLocalCopy), target: self))
                }
            }
            if canReviewActivity { menu.addItem(BrowserMenus.item("Dropbox Activity…", #selector(reviewActivity), target: self)) }
            if !isLoading, currentBrowser?.canConnectDropbox == true {
                menu.addItem(BrowserMenus.item("Switch Account…", #selector(switchAccount), target: self))
            }
            if canCheckAccountStorage { menu.addItem(BrowserMenus.item("Check Dropbox Storage", #selector(checkAccountStorage), target: self)) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
            menu.addItem(BrowserMenus.item("Refresh", #selector(refresh), target: self))
            menu.addItem(BrowserMenus.item("Disconnect This Tab", #selector(disconnectHere), target: self))
        } else if currentBrowser?.canConnectDropbox == true {
            menu.addItem(BrowserMenus.item("Reconnect…", #selector(reconnectHere), target: self))
        }
        return menu
    }

    #if DEBUG
    var verifiedSnapshotContents: TextDocumentValue? { snapshots.values.first?.capturedContents }
    var verifiedVersionComparison: EditorComparisonPlan? { versions.verifiedComparison }
    var versionChoiceForVerification: ((DropboxRevisionHistory, NSView) -> CloudVersionPresentation.Choice?)?
    var versionDownloadDestinationForVerification: (() -> URL?)?
    var deletedEntryChoiceForVerification: ((DropboxDeletedEntries, NSView) -> UUID?)?
    var deletedCopyDestinationForVerification: ((NSView) -> Bool?)?
    var downloadDestinationForVerification: (() -> URL?)?
    var downloadStagingForVerification: URL?
    var folderDownloadDestinationForVerification: (() -> URL?)?
    var publicationHistoryForVerification: DropboxPublicationHistory? {
        didSet { checkLocalActivity() }
    }
    var versionCopyChoiceForVerification: ((DropboxRevisionHistory, NSView) -> UUID?)?
    var versionRestoreChoiceForVerification: ((DropboxRevisionHistory, NSView) -> UUID?)?
    var uploadFolderForVerification: URL?
    #endif
}

struct DropboxReconnectVisit: Equatable {
    let location: DropboxFolderLocation
    let identity: DropboxReconnectIdentity
    let savedShortcut: DropboxSavedConnection.SavedShortcut?
    private let visit: UUID
    private let tab: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .dropbox(let location) = browser.location, let owner = browser.currentDropboxTab,
              !owner.isConnected, owner.root.connectionID == location.connectionID else { return nil }
        self.location = location
        identity = owner.reconnectIdentity
        savedShortcut = owner.savedShortcut
        visit = browser.locationVisitID
        tab = browser.activeID
    }

    @MainActor func isCurrent(in browser: BrowserViewController) -> Bool {
        browser.isActiveCommandPane && Self(from: browser) == self
    }
}

@MainActor extension BrowserViewController {
    func installDropboxTab(_ owner: DropboxTabController, replacing disconnected: DropboxReconnectVisit? = nil,
                           nickname: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var admittedNickname = nickname
        if let disconnected {
            guard owner.isConnected, owner.reconnectIdentity == disconnected.identity, disconnected.isCurrent(in: self),
                  let previous = currentDropboxTab else { return false }
            admittedNickname = nickname ?? tabs[activeIndex].connectionName(for: .dropbox(previous.root))
            guard tabs[activeIndex].replaceDisconnectedDropboxLocation(disconnected.location, with: owner.root) else { return false }
            dropboxTabs[activeID] = owner
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .dropbox(owner.root))
            dropboxTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let admittedNickname { tabs[activeIndex].nameCurrentConnection(admittedNickname) }
        loadLocation(animatingTab: disconnected == nil)
        refreshCloudStorageLocations()
        return true
    }

    func loadDropboxLocation(_ folder: DropboxFolderLocation) {
        let owner = currentDropboxTab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: dropboxHost) { renderDropboxStatus() }
        owner?.attach(to: self, location: folder)
    }

    func renderDropboxStatus() {
        guard isDropboxLocation else { return }
        let owner = currentDropboxTab
        let busy = owner?.isLoading == true
        let connected = owner?.isConnected == true
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if let failure = owner?.failure { caption = failure }
        else if let action = owner?.actionStatus { caption = action }
        else if busy { caption = "Reading Dropbox…" }
        else if let owner, let page = owner.page {
            var details = owner.listing.statusDetails
            if page.isIncomplete { details.append(page.folder.nameSearch == nil ? "Partial listing" : "Partial search") }
            caption = details.joined(separator: " · ")
        } else { caption = "Dropbox is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if owner?.failure != nil { .attention }
            else if busy { .connecting }
            else { .connected }
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: "Stop the Dropbox request") { $0.currentDropboxTab?.stop() }
        } else if !connected {
            if !canConnectDropbox { nil }
            else if owner != nil {
                currentStatusAction(title: "Reconnect…", description: "Sign in to the same Dropbox account") { $0.reconnectDropbox(nil) }
            } else {
                currentStatusAction(title: "Connect…", description: "Open a new Dropbox connection") { $0.connectDropbox(nil) }
            }
        } else if owner?.page?.folder.nameSearch != nil {
            currentStatusAction(title: "Back to Folder", description: "Return to the folder searched in Dropbox") { $0.goUp(nil) }
        } else if owner?.activityUnavailable == true && owner?.canReviewActivity == true {
            currentStatusAction(title: "Check Again", description: "Read the local Dropbox Activity records again") { $0.currentDropboxTab?.checkLocalActivity() }
        } else if owner?.hasPublicationActivity == true && owner?.canReviewActivity == true {
            currentStatusAction(title: "Review…", description: "Review Dropbox activity") { $0.currentDropboxTab?.reviewActivity() }
        } else if owner?.canBrowseVersions == true {
            currentStatusAction(title: "Version History…", description: "See earlier versions of the selected Dropbox file") {
                $0.currentDropboxTab?.showVersions()
            }
        } else if canConnectDropbox {
            currentStatusAction(title: "Switch Account…", description: "Sign in to another Dropbox account") { $0.currentDropboxTab?.switchAccount() }
        } else if owner?.canCheckAccountStorage == true {
            currentStatusAction(title: "Check Storage", description: "Read Dropbox account or team storage") { $0.currentDropboxTab?.checkAccountStorage() }
        } else {
            currentStatusAction(title: "Refresh", description: "Refresh the Dropbox folder") { $0.currentDropboxTab?.refresh() }
        }
        let account = owner?.page?.accountDisplayName
        let provider = account.map { "Dropbox · Connected as \($0)" } ?? "Dropbox"
        let context = if !connected { "Dropbox · Disconnected" }
            else if let term = owner?.page?.folder.nameSearch { provider + " · Name Search · “" + term + "”" }
            else if owner?.page?.reconnectIdentity.access == .personalDropbox {
                owner?.page?.canAddPersonalFiles == true || owner?.page?.canCreateFolders == true
                    || owner?.page?.canSaveOriginalText == true
                    ? provider + " · Personal" : provider + " · Personal · Read-only"
            }
            else { provider + " · App Folder" }
        let storage = connected ? owner?.storageStatus.map(Self.dropboxStorageUsage) : nil
        let activity = owner?.activityUnavailable == true ? " · Activity unavailable" : ""
        let metrics = connected
            ? [owner?.reportedVersions, owner?.selectedLockCaption, owner?.selectedSharingCaption, owner?.checksumSummary]
                .compactMap { $0 }.joined(separator: " · ")
            : nil
        showStatusContext(context + activity, action: action, progress: busy ? owner?.uploadProgress : nil, storage: storage, metrics: metrics)
        connectionIndicator.contextAction = { [weak self] in
            if connected { self?.currentDropboxTab?.refresh() }
            else if self?.currentDropboxTab != nil { self?.reconnectDropbox(nil) }
            else { self?.connectDropbox(nil) }
        }
        let detail = storage.map { "\nLast checked Dropbox storage · " + $0.title + " · " + $0.exactDescription } ?? ""
        connectionIndicator.configure(phase, detail: provider + "\n" + caption + detail, motion: settings.motion)
        validateNavigationButtons()
    }

    private static func dropboxStorageUsage(_ storage: DropboxStorageStatus) -> BrowserStorageUsage {
        switch storage {
        case .personal(let used, let allocated): .init(used: used, limit: allocated)
        case .team(let used, let allocated): .init(used: used, limit: allocated, title: "Team storage")
        }
    }

    func savedDropboxMenu(_ shortcut: DropboxSavedConnection.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open Dropbox", open: #selector(openDropboxShortcut(_:)),
            manage: #selector(manageDropboxShortcut(_:)), enabled: ApplicationDropbox.shared.savedShortcuts.contains(shortcut) && canConnectDropbox)
    }

    @objc private func openDropboxShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? DropboxSavedConnection.SavedShortcut else { return }
        ApplicationDropbox.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageDropboxShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? DropboxSavedConnection.SavedShortcut,
              canConnectDropbox, ApplicationDropbox.shared.savedShortcuts.contains(shortcut) else { return }
        ApplicationDropbox.shared.manage(shortcut, from: self)
    }

    func updateSavedDropboxShortcut(_ updated: DropboxSavedConnection.SavedShortcut,
                                    replacing prior: DropboxSavedConnection.SavedShortcut) {
        var changed = false
        for index in tabs.indices {
            guard let owner = dropboxTabs[tabs[index].id], owner.savedShortcut == prior else { continue }
            owner.savedShortcut = updated
            tabs[index].setConnectionDisplayName(updated.nickname, for: .dropbox(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func updateDropboxBreadcrumbs() -> Bool {
        guard case .dropbox(let location) = location else { return false }
        let trail = currentDropboxTab?.page?.path ?? [location]
        breadcrumbLocations = trail.map(BrowserLocation.dropbox)
        let items = trail.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.dropbox.image(maximumSize: 15) }
            return item
        }
        pathControl.setBreadcrumbs(items: items, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder in this Dropbox path."
        return true
    }

    @objc func downloadDropboxSelection(_ sender: Any?) { currentDropboxTab?.downloadSelection() }
    @objc func downloadDropboxFolderSelection(_ sender: Any?) { currentDropboxTab?.downloadFolderSelection() }
    @objc func openDropboxFolderInNewTab(_ sender: Any?) { currentDropboxTab?.openSelectedFolderInNewTab() }
    @objc func findNamesInDropbox(_ sender: Any?) { currentDropboxTab?.findNames() }
    @objc func showDropboxDeletedEntries(_ sender: Any?) { currentDropboxTab?.showDeletedEntries() }
    @objc func showDropboxVersionHistory(_ sender: Any?) { currentDropboxTab?.showVersions() }
    @objc func compareDropboxChecksum(_ sender: Any?) { currentDropboxTab?.compareLocalChecksum() }
    @objc func copyEarlierDropboxVersion(_ sender: Any?) { currentDropboxTab?.copyEarlierVersion() }
    @objc func restoreEarlierDropboxVersion(_ sender: Any?) { currentDropboxTab?.restoreEarlierVersion() }
    @objc func uploadDropboxFile(_ sender: Any?) { currentDropboxTab?.uploadLocalFile() }
    @objc func uploadDropboxFolder(_ sender: Any?) { currentDropboxTab?.uploadLocalFolder() }
}
