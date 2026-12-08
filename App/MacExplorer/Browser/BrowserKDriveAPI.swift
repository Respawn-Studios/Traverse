import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class KDriveAPITabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    private struct Visit: Equatable {
        let id: UUID
        let location: KDriveFolderLocation
    }

    let session: KDriveRESTSession
    let root: KDriveFolderLocation
    let accountLabel: String?
    private(set) var savedShortcut: KDriveSavedConnection.SavedShortcut?
    let listing = CloudFileListingView()
    private lazy var localUploadDrop = CloudLocalFileUploadDrop(listing: listing, maximumFiles: { CloudUploadGroupReport.maximumFiles }, target: { [weak self] in
        guard let self, canReceiveLocalFile, let browser = currentBrowser, let page else { return nil }
        return (browser, page.id)
    }, upload: { [weak self] offer, page in self?.receiveLocalPaneFiles(offer, for: page) == true })
    private lazy var localFileDrag = makeLocalFileDrag()
    private weak var browser: BrowserViewController?
    private var visit: Visit?
    private var lastPage: KDriveRESTPage
    private var request: Task<Void, Never>?
    private var requestStatus: String?
    fileprivate private(set) var stopGeneration: UInt64 = 0
    private var pageAction: (id: UUID, task: Task<Void, Never>)?
    private var accountActivityRead: (id: UUID, task: Task<Void, Never>)?
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private let versions = CloudVersionPresentation()
    private let inlineRename = RemoteInlineRenameController()
    private var closed = false
    private var checkedStorageUsage: KDriveRESTStorageUsage?

    private(set) var failure: String?
    private(set) var notice: String?
    private(set) var transferProgress: BrowserViewController.StatusContextProgress?
    private(set) var hasDraftActivity = false
    private(set) var hasCopyActivity = false
    private(set) var hasRenameActivity = false
    private(set) var hasTrashActivity = false
    var busyCaption: String { requestStatus ?? "Reading kDrive…" }
    #if DEBUG
    var draftHistoryForVerification: KDriveRESTTextSaveHistory?
    var copyStateDirectoryForVerification: URL?
    var downloadDestinationForVerification: (() -> URL?)?
    #endif
    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    var isLoading: Bool { request != nil }
    var isConnected: Bool { !closed }
    var page: KDriveRESTPage? { lastPage.location == visit?.location && listing.hasPage ? lastPage : nil }
    var storageForFooter: BrowserStorageUsage? {
        guard currentBrowser != nil, let usage = checkedStorageUsage else { return nil }
        return .init(used: usage.usedBytes, limit: usage.limitBytes, title: "Reported kDrive storage")
    }
    var canOpenSelection: Bool {
        guard request == nil, let page, let index = listing.selectedSourceIndex, page.items.indices.contains(index) else { return false }
        return page.items[index].isFolder
    }

    init(session: KDriveRESTSession, root: KDriveRESTPage, savedShortcut: KDriveSavedConnection.SavedShortcut?) {
        self.session = session
        self.root = root.location
        accountLabel = root.accountLabel
        self.savedShortcut = savedShortcut
        lastPage = root
        checkedStorageUsage = root.storageUsage
        super.init(frame: .zero)
        pin(listing, inside: self)
        listing.configureStandardCloudTable(
            accessibilityLabel: "Files in the current kDrive folder",
            target: self,
            doubleAction: #selector(activateSelection),
            contextMenu: { [weak self] in self?.menu() },
            onOpen: { [weak self] in self?.activateSelection() },
            onStop: { [weak self] in self?.stop() },
            isLoading: { [weak self] in self?.isLoading == true },
            currentBrowser: { [weak self] in self?.currentBrowser },
            selectionDidChange: { [weak self] in self?.currentBrowser?.renderKDriveStatus() }
        )
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalFile() }
        table.onRename = { [weak self] in self?.renameSelectedItem() }
        table.onTrash = { [weak self] in self?.moveSelectedFileToTrash() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        localUploadDrop.install()
        localFileDrag.install()
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        let existingAllows = listing.allowsFileDrop
        let existingAccept = listing.acceptFileDrop
        listing.allowsFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.allowsUniversalTransfer(to: self, intoFolderRow: nil)
            }
            return existingAllows?(info) == true
        }
        listing.acceptFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.admitUniversalTransfer(to: self, intoFolderRow: nil) { [weak self] msg in
                    self?.notice = msg
                    self?.currentBrowser?.renderKDriveStatus()
                }
            }
            return existingAccept?(info) == true
        }
    }

    required init?(coder: NSCoder) { nil }

    private var currentBrowser: BrowserViewController? {
        guard !closed, let visit, let browser, !browser.isBrowserSuspended,
              browser.currentKDriveAPITab === self, browser.locationVisitID == visit.id,
              browser.location == .kDriveAPI(visit.location) else { return nil }
        return browser
    }

    func attach(to browser: BrowserViewController, location: KDriveFolderLocation) {
        self.browser = browser
        visit = .init(id: browser.locationVisitID, location: location)
        failure = nil
        notice = nil
        serviceVisit()
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func leaveVisit() {
        visit = nil
        localUploadDrop.retire()
        localFileDrag.retire()
        pageAction?.task.cancel()
        request?.cancel()
        accountActivityRead?.task.cancel()
    }

    func stop() {
        guard let request else { return }
        stopGeneration &+= 1
        request.cancel()
    }

    func disconnect(refreshingCloudLocations: Bool) async {
        closed = true
        leaveVisit()
        if refreshingCloudLocations, !ApplicationFileActivity.gate.isClosed,
           let browser, browser.workspace?.isClosing != true {
            browser.refreshCloudStorageLocations()
        }
        let pending = request
        let pendingAction = pageAction?.task
        let activityRead = accountActivityRead?.task
        let comparison = versions.takeComparison()
        await session.disconnect()
        await pending?.value
        await pendingAction?.value
        await activityRead?.value
        for snapshot in Array(snapshots.values) { await snapshot.closeAndDrain() }
        await comparison?.closeAndDrain()
        browser = nil
    }

    func renameSavedShortcut(_ shortcut: KDriveSavedConnection.SavedShortcut) {
        guard savedShortcut?.id == shortcut.id else { return }
        savedShortcut = shortcut
        guard root.trail.count == 1, let browser else { return }
        browser.renameCloudTabDisplayName(matching: { browser.kDriveAPITabs[$0] === self },
            nickname: shortcut.nickname, for: .kDriveAPI(root))
    }

    func closeSavedTab() {
        guard let browser, let tab = browser.tabs.first(where: { browser.kDriveAPITabs[$0.id] === self }) else { return }
        if browser.tabs.count == 1 {
            browser.kDriveAPITabs[tab.id] = nil
            browser.navigate(to: .computer)
        } else {
            browser.closeTab(id: tab.id)
        }
    }

    @objc func activateSelection() {
        guard canOpenSelection, let browser = currentBrowser, browser.isActiveCommandPane, let observed = page,
              let index = listing.selectedSourceIndex else { return }
        let selected = observed.items[index]
        if !selected.isFolder, canEditLocalCopy {
            editLocalCopy()
            return
        }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.listing.selectedSourceIndex == index
        }
        read(navigating: stillSelected) { [session] in try await session.openFolder(selected.id, in: observed) }
    }

    func refresh() {
        guard let visit, request == nil else { return }
        let observed = lastPage
        read { [session] in try await session.reopen(visit.location, from: observed) }
    }

    func nextPage() {
        guard let page, page.hasMore else { return }
        read { [session] in try await session.nextPage(in: page) }
    }

    private func serviceVisit() {
        guard let visit else { return }
        if lastPage.location == visit.location, request == nil {
            show(lastPage)
        } else {
            listing.clear(whileLoading: .kDriveAPI(visit.location))
            if request == nil {
                let observed = lastPage
                read { [session] in try await session.reopen(visit.location, from: observed) }
            }
        }
        currentBrowser?.renderKDriveStatus()
    }

    private func show(_ page: KDriveRESTPage) {
        listing.show(page.items.map { .init(name: $0.name, isFolder: $0.isFolder,
            byteCount: $0.byteCount, modifiedAt: nil) }, in: .kDriveAPI(page.location))
        checkAccountActivity(in: page)
    }

    private func read(navigating: (@MainActor () -> Bool)? = nil, preserving settledNotice: String? = nil,
                      _ work: @escaping @Sendable () async throws -> KDriveRESTPage) {
        guard let owner = visit, currentBrowser != nil, request == nil else { return }
        failure = nil
        notice = settledNotice
        request = Task { [weak self] in
            let result: Result<KDriveRESTPage, Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            guard let self else { return }
            request = nil
            guard !closed else { return }
            if case .success(let page) = result { lastPage = page }
            guard visit == owner, let browser = currentBrowser else { serviceVisit(); return }
            switch result {
            case .success(let updated):
                if navigating?() == true {
                    browser.navigate(to: .kDriveAPI(updated.location))
                    return
                }
                guard updated.location == owner.location else { serviceVisit(); return }
                show(updated)
            case .failure(is CancellationError):
                if settledNotice == nil { failure = "The kDrive request was stopped." }
            case .failure(let error):
                if let settledNotice { notice = settledNotice + " Refresh to update the file list." }
                else { failure = (error as? KDriveRESTFailure)?.userMessage ?? "Could not read the kDrive folder." }
            }
            browser.renderKDriveStatus()
        }
        currentBrowser?.renderKDriveStatus()
    }
}

extension KDriveRESTFailure {
    var userMessage: String {
        switch self {
        case .invalidGrant: "Enter the Drive ID and a valid Infomaniak API token."
        case .accessDenied: "kDrive declined access. Check the Drive ID and the token’s drive and user_info scopes."
        case .changed: "The checked kDrive location changed. Refresh or reconnect."
        case .busy: "Wait for the current kDrive request to finish."
        case .responseLimit: "The kDrive response exceeded Traverse’s browsing limit."
        case .unexpectedReply: "Traverse couldn’t verify this response from kDrive."
        case .unavailable: "kDrive couldn’t be reached."
        case .folderDownloadUnavailable: "Choose a smaller private folder with supported names. Traverse accepts up to 16 files, 8 subfolders, four levels and 4 MiB of data."
        case .downloadStagingUnavailable: "Traverse couldn’t prepare private space for the kDrive download."
        }
    }
}

@MainActor extension BrowserViewController {
    @objc func uploadKDriveFile(_ sender: Any?) { currentKDriveAPITab?.uploadFile() }
    @objc func downloadKDriveFolder(_ sender: Any?) { currentKDriveAPITab?.downloadFolderSelection() }
    @objc func reviewKDriveFileCopies(_ sender: Any?) { currentKDriveAPITab?.reviewFileCopies() }
    @objc func reviewKDriveRenames(_ sender: Any?) { currentKDriveAPITab?.reviewRenames() }
    @objc func reviewKDriveTrash(_ sender: Any?) { currentKDriveAPITab?.reviewTrash() }
    @objc func reviewKDriveTrashActivity(_ sender: Any?) { currentKDriveAPITab?.reviewTrashActivity() }
    @objc func showKDriveVersionHistory(_ sender: Any?) { currentKDriveAPITab?.showVersionHistory() }
    @objc func openKDriveFolderInNewTab(_ sender: Any?) { currentKDriveAPITab?.openSelectedFolderInNewTab() }
    @objc func restoreEarlierKDriveVersion(_ sender: Any?) { currentKDriveAPITab?.restoreEarlierVersion() }

    func savedKDriveAPIMenu(_ shortcut: KDriveSavedConnection.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open kDrive", open: #selector(openSavedKDriveAPI(_:)),
            manage: #selector(manageSavedKDriveAPI(_:)), enabled: canAddNetworkConnection
                && ApplicationKDriveAPI.shared.savedShortcuts.contains(shortcut))
    }

    @objc private func openSavedKDriveAPI(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? KDriveSavedConnection.SavedShortcut else { return }
        ApplicationKDriveAPI.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageSavedKDriveAPI(_ item: NSMenuItem) {
        guard canAddNetworkConnection, let shortcut = item.representedObject as? KDriveSavedConnection.SavedShortcut,
              ApplicationKDriveAPI.shared.savedShortcuts.contains(shortcut) else { return }
        ApplicationKDriveAPI.shared.manage(shortcut, from: self)
    }

    func installKDriveAPITab(_ owner: KDriveAPITabController, nickname: String? = nil) -> Bool {
        installCloudTab(location: .kDriveAPI(owner.root), nickname: nickname) { kDriveAPITabs[$0] = owner }
    }

    func loadKDriveAPILocation(_ location: KDriveFolderLocation) {
        let owner = currentKDriveAPITab.flatMap { $0.root.connectionID == location.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: kDriveAPIHost) { renderKDriveStatus() }
        owner?.attach(to: self, location: location)
    }

    func updateKDriveBreadcrumbs() -> Bool {
        guard case .kDriveAPI(let folder) = location else { return false }
        let parts = folder.trail.indices.map { index in
            KDriveFolderLocation(connectionID: folder.connectionID, driveName: folder.driveName,
                trail: Array(folder.trail.prefix(index + 1)))
        }
        applyCloudBreadcrumbs(prefix: "kDrive", stops: parts.map { .kDriveAPI($0) }, titles: parts.map(\.name),
            rootImage: BrowserProviderMark.webDAV(.kDrive).image(maximumSize: 15))
        return true
    }

    func renderKDriveStatus() {
        guard isKDriveAPILocation else { return }
        let owner = currentKDriveAPITab
        let busy = owner?.isLoading == true
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if busy { caption = owner?.busyCaption ?? "Reading kDrive…" }
        else if let failure = owner?.failure { caption = failure }
        else if let notice = owner?.notice { caption = notice }
        else if let owner, let page = owner.page {
            var details = owner.listing.statusDetails
            if page.hasMore { details.append("More items available") }
            caption = details.joined(separator: " · ")
        } else { caption = "kDrive is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: "Stop the kDrive request") { $0.currentKDriveAPITab?.stop() }
        } else if owner?.page?.hasMore == true {
            currentStatusAction(title: "Next Page", description: "Show more items in this kDrive folder") { $0.currentKDriveAPITab?.nextPage() }
        } else if owner?.hasTrashActivity == true {
            currentStatusAction(title: "Trash Activity…", description: "Check unconfirmed kDrive moves to Trash") { $0.currentKDriveAPITab?.reviewTrashActivity() }
        } else if owner?.hasRenameActivity == true {
            currentStatusAction(title: "Rename & Move Activity…", description: "Check unconfirmed kDrive renames and moves") { $0.currentKDriveAPITab?.reviewRenames() }
        } else if owner?.hasCopyActivity == true {
            currentStatusAction(title: "Copy Activity…", description: "Check unconfirmed kDrive copies") { $0.currentKDriveAPITab?.reviewFileCopies() }
        } else if owner?.hasDraftActivity == true {
            currentStatusAction(title: "Activity…", description: "Review kDrive saves and local backups") { $0.currentKDriveAPITab?.reviewOriginalSaves() }
        } else if owner?.canCheckStorage == true {
            currentStatusAction(title: "Check Storage", description: "Read storage reported by kDrive") { $0.currentKDriveAPITab?.checkStorage() }
        } else if owner != nil {
            currentStatusAction(title: "Refresh", description: "Refresh the kDrive folder") { $0.currentKDriveAPITab?.refresh() }
        } else { nil }
        let context = owner.map { owner in
            ["kDrive API", owner.accountLabel.map { "Connected as \($0)" }, owner.root.driveName]
                .compactMap { $0 }.joined(separator: " · ")
        } ?? "kDrive API"
        showStatusContext(context, action: action, progress: owner?.transferProgress, storage: owner?.storageForFooter)
        let phase: ConnectionIndicatorPhase = if owner?.isConnected != true { .disconnected }
            else if busy { .connecting }
            else if owner?.failure != nil { .attention }
            else { .connected }
        connectionIndicator.contextAction = nil
        connectionIndicator.configure(phase, detail: "kDrive · " + caption, motion: settings.motion)
        validateNavigationButtons()
    }
}

extension KDriveAPITabController {
    fileprivate struct DraftVisit {
        let visit: UUID
        let page: KDriveRESTPage
    }

    fileprivate var draftHistory: KDriveRESTTextSaveHistory? {
        #if DEBUG
        if let draftHistoryForVerification { return draftHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(KDriveRESTTextSaveHistory.init(stateDirectory:))
    }

    private var copyStateDirectory: URL? {
        #if DEBUG
        if let copyStateDirectoryForVerification { return copyStateDirectoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }

    private func isDisplaying(_ origin: DraftVisit) -> Bool {
        currentBrowser != nil && visit?.id == origin.visit && page?.id == origin.page.id
    }

    private func canPresent(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        #if DEBUG
        if let browser = currentBrowser, browser.isControlledVerification, browser.viewIfLoaded?.window === window { return true }
        #endif
        return window.isKeyWindow
    }

    private func runPageAction<Value: Sendable>(_ title: String, for origin: DraftVisit, deliveringSettlement: Bool = false,
        _ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        guard isDisplaying(origin), request == nil else { throw KDriveRESTFailure.changed }
        try Task.checkCancellation()
        let previousActivity = accountActivityRead?.task
        previousActivity?.cancel()
        let action = CloudDraftRead(work)
        request = action.drain
        requestStatus = title
        failure = nil
        currentBrowser?.renderKDriveStatus()
        defer {
            request = nil
            requestStatus = nil
            if isDisplaying(origin) {
                if previousActivity != nil { checkAccountActivity(in: origin.page) }
                currentBrowser?.renderKDriveStatus()
            } else if !closed { serviceVisit() }
        }
        let result = try await action.result(deliveringSettlement: deliveringSettlement)
        guard deliveringSettlement || isDisplaying(origin) else { throw KDriveRESTFailure.changed }
        return result
    }

    private var selectedTextDraft: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard request == nil, pageAction == nil, failure == nil, let visit,
              let page, page.canOfferTextDraft, let index = listing.selectedSourceIndex,
              draftHistory != nil || copyStateDirectory != nil,
              page.items.indices.contains(index), page.items[index].canOfferTextDraft,
              currentBrowser?.isReadOnlyFileSession == false, LocalTextEditorFeature.ordinaryEnabled else { return nil }
        return (.init(visit: visit.id, page: page), page.items[index], index)
    }

    var canEditLocalCopy: Bool {
        guard selectedTextDraft != nil, let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView) else { return false }
        return canPresent(in: window)
    }

    private var selectedItem: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard request == nil, pageAction == nil, failure == nil, let visit, let page, page.canOfferFileDownload,
              let index = listing.selectedSourceIndex, page.items.indices.contains(index),
              let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window,
              !(window.firstResponder is NSTextView), canPresent(in: window) else { return nil }
        return (.init(visit: visit.id, page: page), page.items[index], index)
    }

    private var selectedStoredFile: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard let selected = selectedItem, selected.item.canBrowseVersions else { return nil }
        return selected
    }

    private var selectedFolderForNewTab: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard canOpenSelection, pageAction == nil, failure == nil, let visit, let page, let index = listing.selectedSourceIndex,
              let browser = currentBrowser, browser.isActiveCommandPane, browser.canOpenBrowserTab,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView), canPresent(in: window),
              !ApplicationFileActivity.gate.isClosed else { return nil }
        let item = page.items[index]
        guard page.canOpenFolderInNewTab(item.id) else { return nil }
        return (.init(visit: visit.id, page: page), item, index)
    }

    var canOpenFolderInNewTab: Bool { selectedFolderForNewTab != nil }

    @objc func openSelectedFolderInNewTab() {
        guard let selected = selectedFolderForNewTab, let browser = currentBrowser, let window = browser.viewIfLoaded?.window
        else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        let wantedStop = stopGeneration
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = {
                remainsSelected() && self.stopGeneration == wantedStop && browser.isActiveCommandPane
                    && browser.canOpenBrowserTab && browser.viewIfLoaded?.window === window && self.canPresent(in: window)
                    && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            guard current() else { return nil }
            let opened = try await runPageAction("Opening another kDrive tab…", for: selected.owner) { [session] in
                try await session.openFolderInNewTab(selected.item.id, in: selected.owner.page, confirming: current)
            }
            guard current(), ApplicationKDriveAPI.shared.installFolderTab(opened, from: selected.owner.page,
                selecting: selected.item.id, in: browser) else {
                await opened.session.disconnect()
                return nil
            }
            return nil
        }
    }

    private var selectedDownload: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard let browser = currentBrowser, !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let selected = selectedStoredFile, selected.item.canDownloadToMac,
              selected.item.canDownload || copyStateDirectory != nil else { return nil }
        return selected
    }

    private var selectedDownloadFolder: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, browser.recoverableFileOperations != nil,
              let selected = selectedItem, selected.owner.page.canOfferFolderDownload(selected.item) else { return nil }
        return selected
    }

    var canDownloadFolder: Bool { selectedDownloadFolder != nil }

    var canShowVersionHistory: Bool { selectedStoredFile != nil }
    var canRestoreEarlierVersion: Bool {
        guard let source = selectedStoredFile else { return false }
        return source.owner.page.canOfferOriginalTextDraft && source.item.canOfferTextDraft && draftHistory != nil
            && currentBrowser?.isReadOnlyFileSession == false && !ApplicationFileActivity.gate.isClosed
    }
    private var selectedRenameItem: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard currentBrowser?.isReadOnlyFileSession == false, copyStateDirectory != nil, let selected = selectedItem else { return nil }
        let canRename = if selected.item.isFolder { selected.owner.page.canOfferEmptyFolderRename }
            else { selected.owner.page.canOfferFileRename && selected.item.canOfferRename }
        return canRename ? selected : nil
    }

    var canRenameSelectedItem: Bool { selectedRenameItem != nil }

    private var selectedFileForTrash: (owner: DraftVisit, item: KDriveRESTItem, index: Int)? {
        guard currentBrowser?.isReadOnlyFileSession == false, copyStateDirectory != nil, !ApplicationFileActivity.gate.isClosed,
              let selected = selectedItem, selected.owner.page.canOfferFileTrash, selected.item.canOfferRename else { return nil }
        return selected
    }

    var canMoveSelectedFileToTrash: Bool { selectedFileForTrash != nil }
    var canReviewTrashActivity: Bool { canReviewRenames && !ApplicationFileActivity.gate.isClosed }

    var canReviewRenames: Bool {
        guard copyStateDirectory != nil, page != nil, request == nil, pageAction == nil,
              let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window else { return false }
        return canPresent(in: window)
    }

    private func checkAccountActivity(in page: KDriveRESTPage) {
        let previous = accountActivityRead?.task
        previous?.cancel()
        guard let visit, let state = copyStateDirectory, !ApplicationFileActivity.gate.isClosed else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        let id = UUID()
        let task = Task { [weak self, session] in
            defer { if self?.accountActivityRead?.id == id { self?.accountActivityRead = nil } }
            await previous?.value
            guard !Task.isCancelled else { return }
            async let copies = try? session.pendingFileCopies(in: page, history: .init(stateDirectory: state))
            async let renames = try? session.pendingRenames(in: page, history: .init(stateDirectory: state))
            async let trash = try? session.pendingFileTrash(in: page, history: .init(stateDirectory: state))
            let (copyRecords, renameRecords, trashRecords) = await (copies, renames, trash)
            guard !Task.isCancelled, let self, accountActivityRead?.id == id, isDisplaying(origin),
                  !ApplicationFileActivity.gate.isClosed else { return }
            let copiesPending = copyRecords.map { !$0.isEmpty } ?? hasCopyActivity
            let renamesPending = renameRecords.map { !$0.isEmpty } ?? hasRenameActivity
            let trashPending = trashRecords.map { !$0.isEmpty } ?? hasTrashActivity
            guard copiesPending != hasCopyActivity || renamesPending != hasRenameActivity || trashPending != hasTrashActivity else { return }
            hasCopyActivity = copiesPending
            hasRenameActivity = renamesPending
            hasTrashActivity = trashPending
            currentBrowser?.renderKDriveStatus()
        }
        accountActivityRead = (id, task)
    }

    #if DEBUG
    var snapshotForVerification: NativeTextSnapshotController? { snapshots.values.first }
    var versionComparisonForVerification: EditorComparisonPlan? { versions.verifiedComparison }
    #endif

    var canCopyToLocalPane: Bool {
        guard selectedDownload != nil || canDownloadFolder, let browser = currentBrowser else { return false }
        return !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty
    }

    var localPaneCopyTitle: String { canDownloadFolder ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }

    @objc func downloadSelection() { downloadSelectedFile(toPane: false) }
    @objc func downloadFolderSelection() { downloadSelectedFolder(toPane: false) }

    @objc func copyToLocalPane() {
        guard canCopyToLocalPane else { return }
        if canDownloadFolder { downloadSelectedFolder(toPane: true) }
        else { downloadSelectedFile(toPane: true) }
    }

    private func downloadSelectedFolder(toPane: Bool) {
        guard let selected = selectedDownloadFolder, let browser = currentBrowser, let window = browser.viewIfLoaded?.window
        else { return }
        let destinations = toPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let roots = browser.chosenCloudRoots
        let capturedStop = stopGeneration
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = {
                remainsSelected() && self.stopGeneration == capturedStop && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
                    && browser.isActiveCommandPane && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
            }
            guard current(), canPresent(in: window) else { return nil }
            let folder = try await runPageAction("Checking the kDrive folder…", for: selected.owner) { [session] in
                try await session.inspectFolderDownload(selected.item.id, in: selected.owner.page, confirming: current)
            }
            guard current(), canPresent(in: window) else { return nil }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = downloadDestinationForVerification
            #else
            chooseForVerification = nil
            #endif
            let result = try await CloudDownloadPresentation.chooseAndPublishFolder(named: folder.name, provider: "kDrive",
                files: folder.fileCount, folders: folder.folderCount, bytes: folder.logicalBytes, from: browser,
                in: window, initialCloudRoots: roots, current: current, copyingTo: destinations,
                chooseForVerification: chooseForVerification) { [self, browser] destination, operations, roots, access, expected, ready in
                    let report: @MainActor @Sendable (Int) -> Void = { [weak self, weak browser] completed in
                        guard let self, ready() else { return }
                        transferProgress = .init(completed: completed, total: folder.fileCount)
                        if completed == folder.fileCount { requestStatus = "Verifying the kDrive folder…" }
                        browser?.renderKDriveStatus()
                    }
                    return try await runPageAction("Downloading the checked kDrive folder…", for: selected.owner,
                        deliveringSettlement: true) { [self, browser, session] in
                        if folder.fileCount > 0 { transferProgress = .init(completed: 0, total: folder.fileCount) }
                        browser.renderKDriveStatus()
                        defer { transferProgress = nil }
                        return try await session.prepareFolderDownload(folder, in: selected.owner.page, to: destination,
                            using: operations, chosenCloudRoots: roots, retaining: access, observing: expected,
                            progress: report, confirming: ready)
                    }
                }
            let caption = toPane ? "Copied the folder to the local pane." : "Downloaded a verified folder from kDrive."
            return result.map { CloudDownloadPresentation.status(for: $0, completed: caption) }
        }
    }

    private func downloadSelectedFile(toPane: Bool) {
        guard let selected = selectedDownload, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let peerDestinations = toPane ? CloudDownloadPresentation.paneDestinations(from: browser) : []
        let initialRoots = browser.chosenCloudRoots
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return stillSelected() && self.currentBrowser === browser && browser.isActiveCommandPane
                    && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window && self.canPresent(in: window)
                    && !ApplicationFileActivity.gate.isClosed && !Task.isCancelled
            }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = browser.isControlledVerification ? downloadDestinationForVerification : nil
            #else
            chooseForVerification = nil
            #endif
            let prepare: CloudDownloadPresentation.Prepare = {
                    destination, operations, roots, access in
                    // Deliver a prepared plan so the shared presenter can discard it after a retired visit.
                    try await self.runPageAction("Downloading from kDrive…", for: selected.owner, deliveringSettlement: true) { [self] in
                        let stateDirectory = selected.item.canDownload ? nil : copyStateDirectory
                        if let stateDirectory {
                            try await AppStoragePreparation.owner(for: stateDirectory).prepare()
                            guard current() else { throw KDriveRESTFailure.changed }
                        }
                        defer {
                            if transferProgress != nil {
                                transferProgress = nil
                                currentBrowser?.renderKDriveStatus()
                            }
                        }
                        return try await session.prepareFileDownload(id: selected.item.id, in: selected.owner.page, to: destination,
                            using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: stateDirectory,
                            receivedBytes: { [weak self] received, total in
                                guard let self, current() else { return }
                                transferProgress = .init(completed: received, total: total)
                                if received == total { requestStatus = "Verifying the kDrive download…" }
                                currentBrowser?.renderKDriveStatus()
                            }, confirming: current)
                    }
                }
            let result = if toPane {
                try await CloudDownloadPresentation.copyToPane(named: selected.item.name, from: browser, in: window,
                    destinations: peerDestinations, initialCloudRoots: initialRoots, current: current, preparing: prepare)
            } else {
                try await CloudDownloadPresentation.chooseAndPublish(named: selected.item.name, provider: "kDrive",
                    from: browser, in: window, initialCloudRoots: initialRoots, current: current,
                    chooseForVerification: chooseForVerification, preparing: prepare)
            }
            let caption = toPane ? "Copied to the local pane." : "Downloaded a verified copy from kDrive."
            return result.map { CloudDownloadPresentation.status(for: $0, completed: caption) }
        }
    }

    private struct VersionChoice: Sendable {
        enum Action: Sendable { case close, compare, openText, download, copy }
        let version: KDriveRESTVersion
        var action: Action = .close
    }

    @objc func showVersionHistory() { reviewVersions(restoring: false) }

    @objc func restoreEarlierVersion() {
        guard canRestoreEarlierVersion else { return }
        reviewVersions(restoring: true)
    }

    private func reviewVersions(restoring: Bool) {
        guard let source = selectedStoredFile, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(source.owner) == true && self?.listing.selectedSourceIndex == source.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return remainsSelected() && currentBrowser === browser && browser.isActiveCommandPane
                    && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && (!restoring || !browser.isReadOnlyFileSession)
                    && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            let page = source.owner.page
            let history = try await runPageAction("Reading kDrive version history…", for: source.owner) { [session] in
                try await session.versionHistory(for: source.item.id, in: page, confirming: current)
            }
            guard current() else { return nil }
            guard let first = history.versions.first else { return "kDrive reported no earlier versions for this file." }
            if restoring {
                return try await restoreEarlierVersion(from: history, in: source.owner, browser: browser, window: window, confirming: current)
            }
            typealias Sheet = NativeChoiceSheet<VersionChoice>
            let rows = history.versions.map { version in
                let detail = version.byteCount.formatted() + " bytes" + (version.keepForever ? " · Kept indefinitely" : "")
                return Sheet.Row(title: version.date.formatted(date: .abbreviated, time: .standard), detail: detail,
                    value: .init(version: version))
            }
            let open: Sheet.Button? = history.versions.contains(where: history.canOpenText)
                ? .init(title: "Open Read-Only Version", identifier: "kdrive-open-read-only-version",
                        admits: { history.canOpenText($0.version) }) { reply, _ in .init(version: reply.version, action: .openText) }
                : nil
            let compare: Sheet.Button? = history.versions.contains(where: history.canCompareText)
                ? .init(title: "Compare to Current", identifier: "kdrive-compare-current-version",
                        admits: { history.canCompareText($0.version) }) { reply, _ in .init(version: reply.version, action: .compare) }
                : nil
            let download: Sheet.Button? = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
                && history.versions.contains(where: \.canDownload)
                ? .init(title: "Download Version…", identifier: "kdrive-download-version", admits: { $0.version.canDownload }) {
                    reply, _ in .init(version: reply.version, action: .download)
                } : nil
            let canCopyHere = page.canOfferNewFiles && copyStateDirectory != nil
            let copy: Sheet.Button? = !browser.isReadOnlyFileSession
                && (canCopyHere || !copyDestinations(from: browser, in: window, source: page).isEmpty)
                && history.versions.contains(where: \.canDownload)
                ? .init(title: "Copy Version in kDrive…", identifier: "kdrive-copy-version", admits: { $0.version.canDownload }) {
                    reply, _ in .init(version: reply.version, action: .copy)
                } : nil
            let close = Sheet.Button(title: "Done", fixedValue: .init(version: first)) { reply, _ in reply }
            let sheet = Sheet(title: "kDrive Version History", heading: history.fileName, rows: rows,
                primary: compare ?? open ?? download ?? copy ?? close,
                alternate: compare != nil ? open : open != nil ? download : nil,
                additional: compare != nil ? download : open != nil || download != nil ? copy : nil,
                note: history.hasMore ? "Showing the most recent versions reported by kDrive." : nil,
                selectionAction: compare != nil ? copy : nil,
                size: .init(width: compare == nil ? 550 : 655, height: compare != nil && copy != nil ? 370 : 345))
            guard let answer = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification) else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard current() else { return nil }
            let version = answer.version
            switch answer.action {
            case .close:
                return nil
            case .compare:
                let pair = try await runPageAction("Checking the earlier and current kDrive versions…", for: source.owner) { [session] in
                    try await session.compareVersionText(version.id, from: history, in: page, confirming: current)
                }
                guard current() else { return nil }
                _ = versions.showComparison(pair, provider: "kDrive", file: history.fileName, savedAt: version.date,
                    in: window, from: browser)
                return nil
            case .openText:
                let text = try await runPageAction("Opening the checked kDrive version…", for: source.owner) { [session] in
                    try await session.readVersionText(version.id, from: history, in: page, confirming: current)
                }
                guard current() else { return nil }
                let name = history.fileName
                let date = version.date.formatted(date: .abbreviated, time: .standard)
                let snapshot = NativeTextSnapshotController(contents: text, filename: name, title: name + " — Earlier Version",
                    location: .remoteSnapshot(server: "kDrive", path: name, captured: .now),
                    status: "Read-only version · kDrive · " + date, settings: browser.settings)
                showSnapshot(snapshot, from: browser)
                return nil
            case .download:
                return try await downloadVersion(version, from: history, in: source.owner, browser: browser,
                    window: window, confirming: current)
            case .copy:
                return try await copyVersion(version, from: history, in: source.owner, browser: browser,
                    window: window, confirming: current)
            }
        }
    }

    private func restoreEarlierVersion(from versions: KDriveRESTVersionHistory, in origin: DraftVisit,
        browser: BrowserViewController, window: NSWindow, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let history = draftHistory, origin.page.canOfferOriginalTextDraft, current() else { return nil }
        let eligible = versions.versions.filter(versions.canCompareText)
        guard !eligible.isEmpty else { return "kDrive reported no earlier text versions within the 64 KiB limit." }
        typealias Sheet = NativeChoiceSheet<KDriveRESTVersion>
        let rows = eligible.map { version in
            Sheet.Row(title: version.date.formatted(date: .abbreviated, time: .standard),
                      detail: FileSizeText.string(version.byteCount), value: version)
        }
        let note = "Restore this text as a new version of the same file. Traverse checks the current revision and keeps a backup in kDrive Activity."
        let sheet = Sheet(title: "Restore Earlier kDrive Version", heading: versions.fileName, rows: rows,
            primary: .init(title: "Restore as New Version") { value, _ in value },
            note: versions.hasMore ? note + " Showing the most recent versions." : note, size: .init(width: 550, height: 335))
        guard let version = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification) else { return nil }
        if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        guard current() else { return nil }
        let result: KDriveRESTTextSaveOutcome
        do {
            result = try await runPageAction("Restoring and verifying the checked kDrive version…", for: origin,
                                             deliveringSettlement: true) { [session] in
                try await session.restoreEarlierTextVersion(version.id, from: versions, in: origin.page, history: history, confirming: current)
            }
        } catch KDriveRESTTextSaveFailure.unchanged {
            return "This earlier version already matches the current kDrive file."
        }
        let message = switch result {
        case .verified(let saved) where saved.backupSettled: "Restored the checked text as a new kDrive version. The previous text is in Activity."
        case .verified: "Restored and verified the checked text. Check the local backup in kDrive Activity."
        case .notSubmitted: "The restore stopped before upload. The local backup is in kDrive Activity."
        case .sawPreconditionFailure: "kDrive refused the restore because the current revision changed. The local backup is in Activity."
        case .needsReview: "The kDrive restore is unconfirmed. Check kDrive Activity before trying again."
        }
        if isDisplaying(origin) {
            hasDraftActivity = true
            currentBrowser?.renderKDriveStatus()
            if case .verified = result, !Task.isCancelled {
                read(preserving: message) { [session] in try await session.refresh(origin.page) }
            }
        }
        return message
    }

    private func downloadVersion(_ version: KDriveRESTVersion, from history: KDriveRESTVersionHistory, in origin: DraftVisit,
        browser: BrowserViewController, window: NSWindow, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canDownload: @MainActor @Sendable () -> Bool = { current() && !browser.isReadOnlyFileSession }
        guard version.canDownload, canDownload() else { return nil }
        let choose: (() -> URL?)?
        #if DEBUG
        choose = browser.isControlledVerification ? downloadDestinationForVerification : nil
        #else
        choose = nil
        #endif
        let result = try await CloudDownloadPresentation.chooseAndPublish(named: CloudDownloadPresentation.earlierVersionName(for: history.fileName),
            provider: "kDrive", from: browser, in: window, initialCloudRoots: browser.chosenCloudRoots,
            current: canDownload, chooseForVerification: choose) { destination, operations, roots, access in
                try await runPageAction("Downloading the checked kDrive version…", for: origin, deliveringSettlement: true) { [session] in
                    try await session.prepareVersionDownload(version.id, from: history, in: origin.page, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, confirming: canDownload)
                }
            }
        return result.map { CloudDownloadPresentation.status(for: $0, completed: "Downloaded an earlier version from kDrive.") }
    }

    private func copyVersion(_ version: KDriveRESTVersion, from versions: KDriveRESTVersionHistory, in origin: DraftVisit,
        browser: BrowserViewController, window: NSWindow, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canCopy: @MainActor @Sendable () -> Bool = { current() && !browser.isReadOnlyFileSession }
        guard version.canDownload, canCopy() else { return nil }
        let state = copyStateDirectory
        var targets = copyDestinations(from: browser, in: window, source: origin.page).map(VersionCopyTarget.pane)
        if origin.page.canOfferNewFiles, state != nil { targets.insert(.currentFolder, at: 0) }
        guard let first = targets.first else { return nil }
        let picker: NSPopUpButton? = targets.count > 1 ? NSPopUpButton(frame: .zero, pullsDown: false) : nil
        picker?.addItems(withTitles: targets.map(\.title))
        picker?.selectItem(at: 0)
        picker?.setAccessibilityLabel("Receiving kDrive folder")
        picker?.widthAnchor.constraint(lessThanOrEqualToConstant: InterfaceMetrics.points(360)).isActive = true
        func selectedTarget() -> VersionCopyTarget? {
            let index = picker?.indexOfSelectedItem ?? 0
            return targets.indices.contains(index) ? targets[index] : nil
        }
        let proposed = CloudDownloadPresentation.earlierVersionName(for: versions.fileName)
        let initial = [proposed, "Earlier Version"].first { KDriveRESTSession.acceptsNewFileName($0, differingFrom: versions.fileName) } ?? ""
        let location = if picker != nil { "" } else if case .pane = first { " in \(first.title)" } else { " in the current folder" }
        let form = NativeTextInputSheet(title: "Copy Version in kDrive", confirmTitle: "Copy Version",
            message: "Keep this earlier version as a separate file\(location). The receiving folder sets access to the new file.",
            initial: initial, fieldLabel: "File name and extension", additionalControl: picker) { name in
                guard KDriveRESTSession.acceptsNewFileName(name) else { return KDriveRESTFileCopyFailure.invalidName.userMessage }
                guard let target = selectedTarget() else { return "Choose a receiving kDrive folder." }
                if case .currentFolder = target, !KDriveRESTSession.acceptsNewFileName(name, differingFrom: versions.fileName) {
                    return "Enter a different name for a copy in the current folder."
                }
                return nil
            }
        picker?.target = form
        picker?.action = #selector(NativeTextInputSheet.refreshValidation)
        guard let name = await form.choose(in: window), let target = selectedTarget() else { return nil }
        if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        guard canCopy() else { return nil }
        if case .pane(let target) = target {
            guard let receiver = target.currentBrowser(from: browser, in: window)?.currentKDriveAPITab,
                  receiver.canReceiveFileCopy, receiver.page?.id == target.page.id else { throw KDriveRESTFailure.changed }
            return try await runPageAction("Copying and verifying the earlier kDrive version…", for: origin,
                deliveringSettlement: true) { [session] in
                let source = try await session.versionSourceForPaneCopy(version.id, from: versions, in: origin.page)
                guard canCopy(), target.currentBrowser(from: browser, in: window)?.currentKDriveAPITab === receiver else {
                    throw KDriveRESTFailure.changed
                }
                return try await receiver.receivePaneCopy(source, named: name, in: target.page, confirming: canCopy)
            }
        }
        guard let state else { return nil }
        try await AppStoragePreparation.owner(for: state).prepare()
        guard canCopy() else { return nil }
        let history = KDriveRESTFileCopyHistory(stateDirectory: state)
        let outcome = try await runPageAction("Copying and verifying the earlier kDrive version…", for: origin,
                                              deliveringSettlement: true) { [session] in
            try await session.copyVersion(version.id, from: versions, named: name, in: origin.page, history: history, confirming: canCopy)
        }
        guard isDisplaying(origin) else { return nil }
        let message = finishFileCopy(outcome, requested: name)
        if case .verified = outcome { refresh() }
        return message
    }

    func menu() -> NSMenu? {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return nil }
        let menu = NSMenu()
        if canOpenSelection { menu.addItem(BrowserMenus.item("Open", #selector(activateSelection), target: self)) }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item("Open Folder in New Tab", #selector(openSelectedFolderInNewTab), target: self))
        }
        if selectedDownload != nil {
            menu.addItem(BrowserMenus.item("Download from kDrive…", #selector(downloadSelection), target: self))
        }
        if canDownloadFolder {
            menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self))
        }
        if canCopyToKDrivePane {
            menu.addItem(BrowserMenus.item("Copy to kDrive Pane…", #selector(copyToKDrivePane), target: self))
        }
        if canMoveToKDrivePane {
            menu.addItem(BrowserMenus.item("Move to kDrive Pane…", #selector(moveToKDrivePane), target: self))
        }
        if canCopyToLocalPane {
            menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self))
        }
        if canEditLocalCopy {
            menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self))
        }
        if canShowVersionHistory {
            menu.addItem(BrowserMenus.item("Version History…", #selector(showVersionHistory), target: self))
        }
        if canRestoreEarlierVersion {
            menu.addItem(BrowserMenus.item("Restore Earlier Version…", #selector(restoreEarlierVersion), target: self))
        }
        if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
        if canCreateFiles {
            menu.addItem(BrowserMenus.item(FilenamePrompt.newFileTitle + "…", #selector(createEmptyFile), target: self))
            menu.addItem(BrowserMenus.item("Upload Files to kDrive…", #selector(uploadFile), target: self))
            if canPasteLocalFile { menu.addItem(BrowserMenus.item("Paste", #selector(pasteLocalFile), target: self)) }
        }
        if canDuplicateFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateFile), target: self)) }
        if canRenameSelectedItem { menu.addItem(BrowserMenus.item("Rename…", #selector(renameSelectedItem), target: self)) }
        if request == nil, page != nil, copyStateDirectory != nil {
            menu.addItem(BrowserMenus.item("kDrive Copy Activity…", #selector(reviewFileCopies), target: self))
        }
        if hasRenameActivity && canReviewRenames {
            menu.addItem(BrowserMenus.item("kDrive Rename & Move Activity…", #selector(reviewRenames), target: self))
        }
        if request == nil, page != nil, draftHistory != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(BrowserMenus.item("kDrive Activity…", #selector(reviewOriginalSaves), target: self))
        }
        if canCheckStorage { menu.addItem(BrowserMenus.item("Check Storage", #selector(checkStorage), target: self)) }
        if canReviewTrash { menu.addItem(BrowserMenus.item("kDrive Trash…", #selector(reviewTrash), target: self)) }
        if canMoveSelectedFileToTrash { menu.addItem(BrowserMenus.item("Move to kDrive Trash…", #selector(moveSelectedFileToTrash), target: self)) }
        if hasTrashActivity && canReviewTrashActivity {
            menu.addItem(BrowserMenus.item("kDrive Trash Activity…", #selector(reviewTrashActivity), target: self))
        }
        if page != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
        }
        return menu.items.isEmpty ? nil : menu
    }

    private var connectionPreferenceKey: String {
        "kdrive:\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: "kDrive",
            providerMark: .webDAV(.kDrive),
            settings: browser.settings,
            in: window
        )
    }

    var canReviewTrash: Bool {
        canCheckStorage && failure == nil && !ApplicationFileActivity.gate.isClosed
    }

    @objc func reviewTrash() {
        guard canReviewTrash, let page, let visit, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return isDisplaying(origin) && currentBrowser === browser && browser.isActiveCommandPane
                    && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            let report = try await runPageAction("Reading kDrive Trash…", for: origin) { [session] in
                try await session.readTrash(in: page, confirming: current)
            }
            guard current() else { return nil }
            guard !report.items.isEmpty else {
                return report.withheldItems == 0 && !report.hasMore ? "kDrive reported no items at the top of Trash."
                    : "No private items appeared in this part of kDrive Trash."
            }
            typealias Sheet = NativeChoiceSheet<Int>
            let rows = report.items.enumerated().map { index, item in
                let kind = item.isFolder ? "Folder" : item.byteCount.map { FileSizeText.string($0) } ?? "File"
                let date = item.deletedAt.map { "Trashed " + $0.formatted(date: .abbreviated, time: .standard) }
                return Sheet.Row(title: item.name, detail: [kind, date].compactMap { $0 }.joined(separator: " · "), value: index)
            }
            let note = if report.hasMore { "Showing the most recent private items from the top level of Trash." }
                else if report.withheldItems > 0 { "Showing items kDrive identifies as privately trashed." }
                else { "Top level of Trash" }
            let sheet = Sheet(title: "kDrive Trash", heading: page.driveName, rows: rows,
                primary: .init(title: "Done", fixedValue: 0) { value, _ in value },
                note: note, filterPrompt: "Filter Trash by name", size: .init(width: 550, height: 370))
            _ = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification)
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            return nil
        }
    }

    @objc func moveSelectedFileToTrash() {
        guard let selected = selectedFileForTrash, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let state = copyStateDirectory else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        let history = KDriveRESTFileTrashHistory(stateDirectory: state)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return remainsSelected() && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && browser.isActiveCommandPane && !browser.isReadOnlyFileSession && !Task.isCancelled
                    && !ApplicationFileActivity.gate.isClosed
            }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard current() else { return nil }
            let offer = try await runPageAction("Checking the selected kDrive file…", for: selected.owner) { [session] in
                try await session.prepareFileTrash(selected.item.id, in: selected.owner.page, history: history, confirming: current)
            }
            guard current() else { return nil }
            if browser.settings.confirmCloudTrash {
                let alert = NSAlert()
                alert.messageText = "Move “\(offer.name)” to kDrive Trash?"
                alert.informativeText = "You can restore the file in kDrive while it remains in Trash."
                let move = alert.addButton(withTitle: "Move to Trash")
                move.hasDestructiveAction = true
                move.keyEquivalent = "\r"
                let cancel = alert.addButton(withTitle: "Cancel")
                cancel.keyEquivalent = "\u{1b}"
                guard await kDriveAlertResponse(alert, in: window) == .alertFirstButtonReturn else { return nil }
                if remainsSelected(), window.isVisible, NSApp.keyWindow === alert.window, window.attachedSheet == nil {
                    window.makeKeyAndOrderFront(nil)
                }
            }
            guard current() else { return nil }
            let outcome = try await runPageAction("Moving the file to kDrive Trash…", for: selected.owner,
                                                  deliveringSettlement: true) { [session] in
                try await session.moveFileToTrash(offer, in: selected.owner.page, history: history, confirming: current)
            }
            guard isDisplaying(selected.owner) else { return nil }
            let retained: Bool
            let message: String
            switch outcome {
            case .moved(let record):
                retained = record
                message = "Moved “\(offer.name)” to kDrive Trash."
            case .notSubmitted(let record):
                retained = record
                message = "Stopped before moving the file."
            case .needsReview:
                retained = true
                message = "The move to kDrive Trash is unconfirmed."
            }
            hasTrashActivity = hasTrashActivity || retained
            let notice = retained ? message + " Check Trash Activity." : message
            if case .moved = outcome {
                read(preserving: notice) { [session] in try await session.refresh(selected.owner.page) }
            }
            return notice
        }
    }

    @objc func reviewTrashActivity() {
        guard canReviewTrashActivity, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let visit, let page, let state = copyStateDirectory else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        let history = KDriveRESTFileTrashHistory(stateDirectory: state)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return isDisplaying(origin) && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && browser.isActiveCommandPane && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            let records = try await runPageAction("Reading kDrive Trash Activity…", for: origin) { [session] in
                try await session.pendingFileTrash(in: page, history: history)
            }
            guard current() else { return nil }
            hasTrashActivity = !records.isEmpty
            guard !records.isEmpty else { return "There are no moves to kDrive Trash to review for this account." }
            guard let choice = await CloudActivitySheet.choose(title: "kDrive Trash Activity",
                names: records.map { "\($0.name) · \($0.folderName)" },
                message: "Check where kDrive shows the file. Clearing a record only removes it from this Mac.",
                in: window), current(), records.indices.contains(choice.index) else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                let status = try await runPageAction("Checking the recorded kDrive file…", for: origin) { [session] in
                    try await session.checkFileTrash(record, in: page, history: history, confirming: current)
                }
                checkAccountActivity(in: page)
                return switch status {
                case .inTrash: "kDrive shows the recorded file in Trash."
                case .inOriginalFolder: "The recorded file is still visible in its original kDrive folder."
                case .unconfirmed: "kDrive couldn’t confirm where the recorded file is."
                }
            case .clear:
                try await runPageAction("Clearing the local kDrive Trash record…", for: origin) { [session] in
                    try await session.clearFileTrash(record, in: page, history: history, confirming: current)
                }
                checkAccountActivity(in: page)
                return "Cleared the local kDrive Trash record."
            }
        }
    }

    var canCheckStorage: Bool {
        request == nil && pageAction == nil && page != nil && currentBrowser?.isActiveCommandPane == true
    }

    @objc func checkStorage() {
        guard canCheckStorage, let visit, let page, let window = currentBrowser?.viewIfLoaded?.window,
              canPresent(in: window) else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak window] in
            guard let self, let window, canPresent(in: window) else { return nil }
            let usage = try await runPageAction("Checking kDrive storage…", for: origin) { [session] in
                try await session.readStorageUsage(in: page)
            }
            guard isDisplaying(origin), currentBrowser?.viewIfLoaded?.window === window else { return nil }
            checkedStorageUsage = usage
            return usage == nil ? "kDrive didn’t report storage usage." : "kDrive storage updated."
        }
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let selection = selectedTextDraft, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let stillSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selection.owner) == true && self?.listing.selectedSourceIndex == selection.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let draft = try await runPageAction("Reading the selected kDrive text…", for: selection.owner) { [session] in
                try await session.readOriginalTextDraft(selection.item, in: selection.owner.page)
            }
            guard stillSelected(), canPresent(in: window), browser.viewIfLoaded?.window === window else { return nil }
            let origin = KDriveEditorDraftOrigin(tab: self, visit: selection.owner, draft: draft)
            let message = selection.owner.page.canOfferOriginalTextDraft
                ? "Save a local draft. Use Save Changes to kDrive when you want to update the checked original."
                : "Save a local draft. Publish to kDrive creates a separate file from the draft."
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: draft.name,
                from: browser, in: window, connectedDraft: origin.editorDraft,
                copyMessage: message,
                whileCurrent: stillSelected)
        }
    }

    fileprivate func canUseDraft(in origin: DraftVisit) -> Bool {
        isDisplaying(origin) && request == nil && failure == nil && origin.page.canOfferTextDraft
            && currentBrowser?.isReadOnlyFileSession == false
    }

    fileprivate func readOriginal(_ draft: KDriveRESTTextDraft, in origin: DraftVisit) async throws -> TextDocumentValue {
        guard canUseDraft(in: origin) else { throw KDriveRESTFailure.changed }
        return try await runPageAction("Checking the kDrive original…", for: origin) { [session] in
            try await session.readCurrentOriginalText(from: draft, in: origin.page)
        }
    }

    fileprivate func saveOriginal(_ contents: TextDocumentValue, from draft: KDriveRESTTextDraft, in origin: DraftVisit,
        window: NSWindow, whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTTextSaveOutcome {
        guard canUseDraft(in: origin), origin.page.canOfferOriginalTextDraft,
              let history = draftHistory, current(), canPresent(in: window) else {
            throw KDriveRESTFailure.changed
        }
        let result = try await runPageAction("Saving the checked kDrive revision…", for: origin,
                                              deliveringSettlement: true) { [weak self, weak window, session] in
            try await session.saveOriginalText(contents, from: draft, in: origin.page, history: history) { [weak self, weak window] in
                guard let self, let window else { return false }
                return self.isDisplaying(origin) && self.canPresent(in: window) && current()
            }
        }
        if isDisplaying(origin) {
            hasDraftActivity = true
            currentBrowser?.renderKDriveStatus()
        }
        return result
    }

    fileprivate func canPublishCopy(in origin: DraftVisit) -> Bool {
        canUseDraft(in: origin) && origin.page.canOfferNewFiles && copyStateDirectory != nil
    }

    var canReceiveLocalFile: Bool {
        canReceiveFileCopy
    }

    private var canReceiveFileCopy: Bool {
        page?.canOfferNewFiles == true && request == nil && pageAction == nil && failure == nil && copyStateDirectory != nil
            && currentBrowser?.isReadOnlyFileSession == false && !ApplicationFileActivity.gate.isClosed
    }

    private typealias CopyDestination = CloudPaneCopyDestination<KDriveRESTPage>

    private enum VersionCopyTarget {
        case currentFolder
        case pane(CopyDestination)

        @MainActor var title: String {
            switch self {
            case .currentFolder: "Current folder"
            case .pane(let target): target.title
            }
        }
    }

    private func copyDestinations(from browser: BrowserViewController, in window: NSWindow,
                                  source: KDriveRESTPage, moving: Bool = false) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentKDriveAPITab, receiver !== self, receiver.canReceiveFileCopy,
                  let page = receiver.page, moving ? page.canReceiveFileMove(from: source) : page.canReceiveFileCopy(from: source)
            else { return nil }
            let account = receiver.savedShortcut?.nickname ?? page.accountLabel
            return (page, [account, page.driveName].compactMap { $0 } + page.trail.dropFirst().map(\.name))
        }
    }

    var canCopyToKDrivePane: Bool {
        guard let selected = selectedStoredFile, selected.item.canDownload, !ApplicationFileActivity.gate.isClosed,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window
        else { return false }
        return !copyDestinations(from: browser, in: window, source: selected.owner.page).isEmpty
    }

    var canMoveToKDrivePane: Bool {
        guard let selected = selectedStoredFile, selected.item.canOfferRename, selected.owner.page.canOfferFileMove,
              copyStateDirectory != nil, !ApplicationFileActivity.gate.isClosed,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return false }
        return !copyDestinations(from: browser, in: window, source: selected.owner.page, moving: true).isEmpty
    }

    @objc func moveToKDrivePane() {
        guard canMoveToKDrivePane, let selected = selectedStoredFile, let state = copyStateDirectory,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let destinations = copyDestinations(from: browser, in: window, source: selected.owner.page, moving: true)
        let sourceStop = stopGeneration
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, remainsSelected(), canPresent(in: window) else { return nil }
            let rows = destinations.map { NativeChoiceSheet<CopyDestination>.Row(title: $0.title, detail: "", value: $0) }
            let sheet = NativeChoiceSheet(title: "Move to kDrive Pane", heading: "Move “\(selected.item.name)” and keep its name.",
                                          confirm: "Move File", rows: rows)
            guard let destination = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification)
            else { return nil }
            if remainsSelected(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentKDriveAPITab,
                  receiver.canReceiveFileCopy, let targetVisit = receiver.visit, receiver.page?.id == destination.page.id else { return nil }
            let target = DraftVisit(visit: targetVisit.id, page: destination.page)
            let targetStop = receiver.stopGeneration
            let current: @MainActor @Sendable () -> Bool = {
                remainsSelected() && self.stopGeneration == sourceStop && receiver.stopGeneration == targetStop
                    && browser.isActiveCommandPane && self.canPresent(in: window) && !browser.isReadOnlyFileSession
                    && receiver.isDisplaying(target) && receiver.currentBrowser?.isReadOnlyFileSession == false
                    && destination.currentBrowser(from: browser, in: window)?.currentKDriveAPITab === receiver
                    && !ApplicationFileActivity.gate.isClosed && !Task.isCancelled
            }
            guard current() else { return nil }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard current() else { return nil }
            let outcome = try await runPageAction("Moving and checking the kDrive file…", for: selected.owner, deliveringSettlement: true) {
                try await receiver.runPageAction("Checking the incoming kDrive move…", for: target, deliveringSettlement: true) {
                    try await self.session.moveFileToPane(selected.item.id, in: selected.owner.page, to: receiver.session,
                        in: target.page, history: .init(stateDirectory: state), confirming: current)
                }
            }
            let message: String
            let retained: Bool
            switch outcome {
            case .verified(let pending):
                message = "Moved and verified “\(selected.item.name)” in \(target.page.trail.last?.name ?? "the destination folder")."
                retained = pending
            case .nameInUse(let pending):
                message = "The destination already has a file or folder with that name."
                retained = pending
            case .notSubmitted(let pending):
                message = "Stopped before requesting the kDrive move."
                retained = pending
            case .needsReview:
                message = "The kDrive move is unconfirmed."
                retained = true
            }
            let feedback = retained ? message + " Check Rename & Move Activity." : message
            if receiver.isDisplaying(target) {
                receiver.hasRenameActivity = receiver.hasRenameActivity || retained
                receiver.notice = feedback
                if case .verified = outcome { receiver.read(preserving: feedback) { try await receiver.session.refresh(target.page) } }
                else { receiver.currentBrowser?.renderKDriveStatus() }
            }
            guard isDisplaying(selected.owner) else { return nil }
            hasRenameActivity = hasRenameActivity || retained
            if case .verified = outcome { read(preserving: feedback) { [session] in try await session.refresh(selected.owner.page) } }
            return feedback
        }
    }

    @objc func copyToKDrivePane() {
        guard let selected = selectedStoredFile, selected.item.canDownload, !ApplicationFileActivity.gate.isClosed,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window
        else { return }
        let destinations = copyDestinations(from: browser, in: window, source: selected.owner.page)
        guard !destinations.isEmpty else { return }
        let sourceStop = stopGeneration
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, remainsSelected(), canPresent(in: window) else { return nil }
            let title = "Copy to kDrive Pane"
            guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            let currentReceiver: @MainActor @Sendable () -> KDriveAPITabController? = {
                guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentKDriveAPITab,
                      receiver.canReceiveFileCopy, receiver.page?.id == destination.page.id else { return nil }
                return receiver
            }
            let sourceIsCurrent: @MainActor @Sendable () -> Bool = {
                remainsSelected() && self.stopGeneration == sourceStop && browser.viewIfLoaded?.window === window
                    && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed && !Task.isCancelled
            }
            guard sourceIsCurrent(), canPresent(in: window), browser.isActiveCommandPane, currentReceiver() != nil
            else { throw KDriveRESTFailure.changed }
            let witness = try await runPageAction("Checking the selected kDrive file…", for: selected.owner) { [session] in
                try await session.observeFileForPaneCopy(selected.item.id, in: selected.owner.page,
                    confirming: { sourceIsCurrent() && currentReceiver() != nil })
            }
            guard sourceIsCurrent(), canPresent(in: window), browser.isActiveCommandPane, currentReceiver() != nil
            else { return nil }
            let initial = KDriveRESTSession.acceptsNewFileName(selected.item.name) ? selected.item.name : "kDrive Copy"
            let sheet = NativeTextInputSheet(title: title, confirmTitle: "Copy",
                message: "Copy to \(destination.title). The receiving folder sets access to the new file.",
                initial: initial, fieldLabel: "Name in kDrive") {
                    KDriveRESTSession.acceptsNewFileName($0) ? nil : KDriveRESTFileCopyFailure.invalidName.userMessage
                }
            guard let name = await sheet.choose(in: window) else { return nil }
            if sourceIsCurrent(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard sourceIsCurrent(), canPresent(in: window), browser.isActiveCommandPane, let receiver = currentReceiver()
            else { return nil }
            return try await runPageAction("Copying and verifying the kDrive file…", for: selected.owner,
                                           deliveringSettlement: true) {
                try await receiver.receivePaneCopy(witness, named: name, in: destination.page, confirming: sourceIsCurrent)
            }
        }
    }

    private func receivePaneCopy(_ source: KDriveRESTPaneCopySource, named name: String, in expected: KDriveRESTPage,
        confirming sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        guard sourceIsCurrent(), canReceiveFileCopy, let visit, let state = copyStateDirectory else { throw KDriveRESTFailure.changed }
        let origin = DraftVisit(visit: visit.id, page: expected)
        let receiverStop = stopGeneration
        let current: @MainActor @Sendable () -> Bool = {
            sourceIsCurrent() && self.isDisplaying(origin) && self.stopGeneration == receiverStop
                && self.currentBrowser?.isReadOnlyFileSession == false
        }
        let outcome = try await runPageAction("Receiving and verifying a kDrive copy…", for: origin, deliveringSettlement: true) { [session] in
            try await AppStoragePreparation.owner(for: state).prepare()
            return try await session.copyFileFromPane(source, named: name, in: expected, history: .init(stateDirectory: state),
                confirming: current)
        }
        let feedback = Self.fileCopyFeedback(outcome, requested: name)
        if isDisplaying(origin) {
            hasCopyActivity = hasCopyActivity || feedback.retained
            notice = feedback.retained ? feedback.message + " Check kDrive Copy Activity." : feedback.message
            if case .verified = outcome, current(), let notice {
                read(preserving: notice) { [session] in try await session.reopen(visit.location, from: expected) }
            } else {
                currentBrowser?.renderKDriveStatus()
            }
        }
        return feedback.retained ? feedback.message + " Check kDrive Copy Activity in the receiving connection." : feedback.message
    }

    func canReceiveLocalPaneFiles(_ count: Int) -> Bool {
        canReceiveLocalFile && (1...CloudUploadGroupReport.maximumFiles).contains(count)
    }

    var canCreateFiles: Bool {
        guard canReceiveLocalFile, let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresent(in: window)
    }

    var canPasteLocalFile: Bool { canCreateFiles && currentBrowser?.canPasteLocalCopies == true }
    var canCreateFolder: Bool { canCreateFiles && page?.canOfferNewFolders == true }
    var canDuplicateFile: Bool { canCreateFiles && selectedDownload != nil }
    var canReviewFileCopies: Bool { request == nil && pageAction == nil && page != nil && currentBrowser != nil && copyStateDirectory != nil }

    @objc func uploadFile() { _ = requestLocalUpload() }

    @objc func pasteLocalFile() {
        guard canPasteLocalFile, let browser = currentBrowser else { return }
        guard let offer = browser.captureLocalCopyOffer(upTo: CloudUploadGroupReport.maximumFiles) else {
            notice = "Copy up to eight local files to upload to kDrive."
            browser.renderKDriveStatus()
            return
        }
        _ = requestLocalUpload(offer)
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard page?.id == pageID, canReceiveLocalPaneFiles(offer.urls.count), offer.isCurrent else { return false }
        return requestLocalUpload(offer)
    }

    var transferProviderID: String { "kdrive:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "kDrive" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderKDriveStatus()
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
        let current: @MainActor @Sendable () -> Bool = { [weak self] in self?.page?.id == page.id }
        for item in items {
            progress("Staging “\(item.name)” from kDrive…")
            let data = try await session.readPreviewBytes(id: item.id, in: page, confirming: current)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(
            listing: listing,
            browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, let page, let selected = selectedDownload else { return nil }
                return .init(page: page.id, providerItem: String(selected.item.id), name: selected.item.name)
            },
            selectedItems: { [weak self] in
                guard let self, let page else { return [] }
                return listing.selectedSourceIndices.compactMap { idx -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(idx) else { return nil }
                    let item = page.items[idx]
                    guard !item.isFolder else { return nil }
                    return .init(page: page.id, providerItem: String(item.id), name: item.name)
                }
            },
            isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && pageAction == nil && failure == nil
            },
            submit: { [weak self] file, observed, publish in
                guard let self, let selected = selectedDownload, selected.owner.page.id == file.page,
                      String(selected.item.id) == file.providerItem else { return false }
                let stateDirectory = selected.item.canDownload ? nil : copyStateDirectory
                beginPageAction { [weak self] in
                    guard let self else { return nil }
                    let result = try await publish({ [weak self] in
                        self?.isDisplaying(selected.owner) == true && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
                    }) { destination, operations, roots, access, admit in
                        try await self.runPageAction("Copying from kDrive…", for: selected.owner, deliveringSettlement: true) { [self] in
                            if let stateDirectory {
                                try await AppStoragePreparation.owner(for: stateDirectory).prepare()
                                guard admit() else { throw KDriveRESTFailure.changed }
                            }
                            return try await session.prepareFileDownload(
                                id: selected.item.id,
                                in: selected.owner.page,
                                to: destination,
                                using: operations,
                                chosenCloudRoots: roots,
                                retaining: access,
                                stagingIn: stateDirectory,
                                confirming: admit
                            )
                        }
                    }
                    return CloudLocalFileDrag.status(result)
                }
                return true
            }
        )
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        fileCount > 0 && !includesFolders && canReceiveLocalFile
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard !urls.isEmpty, canReceiveLocalFile else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        guard requestLocalUpload(offer, fromStagedTransfer: true) else { return false }
        let activeTask = pageAction?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    private func requestLocalUpload(_ offer: BrowserLocalCopyOffer? = nil, fromStagedTransfer: Bool = false) -> Bool {
        guard (offer != nil ? canReceiveLocalFile : canCreateFiles), let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let visit, let page, let state = copyStateDirectory else { return false }
        let origin = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                let presentable = fromStagedTransfer
                    ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
                    : canPresent(in: window)
                return isDisplaying(origin) && presentable && (offer != nil || browser.isActiveCommandPane) && !browser.isReadOnlyFileSession
                    && offer?.isCurrent != false && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            guard current() else { return nil }
            let files: [URL]? = if let offer { offer.urls }
                else { await ResidentFileChooser.chooseFiles(in: window, prompt: "Review Upload",
                    message: "Choose up to eight local files of up to 4 MiB each.", allowsMultiple: true) }
            guard let files, let selected = files.first, current() else { return nil }
            guard files.count <= CloudUploadGroupReport.maximumFiles else { return "Choose up to eight local files to upload to kDrive." }
            let roots = browser.chosenCloudRoots
            let selections = try await CloudUploadPresentation.observe(files, from: offer, in: browser, excluding: roots,
                whileCurrent: current) { file, roots, access, observation, row in
                    try await KDriveRESTUploadSelection.observe(file, excluding: roots, retaining: access, matching: observation, listedRow: row)
                }
            if selections.count > 1 {
                return try await uploadGroup(selections, files: files, in: origin, state: state, excluding: roots,
                    browser: browser, window: window, confirming: current)
            }
            guard let source = selections.first, current() else { return nil }
            let initial = KDriveRESTSession.acceptsNewFileName(source.name) ? source.name : "Uploaded File"
            let title = "Upload File to kDrive"
            let hasConflict = page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: "Create a separate verified file in this kDrive folder.",
                fieldLabel: "Filename",
                confirmTitle: "Upload Copy",
                in: browser,
                window: window,
                connectionKey: connectionPreferenceKey,
                hasConflict: hasConflict,
                invalidNameMessage: KDriveRESTFileCopyFailure.invalidName.userMessage,
                acceptsName: { KDriveRESTSession.acceptsNewFileName($0) }
            )
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak browser] in
                guard let browser else { return false }
                return current() && !KnownCloudLocation.contains(selected, including: roots + browser.chosenCloudRoots)
            }
            guard let name, canSubmit() else { return nil }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard canSubmit() else { return nil }
            let currentRoots = Array(Set(roots + browser.chosenCloudRoots))
            let outcome = try await runPageAction("Uploading and verifying the kDrive file…", for: origin,
                                                  deliveringSettlement: true) { [session] in
                try await session.uploadLocalFile(source, named: name, in: page, excluding: currentRoots,
                    history: .init(stateDirectory: state), confirming: canSubmit)
            }
            guard isDisplaying(origin) else { return nil }
            let message = finishFileCopy(outcome, requested: name)
            if case .verified = outcome { refresh() }
            return message
        }
        return true
    }

    private func uploadGroup(_ selections: [KDriveRESTUploadSelection], files: [URL], in origin: DraftVisit, state: URL,
        excluding roots: [URL], browser: BrowserViewController, window: NSWindow,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canSubmit: @MainActor @Sendable () -> Bool = { [weak browser] in
            guard let browser, current() else { return false }
            let chosenRoots = roots + browser.chosenCloudRoots
            return files.allSatisfy { !KnownCloudLocation.contains($0, including: chosenRoots) }
        }
        guard canSubmit(), let folder = origin.page.trail.last?.name,
              await CloudUploadPresentation.review(selections.map(\.name), bytes: selections.map(\.byteCount),
                destination: folder + " in kDrive", in: browser, window: window), canSubmit() else { return nil }
        try await AppStoragePreparation.owner(for: state).prepare()
        guard canSubmit() else { return nil }
        let currentRoots = Array(Set(roots + browser.chosenCloudRoots))
        defer {
            transferProgress = nil
            if isDisplaying(origin) { currentBrowser?.renderKDriveStatus() }
        }
        let report = try await runPageAction("Uploading and verifying kDrive files…", for: origin,
                                            deliveringSettlement: true) { [weak self, session] in
            try await session.uploadLocalFiles(selections, in: origin.page, excluding: currentRoots,
                history: .init(stateDirectory: state), reporting: { [weak self] completed, total in
                    guard let self, isDisplaying(origin) else { return }
                    transferProgress = .init(completed: completed, total: total)
                    currentBrowser?.renderKDriveStatus()
                }, confirming: canSubmit)
        }
        guard isDisplaying(origin) else { return nil }
        let feedback = CloudUploadPresentation.message(for: report, reviewName: "kDrive Copy Activity")
        hasCopyActivity = hasCopyActivity || feedback.review
        if report.verified > 0 { refresh() }
        return feedback.message
    }

    @objc func createEmptyFile() { createEmptyItem(folder: false) }
    @objc func createFolder() { createEmptyItem(folder: true) }

    var canShowProperties: Bool {
        guard let selected = selectedInspectableItem else { return false }
        return !selected.name.isEmpty
    }

    private var selectedInspectableItem: KDriveRESTItem? {
        guard let page, let idx = listing.selectedSourceIndex, page.items.indices.contains(idx) else { return nil }
        return page.items[idx]
    }

    @objc func showProperties() {
        guard let item = selectedInspectableItem, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = item.name
        var facts: [String] = [item.isFolder ? "kDrive folder" : "kDrive file"]
        if let bytes = item.byteCount { facts.append(FileSizeText.string(bytes)) }
        alert.informativeText = facts.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    @objc func quickLookSelection() {
        guard let item = selectedInspectableItem, !item.isFolder, let visit, let page, let browser = currentBrowser else { return }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "kdrive:\(root.connectionID.uuidString):\(item.id):\(item.byteCount ?? 0)"
        let owner = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak browser] in
            guard let self, let browser else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self] in self?.isDisplaying(owner) == true }
            let url = try await self.runPageAction("Preparing Quick Look for “\(item.name)”…", for: owner) { [session] in
                try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: item.name) {
                    try await session.readPreviewBytes(id: item.id, in: page, confirming: current)
                }
            }
            guard current() else { return nil }
            browser.quickLook.previewStagedURL(url)
            return nil
        }
    }

    @objc func renameSelectedItem() {
        guard let selected = selectedRenameItem, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let state = copyStateDirectory else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return remainsSelected() && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && browser.isActiveCommandPane && !browser.isReadOnlyFileSession && !Task.isCancelled
                    && !ApplicationFileActivity.gate.isClosed
            }
            let original = selected.item.name
            guard current() else { return nil }
            let folder = selected.item.isFolder
            if folder {
                try await runPageAction("Checking the kDrive folder…", for: selected.owner) { [session] in
                    try await session.checkEmptyFolderForRename(id: selected.item.id, in: selected.owner.page, confirming: current)
                }
            }
            guard current() else { return nil }
            let name: String?
            if !browser.isControlledVerification, table.selectedRow >= 0 {
                let proposed = await inlineRename.prompt(in: table, row: table.selectedRow, currentName: original, isFolder: folder)
                name = (proposed.map { KDriveRESTSession.acceptsRename($0, differingFrom: original) } == true) ? proposed : nil
            } else {
                let field = folder ? "Folder name" : "Full name, including extension"
                let sheet = NativeTextInputSheet(title: folder ? "Rename Folder" : "Rename", confirmTitle: "Rename", message: "",
                    initial: original, fieldLabel: field, hint: folder ? "" : "Full name, including its extension.") {
                    KDriveRESTSession.acceptsRename($0, differingFrom: original) ? nil : KDriveRESTRenameFailure.invalidName.userMessage
                }
                let chosen = await sheet.choose(in: window)
                if !current(), sheet.isReturningKeyFocus, window.attachedSheet == nil,
                   remainsSelected(), browser.viewIfLoaded?.window === window, browser.isActiveCommandPane,
                   !browser.isReadOnlyFileSession, !ApplicationFileActivity.gate.isClosed {
                    window.makeKeyAndOrderFront(nil)
                }
                name = chosen
            }
            guard let name, !Task.isCancelled else { return nil }
            guard current() else { return nil }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard current() else { return nil }
            let outcome = try await runPageAction("Renaming and checking the kDrive item…", for: selected.owner,
                                                  deliveringSettlement: true) { [session] in
                let history = KDriveRESTRenameHistory(stateDirectory: state)
                if folder {
                    return try await session.renameEmptyFolder(id: selected.item.id, to: name, in: selected.owner.page,
                        history: history, confirming: current)
                }
                return try await session.renameFile(id: selected.item.id, to: name, in: selected.owner.page,
                    history: history, confirming: current)
            }
            guard isDisplaying(selected.owner) else { return nil }
            let retained: Bool
            let message: String
            switch outcome {
            case .verified(let record):
                retained = record
                message = "Renamed to \(name)."
            case .nameInUse(let record):
                retained = record
                message = "That name is already in use in this kDrive folder."
            case .notSubmitted(let record):
                retained = record
                message = "Rename stopped before submission."
            case .needsReview:
                retained = true
                message = "kDrive didn’t confirm the rename."
            }
            hasRenameActivity = hasRenameActivity || retained
            let notice = retained ? message + " Check Rename & Move Activity." : message
            if case .verified = outcome {
                read(preserving: notice) { [session] in try await session.refresh(selected.owner.page) }
            }
            return notice
        }
    }

    @objc func reviewRenames() {
        guard canReviewRenames, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let visit, let page, let state = copyStateDirectory else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        let history = KDriveRESTRenameHistory(stateDirectory: state)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return isDisplaying(origin) && browser.viewIfLoaded?.window === window && canPresent(in: window)
                    && browser.isActiveCommandPane && !Task.isCancelled
            }
            let records = try await runPageAction("Reading kDrive Rename & Move Activity…", for: origin) { [session] in
                try await session.pendingRenames(in: page, history: history)
            }
            guard current() else { return nil }
            hasRenameActivity = !records.isEmpty
            guard !records.isEmpty else { return "There are no kDrive renames or moves to review for this account." }
            let names = records.map { record in
                if let destination = record.destinationFolderName { return "\(record.oldName) · \(record.folderName) → \(destination)" }
                return "\(record.oldName) → \(record.newName) · \(record.folderName)"
            }
            guard let choice = await CloudActivitySheet.choose(title: "kDrive Rename & Move Activity", names: names,
                message: "Check the item’s current name or location. Clearing a local record leaves kDrive files in place.",
                in: window), current(), records.indices.contains(choice.index) else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                guard record.canCheck(in: page) else { return "Open a recorded kDrive folder to check this item." }
                let observed = try await runPageAction("Checking the recorded kDrive file…", for: origin) { [session] in
                    try await session.checkRename(record, in: page, history: history, confirming: current)
                }
                if observed == .destinationFolder { checkAccountActivity(in: page) }
                return switch observed {
                case .originalName: record.isFolder ? "The checked folder still uses its original name." : "The checked file still uses its original name."
                case .requestedName: record.isFolder ? "The checked folder is visible under the requested name."
                    : "The checked file and its content revision are visible under the requested name."
                case .originalFolder: "The checked file is still visible in its original folder."
                case .destinationFolder: "The checked file and its content revision are visible in the destination folder."
                case .different: "The recorded item couldn’t be confirmed at either location."
                }
            case .clear:
                try await runPageAction("Clearing the local kDrive record…", for: origin) { [session] in
                    try await session.clearRename(record, in: page, history: history, confirming: current)
                }
                checkAccountActivity(in: page)
                return "Cleared the local kDrive record."
            }
        }
    }

    @objc func duplicateFile() {
        guard canDuplicateFile, let selected = selectedDownload, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let state = copyStateDirectory else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.isDisplaying(selected.owner) == true && self?.listing.selectedSourceIndex == selected.index
        }
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return remainsSelected() && canPresent(in: window) && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            let original = selected.item.name, path = original as NSString
            let stem = path.deletingPathExtension + " Copy"
            let suggested = path.pathExtension.isEmpty ? stem : stem + "." + path.pathExtension
            let initial = KDriveRESTSession.acceptsNewFileName(suggested, differingFrom: original) ? suggested : "kDrive Copy"
            guard current(), let name = await browser.promptForName(title: "Duplicate kDrive File", initial: initial,
                message: "Create a checked copy under an unused name in this kDrive folder.", validating: {
                    KDriveRESTSession.acceptsNewFileName($0, differingFrom: original) ? nil : KDriveRESTFileCopyFailure.invalidName.userMessage
                }), current() else { return nil }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard current() else { return nil }
            let outcome = try await runPageAction("Copying and verifying the kDrive file…", for: selected.owner,
                                                  deliveringSettlement: true) { [session] in
                try await session.duplicateFile(id: selected.item.id, named: name, in: selected.owner.page,
                    history: .init(stateDirectory: state), confirming: current)
            }
            guard isDisplaying(selected.owner) else { return nil }
            let message = finishFileCopy(outcome, requested: name)
            if case .verified = outcome { refresh() }
            return message
        }
    }

    private func createEmptyItem(folder: Bool) {
        guard folder ? canCreateFolder : canCreateFiles, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let visit, let page, let state = copyStateDirectory else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return isDisplaying(origin) && canPresent(in: window) && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
            }
            let title = folder ? "New Folder" : FilenamePrompt.newFileTitle
            let initial = folder ? "New Folder" : FilenamePrompt.newFileDefaultName
            let instructions = folder ? "Choose an unused name in this kDrive folder." : FilenamePrompt.newFileInstructions
            guard let name = await browser.promptForName(title: title, initial: initial, message: instructions, validating: {
                    KDriveRESTSession.acceptsNewFileName($0) ? nil : KDriveRESTFileCopyFailure.invalidName.userMessage
                }), current() else { return nil }
            try await AppStoragePreparation.owner(for: state).prepare()
            guard current() else { return nil }
            let history = KDriveRESTFileCopyHistory(stateDirectory: state)
            let message = folder ? "Creating and verifying the kDrive folder…" : "Creating and verifying the kDrive file…"
            let outcome = try await runPageAction(message, for: origin,
                                                  deliveringSettlement: true) { [session] in
                if folder { try await session.createFolder(named: name, in: page, history: history, confirming: current) }
                else { try await session.createEmptyFile(named: name, in: page, history: history, confirming: current) }
            }
            guard isDisplaying(origin) else { return nil }
            let outcomeMessage = finishFileCopy(outcome, requested: name)
            if case .verified = outcome { refresh() }
            return outcomeMessage
        }
    }

    fileprivate func publishCopy(_ contents: TextDocumentValue, named name: String, from draft: KDriveRESTTextDraft,
        in origin: DraftVisit, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard canPublishCopy(in: origin), current(), let state = copyStateDirectory else { throw KDriveRESTFailure.changed }
        try await AppStoragePreparation.owner(for: state).prepare()
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.isDisplaying(origin) == true && current() && !ApplicationFileActivity.gate.isClosed && !Task.isCancelled
        }
        guard isCurrent(), canPublishCopy(in: origin) else { return nil }
        let history = KDriveRESTFileCopyHistory(stateDirectory: state)
        let outcome = try await runPageAction("Publishing and verifying the new kDrive copy…", for: origin,
                                              deliveringSettlement: true) { [session] in
            try await session.publishTextCopy(contents, named: name, from: draft, in: origin.page,
                history: history, confirming: isCurrent)
        }
        guard isDisplaying(origin) else { return nil }
        return finishFileCopy(outcome, requested: name)
    }

    private func finishFileCopy(_ outcome: KDriveRESTFileCopyOutcome, requested name: String) -> String {
        let (message, retained) = Self.fileCopyFeedback(outcome, requested: name)
        hasCopyActivity = hasCopyActivity || retained
        currentBrowser?.renderKDriveStatus()
        return retained ? message + " Check kDrive Copy Activity." : message
    }

    private static func fileCopyFeedback(_ outcome: KDriveRESTFileCopyOutcome, requested name: String)
        -> (message: String, retained: Bool) {
        let message: String, retained: Bool
        switch outcome {
        case .verified(let actual, let record):
            retained = record
            message = actual.utf8.elementsEqual(name.utf8) ? "Created “\(actual)” in kDrive."
                : "kDrive used “\(actual)” instead. Traverse verified the copy."
        case .nameInUse(let record):
            retained = record
            message = "A file or folder in kDrive already uses that name."
        case .notSubmitted(let record):
            retained = record
            message = "No change request was sent to kDrive."
        case .needsReview:
            retained = true
            message = "The kDrive change wasn’t confirmed."
        }
        return (message, retained)
    }

    @objc func reviewFileCopies() {
        guard let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window,
              canPresent(in: window), request == nil, pageAction == nil, let visit, let page,
              let state = copyStateDirectory else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        let history = KDriveRESTFileCopyHistory(stateDirectory: state)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return isDisplaying(origin) && canPresent(in: window) && browser.isActiveCommandPane && !Task.isCancelled
            }
            let records = try await runPageAction("Reading kDrive Copy Activity…", for: origin) { [session] in
                try await session.pendingFileCopies(in: page, history: history)
            }
            guard current() else { return nil }
            hasCopyActivity = !records.isEmpty
            guard !records.isEmpty else { return "There are no changes to review for this kDrive account." }
            let names = records.map { ($0.createsFolder ? "New Folder · " : "") + $0.name + " · " + $0.folderName }
            guard let choice = await CloudActivitySheet.choose(title: "kDrive Copy Activity", names: names,
                message: "Check the file kDrive reported, or look up the requested name if the reply was lost.",
                checkTitle: "Check Result", in: window), current(), records.indices.contains(choice.index) else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                guard record.canCheck(in: page) else { return "Open the recorded kDrive folder to check this change." }
                let result = try await runPageAction("Checking the recorded kDrive result…", for: origin) { [session] in
                    try await session.checkFileCopy(record, in: page, history: history, confirming: current)
                }
                return switch result {
                case .matchingContents: "A kDrive file at the requested name matches the recorded bytes."
                case .folderVisible: "A kDrive folder is visible at the requested name. Its creation is unconfirmed."
                case .missing: "Nothing uses the requested name. Check the folder listing before trying again."
                case .different: "A different item uses the requested name."
                case .acknowledgedFile(let name, true): "Verified “\(name)” in kDrive. Its contents match the recorded copy."
                case .acknowledgedFile(let name, false): "Couldn’t verify the recorded kDrive copy “\(name)” in this folder."
                }
            case .clear:
                let alert = NSAlert()
                alert.messageText = "Clear the local copy record?"
                alert.informativeText = "This clears the selected review from this Mac and leaves kDrive files in place."
                alert.addButton(withTitle: "Clear Local Record")
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                guard await kDriveAlertResponse(alert, in: window) == .alertFirstButtonReturn, current() else { return nil }
                try await runPageAction("Clearing the local copy record…", for: origin) { [session] in
                    try await session.clearFileCopy(record, in: page, history: history, confirming: current)
                }
                hasCopyActivity = records.count > 1
                checkAccountActivity(in: page)
                return "Cleared the local kDrive copy record."
            }
        }
    }

    @objc func reviewOriginalSaves() {
        guard let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window,
              canPresent(in: window), request == nil, pageAction == nil, let history = draftHistory,
              let visit, let page else { return }
        let origin = DraftVisit(visit: visit.id, page: page)
        beginPageAction { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return nil }
            @MainActor func current() -> Bool {
                self.isDisplaying(origin) && self.canPresent(in: window) && browser.isActiveCommandPane
                    && browser.viewIfLoaded?.window === window && !Task.isCancelled
            }
            let report = try await runPageAction("Reading kDrive Activity…", for: origin) { [session] in
                try await session.originalTextSaveActivity(in: page, history: history)
            }
            guard current() else { return nil }
            let records = report.reviews
            hasDraftActivity = report.hasUnavailableRecords || !records.isEmpty
            guard !records.isEmpty else {
                return report.hasUnavailableRecords ? "Some local kDrive records couldn’t be read." : "There are no local kDrive save records."
            }
            let names = records.map { record in
                guard let date = record.verifiedAt else { return record.displayName + " · Check Save" }
                return record.displayName + " · Backup " + date.formatted(date: .abbreviated, time: .shortened)
            }
            let message = report.hasUnavailableRecords
                ? "Some local records couldn’t be read. Available backups and save records appear below."
                : "Check the current cloud file or open the copy Traverse kept before saving."
            let selected = await CloudActivitySheet.chooseWithBackup(title: "kDrive Activity", names: names,
                message: message,
                checkTitle: "Check Current File", backupTitle: "Open Local Backup", in: window)
            guard let selected, current(), records.indices.contains(selected.index) else { return nil }
            let record = records[selected.index]
            switch selected.action {
            case .check:
                let status = try await runPageAction("Checking the recorded kDrive file…", for: origin) { [session] in
                    try await session.checkOriginalTextSave(record, in: page, history: history)
                }
                return switch status {
                case .matchingSubmission: "The current kDrive text matches the submitted text."
                case .matchingOriginal: "kDrive still shows the original revision and text."
                case .differentObject: "The current kDrive file differs from both recorded versions."
                }
            case .saveBackup:
                let contents = try await runPageAction("Reading the local kDrive backup…", for: origin) { [session] in
                    try await session.readOriginalTextSaveBackup(record, in: page, history: history)
                }
                guard current() else { return nil }
                showBackup(contents, named: record.filename, from: browser)
                return "Opened the local backup."
            case .clear:
                guard await confirmClearingBackup(from: window), current() else { return nil }
                try await runPageAction("Clearing the local kDrive record…", for: origin) { [weak self, weak window, session] in
                    try await session.retireOriginalTextSaveBackup(record, in: page, history: history) { [weak self, weak window] in
                        guard let self, let window else { return false }
                        return self.isDisplaying(origin) && self.canPresent(in: window)
                            && self.currentBrowser?.isActiveCommandPane == true
                    }
                }
                if isDisplaying(origin) { hasDraftActivity = report.hasUnavailableRecords || records.count > 1 }
                return "Cleared the local kDrive record and backup."
            }
        }
    }

    private func beginPageAction(_ work: @escaping @MainActor () async throws -> String?) {
        guard pageAction == nil, let visit else { return }
        let id = UUID()
        notice = nil
        pageAction = (id, Task { [weak self] in
            let result: String?
            do { result = try await work() }
            catch is CancellationError { result = nil }
            catch let error as KDriveRESTFailure { result = error.userMessage }
            catch let error as KDriveRESTTextSaveFailure { result = error.editorMessage }
            catch let error as KDriveRESTFileCopyFailure { result = error.userMessage }
            catch let error as KDriveRESTRenameFailure { result = error.userMessage }
            catch let error as KDriveRESTFileTrashFailure { result = error.userMessage }
            catch let error as BrowserLocalCopyOffer.Changed { result = error.message }
            catch let error as FileOperationFailure { result = error.userMessage }
            catch { result = "Traverse couldn’t complete the kDrive action. Check kDrive Activity for any recorded save." }
            guard let self, pageAction?.id == id else { return }
            pageAction = nil
            guard !Task.isCancelled, self.visit == visit else { return }
            notice = result
            currentBrowser?.renderKDriveStatus()
        })
    }

    private func showBackup(_ text: TextDocumentValue, named filename: String, from browser: BrowserViewController) {
        let snapshot = NativeTextSnapshotController(contents: text, filename: filename, title: filename + " — Local Backup",
            location: nil, status: "Read-only local backup · kDrive", settings: browser.settings)
        showSnapshot(snapshot, from: browser)
    }

    private func showSnapshot(_ snapshot: NativeTextSnapshotController, from browser: BrowserViewController) {
        snapshots[snapshot.id] = snapshot
        snapshot.didClose = { [weak self] id in self?.snapshots[id] = nil }
        snapshot.show(visible: !browser.isControlledVerification)
    }

    private func confirmClearingBackup(from window: NSWindow) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Clear the local kDrive backup?"
        alert.informativeText = "Traverse will remove this backup and its activity record from this Mac. The file in kDrive will stay where it is."
        alert.addButton(withTitle: "Clear Local Backup")
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = cancel
        return await kDriveAlertResponse(alert, in: window) == .alertFirstButtonReturn
    }
}

@MainActor private final class KDriveEditorDraftOrigin {
    private weak var tab: KDriveAPITabController?
    private let visit: KDriveAPITabController.DraftVisit
    private var draft: KDriveRESTTextDraft
    private let comparisonID = UUID()
    private var remembersConfirmation = false
    private var retired = false

    init(tab: KDriveAPITabController, visit: KDriveAPITabController.DraftVisit, draft: KDriveRESTTextDraft) {
        self.tab = tab
        self.visit = visit
        self.draft = draft
    }

    var editorDraft: EditorConnectedDraft {
        let unavailable = "Open a fresh local draft from the original kDrive folder to check the current file."
        let publication: EditorConnectedDraft.Publication? = visit.page.canOfferNewFiles
            ? .init(provider: .kDrive, folderName: visit.page.trail.last?.name,
                isAvailable: { [self] in tab?.canPublishCopy(in: visit) == true }, publish: { [self] contents, window, suffix, current in
                    try await publish(contents, in: window, suggestedExtension: suffix, confirming: current)
                }) : nil
        let saveOriginal: EditorConnectedDraft.OriginalSave? = visit.page.canOfferOriginalTextDraft
            ? .init(title: "Save Changes to kDrive…", isAvailable: { [self] in
                !retired && tab?.canUseDraft(in: visit) == true
            }, save: { [self] contents, window, current in
                try await save(contents, in: window, whileCurrent: current)
            }, resetConfirmation: { [self] in remembersConfirmation = false }) : nil
        return .init(providerName: "kDrive", original: .init(reference: .connectedOriginal(comparisonID), name: draft.name,
            unavailable: unavailable, isAvailable: { [self] in tab?.canUseDraft(in: visit) == true }, read: { [self] in
                guard let tab else { throw EditorComparisonLoadFailure.unavailable(unavailable) }
                return try await tab.readOriginal(draft, in: visit)
            }), publication: publication, originalSave: saveOriginal)
    }

    private func publish(_ contents: TextDocumentValue, in window: NSWindow, suggestedExtension: String?,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let tab, tab.canPublishCopy(in: visit), current(), window.isKeyWindow, window.attachedSheet == nil else {
            throw KDriveRESTFailure.changed
        }
        let original = draft.name
        let name = original as NSString
        let suffix = name.pathExtension.isEmpty ? suggestedExtension ?? "" : name.pathExtension
        let suggested = name.deletingPathExtension + " Copy" + (suffix.isEmpty ? "" : "." + suffix)
        let form = NativeTextInputSheet(title: "Publish a New kDrive Copy", confirmTitle: "Publish Copy",
            message: "Create a separate file in the original kDrive folder from the current editor text.",
            initial: KDriveRESTSession.acceptsNewFileName(suggested, differingFrom: original) ? suggested : "Draft Copy.txt",
            fieldLabel: "Filename") {
                KDriveRESTSession.acceptsNewFileName($0, differingFrom: original) ? nil : "Enter a different, valid kDrive filename."
            }
        guard let chosen = await form.choose(in: window), current(), tab.canPublishCopy(in: visit) else { return nil }
        if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return try await tab.publishCopy(contents, named: chosen, from: draft, in: visit) { [weak window] in
            current() && window?.isKeyWindow == true && window?.attachedSheet == nil
        }
    }

    private func save(_ contents: TextDocumentValue, in window: NSWindow,
                      whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let tab, !retired, tab.canUseDraft(in: visit), current(), window.isKeyWindow,
              window.attachedSheet == nil else {
            remembersConfirmation = false
            throw KDriveRESTFailure.changed
        }
        guard contents.encoded != draft.contents.encoded else { return "The draft already matches the opened kDrive text." }
        let skipsConfirmation = remembersConfirmation
        remembersConfirmation = false
        guard contents.encoded.count <= KDriveRESTSession.maximumOriginalTextBytes else {
            return "kDrive Save supports up to 64 KiB of UTF-8 text."
        }
        try await tab.session.validateOriginalTextDraftForSave(draft, in: visit.page)
        guard !retired, current(), tab.canUseDraft(in: visit), window.isKeyWindow, window.attachedSheet == nil else {
            throw KDriveRESTFailure.changed
        }
        let skipsNextConfirmation: Bool
        if skipsConfirmation {
            skipsNextConfirmation = true
        } else {
            let alert = NSAlert()
            alert.messageText = "Save changes to kDrive?"
            alert.informativeText = "Update the checked revision of “\(draft.name)”. Traverse keeps the original text in kDrive Activity, and your edit stays open in the editor."
            alert.addButton(withTitle: "Save Changes")
            let cancel = alert.addButton(withTitle: "Cancel")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Skip this confirmation for this draft"
            alert.suppressionButton?.state = .off
            alert.window.initialFirstResponder = cancel
            let response = await kDriveAlertResponse(alert, in: window)
            try Task.checkCancellation()
            guard response == .alertFirstButtonReturn else { return nil }
            skipsNextConfirmation = alert.suppressionButton?.state == .on
        }
        guard current(), tab.canUseDraft(in: visit) else { throw KDriveRESTFailure.changed }
        retired = true
        let stopGeneration = tab.stopGeneration
        let result = try await tab.saveOriginal(contents, from: draft, in: visit, window: window, whileCurrent: current)
        if case .verified(let saved) = result, let next = saved.nextDraft, current(), tab.canUseDraft(in: visit) {
            draft = next
            retired = false
            remembersConfirmation = skipsNextConfirmation && saved.backupSettled && stopGeneration == tab.stopGeneration
        }
        return switch result {
        case .verified(let saved) where !saved.backupSettled:
            "Saved and verified on kDrive. Check the local backup in Activity before saving again."
        case .verified where retired:
            "Saved and verified on kDrive. Open a fresh draft to keep editing. The backup is in Activity."
        case .verified:
            "Saved and verified on kDrive. The previous text is in Activity."
        case .notSubmitted: "The save stopped before upload. Your draft and the kDrive Activity backup are available."
        case .sawPreconditionFailure: "kDrive refused the save because the revision changed. Your draft and the local backup are available."
        case .needsReview: "The kDrive save is unconfirmed. Check kDrive Activity. Your local draft is still available."
        }
    }
}

@MainActor private func kDriveAlertResponse(_ alert: NSAlert, in window: NSWindow) async -> NSApplication.ModalResponse {
    guard !Task.isCancelled else { return .cancel }
    return await withTaskCancellationHandler {
        await alert.beginSheetModal(for: window)
    } onCancel: {
        Task { @MainActor [weak window, weak alert] in
            guard let window, let alert, window.attachedSheet === alert.window else { return }
            window.endSheet(alert.window, returnCode: .cancel)
        }
    }
}

extension KDriveRESTTextSaveFailure {
    var editorMessage: String {
        switch self {
        case .unavailable: "This file isn’t eligible for checked kDrive editing."
        case .changed: "The selected kDrive file or revision changed. Open a fresh copy to continue."
        case .invalidText: "The kDrive draft needs the original UTF-8 text format and must fit within 64 KiB."
        case .unchanged: "The draft already matches the original kDrive text."
        case .backupUnavailable: "The private kDrive backup store is unavailable. Your local draft is still available."
        case .awaitingReview: "This file has a local record in kDrive Activity. Review it before saving again."
        }
    }
}
