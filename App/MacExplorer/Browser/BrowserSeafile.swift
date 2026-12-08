import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class SeafileTabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    private struct DraftPublicationResult {
        let outcome: SeafileUploadOutcome
        let refreshed: SeafilePage?
    }

    let root: SeafileLocation
    let serverName: String
    let reconnectIdentity: SeafileReconnectIdentity
    fileprivate(set) var savedShortcut: SeafileSavedConnection.SavedShortcut?
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    private let session: SeafileSession
    private weak var browser: BrowserViewController?
    private var prepared: SeafilePage?
    private var selectAfterNavigation: UUID?
    private var request: (id: UUID, task: Task<Void, Never>, tracksUpload: Bool)?
    private var draftPublication: (id: UUID, task: Task<DraftPublicationResult, Error>)?
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private let versions = CloudVersionPresentation()
    private var versionCount: CloudVersionPresentation.ReportedCount?
    private let rasters = CloudRasterPresentation()
    private var acceptedDrops: [LocalFileDropKey] = []
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private(set) var page: SeafilePage?
    private(set) var notice: String?
    private(set) var isConnected = true
    private(set) var hasUploadActivity = false
    private(set) var activityUnavailable = false
    private(set) var hasFailure = false
    private(set) var storageStatus: SeafileStorageStatus?
    var isLoading: Bool { request != nil || draftPublication != nil }
    fileprivate var reportedVersions: String? {
        versionCount?.caption(for: page?.id, selection: listing.selectionRevision)
    }

    init(session: SeafileSession, page: SeafilePage, savedShortcut: SeafileSavedConnection.SavedShortcut? = nil) {
        self.session = session
        root = page.folder
        serverName = page.serverName
        reconnectIdentity = page.reconnectIdentity
        self.savedShortcut = savedShortcut
        prepared = page
        super.init(frame: .zero)
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.setAccessibilityLabel("Files in the current Seafile folder")
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.onRename = { [weak self] in self?.renameLibrary() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopy() }
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        listing.allowsFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.allowsUniversalTransfer(to: self, intoFolderRow: nil)
            }
            return self.checkedDrop(info) != nil
        }
        listing.acceptFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.admitUniversalTransfer(to: self, intoFolderRow: nil) { [weak self] msg in
                    self?.notice = msg
                    self?.currentBrowser?.renderSeafileStatus()
                }
            }
            return self.acceptDrop(info)
        }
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
        listing.selectionDidChange = { [weak self] in self?.currentBrowser?.renderSeafileStatus() }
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
                return listing.selectedSourceIndices.compactMap { idx -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(idx) else { return nil }
                    let item = page.items[idx]
                    guard item.canDownload || item.isFolder && canDownloadFolder else { return nil }
                    return .init(page: page.id, item: item.id, name: item.name, isFolder: item.isFolder)
                }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && draftPublication == nil && !hasFailure
            }, submit: { [weak self] file, observed, publish in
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
            })
    }

    private var currentBrowser: BrowserViewController? {
        guard let browser, !browser.isBrowserSuspended, browser.currentSeafileTab === self,
              case .seafile(let location) = browser.location, location.connectionID == root.connectionID else { return nil }
        return browser
    }

    private var selected: SeafileItem? {
        guard let index = listing.selectedSourceIndex, let items = page?.items, items.indices.contains(index) else { return nil }
        return items[index]
    }

    var canShowProperties: Bool {
        currentBrowser != nil && page?.folder.nameSearch == nil && selected != nil && !isLoading && !hasFailure && isConnected
    }
    var canOpenBrowserLink: Bool {
        canShowProperties && selected?.canOpenInBrowser == true && currentBrowser?.isActiveCommandPane == true
    }
    var canOpenSelection: Bool {
        if page?.folder.nameSearch != nil {
            return currentBrowser != nil && selected?.containingPath != nil && !isLoading && !hasFailure && isConnected
        }
        guard canShowProperties, let selected else { return false }
        return selected.isFolder || selected.canPreviewImage || snapshots.count < 8 && canOpenText(selected)
    }
    var canOpenFolderInNewTab: Bool {
        guard canShowProperties, let selected, page?.canOpenFolderInNewTab(selected) == true,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(from: browser, in: window)
    }

    var canOpenCurrentFolderInNewTab: Bool {
        guard isConnected, !isLoading, !hasFailure, let page, page.canOpenCurrentFolderInNewTab,
              let browser = currentBrowser, browser.location == .seafile(page.folder),
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(from: browser, in: window)
    }

    private func canPresentFolderTab(from browser: BrowserViewController, in window: NSWindow) -> Bool {
        currentBrowser === browser && browser.isActiveCommandPane && browser.canOpenBrowserTab
            && browser.viewIfLoaded?.window === window && window.attachedSheet == nil
            && (browser.isControlledVerification || window.isKeyWindow)
    }

    private(set) var transferProgress: BrowserViewController.StatusContextProgress?
    var canDownload: Bool {
        guard currentBrowser?.recoverableFileOperations != nil, isConnected, !hasFailure else { return false }
        if canShowProperties, let selected,
           selected.canDownload || selected.requiresDownloadStaging && downloadStagingDirectory != nil { return true }
        return !isLoading && downloadGroup != nil
    }

    private var downloadStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }
    var canDownloadFolder: Bool {
        guard canShowProperties, let selected, page?.canDownloadFolder(selected) == true, let browser = currentBrowser,
              browser.isActiveCommandPane, !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil else { return false }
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
    var canBrowseVersions: Bool {
        canShowProperties && (selected?.canDownload == true || selected?.requiresDownloadStaging == true)
            && currentBrowser?.recoverableFileOperations != nil
            && currentBrowser?.isActiveCommandPane == true
    }
    var canCopyEarlierVersion: Bool {
        canUploadFile && canShowProperties && selected?.canDownload == true && page?.canCopyEarlierVersions == true
            && currentBrowser?.hasFileCommandFocus == true
    }
    var canCopyEarlierVersionToSeafilePane: Bool { !earlierVersionPaneDestinations.isEmpty }

    private var earlierVersionPaneDestinations: [CopyDestination] {
        guard canShowProperties, request == nil, let selected, selected.canDownload || selected.requiresDownloadStaging,
              let page, let browser = currentBrowser, browser.isActiveCommandPane, browser.hasFileCommandFocus,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window,
              canPresentUpload(in: window, requiringVerificationHistory: false) else { return [] }
        return Self.copyDestinations(from: browser, in: window, receiving: page, selected: selected)
    }
    var canCheckStorage: Bool {
        currentBrowser != nil && page != nil && page?.folder.nameSearch == nil && isConnected && !isLoading && !hasFailure
    }
    var canFindNames: Bool { canCheckStorage && page?.folder.isRoot == false }
    var canBrowseLibraryCollections: Bool {
        canCheckStorage && request == nil && page?.folder.isRoot == false && currentBrowser?.isActiveCommandPane == true
    }
    var canChangeSelectedStar: Bool {
        guard ApplicationSeafile.allowsStarChanges, canBrowseLibraryCollections,
              currentBrowser?.isReadOnlyFileSession == false, let selected, let page else { return false }
        return page.canChangeStar(selected)
    }
    var canReviewTrash: Bool { canBrowseLibraryCollections }
    var canReviewLibraryHistory: Bool { canBrowseLibraryCollections && page?.canReviewLibraryHistory == true }
    var canReviewUploads: Bool {
        canCheckStorage && request == nil && uploadHistory != nil && (allowsServerChanges || hasUploadActivity || activityUnavailable)
    }
    var canUploadFile: Bool { canReviewUploads && page?.canUploadNewFile == true && currentBrowser?.isReadOnlyFileSession == false }
    var canCreateTextFile: Bool { canUploadFile && page?.canCreateNewItem == true }
    var canCreateFolder: Bool { canUploadFile && page?.canCreateNewFolder == true }
    var canCreateLibrary: Bool {
        canReviewUploads && page?.canCreateLibrary == true && currentBrowser?.isReadOnlyFileSession == false
    }
    var canRenameLibrary: Bool {
        canReviewUploads && canShowProperties && currentBrowser?.isReadOnlyFileSession == false
            && selected.map { page?.canRenameLibrary($0) == true } == true
    }
    var canDuplicateFile: Bool {
        canUploadFile && canShowProperties && selected?.canDuplicate == true && currentBrowser?.hasFileCommandFocus == true
    }
    var copyToSeafilePaneTitle: String { selected?.isFolder == true ? "Copy Folder to Seafile Pane…" : "Copy to Seafile Pane…" }
    var canCopyToSeafilePane: Bool {
        guard canShowProperties, let selected, let page,
              selected.isFolder ? page.canDownloadFolder(selected) : selected.canDuplicate, let browser = currentBrowser,
              browser.isActiveCommandPane, browser.hasFileCommandFocus, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              browser.isControlledVerification || window.isKeyWindow && window.isVisible else { return false }
        return !Self.copyDestinations(from: browser, in: window, receiving: page, selected: selected,
                                      allowingDifferentAccount: !selected.isFolder).isEmpty
    }
    var canPasteLocalFile: Bool { canUploadFile && currentBrowser?.canPasteLocalCopies == true }
    var allowsServerChanges: Bool { session.allowsServerChanges }

    private var uploadHistory: SeafileUploadHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { SeafileUploadHistory(stateDirectory: $0) }
    }
    var canEditLocalCopy: Bool {
        guard LocalTextEditorFeature.ordinaryEnabled, canShowProperties, let selected, let browser = currentBrowser,
              browser.hasFileCommandFocus, !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else { return false }
        return selected.canReadText && EditorOpeningSupport.supportsExplicitTextDraft(forFilename: selected.name)
    }

    private func canOpenText(_ item: SeafileItem) -> Bool {
        item.canReadText && EditorOpeningSupport.key(forFilename: item.name).map(EditorOpeningSupport.extensions.contains) == true
    }

    var selectedTextForPaneComparison: ConnectedTextComparisonSelection? {
        guard canShowProperties, request == nil, let page, let selected, canOpenText(selected),
              let browser = currentBrowser else { return nil }
        return .init(name: selected.name, provider: "Seafile", folderName: page.folder.name,
            isCurrent: listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.canShowProperties == true && self?.page?.id == page.id && self?.selected?.id == selected.id
            }, read: { [session] in try await session.readText(selected, in: page) },
            validate: { [session] in try await session.validateTextSelection(selected, in: page) })
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func attach(to browser: BrowserViewController, location: SeafileLocation) {
        self.browser = browser
        table.behavior = browser.settings.behavior
        InterfaceMetrics.setRowHeight(table, base: 25)
        let loaded = prepared
        prepared = nil
        if let loaded, loaded.folder == location { apply(loaded) }
        else {
            page = nil
            storageStatus = nil
            listing.clear(whileLoading: isConnected ? .seafile(location) : nil)
            if isConnected { loadCurrentFolder(location, refreshing: false) }
            else { browser.renderSeafileStatus() }
        }
    }

    func leaveVisit() {
        localFileDrag.retire()
        request?.task.cancel()
        draftPublication?.task.cancel()
        activityRead?.task.cancel()
    }

    func disconnect() -> Task<Void, Never> {
        localFileDrag.retire()
        let pending = request?.task
        let draft = draftPublication?.task
        let activity = activityRead?.task
        pending?.cancel()
        draft?.cancel()
        activity?.cancel()
        let documents = Array(snapshots.values)
        snapshots.removeAll()
        let comparison = versions.takeComparison()
        let raster = rasters.takeWindow()
        isConnected = false
        notice = nil
        prepared = nil
        selectAfterNavigation = nil
        page = nil
        storageStatus = nil
        hasUploadActivity = false
        activityUnavailable = false
        listing.clear()
        currentBrowser?.renderSeafileStatus()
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
        guard let browser = currentBrowser, case .seafile(let location) = browser.location else { return }
        loadCurrentFolder(location, refreshing: true)
    }

    private func loadCurrentFolder(_ location: SeafileLocation, refreshing: Bool) {
        read({ [session] current in
            if refreshing { return try await session.refreshFolder(location, confirming: current) }
            return try await session.list(location)
        }) { [weak self] page, _ in self?.apply(page) }
    }

    func stop() {
        if let draftPublication, !draftPublication.task.isCancelled {
            draftPublication.task.cancel()
            notice = "Stopped waiting. Check Seafile Activity for the draft copy."
            currentBrowser?.renderSeafileStatus()
            return
        }
        guard let request, !request.task.isCancelled else { return }
        request.task.cancel()
        if request.tracksUpload {
            hasUploadActivity = true
            notice = "Stopped waiting. Check Seafile Activity for any submitted change."
        } else { notice = "Seafile request stopped." }
        currentBrowser?.renderSeafileStatus()
    }

    @objc func activateSelection() {
        guard canOpenSelection, let page, let selected else { return }
        if page.folder.nameSearch != nil {
            read(selectedID: selected.id, message: "Checking the Seafile folder…",
                { [session] current in try await session.openContainingFolder(selected, in: page, confirming: current) }) { [weak self] result, browser in
                    self?.prepared = result.page
                    self?.selectAfterNavigation = result.selectedID
                    browser.navigate(to: .seafile(result.page.folder))
                }
        } else if selected.isFolder {
            read(selectedID: selected.id, { [session] _ in try await session.openFolder(selected, in: page) }) { [weak self] next, browser in
                self?.prepared = next
                browser.navigate(to: .seafile(next.folder))
            }
        } else if selected.canPreviewImage {
            guard let browser = currentBrowser, let parent = browser.viewIfLoaded?.window,
                  CloudRasterPresentation.canPresent(in: parent, from: browser) else { return }
            read(selectedID: selected.id, message: "Preparing the Seafile preview…",
                { [session] _ in try await session.readImage(selected, in: page) }) { [weak self, weak parent] snapshot, browser in
                    guard let parent else { return }
                    self?.rasters.present(snapshot, named: selected.name, provider: "Seafile", in: parent, from: browser)
                }
        } else if canEditLocalCopy, currentBrowser?.settings.cloudTextOpenMode == .editable {
            editLocalCopy()
        } else {
            read(selectedID: selected.id, message: "Opening a checked Seafile snapshot…",
                { [session] _ in try await session.readText(selected, in: page) }) { [weak self] text, browser in
                    self?.showSnapshot(text, named: selected.name, from: browser)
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

    @discardableResult private func openFolderInNewTab(_ selected: SeafileItem?) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let folderIsCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return self.page?.id == page.id && (selected == nil || self.selected?.id == selected?.id)
                && canPresentFolderTab(from: browser, in: window)
        }
        let remainsCurrent = selected == nil ? folderIsCurrent : listing.selectionIsCurrent(in: browser, matching: folderIsCurrent)
        read(selectedID: selected?.id, message: "Opening a new Seafile tab…", { [weak browser, session] current in
            let confirm: @MainActor @Sendable () -> Bool = { current() && remainsCurrent() }
            let branch = if let selected { try await session.openFolderInNewTab(selected, in: page, confirming: confirm) }
                else { try await session.openCurrentFolderInNewTab(from: page, confirming: confirm) }
            guard confirm(), let browser,
                  ApplicationSeafile.shared.installFolderTab(branch, from: page, selected: selected, in: browser) else {
                await branch.session.disconnect()
                throw SeafileFailure.changed
            }
        }) { _, _ in }
        return true
    }

    @objc func findNames() {
        guard canFindNames, let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canPresentNameSearch(in: window) else { return }
        read(message: "Finding names in Seafile…", { [weak self, weak browser, weak window, session] current -> SeafilePage? in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let title = "Find by Name in Seafile"
            let query: String?
            if let prompt = browser.operationNamePrompt { query = await prompt(title, "") }
            else {
                query = await NativeTextInputSheet(title: title, confirmTitle: "Find",
                    message: "Look for file and folder names inside “\(page.folder.name)”. Results can be partial in large folders.",
                    initial: "", fieldLabel: "Name contains") { input in
                        SeafileSession.acceptsNameSearch(input) ? nil : "Enter a valid part of a file or folder name."
                    }.choose(in: window)
            }
            guard let query else { return nil }
            guard current(), canPresentNameSearch(in: window), self.page?.id == page.id else { throw SeafileFailure.changed }
            return try await session.findNames(query, in: page)
        }) { [weak self, weak window] result, browser in
            guard let self, let window, canPresentNameSearch(in: window), let result else { return }
            prepared = result
            browser.navigate(to: .seafile(result.folder))
        }
    }

    private func canPresentNameSearch(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return browser.operationNamePrompt != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func checkStorage() {
        guard canCheckStorage, let page, currentBrowser?.isActiveCommandPane == true else { return }
        read(message: "Checking Seafile storage…", { [session] _ in try await session.checkStorage(in: page) }) { [weak self] report, _ in
            guard let self, self.page?.id == page.id else { return }
            storageStatus = report
        }
    }

    private enum StarredChoice: Sendable {
        case cancelled, empty(incomplete: Bool), located(SeafilePage, selectedID: UUID)
    }

    @objc func browseStarredItems() {
        guard canBrowseLibraryCollections, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentLibrarySheet(in: window) else { return }
        read(message: "Checking starred items in this Seafile library…",
            { [weak self, weak window, session] current -> StarredChoice in
                let report = try await session.starredItems(in: page)
                guard let self, let window, current(), self.page?.id == page.id, canPresentLibrarySheet(in: window) else { return .cancelled }
                guard !report.items.isEmpty else { return .empty(incomplete: report.isIncomplete) }
                let picker = Self.starredItemsPicker(report)
                guard let item = await picker.choose(in: window) else { return .cancelled }
                if picker.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                guard current(), self.page?.id == page.id, canPresentLibrarySheet(in: window) else { throw SeafileFailure.changed }
                let result = try await session.showStarredItem(item, in: report, from: page) {
                    current() && self.page?.id == page.id && self.canPresentLibrarySheet(in: window)
                }
                return .located(result.page, selectedID: result.selectedID)
            }) { [weak self] result, browser in
                guard let self else { return }
                switch result {
                case .cancelled: break
                case .empty(let incomplete):
                    notice = incomplete ? "No starred items could be shown from this library." : "No starred items in this library."
                case .located(let folder, let id):
                    prepared = folder
                    selectAfterNavigation = id
                    browser.navigate(to: .seafile(folder.folder))
                }
            }
    }

    static func starredItemsPicker(_ report: SeafileStarredReport) -> NativeChoiceSheet<UUID> {
        let rows = report.items.map {
            NativeChoiceSheet<UUID>.Row(title: $0.name, detail: $0.containingFolder, value: $0.id,
                icon: symbol($0.isFolder ? "folder" : "doc", $0.isFolder ? "Folder" : "File"))
        }
        return NativeChoiceSheet(title: "Starred in This Library", heading: "Choose an Item", confirm: "Show in Folder", rows: rows,
            note: report.isIncomplete ? "Some starred items couldn’t be shown." : nil,
            filterPrompt: rows.count > 8 ? "Find a starred item" : nil)
    }

    @objc func changeSelectedStar() {
        guard canChangeSelectedStar, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentLibrarySheet(in: window) else { return }
        read(selectedID: selected.id, message: "Checking this Seafile star…", deliveringAfterStop: true,
            { [weak self, weak window, session] current -> SeafileStarChange? in
                let review = try await session.reviewStar(for: selected, in: page, confirming: current)
                guard let self, let window else { return nil }
                let stillCurrent: @MainActor @Sendable () -> Bool = {
                    current() && self.page?.id == page.id && self.canPresentLibrarySheet(in: window)
                        && self.currentBrowser?.isReadOnlyFileSession == false
                }
                guard stillCurrent() else { return nil }
                let alert = NSAlert()
                alert.messageText = review.isStarred ? "Remove Seafile Star?" : "Star this Seafile File?"
                alert.informativeText = review.isStarred
                    ? "Remove “\(selected.name)” from your personal starred list."
                    : "Add “\(selected.name)” to your personal starred list."
                alert.addButton(withTitle: review.isStarred ? "Unstar" : "Star")
                alert.addButton(withTitle: "Cancel")
                let answer = await withTaskCancellationHandler {
                    await alert.beginSheetModal(for: window)
                } onCancel: {
                    Task { @MainActor in
                        if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
                    }
                }
                guard answer == .alertFirstButtonReturn, stillCurrent() else { return nil }
                self.notice = "Updating your Seafile starred list…"
                self.currentBrowser?.renderSeafileStatus()
                return try await session.changeStar(review, in: page, confirming: stillCurrent)
            }) { [weak self] result, _ in
                self?.notice = switch result {
                case .verified(true): "Starred in Seafile."
                case .verified(false): "Removed from Seafile stars."
                case .needsReview: "Seafile’s result is unconfirmed. Check Starred in This Library."
                case nil: nil
                }
            }
    }

    private enum TrashCommand: Equatable {
        case download, openFormerFolder, compare, copy

        static func available(download: Bool, openFormerFolder: Bool, compare: Bool, copy: Bool) -> [Self] {
            let commands: [(Self, Bool)] = [(.download, download), (.openFormerFolder, openFormerFolder),
                (.compare, compare), (.copy, copy)]
            return commands.compactMap { $0.1 ? $0.0 : nil }
        }
    }

    private enum TrashResult: Sendable {
        case downloaded(RecoverableOperationResult)
        case copied(SeafileUploadOutcome, SeafilePage?)
        case compared(name: String, deletedAt: Date, TextComparisonDocuments)
    }

    @objc func showLibraryTrash() {
        guard canReviewTrash, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentLibrarySheet(in: window) else { return }
        let roots = browser.chosenCloudRoots
        let copyHistory = canUploadFile && page.canCopyEarlierVersions ? uploadHistory : nil
        read(message: "Checking Seafile Library Trash…", trackingUpload: copyHistory != nil, deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> TrashResult? in
                let report = try await session.libraryTrash(in: page)
                guard let self, let browser, let window, current(), self.page?.id == page.id, canPresentLibrarySheet(in: window) else { return nil }
                #if DEBUG
                if let verify = trashForVerification, browser.isControlledVerification {
                    verify(report)
                    return nil
                }
                #endif
                let mayWriteLocally = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
                let canDownload = mayWriteLocally && report.items.contains { $0.canDownload }
                let canDownloadFolder = mayWriteLocally && RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
                    && report.items.contains { $0.canDownloadFolder }
                let canOpenFormer = canPresentFolderTab(from: browser, in: window) && report.items.contains { $0.canOpenFormerFolder }
                let canCompare = !report.isIncomplete && report.items.contains(where: \.canCompareText)
                let canCopy = copyHistory != nil && !report.isIncomplete && report.items.contains(where: \.canCopyToNewFile)
                let commands = TrashCommand.available(download: canDownload || canDownloadFolder, openFormerFolder: canOpenFormer,
                    compare: canCompare, copy: canCopy)
                let alert = Self.makeTrashAlert(report, in: page.folder, offersDownload: canDownload, offersFolderDownload: canDownloadFolder,
                    offersFormerFolder: canOpenFormer, offersComparison: canCompare, offersCopy: canCopy)
                let answer = await withTaskCancellationHandler {
                    await alert.beginSheetModal(for: window)
                } onCancel: {
                    Task { @MainActor in
                        if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
                    }
                }
                let command = answer.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard commands.indices.contains(command) else { return nil }
                guard current(), self.page?.id == page.id, canPresentLibrarySheet(in: window),
                      let listed = alert.accessoryView as? CloudFileListingView, let index = listed.selectedSourceIndex,
                      report.items.indices.contains(index) else { throw SeafileFailure.changed }
                let item = report.items[index]
                if commands[command] == .openFormerFolder {
                    let ownsSelection: @MainActor @Sendable () -> Bool = {
                        current() && self.page?.id == page.id && self.canPresentFolderTab(from: browser, in: window)
                    }
                    guard item.canOpenFormerFolder && ownsSelection() else { throw SeafileFailure.changed }
                    notice = "Checking the current Seafile folder…"
                    browser.renderSeafileStatus()
                    let opened = try await session.openFormerFolder(for: item.id, from: report, in: page, confirming: ownsSelection)
                    guard ownsSelection(), ApplicationSeafile.shared.installFormerFolder(opened, from: report, origin: page,
                            selected: item, in: browser) else {
                        await opened.session.disconnect()
                        throw SeafileFailure.changed
                    }
                    notice = nil
                    return nil
                }
                if commands[command] == .compare {
                    guard canCompare, item.canCompareText else { throw SeafileFailure.changed }
                    let ownsSelection: @MainActor @Sendable () -> Bool = {
                        current() && self.page?.id == page.id && self.canPresentLibrarySheet(in: window)
                    }
                    notice = "Checking deleted and current Seafile text…"
                    browser.renderSeafileStatus()
                    let pair = try await session.compareTrashText(item.id, from: report, in: page, confirming: ownsSelection)
                    guard ownsSelection() else { throw SeafileFailure.changed }
                    return .compared(name: item.name, deletedAt: item.deletedAt, pair)
                }
                if commands[command] == .copy {
                    guard let history = copyHistory, item.canCopyToNewFile else { throw SeafileFailure.changed }
                    let admitsCopy: @MainActor @Sendable () -> Bool = {
                        current() && self.page?.id == page.id && !browser.isReadOnlyFileSession
                            && self.canPresentLibrarySheet(in: window)
                    }
                    let proposed = CloudVersionPresentation.suggestedDownloadName(for: item.name)
                    let initial = SeafileSession.acceptsUploadName(proposed) ? proposed : "Recovered File"
                    let title = "Copy from Seafile Trash"
                    let name: String?
                    if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
                    else {
                        name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                            message: "Create a new file in “\(page.folder.name)” with this folder’s access. The deleted item stays in Library Trash.",
                            initial: initial, fieldLabel: "Copy name") {
                                SeafileSession.acceptsUploadName($0) ? nil : "Enter a valid new filename."
                            }.choose(in: window)
                    }
                    guard let name else { return nil }
                    guard admitsCopy() else { throw SeafileFailure.changed }
                    transferProgress = .init(completed: 0, total: 1)
                    notice = "Checking and copying the deleted Seafile file…"
                    browser.renderSeafileStatus()
                    let outcome = try await session.copyFileFromTrash(item.id, from: report, named: name, in: page,
                        history: history, confirming: admitsCopy)
                    let refreshed = if case .created = outcome, admitsCopy() {
                        try? await session.refreshFolder(page.folder, confirming: admitsCopy)
                    } else { nil as SeafilePage? }
                    return .copied(outcome, refreshed)
                }
                let stillOpen: @MainActor @Sendable () -> Bool = {
                    current() && self.page?.id == page.id && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                        && browser.viewIfLoaded?.window === window
                }
                let destinationForVerification: (() -> URL?)?
                #if DEBUG
                destinationForVerification = trashDownloadDestinationForVerification
                #else
                destinationForVerification = nil
                #endif
                if item.canDownloadFolder && canDownloadFolder {
                    notice = "Checking the deleted Seafile folder…"
                    browser.renderSeafileStatus()
                    let download = try await session.inspectTrashFolderDownload(item.id, from: report, in: page)
                    guard stillOpen(), canPresentLibrarySheet(in: window) else { throw SeafileFailure.changed }
                    let result = try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "Seafile Trash",
                        files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser,
                        in: window, initialCloudRoots: roots, current: stillOpen, chooseForVerification: destinationForVerification) {
                            destination, operations, roots, access, expected, ready in
                            notice = "Downloading a copy of the deleted folder…"
                            if download.fileCount > 0 { transferProgress = .init(completed: 0, total: download.fileCount) }
                            browser.renderSeafileStatus()
                            return try await session.prepareTrashFolderDownload(download, in: page, to: destination, using: operations,
                                chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self, weak browser] count in
                                    guard ready(), let self else { return }
                                    transferProgress = .init(completed: count, total: download.fileCount)
                                    browser?.renderSeafileStatus()
                                }, confirming: ready)
                        }
                    return result.map(TrashResult.downloaded)
                }
                guard canDownload, item.canDownload else { throw SeafileFailure.changed }
                notice = "Downloading a copy of the deleted file…"
                browser.renderSeafileStatus()
                let result = try await CloudDownloadPresentation.chooseAndPublish(named: item.name, provider: "Seafile Trash",
                    from: browser, in: window, initialCloudRoots: roots, current: stillOpen, chooseForVerification: destinationForVerification) {
                        target, operations, roots, access in
                        try await session.prepareTrashDownload(item.id, from: report, in: page, to: target, using: operations,
                            chosenCloudRoots: roots, retaining: access, confirming: stillOpen)
                    }
                return result.map(TrashResult.downloaded)
            }) { [weak self, weak window] result, browser in
                guard let self, let result else { return }
                switch result {
                case .downloaded(let result):
                    notice = CloudDownloadPresentation.status(for: result, completed: "Downloaded a copy from Seafile Trash.")
                case .copied(let outcome, let refreshed):
                    present(outcome, refreshed: refreshed, verb: "Copied the deleted item as")
                case .compared(let name, let deleted, let pair):
                    guard !Task.isCancelled, let window, canPresentLibrarySheet(in: window) else { return }
                    let date = deleted.formatted(date: .abbreviated, time: .shortened)
                    let labels = EditorComparisonWindow.Labels(title: "Seafile Trash Comparison", source: name,
                        left: "Deleted File · " + date, right: "Current File at the Former Location",
                        detail: "Read-only snapshots. Open Library Trash again to check for changes.", refresh: nil)
                    let opened = versions.showComparison(pair, file: name, labels: labels, in: window, from: browser)
                    notice = opened ? "Compared the deleted file with the current file at its former location." : "The comparison is busy."
                }
            }
    }

    @objc func showLibraryHistory() {
        guard canReviewLibraryHistory, let page, let parent = currentBrowser?.viewIfLoaded?.window,
              canPresentLibrarySheet(in: parent) else { return }
        read(message: "Checking Seafile library history…", { [session] _ in try await session.libraryHistory(in: page) }) {
            [weak self, weak parent] report, _ in
            guard let self, let parent, self.page?.id == page.id, canPresentLibrarySheet(in: parent) else { return }
            let alert = NSAlert()
            alert.messageText = "History of “\(report.libraryName)”"
            let count = report.entries.count
            let summary = if count == 0 { "Seafile reported no displayable updates on this page." }
                else { "\(count.formatted()) recent \(count == 1 ? "update" : "updates")." }
            alert.informativeText = summary + (report.hasEarlierEntries ? " Earlier updates are available in Seafile." : "")
                + (report.omittedEntries ? " Some server entries could not be shown." : "")
            if count > 0 {
                let listing = CloudFileListingView()
                InterfaceMetrics.setRowHeight(listing.table, base: 25)
                listing.show(report.entries.map { row in
                    .init(name: row.summary, isFolder: false, byteCount: nil, modifiedAt: row.timestamp,
                        location: row.labels.joined(separator: ", "))
                }, in: .seafile(page.folder), locationTitle: "Labels", dateTitle: "Date")
                listing.table.setAccessibilityLabel("Recent Seafile library updates")
                listing.table.tableColumn(withIdentifier: .init("name"))?.title = "Update"
                for key in ["type", "size"] { listing.table.tableColumn(withIdentifier: .init(key))?.isHidden = true }
                for (column, width) in [("name", 278.0), ("location", 146.0), ("modified", 158.0)] {
                    listing.table.tableColumn(withIdentifier: .init(column))?.width = width
                }
                listing.setFrameSize(.init(width: 620, height: min(300, 42 + CGFloat(count) * listing.table.rowHeight)))
                alert.accessoryView = listing
            }
            alert.addButton(withTitle: "Done")
            alert.beginSheetModal(for: parent)
        }
    }

    private func canPresentLibrarySheet(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
              window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return true }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    static func makeTrashAlert(_ report: SeafileTrashReport, in folder: SeafileLocation, offersDownload: Bool = false,
                               offersFolderDownload: Bool = false, offersFormerFolder: Bool = false,
                               offersComparison: Bool = false, offersCopy: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Seafile Library Trash"
        let period = "the last \(SeafileTrashReport.maximumDays) days"
        let detail: String
        if report.items.isEmpty {
            detail = report.isIncomplete ? "Some deleted items could not be shown."
                : "Seafile reported no deleted items in \(period)."
        } else {
            let count = report.items.count == 1 ? "1 deleted item" : "\(report.items.count.formatted()) deleted items"
            detail = "Showing \(count) from \(period)." + (report.isIncomplete ? " The list is incomplete." : "")
            let listed = CloudFileListingView()
            InterfaceMetrics.setRowHeight(listed.table, base: 25)
            listed.show(report.items.map {
                .init(name: $0.name, isFolder: $0.isFolder, byteCount: $0.byteCount,
                    modifiedAt: $0.deletedAt, location: $0.originalFolder)
            }, in: .seafile(folder), locationTitle: "Original Folder", dateTitle: "Date Deleted")
            listed.table.setAccessibilityLabel("Deleted items in \(report.libraryName)")
            for (column, width) in [("name", 178.0), ("location", 155), ("size", 74), ("modified", 193)] {
                listed.table.tableColumn(withIdentifier: .init(column))?.width = width
            }
            listed.table.tableColumn(withIdentifier: .init("type"))?.isHidden = true
            let rowHeight = listed.table.rowHeight + listed.table.intercellSpacing.height
            let headerHeight = max(24, listed.table.headerView?.frame.height ?? 0)
            listed.setFrameSize(.init(width: 620, height: min(260, max(72, headerHeight + rowHeight * CGFloat(report.items.count) + 12))))
            alert.accessoryView = listed
            let download = offersDownload || offersFolderDownload ? alert.addButton(withTitle: "Download a Copy…") : nil
            let former = offersFormerFolder ? alert.addButton(withTitle: "Open Former Folder") : nil
            let compare = offersComparison ? alert.addButton(withTitle: "Compare with Current…") : nil
            let copy = offersCopy ? alert.addButton(withTitle: "Copy to This Folder…") : nil
            download?.isEnabled = false
            former?.isEnabled = false
            compare?.isEnabled = false
            copy?.isEnabled = false
            listed.selectionDidChange = { [weak listed, weak download, weak former, weak compare, weak copy] in
                let item = (listed?.selectedSourceIndex).flatMap { report.items.indices.contains($0) ? report.items[$0] : nil }
                download?.isEnabled = item.map { $0.canDownload && offersDownload || $0.canDownloadFolder && offersFolderDownload } ?? false
                former?.isEnabled = item?.canOpenFormerFolder == true
                compare?.isEnabled = item?.canCompareText == true
                copy?.isEnabled = item?.canCopyToNewFile == true
            }
        }
        alert.informativeText = report.libraryName + "\n" + detail
            + (offersFormerFolder ? "\n\nOpen Former Folder shows the current folder at the recorded location in a new tab." : "")
        let done = alert.addButton(withTitle: "Done")
        if offersDownload || offersFolderDownload || offersFormerFolder || offersComparison || offersCopy { done.keyEquivalent = "\u{1b}" }
        return alert
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let browser = currentBrowser, let page, let selected,
              let window = browser.viewIfLoaded?.window else { return }
        let offersPublishing = page.canUploadNewFile && uploadHistory != nil
        read(selectedID: selected.id, message: "Reading the selected Seafile file…", { [weak self, weak browser, weak window, session] current in
            let draft = try await session.readTextForLocalDraft(selected, in: page)
            guard current(), let self, let browser, let window, browser.viewIfLoaded?.window === window
            else { throw SeafileFailure.changed }
            let origin = SeafileDraftOrigin(tab: self, folder: page.folder, original: selected,
                cached: draft.source, offersPublishing: offersPublishing)
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: selected.name,
                from: browser, in: window, connectedDraft: origin.editorDraft,
                copyMessage: "Save a local draft of this Seafile file to edit in Traverse.", whileCurrent: current)
        }) { [weak self] message, _ in self?.notice = message }
    }

    private func draftOriginal(_ original: SeafileItem, in folder: SeafileLocation) -> SeafileItem? {
        guard canCheckStorage, page?.folder.matchesNamedFolder(folder) == true else { return nil }
        return page?.items.first { $0.matchesDraftOriginal(original) }
    }

    func draftOriginalReader(_ original: SeafileItem, in folder: SeafileLocation)
        -> (@MainActor () async throws -> TextDocumentValue)? {
        guard let browser = currentBrowser, let page, let item = draftOriginal(original, in: folder) else { return nil }
        let visit = browser.locationVisitID
        return { [weak self, weak browser, session] in
            @MainActor func ownsPage() -> Bool {
                guard let self, let browser else { return false }
                return self.currentBrowser === browser && self.isConnected && self.page?.id == page.id && browser.locationVisitID == visit
            }
            guard let self, let browser, ownsPage(), !isLoading else { throw SeafileFailure.changed }
            activityRead?.task.cancel()
            let reading = CloudDraftRead { try await session.readText(item, in: page) }
            let message = "Checking the Seafile original…"
            request = (reading.id, reading.drain, false)
            notice = message
            browser.renderSeafileStatus()
            defer {
                if request?.id == reading.id {
                    request = nil
                    if notice == message { notice = nil }
                    currentBrowser?.renderSeafileStatus()
                }
            }
            let text = try await reading.result()
            guard ownsPage(), request?.id == reading.id, !reading.drain.isCancelled else { throw SeafileFailure.changed }
            return text
        }
    }

    func canPublishDraft(_ original: SeafileItem, in folder: SeafileLocation) -> Bool {
        canUploadFile && draftOriginal(original, in: folder) != nil
    }

    struct CachedDraftDestination {
        let page: SeafilePage
        let visit: UUID
        var name: String { page.path.dropFirst().map(\.name).joined(separator: " › ") }
    }

    func cachedDraftDestination(for source: SeafileCachedDraftSource) -> CachedDraftDestination? {
        guard canUploadFile, let browser = currentBrowser, let page, source.canPublish(to: page) else { return nil }
        return .init(page: page, visit: browser.locationVisitID)
    }

    func publishCachedDraft(_ contents: TextDocumentValue, named name: String, from source: SeafileCachedDraftSource,
        into target: CachedDraftDestination, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard let browser = currentBrowser, let shown = cachedDraftDestination(for: source),
              shown.page.id == target.page.id, shown.visit == target.visit,
              let history = uploadHistory, current() else { throw SeafileFailure.changed }
        return try await performDraftPublication(in: shown.page, from: browser, confirming: current) { [session] isCurrent in
            try await session.publishCachedTextCopy(contents, named: name, from: source, in: shown.page, history: history, confirming: isCurrent)
        }
    }

    func publishDraft(_ contents: TextDocumentValue, named name: String, of original: SeafileItem, in folder: SeafileLocation,
                      earlier: SeafileEarlierDraft? = nil, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> SeafileUploadOutcome {
        guard canPublishDraft(original, in: folder), let browser = currentBrowser, let page, let history = uploadHistory,
              let row = draftOriginal(original, in: folder), current() else { throw SeafileFailure.changed }
        return try await performDraftPublication(in: page, from: browser, confirming: current) { [session] isCurrent in
            try await session.publishTextCopy(contents, named: name, of: row, in: page, history: history, earlier: earlier, confirming: isCurrent)
        }
    }

    private func performDraftPublication(in page: SeafilePage, from browser: BrowserViewController,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        submitting publish: @escaping @MainActor (@escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome)
        async throws -> SeafileUploadOutcome {
        let id = UUID(), visit = browser.locationVisitID
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == page.id
                && request == nil && draftPublication?.id == id
        }
        activityRead?.task.cancel()
        let task = Task { [session] in
            let outcome = try await publish { ownsVisit() && current() && !Task.isCancelled }
            let refreshed = if case .created = outcome, ownsVisit(), !Task.isCancelled {
                try? await session.refreshFolder(page.folder, confirming: ownsVisit)
            }
                else { nil as SeafilePage? }
            return DraftPublicationResult(outcome: outcome, refreshed: refreshed)
        }
        draftPublication = (id, task)
        let message = "Publishing a draft copy to Seafile…"
        notice = message
        browser.renderSeafileStatus()
        defer {
            if draftPublication?.id == id {
                draftPublication = nil
                if notice == message { notice = nil }
                currentBrowser?.renderSeafileStatus()
                checkLocalUploadActivity()
            }
        }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        if ownsVisit() {
            switch result.outcome {
            case .created(let name, let recordRetained):
                if let refreshed = result.refreshed { apply(refreshed) }
                hasUploadActivity = hasUploadActivity || recordRetained
                notice = "Published “\(name)” to Seafile."
            case .needsReview, .stoppedWithLocalRecord:
                hasUploadActivity = true
                notice = "Check Seafile Activity for the draft copy."
            }
        }
        return result.outcome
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
        guard !copyToPane || canCopyToLocalPane else { return false }
        let panes = copyToPane ? peer.map { [$0] } ?? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let roots = browser.chosenCloudRoots
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking the Seafile folder…", deliveringAfterStop: true, requiresActiveSelectionPane: drop == nil,
            { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let download = try await session.inspectFolderDownload(selected, in: page)
                let stillSelected: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                }
                guard stillSelected(), window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification
                else { throw SeafileFailure.changed }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = folderDownloadDestinationForVerification
                #else
                verification = nil
                #endif
                return try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "Seafile",
                    files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser,
                    in: window, initialCloudRoots: roots, current: stillSelected, copyingTo: panes, dropping: drop,
                    chooseForVerification: verification) {
                        destination, operations, roots, access, expected, ready in
                        notice = "Downloading the checked Seafile folder…"
                        if download.fileCount > 0 { transferProgress = .init(completed: 0, total: download.fileCount) }
                        browser.renderSeafileStatus()
                        return try await session.prepareFolderDownload(download, in: page, to: destination, using: operations,
                            chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self, weak browser] count in
                                guard ready(), let self else { return }
                                transferProgress = .init(completed: count, total: download.fileCount)
                                if count == download.fileCount { notice = "Verifying the downloaded folder…" }
                                browser?.renderSeafileStatus()
                            }, confirming: ready)
                    }
            }) { [weak self] result, _ in
                guard let result else { return }
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied the folder to the local pane." : "Folder downloaded from Seafile.")
            }
        return true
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
            read(message: "Downloading selected Seafile files…", deliveringAfterStop: true,
                { [weak self, weak browser, weak window, session] current in
                    guard let browser, let window else { return nil as RemoteDownloadBatchPresentation? }
                    return try await CloudDownloadPresentation.publishGroup(group, provider: "Seafile", from: browser,
                        in: window, paneChoices: paneChoices, initialCloudRoots: initialCloudRoots,
                        current: { current() && selectionIsCurrent() },
                        progress: { [weak self] progress in
                            self?.transferProgress = progress
                            browser.renderSeafileStatus()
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
        let message = copyToPane ? "Copying to the local pane…" : "Downloading from Seafile…"
        read(selectedID: selected.id, message: message, { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { return nil as RecoverableOperationResult? }
            let staging = downloadStagingDirectory
            let progress = downloadProgress("Downloading from Seafile", confirming: current)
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
            let destinationForVerification: (() -> URL?)?
            #if DEBUG
            destinationForVerification = browser.isControlledVerification ? downloadDestinationForVerification : nil
            #else
            destinationForVerification = nil
            #endif
            return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: "Seafile",
                from: browser, in: window, initialCloudRoots: initialCloudRoots, current: current,
                chooseForVerification: destinationForVerification, preparing: prepare)
        }) { [weak self] result, _ in
            if let result {
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied to the local pane." : "Downloaded from Seafile.")
            }
        }
    }

    private var downloadGroup: CloudDownloadGroup<SeafileItem>? { listing.downloadGroup(from: page?.items ?? []) }

    @objc func createFolder() { create(.folder) }
    @objc func createTextFile() { create(.textFile) }

    @objc func duplicateSelectedFile() {
        guard canDuplicateFile, let original = selected, let history = uploadHistory, let browser = currentBrowser,
              let page, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        read(selectedID: original.id, message: "Preparing a Seafile copy…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let title = "Duplicate Seafile File"
            let parts = original.name as NSString, suffix = parts.pathExtension
            let suggested = parts.deletingPathExtension + " Copy" + (suffix.isEmpty ? "" : "." + suffix)
            let initial = SeafileSession.acceptsDraftName(suggested, differingFrom: original.name) ? suggested : "File Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Duplicate",
                    message: "Read the selected version of “\(original.name)” and create a new copy in “\(page.folder.name)”.",
                    initial: initial, fieldLabel: "Copy name") {
                        SeafileSession.acceptsDraftName($0, differingFrom: original.name) ? nil : "Enter a different filename."
                    }.choose(in: window)
            }
            guard let name else { return nil as (SeafileUploadOutcome, SeafilePage?)? }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && self.page?.id == page.id && self.canPresentUpload(in: window)
            }
            guard canSubmit() else { throw SeafileFailure.changed }
            let outcome = try await session.duplicateFile(original, named: name, in: page, history: history, confirming: canSubmit)
            let refreshed = if case .created = outcome, canSubmit() {
                try? await session.refreshFolder(page.folder, confirming: canSubmit)
            } else { nil as SeafilePage? }
            return (outcome, refreshed)
        }) { [weak self] result, _ in
            if let (outcome, refreshed) = result { self?.present(outcome, refreshed: refreshed, verb: "Duplicated as") }
        }
    }

    private typealias CopyDestination = CloudPaneCopyDestination<SeafilePage>

    private static func copyDestinations(from browser: BrowserViewController, in window: NSWindow,
                                         receiving source: SeafilePage, selected: SeafileItem,
                                         allowingDifferentAccount: Bool = false) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentSeafileTab, receiver.canUploadFile, let page = receiver.page else { return nil }
            let eligible = selected.isFolder ? page.canReceiveFolderCopy(selected, from: source)
                : page.canReceiveFileCopy(from: source, allowingDifferentAccount: allowingDifferentAccount)
            guard eligible else { return nil }
            if page.reconnectIdentity != source.reconnectIdentity, let account = page.reconnectIdentity.accountLabel {
                return (page, [account, page.reconnectIdentity.serverAddress] + page.path.dropFirst().map(\.name))
            }
            return (page, page.path.map(\.name))
        }
    }

    private static func copyReceiver(_ destination: CopyDestination, from browser: BrowserViewController,
                                     in window: NSWindow) -> SeafileTabController? {
        guard let peer = destination.currentBrowser(from: browser, in: window), let receiver = peer.currentSeafileTab,
              receiver.page?.id == destination.page.id, receiver.canUploadFile else { return nil }
        return receiver
    }

    @objc func copyToSeafilePane() {
        guard canCopyToSeafilePane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let title = selected.isFolder ? "Copy Folder to Seafile Pane" : "Copy to Seafile Pane"
        let destinations = Self.copyDestinations(from: browser, in: window, receiving: page, selected: selected,
                                                allowingDifferentAccount: !selected.isFolder)
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Preparing a Seafile pane copy…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window, current() else { throw SeafileFailure.changed }
            let stillSelected: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && !browser.isReadOnlyFileSession
                    && browser.viewIfLoaded?.window === window && window.attachedSheet == nil
                    && (browser.isControlledVerification || window.isKeyWindow && window.isVisible)
                    && self.currentBrowser === browser
            }
            guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            guard stillSelected(), Self.copyReceiver(destination, from: browser, in: window) != nil else { throw SeafileFailure.changed }
            if selected.isFolder {
                let source = try await session.folderPaneCopySource(selected, in: page, to: destination.page)
                guard stillSelected() else { throw SeafileFailure.changed }
                let initial = SeafileSession.acceptsNewName(source.name, kind: .folder) ? source.name : "Folder Copy"
                guard let name = await CloudUploadPresentation.reviewFolder(initial, names: source.fileNames, bytes: source.byteCount,
                    title: title, destination: destination.title, in: browser, window: window, copying: true,
                    acceptsName: { SeafileSession.acceptsNewName($0, kind: .folder) }) else { return nil }
                guard stillSelected(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else {
                    throw SeafileFailure.changed
                }
                notice = "Copying the folder to the Seafile pane…"
                browser.renderSeafileStatus()
                let report = try await receiver.receiveFolderPaneCopy(source, named: name, in: destination.page,
                    whileSourceIsCurrent: stillSelected)
                if let files = report.files, files.stop != nil {
                    return "Folder created. " + CloudUploadPresentation.message(for: files, reviewName: "Seafile Activity", copying: true).message
                }
                return switch report.folder {
                case .created(_, false): "Copied the folder to the Seafile pane."
                case .created(_, true): "Created the folder. Check Seafile Activity before copying its contents."
                case .needsReview, .stoppedWithLocalRecord: "Check the receiving pane’s Seafile Activity before trying this name again."
                }
            }
            let initial = SeafileSession.acceptsUploadName(selected.name) ? selected.name : "File Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy “\(selected.name)” to \(destination.title). The original stays in place. Anyone with access to the destination may see the copy.",
                    initial: initial, fieldLabel: "Name in Seafile") {
                        SeafileSession.acceptsUploadName($0) ? nil : "Enter a valid Seafile filename."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard stillSelected() else { throw SeafileFailure.changed }
            let source = try await session.paneCopySource(selected, in: page)
            guard stillSelected(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else { throw SeafileFailure.changed }
            notice = "Copying to the Seafile pane…"
            browser.renderSeafileStatus()
            let outcome = try await receiver.receivePaneCopy(source, named: name, in: destination.page,
                allowingDifferentAccount: true, whileSourceIsCurrent: stillSelected)
            return switch outcome {
            case .created: "Copied to the Seafile pane."
            case .needsReview, .stoppedWithLocalRecord: "Check the receiving pane’s Seafile Activity before trying this name again."
            }
        }) { [weak self] message, _ in self?.notice = message }
    }

    private func receivePaneCopy(_ source: SeafilePaneCopySource, named name: String, in expected: SeafilePage,
                                 allowingDifferentAccount: Bool = false,
                                 whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        try await receivePaneCopy(in: expected, whileSourceIsCurrent: whileSourceIsCurrent, published: { $0 },
            publishing: { session, history, current in
                try await session.copyFromConnectedFolder(source, named: name, in: expected, history: history,
                                                          allowingDifferentAccount: allowingDifferentAccount, confirming: current)
            }, delivering: { owner, outcome, refreshed in owner.present(outcome, refreshed: refreshed, verb: "Copied") })
    }

    private func receiveFolderPaneCopy(_ source: SeafileFolderPaneCopy, named name: String, in expected: SeafilePage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileFolderUploadReport {
        guard expected.canCreateNewFolder else { throw SeafileFailure.uploadUnavailable }
        return try await receivePaneCopy(in: expected, whileSourceIsCurrent: whileSourceIsCurrent, published: \.folder,
            publishing: { [weak self] session, history, current in
                try await session.copyFolderBetweenLibraries(source, named: name, in: expected, history: history,
                    confirming: current, reporting: { [weak self] completed, total in
                        guard let self, let browser = currentBrowser, current() else { return }
                        transferProgress = .init(completed: completed, total: total)
                        notice = "Copying file \(completed + 1) of \(total) to Seafile…"
                        browser.renderSeafileStatus()
                    })
            }, delivering: { owner, report, refreshed in
                owner.presentFolder(report, refreshed: refreshed, copying: true)
            })
    }

    private func receivePaneCopy<Report: Sendable>(in expected: SeafilePage, whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        published: @escaping (Report) -> SeafileUploadOutcome,
        publishing copy: @escaping (SeafileSession, SeafileUploadHistory, @escaping @MainActor @Sendable () -> Bool) async throws -> Report,
        delivering deliver: @escaping (SeafileTabController, Report, SeafilePage?) -> Void) async throws -> Report {
        guard canUploadFile, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window), page?.id == expected.id,
              whileSourceIsCurrent() else { throw SeafileFailure.changed }
        activityRead?.task.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let ownsDestination: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return currentBrowser === browser && request?.id == id && browser.activeID == tab && browser.locationVisitID == visit
                && browser.viewIfLoaded?.window === window && !browser.isReadOnlyFileSession && page?.id == expected.id
        }
        let transfer = Task { [weak self, weak window, session] in
            let result = try await copy(session, history) {
                guard let self, let window else { return false }
                return !Task.isCancelled && ownsDestination() && self.canPresentUpload(in: window) && whileSourceIsCurrent()
            }
            let refreshed = if case .created = published(result), !Task.isCancelled, ownsDestination() {
                try? await session.refreshFolder(expected.folder, confirming: ownsDestination)
            } else { nil as SeafilePage? }
            return (result, refreshed)
        }
        let drain = Task { [weak self, weak browser] in
            let result = await withTaskCancellationHandler { await transfer.result } onCancel: { transfer.cancel() }
            guard let self, request?.id == id else { return }
            let canDeliver = ownsDestination()
            request = nil
            transferProgress = nil
            guard canDeliver, let browser else { return }
            switch result {
            case .success(let result): deliver(self, result.0, result.1)
            case .failure(let error):
                notice = if error is CancellationError { "Copy stopped. Seafile Activity can check any submitted change." }
                    else if let failure = error as? FileOperationFailure { failure.userMessage }
                    else { (error as? SeafileFailure ?? .unavailable).userMessage }
            }
            browser.renderSeafileStatus()
            checkLocalUploadActivity()
        }
        request = (id, drain, true)
        notice = "Receiving a Seafile copy…"
        browser.renderSeafileStatus()
        return try await withTaskCancellationHandler { try await transfer.value.0 } onCancel: { transfer.cancel() }
    }

    private func create(_ kind: SeafileNewItemKind) {
        guard (kind == .folder ? canCreateFolder : canCreateTextFile), let history = uploadHistory, let browser = currentBrowser,
              let page, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let folder = kind == .folder
        let noun = folder ? "folder" : "file"
        read(message: "Preparing to create a Seafile \(noun)…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let title = folder ? "New Seafile Folder" : "New Seafile File"
            let initial = folder ? "Untitled Folder" : FilenamePrompt.newFileDefaultName
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = "Create an empty \(noun) in “\(page.folder.name)”. Anyone with access to the library may see it."
                    + (folder ? "" : " " + FilenamePrompt.newFileInstructions)
                name = await NativeTextInputSheet(title: title, confirmTitle: folder ? "Create Folder" : "Create File",
                    message: message,
                    initial: initial, fieldLabel: folder ? "Folder name" : "File name") { name in
                        guard !SeafileSession.acceptsNewName(name, kind: kind) else { return nil }
                        return "Enter a valid \(noun) name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (SeafileUploadOutcome, SeafilePage?)? }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && self.page?.id == page.id && self.canPresentUpload(in: window)
            }
            guard canSubmit() else { throw SeafileFailure.changed }
            let result = try await session.createNewItem(kind, named: name, in: page, history: history, confirming: canSubmit)
            let refreshed: SeafilePage?
            if case .created = result, canSubmit() { refreshed = try? await session.refreshFolder(page.folder, confirming: canSubmit) }
            else { refreshed = nil }
            return (result, refreshed)
        }) { [weak self] result, _ in
            if let (outcome, refreshed) = result { self?.present(outcome, refreshed: refreshed, verb: "Created") }
        }
    }

    @objc func uploadFile() { requestUpload() }

    @objc func createLibrary() {
        guard canCreateLibrary, let history = uploadHistory, let browser = currentBrowser, let page,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        read(message: "Preparing a new Seafile library…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let title = "New Seafile Library"
            let initial = "Untitled Library"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Library",
                    message: "Create an empty library in this Seafile account without a library password.",
                    initial: initial, fieldLabel: "Library name") { name in
                        SeafileSession.acceptsLibraryName(name) ? nil : "Enter a valid library name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (SeafileUploadOutcome, SeafilePage?)? }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && self.page?.id == page.id && self.canPresentUpload(in: window)
                    && !browser.isReadOnlyFileSession
            }
            guard admit() else { throw SeafileFailure.changed }
            let result = try await session.createLibrary(named: name, in: page, history: history, confirming: admit)
            let refreshed: SeafilePage?
            if case .created = result, admit() { refreshed = try? await session.refreshFolder(page.folder, confirming: admit) }
            else { refreshed = nil }
            return (result, refreshed)
        }) { [weak self] result, _ in
            if let (outcome, refreshed) = result { self?.present(outcome, refreshed: refreshed, verb: "Created") }
        }
    }

    @objc func renameLibrary() {
        guard canRenameLibrary, let item = selected, let page, let history = uploadHistory, let browser = currentBrowser,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        read(selectedID: item.id, message: "Preparing the Seafile library rename…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let title = "Rename Seafile Library"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, item.name) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Rename Library",
                    message: "Change the name of this library on your Seafile server.", initial: item.name, fieldLabel: "Library name") { name in
                        SeafileSession.acceptsDraftName(name, differingFrom: item.name) ? nil : "Enter a different library name."
                    }.choose(in: window)
            }
            guard let name else { return nil as (SeafileUploadOutcome, SeafilePage?)? }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.isActiveCommandPane && self.canPresentUpload(in: window)
                    && !browser.isReadOnlyFileSession
            }
            guard admit() else { throw SeafileFailure.changed }
            let result = try await session.renameLibrary(item, to: name, in: page, history: history, confirming: admit)
            let refreshed: SeafilePage?
            if case .created = result, admit() { refreshed = try? await session.refreshFolder(page.folder, confirming: admit) }
            else { refreshed = nil }
            return (result, refreshed)
        }) { [weak self] result, _ in
            if let (outcome, refreshed) = result { self?.present(outcome, refreshed: refreshed, verb: "Renamed") }
        }
    }

    @objc func uploadLocalFolder() { prepareLocalFolderUpload() }

    @discardableResult private func prepareLocalFolderUpload(_ offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard canCreateFolder, let history = uploadHistory, let browser = currentBrowser, let page, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return false }
        let originalRoots = browser.chosenCloudRoots
        read(message: offer == nil ? "Choosing a local folder to upload…" : "Checking the dropped folder…",
            trackingUpload: true, deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (SeafileFolderUploadReport, SeafilePage?)? in
                guard let self, let browser, let window, current(), canPresentUpload(in: window) else { throw SeafileFailure.changed }
                let selected = if let offer { offer.urls.first } else { await chooseLocalUploadFolder(in: window) }
                guard let directory = selected else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession && self.page?.id == page.id
                        && canPresentUpload(in: window) && offer?.isCurrent != false
                        && !KnownCloudLocation.contains(directory, including: originalRoots + browser.chosenCloudRoots)
                }
                guard admit() else { throw SeafileFailure.invalidUploadFolder }
                let lease = try await FolderAccessLease.acquireWithoutMaterializing(directory)
                guard admit() else { throw SeafileFailure.changed }
                let source = try await SeafileUploadFolder.observe(lease.url, excluding: originalRoots + browser.chosenCloudRoots,
                    retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
                guard admit(), let name = await CloudUploadPresentation.reviewFolder(source.name, names: source.fileNames,
                    bytes: source.byteCount, title: "Upload Folder to Seafile", destination: "“\(page.folder.name)” in Seafile",
                    in: browser, window: window, connectionKey: connectionPreferenceKey,
                    acceptsName: SeafileSession.acceptsUploadName) else { return nil }
                guard admit() else { throw SeafileFailure.changed }
                notice = "Creating the new Seafile folder…"
                browser.renderSeafileStatus()
                let report = try await session.uploadLocalFolder(source, named: name, in: page,
                    excluding: originalRoots + browser.chosenCloudRoots, history: history, confirming: admit,
                    reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        transferProgress = .init(completed: completed, total: total)
                        notice = "Uploading \(completed + 1) of \(total) files to Seafile…"
                        browser.renderSeafileStatus()
                    })
                let refreshed = if case .created = report.folder, admit() {
                    try? await session.refreshFolder(page.folder, confirming: admit)
                } else { nil as SeafilePage? }
                return (report, refreshed)
            }) { [weak self] result, _ in
                guard let (report, refreshed) = result else { return }
                self?.presentFolder(report, refreshed: refreshed)
            }
        return true
    }

    private func presentFolder(_ report: SeafileFolderUploadReport, refreshed: SeafilePage?, copying: Bool = false) {
        let complete = copying ? "Copied the folder to the Seafile pane." : "Uploaded the folder to Seafile."
        guard let files = report.files else {
            present(report.folder, refreshed: refreshed, verb: copying ? "Copied" : "Created")
            if copying, case .created(_, false) = report.folder { notice = complete }
            return
        }
        if let refreshed { apply(refreshed) }
        let feedback = CloudUploadPresentation.message(for: files, reviewName: "Seafile Activity", copying: copying)
        hasUploadActivity = hasUploadActivity || feedback.review
        notice = files.stop == nil ? complete : "Folder created. " + feedback.message
    }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let offer = currentBrowser?.captureLocalCopyOffer(upTo: CloudUploadGroupReport.maximumFiles) else { return }
        requestUpload(offer: offer)
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard canUploadFile, page?.id == pageID, offer.isCurrent else { return false }
        return requestUpload(offer: offer)
    }

    private func checkedDrop(_ info: NSDraggingInfo) -> LocalFileDropSource? {
        guard canUploadFile, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window),
              let source = BrowserDragDropController.captureLocalFileCopies(info, upTo: CloudUploadGroupReport.maximumFiles,
                  excluding: browser.chosenCloudRoots, controlAliases: table.behavior.controlAliasesEnabled, allowingSingleFolder: canCreateFolder),
              !acceptedDrops.contains(source.key) else { return nil }
        return source
    }

    private func acceptDrop(_ info: NSDraggingInfo) -> Bool {
        guard let source = checkedDrop(info), let browser = currentBrowser else { return false }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        let accepted = source.urls.first?.hasDirectoryPath == true ? prepareLocalFolderUpload(offer) : requestUpload(offer: offer)
        guard accepted else { return false }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    var transferProviderID: String { "seafile:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "Seafile" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderSeafileStatus()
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
            progress("Staging “\(item.name)” from Seafile…")
            let data = try await session.readPreviewBytes(item, in: page)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        fileCount > 0 && !includesFolders && canUploadFile
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard !urls.isEmpty, canUploadFile else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        guard requestUpload(offer: offer, fromStagedTransfer: true) else { return false }
        let activeTask = request?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    @discardableResult
    private func requestUpload(offer: BrowserLocalCopyOffer? = nil, fromStagedTransfer: Bool = false) -> Bool {
        guard canUploadFile, let history = uploadHistory, let browser = currentBrowser, let page, (offer != nil || browser.isActiveCommandPane),
              let window = browser.viewIfLoaded?.window else { return false }
        let presentable = fromStagedTransfer
            ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
            : canPresentUpload(in: window)
        guard presentable else { return false }
        let capturedRoots = browser.chosenCloudRoots
        typealias Outcome = CloudUploadPresentation.Result<SeafileUploadOutcome, SeafilePage>
        read(message: "Preparing a Seafile upload…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current in
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            try offer?.requireCurrent()
            let chosen: [URL]?
            if let offer { chosen = offer.urls }
            else { chosen = await chooseLocalUpload(in: window) }
            guard let files = chosen else { return nil as Outcome? }
            guard (1...CloudUploadGroupReport.maximumFiles).contains(files.count), Set(files).count == files.count
            else { throw SeafileFailure.invalidUploadGroup }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                current() && browser.isActiveCommandPane && self.page?.id == page.id && self.canPresentUpload(in: window)
                    && offer?.isCurrent != false
                    && !files.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) })
            }
            let selections = try await CloudUploadPresentation.observe(files, from: offer, in: browser,
                excluding: capturedRoots, whileCurrent: canSubmit) { file, roots, access, observed, row in
                    try await SeafileUploadSelection.observe(file, excluding: roots, retaining: access, matching: observed, listedRow: row)
            }
            if selections.count > 1 {
                guard await CloudUploadPresentation.review(selections.map(\.name), bytes: selections.map(\.byteCount),
                    destination: "“\(page.folder.name)” in Seafile", in: browser, window: window, kind: .seafile,
                    connectionKey: connectionPreferenceKey) else { return nil }
                try offer?.requireCurrent()
                guard canSubmit() else { throw SeafileFailure.changed }
                let roots = Array(Set(capturedRoots + browser.chosenCloudRoots))
                let report = try await session.uploadNewFiles(selections, excluding: roots, in: page, history: history,
                    confirming: canSubmit) { [weak self, weak browser] completed, total in
                    guard let self, let browser, canSubmit() else { return }
                    transferProgress = .init(completed: completed, total: total)
                    notice = "Uploading \(completed + 1) of \(total) files to Seafile…"
                    browser.renderSeafileStatus()
                }
                let refreshed = report.verified > 0 && canSubmit()
                    ? try? await session.refreshFolder(page.folder, confirming: canSubmit) : nil
                return .group(report, refreshed)
            }
            guard let source = selections.first else { return nil }
            let initial = SeafileSession.acceptsUploadName(source.name) ? source.name : "New File"
            let hasConflict = page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: "Upload to Seafile",
                detail: "Upload to “\(page.folder.name)”. Seafile keeps existing files and gives the copy a numbered name if needed.",
                fieldLabel: "Name in Seafile",
                confirmTitle: "Upload Copy",
                in: browser,
                window: window,
                connectionKey: connectionPreferenceKey,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid Seafile filename.",
                acceptsName: SeafileSession.acceptsUploadName
            )
            guard let name else { return nil }
            try offer?.requireCurrent()
            guard canSubmit() else { throw SeafileFailure.changed }
            notice = "Uploading a copy to Seafile…"
            browser.renderSeafileStatus()
            let roots = Array(Set(capturedRoots + browser.chosenCloudRoots))
            let result = try await session.uploadNewFile(source, named: name, in: page,
                excluding: roots, history: history, confirming: canSubmit)
            let refreshed: SeafilePage?
            if case .created = result, canSubmit() { refreshed = try? await session.refreshFolder(page.folder, confirming: canSubmit) }
            else { refreshed = nil }
            return .single(result, refreshed)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .single(let outcome, let refreshed):
                present(outcome, refreshed: refreshed, verb: "Uploaded")
            case .group(let report, let refreshed):
                if let refreshed { apply(refreshed) }
                let status = CloudUploadPresentation.message(for: report, reviewName: "Seafile Activity")
                hasUploadActivity = hasUploadActivity || status.review
                notice = status.message
            }
        }
        return true
    }

    private func present(_ outcome: SeafileUploadOutcome, refreshed: SeafilePage?, verb: String) {
        if let refreshed { apply(refreshed) }
        switch outcome {
        case .created(let name, let retained):
            hasUploadActivity = hasUploadActivity || retained
            let detail = retained ? " A local record remains in Seafile Activity." : refreshed == nil ? " Refresh to see it." : ""
            notice = "\(verb) “\(name)” in Seafile." + detail
        case .needsReview, .stoppedWithLocalRecord:
            hasUploadActivity = true
            notice = "Check Seafile Activity before trying this name again."
        }
    }

    private func chooseLocalUpload(in window: NSWindow) async -> [URL]? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return localUploadForVerification.map { [$0] } }
        #endif
        return await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose Files",
            message: "Choose up to eight local files with data, up to 4 MiB each.", allowsMultiple: true)
    }

    private func chooseLocalUploadFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return localFolderForVerification }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder", message: SeafileFailure.invalidUploadFolder.userMessage)
    }

    private enum ActivityRecord {
        case upload(SeafileUploadReview), library(SeafileLibraryReview)

        var title: String {
            switch self {
            case .upload(let record): record.title
            case .library(.creation(let record)): "New Library · " + record.name
            case .library(.rename(let record)): "Rename Library · \(record.originalName) → \(record.name)"
            }
        }
    }

    private struct ActivityReport {
        var records: [ActivityRecord] = []
        var unavailable = false
    }

    private static func activityReport(_ session: SeafileSession, in page: SeafilePage, history: SeafileUploadHistory) async throws -> ActivityReport {
        var report = ActivityReport()
        do { report.records += try await session.pendingUploads(in: page, history: history).map(ActivityRecord.upload) }
        catch SeafileFailure.activityUnavailable { report.unavailable = true }
        if session.allowsServerChanges {
            do { report.records += try await session.pendingLibraryChanges(in: page, history: history).map(ActivityRecord.library) }
            catch SeafileFailure.activityUnavailable { report.unavailable = true }
        }
        return report
    }

    @objc func reviewUploads() {
        guard canReviewUploads, let history = uploadHistory, let browser = currentBrowser, let page, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        read(message: "Opening Seafile Activity…", { [weak self, weak browser, weak window, session] current -> (Bool, Bool, String) in
            let report = try await Self.activityReport(session, in: page, history: history)
            guard let self, let browser, let window, current(), browser.isActiveCommandPane, canPresentUpload(in: window)
            else { throw SeafileFailure.changed }
            if report.records.isEmpty {
                return (report.unavailable && hasUploadActivity, report.unavailable, report.unavailable ? SeafileFailure.activityUnavailable.userMessage
                    : "There are no locally recorded Seafile changes.")
            }
            let allowsClearing = session.allowsServerChanges
            let instruction = allowsClearing ? "Check what currently uses the name on the server, or clear its local record."
                : "Check the current server state for a recorded upload."
            let message = report.unavailable ? "Part of Seafile Activity is unavailable. " + instruction : instruction
            let chosen = await CloudActivitySheet.choose(title: "Seafile Activity", names: report.records.map(\.title),
                message: message, allowsClearing: allowsClearing, in: window)
            guard let chosen, current(), browser.isActiveCommandPane, canPresentUpload(in: window) else {
                return (true, report.unavailable, "")
            }
            let record = report.records[chosen.index]
            switch (chosen.action, record) {
            case (.clear, .upload(let upload)):
                try await session.clearUpload(upload, in: page, history: history)
            case (.clear, .library(.creation(let library))):
                try await session.clearLibraryCreation(library, in: page, history: history)
            case (.clear, .library(.rename(let library))):
                try await session.clearLibraryRename(library, in: page, history: history)
            case (.check, .upload(let upload)):
                let state = try await session.checkUpload(upload, in: page, history: history)
                let note = switch state {
                case .acknowledgedCopy(let name):
                    "Seafile reported “\(name)”. Its current data matches the upload."
                case .unverifiedAcknowledgedCopy(let name):
                    "Seafile reported “\(name)”. Traverse couldn’t verify its current data."
                case .matchingCopy(let name): "“\(name)” currently matches the recorded item. The original request remains unconfirmed."
                case .noMatchingCopy: "There is no currently visible matching item. The original request remains unconfirmed."
                case .cannotIdentifyCopy: "Traverse couldn’t identify a single matching item. The original request remains unconfirmed."
                }
                return (true, report.unavailable, note)
            case (.check, .library(.creation(let library))):
                let state = try await session.checkLibraryCreation(library, in: page, history: history)
                let note = switch state {
                case .matchingEmptyLibrary: "A matching empty library is visible on Seafile."
                case .nameVacant: "There is no currently visible library with that name."
                case .cannotIdentifyLibrary: "Traverse couldn’t identify a single matching empty library."
                }
                return (true, report.unavailable, note + " The original request remains unconfirmed.")
            case (.check, .library(.rename(let library))):
                let state = try await session.checkLibraryRename(library, in: page, history: history)
                let note = switch state {
                case .newNameVisible: "The selected library currently has the requested name."
                case .originalNameVisible: "The selected library still has its original name."
                case .cannotIdentifyLibrary: "Traverse couldn’t verify the library’s current name and contents."
                }
                return (true, report.unavailable, note + " The original request remains unconfirmed.")
            }
            return (report.records.count > 1, report.unavailable, "Local record cleared.")
        }) { [weak self] result, _ in
            self?.activityUnavailable = result.1
            self?.hasUploadActivity = result.0
            self?.notice = result.2.isEmpty ? nil : result.2
        }
    }

    func checkLocalUploadActivity() {
        guard !isLoading, isConnected, let page, let history = uploadHistory, let browser = currentBrowser else { return }
        let previous = activityRead?.task
        previous?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let task = Task { [weak self, weak browser, session] in
            defer {
                if let self, activityRead?.id == id {
                    activityRead = nil
                    currentBrowser?.renderSeafileStatus()
                }
            }
            await previous?.value
            guard !Task.isCancelled else { return }
            let state: Result<ActivityReport, Error>
            do { state = .success(try await Self.activityReport(session, in: page, history: history)) }
            catch { state = .failure(error) }
            guard let self, let browser, currentBrowser === browser, browser.activeID == tab, browser.locationVisitID == visit,
                  self.page?.id == page.id, activityRead?.id == id, !isLoading, !Task.isCancelled else { return }
            switch state {
            case .success(let report):
                // An unreadable store cannot disprove an earlier pending record.
                hasUploadActivity = !report.records.isEmpty || report.unavailable && hasUploadActivity
                activityUnavailable = report.unavailable
            case .failure(let error):
                if error as? SeafileFailure == .activityUnavailable { activityUnavailable = true }
            }
        }
        activityRead = (id, task)
    }

    private func canPresentUpload(in window: NSWindow, requiringVerificationHistory: Bool = true) -> Bool {
        guard currentBrowser?.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return !requiringVerificationHistory || uploadHistoryForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private enum VersionResult: Sendable {
        case empty(isIncomplete: Bool)
        case snapshot(Date, TextDocumentValue)
        case draft(String)
        case comparison(Date, TextComparisonDocuments)
        case download(RecoverableOperationResult)
    }

    @objc func showVersions() {
        guard canBrowseVersions, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentVersions(in: window) else { return }
        let roots = browser.chosenCloudRoots
        let canDraft = canEditLocalCopy
        let revision = listing.selectionRevision
        versionCount = nil
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking Seafile version history…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> VersionResult? in
                let report = try await session.versionHistory(for: selected, in: page)
                guard let self, let browser, let window else { throw SeafileFailure.changed }
                let choiceIsCurrent: @MainActor @Sendable () -> Bool = {
                    current() && selectionIsCurrent() && browser.viewIfLoaded?.window === window
                }
                guard choiceIsCurrent(), canPresentVersions(in: window) else { throw SeafileFailure.changed }
                versionCount = .init(page: page.id, selection: revision, count: report.versions.count, isIncomplete: report.isIncomplete)
                browser.renderSeafileStatus()
                guard !report.versions.isEmpty else { return .empty(isIncomplete: report.isIncomplete) }
                let canDownload = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
                let canDraftNow = canDraft && canDownload && report.canCompare
                let staging = downloadStagingDirectory
                guard let choice = await chooseVersion(in: report, window: window, canDownload: canDownload,
                    canStage: staging != nil, canDraft: canDraftNow, current: choiceIsCurrent) else { return nil }
                guard choiceIsCurrent(), canPresentVersions(in: window),
                      let version = report.versions.first(where: { $0.id == choice.id })
                else { throw SeafileFailure.changed }
                switch choice.action {
                case .open:
                    guard snapshots.count < 8 else { return nil }
                    if choice.opensEditableDraft {
                        guard canDraftNow, !browser.isReadOnlyFileSession else { throw SeafileFailure.changed }
                        let draft = try await session.readVersionForLocalDraft(version.id, from: report, in: page)
                        guard choiceIsCurrent(), canPresentVersions(in: window) else { throw SeafileFailure.changed }
                        let origin = SeafileDraftOrigin(tab: self, folder: page.folder, original: selected, earlier: draft.source,
                            offersPublishing: page.canUploadNewFile && uploadHistory != nil)
                        let notice = try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents,
                            suggestedName: CloudVersionPresentation.suggestedDownloadName(for: selected.name), from: browser,
                            in: window, connectedDraft: origin.editorDraft,
                            copyMessage: "Save an editable local draft of this earlier Seafile version.",
                            whileCurrent: { choiceIsCurrent() && !browser.isReadOnlyFileSession })
                        return notice.map(VersionResult.draft)
                    }
                    return .snapshot(version.timestamp, try await session.readTextVersion(version.id, from: report, in: page))
                case .compare:
                    return .comparison(version.timestamp, try await session.compareTextVersion(version.id, from: report, in: page))
                case .download:
                    guard canDownload, !browser.isReadOnlyFileSession, version.canDownload,
                          !version.requiresDownloadStaging || staging != nil else { throw SeafileFailure.changed }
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
                    browser.renderSeafileStatus()
                    let progress = downloadProgress("Downloading the earlier version", confirming: downloadIsCurrent)
                    let result = try await CloudDownloadPresentation.chooseAndPublish(
                        named: CloudVersionPresentation.suggestedDownloadName(for: selected.name), provider: "Seafile",
                        from: browser, in: window, initialCloudRoots: roots, current: downloadIsCurrent,
                        chooseForVerification: destinationForVerification) { destination, operations, roots, access in
                            try await session.prepareVersionDownload(version.id, from: report, in: page, to: destination,
                                using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                                receivedBytes: progress, confirming: downloadIsCurrent)
                        }
                    return result.map(VersionResult.download)
                }
            }) { [weak self, weak window] result, browser in
                guard let self, let result else { return }
                if case .download(let settled) = result {
                    notice = CloudVersionPresentation.downloadStatus(for: settled)
                    return
                }
                if case .draft(let message) = result {
                    notice = message
                    return
                }
                guard !Task.isCancelled, selectionIsCurrent(), let window, canPresentVersions(in: window) else { return }
                switch result {
                case .empty(let incomplete):
                    notice = incomplete ? "Seafile returned no earlier versions that Traverse could show." : "Seafile returned no earlier versions."
                case .snapshot(let date, let text):
                    showSnapshot(text, named: selected.name, from: browser, savedAt: date)
                    notice = "Opened a read-only Seafile version."
                case .comparison(let date, let pair):
                    let opened = versions.showComparison(pair, provider: "Seafile", file: selected.name,
                        savedAt: date, in: window, from: browser)
                    notice = opened ? "Opened the saved and current Seafile versions." : "The comparison is busy."
                case .download, .draft: break
                }
            }
    }

    private func downloadProgress(_ title: String, confirming current: @escaping @MainActor @Sendable () -> Bool)
        -> @Sendable (Int, Int) async -> Void {
        return { @MainActor [weak self] received, total in
            guard let self, current() else { return }
            transferProgress = .init(completed: received, total: total)
            notice = "\(title) · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
            currentBrowser?.renderSeafileStatus()
        }
    }

    private enum EarlierCopyResult: Sendable {
        case empty
        case settled(SeafileUploadOutcome, SeafilePage?)
        case received(SeafileUploadOutcome)
    }

    private enum EarlierCopyTarget {
        case here(SeafileUploadHistory)
        case peer([CopyDestination])

        var inSourceFolder: Bool {
            if case .here = self { return true }
            return false
        }
    }

    @objc func copyEarlierVersion() {
        guard canCopyEarlierVersion, let history = uploadHistory else { return }
        presentEarlierVersionCopy(to: .here(history))
    }

    @objc func copyEarlierVersionToSeafilePane() {
        let destinations = earlierVersionPaneDestinations
        guard !destinations.isEmpty else { return }
        presentEarlierVersionCopy(to: .peer(destinations))
    }

    private func presentEarlierVersionCopy(to target: EarlierCopyTarget) {
        let inSourceFolder = target.inSourceFolder
        guard let selected, let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              canPresentUpload(in: window, requiringVerificationHistory: inSourceFolder) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking Seafile version history…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> EarlierCopyResult? in
            let report = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw SeafileFailure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && self.canPresentUpload(in: window, requiringVerificationHistory: inSourceFolder)
            }
            guard admit() else { throw SeafileFailure.changed }
            let rows = report.versions.filter(\.canCopyToNewFile).map {
                NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                    detail: FileSizeText.string($0.byteCount), value: $0.id)
            }
            guard !rows.isEmpty else { return .empty }
            let title = inSourceFolder ? "Copy Earlier Seafile Version" : "Copy Earlier Version to Seafile Pane"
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
            guard admit() else { throw SeafileFailure.changed }
            let destination: CopyDestination?
            switch target {
            case .here: destination = nil
            case .peer(let candidates):
                guard let chosen = await CopyDestination.choose(candidates, title: title, in: window) else { return nil }
                guard admit(), Self.copyReceiver(chosen, from: browser, in: window) != nil else { throw SeafileFailure.changed }
                destination = chosen
            }
            func acceptsName(_ name: String) -> Bool {
                if inSourceFolder { return SeafileSession.acceptsDraftName(name, differingFrom: selected.name) }
                return SeafileSession.acceptsUploadName(name)
            }
            let suggested = CloudVersionPresentation.suggestedDownloadName(for: selected.name)
            let initial = acceptsName(suggested) ? suggested : "Earlier Version Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = if let destination {
                    "Copy the selected version to \(destination.title). The original stays in place, and the copy uses the receiving folder’s access rules. If the name becomes occupied, Seafile may number the copy. Check Seafile Activity before trying again."
                } else {
                    "Create a new file from the selected version in “\(page.folder.name)”. The new file uses the folder’s access rules."
                }
                let nameSheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy", message: message,
                    initial: initial, fieldLabel: "Copy name") { input in
                        if acceptsName(input) { return nil }
                        return inSourceFolder ? "Enter a different filename." : "Enter a valid Seafile filename."
                    }
                name = await nameSheet.choose(in: window)
                if name != nil, nameSheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            }
            guard let name else { return nil }
            guard admit() else { throw SeafileFailure.changed }
            transferProgress = .init(completed: 0, total: 1)
            notice = "Checking and copying the earlier version…"
            browser.renderSeafileStatus()
            if let destination {
                let source = try await session.priorVersionPaneCopySource(version, from: report, in: page, to: destination.page)
                guard admit(), let receiver = Self.copyReceiver(destination, from: browser, in: window) else { throw SeafileFailure.changed }
                let outcome = try await receiver.receivePaneCopy(source, named: name, in: destination.page, whileSourceIsCurrent: admit)
                return .received(outcome)
            }
            guard case .here(let history) = target else { throw SeafileFailure.changed }
            let outcome = try await session.copyEarlierVersion(version, from: report, named: name, in: page,
                history: history, confirming: admit)
            let refreshed = if case .created = outcome, admit() {
                try? await session.refreshFolder(page.folder, confirming: admit)
            } else { nil as SeafilePage? }
            return .settled(outcome, refreshed)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .empty: notice = "There are no eligible earlier revisions from 1 byte through 4 MiB in this history."
            case .settled(let outcome, let refreshed): present(outcome, refreshed: refreshed, verb: "Copied the earlier version as")
            case .received(.created(_, false)): notice = "Copied the earlier version to the Seafile pane."
            case .received(.created(_, true)): notice = "Copied the earlier version. A local record remains in the receiving pane’s Seafile Activity."
            case .received(.needsReview), .received(.stoppedWithLocalRecord):
                notice = "Check the receiving pane’s Seafile Activity before trying this name again."
            }
        }
    }

    private func canPresentVersions(in window: NSWindow) -> Bool {
        guard currentBrowser?.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return versionChoiceForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private func chooseVersion(in history: SeafileRevisionHistory, window: NSWindow, canDownload: Bool, canStage: Bool, canDraft: Bool,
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
        return await versions.choose(provider: "Seafile", file: history.fileName, versions: rows,
            isIncomplete: history.isIncomplete, canCompare: history.canCompare, canOpenMore: snapshots.count < 8,
            canDownload: canDownload, canDraft: canDraft, in: window, whileCurrent: current, verification: verification)
    }

    private func showSnapshot(_ text: TextDocumentValue, named name: String, from browser: BrowserViewController, savedAt: Date? = nil) {
        let date = savedAt?.formatted(date: .abbreviated, time: .shortened)
        let switchToEdit: (() -> Void)? = (savedAt == nil && canEditLocalCopy) ? { [weak self] in self?.editLocalCopy() } : nil
        let document = NativeTextSnapshotController(contents: text, filename: name,
            title: date == nil ? nil : name + " — Saved Version",
            location: .remoteSnapshot(server: "Seafile", path: name, captured: .now),
            status: ["Read-only snapshot · Seafile", date].compactMap { $0 }.joined(separator: " · "), settings: browser.settings,
            onSwitchToEditMode: switchToEdit)
        snapshots[document.id] = document
        document.didClose = { [weak self] id in
            self?.snapshots.removeValue(forKey: id)
            self?.currentBrowser?.validateNavigationButtons()
        }
        document.show(visible: !browser.isControlledVerification)
    }

    @objc func quickLookSelection() {
        guard let selected, !selected.isFolder, let page, let browser = currentBrowser else { return }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "seafile:\(root.connectionID.uuidString):\(selected.id.uuidString):\(selected.modifiedAt?.timeIntervalSince1970 ?? 0)"
        read(selectedID: selected.id, message: "Preparing Quick Look for “\(selected.name)”…", { [session] _ in
            try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: selected.name) {
                try await session.readPreviewBytes(selected, in: page)
            }
        }) { [weak browser] url, _ in
            guard let browser else { return }
            browser.quickLook.previewStagedURL(url)
        }
    }

    @objc func showProperties() {
        guard canShowProperties, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window,
              window.isKeyWindow, window.attachedSheet == nil else { return }
        if page.folder.isRoot {
            let isCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.page?.id == page.id && self?.selected?.id == selected.id
            }
            read(selectedID: selected.id, message: "Checking Seafile library details…", { [session] _ in
                try await session.libraryProperties(for: selected, in: page)
            }) { [weak self, weak window] properties, _ in
                guard let self, let window, isCurrent(), window.isKeyWindow, window.attachedSheet == nil else { return }
                let size = properties.byteCount.map { "Size on server: " + FileSizeText.string($0) }
                let files = properties.fileCount.map { "Files on server: " + $0.formatted() }
                let modified = properties.modifiedAt?.formatted(date: .abbreviated, time: .shortened)
                presentProperties(named: selected.name, details: ["Owned Seafile library",
                    properties.serverAllowsChanges ? "Server access: Read & Write" : "Server access: Read Only",
                    size, files, modified], in: window)
            }
            return
        }
        presentProperties(named: selected.name, details: [selected.isFolder ? "Seafile folder" : "Seafile file",
            selected.byteCount.map(FileSizeText.string),
            selected.modifiedAt?.formatted(date: .abbreviated, time: .shortened)], in: window)
    }

    private func presentProperties(named name: String, details: [String?], in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = name
        alert.informativeText = details.compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }

    @objc func openInSeafile() { deliverBrowserLink(copying: false) }
    @objc func copySeafileLink() { deliverBrowserLink(copying: true) }

    private func deliverBrowserLink(copying: Bool) {
        guard canOpenBrowserLink, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, mayPresentBrowserLink(in: window) else { return }
        let board = copying ? browser.transferPasteboard : nil
        let clipboardVersion = board?.changeCount
        let clipboardRevision = browser.clipboardState.revision
        let selectionCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selectedID: selected.id, message: "Checking the Seafile link…", { [session] _ in
            try await session.selectedBrowserAddress(for: selected, in: page)
        }) { [weak self, weak window] address, browser in
            guard let self, let window, selectionCurrent(), mayPresentBrowserLink(in: window) else { return }
            if let board {
                guard browser.transferPasteboard === board, board.changeCount == clipboardVersion,
                      browser.clipboardState.revision == clipboardRevision else {
                    notice = "The clipboard changed. Choose Copy Seafile Link again."
                    return
                }
                guard case .text = browser.clipboardWriter(address.absoluteString, []) else {
                    notice = "Couldn’t copy the Seafile link."
                    return
                }
                browser.clipboardState.clear()
                notice = "Copied the Seafile link."
            } else {
                #if DEBUG
                if browser.isControlledVerification { browserLinkForVerification?(address); return }
                #endif
                if !NSWorkspace.shared.open(address) { notice = "Traverse couldn’t open the Seafile link in your browser." }
            }
        }
    }

    private func mayPresentBrowserLink(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return browserLinkForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private func read<Value: Sendable>(selectedID: UUID? = nil, message: String? = nil, trackingUpload: Bool = false,
        deliveringAfterStop: Bool = false, requiresActiveSelectionPane: Bool = true,
        _ load: @escaping (@escaping @MainActor @Sendable () -> Bool) async throws -> Value,
        delivering deliver: @escaping (Value, BrowserViewController) -> Void) {
        guard let browser = currentBrowser, isConnected else { return }
        activityRead?.task.cancel()
        let prior = request?.task
        let priorDraft = draftPublication?.task
        prior?.cancel()
        priorDraft?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        notice = message
        transferProgress = nil
        hasFailure = false
        let task = Task { [weak self, weak browser, session] in
            let ownsVisit: @MainActor @Sendable () -> Bool = {
                guard let self, let browser, self.currentBrowser === browser,
                      self.request?.id == id, browser.activeID == tab, browser.locationVisitID == visit else { return false }
                return selectedID == nil || ((!requiresActiveSelectionPane || browser.isActiveCommandPane) && self.selected?.id == selectedID)
            }
            let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && ownsVisit() }
            defer {
                if let self, request?.id == id {
                    request = nil
                    transferProgress = nil
                    if let message, notice == message { notice = nil }
                    currentBrowser?.renderSeafileStatus()
                    if trackingUpload || message == nil { checkLocalUploadActivity() }
                }
            }
            await prior?.value
            _ = await priorDraft?.result
            guard current() else { return }
            do {
                let result = try await load(current)
                if current() || deliveringAfterStop && ownsVisit(), let browser {
                    self?.notice = nil
                    deliver(result, browser)
                } else if message == nil, let self, let browser, browser.locationVisitID == visit,
                          self.currentBrowser === browser, self.request?.id == id, !Task.isCancelled {
                    hasFailure = true
                    notice = "Selection changed. Refresh this Seafile folder."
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
                let failure = error as? SeafileFailure ?? .unavailable
                notice = (error as? FileOperationFailure)?.userMessage ?? failure.userMessage
                if failure == .uploadNeedsReview { hasUploadActivity = true }
                if failure == .activityUnavailable { activityUnavailable = true }
                hasFailure = message == nil || failure == .disconnected
                if failure == .disconnected {
                    isConnected = false
                    page = nil
                    storageStatus = nil
                    hasUploadActivity = false
                    activityUnavailable = false
                    listing.clear()
                    browser?.refreshCloudStorageLocations()
                    await session.disconnect()
                    await rasters.takeWindow()?.closeAndDrain()
                }
            }
        }
        request = (id, task, trackingUpload)
        browser.renderSeafileStatus()
    }

    private func apply(_ page: SeafilePage) {
        if let browser = currentBrowser, case .seafile(let folder) = browser.location, folder != page.folder {
            guard browser.tabs[browser.activeIndex].updateSeafileFolderVersion(folder, to: page.folder) else { return }
        }
        self.page = page
        storageStatus = nil
        notice = nil
        hasFailure = false
        listing.show(page.items.map {
            .init(name: $0.name, isFolder: $0.isFolder, byteCount: $0.byteCount, modifiedAt: $0.modifiedAt, location: $0.containingPath)
        }, in: .seafile(page.folder), locationTitle: page.folder.nameSearch == nil ? nil : "Folder")
        if let selectAfterNavigation, let index = page.items.firstIndex(where: { $0.id == selectAfterNavigation }) {
            listing.selectSourceIndex(index)
        }
        selectAfterNavigation = nil
        currentBrowser?.updateNavigation()
        currentBrowser?.renderSeafileStatus()
        currentBrowser?.refreshCloudStorageLocations()
        checkLocalUploadActivity()
    }

    @objc private func disconnectHere() { ApplicationSeafile.shared.disconnect(self) }

    @objc private func reconnectHere() { currentBrowser?.reconnectSeafile(nil) }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        if canOpenSelection {
            let title = if page?.folder.nameSearch != nil { "Show in Folder" }
                else if selected?.isFolder == true { "Open Folder" }
                else if selected?.canPreviewImage == true { "Preview" }
                else { "Open Read-Only" }
            menu.addItem(BrowserMenus.item(title,
                #selector(activateSelection), target: self))
        }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item("Open Folder in New Tab", #selector(openSelectedFolderInNewTab), target: self))
        }
        if canDownload {
            menu.addItem(BrowserMenus.item(downloadGroup == nil ? "Download…" : "Download Selected Files…",
                #selector(downloadSelection), target: self))
        }
        if canDownloadFolder { menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self)) }
        if canBrowseVersions { menu.addItem(BrowserMenus.item("Version History…", #selector(showVersions), target: self)) }
        if canCopyEarlierVersion { menu.addItem(BrowserMenus.item("Copy Earlier Seafile Version…", #selector(copyEarlierVersion), target: self)) }
        if canCopyEarlierVersionToSeafilePane {
            menu.addItem(BrowserMenus.item("Copy Earlier Version to Seafile Pane…", #selector(copyEarlierVersionToSeafilePane), target: self))
        }
        if canDuplicateFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateSelectedFile), target: self)) }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToSeafilePane { menu.addItem(BrowserMenus.item(copyToSeafilePaneTitle, #selector(copyToSeafilePane), target: self)) }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canChangeSelectedStar { menu.addItem(BrowserMenus.item("Change Seafile Star…", #selector(changeSelectedStar), target: self)) }
        if canOpenBrowserLink {
            menu.addItem(BrowserMenus.item("Open in Seafile", #selector(openInSeafile), target: self))
            menu.addItem(BrowserMenus.item("Copy Seafile Link", #selector(copySeafileLink), target: self))
        }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if isConnected {
            if canFindNames { menu.addItem(BrowserMenus.item("Find by Name in Seafile…", #selector(findNames), target: self)) }
            if canBrowseLibraryCollections { menu.addItem(BrowserMenus.item("Starred in This Library…", #selector(browseStarredItems), target: self)) }
            if canReviewTrash { menu.addItem(BrowserMenus.item("Library Trash…", #selector(showLibraryTrash), target: self)) }
            if canReviewLibraryHistory { menu.addItem(BrowserMenus.item("Library History…", #selector(showLibraryHistory), target: self)) }
            if canCreateLibrary { menu.addItem(BrowserMenus.item("New Library…", #selector(createLibrary), target: self)) }
            if canRenameLibrary { menu.addItem(BrowserMenus.item("Rename Library…", #selector(renameLibrary), target: self)) }
            if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
            if canCreateTextFile { menu.addItem(BrowserMenus.item("New File…", #selector(createTextFile), target: self)) }
            if canPasteLocalFile { menu.addItem(BrowserMenus.item("Paste a Copy…", #selector(pasteLocalCopy), target: self)) }
            if canUploadFile { menu.addItem(BrowserMenus.item("Upload Files…", #selector(uploadFile), target: self)) }
            if canCreateFolder { menu.addItem(BrowserMenus.item("Upload Folder…", #selector(uploadLocalFolder), target: self)) }
            if canReviewUploads { menu.addItem(BrowserMenus.item("Upload Activity…", #selector(reviewUploads), target: self)) }
            if canCheckStorage { menu.addItem(BrowserMenus.item("Check Storage", #selector(checkStorage), target: self)) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
            menu.addItem(BrowserMenus.item("Refresh", #selector(refresh), target: self))
            menu.addItem(BrowserMenus.item("Disconnect Seafile", #selector(disconnectHere), target: self))
        } else if currentBrowser?.canConnectSeafile == true {
            menu.addItem(BrowserMenus.item("Reconnect…", #selector(reconnectHere), target: self))
        }
        return menu
    }

    private var connectionPreferenceKey: String {
        "seafile:\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: "Seafile",
            providerMark: .seafile,
            settings: browser.settings,
            in: window
        )
    }

    #if DEBUG
    var verifiedSnapshotContents: TextDocumentValue? { snapshots.values.first?.capturedContents }
    var browserLinkForVerification: ((URL) -> Void)?
    var trashForVerification: ((SeafileTrashReport) -> Void)?
    var trashDownloadDestinationForVerification: (() -> URL?)?
    var verifiedVersionComparison: EditorComparisonPlan? { versions.verifiedComparison }
    var versionChoiceForVerification: ((SeafileRevisionHistory, NSView) -> CloudVersionPresentation.Choice?)?
    var versionCopyChoiceForVerification: ((SeafileRevisionHistory, NSView) -> UUID?)?
    var versionDownloadDestinationForVerification: (() -> URL?)?
    var downloadDestinationForVerification: (() -> URL?)?
    var downloadStagingForVerification: URL?
    var folderDownloadDestinationForVerification: (() -> URL?)?
    var localUploadForVerification: URL?
    var localFolderForVerification: URL?
    var uploadHistoryForVerification: SeafileUploadHistory? { didSet { checkLocalUploadActivity() } }
    #endif
}

struct SeafileReconnectVisit: Equatable {
    let location: SeafileLocation
    let identity: SeafileReconnectIdentity
    let savedShortcut: SeafileSavedConnection.SavedShortcut?
    private let visit: UUID
    private let tab: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .seafile(let location) = browser.location, let owner = browser.currentSeafileTab,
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
    func savedSeafileMenu(_ shortcut: SeafileSavedConnection.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open Seafile", open: #selector(openSavedSeafile(_:)),
            manage: #selector(manageSeafileShortcut(_:)), enabled: canConnectSeafile && ApplicationSeafile.shared.savedShortcuts.contains(shortcut))
    }

    @objc private func openSavedSeafile(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? SeafileSavedConnection.SavedShortcut else { return }
        ApplicationSeafile.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageSeafileShortcut(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? SeafileSavedConnection.SavedShortcut,
              canConnectSeafile else { return }
        ApplicationSeafile.shared.manage(shortcut, from: self)
    }

    func updateSavedSeafileShortcut(_ updated: SeafileSavedConnection.SavedShortcut, replacing prior: SeafileSavedConnection.SavedShortcut) {
        var changed = false
        for index in tabs.indices {
            guard let owner = seafileTabs[tabs[index].id], owner.savedShortcut == prior else { continue }
            owner.savedShortcut = updated
            tabs[index].setConnectionDisplayName(updated.nickname, for: .seafile(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func installSeafileTab(_ owner: SeafileTabController, replacing disconnected: SeafileReconnectVisit? = nil,
                           nickname: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var name = nickname
        if let disconnected {
            guard owner.isConnected, owner.reconnectIdentity == disconnected.identity, disconnected.isCurrent(in: self) else { return false }
            if let prior = currentSeafileTab, name == nil {
                name = tabs[activeIndex].connectionName(for: .seafile(prior.root))
            }
            guard tabs[activeIndex].replaceDisconnectedSeafileLocation(disconnected.location, with: owner.root) else { return false }
            seafileTabs[activeID] = owner
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .seafile(owner.root))
            seafileTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let name { tabs[activeIndex].nameCurrentConnection(name) }
        loadLocation(animatingTab: disconnected == nil)
        refreshCloudStorageLocations()
        return true
    }

    func loadSeafileLocation(_ folder: SeafileLocation) {
        let owner = currentSeafileTab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: seafileHost) { renderSeafileStatus() }
        owner?.attach(to: self, location: folder)
    }

    func renderSeafileStatus() {
        guard isSeafileLocation else { return }
        let owner = currentSeafileTab
        let connected = owner?.isConnected == true
        let busy = owner?.isLoading == true
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if let notice = owner?.notice { caption = notice }
        else if busy { caption = "Reading Seafile…" }
        else if let owner, let page = owner.page {
            var detail = owner.listing.statusDetails
            if page.isIncomplete { detail.append(page.folder.nameSearch == nil ? "Partial listing" : "Partial search") }
            caption = detail.joined(separator: " · ")
        } else { caption = "Seafile is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: "Stop the Seafile request") { $0.currentSeafileTab?.stop() }
        } else if !connected {
            if !canConnectSeafile { nil }
            else if owner != nil {
                currentStatusAction(title: "Reconnect…", description: "Sign in to the same Seafile account") { $0.reconnectSeafile(nil) }
            } else {
                currentStatusAction(title: "Connect…", description: "Open a new Seafile connection") { $0.connectSeafile(nil) }
            }
        } else if owner?.page?.folder.nameSearch != nil {
            currentStatusAction(title: "Back to Folder", description: "Return to the folder searched in Seafile") { $0.goUp(nil) }
        } else if owner?.activityUnavailable == true && owner?.canReviewUploads == true {
            currentStatusAction(title: "Check Again", description: "Check this Mac’s Seafile Activity records") { $0.currentSeafileTab?.checkLocalUploadActivity() }
        } else if owner?.hasUploadActivity == true && owner?.canReviewUploads == true {
            currentStatusAction(title: "Review…", description: "Review Seafile Activity") { $0.currentSeafileTab?.reviewUploads() }
        } else if owner?.canCheckStorage == true, owner?.storageStatus == nil || !canConnectSeafile {
            currentStatusAction(title: "Check Storage", description: "Read the Seafile account quota") { $0.currentSeafileTab?.checkStorage() }
        } else if canConnectSeafile, !busy, owner?.hasFailure == false {
            currentStatusAction(title: "Switch Account…", description: "Sign in to another Seafile account") {
                ApplicationSeafile.shared.show(from: $0, choosingAnotherAccount: true)
            }
        } else {
            currentStatusAction(title: "Refresh", description: "Refresh the Seafile folder") { $0.currentSeafileTab?.refresh() }
        }
        let report = owner?.storageStatus
        let storage = report.flatMap { report -> BrowserStorageUsage? in
            guard let used = report.used.flatMap(UInt64.init(exactly:)) else { return nil }
            return .init(used: used, limit: report.total.flatMap(UInt64.init(exactly:)))
        }
        var details = if let query = owner?.page?.folder.nameSearch { "Name Search · “\(query)”" }
            else { owner?.serverName ?? "Connected" }
        if owner?.page?.allowsNewCopies == false { details = "Read-only · " + details }
        if owner?.activityUnavailable == true && owner?.page?.folder.nameSearch == nil { details += " · Activity unavailable" }
        if let account = owner?.reconnectIdentity.accountLabel { details = "Connected as \(account) · " + details }
        showStatusContext(connected ? "Seafile · " + details : "Seafile · Disconnected", action: action,
            progress: busy ? owner?.transferProgress : nil, storage: connected ? storage : nil,
            metrics: connected ? owner?.reportedVersions : nil)
        connectionIndicator.contextAction = { [weak self] in
            if connected { self?.currentSeafileTab?.refresh() }
            else if self?.currentSeafileTab != nil { self?.reconnectSeafile(nil) }
            else { self?.connectSeafile(nil) }
        }
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if busy { .connecting }
            else if owner?.hasFailure == true { .attention }
            else { .connected }
        let quota = report.map { "\n" + Self.describeSeafileStorage($0) } ?? ""
        connectionIndicator.configure(phase, detail: "Seafile · " + caption + quota, motion: settings.motion)
        validateNavigationButtons()
    }

    private static func describeSeafileStorage(_ storage: SeafileStorageStatus) -> String {
        if let used = storage.used, let total = storage.total {
            return FileSizeText.string(used) + " of " + FileSizeText.string(total) + " used"
        }
        if let used = storage.used { return FileSizeText.string(used) + " used · Quota unavailable" }
        if let total = storage.total { return FileSizeText.string(total) + " quota" }
        return "Storage unavailable"
    }

    func updateSeafileBreadcrumbs() -> Bool {
        guard case .seafile(let folder) = location else { return false }
        let trail = currentSeafileTab?.page?.path ?? [folder]
        breadcrumbLocations = trail.map(BrowserLocation.seafile)
        pathControl.setBreadcrumbs(items: trail.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.seafile.image(maximumSize: 15) ?? breadcrumbSymbol("cloud", "Seafile") }
            return item
        }, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder in this Seafile path."
        return true
    }

    @objc func downloadSeafileSelection(_ sender: Any?) { currentSeafileTab?.downloadSelection() }
    @objc func downloadSeafileFolderSelection(_ sender: Any?) { currentSeafileTab?.downloadFolderSelection() }
    @objc func openSeafileFolderInNewTab(_ sender: Any?) { currentSeafileTab?.openSelectedFolderInNewTab() }
    @objc func openSelectionInSeafile(_ sender: Any?) { currentSeafileTab?.openInSeafile() }
    @objc func copySelectedSeafileLink(_ sender: Any?) { currentSeafileTab?.copySeafileLink() }
    @objc func findNamesInSeafile(_ sender: Any?) { currentSeafileTab?.findNames() }
    @objc func browseSeafileStarredItems(_ sender: Any?) { currentSeafileTab?.browseStarredItems() }
    @objc func changeSelectedSeafileStar(_ sender: Any?) { currentSeafileTab?.changeSelectedStar() }
    @objc func showSeafileLibraryTrash(_ sender: Any?) { currentSeafileTab?.showLibraryTrash() }
    @objc func showSeafileVersionHistory(_ sender: Any?) { currentSeafileTab?.showVersions() }
    @objc func showSeafileLibraryHistory(_ sender: Any?) { currentSeafileTab?.showLibraryHistory() }
    @objc func copyEarlierSeafileVersion(_ sender: Any?) { currentSeafileTab?.copyEarlierVersion() }
    @objc func copyEarlierSeafileVersionToPane(_ sender: Any?) { currentSeafileTab?.copyEarlierVersionToSeafilePane() }
    @objc func uploadSeafileFile(_ sender: Any?) { currentSeafileTab?.uploadFile() }
    @objc func uploadSeafileFolder(_ sender: Any?) { currentSeafileTab?.uploadLocalFolder() }
    @objc func createSeafileLibrary(_ sender: Any?) { currentSeafileTab?.createLibrary() }
    @objc func renameSeafileLibrary(_ sender: Any?) { currentSeafileTab?.renameLibrary() }
    @objc func reviewSeafileUploads(_ sender: Any?) { currentSeafileTab?.reviewUploads() }
}
