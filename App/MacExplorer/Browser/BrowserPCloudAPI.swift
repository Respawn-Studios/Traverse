import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class PCloudAPITabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    private struct Visit: Equatable {
        let id: UUID
        let location: PCloudFolderLocation
    }

    private struct RevisionChoice: Sendable {
        enum Action: Sendable { case check, compare, openText, download, copy }
        let id: UInt64
        var action: Action = .check
    }

    private enum VersionCopyTarget: Sendable {
        case currentFolder
        case pane(CopyDestination)
    }

    let session: PCloudRESTSession
    let root: PCloudFolderLocation
    private(set) var savedShortcut: PCloudRESTSavedConnection.SavedShortcut?
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    private weak var browser: BrowserViewController?
    private var visit: Visit?
    private var lastPage: PCloudRESTFolderPage
    private var request: Task<Void, Never>?
    private var folderAction: (id: UUID, task: Task<Void, Never>)?
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private var revisionSnapshots: [UUID: NativeTextSnapshotController] = [:]
    private let versions = CloudVersionPresentation()
    private lazy var localUploadDrop = CloudLocalFileUploadDrop(listing: listing,
        maximumFiles: { CloudUploadGroupReport.maximumFiles },
        allowsSingleFolder: { [weak self] in self?.canReceiveLocalFolder == true }, target: { [weak self] in
        guard let self, canReceiveLocalFile, let browser = currentBrowser, let page else { return nil }
        return (browser, page.id)
    }, upload: { [weak self] offer, page in self?.receiveLocalPaneFiles(offer, on: page) == true })
    private var closed = false

    private(set) var notice: String?
    private(set) var runningMessage: String?
    private(set) var activityAvailable = false
    private(set) var activityUnavailable = false
    static let activityUnavailableMessage = "Some local pCloud Activity records couldn’t be read."
    private(set) var transferProgress: BrowserViewController.StatusContextProgress?
    #if DEBUG
    var historyForVerification: PCloudRESTFolderCreateHistory?
    var renameHistoryForVerification: PCloudRESTFolderRenameHistory?
    var trashHistoryForVerification: PCloudRESTFileTrashHistory?
    var uploadHistoryForVerification: PCloudRESTFileUploadHistory?
    var uploadSourceForVerification: (() -> URL?)?
    var uploadFolderForVerification: (() -> URL?)?
    var downloadDestinationForVerification: (() -> URL?)?
    var downloadStagingForVerification: URL?
    var revisionSnapshotForVerification: NativeTextSnapshotController? { revisionSnapshots.values.first }
    var revisionComparisonForVerification: EditorComparisonPlan? { versions.verifiedComparison }
    #endif

    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    var isLoading: Bool { request != nil }
    var isCheckingActivity: Bool { activityRead != nil }
    var isConnected: Bool { !closed }
    var page: PCloudRESTFolderPage? { lastPage.location == visit?.location && listing.hasPage ? lastPage : nil }
    var canOpenSelection: Bool {
        guard request == nil, folderAction == nil, let page, let index = listing.selectedSourceIndex,
              page.items.indices.contains(index) else { return false }
        let item = page.items[index]
        return item.folderID != nil || item.fileID != nil
    }
    var canCreateFolder: Bool {
        guard request == nil, folderAction == nil, page?.canOfferFolderCreation == true, history != nil,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView) else { return false }
        return canPresent(in: window)
    }
    var canRenameFolder: Bool {
        guard canCreateFolder, renameHistory != nil, !ApplicationFileActivity.gate.isClosed, let page,
              let index = listing.selectedSourceIndex, page.items.indices.contains(index) else { return false }
        return page.canRenameFolder(page.items[index].id)
    }
    var canShowFileProperties: Bool {
        guard request == nil, folderAction == nil, let page, let selected = listing.selectedSourceIndex,
              page.items.indices.contains(selected), page.items[selected].fileID != nil,
              let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window else { return false }
        return canPresent(in: window)
    }
    var canReviewTrash: Bool {
        guard request == nil, folderAction == nil, page != nil, !ApplicationFileActivity.gate.isClosed,
              let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window
        else { return false }
        return canPresent(in: window)
    }

    private var selectedTrashableItems: [PCloudRESTListedItem] {
        guard canReviewTrash, let page, let browser = currentBrowser, !browser.isReadOnlyFileSession,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView),
              trashHistory != nil else { return [] }
        return listing.selectedSourceIndices.compactMap { index -> PCloudRESTListedItem? in
            guard page.items.indices.contains(index) else { return nil }
            let item = page.items[index]
            return page.canMoveFileToTrash(item.id) ? item : nil
        }
    }

    var canMoveSelectedFileToTrash: Bool {
        !selectedTrashableItems.isEmpty
    }

    init(session: PCloudRESTSession, root: PCloudRESTFolderPage, savedShortcut: PCloudRESTSavedConnection.SavedShortcut?) {
        self.session = session
        self.root = root.location
        self.savedShortcut = savedShortcut
        lastPage = root
        super.init(frame: .zero)
        pin(listing, inside: self)
        table.setAccessibilityLabel("Files in the current pCloud folder")
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.contextMenuProvider = { [weak self] in self?.menu() }
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onBack = { [weak self] in self?.currentBrowser?.goBack(nil) }
        table.onUp = { [weak self] in self?.currentBrowser?.goUp(nil) }
        table.onRename = { [weak self] in self?.renameFolder() }
        table.nameClickRenameEnabled = { [weak self] in
            guard let self, let browser = currentBrowser else { return false }
            return browser.settings.renamesSelectedNameOnClick && canRenameFolder
        }
        table.onNameClickRename = { [weak self] in self?.renameFolder() }
        table.onTrash = { [weak self] in self?.moveSelectedFileToTrash() }
        table.onPermanentDelete = { [weak self] in self?.moveSelectedFileToTrash() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopy() }
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        listing.targetedFileDrop = (
            validate: { [weak self] info, folder in folder == nil && self?.validateCloudOrLocalDrop(info) == true },
            accept: { [weak self] info, folder in folder == nil && self?.acceptCloudOrLocalDrop(info) == true }
        )
        localFileDrag.install()
        table.onFocus = { [weak self] in
            if let browser = self?.currentBrowser { browser.workspace?.activate(browser) }
        }
        table.onShortcut = { [weak self] event in
            guard event.keyCode == 53, let self, isLoading else { return false }
            stop()
            return true
        }
        listing.selectionDidChange = { [weak self] in self?.currentBrowser?.renderPCloudStatus() }
    }

    required init?(coder: NSCoder) { nil }

    private var currentBrowser: BrowserViewController? {
        guard !closed, let visit, let browser, !browser.isBrowserSuspended, browser.currentPCloudAPITab === self,
              browser.locationVisitID == visit.id, browser.location == .pCloudAPI(visit.location) else { return nil }
        return browser
    }

    private var history: PCloudRESTFolderCreateHistory? {
        #if DEBUG
        if let historyForVerification { return historyForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(PCloudRESTFolderCreateHistory.init(stateDirectory:))
    }

    private var uploadHistory: PCloudRESTFileUploadHistory? {
        #if DEBUG
        if let uploadHistoryForVerification { return uploadHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(PCloudRESTFileUploadHistory.init(stateDirectory:))
    }

    private var renameHistory: PCloudRESTFolderRenameHistory? {
        #if DEBUG
        if let renameHistoryForVerification { return renameHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(PCloudRESTFolderRenameHistory.init(stateDirectory:))
    }

    private var trashHistory: PCloudRESTFileTrashHistory? {
        #if DEBUG
        if let trashHistoryForVerification { return trashHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map(PCloudRESTFileTrashHistory.init(stateDirectory:))
    }

    func attach(to browser: BrowserViewController, location: PCloudFolderLocation) {
        self.browser = browser
        visit = .init(id: browser.locationVisitID, location: location)
        notice = nil
        serviceVisit()
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func leaveVisit() {
        visit = nil
        localFileDrag.retire()
        localUploadDrop.retire()
        activityRead?.task.cancel()
        folderAction?.task.cancel()
        request?.cancel()
    }

    func stop() {
        folderAction?.task.cancel()
        request?.cancel()
    }

    func disconnect(refreshingCloudLocations: Bool) async {
        closed = true
        leaveVisit()
        if refreshingCloudLocations, !ApplicationFileActivity.gate.isClosed, let browser, browser.workspace?.isClosing != true {
            browser.refreshCloudStorageLocations()
        }
        let pending = request
        let action = folderAction?.task
        let activity = activityRead?.task
        let snapshots = Array(revisionSnapshots.values)
        revisionSnapshots.removeAll()
        let comparison = versions.takeComparison()
        await session.disconnect()
        await pending?.value
        await action?.value
        await activity?.value
        for snapshot in snapshots { await snapshot.closeAndDrain() }
        await comparison?.closeAndDrain()
        browser = nil
    }

    func renameSavedShortcut(_ shortcut: PCloudRESTSavedConnection.SavedShortcut) {
        guard savedShortcut?.id == shortcut.id else { return }
        savedShortcut = shortcut
        guard let browser else { return }
        browser.renameCloudTabDisplayName(matching: { browser.pCloudAPITabs[$0] === self },
            nickname: shortcut.nickname, for: .pCloudAPI(root))
    }

    func closeSavedTab() {
        guard let browser, let tab = browser.tabs.first(where: { browser.pCloudAPITabs[$0.id] === self }) else { return }
        if browser.tabs.count == 1 {
            browser.pCloudAPITabs[tab.id] = nil
            browser.navigate(to: .computer)
        } else {
            browser.closeTab(id: tab.id)
        }
    }

    @objc func activateSelection() {
        guard canOpenSelection, let browser = currentBrowser, browser.isActiveCommandPane, let shown = page,
              let index = listing.selectedSourceIndex else { return }
        let item = shown.items[index]
        if item.folderID != nil {
            let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.listing.selectedSourceIndex == index }
            read(navigating: remainsSelected) { [session] in try await session.openFolder(item.id, in: shown) }
            return
        }
        if canEditLocalCopy {
            editLocalCopy()
            return
        }
        quickLookSelection()
    }

    @objc func quickLookSelection() {
        guard request == nil, folderAction == nil, let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let entry = selectedDownload else { return }
        let key = "pcloud:\(root.connectionID.uuidString):\(entry.id):\(entry.modified)"
        beginFolderAction(in: shown, window: window) { [weak self, weak browser] current in
            guard let self, let browser else { return nil }
            let url = try await self.requestAction("Preparing Quick Look for “\(entry.name)”…", in: shown) { [session] in
                try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: entry.name) {
                    try await session.readPreviewBytes(id: entry.id, in: shown, confirming: current)
                }
            }
            guard current() else { return nil }
            browser.quickLook.previewStagedURL(url)
            return nil
        }
    }

    func refresh() {
        guard let visit, request == nil, folderAction == nil else { return }
        let current = lastPage
        read { [session] in try await session.reopen(visit.location, from: current) }
    }

    private func serviceVisit() {
        guard let visit else { return }
        if lastPage.location == visit.location, request == nil { show(lastPage) }
        else {
            listing.clear(whileLoading: .pCloudAPI(visit.location))
            if request == nil {
                let current = lastPage
                read { [session] in try await session.reopen(visit.location, from: current) }
            }
        }
        currentBrowser?.renderPCloudStatus()
    }

    private static let dateReader: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return parser
    }()

    private func show(_ page: PCloudRESTFolderPage) {
        listing.show(page.items.map { item in
            .init(name: item.name, isFolder: item.folderID != nil, byteCount: item.byteCount.flatMap(Int64.init(exactly:)),
                  modifiedAt: Self.dateReader.date(from: item.modified))
        }, in: .pCloudAPI(page.location))
        checkLocalActivity()
    }

    private func read(navigating: (@MainActor () -> Bool)? = nil,
                      _ work: @escaping @Sendable () async throws -> PCloudRESTFolderPage) {
        guard let visit, currentBrowser != nil, request == nil else { return }
        activityRead?.task.cancel()
        notice = nil
        request = Task { [weak self] in
            let outcome: Result<PCloudRESTFolderPage, Error>
            do { outcome = .success(try await work()) } catch { outcome = .failure(error) }
            guard let self else { return }
            request = nil
            guard !closed else { return }
            if case .success(let page) = outcome { lastPage = page }
            guard self.visit == visit, let browser = currentBrowser else { serviceVisit(); return }
            switch outcome {
            case .success(let updated):
                if navigating?() == true { browser.navigate(to: .pCloudAPI(updated.location)); return }
                guard updated.location == visit.location else { serviceVisit(); return }
                show(updated)
            case .failure(is CancellationError): notice = "The pCloud request was stopped."
            case .failure(let error): notice = (error as? PCloudRESTFailure)?.userMessage ?? "Couldn’t read this pCloud folder."
            }
            browser.renderPCloudStatus()
        }
        currentBrowser?.renderPCloudStatus()
    }

    private func canPresent(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        #if DEBUG
        if let browser = currentBrowser, browser.isControlledVerification, browser.viewIfLoaded?.window === window { return true }
        #endif
        return window.isKeyWindow
    }

    private func menu() -> NSMenu? {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return nil }
        let menu = NSMenu()
        if canOpenSelection { menu.addItem(BrowserMenus.item("Open", #selector(activateSelection), target: self)) }
        if canRenameFolder { menu.addItem(BrowserMenus.item("Rename…", #selector(renameFolder), target: self)) }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canCopyToPCloudPane { menu.addItem(BrowserMenus.item("Copy to pCloud Pane…", #selector(copyToPCloudPane), target: self)) }
        if canCopyToNextcloudPane { menu.addItem(BrowserMenus.item("Copy to Nextcloud Pane…", #selector(copyToNextcloudPane), target: self)) }
        if canUploadFile {
            menu.addItem(BrowserMenus.item("Upload Files to pCloud…", #selector(uploadFile), target: self))
            if canUploadLocalFolder { menu.addItem(BrowserMenus.item("Upload Folder to pCloud…", #selector(uploadFolder), target: self)) }
            if canPasteLocalFile {
                menu.addItem(BrowserMenus.item("Paste", #selector(pasteLocalCopy), target: self))
            }
            menu.addItem(BrowserMenus.item("New File…", #selector(createTextFile), target: self))
        }
        if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
        if canDuplicateFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateFile), target: self)) }
        if canMoveSelectedFileToTrash {
            let count = selectedTrashableItems.count
            let title = count > 1 ? "Move \(count) Files to pCloud Trash…" : "Move to pCloud Trash…"
            menu.addItem(BrowserMenus.item(title, #selector(moveSelectedFileToTrash), target: self))
        }
        if canDownloadSelection { menu.addItem(BrowserMenus.item("Download from pCloud…", #selector(downloadSelection), target: self)) }
        if canDownloadFolder { menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self)) }
        if canCopyToLocalPane {
            menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self))
        }
        if canShowFileProperties {
            menu.addItem(BrowserMenus.item("Version History…", #selector(showRevisionHistory), target: self))
            menu.addItem(BrowserMenus.item("Properties…", #selector(showFileProperties), target: self))
        }
        if page != nil, history != nil, request == nil, folderAction == nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(BrowserMenus.item("pCloud Activity…", #selector(reviewActivity), target: self))
        }
        if page != nil {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
        }
        return menu.items.isEmpty ? nil : menu
    }

    private var connectionPreferenceKey: String {
        "pcloud:\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: "pCloud",
            providerMark: .webDAV(.pCloud),
            settings: browser.settings,
            in: window
        )
    }

    var canEditLocalCopy: Bool {
        guard LocalTextEditorFeature.ordinaryEnabled, canShowFileProperties, let page, let index = listing.selectedSourceIndex,
              currentBrowser?.isReadOnlyFileSession == false, currentBrowser?.recoverableFileOperations != nil
        else { return false }
        return page.canReadEditorDraft(page.items[index].id)
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let shown = page, let visit, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let index = listing.selectedSourceIndex else { return }
        let entry = shown.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.listing.selectedSourceIndex == index }
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            let canRead: @MainActor @Sendable () -> Bool = { current() && remainsSelected() && !browser.isReadOnlyFileSession }
            let draft = try await requestAction("Reading the selected pCloud file…", in: shown) { [session] in
                try await session.readEditorDraft(id: entry.id, in: shown, confirming: canRead)
            }
            guard canRead() else { return nil }
            let origin = editorOrigin(draft, itemID: entry.id, in: shown, visit: visit, from: browser)
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: entry.name,
                from: browser, in: window, connectedDraft: origin,
                copyMessage: "Save a local draft of this pCloud file to edit in Traverse.", whileCurrent: canRead)
        }
    }

    private func editorOrigin(_ draft: PCloudRESTEditorDraft, itemID: String, in shown: PCloudRESTFolderPage,
                              visit: Visit, from browser: BrowserViewController) -> EditorConnectedDraft {
        let ownsOriginal: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                && self.visit == visit && page?.showsOriginal(for: draft) == true && !ApplicationFileActivity.gate.isClosed
        }
        let available: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return ownsOriginal() && request == nil && folderAction == nil
        }
        let unavailable = "Open a new local draft from the current pCloud folder to check the original."
        let original = EditorDraftOriginal(reference: .connectedOriginal(UUID()), name: draft.name,
            unavailable: unavailable, isAvailable: available, read: { [weak self] in
                guard let self, available() else { throw EditorComparisonLoadFailure.unavailable(unavailable) }
                let checked = try await self.requestAction("Checking the original pCloud file…", in: shown) { [session = self.session] in
                    try await session.readEditorDraft(id: itemID, in: shown, confirming: ownsOriginal)
                }
                guard ownsOriginal() else { throw EditorComparisonLoadFailure.unavailable(unavailable) }
                return checked.contents
            })
        let publication: EditorConnectedDraft.Publication? = if shown.canOfferFileUpload && uploadHistory != nil {
            .init(provider: .pCloud, folderName: shown.location.name, isAvailable: available,
                publish: { [weak self] contents, editor, suffix, current in
                    guard let self, available() else { throw PCloudRESTFailure.changed }
                    let message = try await self.publishEditorCopy(contents, of: draft, in: shown, editor: editor,
                        suggestedExtension: suffix, owningOriginal: ownsOriginal, whileCurrent: current)
                    if self.visit == visit, let browser = self.currentBrowser, let message {
                        self.notice = message
                        browser.renderPCloudStatus()
                    }
                    return message
                })
        } else { nil }
        return .init(providerName: "pCloud", original: original, publication: publication)
    }

    private func publishEditorCopy(_ contents: TextDocumentValue, of draft: PCloudRESTEditorDraft, in shown: PCloudRESTFolderPage,
        editor: NSWindow, suggestedExtension: String?, owningOriginal: @escaping @MainActor @Sendable () -> Bool,
        whileCurrent currentEditor: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let current: @MainActor @Sendable () -> Bool = { [weak editor] in
            guard let editor else { return false }
            return owningOriginal() && currentEditor() && editor.isKeyWindow && editor.attachedSheet == nil && !Task.isCancelled
        }
        guard current(), uploadHistory != nil else { throw PCloudRESTFailure.changed }
        guard contents.encoded.count <= PCloudRESTSession.maximumEditorDraftBytes else { throw PCloudRESTEditorDraftFailure.unsupportedText }
        let file = draft.name as NSString
        let ext = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggestion = file.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let originalName = draft.name
        let initial = [suggestion, "Draft Copy.txt"].first {
            PCloudRESTSession.acceptsFileCopyName($0, differingFrom: originalName)
        } ?? ""
        let form = NativeTextInputSheet(title: "Publish a New pCloud Copy", confirmTitle: "Publish Copy",
            message: "Publish the current editor text in “\(shown.location.name)”. pCloud keeps the original and can choose another name if needed.",
            initial: initial, fieldLabel: "File name and extension") {
                PCloudRESTSession.acceptsFileCopyName($0, differingFrom: originalName) ? nil : "Enter a different, valid pCloud file name."
            }
        guard let name = await form.choose(in: editor) else { return nil }
        if form.isReturningKeyFocus { editor.makeKeyAndOrderFront(nil) }
        guard current(), folderAction == nil else { return nil }
        return try await publishNamedEditorCopy(contents, named: name, of: draft, in: shown, whileCurrent: current)
    }

    func publishNamedEditorCopy(_ contents: TextDocumentValue, named name: String, of draft: PCloudRESTEditorDraft,
                                in shown: PCloudRESTFolderPage,
                                whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              !ApplicationFileActivity.gate.isClosed, current(), folderAction == nil,
              let uploadHistory else { throw PCloudRESTFailure.changed }
        let outcome = try await requestAction("Publishing and verifying the pCloud copy…", in: shown, settling: true) { [session] in
            let offer = try await session.prepareTextCopy(contents, named: name, of: draft, in: shown)
            guard current() else { throw PCloudRESTFailure.changed }
            return try await session.uploadFile(offer, in: shown, excluding: [], history: uploadHistory, confirming: current)
        }
        return await finishFileUpload(outcome, in: shown, verb: "Published", reveal: true, whileCurrent: current)
    }

    private var selectedDownload: PCloudRESTListedItem? {
        guard let entry = selectedLocalDownload, let size = entry.byteCount,
              size <= UInt64(PCloudRESTSession.maximumDownloadBytes) else { return nil }
        return entry
    }

    private var selectedLocalDownload: PCloudRESTListedItem? {
        guard let page, let index = listing.selectedSourceIndex, page.items.indices.contains(index) else { return nil }
        let entry = page.items[index]
        guard page.canDownloadLocalFile(entry.id), let size = entry.byteCount,
              size <= UInt64(PCloudRESTSession.maximumDownloadBytes) || downloadStagingDirectory != nil
        else { return nil }
        return entry
    }

    private var downloadStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }

    var canDownloadSelection: Bool {
        !ApplicationFileActivity.gate.isClosed && canShowFileProperties && selectedLocalDownload != nil && currentBrowser?.isReadOnlyFileSession == false
            && currentBrowser?.recoverableFileOperations != nil
    }

    private var selectedLocalFolder: (page: PCloudRESTFolderPage, item: PCloudRESTListedItem, index: Int)? {
        guard RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload, !ApplicationFileActivity.gate.isClosed,
              request == nil, folderAction == nil, let page, let index = listing.selectedSourceIndex, page.items.indices.contains(index),
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil, let window = browser.viewIfLoaded?.window, canPresent(in: window)
        else { return nil }
        let item = page.items[index]
        return page.canDownloadLocalFolder(item.id) ? (page, item, index) : nil
    }

    var canDownloadFolder: Bool { selectedLocalFolder != nil }
    var localPaneCopyTitle: String { canDownloadFolder ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }

    var canCopyToLocalPane: Bool {
        guard let browser = currentBrowser else { return false }
        if let folder = selectedLocalFolder {
            return CloudDownloadPresentation.canCopyToPane(named: folder.item.name, from: browser)
        }
        guard canDownloadSelection, let file = selectedLocalDownload else { return false }
        return CloudDownloadPresentation.canCopyToPane(named: file.name, from: browser)
    }

    private typealias CopyDestination = CloudPaneCopyDestination<PCloudRESTFolderPage>

    private var canReceivePaneCopy: Bool {
        request == nil && folderAction == nil && page?.canOfferFileUpload == true && uploadHistory != nil
            && currentBrowser?.isReadOnlyFileSession == false && !ApplicationFileActivity.gate.isClosed
    }

    private func copyDestinations(in shown: PCloudRESTFolderPage, from browser: BrowserViewController, window: NSWindow,
                                  admitting: (PCloudRESTFolderPage) -> Bool) -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentPCloudAPITab, receiver !== self, receiver.canReceivePaneCopy,
                  let page = receiver.page, admitting(page) else { return nil }
            let folders = page.location.trail.map(\.name)
            if shown.representsSameAccount(as: page) { return (page, folders) }
            let account = page.account?.email ?? receiver.savedShortcut?.nickname ?? "Other pCloud account"
            return (page, [account] + folders)
        }
    }

    var canCopyToPCloudPane: Bool {
        guard canShowFileProperties, !ApplicationFileActivity.gate.isClosed, let shown = page, let selected = selectedDownload,
              let browser = currentBrowser, !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return false }
        return !copyDestinations(in: shown, from: browser, window: window, admitting: { shown.canCopyFile(selected.id, to: $0) }).isEmpty
    }

    @objc func copyToPCloudPane() {
        guard canCopyToPCloudPane, let shown = page, let selected = selectedDownload,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.selectedDownload?.id == selected.id }
        let destinations = copyDestinations(in: shown, from: browser, window: window) { shown.canCopyFile(selected.id, to: $0) }
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window, current(), remainsSelected() else { return nil }
            let title = "Copy to pCloud Pane"
            guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
            @MainActor func currentReceiver() -> PCloudAPITabController? {
                guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentPCloudAPITab,
                      receiver.canReceivePaneCopy, receiver.page?.id == destination.page.id else { return nil }
                return receiver
            }
            guard current(), remainsSelected(), currentReceiver() != nil else { throw PCloudRESTFailure.changed }
            let proposed = PCloudRESTSession.acceptsFileUploadName(selected.name) ? selected.name : "pCloud Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, proposed) }
            else {
                let detail = shown.representsSameAccount(as: destination.page)
                    ? "Traverse will verify the new file."
                    : "The receiving folder sets access to the new file. Traverse will verify the copy."
                let sheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy “\(selected.name)” to \(destination.title). \(detail)",
                    initial: proposed, fieldLabel: "Name in pCloud") {
                        PCloudRESTSession.acceptsFileUploadName($0) ? nil : "Enter a valid pCloud filename."
                    }
                name = await sheet.choose(in: window)
                if name != nil, remainsSelected(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            }
            guard let name else { return nil }
            let sourceIsCurrent: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            guard sourceIsCurrent(), let receiver = currentReceiver() else { throw PCloudRESTFailure.changed }
            return try await requestAction("Copying and verifying in pCloud…", in: shown, settling: true) { [session] in
                try await receiver.receivePaneCopy(into: destination.page, whileSourceIsCurrent: sourceIsCurrent) { receiving, current in
                    try await receiving.preparePaneCopy(selected.id, from: session, in: shown, named: name, to: destination.page, confirming: current)
                }
            }
        }
    }

    private func receivePaneCopy(into expected: PCloudRESTFolderPage, whileSourceIsCurrent sourceIsCurrent: @escaping CloudLocalFileDrag.Current,
        preparing prepare: @escaping @MainActor (PCloudRESTSession, @escaping CloudLocalFileDrag.Current) async throws -> PCloudRESTFileUploadOffer)
        async throws -> String {
        guard canReceivePaneCopy, let browser = currentBrowser, let visit, let history = uploadHistory else {
            throw PCloudRESTFailure.changed
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return sourceIsCurrent() && currentBrowser === browser && self.visit == visit && page?.id == expected.id
                && !browser.isReadOnlyFileSession && !Task.isCancelled
        }
        let outcome = try await requestAction("Receiving and verifying a pCloud copy…", in: expected, settling: true) { [session] in
            guard current() else { throw PCloudRESTFailure.changed }
            let offer = try await prepare(session, current)
            return try await session.uploadFile(offer, in: expected, excluding: [], history: history, confirming: current)
        }
        let message = await finishFileUpload(outcome, in: expected, verb: "Copied", reveal: true, whileCurrent: current)
        if self.visit == visit, currentBrowser === browser {
            notice = message
            browser.renderPCloudStatus()
        }
        return message
    }

    var canCopyToNextcloudPane: Bool {
        guard canShowFileProperties, !ApplicationFileActivity.gate.isClosed, let page, let selected = selectedDownload,
              page.canCopyFileToNextcloud(selected.id), let browser = currentBrowser, !browser.isReadOnlyFileSession,
              browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window, canPresent(in: window) else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window).isEmpty
    }

    @objc func copyToNextcloudPane() {
        guard canCopyToNextcloudPane, let shown = page, let selected = selectedDownload,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.selectedDownload?.id == selected.id }
        let destinations = WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window)
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window, current(), remainsSelected() else { return nil }
            let title = "Copy to Nextcloud"
            guard let destination = await WebDAVTabController.CopyDestination.choose(destinations, title: title, in: window)
            else { return nil }
            guard current(), remainsSelected(), WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window) != nil
            else { throw PCloudRESTFailure.changed }
            let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "pCloud Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let sheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Copy the data of “\(selected.name)” to \(destination.title). The receiving folder sets access to the copy.",
                    initial: initial, fieldLabel: "Name in Nextcloud") {
                        WebDAVSession.acceptsFileCopyName($0) ? nil : "Enter a valid Nextcloud filename."
                    }
                name = await sheet.choose(in: window)
                if name != nil, remainsSelected(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            }
            guard let name else { return nil }
            let mayCopy: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            guard mayCopy(), let receiver = WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window)
            else { throw PCloudRESTFailure.changed }
            do {
                let outcome = try await requestAction("Copying from pCloud to Nextcloud…", in: shown, settling: true) { [session] in
                    let source = try await session.copySource(id: selected.id, in: shown, confirming: mayCopy)
                    return try await receiver.receivePCloudCopy(source, named: name, in: destination.page, whileSourceIsCurrent: mayCopy)
                }
                return WebDAVTabController.paneCopyMessage(outcome, from: "pCloud")
            } catch let failure as WebDAVFailure { return failure.userMessage }
        }
    }

    private func validateCloudOrLocalDrop(_ info: NSDraggingInfo) -> Bool {
        if let remote = RemoteDownloadDrag.capture(info) {
            return remote.allowsUniversalTransfer(to: self, intoFolderRow: nil)
        }
        guard canReceiveLocalFile, let browser = currentBrowser, page != nil else { return false }
        return BrowserDragDropController.captureLocalFileCopies(
            info, upTo: CloudUploadGroupReport.maximumFiles, excluding: browser.chosenCloudRoots,
            controlAliases: listing.table.behavior.controlAliasesEnabled, allowingSingleFolder: canReceiveLocalFolder
        ) != nil
    }

    private func acceptCloudOrLocalDrop(_ info: NSDraggingInfo) -> Bool {
        if let remote = RemoteDownloadDrag.capture(info) {
            return remote.admitUniversalTransfer(to: self, intoFolderRow: nil) { [weak self] msg in
                self?.notice = msg
                self?.currentBrowser?.renderPCloudStatus()
            }
        }
        guard canReceiveLocalFile, let browser = currentBrowser, let page,
              let copy = BrowserDragDropController.captureLocalFileCopies(
                  info, upTo: CloudUploadGroupReport.maximumFiles, excluding: browser.chosenCloudRoots,
                  controlAliases: listing.table.behavior.controlAliasesEnabled, allowingSingleFolder: canReceiveLocalFolder
              ) else { return false }
        return receiveLocalPaneFiles(.init(drop: copy), on: page.id)
    }

    func uploadStagedExternalFile(_ url: URL) -> Bool {
        uploadStagedExternalFiles([url])
    }

    func uploadStagedExternalFiles(_ urls: [URL], fromStagedTransfer: Bool = false) -> Bool {
        guard !urls.isEmpty, canReceiveLocalFile, let page else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        return receiveLocalPaneFiles(offer, on: page.id, fromStagedTransfer: fromStagedTransfer)
    }

    private static func uniqueLocalDestination(in directory: URL, preferredName: String) -> URL {
        let fm = FileManager.default
        let candidate = directory.appendingPathComponent(preferredName, isDirectory: false)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let ns = preferredName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        for index in 2...1_000 {
            let renamed = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let url = directory.appendingPathComponent(renamed, isDirectory: false)
            if !fm.fileExists(atPath: url.path) { return url }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)"), isDirectory: false)
    }

    var transferProviderID: String { "pcloud:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "pCloud" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderPCloudStatus()
    }

    func canExportSelectedItems() -> RemoteTransferDescriptor? {
        guard let page else { return nil }
        let items = listing.selectedSourceIndices.compactMap { page.items.indices.contains($0) ? page.items[$0] : nil }
            .filter { $0.fileID != nil }
        guard !items.isEmpty else { return nil }
        return RemoteTransferDescriptor(providerName: transferProviderName, itemCount: items.count, includesFolders: false)
    }

    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL] {
        guard let shown = page else { return [] }
        let items = listing.selectedSourceIndices.compactMap { shown.items.indices.contains($0) ? shown.items[$0] : nil }
            .filter { $0.fileID != nil }
        var staged: [URL] = []
        let current: @MainActor @Sendable () -> Bool = { [weak self] in self?.page?.id == shown.id }
        for item in items {
            progress("Staging “\(item.name)” from pCloud…")
            let data = try await session.readPreviewBytes(id: item.id, in: shown, confirming: current)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        fileCount > 0 && !includesFolders && canReceiveLocalFile
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard uploadStagedExternalFiles(urls, fromStagedTransfer: true) else { return false }
        let activeTask = folderAction?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        guard let page, source.items.allSatisfy({ $0.page == page.id }), receiver.canReceiveExternalStagedFile else { return false }
        return source.items.allSatisfy { item in
            page.items.first(where: { $0.id == item.providerItem })?.fileID != nil
        }
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: OneDriveTabController) -> Bool {
        guard allowsDraggedCopy(source, to: receiver), let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let entries = source.items.compactMap { item in shown.items.first(where: { $0.id == item.providerItem }) }
        guard !entries.isEmpty else { return false }
        beginFolderAction(in: shown, window: window) { [weak self, weak receiver] current in
            guard let self, let receiver else { return nil }
            let jobID = UUID()
            var staged: [URL] = []
            for entry in entries {
                guard current() else { break }
                let url = try await self.requestAction("Staging “\(entry.name)” for OneDrive…", in: shown) { [session] in
                    let data = try await session.readPreviewBytes(id: entry.id, in: shown, confirming: current)
                    return try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: entry.name) { handle in
                        try handle.write(contentsOf: data)
                    }
                }
                staged.append(url)
            }
            guard !staged.isEmpty, current() else {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            if !receiver.uploadStagedExternalFiles(staged, fromStagedTransfer: true) {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            return "Uploading \(staged.count) file(s) from pCloud to OneDrive…"
        }
        return true
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        guard let page, source.items.allSatisfy({ $0.page == page.id }), receiver.canReceiveExternalStagedFile else { return false }
        return source.items.allSatisfy { item in
            page.items.first(where: { $0.id == item.providerItem })?.fileID != nil
        }
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: DropboxTabController) -> Bool {
        guard allowsDraggedCopy(source, to: receiver), let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let entries = source.items.compactMap { item in shown.items.first(where: { $0.id == item.providerItem }) }
        guard !entries.isEmpty else { return false }
        beginFolderAction(in: shown, window: window) { [weak self, weak receiver] current in
            guard let self, let receiver else { return nil }
            let jobID = UUID()
            var staged: [URL] = []
            for entry in entries {
                guard current() else { break }
                let url = try await self.requestAction("Staging “\(entry.name)” for Dropbox…", in: shown) { [session] in
                    let data = try await session.readPreviewBytes(id: entry.id, in: shown, confirming: current)
                    return try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: entry.name) { handle in
                        try handle.write(contentsOf: data)
                    }
                }
                staged.append(url)
            }
            guard !staged.isEmpty, current() else {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            if !receiver.uploadStagedExternalFiles(staged, fromStagedTransfer: true) {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            return "Uploading \(staged.count) file(s) from pCloud to Dropbox…"
        }
        return true
    }

    func allowsDraggedCopy(_ source: CloudLocalFileDrag.Selection, to receiver: PCloudAPITabController) -> Bool {
        guard let page, source.items.allSatisfy({ $0.page == page.id }), receiver.canReceiveLocalFile else { return false }
        return source.items.allSatisfy { item in
            page.items.first(where: { $0.id == item.providerItem })?.fileID != nil
        }
    }

    func copyDraggedItem(_ source: CloudLocalFileDrag.Selection, to receiver: PCloudAPITabController) -> Bool {
        guard allowsDraggedCopy(source, to: receiver), let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let entries = source.items.compactMap { item in shown.items.first(where: { $0.id == item.providerItem }) }
        guard !entries.isEmpty else { return false }
        beginFolderAction(in: shown, window: window) { [weak self, weak receiver] current in
            guard let self, let receiver else { return nil }
            let jobID = UUID()
            var staged: [URL] = []
            for entry in entries {
                guard current() else { break }
                let url = try await self.requestAction("Staging “\(entry.name)” for pCloud…", in: shown) { [session] in
                    let data = try await session.readPreviewBytes(id: entry.id, in: shown, confirming: current)
                    return try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: entry.name) { handle in
                        try handle.write(contentsOf: data)
                    }
                }
                staged.append(url)
            }
            guard !staged.isEmpty, current() else {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            if !receiver.uploadStagedExternalFiles(staged, fromStagedTransfer: true) {
                await ManagedCloudCache.shared.cleanupTransfer(jobID: jobID)
                return nil
            }
            return "Uploading \(staged.count) file(s) to pCloud…"
        }
        return true
    }

    @objc func moveSelectedFileToTrash() {
        let items = selectedTrashableItems
        guard !items.isEmpty, let shown = page, let trashHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        if items.count > 1 {
            beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
                guard let self, let window else { return nil }
                if browser.settings.confirmCloudTrash {
                    let alert = NSAlert()
                    alert.messageText = "Move \(items.count) files to pCloud Trash?"
                    alert.informativeText = "You can restore these files in pCloud before its Trash retention period ends."
                    let move = alert.addButton(withTitle: "Move to Trash")
                    move.hasDestructiveAction = true
                    move.keyEquivalent = "\r"
                    let cancel = alert.addButton(withTitle: "Cancel")
                    cancel.keyEquivalent = "\u{1b}"
                    guard await pCloudResponse(alert, in: window) == .alertFirstButtonReturn else { return nil }
                }
                guard current() else { return nil }
                var moved = 0, failed = 0
                let mayMove: @MainActor @Sendable () -> Bool = {
                    current() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
                }
                for item in items {
                    guard current() else { break }
                    do {
                        let offer = try await requestAction("Moving “\(item.name)” to pCloud Trash (\(moved + 1) of \(items.count))…", in: shown) { [session] in
                            try await session.prepareFileTrash(item.id, in: shown, history: trashHistory, confirming: mayMove)
                        }
                        let outcome = try await requestAction("Moving “\(item.name)” to pCloud Trash…", in: shown, settling: true) { [session] in
                            try await session.moveFileToTrash(offer, in: shown, history: trashHistory, confirming: mayMove)
                        }
                        if case .moved = outcome { moved += 1 } else { failed += 1 }
                    } catch { failed += 1 }
                }
                if moved > 0 { _ = await refreshAfterVerifiedWrite(in: shown, whileCurrent: mayMove) }
                return failed == 0
                    ? "Moved \(moved) files to pCloud Trash."
                    : "Moved \(moved) of \(moved + failed) files to pCloud Trash."
            }
            return
        }
        guard let index = listing.selectedSourceIndex else { return }
        let item = shown.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.listing.selectedSourceIndex == index
        }
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let mayMove: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            let offer = try await requestAction("Checking the selected pCloud file…", in: shown) { [session] in
                try await session.prepareFileTrash(item.id, in: shown, history: trashHistory, confirming: mayMove)
            }
            guard mayMove() else { return nil }
            if browser.settings.confirmCloudTrash {
                let alert = NSAlert()
                alert.messageText = "Move “\(offer.name)” to pCloud Trash?"
                alert.informativeText = "You can restore the file in pCloud before its Trash retention period ends."
                let move = alert.addButton(withTitle: "Move to Trash")
                move.hasDestructiveAction = true
                move.keyEquivalent = "\r"
                let cancel = alert.addButton(withTitle: "Cancel")
                cancel.keyEquivalent = "\u{1b}"
                guard await pCloudResponse(alert, in: window) == .alertFirstButtonReturn else { return nil }
                if remainsSelected(), window.isVisible, NSApp.keyWindow === alert.window, window.attachedSheet == nil {
                    window.makeKeyAndOrderFront(nil)
                }
            }
            guard mayMove() else { return nil }
            let outcome = try await requestAction("Moving the file to pCloud Trash…", in: shown, settling: true) { [session] in
                try await session.moveFileToTrash(offer, in: shown, history: trashHistory, confirming: mayMove)
            }
            switch outcome {
            case .moved(let review):
                if review != nil { activityAvailable = true }
                let refreshed = await refreshAfterVerifiedWrite(in: shown, whileCurrent: mayMove)
                return "Moved “\(offer.name)” to pCloud Trash."
                    + (review == nil ? "" : " A local record remains in pCloud Activity.")
                    + (refreshed ? "" : " Refresh to update this listing.")
            case .declined(let review):
                if review != nil { activityAvailable = true }
                return review == nil ? "pCloud declined to move the file."
                    : "pCloud declined to move the file. A local record remains in pCloud Activity."
            case .notSubmitted(let review):
                if review != nil { activityAvailable = true }
                return review == nil ? "Stopped before moving the file."
                    : "Stopped before moving the file. A local record remains in pCloud Activity."
            case .needsReview:
                activityAvailable = true
                return "The move to Trash is unconfirmed. Check pCloud Activity before trying again."
            }
        }
    }

    @objc func reviewTrash() {
        guard canReviewTrash, let shown = page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window, current() else { return nil }
            let report = try await requestAction("Reading pCloud Trash…", in: shown) { [session] in
                try await session.trash(in: shown, confirming: current)
            }
            guard current() else { return nil }
            guard !report.items.isEmpty else {
                return report.withheldItems == 0 ? "pCloud reported no items at the top of Trash."
                    : "No private items in this pCloud Trash listing."
            }
            let rows = report.items.map { item in
                let detail = item.isFolder ? "Folder" : item.byteCount.flatMap(Int64.init(exactly:)).map { FileSizeText.string($0) } ?? "File"
                return NativeChoiceSheet<String>.Row(title: item.name, detail: detail, value: item.id)
            }
            let note = "Check where pCloud would restore the item."
                + (report.withheldItems > 0 ? " Shared items are hidden." : "")
            let chooser = NativeChoiceSheet(title: "pCloud Trash", heading: "Top Level", confirm: "Check Restore Location",
                rows: rows, note: note, filterPrompt: "Filter Trash by name")
            guard let id = await chooser.choose(in: window, allowingControlledVerification: browser.isControlledVerification)
            else { return nil }
            if chooser.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard current() else { return nil }
            let destination = try await requestAction("Checking the proposed restore location…", in: shown) { [session] in
                try await session.checkTrashDestination(id, from: report, in: shown, confirming: current)
            }
            guard current() else { return nil }
            let folder = destination.folderName == "/" ? "pCloud" : destination.folderName
            let reply = NSAlert()
            reply.messageText = "Proposed Restore Location"
            reply.informativeText = "“\(destination.name)” in “\(folder)”"
                + (destination.isOriginalFolder == false ? "\n\npCloud proposes a different folder from the original." : "")
            reply.addButton(withTitle: "Done")
            _ = await withTaskCancellationHandler {
                await reply.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if window.attachedSheet === reply.window { window.endSheet(reply.window, returnCode: .cancel) }
                }
            }
            return nil
        }
    }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing, browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, let page, let entry = selectedLocalDownload else { return nil }
                return .init(page: page.id, providerItem: entry.id, name: entry.name)
            }, selectedItems: { [weak self] in
                guard let self, let page else { return [] }
                return listing.selectedSourceIndices.compactMap { index -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(index) else { return nil }
                    let entry = page.items[index]
                    guard entry.fileID != nil, let size = entry.byteCount, size <= PCloudRESTSession.maximumSingleDownloadBytes else { return nil }
                    return .init(page: page.id, providerItem: entry.id, name: entry.name)
                }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && folderAction == nil
            }, hasConnectedDestination: { [weak self] in
                guard let self, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
                return canCopyToPCloudPane
                    || canCopyToNextcloudPane
                    || !OneDriveTabController.copyDestinations(from: browser, in: window).isEmpty
                    || !DropboxTabController.copyDestinations(from: browser, in: window).isEmpty
            }, submit: { [weak self] item, observed, publish in
                guard let self, let page, page.id == item.page,
                      let entry = page.items.first(where: { $0.id == item.providerItem }) else { return false }
                return receiveSelectedFile(entry, observing: observed, completed: "Copied to the local pane.", using: publish)
            }, submitBatch: { [weak self] items, paneDestination, _ in
                guard let self, let shown = page, items.allSatisfy({ $0.page == shown.id }), !items.isEmpty else { return false }
                let entries = items.compactMap { item in shown.items.first(where: { $0.id == item.providerItem }) }
                guard entries.count == items.count,
                      let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
                beginFolderAction(in: shown, window: window) { [weak self] current in
                    guard let self else { return nil }
                    var copied = 0
                    for entry in entries {
                        guard current() else { break }
                        let body = try await self.requestAction("Copying “\(entry.name)” (\(copied + 1) of \(entries.count))…", in: shown) { [session] in
                            try await session.readPreviewBytes(id: entry.id, in: shown, confirming: current)
                        }
                        let dest = Self.uniqueLocalDestination(in: paneDestination.directory, preferredName: entry.name)
                        try body.write(to: dest, options: .atomic)
                        copied += 1
                    }
                    browser.operationCoordinator.reloadLocalDirectory(paneDestination.directory)
                    return "Copied \(copied) of \(entries.count) files from pCloud to the local pane."
                }
                return true
            })
    }

    @objc func downloadSelection() {
        guard let entry = selectedLocalDownload, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let initialRoots = browser.chosenCloudRoots
        receiveSelectedFile(entry, completed: "Downloaded a verified copy from pCloud.") { [weak self, weak browser, weak window] current, prepare in
            guard self != nil, let browser, let window else { return nil }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = browser.isControlledVerification ? self?.downloadDestinationForVerification : nil
            #else
            chooseForVerification = nil
            #endif
            return try await CloudDownloadPresentation.chooseAndPublish(named: entry.name, provider: "pCloud", from: browser,
                in: window, initialCloudRoots: initialRoots, current: current, chooseForVerification: chooseForVerification) {
                    destination, operations, roots, access in try await prepare(destination, operations, roots, access, current)
            }
        }
    }

    @objc func copyToLocalPane() {
        guard canCopyToLocalPane else { return }
        if canDownloadFolder {
            downloadSelectedFolder(toPane: true)
            return
        }
        guard let entry = selectedLocalDownload, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = CloudDownloadPresentation.paneDestinations(from: browser)
        let initialRoots = browser.chosenCloudRoots
        receiveSelectedFile(entry, completed: "Copied to the local pane.") { [weak browser, weak window] current, prepare in
            guard let browser, let window else { return nil }
            return try await CloudDownloadPresentation.copyToPane(named: entry.name, from: browser, in: window,
                destinations: destinations, initialCloudRoots: initialRoots, current: current, preparingForVisit: prepare)
        }
    }

    @objc func downloadFolderSelection() { downloadSelectedFolder(toPane: false) }

    private func downloadSelectedFolder(toPane: Bool) {
        guard let selected = selectedLocalFolder, let browser = currentBrowser, let window = browser.viewIfLoaded?.window
        else { return }
        let shown = selected.page
        let panes = toPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let initialRoots = browser.chosenCloudRoots
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.listing.selectedSourceIndex == selected.index
        }
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            let admit: CloudLocalFileDrag.Current = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            let folder = try await requestAction("Checking the pCloud folder…", in: shown) { [session] in
                try await session.inspectFolderDownload(selected.item.id, in: shown, confirming: admit)
            }
            guard admit() else { return nil }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = browser.isControlledVerification ? downloadDestinationForVerification : nil
            #else
            chooseForVerification = nil
            #endif
            let outcome = try await CloudDownloadPresentation.chooseAndPublishFolder(named: folder.name, provider: "pCloud",
                files: folder.fileCount, folders: folder.folderCount, bytes: folder.logicalBytes, from: browser,
                in: window, initialCloudRoots: initialRoots, current: admit, copyingTo: panes,
                chooseForVerification: chooseForVerification) { [self] destination, operations, roots, access, expected, ready in
                    try await requestDownloadPlan("Downloading the checked pCloud folder…", in: shown, confirming: ready,
                        discarding: { await operations.discardUnusedReceivedDirectory($0) }) { [self] in
                            if folder.fileCount > 0 { transferProgress = .init(completed: 0, total: folder.fileCount) }
                            browser.renderPCloudStatus()
                            return try await session.prepareFolderDownload(folder, in: shown, to: destination, using: operations,
                                chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self] count in
                                    guard let self, ready() else { return }
                                    transferProgress = .init(completed: count, total: folder.fileCount)
                                    if count == folder.fileCount { runningMessage = "Verifying the pCloud folder…" }
                                    currentBrowser?.renderPCloudStatus()
                                }, confirming: ready)
                        }
                }
            let completed = toPane ? "Copied the folder to the local pane." : "Downloaded a verified folder from pCloud."
            return outcome.map { CloudDownloadPresentation.status(for: $0, completed: completed) }
        }
    }

    @discardableResult private func receiveSelectedFile(_ entry: PCloudRESTListedItem,
        observing observed: FileOperationSelection? = nil, completed: String,
        using publish: @escaping CloudLocalFileDrag.Publish) -> Bool {
        guard canDownloadSelection, let shown = page, selectedLocalDownload?.id == entry.id,
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.selectedLocalDownload?.id == entry.id }
        let staging = downloadStagingDirectory
        beginFolderAction(in: shown, window: window, allowingPeerFocus: observed != nil) { [weak self, weak browser] current in
            guard let self, let browser else { return nil }
            let admit: CloudLocalFileDrag.Current = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            let outcome = try await publish(admit) { destination, operations, roots, access, ready in
                try await requestDownloadPlan("Downloading from pCloud…", in: shown, confirming: ready,
                    discarding: { await operations.discardUnusedReceivedFile($0) }) { [self] in
                    try await session.prepareFileDownload(id: entry.id, in: shown, to: destination, using: operations,
                        chosenCloudRoots: roots, retaining: access, observing: observed, stagingIn: staging,
                        receivedBytes: transferByteProgress("Downloading from pCloud", whileCurrent: ready), confirming: ready)
                }
            }
            return outcome.map { CloudDownloadPresentation.status(for: $0, completed: completed) }
        }
        return true
    }

    private func transferByteProgress(_ caption: String, whileCurrent current: @escaping @MainActor @Sendable () -> Bool)
        -> @MainActor @Sendable (Int, Int) -> Void {
        { [weak self] completed, total in
            guard let self, current() else { return }
            transferProgress = .init(completed: completed, total: total)
            runningMessage = "\(caption) · \(FileSizeText.unsigned(UInt64(completed))) of \(FileSizeText.unsigned(UInt64(total)))"
            currentBrowser?.renderPCloudStatus()
        }
    }

    private func canDownloadRevision(_ revision: PCloudRESTFileRevision) -> Bool {
        revision.canDownload && (revision.byteCount <= UInt64(PCloudRESTSession.maximumDownloadBytes) || downloadStagingDirectory != nil)
    }

    @objc func showRevisionHistory() {
        guard canShowFileProperties, let shown = page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let index = listing.selectedSourceIndex else { return }
        let entry = shown.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.listing.selectedSourceIndex == index }
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            let history = try await requestAction("Reading pCloud version history…", in: shown) { [session] in
                try await session.revisionHistory(for: entry.id, in: shown)
            }
            guard current(), remainsSelected() else { return nil }
            guard !history.revisions.isEmpty else { return "pCloud reported no earlier versions for this file." }
            let isText = EditorOpeningSupport.key(forFilename: history.fileName).map(EditorOpeningSupport.extensions.contains) == true
            let textIDs = Set(history.revisions.filter { $0.byteCount <= UInt64(PCloudRESTSession.maximumEditorDraftBytes) }.map(\.id))
            let compareIDs = isText && history.canReadCurrentText ? textIDs : []
            typealias Sheet = NativeChoiceSheet<RevisionChoice>
            let rows = history.revisions.map { revision in
                Sheet.Row(title: Self.revisionDate(revision), detail: "\(revision.byteCount.formatted()) bytes",
                    value: .init(id: revision.id), confirmationTitle: compareIDs.contains(revision.id) ? "Compare to Current" : nil)
            }
            let open: Sheet.Button? = isText && !textIDs.isEmpty
                ? .init(title: "Open Read-Only Version", identifier: "pcloud-open-read-only-version",
                        admits: { textIDs.contains($0.id) }) { choice, _ in .init(id: choice.id, action: .openText) }
                : nil
            let downloadIDs = Set(history.revisions.filter(canDownloadRevision).map(\.id))
            let canDownload = browser.recoverableFileOperations != nil && !browser.isReadOnlyFileSession
            let download: Sheet.Button? = canDownload && !downloadIDs.isEmpty
                ? .init(title: "Download Version…", identifier: "pcloud-download-version",
                        admits: { downloadIDs.contains($0.id) }) { choice, _ in .init(id: choice.id, action: .download) }
                : nil
            let copyIDs = Set(history.revisions.filter { $0.byteCount <= UInt64(PCloudRESTFileUploadSelection.maximumBytes) }.map(\.id))
            var copyTargets: [VersionCopyTarget] = []
            if !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed && !copyIDs.isEmpty {
                if shown.canOfferFileUpload && uploadHistory != nil { copyTargets.append(.currentFolder) }
                copyTargets += copyDestinations(in: shown, from: browser, window: window, admitting: shown.canCopyVersion(to:)).map(VersionCopyTarget.pane)
            }
            let copy: Sheet.Button? = !copyTargets.isEmpty
                ? .init(title: "Copy Version in pCloud…", identifier: "pcloud-copy-version",
                        admits: { copyIDs.contains($0.id) }) { choice, _ in .init(id: choice.id, action: .copy) }
                : nil
            let primary = Sheet.Button(title: "Check Version") { choice, _ in
                .init(id: choice.id, action: compareIDs.contains(choice.id) ? .compare : .check)
            }
            let sheet = Sheet(title: "pCloud Version History", heading: history.fileName, rows: rows,
                primary: primary, alternate: open, additional: download,
                selectionAction: copy, size: .init(width: compareIDs.isEmpty ? 560 : 630, height: copy == nil ? 315 : 348))
            guard let picked = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification),
                  remainsSelected() else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            let mayRead: @MainActor @Sendable () -> Bool = { current() && remainsSelected() }
            guard mayRead(), let revision = history.revisions.first(where: { $0.id == picked.id }) else { return nil }
            switch picked.action {
            case .compare:
                let pair = try await requestAction("Checking the earlier and current pCloud versions…", in: shown) { [session] in
                    try await session.compareRevisionText(picked.id, from: history, in: shown, confirming: mayRead)
                }
                guard mayRead() else { return nil }
                let labels = EditorComparisonWindow.Labels(title: "pCloud Version Comparison", source: history.fileName,
                    left: "Earlier Version · " + Self.revisionDate(revision), right: "Current on pCloud",
                    detail: "Read-only snapshots. Open Version History again to check for changes.", refresh: nil)
                _ = versions.showComparison(pair, file: history.fileName, labels: labels, in: window, from: browser)
                return nil
            case .openText:
                let text = try await requestAction("Verifying the selected pCloud text version…", in: shown) { [session] in
                    try await session.readRevisionText(picked.id, from: history, in: shown, confirming: mayRead)
                }
                guard mayRead() else { return nil }
                showRevisionText(text, named: history.fileName, revision: revision, from: browser)
                return nil
            case .download:
                return try await downloadRevision(revision, from: history, in: shown, browser: browser, window: window, confirming: mayRead)
            case .copy:
                return try await copyRevision(revision, from: history, in: shown, targets: copyTargets,
                    browser: browser, window: window, confirming: mayRead)
            case .check:
                let checked = try await requestAction("Checking the selected pCloud version…", in: shown) { [session] in
                    try await session.checkRevision(picked.id, from: history, in: shown)
                }
                guard mayRead() else { return nil }
                return "\(Self.revisionDate(checked.revision)) · \(checked.revision.byteCount.formatted()) bytes"
            }
        }
    }

    private func copyRevision(_ revision: PCloudRESTFileRevision, from history: PCloudRESTRevisionHistory,
        in shown: PCloudRESTFolderPage, targets: [VersionCopyTarget], browser: BrowserViewController, window: NSWindow,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canSubmit: @MainActor @Sendable () -> Bool = {
            current() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
        }
        guard let first = targets.first, canSubmit(), revision.byteCount <= UInt64(PCloudRESTFileUploadSelection.maximumBytes)
        else { return nil }
        let title = "Copy Version in pCloud"
        let target: VersionCopyTarget
        if targets.count == 1 {
            target = first
        } else {
            typealias Sheet = NativeChoiceSheet<VersionCopyTarget>
            let rows = targets.map { target in
                switch target {
                case .currentFolder: Sheet.Row(title: "Current folder · \(shown.location.name)", detail: "", value: target)
                case .pane(let destination): Sheet.Row(title: destination.title, detail: "", value: target)
                }
            }
            let sheet = Sheet(title: title, heading: "Destination folder", confirm: "Choose Folder", rows: rows)
            guard let chosen = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification) else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            target = chosen
        }
        guard canSubmit() else { return nil }
        let destination: CopyDestination? = if case .pane(let value) = target { value } else { nil }
        func currentReceiver() -> PCloudAPITabController? {
            guard let destination, let receiver = destination.currentBrowser(from: browser, in: window)?.currentPCloudAPITab,
                  receiver.canReceivePaneCopy, receiver.page?.id == destination.page.id else { return nil }
            return receiver
        }
        guard destination == nil || currentReceiver() != nil else { throw PCloudRESTFailure.changed }
        let originalName = history.fileName
        func validName(_ name: String) -> Bool {
            destination == nil ? PCloudRESTSession.acceptsFileCopyName(name, differingFrom: originalName)
                : PCloudRESTSession.acceptsFileUploadName(name)
        }
        let suggested = CloudDownloadPresentation.earlierVersionName(for: originalName)
        let initial = [suggested, "Earlier Version"].first(where: validName) ?? ""
        let message: String
        if let destination {
            message = "Save this earlier version in \(destination.title). The receiving folder sets access to the copy."
        } else {
            message = "Save this earlier version as a separate file in “\(shown.location.name)”. The current file stays in place."
        }
        let form = NativeTextInputSheet(title: title, confirmTitle: "Copy Version", message: message,
            initial: initial, fieldLabel: "File name and extension") { validName($0) ? nil : "Enter an unused pCloud file name." }
        guard let name = await form.choose(in: window) else { return nil }
        if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        guard canSubmit() else { return nil }
        if let destination {
            guard let receiver = currentReceiver() else { throw PCloudRESTFailure.changed }
            return try await requestAction("Copying and verifying the earlier pCloud version…", in: shown, settling: true) { [session] in
                try await receiver.receivePaneCopy(into: destination.page, whileSourceIsCurrent: canSubmit) { receiving, current in
                    try await receiving.preparePaneRevisionCopy(revision.id, from: history, source: session, in: shown,
                        named: name, to: destination.page, confirming: current)
                }
            }
        }
        guard shown.canOfferFileUpload, let uploadHistory else { throw PCloudRESTFailure.changed }
        let outcome = try await requestAction("Copying and verifying the earlier pCloud version…", in: shown, settling: true) { [session] in
            let offer = try await session.prepareRevisionCopy(revision.id, from: history, named: name, in: shown)
            return try await session.uploadFile(offer, in: shown, excluding: [], history: uploadHistory, confirming: canSubmit)
        }
        return await finishFileUpload(outcome, in: shown, verb: "Copied", reveal: true, whileCurrent: current)
    }

    private func downloadRevision(_ revision: PCloudRESTFileRevision, from history: PCloudRESTRevisionHistory,
        in shown: PCloudRESTFolderPage, browser: BrowserViewController, window: NSWindow,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard canDownloadRevision(revision), !browser.isReadOnlyFileSession else { return nil }
        let mayDownload: @MainActor @Sendable () -> Bool = {
            current() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
        }
        let staging = downloadStagingDirectory
        let choose: (() -> URL?)?
        #if DEBUG
        choose = browser.isControlledVerification ? downloadDestinationForVerification : nil
        #else
        choose = nil
        #endif
        let result = try await CloudDownloadPresentation.chooseAndPublish(named: CloudDownloadPresentation.earlierVersionName(for: history.fileName),
            provider: "pCloud", from: browser, in: window, initialCloudRoots: browser.chosenCloudRoots,
            current: mayDownload, chooseForVerification: choose) { destination, operations, roots, access in
                try await requestDownloadPlan("Downloading the checked pCloud version…", in: shown, confirming: mayDownload,
                    discarding: { await operations.discardUnusedReceivedFile($0) }) { [self] in
                    try await session.prepareRevisionDownload(revision.id, from: history, in: shown, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                        receivedBytes: transferByteProgress("Downloading the pCloud version", whileCurrent: mayDownload),
                        confirming: mayDownload)
                }
            }
        return result.map { CloudDownloadPresentation.status(for: $0, completed: "Downloaded a checked earlier version from pCloud.") }
    }

    private func showRevisionText(_ text: TextDocumentValue, named name: String, revision: PCloudRESTFileRevision,
                                  from browser: BrowserViewController) {
        let snapshot = NativeTextSnapshotController(contents: text, filename: name, title: name + " — Earlier Version",
            location: .remoteSnapshot(server: "pCloud", path: name, captured: .now),
            status: "Read-only snapshot · pCloud · " + Self.revisionDate(revision), settings: browser.settings)
        revisionSnapshots[snapshot.id] = snapshot
        snapshot.didClose = { [weak self] id in _ = self?.revisionSnapshots.removeValue(forKey: id) }
        snapshot.show(visible: !browser.isControlledVerification)
    }

    private static func revisionDate(_ revision: PCloudRESTFileRevision) -> String {
        dateReader.date(from: revision.created)?.formatted(date: .abbreviated, time: .standard) ?? revision.created
    }

    @objc func showFileProperties() {
        guard canShowFileProperties, let shown = page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window,
              let index = listing.selectedSourceIndex else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.listing.selectedSourceIndex == index }
        let entry = shown.items[index]
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let checked = try await requestAction("Checking the selected pCloud file…", in: shown) { [session] in
                try await session.checkFile(entry.id, in: shown)
            }
            guard current(), remainsSelected() else { return nil }
            let alert = NSAlert()
            alert.messageText = checked.name
            let bytes = checked.byteCount.map { "Size \($0.formatted()) bytes" }
            let modified = Self.dateReader.date(from: checked.modified).map { "Modified \($0.formatted(date: .abbreviated, time: .shortened))" }
            alert.informativeText = ["pCloud file", bytes, modified].compactMap { $0 }.joined(separator: "\n")
            alert.addButton(withTitle: "Done")
            _ = await pCloudResponse(alert, in: window)
            return nil
        }
    }

    @objc func createFolder() {
        guard canCreateFolder, let shown = page, let history, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let form = NativeTextInputSheet(title: "New pCloud Folder", confirmTitle: "Create Folder",
                message: "Enter a name for the folder in \(shown.location.name).", initial: "", fieldLabel: "Folder name",
                validate: { PCloudRESTSession.validNewFolderName($0) ? nil : "Enter a valid folder name." })
            guard let name = await form.choose(in: window) else { return nil }
            if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard current() else { return nil }
            let outcome = try await requestAction("Creating and verifying the pCloud folder…", in: shown, settling: true) { [session, history] in
                let offer = try await session.prepareFolderCreation(named: name, in: shown)
                guard current() else { throw PCloudRESTFolderCreateFailure.changed }
                return try await session.createFolder(offer, in: shown, history: history, confirming: current)
            }
            return await finishFolderCreation(outcome, in: shown, whileCurrent: current)
        }
    }

    private func finishFolderCreation(_ outcome: PCloudRESTFolderCreateOutcome, in shown: PCloudRESTFolderPage,
                                      whileCurrent current: @MainActor () -> Bool) async -> String {
        switch outcome {
        case .verified(let item, let review):
            if review != nil { activityAvailable = true }
            await refreshAfterVerifiedWrite(in: shown, whileCurrent: current)
            return "Created “\(item.name)” in pCloud."
        case .nameInUse(let review):
            if review != nil { activityAvailable = true }
            return "The folder name is already in use."
        case .notSubmitted(let review):
            if review != nil { activityAvailable = true }
            return review == nil ? "Folder creation stopped before submission."
                : "Folder creation stopped before submission. Its local record is in pCloud Activity."
        case .needsReview:
            activityAvailable = true
            return "The folder creation is unconfirmed. Review pCloud Activity before trying again."
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    @objc func renameFolder() {
        guard canRenameFolder, let shown = page, let renameHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let index = listing.selectedSourceIndex else { return }
        let item = shown.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.listing.selectedSourceIndex == index
        }
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let mayRename: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            guard mayRename() else { return nil }
            let original = item.name
            let name: String?
            if !browser.isControlledVerification, table.selectedRow >= 0 {
                let proposed = await inlineRename.prompt(in: table, row: table.selectedRow, currentName: original, isFolder: true)
                name = (proposed.map { PCloudRESTSession.acceptsFolderRenameName($0, differingFrom: original) } == true) ? proposed : nil
            } else {
                let form = NativeTextInputSheet(title: "Rename Empty Folder", confirmTitle: "Rename Folder",
                    message: "Choose a new name for “\(original)” in pCloud.", initial: original, fieldLabel: "Folder name") {
                        PCloudRESTSession.acceptsFolderRenameName($0, differingFrom: original) ? nil : "Enter a different, valid folder name."
                    }
                let chosen = await form.choose(in: window)
                if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                name = chosen
            }
            guard let name else { return nil }
            guard mayRename() else { return nil }
            let outcome = try await requestAction("Renaming and verifying the pCloud folder…", in: shown, settling: true) { [session] in
                let offer = try await session.prepareEmptyFolderRename(item.id, named: name, in: shown, confirming: mayRename)
                return try await session.renameEmptyFolder(offer, in: shown, history: renameHistory, confirming: mayRename)
            }
            switch outcome {
            case .renamed(let folder, let review):
                if review != nil { activityAvailable = true }
                await refreshAfterVerifiedWrite(in: shown, revealing: folder, whileCurrent: mayRename)
                return "Renamed “\(folder.name)” in pCloud."
            case .nameInUse(let review):
                if review != nil { activityAvailable = true }
                return "The folder name is already in use."
            case .notSubmitted(let review):
                if review != nil { activityAvailable = true }
                return review == nil ? "The rename stopped before submission."
                    : "The rename stopped before submission. A local record remains in pCloud Activity."
            case .needsReview:
                activityAvailable = true
                return "The rename is unconfirmed. Review pCloud Activity before trying again."
            }
        }
    }

    var canReceiveLocalFile: Bool {
        request == nil && folderAction == nil && page?.canUploadLocalFiles == true && uploadHistory != nil
            && currentBrowser?.isReadOnlyFileSession == false && !ApplicationFileActivity.gate.isClosed
    }

    func canReceiveLocalPaneFiles(_ count: Int) -> Bool {
        (1...CloudUploadGroupReport.maximumFiles).contains(count) && canReceiveLocalFile
    }

    var canUploadFile: Bool {
        guard canReceiveLocalFile, let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, !(window.firstResponder is NSTextView) else { return false }
        return canPresent(in: window)
    }

    private var canReceiveLocalFolder: Bool { canReceiveLocalFile && page?.canUploadLocalFolder == true && history != nil }
    var canUploadLocalFolder: Bool { canReceiveLocalFolder && canUploadFile }

    var canPasteLocalFile: Bool { canUploadFile && currentBrowser?.canPasteLocalCopies == true }

    var canDuplicateFile: Bool {
        guard canUploadFile, let page, let index = listing.selectedSourceIndex, page.items.indices.contains(index)
        else { return false }
        return page.canDuplicateFile(page.items[index].id)
    }

    @objc func duplicateFile() {
        guard canDuplicateFile, let shown = page, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, let index = listing.selectedSourceIndex else { return }
        let entry = shown.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in self?.listing.selectedSourceIndex == index }
        let original = entry.name as NSString
        let suffix = original.pathExtension
        let suggestion = original.deletingPathExtension + " Copy" + (suffix.isEmpty ? "" : "." + suffix)
        let proposed = PCloudRESTSession.acceptsFileCopyName(suggestion, differingFrom: entry.name) ? suggestion : "pCloud Copy"
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            let form = NativeTextInputSheet(title: "Duplicate in pCloud", confirmTitle: "Create Copy",
                message: "Choose an unused name for the copy in \(shown.location.name). Traverse will check the copied data.",
                initial: proposed, fieldLabel: "Name in pCloud") {
                    PCloudRESTSession.acceptsFileCopyName($0, differingFrom: entry.name) ? nil : "Enter a different filename."
                }
            guard let name = await form.choose(in: window) else { return nil }
            if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            let admitted: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
            }
            guard admitted() else { return nil }
            let outcome = try await requestAction("Copying and verifying in pCloud…", in: shown, settling: true) { [session] in
                let offer = try await session.prepareDuplicateFile(entry.id, named: name, in: shown)
                return try await session.uploadFile(offer, in: shown, excluding: [], history: history, confirming: admitted)
            }
            return await finishFileUpload(outcome, in: shown, verb: "Copied", reveal: true, whileCurrent: current)
        }
    }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let page, let browser = currentBrowser else { return }
        guard let offer = browser.captureLocalCopyOffer(upTo: CloudUploadGroupReport.maximumFiles,
                                                        allowingSingleFolder: canReceiveLocalFolder) else {
            notice = canReceiveLocalFolder ? "Copy one local folder or up to eight files to upload here."
                : "Copy up to eight local files to upload here."
            browser.renderPCloudStatus()
            return
        }
        if !receiveLocalPaneFiles(offer, on: page.id), offer.urls.first?.hasDirectoryPath == true {
            notice = "Folder uploads aren’t available here."
            browser.renderPCloudStatus()
        }
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, on pageID: UUID, fromStagedTransfer: Bool = false) -> Bool {
        guard page?.id == pageID, canReceiveLocalPaneFiles(offer.urls.count), offer.isCurrent else { return false }
        if offer.urls.count == 1, offer.urls.first?.hasDirectoryPath == true { return requestFolderUpload(offer) }
        return requestFileUpload(offer, fromStagedTransfer: fromStagedTransfer)
    }

    @objc func createTextFile() {
        guard canUploadFile, let shown = page, let uploadHistory, let window = currentBrowser?.viewIfLoaded?.window else { return }
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let form = NativeTextInputSheet(title: "New pCloud File", confirmTitle: "Create File",
                message: "Create an empty file in “\(shown.location.name)”. If the name is used by another file, pCloud can choose a different name.",
                initial: "Untitled.txt", fieldLabel: "File name and extension") {
                    PCloudRESTSession.acceptsFileUploadName($0) ? nil : "Enter a valid pCloud file name."
                }
            guard let name = await form.choose(in: window) else { return nil }
            if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak self] in
                current() && self?.currentBrowser?.isReadOnlyFileSession == false && !ApplicationFileActivity.gate.isClosed
            }
            guard canSubmit() else { return nil }
            let outcome = try await requestAction("Creating and verifying the pCloud file…", in: shown, settling: true) { [session] in
                let offer = try await session.prepareEmptyFile(named: name, in: shown)
                guard canSubmit() else { throw PCloudRESTFailure.changed }
                return try await session.uploadFile(offer, in: shown, excluding: [], history: uploadHistory, confirming: canSubmit)
            }
            return await finishFileUpload(outcome, in: shown, verb: "Created", reveal: true, whileCurrent: current)
        }
    }

    @objc func uploadFile() { _ = requestFileUpload() }

    @objc func uploadFolder() { _ = requestFolderUpload() }

    private func requestFolderUpload(_ offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard canUploadLocalFolder, let shown = page, let history, let uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let initialRoots = browser.chosenCloudRoots
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            try offer?.requireCurrent()
            let selected = if let offer { offer.urls.first } else { await chooseUploadFolder(in: window) }
            guard let selected else { return nil }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
                    && offer?.isCurrent != false
                    && !KnownCloudLocation.contains(selected, including: initialRoots + browser.chosenCloudRoots)
            }
            guard admit() else { throw PCloudRESTFileUploadFailure.invalidFolder }
            let lease = try await FolderAccessLease.acquireWithoutMaterializing(selected)
            guard admit() else { throw PCloudRESTFileUploadFailure.changed }
            let folder = try await PCloudRESTUploadFolder.observe(lease.url, excluding: initialRoots + browser.chosenCloudRoots,
                retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
            guard admit(), let name = await CloudUploadPresentation.reviewFolder(folder.name, names: folder.fileNames,
                bytes: folder.byteCount, title: "Upload Folder to pCloud", destination: "“\(shown.location.name)” in pCloud",
                in: browser, window: window, connectionKey: connectionPreferenceKey,
                acceptsName: PCloudRESTSession.validNewFolderName), admit() else { return nil }
            let roots = initialRoots + browser.chosenCloudRoots
            let report = try await requestAction("Creating the new pCloud folder…", in: shown, settling: true) { [self] in
                try await session.uploadLocalFolder(folder, named: name, in: shown, excluding: roots,
                    folderHistory: history, fileHistory: uploadHistory, reporting: { [weak self] completed, total in
                        guard let self, admit() else { return }
                        transferProgress = .init(completed: completed, total: total)
                        runningMessage = "Uploading \(completed + 1) of \(total) files to pCloud…"
                        currentBrowser?.renderPCloudStatus()
                    }, confirming: admit)
            }
            let creation = await finishFolderCreation(report.folder, in: shown, whileCurrent: current)
            guard case .verified(let created, let review) = report.folder, !folder.fileNames.isEmpty else { return creation }
            if review != nil { return creation + " Check pCloud Activity before uploading files." }
            guard let files = report.files else { return creation + " Check the folder and pCloud Activity for remaining files." }
            let feedback = CloudUploadPresentation.message(for: files, reviewName: "pCloud Activity")
            activityAvailable = activityAvailable || feedback.review
            return files.stop == nil ? "Uploaded “\(created.name)” to pCloud." : creation + " " + feedback.message
        }
        return true
    }

    private func chooseUploadFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let uploadFolderForVerification { return uploadFolderForVerification() }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
            message: "Choose an empty local folder or one with up to eight files of at most 4 MiB each.")
    }

    private func requestFileUpload(_ copyOffer: BrowserLocalCopyOffer? = nil, fromStagedTransfer: Bool = false) -> Bool {
        guard let shown = page, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        let allowed = fromStagedTransfer
            ? (canReceiveLocalFile && !browser.isBrowserSuspended && window.attachedSheet == nil)
            : canUploadFile
        guard allowed else { return false }
        let initialRoots = browser.chosenCloudRoots
        beginFolderAction(in: shown, window: window) { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil }
            try copyOffer?.requireCurrent()
            let chosen: [URL]?
            if let copyOffer {
                chosen = copyOffer.urls
            } else {
                #if DEBUG
                if browser.isControlledVerification, let uploadSourceForVerification { chosen = uploadSourceForVerification().map { [$0] } }
                else { chosen = await chooseUploadFiles(in: window) }
                #else
                chosen = await chooseUploadFiles(in: window)
                #endif
            }
            guard let chosen, !chosen.isEmpty, current() else { return nil }
            guard chosen.count <= CloudUploadGroupReport.maximumFiles else { return "Choose up to eight local files to upload here." }
            let canSubmit: @MainActor @Sendable () -> Bool = {
                current() && !browser.isReadOnlyFileSession && !ApplicationFileActivity.gate.isClosed
                    && copyOffer?.isCurrent != false
                    && chosen.allSatisfy { !KnownCloudLocation.contains($0, including: initialRoots + browser.chosenCloudRoots) }
            }

            let sources = try await CloudUploadPresentation.observe(chosen, from: copyOffer, in: browser,
                excluding: initialRoots, whileCurrent: canSubmit) { file, roots, access, observed, row in
                    try await PCloudRESTFileUploadSelection.observe(file, excluding: roots, retaining: access,
                        matching: observed, listedRow: row, allowingLargerSingleFile: chosen.count == 1)
                }
            guard let source = sources.first, canSubmit() else { return nil }
            if sources.count > 1 {
                guard await CloudUploadPresentation.review(sources.map(\.name), bytes: sources.map(\.byteCount),
                    destination: shown.location.name, in: browser, window: window, kind: .pCloud,
                    connectionKey: connectionPreferenceKey), canSubmit() else { return nil }
                let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
                let report = try await requestAction("Uploading and verifying pCloud files…", in: shown, settling: true) { [self] in
                    try await session.uploadFiles(sources, in: shown, excluding: roots, history: history,
                        reporting: { [weak self] completed, total in
                            guard let self, canSubmit() else { return }
                            transferProgress = .init(completed: completed, total: total)
                            currentBrowser?.renderPCloudStatus()
                        }, confirming: canSubmit)
                }
                let feedback = CloudUploadPresentation.message(for: report, reviewName: "pCloud Activity")
                activityAvailable = activityAvailable || feedback.review
                if report.verified > 0 { await refreshAfterVerifiedWrite(in: shown, whileCurrent: current) }
                return feedback.message
            }
            let suggested = PCloudRESTSession.acceptsFileUploadName(source.name) ? source.name : "Uploaded File"
            let hasConflict = shown.items.contains { $0.name.caseInsensitiveCompare(suggested) == .orderedSame }
            guard let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: suggested,
                title: "Upload File to pCloud",
                detail: "Upload a copy into \(shown.location.name). If that file name is in use, pCloud can choose a new name and keep both files.",
                fieldLabel: "Name in pCloud",
                confirmTitle: "Upload Copy",
                in: browser,
                window: window,
                connectionKey: connectionPreferenceKey,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid pCloud filename.",
                acceptsName: PCloudRESTSession.acceptsFileUploadName
            ) else { return nil }
            try copyOffer?.requireCurrent()
            guard canSubmit() else { return nil }
            let outcome = try await requestAction("Uploading and verifying the pCloud copy…", in: shown, settling: true) { [self] in
                let offer = try await session.prepareFileUpload(source, named: name, in: shown)
                guard canSubmit() else { throw PCloudRESTFileUploadFailure.changed }
                let report = transferByteProgress("Verifying the pCloud copy", whileCurrent: canSubmit)
                return try await session.uploadFile(offer, in: shown, excluding: Array(Set(initialRoots + browser.chosenCloudRoots)),
                    history: history, reportingReadback: report, confirming: canSubmit)
            }
            return await finishFileUpload(outcome, in: shown, verb: "Uploaded", reveal: false, whileCurrent: current)
        }
        return true
    }

    private func finishFileUpload(_ outcome: PCloudRESTFileUploadOutcome, in shown: PCloudRESTFolderPage, verb: String, reveal: Bool,
        whileCurrent current: @MainActor () -> Bool) async -> String {
        switch outcome {
        case .verified(let item, let review):
            if review != nil { activityAvailable = true }
            await refreshAfterVerifiedWrite(in: shown, revealing: reveal ? item : nil, whileCurrent: current)
            let result = "\(verb) “\(item.name)” in pCloud."
            return review == nil ? result : result + " A record remains in pCloud Activity."
        case .differentNameRequired(let review):
            if review != nil { activityAvailable = true }
            return "That name cannot be used here. Choose a different name."
        case .notSubmitted(let review):
            if review != nil { activityAvailable = true }
            return review == nil ? "The pCloud request stopped before submission."
                : "The request stopped before submission. Its local record is in pCloud Activity."
        case .needsReview:
            activityAvailable = true
            return "The pCloud request is unconfirmed. Check pCloud Activity before trying again."
        }
    }

    private func chooseUploadFiles(in window: NSWindow) async -> [URL]? {
        await ResidentFileChooser.chooseFiles(in: window, prompt: "Review Upload",
            message: "Choose one local file up to 16 MiB, or up to eight files of up to 4 MiB each.", allowsMultiple: true)
    }

    @discardableResult
    private func refreshAfterVerifiedWrite(in shown: PCloudRESTFolderPage, revealing file: PCloudRESTListedItem? = nil,
        whileCurrent current: @MainActor () -> Bool) async -> Bool {
        guard current() else { return false }
        let priorVisit = visit
        let updated = try? await requestAction("Refreshing pCloud…", in: shown, settling: true) { [session] in
            try await session.reopen(shown.location, from: shown)
        }
        if let updated {
            let canReveal = current() && visit == priorVisit
            lastPage = updated
            serviceVisit()
            if canReveal, let file, page?.id == updated.id, let index = updated.items.firstIndex(where: {
                $0.id == file.id && $0.name.utf8.elementsEqual(file.name.utf8) && $0.parentFolderID == file.parentFolderID
                    && $0.contentHash == file.contentHash && $0.byteCount == file.byteCount && $0.modified == file.modified
            }) {
                listing.selectSourceIndex(index)
                if listing.selectedSourceIndex == index { table.scrollRowToVisible(table.selectedRow) }
            }
        }
        return updated != nil && visit == priorVisit
    }

    private enum ActivityRecord: Sendable {
        case folder(PCloudRESTFolderCreateReview)
        case upload(PCloudRESTFileUploadReview)
        case rename(PCloudRESTFolderRenameReview)
        case trash(PCloudRESTFileTrashReview)

        var title: String {
            switch self {
            case .folder(let record): "New Folder · \(record.name)"
            case .upload(let record): record.title
            case .rename(let record): "Rename Folder · \(record.oldName) → \(record.newName)"
            case .trash(let record): "Move to Trash · \(record.name)"
            }
        }
    }

    private struct ActivityReport {
        let folders: [PCloudRESTFolderCreateReview]?
        let uploads: PCloudRESTFileUploadActivity?
        let renames: [PCloudRESTFolderRenameReview]?
        let trashed: [PCloudRESTFileTrashReview]?

        var isPartial: Bool { folders == nil || uploads == nil || renames == nil || trashed == nil }
        var isAtCapacity: Bool { uploads?.isAtCapacity == true }
        var hasRecords: Bool {
            folders?.isEmpty == false || uploads?.entries.isEmpty == false || renames?.isEmpty == false || trashed?.isEmpty == false
        }
        var records: [ActivityRecord] {
            (folders ?? []).map(ActivityRecord.folder) + (uploads?.entries ?? []).map(ActivityRecord.upload)
                + (renames ?? []).map(ActivityRecord.rename) + (trashed ?? []).map(ActivityRecord.trash)
        }
    }

    private func readActivity(in shown: PCloudRESTFolderPage, history: PCloudRESTFolderCreateHistory,
        uploadHistory: PCloudRESTFileUploadHistory, renameHistory: PCloudRESTFolderRenameHistory, trashHistory: PCloudRESTFileTrashHistory)
        async throws -> ActivityReport {
        let folders: [PCloudRESTFolderCreateReview]?
        do { folders = try await session.pendingFolderCreations(in: shown, history: history) }
        catch PCloudRESTFolderCreateFailure.activityUnavailable { folders = nil }
        let uploads: PCloudRESTFileUploadActivity?
        do { uploads = try await session.fileUploadActivity(in: shown, history: uploadHistory) }
        catch PCloudRESTFileUploadFailure.activityUnavailable { uploads = nil }
        let renames: [PCloudRESTFolderRenameReview]?
        do { renames = try await session.pendingFolderRenames(in: shown, history: renameHistory) }
        catch PCloudRESTFolderRenameFailure.activityUnavailable { renames = nil }
        let trashed: [PCloudRESTFileTrashReview]?
        do { trashed = try await session.pendingFileTrash(in: shown, history: trashHistory) }
        catch PCloudRESTFileTrashFailure.activityUnavailable { trashed = nil }
        try Task.checkCancellation()
        return .init(folders: folders, uploads: uploads, renames: renames, trashed: trashed)
    }

    func checkLocalActivity() {
        guard let origin = visit, let shown = page, let browser = currentBrowser, request == nil, folderAction == nil,
              let history, let uploadHistory, let renameHistory, let trashHistory, !ApplicationFileActivity.gate.isClosed else { return }
        let window = browser.viewIfLoaded?.window.map(ObjectIdentifier.init)
        let previous = activityRead?.task
        previous?.cancel()
        let id = UUID()
        let task = Task { [weak self, weak browser] in
            defer {
                if let self, activityRead?.id == id {
                    activityRead = nil
                    currentBrowser?.renderPCloudStatus()
                }
            }
            await previous?.value
            guard let self, let browser, !Task.isCancelled, visit == origin,
                  currentBrowser === browser, page?.id == shown.id, request == nil else { return }
            let report = try? await readActivity(in: shown, history: history, uploadHistory: uploadHistory, renameHistory: renameHistory,
                trashHistory: trashHistory)
            guard let report, !Task.isCancelled, activityRead?.id == id, visit == origin, currentBrowser === browser,
                  browser.viewIfLoaded?.window.map(ObjectIdentifier.init) == window, page?.id == shown.id,
                  request == nil, folderAction == nil, !ApplicationFileActivity.gate.isClosed else { return }
            activityAvailable = report.hasRecords || report.isAtCapacity
            activityUnavailable = report.isPartial
            if !report.isPartial, notice == Self.activityUnavailableMessage { notice = nil }
        }
        activityRead = (id, task)
    }

    @objc func reviewActivity() {
        guard let shown = page, let history, let uploadHistory, let renameHistory, let trashHistory,
              let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, canPresent(in: window), request == nil, folderAction == nil else { return }
        beginFolderAction(in: shown, window: window) { [weak self, weak window] current in
            guard let self, let window else { return nil }
            let report = try await requestAction("Reading pCloud Activity…", in: shown) {
                try await self.readActivity(in: shown, history: history, uploadHistory: uploadHistory, renameHistory: renameHistory,
                    trashHistory: trashHistory)
            }
            guard current() else { return nil }
            let records = report.records
            activityAvailable = report.hasRecords || report.isAtCapacity
            activityUnavailable = report.isPartial
            guard !records.isEmpty else {
                if report.isPartial { return Self.activityUnavailableMessage }
                if report.isAtCapacity { return "The local pCloud upload history is full." }
                return "There are no locally recorded pCloud requests."
            }
            let message = if report.isPartial { "Some local records couldn’t be read. You can check the requests shown below." }
                else if report.isAtCapacity { "Check a result before clearing a reviewed record to make room for new uploads." }
                else { "Check what pCloud currently shows, or clear the local record after reviewing it." }
            let checkNameOnly = report.uploads?.entries.isEmpty != false && report.renames?.isEmpty != false
                && report.trashed?.isEmpty != false
            let choice = await CloudActivitySheet.choose(title: "pCloud Activity", names: records.map(\.title),
                message: message, checkTitle: checkNameOnly ? "Check Name" : "Check Result", in: window)
            guard let choice, records.indices.contains(choice.index), current() else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                return try await checkActivity(record, in: shown, folderHistory: history, uploadHistory: uploadHistory,
                    renameHistory: renameHistory, trashHistory: trashHistory, current: current)
            case .clear:
                let alert = NSAlert()
                alert.messageText = "Clear the local pCloud record?"
                alert.informativeText = "Remove the saved review of this request from this Mac."
                alert.addButton(withTitle: "Clear Local Record")
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                guard await pCloudResponse(alert, in: window) == .alertFirstButtonReturn, current() else { return nil }
                try await requestAction("Clearing the local pCloud record…", in: shown, settling: true) { [session] in
                    switch record {
                    case .folder(let folder):
                        try await session.forgetFolderCreation(folder, in: shown, history: history, confirming: current)
                    case .upload(let upload):
                        try await session.forgetFileUpload(upload, in: shown, history: uploadHistory, confirming: current)
                    case .rename(let rename):
                        try await session.forgetFolderRename(rename, in: shown, history: renameHistory, confirming: current)
                    case .trash(let trash):
                        try await session.forgetFileTrash(trash, in: shown, history: trashHistory, confirming: current)
                    }
                }
                activityAvailable = records.count > 1
                return "Cleared the local pCloud record."
            }
        }
    }

    private func checkActivity(_ record: ActivityRecord, in shown: PCloudRESTFolderPage,
        folderHistory: PCloudRESTFolderCreateHistory, uploadHistory: PCloudRESTFileUploadHistory, renameHistory: PCloudRESTFolderRenameHistory,
        trashHistory: PCloudRESTFileTrashHistory,
        current: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        switch record {
        case .folder(let folder):
            let result = try await requestAction("Checking the recorded pCloud name…", in: shown) { [session] in
                try await session.checkFolderCreation(folder, in: shown, history: folderHistory)
            }
            return result == .namePresent ? "A folder with that name is visible now." : "The requested folder wasn’t observed."
        case .upload(let upload):
            let result = try await requestAction("Checking the recorded pCloud upload…", in: shown) { [session] in
                try await session.checkFileUpload(upload, in: shown, history: uploadHistory, confirming: current)
            }
            return switch result {
            case .verified(let name): "pCloud has a copy matching the upload as “\(name)”."
            case .acknowledgedButUnverified(let name): "pCloud reported “\(name)”. Its current bytes couldn’t be verified."
            case .matchingCurrentFile(let name): "The current file “\(name)” matches the upload bytes. The upload is still unconfirmed."
            case .unconfirmed: "The upload is still unconfirmed. Check the folder in pCloud before trying again."
            }
        case .rename(let rename):
            let result = try await requestAction("Checking the recorded pCloud folder…", in: shown) { [session] in
                try await session.checkFolderRename(rename, in: shown, history: renameHistory, confirming: current)
            }
            return switch result {
            case .newName: "The recorded folder is now named “\(rename.newName)”."
            case .originalName: "The recorded folder still has its original name “\(rename.oldName)”."
            case .unconfirmed: "The recorded folder’s current name couldn’t be verified."
            }
        case .trash(let trash):
            let result = try await requestAction("Checking pCloud Trash…", in: shown) { [session] in
                try await session.checkFileTrash(trash, in: shown, history: trashHistory, confirming: current)
            }
            return switch result {
            case .inTrash: "pCloud shows “\(trash.name)” in Trash."
            case .inOriginalFolder: "pCloud still shows “\(trash.name)” in its original folder."
            case .unconfirmed: "The recorded file’s current location couldn’t be verified."
            }
        }
    }

    private func requestDownloadPlan<Plan: Sendable>(_ message: String, in page: PCloudRESTFolderPage,
        confirming current: CloudLocalFileDrag.Current, discarding discard: (Plan) async -> Void,
        _ work: @escaping @MainActor () async throws -> Plan) async throws -> Plan {
        let plan: Plan
        do { plan = try await requestAction(message, in: page, settling: true, work) }
        catch {
            // This worker only prepares a local plan. Stop can race a final
            // provider error while its private download is already draining.
            try Task.checkCancellation()
            throw error
        }
        guard !Task.isCancelled, current() else {
            await discard(plan)
            try Task.checkCancellation()
            throw PCloudRESTFailure.changed
        }
        return plan
    }

    private func requestAction<Value: Sendable>(_ message: String, in page: PCloudRESTFolderPage, settling: Bool = false,
        _ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        guard request == nil, self.page?.id == page.id, let visit, currentBrowser != nil else { throw PCloudRESTFailure.changed }
        let work = CloudDraftRead(work)
        request = work.drain
        runningMessage = message
        currentBrowser?.renderPCloudStatus()
        defer {
            request = nil
            runningMessage = nil
            transferProgress = nil
            if self.visit == visit { currentBrowser?.renderPCloudStatus() } else if !closed { serviceVisit() }
        }
        let value = try await work.result(deliveringSettlement: settling)
        guard settling || (self.visit == visit && currentBrowser != nil) else { throw PCloudRESTFailure.changed }
        return value
    }

    private func beginFolderAction(in page: PCloudRESTFolderPage, window: NSWindow, allowingPeerFocus: Bool = false,
        _ work: @escaping @MainActor (@escaping @MainActor @Sendable () -> Bool) async throws -> String?) {
        guard folderAction == nil, let visit else { return }
        activityRead?.task.cancel()
        let id = UUID()
        notice = nil
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
            guard let self, let window, let browser = currentBrowser else { return false }
            return !Task.isCancelled && self.visit == visit && self.page?.id == page.id && folderAction?.id == id
                && canPresent(in: window) && (browser.isActiveCommandPane || allowingPeerFocus) && browser.viewIfLoaded?.window === window
        }
        folderAction = (id, Task { [weak self] in
            let message: String?
            do { message = try await work(current) }
            catch is CancellationError { message = nil }
            catch let error as BrowserLocalCopyOffer.Changed { message = error.message }
            catch let error as PCloudRESTFailure { message = error.userMessage }
            catch let error as PCloudRESTFolderCreateFailure { message = error.userMessage }
            catch let error as PCloudRESTFolderRenameFailure {
                if error == .awaitingReview { self?.activityAvailable = true }
                message = error.userMessage
            }
            catch let error as PCloudRESTFileTrashFailure {
                switch error {
                case .unavailable: message = "This file can’t be moved to pCloud Trash in the current connection."
                case .awaitingReview:
                    self?.activityAvailable = true
                    message = "Check the previous move to Trash in pCloud Activity."
                case .activityUnavailable: message = Self.activityUnavailableMessage
                }
            }
            catch let error as PCloudRESTFileUploadFailure { message = error.userMessage }
            catch let error as FileOperationFailure { message = error.userMessage }
            catch PCloudRESTRevisionTextFailure.checksumUnavailable { message = "pCloud did not report a checksum for this version." }
            catch let error as PCloudRESTEditorDraftFailure { message = error.userMessage }
            catch { message = "Traverse couldn’t complete this pCloud action." }
            guard let self, folderAction?.id == id else { return }
            folderAction = nil
            guard self.visit == visit else { checkLocalActivity(); return }
            notice = message
            currentBrowser?.renderPCloudStatus()
        })
    }
}

extension PCloudRESTFailure {
    var userMessage: String {
        switch self {
        case .invalidGrant: "pCloud returned an invalid sign-in."
        case .changed: "The checked pCloud folder or selection changed. Refresh before continuing."
        case .closed: "The pCloud connection closed."
        case .busy: "Wait for the current pCloud request to finish."
        case .accessDenied: "pCloud declined access."
        case .unavailable: "pCloud couldn’t be reached."
        case .responseLimit: "The pCloud response exceeds the supported size."
        case .unexpectedReply: "Traverse couldn’t verify the pCloud response."
        case .downloadStagingUnavailable: "Traverse couldn’t prepare private storage for this pCloud download."
        case .folderDownloadUnavailable: "Choose a private folder with up to 16 files, 8 subfolders, four levels, and 4 MiB of data."
        }
    }
}

extension PCloudRESTFolderCreateFailure {
    var userMessage: String {
        switch self {
        case .unavailable: "Folder creation isn’t available in this pCloud folder."
        case .invalidName: "Enter a valid pCloud folder name."
        case .nameInUse: "The folder name is already in use."
        case .changed: "The reviewed pCloud folder changed. Refresh and check the name again."
        case .awaitingReview: "Check the previous request for this name in pCloud Activity."
        case .activityUnavailable: "The local pCloud Activity store is unavailable."
        }
    }
}

extension PCloudRESTFolderRenameFailure {
    var userMessage: String {
        switch self {
        case .unavailable: "Renaming is unavailable for this pCloud folder."
        case .invalidName: "Enter a different, valid pCloud folder name."
        case .notEmpty: "The selected pCloud folder contains items. Traverse can rename an empty folder."
        case .nameInUse: "The folder name is already in use."
        case .awaitingReview: "Check the previous rename in pCloud Activity."
        case .activityUnavailable: "The local pCloud Activity store is unavailable."
        }
    }
}

extension PCloudRESTEditorDraftFailure {
    var userMessage: String {
        switch self {
        case .unsupportedText: "Choose UTF-8 text up to 64 KiB for a pCloud draft."
        }
    }
}

@MainActor extension BrowserViewController {
    @objc func uploadPCloudFile(_ sender: Any?) { currentPCloudAPITab?.uploadFile() }
    @objc func uploadPCloudFolder(_ sender: Any?) { currentPCloudAPITab?.uploadFolder() }
    @objc func reviewPCloudTrash(_ sender: Any?) { currentPCloudAPITab?.reviewTrash() }
    @objc func copyPCloudToPCloudPane(_ sender: Any?) { currentPCloudAPITab?.copyToPCloudPane() }
    @objc func copyPCloudToNextcloudPane(_ sender: Any?) { currentPCloudAPITab?.copyToNextcloudPane() }
    @objc func showPCloudRevisionHistory(_ sender: Any?) { currentPCloudAPITab?.showRevisionHistory() }
    func savedPCloudAPIMenu(_ shortcut: PCloudRESTSavedConnection.SavedShortcut) -> NSMenu {
        let menu = savedCloudConnectionMenu(shortcut, title: "Open pCloud", open: #selector(openSavedPCloudAPI(_:)),
            manage: #selector(manageSavedPCloudAPI(_:)), enabled: canAddNetworkConnection
                && ApplicationPCloudAPI.shared.shortcuts(in: self).contains(shortcut))
        if canOpenSavedPCloudInThisPane(shortcut) {
            let open = BrowserMenus.item("Open in This Pane", #selector(openSavedPCloudInThisPane(_:)), target: self)
            open.representedObject = shortcut
            menu.insertItem(open, at: 1)
        }
        return menu
    }

    func canOpenSavedPCloudInThisPane(_ shortcut: PCloudRESTSavedConnection.SavedShortcut) -> Bool {
        canAddNetworkConnection && canOpenBrowserTab && savedPCloudAPITab(for: shortcut) != nil
            && !pCloudAPITabs.values.contains { $0.isConnected && $0.savedShortcut == shortcut }
    }

    @objc private func openSavedPCloudAPI(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? PCloudRESTSavedConnection.SavedShortcut else { return }
        ApplicationPCloudAPI.shared.openSaved(shortcut, from: self)
    }

    @objc private func openSavedPCloudInThisPane(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? PCloudRESTSavedConnection.SavedShortcut else { return }
        ApplicationPCloudAPI.shared.openSaved(shortcut, from: self, openingInThisPane: true)
    }

    @objc private func manageSavedPCloudAPI(_ item: NSMenuItem) {
        guard canAddNetworkConnection, let shortcut = item.representedObject as? PCloudRESTSavedConnection.SavedShortcut,
              ApplicationPCloudAPI.shared.shortcuts(in: self).contains(shortcut) else { return }
        ApplicationPCloudAPI.shared.manage(shortcut, from: self)
    }

    @objc func downloadPCloudSelection(_ sender: Any?) { currentPCloudAPITab?.downloadSelection() }
    @objc func downloadPCloudFolder(_ sender: Any?) { currentPCloudAPITab?.downloadFolderSelection() }

    func installPCloudAPITab(_ owner: PCloudAPITabController, nickname: String?) -> Bool {
        installCloudTab(location: .pCloudAPI(owner.root), nickname: nickname) { pCloudAPITabs[$0] = owner }
    }

    func loadPCloudAPILocation(_ folder: PCloudFolderLocation) {
        let owner = currentPCloudAPITab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: pCloudAPIHost) { renderPCloudStatus() }
        owner?.attach(to: self, location: folder)
    }

    func updatePCloudBreadcrumbs() -> Bool {
        guard case .pCloudAPI(let folder) = location else { return false }
        let parts = folder.trail.indices.map { index in
            PCloudFolderLocation(connectionID: folder.connectionID, trail: Array(folder.trail.prefix(index + 1)))
        }
        applyCloudBreadcrumbs(stops: parts.map { .pCloudAPI($0) }, titles: parts.map(\.name),
            rootImage: BrowserProviderMark.webDAV(.pCloud).image(maximumSize: 15))
        return true
    }

    func renderPCloudStatus() {
        guard isPCloudAPILocation else { return }
        let owner = currentPCloudAPITab
        let busy = owner?.isLoading == true
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if busy { caption = owner?.runningMessage ?? "Reading pCloud…" }
        else if let notice = owner?.notice { caption = notice }
        else if let owner, let page = owner.page {
            var details = owner.listing.statusDetails
            if page.withheldItems > 0 { details.append("Some shared items are unavailable") }
            caption = details.joined(separator: " · ")
        } else if owner != nil { caption = "Checking the pCloud folder…" }
        else { caption = "pCloud is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: "Stop the pCloud request") { $0.currentPCloudAPITab?.stop() }
        } else if owner?.activityAvailable == true {
            currentStatusAction(title: "Activity…", description: "Review pCloud requests") { $0.currentPCloudAPITab?.reviewActivity() }
        } else if owner?.activityUnavailable == true {
            currentStatusAction(title: "Check Again", description: "Check this Mac’s pCloud records") {
                if let tab = $0.currentPCloudAPITab, !tab.isCheckingActivity { tab.checkLocalActivity() }
            }
        } else if owner != nil {
            currentStatusAction(title: "Refresh", description: "Refresh the pCloud folder") { $0.currentPCloudAPITab?.refresh() }
        } else { nil }
        let account = owner?.page?.account
        let storage = account?.usedStorage.map { BrowserStorageUsage(used: $0, limit: account?.storageLimit) }
        var context: String
        if owner == nil { context = "pCloud · Disconnected" }
        else if let email = account?.email { context = "pCloud · Signed in as \(email)" }
        else { context = "pCloud" }
        if owner?.activityUnavailable == true, caption != PCloudAPITabController.activityUnavailableMessage {
            context += " · " + PCloudAPITabController.activityUnavailableMessage
        }
        showStatusContext(context, action: action, progress: owner?.transferProgress, storage: storage)
        let phase: ConnectionIndicatorPhase = if owner == nil { .disconnected } else if busy { .connecting } else { .connected }
        connectionIndicator.contextAction = nil
        connectionIndicator.configure(phase, detail: "pCloud · " + caption, motion: settings.motion)
        validateNavigationButtons()
    }
}
