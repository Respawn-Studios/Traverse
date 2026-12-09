import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class OneDriveTabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    let root: OneDriveFolderLocation
    let reconnectIdentity: OneDriveReconnectIdentity
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    private let session: OneDriveSession
    private weak var browser: BrowserViewController?
    private var prepared: OneDrivePage?
    private var selectAfterNavigation: UUID?
    private var request: (id: UUID, task: Task<Void, Never>, tracksRename: Bool)?
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private enum DraftPublication: Sendable {
        case copy(OneDrivePublicationOutcome)
        case replacement(OneDriveDraftReplacementOutcome)
    }
    private struct DraftCopyResult: Sendable {
        let outcome: DraftPublication
        let refreshed: OneDrivePage?
    }
    private var draftCopy: (id: UUID, task: Task<DraftCopyResult, Error>)?
    private let versions = CloudVersionPresentation()
    private let rasters = CloudRasterPresentation()
    private var acceptedDrops: [LocalFileDropKey] = []
    private struct ChildDrop {
        enum Source: Equatable { case local(LocalFileDropKey), googleDrive(UUID) }
        let source: Source
        let page: UUID
        let item: UUID
    }
    private var checkedChildDrop: ChildDrop?
    private var checksumReport: OneDriveChecksumComparison?
    private var sharingReport: OneDriveSharingSummary?
    private var versionReport: (page: UUID, item: UUID, count: Int, incomplete: Bool)?
    private var mediaSummary: String?
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private(set) var page: OneDrivePage?
    private(set) var notice: String?
    private(set) var uploadProgress: BrowserViewController.StatusContextProgress?
    private(set) var isConnected = true
    private(set) var hasFailure = false
    private(set) var storageStatus: OneDriveStorageStatus?
    private(set) var hasPublicationActivity = false
    private(set) var activityUnavailable = false

    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    var isLoading: Bool { request?.task.isCancelled == false || draftCopy?.task.isCancelled == false }
    var canShowProperties: Bool { selected != nil && currentBrowser != nil && request == nil && draftCopy == nil && !hasFailure }
    var canCheckSharing: Bool {
        canShowProperties && isConnected && currentBrowser?.isActiveCommandPane == true
            && selected.map { page?.canCheckSharing($0) == true } == true
    }
    var canCheckMediaDetails: Bool {
        canShowProperties && isConnected && currentBrowser?.isActiveCommandPane == true
            && selected.map { page?.canCheckMediaDetails($0) == true } == true
    }
    var canCompareChecksum: Bool {
        canShowProperties && isConnected && currentBrowser?.isActiveCommandPane == true
            && selected.map { page?.canCompareChecksum($0) == true } == true
    }
    var checksumSummary: String? {
        switch checksumReport?.outcome {
        case .matches: "Checksums match"
        case .differentSize: "Different file size"
        case .differentChecksum: "Checksums differ"
        case nil: nil
        }
    }
    fileprivate var reportedVersionText: String? {
        guard let versionReport, versionReport.page == page?.id, versionReport.item == selected?.id else { return nil }
        if versionReport.count == 0 {
            return versionReport.incomplete ? "No earlier versions shown" : "No earlier versions reported"
        }
        return versionReport.count == 1 ? "1 earlier version shown" : "\(versionReport.count.formatted()) earlier versions shown"
    }
    fileprivate var hasSelectedItems: Bool { !listing.selectedSourceIndices.isEmpty }
    var canOpenInBrowser: Bool {
        canShowProperties && isConnected && currentBrowser?.isActiveCommandPane == true
            && selected.map { page?.canOpenInBrowser($0) == true } == true
    }
    var canOpenSelection: Bool {
        guard canShowProperties, let selected else { return false }
        if page?.folder.nameSearch != nil { return selected.containingPath != nil }
        return selected.isFolder || selected.canPreviewImage || snapshots.count < 8 && Self.canReadText(selected)
    }
    var canDownload: Bool {
        guard currentBrowser != nil, request == nil, draftCopy == nil, !hasFailure else { return false }
        if let selected { return selected.canDownload || selected.requiresDownloadStaging && downloadStagingDirectory != nil }
        return downloadGroup != nil
    }
    private var downloadStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }
    var canDownloadFolder: Bool {
        guard canShowProperties, isConnected, request == nil, draftCopy == nil, let selected,
              page?.canDownloadFolder(selected) == true, let browser = currentBrowser, browser.isActiveCommandPane,
              !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil else { return false }
        return RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
    }
    var canBrowseVersions: Bool {
        canShowProperties && currentBrowser?.isActiveCommandPane == true
            && selected.map { $0.canDownload || $0.requiresDownloadStaging } == true
    }
    var canCopyToLocalPane: Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return false }
        if canDownloadFolder, let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        guard canDownload else { return false }
        if let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        return !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty
    }
    var localPaneCopyTitle: String { selected?.isFolder == true ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }
    var canCheckStorage: Bool {
        isConnected && currentBrowser != nil && page != nil && page?.folder.nameSearch == nil && request == nil && draftCopy == nil && !hasFailure
    }
    var canFindNames: Bool { canCheckStorage && currentBrowser?.isActiveCommandPane == true }
    var canReviewActivity: Bool { canCheckStorage && publicationHistory != nil }
    var canCreateFolder: Bool { canReviewActivity && page?.canCreateFolder == true && currentBrowser?.isReadOnlyFileSession == false }
    var canCreateTextFile: Bool { canCreateFolder }
    var canUploadLocalFile: Bool { canCreateFolder }
    private var canReceiveLocalFolder: Bool { canCreateFolder && page?.canUploadFolder == true }
    var canUploadLocalFolder: Bool { canReceiveLocalFolder && currentBrowser?.isActiveCommandPane == true }
    var canDuplicateSelectedFile: Bool {
        guard canCreateFolder, selected?.canDuplicate == true, let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView) else { return false }
        return canPresent(in: window)
    }
    var canDuplicateSelectedFolder: Bool {
        guard canCreateFolder, let page, let selected, let browser = currentBrowser,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView) else { return false }
        return page.canDuplicateFolder(selected)
    }
    var canCopyEarlierVersion: Bool { canDuplicateSelectedFile }
    var canCopyEarlierVersionToOneDrivePane: Bool { !earlierVersionPaneDestinations.isEmpty }

    private var earlierVersionPaneDestinations: [CopyDestination] {
        guard AppFeatureAvailability.policy.edition == .development, canShowProperties, selected?.canDuplicate == true,
              let page, let browser = currentBrowser, browser.isActiveCommandPane, browser.hasFileCommandFocus,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window, allowingVersionPaneCopyVerification: true) else { return [] }
        return Self.copyDestinations(from: browser, in: window, accepting: { $0.canReceiveFileCopy(from: page) })
    }

    var canRestoreEarlierVersion: Bool {
        canDuplicateSelectedFile && selected?.canRestoreEarlierVersion == true
    }
    private var canReceiveConnectedCopy: Bool { canUploadLocalFile && request == nil }
    var copyToOneDrivePaneTitle: String { selected?.isFolder == true ? "Copy Folder to OneDrive Pane…" : "Copy to OneDrive Pane…" }

    var canCopyToOneDrivePane: Bool {
        guard canShowProperties, let selected, let page, selected.isFolder ? page.canDownloadFolder(selected) : selected.canCopyWithinOneDrive,
              let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return false }
        return !Self.copyDestinations(from: browser, in: window, accepting: {
            selected.isFolder ? $0.canReceiveFolderCopy(selected, from: page) : $0.canReceiveFileCopy(from: page)
        }).isEmpty
    }
    var moveToOneDrivePaneTitle: String { selected?.isFolder == true ? "Move Empty Folder to OneDrive Pane…" : "Move to OneDrive Pane…" }

    var canMoveToOneDrivePane: Bool {
        guard canRenameSelectedItem, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window)
        else { return false }
        return !Self.copyDestinations(from: browser, in: window, accepting: {
            selected.isFolder ? $0.canReceiveFolderMove(selected, from: page) : $0.canReceiveFileMove(selected, from: page)
        }).isEmpty
    }

    var canCopyToDropboxPane: Bool {
        guard canShowProperties, selected?.canCopyToDropbox == true, let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return false }
        return !DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true).isEmpty
    }
    var copyToNextcloudPaneTitle: String { selected?.isFolder == true ? "Copy Folder to Nextcloud Pane…" : "Copy to Nextcloud Pane…" }
    var canCopyToNextcloudPane: Bool {
        guard canShowProperties, let selected, let page,
              (selected.isFolder ? page.canDownloadFolder(selected) : selected.canCopyToNextcloud), let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: selected.isFolder).isEmpty
    }

    var copyToGoogleDrivePaneTitle: String {
        selected?.isFolder == true ? "Copy Folder to Google Drive Pane…" : "Copy to Google Drive Pane…"
    }

    var canCopyToGoogleDrivePane: Bool {
        guard canShowProperties, let selected, let page, page.folder.nameSearch == nil, !page.isIncomplete,
              selected.isFolder ? page.canDownloadFolder(selected) : selected.canDuplicate,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window)
        else { return false }
        return !GoogleDriveBrowserTabController.connectedCopyDestinations(from: browser, in: window).isEmpty
    }

    var selectedTextForPaneComparison: ConnectedTextComparisonSelection? {
        guard canShowProperties, let page, let selected, Self.canReadText(selected), let browser = currentBrowser else { return nil }
        return .init(name: selected.name, provider: "OneDrive", folderName: page.folder.name,
            isCurrent: listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.canShowProperties == true && self?.page?.id == page.id && self?.selected?.id == selected.id
            }, read: { [session] in try await session.readText(selected, in: page) },
            validate: { [session] in try await session.validateTextSelection(selected, in: page) })
    }
    private var selectedTrashableItems: [OneDriveItem] {
        guard canCreateFolder, let page, currentBrowser?.isActiveCommandPane == true else { return [] }
        return listing.selectedSourceIndices.compactMap { index -> OneDriveItem? in
            guard page.items.indices.contains(index) else { return nil }
            let item = page.items[index]
            return item.canRename ? item : nil
        }
    }
    var canMoveSelectedItemToTrash: Bool { !selectedTrashableItems.isEmpty }
    var canPasteLocalFile: Bool { canUploadLocalFile && currentBrowser?.canPasteLocalCopies == true }
    var canRenameSelectedItem: Bool {
        canCreateFolder && selected?.canRename == true && currentBrowser?.isActiveCommandPane == true
    }

    private var publicationHistory: OneDrivePublicationHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return publicationHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { OneDrivePublicationHistory(stateDirectory: $0) }
    }
    var canEditLocalCopy: Bool {
        guard canShowProperties, let browser = currentBrowser, browser.hasFileCommandFocus,
              !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView), let selected else { return false }
        return LocalTextEditorFeature.ordinaryEnabled && selected.canReadText
            && EditorOpeningSupport.supportsExplicitTextDraft(forFilename: selected.name)
    }

    private static func canReadText(_ item: OneDriveItem) -> Bool {
        item.canReadText && EditorOpeningSupport.key(forFilename: item.name).map(EditorOpeningSupport.extensions.contains) == true
    }

    private var selected: OneDriveItem? {
        guard let index = listing.selectedSourceIndex, let items = page?.items, items.indices.contains(index) else { return nil }
        return items[index]
    }

    private var currentBrowser: BrowserViewController? {
        guard let browser, !browser.isBrowserSuspended, browser.currentOneDriveTab === self,
              case .oneDrive(let location) = browser.location, location.connectionID == root.connectionID else { return nil }
        return browser
    }

    let savedConnectionID: UUID?

    func matchesSavedAccount(_ shortcut: OneDriveSavedSignIn.SavedShortcut, in vault: OneDriveSavedSignIn) async throws -> Bool {
        guard isConnected else { return false }
        let matches = try await session.matchesSavedAccount(shortcut, in: vault)
        return isConnected && matches
    }

    init(session: OneDriveSession, page: OneDrivePage, savedConnectionID: UUID? = nil) {
        self.session = session
        root = page.folder
        reconnectIdentity = page.reconnectIdentity
        self.savedConnectionID = savedConnectionID
        prepared = page
        super.init(frame: .zero)
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.setAccessibilityLabel("Files in the current OneDrive folder")
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.onRename = { [weak self] in self?.renameSelectedItem() }
        table.onTrash = { [weak self] in self?.moveSelectedItemToTrash() }
        table.onPermanentDelete = { [weak self] in self?.moveSelectedItemToTrash() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.nameClickRenameEnabled = { [weak self] in
            guard let self else { return false }
            return canRenameSelectedItem && currentBrowser?.settings.renamesSelectedNameOnClick == true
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
            self?.checksumReport = nil
            self?.sharingReport = nil
            self?.versionReport = nil
            self?.mediaSummary = nil
            self?.currentBrowser?.renderOneDriveStatus()
        }
        pin(listing, inside: self)
    }

    required init?(coder: NSCoder) { nil }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing,
            browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, isConnected, let page, page.folder.nameSearch == nil, let selected,
                      selected.canDownload || selected.isFolder && canDownloadFolder else { return nil }
                return .init(page: page.id, item: selected.id, name: selected.name, isFolder: selected.isFolder)
            }, selectedItems: { [weak self] in
                guard let self, isConnected, let page, page.folder.nameSearch == nil else { return [] }
                let rows = table.selectedRowIndexes.compactMap { row -> OneDriveItem? in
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
                return request == nil && draftCopy == nil && !hasFailure
            }, hasConnectedDestination: { [weak self] in
                guard let self, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
                if canCopyToGoogleDrivePane || canCopyToDropboxPane || canCopyToOneDrivePane || canCopyToNextcloudPane { return true }
                return table.numberOfSelectedRows > 1 && !DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true).isEmpty
            },
            submit: { [weak self] file, observed, publish in
                guard let self, let page, let selected, page.id == file.page, selected.id == file.item else { return false }
                read(message: "Copying to the local pane…", deliveringAfterStop: true,
                    { [session] current in
                        try await publish(current) { url, operations, roots, access, admit in
                            try await session.prepareDownload(selected, in: page, to: url, using: operations,
                                chosenCloudRoots: roots, retaining: access, observing: observed, confirming: admit)
                        }
                    }) { [weak self] result, _ in
                        if let status = CloudLocalFileDrag.status(result) { self?.notice = status }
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
                            notice = "Copying \(idx + 1) of \(chosen.count) to the local pane…"
                            browser.renderOneDriveStatus()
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
                    }) { [weak self] message, _ in self?.notice = message }
                return true
            })
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func attach(to browser: BrowserViewController, location: OneDriveFolderLocation) {
        self.browser = browser
        table.behavior = browser.settings.behavior
        InterfaceMetrics.setRowHeight(table, base: 25)
        let prepared = prepared
        self.prepared = nil
        if let prepared, prepared.folder == location { show(prepared) }
        else {
            page = nil
            hasPublicationActivity = false
            activityUnavailable = false
            listing.clear(whileLoading: isConnected ? .oneDrive(location) : nil)
            if isConnected { read({ [session] _ in try await session.list(location) }) { [weak self] page, _ in self?.show(page) } }
            else { browser.renderOneDriveStatus() }
        }
    }

    func leaveVisit() {
        localFileDrag.retire()
        checkedChildDrop = nil
        request?.task.cancel()
        draftCopy?.task.cancel()
        activityRead?.task.cancel()
    }

    func disconnect() -> Task<Void, Never> {
        localFileDrag.retire()
        let pending = request?.task
        pending?.cancel()
        let draft = draftCopy?.task
        draft?.cancel()
        let activity = activityRead?.task
        activity?.cancel()
        let documents = Array(snapshots.values)
        snapshots.removeAll()
        let comparison = versions.takeComparison()
        let raster = rasters.takeWindow()
        isConnected = false
        prepared = nil
        page = nil
        notice = nil
        uploadProgress = nil
        storageStatus = nil
        hasPublicationActivity = false
        activityUnavailable = false
        listing.clear()
        currentBrowser?.renderOneDriveStatus()
        browser?.refreshCloudStorageLocations()
        return Task { [session] in
            await session.disconnect()
            await pending?.value
            _ = await draft?.result
            await activity?.value
            for document in documents { await document.closeAndDrain() }
            await comparison?.closeAndDrain()
            await raster?.closeAndDrain()
        }
    }

    @objc func refresh() {
        guard let browser = currentBrowser, case .oneDrive(let location) = browser.location, isConnected else { return }
        read({ [session] _ in try await session.list(location) }) { [weak self] page, _ in self?.show(page) }
    }

    @objc func checkStorage() {
        guard canCheckStorage, let page, currentBrowser?.isActiveCommandPane == true else { return }
        read(message: "Checking OneDrive storage…", { [session] _ in try await session.checkStorage(in: page) }) { [weak self] report, _ in
            guard let self, self.page?.id == page.id else { return }
            storageStatus = report
        }
    }

    @objc func createFolder() { createItem(asFolder: true) }
    @objc func createTextFile() { createItem(asFolder: false) }

    private func createItem(asFolder: Bool) {
        guard (asFolder ? canCreateFolder : canCreateTextFile), let page, let history = publicationHistory, let browser = currentBrowser,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let title = asFolder ? "New OneDrive Folder" : "New OneDrive File"
        let initial = asFolder ? "Untitled Folder" : FilenamePrompt.newFileDefaultName
        let noun = asFolder ? "folder" : "file"
        read(message: "Creating a \(noun) in OneDrive…", deliveringAfterStop: !asFolder, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = "Create an empty \(noun) in “\(page.folder.name)”." + (asFolder ? "" : " " + FilenamePrompt.newFileInstructions)
                name = await NativeTextInputSheet(title: title, confirmTitle: asFolder ? "Create Folder" : "Create File",
                    message: message, initial: initial,
                    fieldLabel: asFolder ? "Folder name" : "File name") { entered in
                        OneDriveSession.acceptsName(entered) ? nil : "Enter a valid OneDrive \(noun) name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (OneDrivePublicationOutcome, OneDrivePage?)? }
            guard current(), browser.isActiveCommandPane, self.canPresent(in: window) else { throw OneDriveFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && self.canPresent(in: window) && self.page?.id == page.id
                    && !browser.isReadOnlyFileSession
            }
            let outcome = if asFolder { try await session.createFolder(named: name, in: page, history: history, confirming: admit) }
                else { try await session.createEmptyTextFile(named: name, in: page, history: history, confirming: admit) }
            let refreshed: OneDrivePage?
            if (outcome == .created || outcome == .createdWithLocalRecord), current() { refreshed = try? await session.list(page.folder) }
            else { refreshed = nil }
            return (outcome, refreshed)
        }) { [weak self] value, _ in
            if let (outcome, refreshed) = value {
                self?.present(outcome, refreshed: refreshed, success: asFolder ? "Folder created in OneDrive." : "File created in OneDrive.")
            }
        }
    }

    @objc func uploadLocalFile() { requestUpload() }

    @objc func uploadLocalFolder() { requestFolderUpload() }

    @discardableResult private func requestFolderUpload(offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard canUploadLocalFolder, let browser = currentBrowser, let page, let history = publicationHistory,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return false }
        let initialRoots = browser.chosenCloudRoots
        read(message: offer == nil ? "Choosing a local folder to upload…" : "Checking the dropped folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (OneDriveFolderUploadReport, OneDrivePage?, String)? in
                guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
                let selectedFolder = if let offer { offer.urls.first } else { await chooseLocalFolder(in: window) }
                guard let folder = selectedFolder else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && browser.isActiveCommandPane
                        && self.canPresent(in: window) && !browser.isReadOnlyFileSession
                        && offer?.isCurrent != false
                        && !KnownCloudLocation.contains(folder, including: initialRoots + browser.chosenCloudRoots)
                }
                guard admit() else { throw OneDriveFailure.localUploadUnavailable }
                let lease = try await FolderAccessLease.acquireWithoutMaterializing(folder)
                guard admit() else { throw OneDriveFailure.changed }
                let source = try await OneDriveUploadFolder.observe(lease.url, excluding: initialRoots + browser.chosenCloudRoots,
                    retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
                guard admit() else { throw OneDriveFailure.changed }
                guard let name = await CloudUploadPresentation.reviewFolder(source.name, names: source.fileNames, bytes: source.byteCount,
                    title: "Upload Folder to OneDrive", destination: "“\(page.folder.name)” in \(page.driveKind.label)",
                    in: browser, window: window, acceptsName: OneDriveSession.acceptsName) else { return nil }
                guard admit() else { throw OneDriveFailure.changed }
                notice = "Creating the new OneDrive folder…"
                browser.renderOneDriveStatus()
                let result = try await session.uploadLocalFolder(source, named: name, excluding: initialRoots + browser.chosenCloudRoots,
                    in: page, history: history, confirming: admit, reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        self.uploadProgress = .init(completed: completed, total: total)
                        self.notice = "Uploading \(completed + 1) of \(total) files to OneDrive…"
                        browser.renderOneDriveStatus()
                    })
                let created = result.folder == .created || result.folder == .createdWithLocalRecord
                let refreshed = created && admit() ? try? await session.list(page.folder) : nil
                return (result, refreshed, name)
            }) { [weak self] reply, _ in
                guard let self, let (result, refreshed, name) = reply else { return }
                presentFolderPublication(result, refreshed: refreshed, success: "Uploaded “\(name)” to OneDrive.",
                    emptySuccess: "Created “\(name)” in OneDrive.")
            }
        return true
    }

    private func chooseLocalFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadFolderForVerification }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
            message: "Choose an empty folder or one with up to eight nonempty local files of at most 4 MiB each.")
    }

    @objc func duplicateSelectedFolder() {
        guard canDuplicateSelectedFolder, let selected, let page, let history = publicationHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        read(selectedID: selected.id, message: "Checking the OneDrive folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (OneDriveFolderUploadReport, OneDrivePage?, String)? in
                guard let self, let browser, let window else { throw OneDriveFailure.changed }
                let admit: @MainActor @Sendable () -> Bool = {
                    current() && self.canPresent(in: window) && self.page?.id == page.id && !browser.isReadOnlyFileSession
                }
                guard admit() else { throw OneDriveFailure.changed }
                let source = try await session.prepareFolderDuplicate(selected, in: page)
                guard admit() else { throw OneDriveFailure.changed }
                let suggestion = source.name + " Copy"
                let initial = OneDriveSession.acceptsName(suggestion) ? suggestion : "Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
                    title: "Duplicate Folder in OneDrive", destination: "“\(page.folder.name)” in \(page.driveKind.label)",
                    in: browser, window: window, copying: true, acceptsName: OneDriveSession.acceptsName) else { return nil }
                guard admit() else { throw OneDriveFailure.changed }
                notice = "Copying the selected OneDrive folder…"
                browser.renderOneDriveStatus()
                let report = try await session.duplicateFolder(source, named: name, in: page, history: history,
                    confirming: admit, reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        self.uploadProgress = .init(completed: completed, total: total)
                        self.notice = "Copying \(completed + 1) of \(total) files in OneDrive…"
                        browser.renderOneDriveStatus()
                    })
                let created = report.folder == .created || report.folder == .createdWithLocalRecord
                let refreshed = created && admit() ? try? await session.list(page.folder) : nil
                return (report, refreshed, name)
            }) { [weak self] value, _ in
                guard let self, let (report, refreshed, name) = value else { return }
                let success = "Duplicated “\(name)” in OneDrive."
                presentFolderPublication(report, refreshed: refreshed, success: success, emptySuccess: success, copying: true)
            }
    }

    private func presentFolderPublication(_ result: OneDriveFolderUploadReport, refreshed: OneDrivePage?,
                                          success: String, emptySuccess: String, copying: Bool = false) {
        guard let files = result.files, files.total > 0 else {
            present(result.folder, refreshed: refreshed, success: emptySuccess)
            return
        }
        if let refreshed { show(refreshed) }
        let feedback = CloudUploadPresentation.message(for: files, reviewName: "OneDrive Activity", copying: copying)
        hasPublicationActivity = hasPublicationActivity || feedback.review
        notice = files.stop == nil ? success : "Folder created. " + feedback.message
    }

    @objc func duplicateSelectedFile() {
        guard canDuplicateSelectedFile, let selected, let page, let history = publicationHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let original = selected.name as NSString, ext = original.pathExtension
        let suggestion = original.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = OneDriveSession.acceptsRename(suggestion, from: selected.name) ? suggestion : "File Copy"
        read(selectedID: selected.id, message: "Preparing a OneDrive copy…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            let title = "Duplicate in OneDrive"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Create a new copy of “\(selected.name)” in this folder.", initial: initial, fieldLabel: "File name") {
                        OneDriveSession.acceptsRename($0, from: selected.name) ? nil : "Enter a different, valid name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (OneDrivePublicationOutcome, OneDrivePage?)? }
            guard current(), canPresent(in: window), self.page?.id == page.id else { throw OneDriveFailure.changed }
            notice = "Copying the selected OneDrive version…"
            browser.renderOneDriveStatus()
            let outcome = try await session.duplicateFile(selected, named: name, in: page, history: history) {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let verified = outcome == .created || outcome == .createdWithLocalRecord
            return (outcome, verified && current() ? try? await session.list(page.folder) : nil)
        }) { [weak self] value, _ in
            if let (outcome, refreshed) = value { self?.present(outcome, refreshed: refreshed, success: "Duplicated in OneDrive.") }
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    @objc func renameSelectedItem() {
        guard canRenameSelectedItem, let selected, let page, let history = publicationHistory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window, canPresent(in: window),
              !(window.firstResponder is NSTextView) else { return }
        if browser.operationNamePrompt == nil, table.selectedRow >= 0 {
            let started = inlineRename.begin(in: table, row: table.selectedRow, currentName: selected.name, isFolder: selected.isFolder) { [weak self] proposed in
                guard let self else { return }
                guard OneDriveSession.acceptsRename(proposed, from: selected.name) else {
                    self.notice = "Enter a valid name that differs by more than capitalization."
                    self.currentBrowser?.renderOneDriveStatus()
                    return
                }
                self.submitRename(selected, to: proposed, in: page, history: history, window: window)
            }
            if started { return }
        }
        read(selectedID: selected.id, message: "Preparing a OneDrive rename…", tracksRename: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let proposed: String?
            if let prompt = browser.operationNamePrompt { proposed = await prompt("Rename in OneDrive", selected.name) }
            else {
                let folder = page.folder.isRoot ? page.driveKind.label : "“\(page.folder.name)” in OneDrive"
                let type = selected.isFolder ? "folder" : "file"
                proposed = await NativeTextInputSheet(title: "Rename in OneDrive", confirmTitle: "Rename",
                    message: "Rename this \(type) in \(folder).", initial: selected.name,
                    fieldLabel: "Name in OneDrive") { name in
                        OneDriveSession.acceptsRename(name, from: selected.name)
                            ? nil : "Enter a valid name that differs by more than capitalization."
                    }.choose(in: window)
            }
            guard let proposed, !proposed.utf8.elementsEqual(selected.name.utf8) else {
                return nil as (OneDriveRenameOutcome, OneDrivePage?, String)?
            }
            guard current(), canPresent(in: window), self.page?.id == page.id else { throw OneDriveFailure.changed }
            notice = "Renaming in OneDrive…"
            browser.renderOneDriveStatus()
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let outcome = if selected.isFolder {
                try await session.renameFolder(selected, to: proposed, in: page, history: history, confirming: stillCurrent)
            } else {
                try await session.renameFile(selected, to: proposed, in: page, history: history, confirming: stillCurrent)
            }
            let renamed = outcome == .renamed || outcome == .renamedWithLocalRecord
            let refreshed = renamed && current() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, proposed)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed, proposed) = result else { return }
            if let refreshed {
                show(refreshed)
                if let index = refreshed.items.firstIndex(where: {
                    $0.name.utf8.elementsEqual(proposed.utf8) && $0.matchesRenamedItem(from: selected)
                }) {
                    listing.selectSourceIndex(index)
                }
            }
            switch outcome {
            case .renamed: notice = "Renamed in OneDrive." + (refreshed == nil ? " Refresh to see it." : "")
            case .renamedWithLocalRecord:
                hasPublicationActivity = true
                notice = "Renamed in OneDrive. A local record remains in Activity."
            case .changed: notice = OneDriveFailure.changed.userMessage
            case .nameInUse: notice = OneDriveFailure.nameInUse.userMessage
            case .needsReview, .stoppedWithLocalRecord:
                hasPublicationActivity = true
                notice = "Check OneDrive Activity for the rename."
            }
        }
    }

    private func submitRename(_ selected: OneDriveItem, to proposed: String, in page: OneDrivePage,
                              history: OneDrivePublicationHistory, window: NSWindow) {
        read(selectedID: selected.id, message: "Renaming in OneDrive…", tracksRename: true, deliveringAfterStop: true,
             { [weak self, weak window, session] current in
            guard let self, let window, current(), canPresent(in: window), self.page?.id == page.id else { throw OneDriveFailure.changed }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let outcome = if selected.isFolder {
                try await session.renameFolder(selected, to: proposed, in: page, history: history, confirming: stillCurrent)
            } else {
                try await session.renameFile(selected, to: proposed, in: page, history: history, confirming: stillCurrent)
            }
            let renamed = outcome == .renamed || outcome == .renamedWithLocalRecord
            let refreshed = renamed && current() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, proposed)
        }) { [weak self] result, _ in
            guard let self else { return }
            let (outcome, refreshed, proposed) = result
            if let refreshed {
                show(refreshed)
                if let index = refreshed.items.firstIndex(where: {
                    $0.name.utf8.elementsEqual(proposed.utf8) && $0.matchesRenamedItem(from: selected)
                }) {
                    listing.selectSourceIndex(index)
                }
            }
            switch outcome {
            case .renamed: notice = "Renamed to “\(proposed)”."
            case .renamedWithLocalRecord:
                hasPublicationActivity = true
                notice = "Renamed to “\(proposed)”. A local record remains in OneDrive Activity."
            case .changed: notice = OneDriveFailure.changed.userMessage
            case .nameInUse: notice = OneDriveFailure.nameInUse.userMessage
            case .needsReview, .stoppedWithLocalRecord:
                hasPublicationActivity = true
                notice = "Check OneDrive Activity for the rename."
            }
        }
    }

    var canReceiveExternalStagedFile: Bool { canUploadLocalFile }

    func uploadStagedExternalFiles(_ urls: [URL], into child: OneDriveItem? = nil, fromStagedTransfer: Bool = false) -> Bool {
        guard canUploadLocalFile, !urls.isEmpty else { return false }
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
        read(selectedID: items.first?.id, message: "Staging \(items.count) OneDrive file(s) for pCloud…", { [session] _ in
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
        let key = "onedrive:\(root.connectionID.uuidString):\(selected.id.uuidString):\(selected.modifiedAt?.timeIntervalSince1970 ?? 0)"
        read(selectedID: selected.id, message: "Preparing Quick Look for “\(selected.name)”…", { [session] _ in
            try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: selected.name) {
                try await session.readPreviewBytes(selected, in: page)
            }
        }) { [weak browser] url, _ in
            guard let browser else { return }
            browser.quickLook.previewStagedURL(url)
        }
    }

    var transferProviderID: String { "onedrive:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "OneDrive" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderOneDriveStatus()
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
            progress("Staging “\(item.name)” from OneDrive…")
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { [session] handle in
                try await session.streamDownload(item, in: page) { chunk in
                    try handle.write(contentsOf: chunk)
                }
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        guard fileCount > 0, !includesFolders, canUploadLocalFile else { return false }
        if let intoFolderRow {
            guard fileCount == 1, listing.loadedNameQuery.isEmpty, let page,
                  page.items.indices.contains(intoFolderRow),
                  page.canUploadIntoFolder(page.items[intoFolderRow]) else { return false }
        }
        return true
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        let child: OneDriveItem?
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

    @objc func moveSelectedItemToTrash() {
        let items = selectedTrashableItems
        guard !items.isEmpty, let page, let browser = currentBrowser, let history = publicationHistory,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window) else { return }
        let destination = "the OneDrive Recycle Bin"
        if items.count > 1 {
            let includesFolders = items.contains(where: \.isFolder)
            let label = "\(items.count) selected items"
            read(selectedID: nil, message: "Moving \(items.count) items to \(destination)…", deliveringAfterStop: true,
                 { [weak self, weak browser, weak window, session] current in
                guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
                guard await CloudTrashPresentation.confirm(file: label, destination: destination,
                    includesContents: includesFolders, from: browser, in: window)
                else { return nil as (Int, Int, OneDrivePage?)? }
                guard current(), canPresent(in: window), self.page?.id == page.id else { throw OneDriveFailure.changed }
                var moved = 0, failed = 0
                let confirm: @MainActor @Sendable () -> Bool = { current() && self.canPresent(in: window) }
                for item in items {
                    guard current() else { break }
                    notice = "Moving “\(item.name)” to \(destination) (\(moved + 1) of \(items.count))…"
                    browser.renderOneDriveStatus()
                    do {
                        let outcome = if item.isFolder {
                            try await session.moveFolderToRecycleBin(item, in: page, history: history, confirming: confirm)
                        } else {
                            try await session.moveFileToRecycleBin(item, in: page, history: history, confirming: confirm)
                        }
                        if case .moved = outcome { moved += 1 } else { failed += 1 }
                    } catch { failed += 1 }
                }
                let refreshed = moved > 0 && current() ? try? await session.list(page.folder) : nil
                return (moved, failed, refreshed)
            }) { [weak self] result, _ in
                guard let self, let (moved, failed, refreshed) = result else { return }
                if let refreshed { show(refreshed) }
                notice = failed == 0
                    ? "Moved \(moved) items to \(destination)."
                    : "Moved \(moved) of \(moved + failed) items to \(destination)."
            }
            return
        }
        guard let selected = items.first else { return }
        read(selectedID: selected.id, message: "Checking the selected OneDrive item…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            guard await CloudTrashPresentation.confirm(file: selected.name, destination: destination,
                includesContents: selected.isFolder, from: browser, in: window)
            else { return nil as (CloudFileTrashOutcome, OneDrivePage?)? }
            guard current(), canPresent(in: window), self.page?.id == page.id else { throw OneDriveFailure.changed }
            notice = "Moving to \(destination)…"
            browser.renderOneDriveStatus()
            let confirm: @MainActor @Sendable () -> Bool = {
                current() && self.canPresent(in: window) && self.page?.id == page.id
            }
            let outcome = if selected.isFolder {
                try await session.moveFolderToRecycleBin(selected, in: page, history: history, confirming: confirm)
            } else {
                try await session.moveFileToRecycleBin(selected, in: page, history: history, confirming: confirm)
            }
            if case .moved = outcome, current() { return (outcome, try? await session.list(page.folder)) }
            return (outcome, nil)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed) = result else { return }
            if let refreshed { show(refreshed) }
            let feedback = CloudTrashPresentation.message(outcome, destination: destination, provider: "OneDrive",
                refreshed: refreshed != nil, isFolder: selected.isFolder)
            hasPublicationActivity = hasPublicationActivity || feedback.review
            notice = feedback.text
        }
    }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let browser = currentBrowser, let offer = browser.captureLocalCopyOffer(upTo: CloudUploadGroupReport.maximumFiles) else { return }
        requestUpload(offer: offer)
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard canUploadLocalFile, page?.id == pageID, offer.isCurrent else { return false }
        return requestUpload(offer: offer)
    }

    private func checkedDrop(_ info: NSDraggingInfo) -> LocalFileDropSource? {
        guard canUploadLocalFile, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window), allowsCopyDrop(info),
              let source = BrowserDragDropController.captureLocalFileDropSource(info),
              (1...CloudUploadGroupReport.maximumFiles).contains(source.urls.count),
              !source.urls.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) }),
              !acceptedDrops.contains(source.key) else { return nil }
        if source.urls.contains(where: \.hasDirectoryPath), source.urls.count != 1 || !canReceiveLocalFolder { return nil }
        return source
    }

    private func allowsCopyDrop(_ info: NSDraggingInfo) -> Bool {
        BrowserDragDropController.operation(internalSource: false, sameFileSystem: false, modifiers: NSEvent.modifierFlags,
            allowed: info.draggingSourceOperationMask, controlAliases: table.behavior.controlAliasesEnabled) == .copy
    }

    private func validateDrop(_ info: NSDraggingInfo, into index: Int?) -> Bool {
        checkedChildDrop = nil
        if let remote = RemoteDownloadDrag.capture(info) {
            guard allowsCopyDrop(info) else { return false }
            guard let index else {
                return remote.allowsUniversalTransfer(to: self, intoFolderRow: nil)
            }
            guard listing.loadedNameQuery.isEmpty, let page, page.items.indices.contains(index),
                  remote.allowsUniversalTransfer(to: self, intoFolderRow: index) else { return false }
            checkedChildDrop = .init(source: .googleDrive(remote.token), page: page.id, item: page.items[index].id)
            return true
        }
        guard let source = checkedDrop(info) else { return false }
        guard let index else { return true }
        guard source.urls.count == 1, source.urls.first?.hasDirectoryPath == false,
              listing.loadedNameQuery.isEmpty, let page, page.items.indices.contains(index),
              page.canUploadIntoFolder(page.items[index]) else { return false }
        checkedChildDrop = .init(source: .local(source.key), page: page.id, item: page.items[index].id)
        return true
    }

    private func acceptDrop(_ info: NSDraggingInfo, into index: Int?) -> Bool {
        let proposal = checkedChildDrop
        checkedChildDrop = nil
        if let remote = RemoteDownloadDrag.capture(info) {
            guard allowsCopyDrop(info) else { return false }
            if let index {
                guard checkedDropChild(proposal, source: .googleDrive(remote.token), at: index) != nil else { return false }
            } else {
                guard proposal == nil else { return false }
            }
            return remote.admitUniversalTransfer(to: self, intoFolderRow: index) { [weak self] msg in
                self?.notice = msg
                self?.currentBrowser?.renderOneDriveStatus()
            }
        }
        guard let source = checkedDrop(info), let browser = currentBrowser else { return false }
        let child: OneDriveItem?
        if let index {
            guard let target = checkedDropChild(proposal, source: .local(source.key), at: index) else { return false }
            child = target
        } else {
            guard proposal == nil else { return false }
            child = nil
        }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        let accepted = source.urls.first?.hasDirectoryPath == true
            ? requestFolderUpload(offer: offer) : requestUpload(offer: offer, into: child)
        guard accepted else { return false }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    private func checkedDropChild(_ proposal: ChildDrop?, source: ChildDrop.Source, at index: Int) -> OneDriveItem? {
        guard let proposal, proposal.source == source, let page, proposal.page == page.id,
              page.items.indices.contains(index), page.items[index].id == proposal.item,
              listing.loadedNameQuery.isEmpty, page.canUploadIntoFolder(page.items[index]) else { return nil }
        return page.items[index]
    }

    @discardableResult private func requestUpload(offer: BrowserLocalCopyOffer? = nil, into child: OneDriveItem? = nil,
                                                  fromStagedTransfer: Bool = false) -> Bool {
        guard canUploadLocalFile, let page, let browser = currentBrowser, let history = publicationHistory,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window else { return false }
        let presentable = fromStagedTransfer
            ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
            : canPresent(in: window)
        guard presentable else { return false }
        if let child {
            guard offer?.urls.count == 1, listing.loadedNameQuery.isEmpty, page.canUploadIntoFolder(child) else { return false }
        }
        let initialRoots = browser.chosenCloudRoots
        typealias Outcome = CloudUploadPresentation.Result<OneDrivePublicationOutcome, OneDrivePage>
        read(message: "Preparing a OneDrive upload…", deliveringAfterStop: true, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            try offer?.requireCurrent()
            let chosen: [URL]?
            if let offer { chosen = offer.urls }
            else {
                chosen = await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose Files",
                    message: "Choose one local file up to 64 MiB, or up to eight files of 4 MiB each.", allowsMultiple: true)
            }
            guard let files = chosen else { return nil as Outcome? }
            guard (1...CloudUploadGroupReport.maximumFiles).contains(files.count), Set(files).count == files.count
            else { throw OneDriveFailure.invalidUploadGroup }
            let hasCurrentVisit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane
                    && (fromStagedTransfer ? (!browser.isBrowserSuspended && window.attachedSheet == nil) : self.canPresent(in: window))
                    && self.page?.id == page.id
                    && offer?.isCurrent != false
                    && (child == nil || self.listing.loadedNameQuery.isEmpty)
            }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                hasCurrentVisit() && !files.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) })
            }
            let allowsStagedFile = files.count == 1
            let selections = try await CloudUploadPresentation.observe(files, from: offer, in: browser,
                excluding: initialRoots, whileCurrent: hasCurrentVisit) { file, roots, access, observed, row in
                    try await OneDriveUploadSelection.observe(file, excluding: roots, retaining: access, matching: observed,
                        listedRow: row, allowsStagedFile: allowsStagedFile)
            }
            let destinationPath = child.map { (page.path.map(\.name) + [$0.name]).joined(separator: " › ") } ?? page.folder.name
            let destination = "“\(destinationPath)” in \(page.driveKind.label)"
            let connectionKey = "onedrive:" + (page.accountDisplayName ?? root.connectionID.uuidString)
            if selections.count > 1 {
                guard await CloudUploadPresentation.review(selections.map(\.name), bytes: selections.map(\.byteCount),
                    destination: destination, in: browser, window: window, connectionKey: connectionKey) else { return nil }
                try offer?.requireCurrent()
                guard canSubmit() else { throw OneDriveFailure.changed }
                let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                let report = try await session.uploadNewFiles(selections, excluding: roots, in: page, history: history,
                    confirming: canSubmit) { [weak self, weak browser] completed, total in
                    guard let self, let browser, canSubmit() else { return }
                    uploadProgress = .init(completed: completed, total: total)
                    notice = "Uploading \(completed + 1) of \(total) files to OneDrive…"
                    browser.renderOneDriveStatus()
                }
                let refreshed = report.verified > 0 && canSubmit() ? try? await session.list(page.folder) : nil
                return .group(report, refreshed)
            }
            guard let source = selections.first else { return nil }
            let hasConflict = child == nil && page.items.contains { $0.name.caseInsensitiveCompare(source.name) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: source.name,
                title: "Upload to OneDrive",
                detail: "Upload a new \(FileSizeText.string(Int64(source.byteCount))) copy to \(destination). Anyone with access to the folder may see the copy.",
                fieldLabel: "Name in OneDrive",
                confirmTitle: "Upload Copy",
                in: browser,
                window: window,
                connectionKey: connectionKey,
                hasConflict: hasConflict,
                acceptsName: OneDriveSession.acceptsName
            )
            guard let name else { return nil }
            try offer?.requireCurrent()
            guard canSubmit() else { throw OneDriveFailure.changed }
            notice = "Uploading a copy to OneDrive…"
            browser.renderOneDriveStatus()
            let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
            let outcome: OneDrivePublicationOutcome
            if let child {
                outcome = try await session.uploadNewFile(source, named: name, into: child, in: page,
                    excluding: roots, history: history, confirming: canSubmit)
            } else {
                outcome = try await session.uploadNewFile(source, named: name, in: page,
                    excluding: roots, history: history, confirming: canSubmit) { [weak self, weak browser] progress in
                        guard let self, let browser, canSubmit() else { return }
                        showCopyProgress(progress, in: browser)
                    }
            }
            let refreshed = (outcome == .created || outcome == .createdWithLocalRecord) && canSubmit()
                ? try? await session.list(page.folder) : nil
            return .single(outcome, refreshed)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .single(let outcome, let refreshed):
                let success = child.map { "Copy uploaded to “\($0.name)” in OneDrive." } ?? "Copy uploaded to OneDrive."
                present(outcome, refreshed: refreshed, success: success, offersRefresh: child == nil)
            case .group(let report, let refreshed):
                if let refreshed { show(refreshed) }
                let status = CloudUploadPresentation.message(for: report, reviewName: "OneDrive Activity")
                hasPublicationActivity = hasPublicationActivity || status.review
                notice = status.message
            }
        }
        return true
    }

    private func present(_ outcome: OneDrivePublicationOutcome, refreshed: OneDrivePage?, success: String, offersRefresh: Bool = true) {
        if let refreshed { show(refreshed) }
        switch outcome {
        case .created: notice = success + (refreshed == nil && offersRefresh ? " Refresh to see it." : "")
        case .createdWithLocalRecord:
            hasPublicationActivity = true
            notice = success + " A local record remains in OneDrive Activity."
        case .nameInUse: notice = OneDriveFailure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord:
            hasPublicationActivity = true
            notice = "Check OneDrive Activity before trying this name again."
        }
    }

    private func showCopyProgress(_ progress: OneDriveStagedUploadProgress, in browser: BrowserViewController) {
        switch progress {
        case .receiving(let received, let total):
            uploadProgress = .init(completed: received, total: total)
            notice = "Reading the checked OneDrive file…"
        case .transmitting(let uploaded, let total):
            uploadProgress = .init(completed: uploaded, total: total)
            notice = "Uploading a copy to OneDrive…"
        case .verifying(let total):
            uploadProgress = .init(completed: total, total: total)
            notice = "Verifying the OneDrive copy…"
        }
        browser.renderOneDriveStatus()
    }

    typealias CopyDestination = CloudPaneCopyDestination<OneDrivePage>

    static func copyDestinations(from browser: BrowserViewController, in window: NSWindow,
                                 accepting accepts: (OneDrivePage) -> Bool = { _ in true }) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentOneDriveTab, receiver.canReceiveConnectedCopy, let page = receiver.page,
                  accepts(page) else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    static func copyReceiver(_ destination: CopyDestination, from browser: BrowserViewController, in window: NSWindow) -> OneDriveTabController? {
        guard let peer = destination.currentBrowser(from: browser, in: window), let receiver = peer.currentOneDriveTab,
              receiver.page?.id == destination.page.id, receiver.canReceiveConnectedCopy else { return nil }
        return receiver
    }

    func receiveConnectedCopy(_ source: OneDriveConnectedCopy, named name: String, in expected: OneDrivePage,
                              into child: OneDriveItem? = nil,
                              whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let message = if let child { "Copied to “\(child.name)” in OneDrive." }
            else if case .oneDrive = source { "Copied to the OneDrive pane." }
            else { "Copied from \(source.providerName) to OneDrive." }
        return try await receivePanePublication(in: expected, status: "Receiving a copy from \(source.providerName)…",
            whileSourceIsCurrent: whileSourceIsCurrent, refreshes: { $0 == .created || $0 == .createdWithLocalRecord },
            settling: { [weak self] outcome, refreshed in
                self?.present(outcome, refreshed: refreshed, success: message, offersRefresh: child == nil)
            },
            publishing: { [weak self] session, history, current in
                try await session.copyFromConnectedFolder(source, named: name, in: expected, into: child, history: history, progress: { progress in
                    guard let self, let browser = self.currentBrowser, current() else { return }
                    self.showCopyProgress(progress, in: browser)
                }, confirming: current)
            })
    }

    func receiveNextcloudFolderCopy(_ source: NextcloudOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveFolderUploadReport {
        try await receiveFolderCopy(from: "Nextcloud", in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current, progress in
            try await session.copyFolderFromNextcloud(source, named: name, in: expected, history: history, confirming: current, reporting: progress)
        }
    }

    func receiveGoogleDriveFolderCopy(_ source: GoogleDriveOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveFolderUploadReport {
        try await receiveFolderCopy(from: "Google Drive", in: expected, includesSubfolders: source.containsSubfolders,
            whileSourceIsCurrent: whileSourceIsCurrent) {
            session, history, current, progress in
            try await session.copyFolderFromGoogleDrive(source, named: name, in: expected, history: history, confirming: current, reporting: progress)
        }
    }

    private func receiveFolderCopy(from provider: String, in expected: OneDrivePage, includesSubfolders: Bool = false,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        publishing copy: @escaping (OneDriveSession, OneDrivePublicationHistory,
            @escaping @MainActor @Sendable () -> Bool, @escaping @MainActor @Sendable (Int, Int) -> Void)
            async throws -> OneDriveFolderUploadReport) async throws -> OneDriveFolderUploadReport {
        guard expected.canUploadFolder else { throw OneDriveFailure.changesUnavailable }
        return try await receivePanePublication(in: expected, status: "Receiving a folder from \(provider)…",
            whileSourceIsCurrent: whileSourceIsCurrent, refreshes: { $0.folder == .created || $0.folder == .createdWithLocalRecord },
            settling: { [weak self] report, refreshed in
                guard let self else { return }
                if let refreshed { show(refreshed) }
                let feedback = Self.folderCopyFeedback(report)
                hasPublicationActivity = hasPublicationActivity || feedback.review
                notice = feedback.message
            }, publishing: { [weak self] session, history, current in
                try await copy(session, history, current) { completed, total in
                    guard let self, current() else { return }
                    self.uploadProgress = .init(completed: completed, total: total)
                    self.notice = "Copying \(includesSubfolders ? "item" : "file") \(completed + 1) of \(total) to OneDrive…"
                    self.currentBrowser?.renderOneDriveStatus()
                }
            })
    }

    static func folderCopyFeedback(_ report: OneDriveFolderUploadReport) -> (message: String, review: Bool) {
        switch report.folder {
        case .created:
            guard let files = report.files, files.stop != nil else { return ("Copied the folder to OneDrive.", false) }
            let feedback = CloudUploadPresentation.message(for: files, reviewName: "OneDrive Activity", copying: true)
            return ("Folder created. " + feedback.message, feedback.review)
        case .createdWithLocalRecord: return ("Folder created. A local record remains in OneDrive Activity.", true)
        case .nameInUse: return (OneDriveFailure.nameInUse.userMessage, false)
        case .needsReview, .stoppedWithLocalRecord:
            return ("Check OneDrive Activity before trying this folder copy again.", true)
        }
    }

    /// The destination owns the transfer through Stop, navigation, disconnect and Quit.
    private func receivePanePublication<Outcome: Sendable>(in expected: OneDrivePage, status: String,
        stopped: String = "Copy stopped. OneDrive Activity can check any unconfirmed request.",
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool, refreshes: @escaping (Outcome) -> Bool,
        settling: @escaping (Outcome, OneDrivePage?) -> Void,
        publishing submit: @escaping (OneDriveSession, OneDrivePublicationHistory, @escaping @MainActor @Sendable () -> Bool)
            async throws -> Outcome) async throws -> Outcome {
        guard canReceiveConnectedCopy, let history = publicationHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window), page?.id == expected.id,
              whileSourceIsCurrent() else { throw OneDriveFailure.changed }
        activityRead?.task.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let ownsDestination: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, currentBrowser === browser, request?.id == id,
                  browser.activeID == tab, browser.locationVisitID == visit, browser.viewIfLoaded?.window === window,
                  !browser.isReadOnlyFileSession, page?.id == expected.id else { return false }
            return true
        }
        let transfer = Task { [weak self, weak window, session] in
            let outcome = try await submit(session, history) {
                guard let self, let window else { return false }
                return !Task.isCancelled && ownsDestination() && self.canPresent(in: window) && whileSourceIsCurrent()
            }
            let refreshed = refreshes(outcome) && !Task.isCancelled && ownsDestination() ? try? await session.list(expected.folder) : nil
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
            case .success(let result): settling(result.0, result.1)
            case .failure(let error):
                notice = if error is CancellationError { stopped }
                    else if let issue = error as? DropboxFailure { issue.userMessage }
                    else if let issue = error as? WebDAVFailure { issue.userMessage }
                    else if let issue = error as? GoogleDriveFailure { issue.userMessage }
                    else if let issue = error as? FileOperationFailure { issue.userMessage }
                    else { (error as? OneDriveFailure ?? .unavailable).userMessage }
            }
            browser.renderOneDriveStatus()
            checkLocalActivity()
        }
        request = (id, drain, false)
        uploadProgress = nil
        notice = status
        browser.renderOneDriveStatus()
        return try await withTaskCancellationHandler { try await transfer.value.0 } onCancel: { transfer.cancel() }
    }

    @objc func moveToOneDrivePane() {
        guard canMoveToOneDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let folder = selected.isFolder
        let title = folder ? "Move Empty Folder to OneDrive Pane" : "Move to OneDrive Pane"
        let destinations = Self.copyDestinations(from: browser, in: window) {
            folder ? $0.canReceiveFolderMove(selected, from: page) : $0.canReceiveFileMove(selected, from: page)
        }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Preparing a OneDrive move…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (OneDriveMoveOutcome, OneDrivePage?)? in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            let stillSelected: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && self.canPresent(in: window) && !browser.isReadOnlyFileSession
            }
            guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard stillSelected(), Self.copyReceiver(destination, from: browser, in: window) != nil else { throw OneDriveFailure.changed }
            let alert = NSAlert()
            alert.messageText = folder ? "Move Empty Folder to OneDrive Pane?" : "Move File to OneDrive Pane?"
            let checks = folder ? "Traverse checks that the folder is empty and unshared before moving." : "Traverse checks sharing before moving."
            alert.informativeText = "Move “\(selected.name)” to \(destination.title) under the same name. \(checks) OneDrive manages access at the destination."
            alert.addButton(withTitle: folder ? "Move Empty Folder" : "Move File")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            let answer = await withTaskCancellationHandler {
                await alert.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
                }
            }
            guard answer == .alertFirstButtonReturn else { return nil }
            guard stillSelected(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else {
                throw OneDriveFailure.changed
            }
            notice = "Moving in OneDrive…"
            browser.renderOneDriveStatus()
            let outcome: OneDriveMoveOutcome = try await receiver.receivePanePublication(in: destination.page,
                status: "Receiving a moved OneDrive item…", stopped: "Move stopped. Check OneDrive Activity for an unconfirmed request.",
                whileSourceIsCurrent: stillSelected, refreshes: { $0 == .moved || $0 == .movedWithLocalRecord },
                settling: { [weak receiver] result, refreshed in receiver?.presentMove(result, refreshed: refreshed) },
                publishing: { receivingSession, history, current in
                    if folder {
                        return try await session.moveEmptyFolder(selected, in: page, to: receivingSession, in: destination.page,
                            history: history, confirming: current)
                    }
                    return try await session.moveFile(selected, in: page, to: receivingSession, in: destination.page,
                        history: history, confirming: current)
                })
            let moved = outcome == .moved || outcome == .movedWithLocalRecord
            return (outcome, moved && current() ? try? await session.list(page.folder) : nil)
        }) { [weak self] result, _ in
            if let (outcome, refreshed) = result { self?.presentMove(outcome, refreshed: refreshed) }
        }
    }

    private func presentMove(_ outcome: OneDriveMoveOutcome, refreshed: OneDrivePage?) {
        if let refreshed { show(refreshed) }
        notice = switch outcome {
        case .moved: "Moved in OneDrive." + (refreshed == nil ? " Refresh to see the change." : "")
        case .movedWithLocalRecord: "Moved in OneDrive. A local record remains in OneDrive Activity."
        case .changed: OneDriveFailure.changed.userMessage
        case .nameInUse: OneDriveFailure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord: "Check OneDrive Activity before trying this move again."
        }
        if [.movedWithLocalRecord, .needsReview, .stoppedWithLocalRecord].contains(outcome) { hasPublicationActivity = true }
    }

    @objc func copyToOneDrivePane() {
        _ = beginCopyToOneDrivePane()
    }

    private func oneDriveCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: OneDriveTabController)
        -> CopyDestination? {
        guard localFileDrag.isCurrent(source), canCopyToOneDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return nil }
        return Self.copyDestinations(from: browser, in: window, accepting: {
            selected.isFolder ? $0.canReceiveFolderCopy(selected, from: page) : $0.canReceiveFileCopy(from: page)
        }).first { Self.copyReceiver($0, from: browser, in: window) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        oneDriveCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        guard let destination = oneDriveCopyDestination(source, in: receiver) else { return false }
        return beginCopyToOneDrivePane(dropping: destination)
    }

    private func beginCopyToOneDrivePane(dropping into: CopyDestination? = nil) -> Bool {
        guard canCopyToOneDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        if selected.isFolder {
            copyFolderBetweenOneDrivePanes(selected, in: page, from: browser, window: window, dropping: into)
            return true
        }
        let title = "Copy to OneDrive Pane"
        let destinations = into.map { [$0] } ?? Self.copyDestinations(from: browser, in: window, accepting: { $0.canReceiveFileCopy(from: page) })
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Preparing a OneDrive pane copy…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            let stillSelected: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && self.canPresent(in: window) && !browser.isReadOnlyFileSession
            }
            guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard stillSelected(), Self.copyReceiver(destination, from: browser, in: window) != nil else { throw OneDriveFailure.changed }
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(selected.name) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: selected.name,
                title: title,
                detail: "Copy the contents of “\(selected.name)” to \(destination.title) using an unused name. The original stays in place.",
                fieldLabel: "Name in OneDrive",
                confirmTitle: "Create Copy",
                in: browser,
                window: window,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid OneDrive filename.",
                acceptsName: OneDriveSession.acceptsName
            )
            guard let name else { return nil }
            guard stillSelected(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else {
                throw OneDriveFailure.changed
            }
            let source = try await session.oneDrivePaneCopySource(selected, in: page)
            guard stillSelected(), Self.copyReceiver(destination, from: browser, in: window) === receiver else {
                throw OneDriveFailure.changed
            }
            notice = "Copying to the OneDrive pane…"
            browser.renderOneDriveStatus()
            let outcome = try await receiver.receiveConnectedCopy(.oneDrive(source), named: name, in: destination.page,
                whileSourceIsCurrent: stillSelected)
            return switch outcome {
            case .created, .createdWithLocalRecord: "Copied to the OneDrive pane."
            case .nameInUse: OneDriveFailure.nameInUse.userMessage
            case .needsReview, .stoppedWithLocalRecord: "Check the receiving pane’s OneDrive Activity before trying this name again."
            }
        }) { [weak self] message, _ in self?.notice = message }
        return true
    }

    private func copyFolderBetweenOneDrivePanes(_ item: OneDriveItem, in page: OneDrivePage,
        from browser: BrowserViewController, window: NSWindow, dropping into: CopyDestination? = nil) {
        let destinations = into.map { [$0] } ?? Self.copyDestinations(from: browser, in: window, accepting: { $0.canReceiveFolderCopy(item, from: page) })
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(selectedID: item.id, message: "Checking the OneDrive folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let maySend: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && selection() && !browser.isReadOnlyFileSession && canPresent(in: window)
            }
            let title = "Copy Folder to OneDrive Pane"
            guard maySend(), let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard maySend(), Self.copyReceiver(destination, from: browser, in: window) != nil else { throw OneDriveFailure.changed }
            let source = try await session.oneDriveFolderPaneCopySource(item, in: page, to: destination.page)
            guard maySend() else { throw OneDriveFailure.changed }
            let initial = OneDriveSession.acceptsName(source.name) ? source.name : "OneDrive Folder Copy"
            guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
                title: title, destination: destination.title, in: browser, window: window, copying: true,
                acceptsName: OneDriveSession.acceptsName) else { return nil }
            guard maySend(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else { throw OneDriveFailure.changed }
            let report = try await receiver.receiveFolderCopy(from: "OneDrive", in: destination.page, whileSourceIsCurrent: maySend) {
                session, history, current, progress in
                try await session.copyFolderBetweenOneDrivePanes(source, named: name, in: destination.page, history: history,
                    confirming: current, reporting: progress)
            }
            return Self.folderCopyFeedback(report).message
        }) { [weak self] message, _ in self?.notice = message }
    }

    @objc func copyToDropboxPane() {
        _ = beginCopyToDropboxPane()
    }

    private func dropboxCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: DropboxTabController)
        -> DropboxTabController.CopyDestination? {
        guard localFileDrag.isCurrent(source), let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, !browser.isReadOnlyFileSession, canPresent(in: window) else { return nil }
        let items = source.items.compactMap { dragItem in page.items.first { $0.id == dragItem.item && $0.canCopyToDropbox } }
        guard items.count == source.items.count, !items.isEmpty else { return nil }
        return DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true)
            .first { DropboxTabController.copyReceiver($0, from: browser, in: window, includingPersonalFiles: true) === receiver }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        dropboxCopyDestination(source, in: receiver) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        guard let destination = dropboxCopyDestination(source, in: receiver) else { return false }
        if source.items.count > 1 {
            return beginBatchCopyToDropboxPane(source.items, dropping: destination)
        }
        return beginCopyToDropboxPane(dropping: destination)
    }

    private func beginBatchCopyToDropboxPane(_ dragItems: [CloudLocalFileDrag.Item],
                                             dropping destination: DropboxTabController.CopyDestination) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let items = dragItems.compactMap { d in page.items.first { $0.id == d.item && $0.canCopyToDropbox } }
        guard items.count == dragItems.count, !items.isEmpty else { return false }
        read(message: "Copying \(items.count) files to Dropbox…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            var copied = 0
            for (idx, item) in items.enumerated() {
                guard current(), canPresent(in: window),
                      let receiver = DropboxTabController.copyReceiver(destination, from: browser, in: window, includingPersonalFiles: true),
                      let targetPage = receiver.page else { break }
                uploadProgress = .init(completed: idx, total: items.count)
                notice = "Copying \(idx + 1) of \(items.count) to Dropbox…"
                browser.renderOneDriveStatus()
                let initial = DropboxSession.acceptsNewName(item.name, kind: .uploadedFile) ? item.name : "OneDrive Copy"
                let hasConflict = targetPage.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
                guard let name = await CloudUploadPresentation.resolveSingleUploadName(
                    suggestedName: initial, title: "Copy to Dropbox",
                    detail: "Copy \(item.name) to \(destination.title).",
                    fieldLabel: "Name in Dropbox", confirmTitle: "Create Copy",
                    in: browser, window: window, hasConflict: hasConflict,
                    invalidNameMessage: "Enter a valid Dropbox filename.",
                    acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }) else { continue }
                let source = try await session.dropboxCopySource(item, in: page)
                let outcome = try await receiver.receiveOneDriveCopy(source, named: name, in: targetPage, whileSourceIsCurrent: current)
                if case .created = outcome { copied += 1 }
                else if case .createdWithLocalRecord = outcome { copied += 1 }
            }
            uploadProgress = nil
            return copied == items.count ? "Copied \(copied) files to Dropbox." : "Copied \(copied) of \(items.count) files to Dropbox."
        }) { [weak self] message, _ in self?.notice = message }
        return true
    }

    private func beginCopyToDropboxPane(dropping into: DropboxTabController.CopyDestination? = nil) -> Bool {
        guard canCopyToDropboxPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let destinations = into.map { [$0] } ?? DropboxTabController.copyDestinations(from: browser, in: window, includingPersonalFiles: true)
        guard !destinations.isEmpty else { return false }
        read(selectedID: selected.id, message: "Preparing a copy to Dropbox…",
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            guard let destination = await DropboxTabController.CopyDestination.choose(destinations, title: "Copy to Dropbox", in: window)
            else { return nil as String? }
            guard current(), canPresent(in: window),
                  DropboxTabController.copyReceiver(destination, from: browser, in: window, includingPersonalFiles: true) != nil else {
                return "The receiving Dropbox folder changed. Choose it again."
            }
            let initial = DropboxSession.acceptsNewName(selected.name, kind: .uploadedFile) ? selected.name : "OneDrive Copy"
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: "Copy to Dropbox",
                detail: "Copy \(selected.name) to \(destination.title). Anyone with access to that folder may see the copy.",
                fieldLabel: "Name in Dropbox",
                confirmTitle: "Create Copy",
                in: browser,
                window: window,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid Dropbox filename.",
                acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }
            )
            guard let name else { return nil }
            guard current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            let source = try await session.dropboxCopySource(selected, in: page)
            guard current(), canPresent(in: window),
                  let receiver = DropboxTabController.copyReceiver(destination, from: browser, in: window, includingPersonalFiles: true) else {
                return "The receiving Dropbox folder changed. Choose it again."
            }
            notice = "Copying from OneDrive to Dropbox…"
            browser.renderOneDriveStatus()
            do {
                let outcome = try await receiver.receiveOneDriveCopy(source, named: name, in: destination.page,
                    whileSourceIsCurrent: current)
                return switch outcome {
                case .created: "Copied to Dropbox."
                case .createdWithLocalRecord: "Copied to Dropbox. A local record remains in Dropbox Activity."
                case .nameInUse: DropboxFailure.nameInUse.userMessage
                case .needsReview, .refusedWithLocalRecord: "Check Dropbox Activity before trying this copy again."
                }
            } catch let issue as DropboxFailure { return issue.userMessage }
        }) { [weak self] message, _ in
            self?.notice = message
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
        guard canCopyToNextcloudPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        if selected.isFolder {
            copyFolderToNextcloudPane(selected, in: page, from: browser, window: window, dropping: into)
            return true
        }
        let destinations = into.map { [$0] } ?? WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window)
        read(selectedID: selected.id, message: "Preparing a copy to Nextcloud…",
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current(), canPresent(in: window) else { throw OneDriveFailure.changed }
            let title = "Copy to Nextcloud"
            guard let destination = await WebDAVTabController.CopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard current(), canPresent(in: window), WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window) != nil
            else { throw WebDAVFailure.changed }
            let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "OneDrive Copy"
            let hasConflict = destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: "Copy the contents of “\(selected.name)” to \(destination.title) using an unused name.",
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
                  let receiver = WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window) else {
                return "The receiving Nextcloud folder changed. Choose it again."
            }
            let source = try await session.nextcloudCopySource(selected, in: page)
            notice = "Copying from OneDrive to Nextcloud…"
            browser.renderOneDriveStatus()
            do {
                let outcome = try await receiver.receiveOneDriveCopy(source, named: name, in: destination.page) {
                    current() && self.canPresent(in: window)
                }
                return WebDAVTabController.paneCopyMessage(outcome, from: "OneDrive")
            } catch let issue as WebDAVFailure { return issue.userMessage }
        }) { [weak self] message, _ in self?.notice = message }
        return true
    }

    private func copyFolderToNextcloudPane(_ item: OneDriveItem, in page: OneDrivePage,
                                           from browser: BrowserViewController, window: NSWindow,
                                           dropping into: WebDAVTabController.CopyDestination? = nil) {
        let destinations = into.map { [$0] } ?? WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringFolder: true)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(selectedID: item.id, message: "Checking the OneDrive folder…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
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
        }) { [weak self] message, _ in self?.notice = message }
    }

    @objc func copyToGoogleDrivePane() {
        _ = beginCopyToGoogleDrivePane()
    }

    private func googleDriveCopyDestination(_ source: CloudLocalFileDrag.Selection, in receiver: GoogleDriveBrowserTabController,
        into child: GoogleDriveSelectedItem?)
        -> GoogleDriveBrowserTabController.ConnectedCopyDestination? {
        guard localFileDrag.isCurrent(source), canCopyToGoogleDrivePane, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return nil }
        return GoogleDriveBrowserTabController.connectedCopyDestinations(from: browser, in: window)
            .first { destination in
                child.map(destination.page.allowsConnectedDropIntoFolder) != false
                    && GoogleDriveBrowserTabController.connectedCopyReceiver(destination, from: browser, in: window) === receiver
            }
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: GoogleDriveBrowserTabController,
                          into child: GoogleDriveSelectedItem? = nil) -> Bool {
        googleDriveCopyDestination(source, in: receiver, into: child) != nil
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: GoogleDriveBrowserTabController,
                         into child: GoogleDriveSelectedItem? = nil) -> Bool {
        guard let destination = googleDriveCopyDestination(source, in: receiver, into: child) else { return false }
        return beginCopyToGoogleDrivePane(dropping: destination, child: child)
    }

    private func beginCopyToGoogleDrivePane(dropping into: GoogleDriveBrowserTabController.ConnectedCopyDestination? = nil,
                                           child: GoogleDriveSelectedItem? = nil) -> Bool {
        guard canCopyToGoogleDrivePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        typealias Receiver = GoogleDriveBrowserTabController
        let title = selected.isFolder ? "Copy Folder to Google Drive Pane" : "Copy to Google Drive Pane"
        let targets = into.map { [$0] } ?? Receiver.connectedCopyDestinations(from: browser, in: window)
        read(selectedID: selected.id, message: "Checking the OneDrive selection…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let present: @MainActor @Sendable () -> Bool = {
                current() && selection() && !browser.isReadOnlyFileSession && self.canPresent(in: window)
            }
            guard present() else { throw OneDriveFailure.changed }
            guard let destination = await Receiver.ConnectedCopyDestination.choose(targets, title: title, in: window) else { return nil }
            guard present(), Receiver.connectedCopyReceiver(destination, from: browser, in: window) != nil
            else { throw GoogleDriveFailure.changed }
            do {
                let source = try await session.googleDriveCopySource(selected, in: page, to: destination.page, into: child, confirming: present)
                guard present() else { throw OneDriveFailure.changed }
                let initial = GoogleDriveCopyHistory.validName(source.name) ? source.name : (source.isFolder ? "OneDrive Folder" : "OneDrive Copy")
                let location = child.map { destination.title + " › " + GoogleDriveFolderLocation.visibleName($0.name) } ?? destination.title
                let name: String?
                if source.isFolder {
                    name = await CloudUploadPresentation.reviewFolder(initial, names: source.itemNames, bytes: source.byteCount,
                        title: title, destination: destination.title, in: browser, window: window, copying: true,
                        sharingNotice: "The copy uses the destination folder’s sharing settings.",
                        includesSubfolders: source.containsSubfolders, acceptsName: GoogleDriveCopyHistory.validName)
                } else {
                    let hasConflict = child == nil && destination.page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
                    name = await CloudUploadPresentation.resolveSingleUploadName(
                        suggestedName: initial,
                        title: title,
                        detail: "Create a copy in \(location). The copy uses the destination folder’s sharing settings.",
                        fieldLabel: "Name in Google Drive",
                        confirmTitle: "Create Copy",
                        in: browser,
                        window: window,
                        hasConflict: hasConflict,
                        invalidNameMessage: "Enter a valid Google Drive filename.",
                        acceptsName: GoogleDriveCopyHistory.validName
                    )
                }
                guard let name else { return nil }
                guard present(), let receiver = Receiver.connectedCopyReceiver(destination, from: browser, in: window)
                else { throw GoogleDriveFailure.changed }
                notice = source.isFolder ? "Copying the folder to Google Drive…" : "Copying the file to Google Drive…"
                browser.renderOneDriveStatus()
                return try await receiver.receiveOneDriveCopy(source, named: name, in: destination.page, into: child,
                    whileSourceIsCurrent: present)
            } catch let failure as GoogleDriveFailure { return failure.userMessage }
        }) { [weak self] message, _ in self?.notice = message }
        return true
    }

    private struct ActivityResult {
        let hasRecords: Bool
        let message: String?
        var refreshed: OneDrivePage?
    }

    @objc func reviewActivity() {
        guard canReviewActivity, let page, let history = publicationHistory, let browser = currentBrowser,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        read(message: "Opening OneDrive Activity…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> ActivityResult in
            let records = try await session.pendingPublications(in: page, history: history)
            guard let self, let browser, let window, current(), self.canPresent(in: window), browser.isActiveCommandPane
            else { throw OneDriveFailure.changed }
            if records.isEmpty { return .init(hasRecords: false, message: "There are no locally recorded OneDrive requests.") }
            let chosen = await CloudActivitySheet.choose(title: "OneDrive Activity", names: records.map(\.title), in: window)
            guard let chosen, current(), browser.isActiveCommandPane, self.canPresent(in: window) else {
                return .init(hasRecords: true, message: nil)
            }
            let record = records[chosen.index]
            if chosen.action == .clear {
                try await session.clearPublication(record, in: page, history: history)
                return .init(hasRecords: records.count > 1, message: "Local record cleared.")
            }
            let state = try await session.checkPublication(record, in: page, history: history)
            let editedCopy = record.editedCopyName.map { "“\($0)”" } ?? "The edited copy"
            let message = switch state {
            case .folderVisible: "A folder currently uses this name."
            case .matchingFileVisible: "The current file matches the recorded copy."
            case .differentItemVisible: "A different item currently uses this name."
            case .nameVacant: "The name is currently available."
            case .originalFileVisible: "The same file remains under its original name."
            case .renamedFileVisible: "The same file now uses the requested name."
            case .originalFolderVisible: "The same folder remains under its original name."
            case .renamedFolderVisible: "The same folder now uses the requested name."
            case .trashSourceAbsent: "The recorded item is no longer visible. Check the OneDrive Recycle Bin."
            case .trashReportedDeleted: "OneDrive reports that this item was deleted."
            case .trashUnconfirmed: "The recorded item’s location could not be verified."
            case .renameUncertain: "The item’s current name or version couldn’t be verified."
            case .moveSourceVisible: "The same item is currently in its original folder."
            case .movedFileVisible: "The checked file is currently in the requested folder."
            case .movedFolderVisible: "The checked empty folder is currently in the requested folder."
            case .moveUnconfirmed: "The item’s current location or version couldn’t be verified."
            case .earlierVersionRestored: "The current contents match the chosen earlier version. The previous current version remains readable."
            case .preRestoreVersionVisible: "The checked pre-restore version is still current."
            case .versionRestoreUnconfirmed: "The current version or the retained previous version couldn’t be verified."
            case .originalAndDraftVisible: "The checked original and \(editedCopy) are both visible."
            case .editedDraftVisible: "\(editedCopy) is visible. The original name is currently available."
            case .replacementContentsVisible: "The file at the original name currently matches the edited contents."
            case .draftReplacementNameOccupied: "A different item uses the original name. \(editedCopy) is still visible."
            case .draftReplacementUnconfirmed: "OneDrive could not verify the current files for this replacement."
            }
            let checked = ActivityResult(hasRecords: true, message: message + " The original request is still unconfirmed.")
            guard [.editedDraftVisible, .originalAndDraftVisible, .draftReplacementNameOccupied].contains(state),
                  !browser.isReadOnlyFileSession, current() else { return checked }
            let canFinish = if state == .editedDraftVisible, AppFeatureAvailability.policy.edition == .development,
                page.canCreateFolder, !page.isIncomplete {
                (try? await session.canFinishDraftReplacement(record, in: page, history: history)) == true
            } else { false }
            return try await reviewDraftReplacement(record, in: page, history: history, remaining: records.count - 1,
                from: browser, window: window, checked: checked, canFinish: canFinish, whileCurrent: current)
        }) { [weak self] value, _ in
            if let refreshed = value.refreshed { self?.show(refreshed) }
            self?.hasPublicationActivity = value.hasRecords
            self?.notice = value.message
        }
    }

    private func reviewDraftReplacement(_ record: OneDrivePublicationReview, in page: OneDrivePage,
        history: OneDrivePublicationHistory, remaining: Int, from browser: BrowserViewController,
        window: NSWindow, checked: ActivityResult, canFinish: Bool, whileCurrent current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> ActivityResult {
        let admitted: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return current() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                && self.page?.id == page.id && self.canPresent(in: window)
        }
        guard admitted(), let editedCopy = record.editedCopyName else { return checked }
        let canSave = browser.recoverableFileOperations != nil
        guard canFinish || canSave else { return checked }
        let alert = NSAlert()
        alert.messageText = "Review OneDrive Edited Copy"
        alert.informativeText = if canFinish {
            "Finish Publishing checks the Recycle Bin and creates a file named “\(record.name)” from “\(editedCopy)”. You can also save the edited copy to this Mac."
        } else {
            checked.message ?? "You can save the checked edited copy to this Mac."
        }
        if canFinish { alert.addButton(withTitle: "Finish Publishing") }
        if canSave { alert.addButton(withTitle: "Save Edited Copy Locally…") }
        let done = alert.addButton(withTitle: "Done")
        done.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = done
        let answer = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor [weak alert, weak window] in
                guard let alert, let window, window.attachedSheet === alert.window else { return }
                window.endSheet(alert.window, returnCode: .cancel)
            }
        }
        guard admitted() else { return checked }
        if canSave && answer == (canFinish ? .alertSecondButtonReturn : .alertFirstButtonReturn) {
            notice = "Checking the edited OneDrive copy…"
            browser.renderOneDriveStatus()
            let verification: (() -> URL?)?
            #if DEBUG
            verification = browser.isControlledVerification ? downloadDestinationForVerification : nil
            #else
            verification = nil
            #endif
            let downloaded = try await CloudDownloadPresentation.chooseAndPublish(named: editedCopy, provider: "OneDrive",
                from: browser, in: window, initialCloudRoots: browser.chosenCloudRoots, current: admitted,
                chooseForVerification: verification) { [session] destination, operations, roots, access in
                    try await session.prepareRecordedDraftDownload(record, in: page, history: history, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, confirming: admitted)
                }
            guard let downloaded else { return checked }
            return .init(hasRecords: true, message: CloudDownloadPresentation.status(for: downloaded,
                completed: "Saved the checked edited copy on this Mac. The OneDrive activity record is still available."))
        }
        guard canFinish, answer == .alertFirstButtonReturn else { return checked }
        notice = "Publishing the verified OneDrive copy…"
        browser.renderOneDriveStatus()
        let outcome = try await session.finishDraftReplacement(record, in: page, history: history, confirming: admitted)
        switch outcome {
        case .unchanged: return checked
        case .published, .publishedWithLocalRecord:
            let refreshed = admitted() ? try? await session.list(page.folder) : nil
            let retained = outcome == .publishedWithLocalRecord
            let message = "Published the checked OneDrive copy at the original name."
                + (retained ? " A record remains in OneDrive Activity." : refreshed == nil ? " Refresh to see it." : "")
            return .init(hasRecords: retained || remaining > 0, message: message, refreshed: refreshed)
        case .verifiedDraftLeft, .editedCopyUnavailable, .draftCopyUnconfirmed, .needsReview:
            return .init(hasRecords: true, message: "Publishing could not be confirmed. Check the original name and the edited copy in OneDrive Activity.")
        }
    }

    func checkLocalActivity() {
        guard request == nil, draftCopy == nil, isConnected, let page, let history = publicationHistory,
              let browser = currentBrowser else { return }
        let prior = activityRead?.task
        prior?.cancel()
        let id = UUID(), visit = browser.locationVisitID
        let task = Task { [weak self, weak browser, session] in
            defer {
                if let self, activityRead?.id == id {
                    activityRead = nil
                    currentBrowser?.renderOneDriveStatus()
                }
            }
            await prior?.value
            guard !Task.isCancelled else { return }
            let state: Result<Bool, Error>
            do { state = .success(try await session.hasLocalActivity(in: page, history: history)) }
            catch { state = .failure(error) }
            guard let self, let browser, currentBrowser === browser, browser.locationVisitID == visit,
                  self.page?.id == page.id, activityRead?.id == id, request == nil, !Task.isCancelled else { return }
            switch state {
            case .success(let found):
                hasPublicationActivity = found
                activityUnavailable = false
            case .failure(let error):
                guard error as? OneDriveFailure == .activityUnavailable else { return }
                activityUnavailable = true
            }
        }
        activityRead = (id, task)
    }

    private func canPresent(in window: NSWindow, allowingVersionPaneCopyVerification: Bool = false) -> Bool {
        guard currentBrowser?.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true,
           publicationHistoryForVerification != nil || versionChoiceForVerification != nil
            || allowingVersionPaneCopyVerification && versionCopyChoiceForVerification != nil { return true }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func activateSelection() {
        guard canOpenSelection, let selected, let page else { return }
        if page.folder.nameSearch != nil {
            read(selectedID: selected.id, message: "Checking the OneDrive folder…",
                { [session] current in try await session.openContainingFolder(selected, in: page, confirming: current) }) { [weak self] result, browser in
                    self?.prepared = result.page
                    self?.selectAfterNavigation = result.selectedID
                    browser.navigate(to: .oneDrive(result.page.folder))
                }
        } else if selected.isFolder {
            read(selectedID: selected.id, { [session] _ in try await session.openFolder(selected, in: page) }) { [weak self] next, browser in
                self?.prepared = next
                browser.navigate(to: .oneDrive(next.folder))
            }
        } else if selected.canPreviewImage {
            guard let browser = currentBrowser, let parent = browser.viewIfLoaded?.window,
                  CloudRasterPresentation.canPresent(in: parent, from: browser) else { return }
            let thumbnail = selected.previewsProviderThumbnail
            read(selectedID: selected.id, message: thumbnail ? "Fetching the OneDrive thumbnail…" : "Preparing the OneDrive preview…",
                { [session] _ in try await session.readImage(selected, in: page) }) { [weak self, weak parent] snapshot, browser in
                    guard let parent else { return }
                    self?.rasters.present(snapshot, named: selected.name, provider: "OneDrive", thumbnail: thumbnail, in: parent, from: browser)
                }
        } else if canEditLocalCopy, currentBrowser?.settings.cloudTextOpenMode == .editable {
            editLocalCopy()
        } else {
            read(selectedID: selected.id, message: "Opening a checked OneDrive snapshot…",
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
        guard isConnected, request == nil, draftCopy == nil, !hasFailure, let page, page.canOpenCurrentFolderInNewTab,
              let browser = currentBrowser, browser.location == .oneDrive(page.folder),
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

    @discardableResult private func openFolderInNewTab(_ selected: OneDriveItem?) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let tab = browser.activeID, visit = browser.sessionID
        let folderIsCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return browser.activeID == tab && browser.sessionID == visit
                && self.page?.id == page.id && (selected == nil || self.selected?.id == selected?.id)
                && canPresentFolderTab(from: browser, in: window)
        }
        let remainsCurrent = selected == nil ? folderIsCurrent : listing.selectionIsCurrent(in: browser, matching: folderIsCurrent)
        read(selectedID: selected?.id, message: "Opening a new OneDrive tab…", { [weak browser, session] current in
            let branch = try await session.openFolderInNewTab(selected, in: page) { current() && remainsCurrent() }
            guard current(), remainsCurrent(), let browser,
                  ApplicationOneDrive.shared.installFolderTab(branch, from: page, selected: selected, in: browser) else {
                await branch.session.disconnect()
                throw OneDriveFailure.changed
            }
        }) { _, _ in }
        return true
    }

    @objc func findNames() {
        guard canFindNames, let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        read(message: "Finding names in OneDrive…", { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let query: String?
            if let prompt = browser.operationNamePrompt { query = await prompt("Find by Name in OneDrive", "") }
            else {
                query = await NativeTextInputSheet(title: "Find by Name in OneDrive", confirmTitle: "Find",
                    message: "Look for file and folder names inside “\(page.folder.name)”. Results can be partial in large folders.",
                    initial: "", fieldLabel: "Name contains") { text in
                        OneDriveSession.acceptsNameSearch(text) ? nil : "Enter a valid part of a file or folder name."
                    }.choose(in: window)
            }
            guard let query else { return nil as OneDrivePage? }
            guard current(), browser.isActiveCommandPane, self.page?.id == page.id, canPresent(in: window)
            else { throw OneDriveFailure.changed }
            return try await session.findNames(query, in: page)
        }) { [weak self] result, browser in
            guard let result else { return }
            self?.prepared = result
            browser.navigate(to: .oneDrive(result.folder))
        }
    }

    func openSpecialFolder(_ special: OneDriveSpecialFolder) {
        guard canFindNames, let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        read(message: "Opening \(special.title) in OneDrive…", { [weak self, weak browser, weak window, session] current in
            try await session.openSpecialFolder(special, in: page) {
                guard let self, let browser, let window else { return false }
                return current() && browser.isActiveCommandPane && self.page?.id == page.id && self.canPresent(in: window)
            }
        }) { [weak self] result, browser in
            guard let self else { return }
            let location = BrowserLocation.oneDrive(result.folder)
            if browser.location == location { show(result) }
            else {
                prepared = result
                browser.navigate(to: location)
            }
        }
    }

    @objc func showVersions() {
        guard canBrowseVersions, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let roots = browser.chosenCloudRoots
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        versionReport = nil
        read(selectedID: selected.id, message: "Checking OneDrive version history…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> CloudVersionPresentation.Result? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let browser, let window else { throw OneDriveFailure.changed }
                let choiceIsCurrent: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && browser.viewIfLoaded?.window === window
                }
                guard choiceIsCurrent(), canPresent(in: window) else { throw OneDriveFailure.changed }
                versionReport = (page.id, selected.id, report.versions.count, report.isIncomplete)
                browser.renderOneDriveStatus()
                guard !report.versions.isEmpty else { return .empty(isIncomplete: report.isIncomplete) }
                let canDownload = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
                guard let choice = await chooseVersion(in: report, window: window, canDownload: canDownload,
                    current: choiceIsCurrent) else { return nil }
                guard choiceIsCurrent(), canPresent(in: window),
                      let version = report.versions.first(where: { $0.id == choice.id })
                else { throw OneDriveFailure.changed }
                switch choice.action {
                case .open:
                    guard snapshots.count < 8 else { return nil }
                    return .snapshot(version.timestamp, try await session.readTextVersion(version.id, from: report, in: page))
                case .compare:
                    return .comparison(version.timestamp, try await session.compareTextVersion(version.id, from: report, in: page))
                case .download:
                    guard canDownload, !browser.isReadOnlyFileSession else { throw OneDriveFailure.changed }
                    let downloadIsCurrent: @MainActor @Sendable () -> Bool = {
                        choiceIsCurrent() && !browser.isReadOnlyFileSession
                    }
                    let destinationForVerification: (() -> URL?)?
                    #if DEBUG
                    destinationForVerification = versionDownloadDestinationForVerification
                    #else
                    destinationForVerification = nil
                    #endif
                    notice = "Downloading the earlier version…"
                    browser.renderOneDriveStatus()
                    let staging = downloadStagingDirectory
                    let progress: @Sendable (Int, Int) async -> Void = { @MainActor [weak self] received, total in
                        guard let self, downloadIsCurrent() else { return }
                        uploadProgress = .init(completed: received, total: total)
                        notice = "Downloading the earlier version · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
                        currentBrowser?.renderOneDriveStatus()
                    }
                    let result = try await CloudDownloadPresentation.chooseAndPublish(
                        named: CloudVersionPresentation.suggestedDownloadName(for: selected.name), provider: "OneDrive",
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
                    notice = CloudVersionPresentation.downloadStatus(for: settled)
                    return
                }
                guard !Task.isCancelled, selectionIsCurrent(), let window, canPresent(in: window) else { return }
                switch result {
                case .empty(let incomplete):
                    notice = incomplete ? "OneDrive returned no earlier versions that Traverse could show."
                        : "OneDrive returned no earlier versions."
                case .snapshot(let date, let text):
                    showSnapshot(text, named: selected.name, from: browser, savedAt: date)
                    notice = "Opened a read-only OneDrive version."
                case .comparison(let date, let pair):
                    let opened = versions.showComparison(pair, provider: "OneDrive", file: selected.name,
                        savedAt: date, in: window, from: browser)
                    notice = opened ? "Opened the saved and current OneDrive versions." : "The comparison is busy."
                case .download: break
                }
            }
    }

    private enum EarlierCopyResult: Sendable {
        case empty
        case settled(OneDrivePublicationOutcome, OneDrivePage?)
        case received(OneDrivePublicationOutcome)
    }

    private enum EarlierCopyTarget {
        case here(OneDrivePublicationHistory)
        case peer([CopyDestination])

        var isPeer: Bool {
            if case .peer = self { return true }
            return false
        }
    }

    @objc func copyEarlierVersion() {
        guard canCopyEarlierVersion, let history = publicationHistory else { return }
        presentEarlierVersionCopy(to: .here(history))
    }

    @objc func copyEarlierVersionToOneDrivePane() {
        let destinations = earlierVersionPaneDestinations
        guard !destinations.isEmpty else { return }
        presentEarlierVersionCopy(to: .peer(destinations))
    }

    private func presentEarlierVersionCopy(to target: EarlierCopyTarget) {
        let isPeer = target.isPeer
        guard let selected, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresent(in: window, allowingVersionPaneCopyVerification: isPeer) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking OneDrive version history…", deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> EarlierCopyResult? in
            let report = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw OneDriveFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && self.canPresent(in: window, allowingVersionPaneCopyVerification: isPeer)
            }
            guard admit() else { throw OneDriveFailure.changed }
            let rows = report.versions.filter(\.canCopyToNewFile).map {
                NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                    detail: $0.byteCount.map(FileSizeText.string) ?? "", value: $0.id)
            }
            guard !rows.isEmpty else { return .empty }
            let title = isPeer ? "Copy Earlier Version to OneDrive Pane" : "Copy Earlier OneDrive Version"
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
            guard admit() else { throw OneDriveFailure.changed }
            let destination: CopyDestination?
            switch target {
            case .here: destination = nil
            case .peer(let candidates):
                guard let chosen = await CopyDestination.choose(candidates, title: title, in: window) else { return nil }
                guard admit(), Self.copyReceiver(chosen, from: browser, in: window) != nil else { throw OneDriveFailure.changed }
                destination = chosen
            }
            func acceptsName(_ name: String) -> Bool {
                if isPeer { return OneDriveSession.acceptsName(name) }
                return OneDriveSession.acceptsRename(name, from: selected.name)
            }
            let suggested = CloudVersionPresentation.suggestedDownloadName(for: selected.name)
            let initial = acceptsName(suggested) ? suggested : "Earlier Version Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = if let destination {
                    "Copy the selected version to \(destination.title) using an unused name. The original stays in place."
                } else { "Create a new file from the selected version in this OneDrive folder." }
                let nameSheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy", message: message,
                    initial: initial, fieldLabel: "Copy name") { input in
                        if acceptsName(input) { return nil }
                        return isPeer ? "Enter a valid OneDrive filename." : "Enter a different, valid file name."
                    }
                name = await nameSheet.choose(in: window)
                if name != nil, nameSheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            }
            guard let name else { return nil }
            guard admit() else { throw OneDriveFailure.changed }
            notice = "Checking and copying the earlier OneDrive version…"
            browser.renderOneDriveStatus()
            if let destination {
                let source = try await session.priorVersionPaneCopySource(version, from: report, in: page, to: destination.page)
                guard admit(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else { throw OneDriveFailure.changed }
                let outcome = try await receiver.receiveConnectedCopy(.oneDrive(source), named: name, in: destination.page,
                    whileSourceIsCurrent: admit)
                return .received(outcome)
            }
            guard case .here(let history) = target else { throw OneDriveFailure.changed }
            let outcome = try await session.copyEarlierVersion(version, from: report, named: name, in: page,
                history: history, confirming: admit)
            let verified = outcome == .created || outcome == .createdWithLocalRecord
            return .settled(outcome, verified && admit() ? try? await session.list(page.folder) : nil)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .empty: notice = "There are no eligible earlier versions from 1 byte through 4 MiB in this history."
            case .settled(let outcome, let refreshed):
                present(outcome, refreshed: refreshed, success: "Copied the earlier version in OneDrive.")
            case .received(.created): notice = "Copied the earlier version to the OneDrive pane."
            case .received(.createdWithLocalRecord):
                notice = "Copied the earlier version. A local record remains in the receiving pane’s OneDrive Activity."
            case .received(.nameInUse): notice = OneDriveFailure.nameInUse.userMessage
            case .received(.needsReview), .received(.stoppedWithLocalRecord):
                notice = "Check the receiving pane’s OneDrive Activity before trying this name again."
            }
        }
    }

    private func chooseVersion(in history: OneDriveRevisionHistory, window: NSWindow, canDownload: Bool,
                               current: @escaping @MainActor () -> Bool) async -> CloudVersionPresentation.Choice? {
        let rows = history.versions.map {
            CloudVersionPresentation.Row(id: $0.id, timestamp: $0.timestamp, byteCount: $0.byteCount, canOpen: $0.canReadText,
                canDownload: $0.canDownload && (!$0.requiresDownloadStaging || downloadStagingDirectory != nil), modifiedBy: $0.modifiedBy)
        }
        var verification: ((NSView) -> CloudVersionPresentation.Choice?)?
        #if DEBUG
        if currentBrowser?.isControlledVerification == true {
            verification = { [weak self] view in
                self?.versionChoiceForVerification?(history, view)
            }
        }
        #endif
        return await versions.choose(provider: "OneDrive", file: history.fileName, versions: rows,
            isIncomplete: history.isIncomplete, canCompare: history.canCompare, canOpenMore: snapshots.count < 8,
            canDownload: canDownload, in: window, whileCurrent: current, verification: verification)
    }

    private enum VersionRestoreResult: Sendable {
        case empty
        case settled(OneDriveVersionRestoreOutcome, OneDrivePage?)
    }

    @objc func restoreEarlierVersion() {
        guard canRestoreEarlierVersion, let selected, let page, let history = publicationHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking OneDrive version history…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> VersionRestoreResult? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let browser, let window else { throw OneDriveFailure.changed }
                let admit: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                        && self.canPresent(in: window)
                }
                guard admit() else { throw OneDriveFailure.changed }
                let rows = report.versions.filter(\.canRestore).map {
                    NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                        detail: $0.byteCount.map(FileSizeText.string) ?? "", value: $0.id)
                }
                guard report.canRestore, !rows.isEmpty else { return .empty }
                let note = "OneDrive makes the selected version current and keeps the existing version history."
                let sheet = NativeChoiceSheet(title: "Restore Earlier OneDrive Version", heading: selected.name,
                    confirm: "Restore Version", rows: rows,
                    note: report.isIncomplete ? note + " Some versions could not be shown." : note)
                let chosen: UUID?
                #if DEBUG
                if browser.isControlledVerification, let chooser = versionRestoreChoiceForVerification, let view = sheet.contentForVerification {
                    chosen = chooser(report, view).flatMap { id in rows.first { $0.value == id }?.value }
                } else { chosen = await sheet.choose(in: window) }
                #else
                chosen = await sheet.choose(in: window)
                #endif
                guard let version = chosen else { return nil }
                if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                guard admit() else { throw OneDriveFailure.changed }
                notice = "Checking and restoring the earlier OneDrive version…"
                browser.renderOneDriveStatus()
                let outcome = try await session.restoreEarlierVersion(version, from: report, in: page,
                    history: history, confirming: admit)
                let verified = outcome == .restored || outcome == .restoredWithLocalRecord
                return .settled(outcome, verified && admit() ? try? await session.list(page.folder) : nil)
            }) { [weak self] result, _ in
                guard let self, let result else { return }
                switch result {
                case .empty:
                    notice = "There are no eligible earlier versions from 1 byte through 4 MiB."
                case .settled(let outcome, let refreshed):
                    if let refreshed { show(refreshed) }
                    if outcome != .restored { hasPublicationActivity = true }
                    notice = switch outcome {
                    case .restored: "Restored the earlier version. The previous version is still in OneDrive history."
                    case .restoredWithLocalRecord: "Restored the earlier version. A local record remains in OneDrive Activity."
                    case .needsReview: "The restore couldn’t be confirmed. Check OneDrive Activity before trying again."
                    case .stoppedWithLocalRecord: "Restore stopped before submission. A local record remains in OneDrive Activity."
                    }
                }
            }
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let browser = currentBrowser, let page, let selected,
              let window = browser.viewIfLoaded?.window else { return }
        let draftOrigin = OneDriveDraftOrigin(tab: self, folder: page.folder, original: selected,
            offersPublishing: page.canCreateFolder && publicationHistory != nil)
        read(selectedID: selected.id, message: "Reading the selected OneDrive file…", { [weak browser, weak window, session] current in
            let contents = try await session.readText(selected, in: page)
            guard current(), let browser, let window, browser.viewIfLoaded?.window === window else { throw OneDriveFailure.changed }
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: contents, suggestedName: selected.name,
                from: browser, in: window, connectedDraft: draftOrigin.editorDraft,
                copyMessage: "Save a local draft of this OneDrive file to edit in Traverse.", whileCurrent: current)
        }) { [weak self] message, _ in self?.notice = message }
    }

    func draftOriginalReader(_ original: OneDriveItem, in folder: OneDriveFolderLocation)
        -> (@MainActor () async throws -> TextDocumentValue)? {
        guard request == nil, draftCopy == nil, isConnected, !hasFailure, let browser = currentBrowser,
              let page, page.folder == folder, let item = page.items.first(where: { $0.matchesOriginalForComparison(original) })
        else { return nil }
        let visit = browser.locationVisitID
        return { [weak self, weak browser, session] in
            @MainActor func ownsPage() -> Bool {
                guard let self, let browser else { return false }
                return self.currentBrowser === browser && self.isConnected && self.page?.id == page.id && browser.locationVisitID == visit
            }
            guard let self, let browser, ownsPage(), request == nil, draftCopy == nil else { throw OneDriveFailure.changed }
            activityRead?.task.cancel()
            let reading = CloudDraftRead { try await session.readText(item, in: page) }
            request = (reading.id, reading.drain, false)
            let message = "Checking the OneDrive original…"
            notice = message
            browser.renderOneDriveStatus()
            defer {
                if request?.id == reading.id {
                    request = nil
                    if notice == message { notice = nil }
                    currentBrowser?.renderOneDriveStatus()
                }
            }
            let text = try await reading.result()
            guard ownsPage(), request?.id == reading.id, !reading.drain.isCancelled else { throw OneDriveFailure.changed }
            return text
        }
    }

    func canPublishDraft(in folder: OneDriveFolderLocation) -> Bool {
        canCreateFolder && page?.folder == folder && currentBrowser?.isReadOnlyFileSession == false
    }

    func canReplaceDraft(_ original: OneDriveItem, in folder: OneDriveFolderLocation) -> Bool {
        AppFeatureAvailability.policy.edition == .development && canPublishDraft(in: folder)
            && page?.canReplaceTextDraft(original) == true
    }

    func draftReplacementCopyName(for original: OneDriveItem, in folder: OneDriveFolderLocation) -> String? {
        guard canReplaceDraft(original, in: folder) else { return nil }
        return page?.draftReplacementCopyName(for: original)
    }

    func canPresentDraftReplacement(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        if window.isKeyWindow { return true }
        #if DEBUG
        if let browser = currentBrowser, browser.isControlledVerification,
           browser.viewIfLoaded?.window === window, publicationHistoryForVerification != nil {
            return true
        }
        #endif
        return false
    }

    func publishDraft(_ contents: TextDocumentValue, named name: String, in folder: OneDriveFolderLocation,
                      confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let result = try await writeDraft(in: folder, status: "Publishing a draft copy to OneDrive…", confirming: current) {
            session, page, history, confirm in
            .copy(try await session.publishTextCopy(contents, named: name, in: page, history: history, confirming: confirm))
        }
        guard case .copy(let outcome) = result else { throw OneDriveFailure.changed }
        return outcome
    }

    func replaceDraft(_ contents: TextDocumentValue, original: OneDriveItem, temporaryName: String, in folder: OneDriveFolderLocation,
                      confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveDraftReplacementOutcome {
        guard canReplaceDraft(original, in: folder) else { throw OneDriveFailure.changed }
        let result = try await writeDraft(in: folder, status: "Verifying an edited copy before replacing the OneDrive file…",
            confirming: current) { session, page, history, confirm in
            .replacement(try await session.replaceTextWithDraft(contents, original: original, temporaryName: temporaryName,
                in: page, history: history, confirming: confirm))
        }
        guard case .replacement(let outcome) = result else { throw OneDriveFailure.changed }
        return outcome
    }

    private func writeDraft(in folder: OneDriveFolderLocation, status: String,
                            confirming current: @escaping @MainActor @Sendable () -> Bool,
                            _ publish: @escaping @Sendable (OneDriveSession, OneDrivePage, OneDrivePublicationHistory,
                                @escaping @MainActor @Sendable () -> Bool) async throws -> DraftPublication)
        async throws -> DraftPublication {
        guard canPublishDraft(in: folder), let browser = currentBrowser, let page, let history = publicationHistory, current()
        else { throw OneDriveFailure.changed }
        let id = UUID(), visit = browser.locationVisitID
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == page.id
                && request == nil && draftCopy?.id == id && !Task.isCancelled
        }
        let worker = Task { [session] in
            let outcome = try await publish(session, page, history) {
                ownsVisit() && current()
            }
            let shouldRefresh = switch outcome {
            case .copy(let copy): copy == .created || copy == .createdWithLocalRecord
            case .replacement(.unchanged): false
            case .replacement: true
            }
            let refreshed = if shouldRefresh, ownsVisit() {
                try? await session.list(page.folder)
            } else { nil as OneDrivePage? }
            return DraftCopyResult(outcome: outcome, refreshed: refreshed)
        }
        draftCopy = (id, worker)
        notice = status
        browser.renderOneDriveStatus()
        defer {
            if draftCopy?.id == id {
                draftCopy = nil
                if notice == status { notice = nil }
                currentBrowser?.renderOneDriveStatus()
                checkLocalActivity()
            }
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        if ownsVisit() {
            switch result.outcome {
            case .copy(let copy):
                present(copy, refreshed: result.refreshed, success: "Draft copy published to OneDrive.")
            case .replacement(.unchanged):
                notice = "Your draft already matches the OneDrive file."
            case .replacement(.published), .replacement(.publishedWithLocalRecord):
                let completed: OneDrivePublicationOutcome
                if case .replacement(.published) = result.outcome { completed = .created }
                else { completed = .createdWithLocalRecord }
                present(completed, refreshed: result.refreshed, success: "Published at the original name. The previous file is in the OneDrive Recycle Bin.")
            case .replacement(.verifiedDraftLeft):
                present(.created, refreshed: result.refreshed, success: "The verified edited copy remains in OneDrive.")
            case .replacement(.editedCopyUnavailable):
                if let refreshed = result.refreshed { show(refreshed) }
                notice = "The edited copy couldn’t be checked. Replacement stopped before moving the original."
            case .replacement(.draftCopyUnconfirmed), .replacement(.needsReview):
                present(.needsReview, refreshed: result.refreshed, success: "")
            }
        }
        return result.outcome
    }

    @objc func downloadSelection() { publishSelection(copyToPane: false) }
    @objc func downloadFolderSelection() { publishFolderSelection(copyToPane: false) }

    @discardableResult private func publishFolderSelection(copyToPane: Bool, to pane: LocalPaneDestination? = nil,
                                                          dropping drop: ArchiveExtractionDestination? = nil) -> Bool {
        guard canDownloadFolder, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window),
              !copyToPane || canCopyToLocalPane else { return false }
        let panes: [LocalPaneDestination]? = if let pane { [pane] }
            else if copyToPane { CloudDownloadPresentation.paneDestinations(from: browser) }
            else { nil }
        let roots = browser.chosenCloudRoots
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking the OneDrive folder…", deliveringAfterStop: true, requiresActiveSelectionPane: drop == nil,
            { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let download = try await session.inspectFolderDownload(selected, in: page)
                let stillSelected: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                }
                guard stillSelected(), canPresent(in: window) else { throw OneDriveFailure.changed }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = folderDownloadDestinationForVerification
                #else
                verification = nil
                #endif
                return try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "OneDrive",
                    files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser,
                    in: window, initialCloudRoots: roots, current: stillSelected, copyingTo: panes, dropping: drop,
                    chooseForVerification: verification) {
                        destination, operations, roots, access, expected, ready in
                        notice = "Downloading the checked OneDrive folder…"
                        if download.fileCount > 0 { uploadProgress = .init(completed: 0, total: download.fileCount) }
                        browser.renderOneDriveStatus()
                        return try await session.prepareFolderDownload(download, in: page, to: destination, using: operations,
                            chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self, weak browser] count in
                                guard ready(), let self else { return }
                                uploadProgress = .init(completed: count, total: download.fileCount)
                                if count == download.fileCount { notice = "Verifying the downloaded folder…" }
                                browser?.renderOneDriveStatus()
                            }, confirming: ready)
                    }
            }) { [weak self] result, _ in
                guard let result else { return }
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied the folder to the local pane." : "Folder downloaded from OneDrive.")
            }
        return true
    }
    @objc func copyToLocalPane() {
        if selected?.isFolder == true { publishFolderSelection(copyToPane: true) }
        else { publishSelection(copyToPane: true) }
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
            read(message: "Downloading selected OneDrive files…", deliveringAfterStop: true,
                { [weak self, weak browser, weak window, session] current in
                    guard let browser, let window else { return nil as RemoteDownloadBatchPresentation? }
                    return try await CloudDownloadPresentation.publishGroup(group, provider: "OneDrive", from: browser,
                        in: window, paneChoices: paneChoices, initialCloudRoots: initialCloudRoots,
                        current: { current() && selectionIsCurrent() },
                        progress: { [weak self] progress in
                            self?.uploadProgress = progress
                            browser.renderOneDriveStatus()
                        }) { item, destination, engine, roots, access, observed, admit in
                            try await session.prepareDownload(item, in: page, to: destination, using: engine,
                                chosenCloudRoots: roots, retaining: access, observing: observed, confirming: admit)
                        }
                }) { [weak self] batch, browser in
                    guard let batch else { return }
                    self?.notice = batch.summary
                    browser.recordRemoteDownloadBatch(batch, reloadingParent: false)
                }
            return
        }
        guard let selected else { return }
        let destinations = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : []
        let message = copyToPane ? "Copying to the local pane…" : "Downloading from OneDrive…"
        read(selectedID: selected.id, message: message, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { return nil as RecoverableOperationResult? }
            let staging = downloadStagingDirectory
            let progress: @Sendable (Int, Int) async -> Void = { @MainActor [weak self] received, total in
                guard let self, current() else { return }
                uploadProgress = .init(completed: received, total: total)
                notice = "Downloading from OneDrive · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
                currentBrowser?.renderOneDriveStatus()
            }
            let prepare: CloudDownloadPresentation.Prepare = { destination, operations, roots, access in
                try await session.prepareDownload(selected, in: page, to: destination,
                    using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                    receivedBytes: progress, confirming: current)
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
            return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: "OneDrive",
                from: browser, in: window, initialCloudRoots: initialCloudRoots, current: current,
                chooseForVerification: verification, preparing: prepare)
        }) { [weak self] result, _ in
            if let result {
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied to the local pane." : "Downloaded from OneDrive.")
            }
        }
    }

    private func showSnapshot(_ text: TextDocumentValue, named name: String, from browser: BrowserViewController, savedAt: Date? = nil) {
        let date = savedAt?.formatted(date: .abbreviated, time: .shortened)
        let switchToEdit: (() -> Void)? = (savedAt == nil && canEditLocalCopy) ? { [weak self] in self?.editLocalCopy() } : nil
        let document = NativeTextSnapshotController(contents: text, filename: name,
            title: date == nil ? nil : name + " — Saved Version",
            location: .remoteSnapshot(server: "OneDrive", path: name, captured: .now),
            status: ["Read-only snapshot · OneDrive", date].compactMap { $0 }.joined(separator: " · "), settings: browser.settings,
            onSwitchToEditMode: switchToEdit)
        snapshots[document.id] = document
        document.didClose = { [weak self] id in
            self?.snapshots.removeValue(forKey: id)
            self?.currentBrowser?.validateNavigationButtons()
        }
        document.show(visible: !browser.isControlledVerification)
    }

    private var downloadGroup: CloudDownloadGroup<OneDriveItem>? { listing.downloadGroup(from: page?.items ?? []) }

    @objc func showProperties() {
        guard canShowProperties, let selected, let window = currentBrowser?.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        let alert = NSAlert()
        alert.messageText = selected.name
        alert.informativeText = [selected.isFolder ? "OneDrive folder" : "OneDrive file",
            selected.byteCount.map(FileSizeText.string), reportedFolderContents.map { $0 + " (reported by OneDrive)" },
            selected.modifiedAt?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }

    @objc func showSharing() {
        guard canCheckSharing, let selected, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        sharingReport = nil
        read(selectedID: selected.id, message: "Checking OneDrive sharing…",
            { [session] _ in try await session.checkSharing(selected, in: page) }) { [weak self, weak window] details, _ in
                guard let self, let window, stillSelected(), canPresent(in: window) else { return }
                sharingReport = details
                let alert = NSAlert()
                alert.messageText = "Sharing for \(selected.name)"
                var lines = [details.count == 0 ? "No sharing entries were reported."
                    : "\(details.count.formatted()) visible sharing entries"]
                if details.count > 0 {
                    lines.append("\(details.canEdit.formatted()) with edit access · \(details.canRead.formatted()) with read access")
                    if details.other > 0 { lines.append("\(details.other.formatted()) with other access") }
                    if details.reportedInherited > 0 { lines.append("\(details.reportedInherited.formatted()) reported as inherited") }
                    if let expiry = details.firstReportedExpiration {
                        lines.append("\(details.reportedExpirations.formatted()) with an expiration date")
                        lines.append("Earliest reported expiration " + expiry.formatted(date: .abbreviated, time: .shortened))
                    }
                    if details.reportedPasswordProtection > 0 {
                        lines.append("\(details.reportedPasswordProtection.formatted()) reported as password-protected")
                    }
                }
                if details.hasMore { lines.append("Some sharing entries could not be checked.") }
                if let publication = reportedPublicationText { lines.append(publication) }
                lines.append("OneDrive reports the entries available to your account.")
                alert.informativeText = lines.joined(separator: "\n")
                alert.addButton(withTitle: "Done")
                alert.beginSheetModal(for: window)
            }
    }

    fileprivate var reportedSharingExpiration: String? {
        guard isConnected, !hasFailure, selected != nil, let expiry = sharingReport?.firstReportedExpiration else { return nil }
        return "Earliest reported sharing expiry " + expiry.formatted(date: .abbreviated, time: .omitted)
    }

    fileprivate var reportedPublicationText: String? {
        guard isConnected, !hasFailure, selected != nil, let publication = sharingReport?.publication else { return nil }
        return publication == .checkedOut ? "OneDrive reports this file is checked out." : "OneDrive reports this file is published."
    }

    fileprivate var reportedFolderContents: String? {
        guard isConnected, !hasFailure, let count = selected?.reportedChildCount else { return nil }
        return count == 1 ? "1 item in folder" : "\(count.formatted()) items in folder"
    }

    fileprivate var reportedMediaText: String? {
        guard isConnected, !hasFailure, selected != nil else { return nil }
        return mediaSummary
    }

    @objc func showMediaDetails() {
        guard canCheckMediaDetails, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        mediaSummary = nil
        read(selectedID: selected.id, message: "Checking OneDrive media details…",
            { [session] _ in try await session.checkMediaDetails(selected, in: page) }) { [weak self, weak window] details, browser in
                guard let self, let window, stillSelected(), canPresent(in: window) else { return }
                let report = Self.mediaPresentation(details)
                mediaSummary = report.summary
                let alert = NSAlert()
                alert.messageText = "OneDrive Media Details"
                alert.informativeText = ([selected.name] + (report.lines.isEmpty
                    ? ["OneDrive did not report any media details."] : report.lines))
                    .joined(separator: "\n")
                alert.addButton(withTitle: "Done")
                #if DEBUG
                if browser.isControlledVerification, let observe = mediaAlertForVerification {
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
        let message = "Checking the OneDrive checksum…"
        checksumReport = nil
        read(selectedID: selected.id, message: message,
            { [weak self, weak browser, weak window, session] current -> OneDriveChecksumComparison? in
                guard let self, let browser, let window, current(), stillSelected(), canPresent(in: window) else { return nil }
                guard let local = await chooseChecksumFile(in: window) else { return nil }
                guard current(), stillSelected(), canPresent(in: window) else { return nil }
                let roots = initialRoots + browser.chosenCloudRoots
                guard !KnownCloudLocation.contains(local, including: roots) else { throw OneDriveFailure.localChecksumUnavailable }
                let access = try await FolderAccessLease.acquireWithoutMaterializing(local)
                guard current(), stillSelected(), canPresent(in: window) else { return nil }
                return try await session.compareChecksum(selected, in: page, to: access.url,
                    excluding: roots + browser.chosenCloudRoots, retaining: access)
            }) { [weak self, weak window] result, browser in
                guard let self, let window, let result, stillSelected(), canPresent(in: window) else { return }
                checksumReport = result
                let alert = NSAlert()
                alert.messageText = checksumSummary ?? "OneDrive Checksum"
                let algorithms = result.algorithms.joined(separator: " and ")
                alert.informativeText = switch result.outcome {
                case .matches:
                    "The local file matches the \(algorithms) checksums OneDrive reports for “\(selected.name)”."
                case .differentSize:
                    "The local file has a different byte count from “\(selected.name)” in OneDrive."
                case .differentChecksum:
                    "The local file has the same byte count, but its \(algorithms) checksums do not match what OneDrive reports for “\(selected.name)”."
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
            message: "Choose a file on this Mac to compare with the checksums reported by OneDrive.")
    }

    private static func mediaPresentation(_ details: OneDriveMediaDetails) -> (summary: String?, lines: [String]) {
        let dimensions = details.dimensions.map { "\($0.width.formatted()) × \($0.height.formatted()) px" }
        let duration = details.durationMilliseconds.map { milliseconds in
            let seconds = (Double(milliseconds) / 1_000).formatted(.number.precision(.fractionLength(0...3)))
            return "\(seconds) s"
        }
        let frameRate = details.framesPerSecond.map { rate in
            "\(rate.formatted(.number.precision(.fractionLength(0...2)))) fps"
        }
        let measurements = [dimensions, duration, frameRate].compactMap { $0 }
        var lines = [dimensions, duration.map { "Duration · " + $0 }, frameRate].compactMap { $0 }
        if let date = details.captureDate { lines.append("Taken · \(date.formatted(date: .abbreviated, time: .shortened))") }
        if let artist = details.artist { lines.append("Artist · " + artist) }
        if let album = details.album { lines.append("Album · " + album) }
        return (measurements.isEmpty ? nil : measurements.joined(separator: " · "), lines)
    }

    @objc func openInBrowser() {
        resolveBrowserAddress()
    }

    @objc private func copyOneDriveLink() {
        resolveBrowserAddress(copying: true)
    }

    private func resolveBrowserAddress(copying: Bool = false) {
        guard canOpenInBrowser, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window), !(window.firstResponder is NSTextView) else { return }
        let clipboard = copying ? (board: browser.transferPasteboard, changes: browser.transferPasteboard.changeCount,
            revision: browser.clipboardState.revision) : nil
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking the OneDrive address…", { [session] _ in
            try await session.selectedBrowserAddress(for: selected, in: page)
        }) { [weak self, weak window] address, browser in
            guard let self, let window, stillSelected(), canPresent(in: window), !(window.firstResponder is NSTextView) else { return }
            if let clipboard {
                guard browser.transferPasteboard === clipboard.board, clipboard.board.changeCount == clipboard.changes,
                      browser.clipboardState.revision == clipboard.revision else {
                    notice = "The clipboard changed. Choose Copy OneDrive Link again."
                    return
                }
                guard case .text = browser.clipboardWriter(address.absoluteString, []) else {
                    notice = "Couldn’t copy the OneDrive link."
                    return
                }
                browser.clipboardState.clear()
                notice = "Copied the OneDrive link."
                return
            }
            #if DEBUG
            if browser.isControlledVerification { browserAddressForVerification?(address); return }
            #endif
            if !NSWorkspace.shared.open(address) { notice = "Traverse couldn’t open OneDrive in your browser." }
        }
    }

    func stop() {
        if let draftCopy {
            draftCopy.task.cancel()
            notice = "Stopped waiting. Check OneDrive Activity for the draft copy."
            currentBrowser?.renderOneDriveStatus()
            return
        }
        guard let request else { return }
        request.task.cancel()
        if request.tracksRename {
            hasPublicationActivity = true
            notice = "Stopped waiting. Check OneDrive Activity for the rename."
        } else { notice = "OneDrive request stopped." }
        currentBrowser?.renderOneDriveStatus()
    }

    private func read<Value>(selectedID: UUID? = nil, message: String? = nil, tracksRename: Bool = false,
        deliveringAfterStop: Bool = false, requiresActiveSelectionPane: Bool = true,
        _ load: @escaping (@escaping @MainActor @Sendable () -> Bool) async throws -> Value,
        presenting deliver: @escaping (Value, BrowserViewController) -> Void) {
        guard let browser = currentBrowser, isConnected else { return }
        activityRead?.task.cancel()
        let prior = request?.task
        prior?.cancel()
        let priorDraft = draftCopy?.task
        priorDraft?.cancel()
        let id = UUID(), visit = browser.locationVisitID, tab = browser.activeID
        notice = message
        uploadProgress = nil
        hasFailure = false
        let task = Task { [weak self, weak browser] in
            let ownsVisit: @MainActor @Sendable () -> Bool = {
                guard let self, let browser, self.currentBrowser === browser,
                      self.request?.id == id, browser.activeID == tab, browser.locationVisitID == visit else { return false }
                return selectedID == nil || ((!requiresActiveSelectionPane || browser.isActiveCommandPane) && self.selected?.id == selectedID)
            }
            let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && ownsVisit() }
            defer {
                if let self, request?.id == id {
                    request = nil
                    uploadProgress = nil
                    if let message, notice == message { notice = nil }
                    currentBrowser?.renderOneDriveStatus()
                    checkLocalActivity()
                }
            }
            await prior?.value
            _ = await priorDraft?.result
            guard current() else { return }
            do {
                let value = try await load(current)
                if current() || deliveringAfterStop && ownsVisit(), let browser {
                    self?.notice = nil
                    deliver(value, browser)
                }
            } catch {
                guard let self, current() else { return }
                if let message = CloudRasterPresentation.failureMessage(error) {
                    notice = message
                    return
                }
                if let changed = error as? BrowserLocalCopyOffer.Changed {
                    notice = changed.message
                    return
                }
                let failure = error as? OneDriveFailure ?? .unavailable
                notice = (error as? FileOperationFailure)?.userMessage ?? failure.userMessage
                hasFailure = message == nil || failure == .disconnected
                if failure == .publicationNeedsReview { hasPublicationActivity = true }
                if failure == .disconnected {
                    isConnected = false
                    page = nil
                    storageStatus = nil
                    listing.clear()
                    browser?.refreshCloudStorageLocations()
                    await session.disconnect()
                    await rasters.takeWindow()?.closeAndDrain()
                }
            }
        }
        request = (id, task, tracksRename)
        browser.renderOneDriveStatus()
    }

    private func show(_ page: OneDrivePage) {
        checksumReport = nil
        sharingReport = nil
        versionReport = nil
        mediaSummary = nil
        self.page = page
        if page.reconnectIdentity != reconnectIdentity { storageStatus = nil }
        listing.show(page.items.map { .init(name: $0.name, isFolder: $0.isFolder,
            byteCount: $0.byteCount, modifiedAt: $0.modifiedAt, location: $0.containingPath) }, in: .oneDrive(page.folder),
            locationTitle: page.folder.nameSearch == nil ? nil : "Folder")
        if let selected = selectAfterNavigation {
            selectAfterNavigation = nil
            if let index = page.items.firstIndex(where: { $0.id == selected }) { listing.selectSourceIndex(index) }
        }
        currentBrowser?.updateNavigation()
        currentBrowser?.renderOneDriveStatus()
        currentBrowser?.refreshCloudStorageLocations()
        checkLocalActivity()
    }

    @objc private func disconnectHere() { ApplicationOneDrive.shared.disconnect(self) }

    @objc private func reconnectHere() { currentBrowser?.reconnectOneDrive(nil) }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        if canOpenSelection {
            let title = if page?.folder.nameSearch != nil { "Show in Folder" }
                else if selected?.isFolder == true { "Open Folder" }
                else if selected?.previewsProviderThumbnail == true { "Preview Thumbnail" }
                else if selected?.canPreviewImage == true { "Preview" }
                else { "Open Read-Only" }
            menu.addItem(BrowserMenus.item(title,
                #selector(activateSelection), target: self))
        }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item("Open Folder in New Tab", #selector(openSelectedFolderInNewTab), target: self))
        }
        if canOpenInBrowser {
            menu.addItem(BrowserMenus.item("Open in OneDrive", #selector(openInBrowser), target: self))
            menu.addItem(BrowserMenus.item("Copy OneDrive Link", #selector(copyOneDriveLink), target: self))
        }
        if canDownloadFolder {
            menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self))
        }
        if canDownload {
            menu.addItem(BrowserMenus.item(downloadGroup == nil ? "Download…" : "Download Selected Files…",
                #selector(downloadSelection), target: self))
        }
        if canBrowseVersions { menu.addItem(BrowserMenus.item("Version History…", #selector(showVersions), target: self)) }
        if canCopyEarlierVersion { menu.addItem(BrowserMenus.item("Copy Earlier OneDrive Version…", #selector(copyEarlierVersion), target: self)) }
        if canCopyEarlierVersionToOneDrivePane {
            menu.addItem(BrowserMenus.item("Copy Earlier Version to OneDrive Pane…", #selector(copyEarlierVersionToOneDrivePane), target: self))
        }
        if canRestoreEarlierVersion {
            menu.addItem(BrowserMenus.item("Restore Earlier OneDrive Version…", #selector(restoreEarlierVersion), target: self))
        }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToOneDrivePane { menu.addItem(BrowserMenus.item(copyToOneDrivePaneTitle, #selector(copyToOneDrivePane), target: self)) }
        if canMoveToOneDrivePane { menu.addItem(BrowserMenus.item(moveToOneDrivePaneTitle, #selector(moveToOneDrivePane), target: self)) }
        if canCopyToDropboxPane { menu.addItem(BrowserMenus.item("Copy to Dropbox Pane…", #selector(copyToDropboxPane), target: self)) }
        if canCopyToNextcloudPane { menu.addItem(BrowserMenus.item(copyToNextcloudPaneTitle, #selector(copyToNextcloudPane), target: self)) }
        if canCopyToGoogleDrivePane { menu.addItem(BrowserMenus.item(copyToGoogleDrivePaneTitle, #selector(copyToGoogleDrivePane), target: self)) }
        if canDuplicateSelectedFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateSelectedFile), target: self)) }
        if canDuplicateSelectedFolder { menu.addItem(BrowserMenus.item("Duplicate Folder…", #selector(duplicateSelectedFolder), target: self)) }
        if canMoveSelectedItemToTrash {
            let count = selectedTrashableItems.count
            let title = count > 1 ? "Move \(count) Items to OneDrive Recycle Bin…" : "Move to OneDrive Recycle Bin…"
            menu.addItem(BrowserMenus.item(title, #selector(moveSelectedItemToTrash), target: self))
        }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if canCheckMediaDetails { menu.addItem(BrowserMenus.item("Media Details…", #selector(showMediaDetails), target: self)) }
        if canCompareChecksum {
            menu.addItem(BrowserMenus.item("Compare OneDrive Checksum…", #selector(compareLocalChecksum), target: self))
        }
        if canCheckSharing { menu.addItem(BrowserMenus.item("Check Sharing…", #selector(showSharing), target: self)) }
        if canRenameSelectedItem { menu.addItem(BrowserMenus.item("Rename…", #selector(renameSelectedItem), target: self)) }
        if isConnected {
            if canFindNames { menu.addItem(BrowserMenus.item("Find by Name in OneDrive…", #selector(findNames), target: self)) }
            if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
            if canCreateTextFile { menu.addItem(BrowserMenus.item("New File…", #selector(createTextFile), target: self)) }
            if canUploadLocalFile { menu.addItem(BrowserMenus.item("Upload Files…", #selector(uploadLocalFile), target: self)) }
            if canUploadLocalFolder { menu.addItem(BrowserMenus.item("Upload Folder to OneDrive…", #selector(uploadLocalFolder), target: self)) }
            if canPasteLocalFile { menu.addItem(BrowserMenus.item("Paste Local File…", #selector(pasteLocalCopy), target: self)) }
            if canReviewActivity { menu.addItem(BrowserMenus.item("OneDrive Activity…", #selector(reviewActivity), target: self)) }
            if canCheckStorage { menu.addItem(BrowserMenus.item("Check OneDrive Storage", #selector(checkStorage), target: self)) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
            menu.addItem(BrowserMenus.item("Refresh", #selector(refresh), target: self))
            menu.addItem(BrowserMenus.item("Disconnect This Tab", #selector(disconnectHere), target: self))
        } else if currentBrowser?.canConnectOneDrive == true {
            menu.addItem(BrowserMenus.item("Reconnect…", #selector(reconnectHere), target: self))
        }
        return menu
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let label = page?.connectionNickname ?? page?.accountDisplayName ?? page?.driveKind.label ?? "OneDrive"
        let key = "onedrive:" + (page?.accountDisplayName ?? root.connectionID.uuidString)
        CloudConnectionPreferencesSheet.present(
            connectionKey: key,
            displayName: label,
            providerMark: .oneDrive,
            settings: browser.settings,
            in: window
        )
    }

    #if DEBUG
    var verifiedSnapshotContents: TextDocumentValue? { snapshots.values.first?.capturedContents }
    var verifiedVersionComparison: EditorComparisonPlan? { versions.verifiedComparison }
    var verifiedRasterWindow: NSWindow? { rasters.verifiedWindow }
    var versionChoiceForVerification: ((OneDriveRevisionHistory, NSView) -> CloudVersionPresentation.Choice?)?
    var versionCopyChoiceForVerification: ((OneDriveRevisionHistory, NSView) -> UUID?)?
    var versionRestoreChoiceForVerification: ((OneDriveRevisionHistory, NSView) -> UUID?)?
    var versionDownloadDestinationForVerification: (() -> URL?)?
    var downloadDestinationForVerification: (() -> URL?)?
    var downloadStagingForVerification: URL?
    var folderDownloadDestinationForVerification: (() -> URL?)?
    var publicationHistoryForVerification: OneDrivePublicationHistory? { didSet { checkLocalActivity() } }
    var uploadFolderForVerification: URL?
    var browserAddressForVerification: ((URL) -> Void)?
    var mediaAlertForVerification: ((NSAlert) -> Void)?
    var checksumFileForVerification: (() -> URL?)?
    var checksumAlertForVerification: ((NSAlert) -> Void)?
    #endif
}

struct OneDriveReconnectVisit: Equatable {
    let location: OneDriveFolderLocation
    let identity: OneDriveReconnectIdentity
    let savedConnectionID: UUID?
    let visit: UUID
    private let tab: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .oneDrive(let location) = browser.location, let owner = browser.currentOneDriveTab,
              !owner.isConnected, owner.root.connectionID == location.connectionID else { return nil }
        self.location = location
        identity = owner.reconnectIdentity
        savedConnectionID = owner.savedConnectionID
        visit = browser.locationVisitID
        tab = browser.activeID
    }

    @MainActor func isCurrent(in browser: BrowserViewController) -> Bool {
        browser.isActiveCommandPane && Self(from: browser) == self
    }
}

@MainActor extension BrowserViewController {
    func installOneDriveTab(_ owner: OneDriveTabController, replacing disconnected: OneDriveReconnectVisit? = nil,
                           nickname: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var admittedNickname = nickname
        if let disconnected {
            guard owner.isConnected, owner.reconnectIdentity == disconnected.identity, disconnected.isCurrent(in: self),
                  let previous = currentOneDriveTab else { return false }
            admittedNickname = nickname ?? tabs[activeIndex].connectionName(for: .oneDrive(previous.root))
            guard tabs[activeIndex].replaceDisconnectedOneDriveLocation(disconnected.location, with: owner.root) else { return false }
            oneDriveTabs[activeID] = owner
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .oneDrive(owner.root))
            oneDriveTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let admittedNickname { tabs[activeIndex].nameCurrentConnection(admittedNickname) }
        loadLocation(animatingTab: disconnected == nil)
        refreshCloudStorageLocations()
        return true
    }

    func loadOneDriveLocation(_ folder: OneDriveFolderLocation) {
        let owner = currentOneDriveTab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: oneDriveHost) { renderOneDriveStatus() }
        owner?.attach(to: self, location: folder)
    }

    func renderOneDriveStatus() {
        guard isOneDriveLocation else { return }
        let owner = currentOneDriveTab
        let busy = owner?.isLoading == true
        let connected = owner?.isConnected == true
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if let notice = owner?.notice { caption = notice }
        else if busy { caption = "Reading OneDrive…" }
        else if let owner, let page = owner.page {
            var details = owner.listing.statusDetails
            if page.isIncomplete { details.append(page.folder.nameSearch == nil ? "Partial listing" : "Partial search") }
            caption = details.joined(separator: " · ")
        } else { caption = "OneDrive is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if owner?.hasFailure == true { .attention }
            else if busy { .connecting }
            else { .connected }
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: "Stop the OneDrive request") { $0.currentOneDriveTab?.stop() }
        } else if !connected {
            if !canConnectOneDrive { nil }
            else if owner != nil {
                currentStatusAction(title: "Reconnect…", description: "Sign in to the same OneDrive account") { $0.reconnectOneDrive(nil) }
            } else {
                currentStatusAction(title: "Connect…", description: "Open a new OneDrive connection") { $0.connectOneDrive(nil) }
            }
        } else if owner?.page?.folder.nameSearch != nil {
            currentStatusAction(title: "Back to Folder", description: "Return to the folder searched in OneDrive") { $0.goUp(nil) }
        } else if owner?.activityUnavailable == true {
            currentStatusAction(title: "Check Again", description: "Check local OneDrive Activity") { $0.currentOneDriveTab?.checkLocalActivity() }
        } else if owner?.hasPublicationActivity == true && owner?.canReviewActivity == true {
            currentStatusAction(title: "Review…", description: "Review OneDrive Activity") { $0.currentOneDriveTab?.reviewActivity() }
        } else if owner?.hasFailure == true {
            currentStatusAction(title: "Refresh", description: "Refresh the OneDrive folder") { $0.currentOneDriveTab?.refresh() }
        } else if owner?.reportedVersionText != nil, owner?.canBrowseVersions == true {
            currentStatusAction(title: "Version History…", description: "Check earlier versions of the selected OneDrive file") {
                $0.currentOneDriveTab?.showVersions()
            }
        } else if owner?.canCheckMediaDetails == true {
            currentStatusAction(title: "Media Details…", description: "Read OneDrive details for the selected file") {
                $0.currentOneDriveTab?.showMediaDetails()
            }
        } else if owner?.canCompareChecksum == true {
            currentStatusAction(title: "Compare Checksum…", description: "Compare a local file with OneDrive’s checksum") {
                $0.currentOneDriveTab?.compareLocalChecksum()
            }
        } else if canConnectOneDrive, let owner {
            currentStatusAction(title: "Switch Account…", description: "Sign in to another OneDrive account") { [weak owner] browser in
                if let owner { ApplicationOneDrive.shared.switchAccount(from: owner, in: browser) }
            }
        } else if owner?.canCheckStorage == true {
            currentStatusAction(title: "Check Storage", description: "Read Microsoft storage quota") { $0.currentOneDriveTab?.checkStorage() }
        } else {
            currentStatusAction(title: "Refresh", description: "Refresh the OneDrive folder") { $0.currentOneDriveTab?.refresh() }
        }
        let detail = if let query = owner?.page?.folder.nameSearch { "Name Search · “\(query)”" }
            else { owner?.page?.driveKind == .business ? "Work / School drive" : "Personal drive" }
        let activity = owner?.activityUnavailable == true ? " · Activity unavailable" : ""
        let report = owner?.storageStatus ?? owner?.page?.storageAtSignIn
        let quota = report.flatMap { report -> BrowserStorageUsage? in
            guard let used = report.used, used >= 0 else { return nil }
            return .init(used: UInt64(used), limit: report.total.flatMap { $0 > 0 ? UInt64($0) : nil },
                reportedAvailable: report.remaining.flatMap(UInt64.init(exactly:)))
        }
        let identity = owner?.page?.accountDisplayName.map { " · Connected as \($0)" } ?? ""
        let condition = Self.oneDriveQuotaCondition(report?.state).map { " · " + $0 } ?? ""
        let recycleBin = report?.recycleBinBytes.flatMap { bytes in
            owner?.hasSelectedItems == false && bytes > 0 ? "Recycle Bin · " + FileSizeText.string(bytes) : nil
        }
        let metrics = [owner?.reportedVersionText, owner?.reportedFolderContents, owner?.checksumSummary,
            owner?.reportedMediaText, owner?.reportedSharingExpiration, owner?.reportedPublicationText, recycleBin]
            .compactMap { $0 }.joined(separator: " · ")
        showStatusContext(connected ? "OneDrive" + identity + " · " + detail + condition + activity : "OneDrive · Disconnected",
            action: action, progress: busy ? owner?.uploadProgress : nil, storage: connected ? quota : nil,
            metrics: connected ? metrics : nil)
        connectionIndicator.contextAction = { [weak self] in
            if connected { self?.currentOneDriveTab?.refresh() }
            else if self?.currentOneDriveTab != nil { self?.reconnectOneDrive(nil) }
            else { self?.connectOneDrive(nil) }
        }
        var indicatorText = "OneDrive · " + caption
        if let account = owner?.page?.accountDisplayName { indicatorText += "\nConnected as \(account)" }
        if let report {
            let title = owner?.storageStatus == nil ? "Microsoft storage at sign-in" : "Last checked Microsoft storage"
            indicatorText += "\n" + Self.describeOneDriveStorage(report, title: title)
                + "\nPersonal storage may include other Microsoft services."
        }
        connectionIndicator.configure(phase, detail: indicatorText, motion: settings.motion)
        validateNavigationButtons()
    }

    private static func oneDriveQuotaCondition(_ state: OneDriveStorageStatus.State?) -> String? {
        switch state {
        case .nearing: "Near capacity"
        case .critical: "Almost full"
        case .exceeded: "Quota exceeded"
        case .normal, nil: nil
        }
    }

    private static func describeOneDriveStorage(_ report: OneDriveStorageStatus, title: String) -> String {
        var details = [title]
        if let condition = oneDriveQuotaCondition(report.state) { details.append(condition) }
        if let used = report.used, let total = report.total { details.append("\(FileSizeText.string(used)) of \(FileSizeText.string(total)) used") }
        else if let used = report.used { details.append("\(FileSizeText.string(used)) used") }
        else if let total = report.total { details.append("\(FileSizeText.string(total)) total") }
        if let remaining = report.remaining { details.append("\(FileSizeText.string(remaining)) available") }
        if let bytes = report.recycleBinBytes, bytes > 0 { details.append("Recycle Bin uses \(FileSizeText.string(bytes))") }
        return details.joined(separator: " · ")
    }

    func savedOneDriveMenu(_ shortcut: OneDriveSavedSignIn.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open OneDrive", open: #selector(openOneDriveShortcut(_:)),
            manage: #selector(manageOneDriveShortcut(_:)), enabled: ApplicationOneDrive.shared.savedShortcuts.contains(shortcut) && canConnectOneDrive)
    }

    @objc private func openOneDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? OneDriveSavedSignIn.SavedShortcut else { return }
        ApplicationOneDrive.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageOneDriveShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? OneDriveSavedSignIn.SavedShortcut,
              canConnectOneDrive else { return }
        ApplicationOneDrive.shared.manage(shortcut, from: self)
    }

    func updateSavedOneDriveName(_ updated: String?, id: UUID) {
        var changed = false
        for index in tabs.indices {
            guard let owner = oneDriveTabs[tabs[index].id], owner.savedConnectionID == id else { continue }
            tabs[index].setConnectionDisplayName(updated, for: .oneDrive(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func updateOneDriveBreadcrumbs() -> Bool {
        guard case .oneDrive(let location) = location else { return false }
        let trail = currentOneDriveTab?.page?.path ?? [location]
        breadcrumbLocations = trail.map(BrowserLocation.oneDrive)
        pathControl.setBreadcrumbs(items: trail.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.oneDrive.image(maximumSize: 15) }
            return item
        }, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder in this OneDrive path."
        return true
    }

    @objc func downloadOneDriveSelection(_ sender: Any?) { currentOneDriveTab?.downloadSelection() }
    @objc func downloadOneDriveFolderSelection(_ sender: Any?) { currentOneDriveTab?.downloadFolderSelection() }
    @objc func openOneDriveFolderInNewTab(_ sender: Any?) { currentOneDriveTab?.openSelectedFolderInNewTab() }
    @objc func findNamesInOneDrive(_ sender: Any?) { currentOneDriveTab?.findNames() }
    @objc func openSpecialFolderInOneDrive(_ sender: Any?) {
        guard let name = (sender as? NSMenuItem)?.representedObject as? String,
              let folder = OneDriveSpecialFolder(rawValue: name) else { return }
        currentOneDriveTab?.openSpecialFolder(folder)
    }
    @objc func showOneDriveVersionHistory(_ sender: Any?) { currentOneDriveTab?.showVersions() }
    @objc func showOneDriveSharing(_ sender: Any?) { currentOneDriveTab?.showSharing() }
    @objc func compareOneDriveChecksum(_ sender: Any?) { currentOneDriveTab?.compareLocalChecksum() }
    @objc func openOneDriveInBrowser(_ sender: Any?) { currentOneDriveTab?.openInBrowser() }
    @objc func copyEarlierOneDriveVersion(_ sender: Any?) { currentOneDriveTab?.copyEarlierVersion() }
    @objc func copyEarlierOneDriveVersionToPane(_ sender: Any?) { currentOneDriveTab?.copyEarlierVersionToOneDrivePane() }
    @objc func restoreEarlierOneDriveVersion(_ sender: Any?) { currentOneDriveTab?.restoreEarlierVersion() }
    @objc func uploadOneDriveFile(_ sender: Any?) { currentOneDriveTab?.uploadLocalFile() }
    @objc func uploadOneDriveFolder(_ sender: Any?) { currentOneDriveTab?.uploadLocalFolder() }
}
