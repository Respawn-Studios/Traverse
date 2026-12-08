import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class KoofrAPITabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    private struct Visit: Equatable {
        let id: UUID
        let window: ObjectIdentifier?
        let folder: KoofrFolderLocation
    }

    private enum DownloadPhase { case preparing, downloading, verifying }

    private struct OriginalSaveConfirmation: Equatable {
        let editor: ObjectIdentifier
        let stopRevision: UUID
    }

    @MainActor private final class EditorOriginal {
        var draft: KoofrRESTEditorDraft
        var canSave: Bool
        var rememberedConfirmation: OriginalSaveConfirmation?
        private(set) var confirmationRevision = UUID()

        init(_ draft: KoofrRESTEditorDraft) {
            self.draft = draft
            canSave = draft.canSaveOriginal
        }

        func resetConfirmation() {
            rememberedConfirmation = nil
            confirmationRevision = UUID()
        }
    }

    let root: KoofrFolderLocation
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    private lazy var localUploadDrop = CloudLocalFileUploadDrop(listing: listing,
        maximumFiles: { [weak self] in self?.page?.maximumUploadFiles ?? 0 }, target: { [weak self] in
        guard let self, canReceiveLocalFile, let browser = currentBrowser, let page else { return nil }
        return (browser, page.id)
    }, upload: { [weak self] offer, page in self?.receiveLocalPaneFiles(offer, on: page) == true })
    private let session: KoofrRESTSession
    private weak var browser: BrowserViewController?
    private var visit: Visit?
    private var lastPage: KoofrRESTFolderPage
    private var acceptedPageID: UUID?
    private var hasCurrentStorageObservation = true
    private var request: Task<Void, Never>?
    private var stopRevision = UUID()
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private var downloadPhase: DownloadPhase?
    private var rootActionCaption: String?
    private(set) var transferProgress: BrowserViewController.StatusContextProgress?
    private(set) var hasFileCopyActivity = false
    private(set) var activityUnavailable = false
    static let activityUnavailableMessage = "Some local Koofr records couldn’t be read."
    private(set) var failure: String?
    private(set) var notice: String?
    private var closed = false
    private var backupWindows: [UUID: NativeTextSnapshotController] = [:]

    #if DEBUG
    var downloadDestinationForVerification: (() -> URL?)?
    var copyHistoryDirectoryForVerification: URL?
    var uploadSourceForVerification: (() -> URL?)?
    #endif

    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }
    var isLoading: Bool { request != nil }
    var isCheckingActivity: Bool { activityRead != nil }
    var isConnected: Bool { !closed }
    var busyCaption: String {
        if let rootActionCaption { return rootActionCaption }
        return switch downloadPhase {
        case .preparing: "Preparing a Koofr download…"
        case .downloading: "Downloading from Koofr…"
        case .verifying: "Verifying the Koofr download…"
        case nil: "Reading the Koofr folder…"
        }
    }
    var stopDescription: String {
        if rootActionCaption != nil { return "Stop the Koofr request" }
        return downloadPhase == nil ? "Stop reading the Koofr folder" : "Stop the Koofr download"
    }
    var page: KoofrRESTFolderPage? {
        guard listing.hasPage, acceptedPageID == lastPage.id, visit?.folder == location(of: lastPage) else { return nil }
        return lastPage
    }

    var storageUsage: BrowserStorageUsage? {
        guard hasCurrentStorageObservation, request == nil, currentBrowser != nil, let usage = page?.storageUsage else { return nil }
        return .init(used: usage.usedBytes, limit: usage.totalBytes, title: "Approximate Koofr storage")
    }

    var canOpenSelection: Bool {
        guard request == nil, failure == nil, currentBrowser != nil, let page,
              let index = listing.selectedSourceIndex, page.items.indices.contains(index) else { return false }
        return page.items[index].isFolder
    }

    private var canChooseDownloadDestination: Bool {
        guard request == nil, failure == nil, !ApplicationFileActivity.gate.isClosed,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil, let window = browser.viewIfLoaded?.window else { return false }
        return window.attachedSheet == nil && (window.isKeyWindow || browser.isControlledVerification)
    }

    private var selectedItem: KoofrRESTListedItem? {
        guard let page, let index = listing.selectedSourceIndex, page.items.indices.contains(index) else { return nil }
        return page.items[index]
    }

    private var selectedDownload: KoofrRESTListedItem? {
        guard let selectedItem, selectedItem.canOfferDownload else { return nil }
        return selectedItem
    }

    private var selectedLocalDownload: KoofrRESTListedItem? {
        guard let item = selectedItem, page?.canDownloadLocalFile(item.id) == true,
              item.canOfferDownload || copyHistoryDirectory != nil else { return nil }
        return item
    }

    var canDownloadSelection: Bool { canChooseDownloadDestination && selectedLocalDownload != nil }

    var canDownloadFolder: Bool {
        guard RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload, canChooseDownloadDestination,
              let item = selectedItem else { return false }
        return page?.canDownloadFolder(item.id) == true
    }

    var canCopyToLocalPane: Bool {
        guard canDownloadSelection || canDownloadFolder, let item = selectedItem, let browser = currentBrowser else { return false }
        return CloudDownloadPresentation.canCopyToPane(named: item.name, from: browser)
    }

    var localPaneCopyTitle: String { canDownloadFolder ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }

    private typealias PaneCopyDestination = CloudPaneCopyDestination<KoofrRESTFolderPage>

    private func paneCopyDestinations(from browser: BrowserViewController, in window: NSWindow) -> [PaneCopyDestination] {
        PaneCopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentKoofrAPITab, receiver !== self,
                  receiver.canReceiveLocalFile, let page = receiver.page else { return nil }
            return (page, [page.accountDisplayName, "Primary Storage"] + page.folderNames)
        }
    }

    var canCopyToKoofrPane: Bool {
        guard canRunFileAction(), failure == nil, selectedDownload != nil, let browser = currentBrowser,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return false }
        return !paneCopyDestinations(from: browser, in: window).isEmpty
    }

    private func paneMoveDestinations(for item: KoofrRESTListedItem, in shown: KoofrRESTFolderPage,
                                      from browser: BrowserViewController, in window: NSWindow) -> [PaneCopyDestination] {
        PaneCopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentKoofrAPITab, receiver !== self,
                  receiver.canReceivePaneMove, let page = receiver.page, shown.canMoveFile(item.id, to: page) else { return nil }
            return (page, ["Primary Storage"] + page.folderNames)
        }
    }

    var canMoveToKoofrPane: Bool {
        guard canRunFileAction(), failure == nil, let item = selectedDownload, let shown = page, let browser = currentBrowser,
              !browser.isReadOnlyFileSession, let window = browser.viewIfLoaded?.window else { return false }
        return paneMoveDestinations(for: item, in: shown, from: browser, in: window).contains { !$0.page.showsName(item.name) }
    }

    private var canReceivePaneMove: Bool {
        canRunFileAction(requiringActivePane: false) && failure == nil && page?.canOfferFileMoves == true
            && currentBrowser?.isReadOnlyFileSession == false
    }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing, browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, let page, let item = selectedLocalDownload else { return nil }
                return .init(page: page.id, item: item.id, name: item.name)
            }, selectedItems: { [weak self] in
                guard let self, let page else { return [] }
                return listing.selectedSourceIndices.compactMap { idx -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(idx) else { return nil }
                    let item = page.items[idx]
                    guard item.canOfferDownload else { return nil }
                    return .init(page: page.id, item: item.id, name: item.name)
                }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return request == nil && failure == nil
            }, submit: { [weak self] item, observed, publish in
                guard let self, page?.id == item.page, selectedLocalDownload?.id == item.item else { return false }
                return receiveSelectedFile(observing: observed, completed: "Copied to the local pane.", using: publish)
            })
    }

    var canEditLocalCopy: Bool {
        guard LocalTextEditorFeature.ordinaryEnabled, canDownloadSelection, let page,
              let index = listing.selectedSourceIndex else { return false }
        return page.canReadEditorDraft(page.items[index].id)
    }

    var canCreateFiles: Bool { canReceiveLocalFile && currentBrowser?.isActiveCommandPane == true }
    var canCreateEmptyFile: Bool {
        canRunFileAction() && failure == nil && page?.canOfferNewFile == true && currentBrowser?.isReadOnlyFileSession == false
    }
    var canDuplicateFile: Bool {
        canCreateFiles && (selectedDownload.map { page?.canDuplicateFile($0.id) == true } ?? false)
    }
    var canRenameFile: Bool {
        canRunFileAction() && failure == nil && currentBrowser?.isReadOnlyFileSession == false
            && (selectedDownload.map { page?.canRenameFile($0.id) == true } ?? false)
    }

    var canReceiveLocalFile: Bool {
        canRunFileAction(requiringActivePane: false) && failure == nil && page?.canOfferFileCopies == true
            && currentBrowser?.isReadOnlyFileSession == false
    }
    func canReceiveLocalPaneFiles(_ count: Int) -> Bool {
        canReceiveLocalFile && count > 0 && count <= (page?.maximumUploadFiles ?? 0)
    }
    var uploadCommandTitle: String { page?.maximumUploadFiles == 1 ? "Upload File to Koofr…" : "Upload Files to Koofr…" }
    var canPasteLocalFile: Bool { canCreateFiles && currentBrowser?.canPasteLocalCopies == true }
    var canCreateFolder: Bool {
        canRunFileAction() && failure == nil && page?.canOfferFolderCreation == true && currentBrowser?.isReadOnlyFileSession == false
    }
    var canReviewFileCopies: Bool { canRunFileAction() }

    private func canRunFileAction(requiringActivePane: Bool = true) -> Bool {
        guard request == nil, !ApplicationFileActivity.gate.isClosed, copyHistoryDirectory != nil,
              page != nil, let browser = currentBrowser, !requiringActivePane || browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        return window.isKeyWindow || browser.isControlledVerification
    }

    private var copyHistoryDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isVerificationSession == true { return copyHistoryDirectoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }

    private(set) var savedShortcut: KoofrRESTSavedConnection.SavedShortcut?

    init(session: KoofrRESTSession, root page: KoofrRESTFolderPage, savedShortcut: KoofrRESTSavedConnection.SavedShortcut? = nil) {
        self.session = session
        self.savedShortcut = savedShortcut
        root = .init(connectionID: UUID(), folderNames: page.folderNames)
        lastPage = page
        acceptedPageID = page.id
        super.init(frame: .zero)
        pin(listing, inside: self)
        listing.configureStandardCloudTable(
            accessibilityLabel: "Files in the current Koofr folder",
            target: self,
            doubleAction: #selector(activateSelection),
            contextMenu: { [weak self] in self?.menu() },
            onOpen: { [weak self] in self?.activateSelection() },
            onStop: { [weak self] in self?.stop() },
            isLoading: { [weak self] in self?.isLoading == true },
            currentBrowser: { [weak self] in self?.currentBrowser },
            selectionDidChange: { [weak self] in self?.currentBrowser?.renderKoofrStatus() }
        )
        localFileDrag.install()
        localUploadDrop.install()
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
                    self?.currentBrowser?.renderKoofrStatus()
                }
            }
            return existingAccept?(info) == true
        }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFile == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopy() }
        table.nameClickRenameEnabled = { [weak self] in
            guard let self, let browser = currentBrowser else { return false }
            return browser.settings.renamesSelectedNameOnClick && canRenameFile
        }
        table.onNameClickRename = { [weak self] in self?.renameSelectedFile() }
        table.onRename = { [weak self] in self?.renameSelectedFile() }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
    }

    required init?(coder: NSCoder) { nil }

    func renameSavedShortcut(_ shortcut: KoofrRESTSavedConnection.SavedShortcut) {
        guard savedShortcut?.id == shortcut.id else { return }
        savedShortcut = shortcut
        guard let browser else { return }
        browser.renameCloudTabDisplayName(matching: { browser.koofrAPITabs[$0] === self },
            nickname: shortcut.nickname, for: .koofrAPI(root))
    }

    func closeSavedTab() {
        guard let browser else { return }
        browser.closeOrResetCloudTab(matching: { browser.koofrAPITabs[$0] === self }) { browser.koofrAPITabs[$0] = nil }
    }

    private var currentBrowser: BrowserViewController? {
        guard !closed, let visit, let browser, !browser.isBrowserSuspended,
              browser.currentKoofrAPITab === self, browser.locationVisitID == visit.id,
              browser.location == .koofrAPI(visit.folder),
              browser.viewIfLoaded?.window.map(ObjectIdentifier.init) == visit.window else { return nil }
        return browser
    }

    func attach(to browser: BrowserViewController, location: KoofrFolderLocation) {
        self.browser = browser
        visit = .init(id: browser.locationVisitID, window: browser.viewIfLoaded?.window.map(ObjectIdentifier.init), folder: location)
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
        localFileDrag.retire()
        localUploadDrop.retire()
        activityRead?.task.cancel()
        stop()
    }

    func stop() {
        stopRevision = UUID()
        request?.cancel()
    }

    func retire() {
        closed = true
        leaveVisit()
    }

    func drain(refreshingSidebar: Bool) async {
        if refreshingSidebar, !ApplicationFileActivity.gate.isClosed,
           let browser, browser.workspace?.isClosing != true {
            browser.refreshCloudStorageLocations()
        }
        let pending = request
        let pendingActivity = activityRead?.task
        await session.disconnect()
        await pending?.value
        await pendingActivity?.value
        let backups = Array(backupWindows.values)
        backupWindows.removeAll()
        for backup in backups { await backup.closeAndDrain() }
        browser = nil
    }

    @objc func activateSelection() {
        guard canOpenSelection, let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification,
              let page, let index = listing.selectedSourceIndex else { return }
        let selected = page.items[index]
        if !selected.isFolder, canEditLocalCopy {
            editLocalCopy()
            return
        }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self, weak window] in
            guard let self, let window, let browser = currentBrowser, browser.isActiveCommandPane,
                  window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { return false }
            return self.page?.id == page.id && listing.selectedSourceIndex == index
        }
        read(navigatingIf: remainsSelected) { [session] in
            try await session.openFolder(selected.id, in: page)
        }
    }

    func refresh() {
        guard let visit else { return }
        reopen(visit.folder)
    }

    @objc func downloadSelection() {
        guard let item = selectedLocalDownload, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return }
        let name = CloudDownloadPresentation.validPaneFilename(item.name) ? item.name : "Downloaded File"
        let initialRoots = browser.chosenCloudRoots
        receiveSelectedFile(completed: "Downloaded a checked copy from Koofr.") { [weak self, weak browser, weak window] current, prepare in
            guard self != nil, let browser, let window else { return nil }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = browser.isControlledVerification ? self?.downloadDestinationForVerification : nil
            #else
            chooseForVerification = nil
            #endif
            return try await CloudDownloadPresentation.chooseAndPublish(named: name, provider: "Koofr",
                from: browser, in: window, initialCloudRoots: initialRoots, current: current,
                chooseForVerification: chooseForVerification) { destination, operations, roots, access in
                    try await prepare(destination, operations, roots, access, current)
                }
        }
    }

    @objc func copyToLocalPane() {
        guard canCopyToLocalPane else { return }
        if canDownloadFolder { downloadSelectedFolder(toPane: true); return }
        guard let item = selectedLocalDownload, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = CloudDownloadPresentation.paneDestinations(from: browser)
        let initialRoots = browser.chosenCloudRoots
        receiveSelectedFile(completed: "Copied to the local pane.") { [weak browser, weak window] current, prepare in
            guard let browser, let window else { return nil }
            return try await CloudDownloadPresentation.copyToPane(named: item.name, from: browser, in: window,
                destinations: destinations, initialCloudRoots: initialRoots, current: current) {
                    destination, operations, roots, access in try await prepare(destination, operations, roots, access, current)
            }
        }
    }

    @objc func downloadFolderSelection() { downloadSelectedFolder(toPane: false) }

    private func downloadSelectedFolder(toPane: Bool) {
        guard canDownloadFolder, let item = selectedItem, let shown = page, let browser = currentBrowser else { return }
        let destinations = toPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let initialRoots = browser.chosenCloudRoots
        let completed = toPane ? "Copied the folder to the local pane." : "Downloaded a verified folder from Koofr."
        beginDownload(item, in: shown, completed: completed) { [weak self] browser, window, current in
            guard let self else { return nil }
            let folder = try await session.inspectFolderDownload(item.id, in: shown, confirming: current)
            guard current() else { return nil }
            let chooseForVerification: (() -> URL?)?
            #if DEBUG
            chooseForVerification = downloadDestinationForVerification
            #else
            chooseForVerification = nil
            #endif
            return try await CloudDownloadPresentation.chooseAndPublishFolder(named: folder.name, provider: "Koofr",
                files: folder.fileCount, folders: folder.folderCount, bytes: folder.logicalBytes, from: browser,
                in: window, initialCloudRoots: initialRoots, current: current, copyingTo: destinations,
                chooseForVerification: chooseForVerification) { [self] destination, engine, roots, access, expected, ready in
                    guard ready() else { throw KoofrRESTFailure.changed }
                    downloadPhase = folder.fileCount == 0 ? .verifying : .downloading
                    if folder.fileCount > 0 { transferProgress = .init(completed: 0, total: folder.fileCount) }
                    browser.renderKoofrStatus()
                    let report: @MainActor @Sendable (Int) -> Void = { [weak self, weak browser] completed in
                        guard let self, ready() else { return }
                        transferProgress = .init(completed: completed, total: folder.fileCount)
                        if completed == folder.fileCount { downloadPhase = .verifying }
                        browser?.renderKoofrStatus()
                    }
                    return try await session.prepareFolderDownload(folder, in: shown, to: destination, using: engine,
                        chosenCloudRoots: roots, retaining: access, observing: expected, progress: report, confirming: ready)
                }
        }
    }

    @objc func copyToKoofrPane() {
        guard canCopyToKoofrPane, let item = selectedDownload, let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = paneCopyDestinations(from: browser, in: window)
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedDownload?.id == item.id
        }
        runFileAction("Preparing a Koofr pane copy…", permission: .read) { [weak self] browser, window, _, _, _, current in
            let mayCopy: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession
            }
            guard let self, mayCopy(),
                  let (destination, name) = await Self.reviewPaneCopy(of: item.name, to: destinations, in: window),
                  mayCopy() else { return nil }
            guard let receiver = destination.currentBrowser(from: browser, in: window)?.currentKoofrAPITab,
                  receiver.canReceiveLocalFile, receiver.page?.id == destination.page.id else {
                throw KoofrRESTFailure.changed
            }
            setRootActionCaption("Copying and verifying the Koofr file…")
            return try await receiver.receivePaneCopy(item.id, from: session, in: shown,
                named: name, into: destination.page, whileSourceIsCurrent: mayCopy)
        }
    }

    private static func reviewPaneCopy(of original: String, to destinations: [PaneCopyDestination],
                                      in window: NSWindow) async -> (PaneCopyDestination, String)? {
        guard let first = destinations.first else { return nil }
        let picker: NSPopUpButton? = if destinations.count > 1 { NSPopUpButton(frame: .zero, pullsDown: false) } else { nil }
        picker?.addItems(withTitles: destinations.map(\.title))
        picker?.selectItem(at: 0)
        picker?.setAccessibilityLabel("Receiving Koofr account and pane")
        picker?.widthAnchor.constraint(lessThanOrEqualToConstant: InterfaceMetrics.points(360)).isActive = true
        func selectedDestination() -> PaneCopyDestination? {
            let index = picker?.indexOfSelectedItem ?? 0
            return destinations.indices.contains(index) ? destinations[index] : nil
        }
        let receiving = picker == nil ? " to \(first.title)" : ""
        let initial = KoofrRESTSession.acceptsNewFileName(original) ? original : "Koofr Copy"
        let form = NativeTextInputSheet(title: "Copy to Koofr Pane", confirmTitle: "Create Copy",
            message: "Copy “\(original)”\(receiving). The receiving folder sets access to the new file.",
            initial: initial, fieldLabel: "Name in Koofr", additionalControl: picker) { name in
                guard KoofrRESTSession.acceptsNewFileName(name) else { return "Enter a valid Koofr filename." }
                guard let target = selectedDestination() else { return "Choose a receiving Koofr pane." }
                return target.page.showsName(name) ? KoofrRESTFileCopyFailure.nameInUse.userMessage : nil
            }
        picker?.target = form
        picker?.action = #selector(NativeTextInputSheet.refreshValidation)
        guard let name = await form.choose(in: window), let target = selectedDestination() else { return nil }
        if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return (target, name)
    }

    private func receivePaneCopy(_ itemID: UUID, from source: KoofrRESTSession, in sourcePage: KoofrRESTFolderPage,
        named name: String, into expected: KoofrRESTFolderPage,
        whileSourceIsCurrent sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        guard canReceiveLocalFile, let browser = currentBrowser, let visit, let directory = copyHistoryDirectory else {
            throw KoofrRESTFailure.changed
        }
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && self.visit == visit && !browser.isReadOnlyFileSession
                && !ApplicationFileActivity.gate.isClosed
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            ownsVisit() && self?.page?.id == expected.id && sourceIsCurrent() && !Task.isCancelled
        }
        return try await fileRequest("Receiving and verifying the Koofr copy…", in: expected, settling: true) { [self] in
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard current() else { throw KoofrRESTFailure.changed }
            let message: String
            do {
                let outcome = try await source.copyFile(id: itemID, in: sourcePage, named: name, to: session,
                    destination: expected, history: .init(stateDirectory: directory), confirming: current)
                message = await finishFileCopy(outcome, in: expected, title: "Copied", name: name, refreshingIf: current)
            } catch KoofrRESTFileCopyFailure.awaitingReview {
                hasFileCopyActivity = true
                message = KoofrRESTFileCopyFailure.awaitingReview.userMessage
            }
            if ownsVisit() { notice = message }
            return message
        }
    }

    @objc func moveToKoofrPane() {
        guard canMoveToKoofrPane, let item = selectedDownload, let shown = page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = paneMoveDestinations(for: item, in: shown, from: browser, in: window)
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedDownload?.id == item.id
        }
        runFileAction("Preparing a Koofr move…", permission: .move) { [weak self] browser, window, _, _, _, current in
            guard let self, current(), remainsSelected() else { return nil }
            let rows = destinations.map { destination in
                let available = !destination.page.showsName(item.name)
                return NativeChoiceSheet<PaneCopyDestination>.Row(title: destination.title,
                    detail: available ? "" : "This name is already in use.", value: destination, isEnabled: available)
            }
            let sheet = NativeChoiceSheet(title: "Move to Koofr Pane", heading: "Move “\(item.name)” to",
                confirm: "Move File", rows: rows, note: "The file keeps its name. Koofr controls access in the destination folder.")
            guard let destination = await sheet.choose(in: window, allowingControlledVerification: browser.isControlledVerification) else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            let sourceIsCurrent: @MainActor @Sendable () -> Bool = { current() && remainsSelected() }
            guard sourceIsCurrent(), let peer = destination.currentBrowser(from: browser, in: window),
                  let receiver = peer.currentKoofrAPITab, receiver.canReceivePaneMove, receiver.page?.id == destination.page.id else {
                throw KoofrRESTFailure.changed
            }
            setRootActionCaption("Moving and checking the Koofr file…")
            let outcome = try await receiver.receivePaneMove(item, from: session, in: shown, into: destination.page,
                whileSourceIsCurrent: sourceIsCurrent)
            let message = finishPaneMove(outcome, named: item.name)
            if case .verified = outcome, sourceIsCurrent() { await refreshAfterPaneMove(shown) }
            return message
        }
    }

    private func receivePaneMove(_ item: KoofrRESTListedItem, from source: KoofrRESTSession, in sourcePage: KoofrRESTFolderPage,
        into expected: KoofrRESTFolderPage, whileSourceIsCurrent sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool)
        async throws -> KoofrRESTFileRenameOutcome {
        guard canReceivePaneMove, let browser = currentBrowser, let visit, let directory = copyHistoryDirectory else {
            throw KoofrRESTFailure.changed
        }
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && self.visit == visit && !browser.isReadOnlyFileSession
                && !ApplicationFileActivity.gate.isClosed
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            ownsVisit() && self?.page?.id == expected.id && sourceIsCurrent() && !Task.isCancelled
        }
        return try await fileRequest("Receiving and checking the Koofr file…", in: expected, settling: true) { [self] in
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard current() else { throw KoofrRESTFailure.changed }
            let outcome = try await source.moveFile(id: item.id, in: sourcePage, to: session,
                destination: expected, history: .init(stateDirectory: directory), confirming: current)
            let message = finishPaneMove(outcome, named: item.name)
            if case .verified = outcome, current() { await refreshAfterPaneMove(expected) }
            if ownsVisit() { notice = message }
            return outcome
        }
    }

    private func refreshAfterPaneMove(_ shown: KoofrRESTFolderPage) async {
        let origin = visit
        guard let updated = try? await session.refresh(shown), !closed else { return }
        let stillShowing = origin == visit && page?.id == shown.id && currentBrowser != nil
        lastPage = updated
        if stillShowing {
            acceptedPageID = updated.id
            hasCurrentStorageObservation = true
            show(updated)
        }
    }

    private func finishPaneMove(_ outcome: KoofrRESTFileRenameOutcome, named name: String) -> String {
        switch outcome {
        case .verified(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            let message = "Moved “\(name)” to the other Koofr pane."
            return retained ? message + " A record remains in Koofr Activity." : message
        case .conflict(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            let message = "Koofr declined the move. The file is still in its original folder."
            return retained ? message + " A record remains in Koofr Activity." : message
        case .notSubmitted:
            hasFileCopyActivity = true
            return "The move stopped before submission. A local record remains in Koofr Activity."
        case .needsReview:
            hasFileCopyActivity = true
            return "The move is unconfirmed. Check both locations in Koofr Activity."
        }
    }

    @discardableResult private func receiveSelectedFile(observing observed: FileOperationSelection? = nil, completed: String,
        using publish: @escaping CloudLocalFileDrag.Publish) -> Bool {
        guard canDownloadSelection, let shown = page, let item = selectedLocalDownload else { return false }
        let stateDirectory = copyHistoryDirectory
        return beginDownload(item, in: shown, allowingPeerFocus: observed != nil, completed: completed) { [weak self] browser, _, current in
            guard let self else { return nil }
            return try await publish(current) { [self] destination, operations, roots, access, ready in
                guard ready() else { throw KoofrRESTFailure.changed }
                downloadPhase = .downloading
                if !item.canOfferDownload, let stateDirectory, let bytes = item.byteCount {
                    try await AppStoragePreparation.owner(for: stateDirectory).prepare()
                    guard ready() else { throw KoofrRESTFailure.changed }
                    transferProgress = .init(completed: 0, total: Int(bytes))
                }
                browser.renderKoofrStatus()
                let report: @MainActor @Sendable (Int, Int) -> Void = { [weak self, weak browser] completed, total in
                    guard let self, ready() else { return }
                    transferProgress = .init(completed: completed, total: total)
                    if completed == total { downloadPhase = .verifying }
                    browser?.renderKoofrStatus()
                }
                return try await session.prepareFileDownload(id: item.id, in: shown, to: destination,
                    using: operations, chosenCloudRoots: roots, retaining: access, observing: observed, stagingIn: stateDirectory,
                    receivedBytes: report, confirming: ready)
            }
        }
    }

    @discardableResult private func beginDownload(_ item: KoofrRESTListedItem, in shown: KoofrRESTFolderPage,
        allowingPeerFocus: Bool = false, completed: String,
        _ work: @escaping @MainActor (BrowserViewController, NSWindow, @escaping CloudLocalFileDrag.Current) async throws
        -> RecoverableOperationResult?) -> Bool {
        guard let origin = visit, let browser = currentBrowser, let engine = browser.recoverableFileOperations,
              let window = browser.viewIfLoaded?.window else { return false }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedItem?.id == item.id
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, currentBrowser === browser, visit == origin,
                  browser.isActiveCommandPane || allowingPeerFocus, !browser.isReadOnlyFileSession,
                  browser.recoverableFileOperations === engine, browser.viewIfLoaded?.window === window,
                  window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification else { return false }
            return !Task.isCancelled && !ApplicationFileActivity.gate.isClosed && remainsSelected()
        }
        activityRead?.task.cancel()
        notice = nil
        downloadPhase = .preparing
        request = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            var message: String?
            defer {
                request = nil
                downloadPhase = nil
                transferProgress = nil
                if !closed {
                    if visit == origin, let browser = currentBrowser {
                        notice = message
                        browser.renderKoofrStatus()
                    } else { serviceVisit() }
                }
            }
            guard let browser, let window, current() else { return }
            do {
                let outcome = try await work(browser, window, current)
                if let outcome {
                    message = CloudDownloadPresentation.status(for: outcome, completed: completed)
                } else if Task.isCancelled {
                    message = "The Koofr download was stopped."
                }
            } catch is CancellationError {
                message = "The Koofr download was stopped."
            } catch {
                message = if Task.isCancelled { "The Koofr download was stopped." }
                    else { (error as? KoofrRESTFailure)?.userMessage ?? (error as? FileOperationFailure)?.userMessage
                        ?? "Could not download a local copy from Koofr." }
            }
        }
        browser.renderKoofrStatus()
        return true
    }

    @objc func createEmptyFile() { createEmptyItem(folder: false) }
    @objc func createFolder() { createEmptyItem(folder: true) }

    @objc func duplicateSelectedFile() {
        guard canDuplicateFile, let browser = currentBrowser, let shown = page, let selected = selectedDownload else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedDownload?.id == selected.id
        }
        runFileAction("Preparing a Koofr copy…", permission: .file) { [weak self] browser, _, page, directory, history, current in
            let mayPublish: @MainActor @Sendable () -> Bool = { current() && remainsSelected() }
            guard mayPublish(), let self else { return nil }
            let original = selected.name as NSString
            let ending = original.pathExtension
            let suggestion = original.deletingPathExtension + " Copy" + (ending.isEmpty ? "" : "." + ending)
            let initial = KoofrRESTSession.acceptsTextCopyName(suggestion, differingFrom: selected.name) ? suggestion : "Koofr Copy"
            guard let name = await browser.promptForName(title: "Duplicate Koofr File", initial: initial,
                message: "Create a checked copy under an unused name in \(Self.folderTitle(for: page)).",
                validating: { KoofrRESTSession.acceptsTextCopyName($0, differingFrom: selected.name) ? nil : "Enter a different, valid Koofr filename." }),
                mayPublish() else { return nil }
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard mayPublish() else { return nil }
            setRootActionCaption("Copying and verifying the Koofr file…")
            let outcome = try await session.duplicateFile(id: selected.id, named: name, in: page,
                history: history, confirming: mayPublish)
            return await finishFileCopy(outcome, in: page, title: "Copied", name: name)
        }
    }

    private func createEmptyItem(folder: Bool) {
        let noun = folder ? "folder" : "file"
        runFileAction("Preparing a new Koofr \(noun)…", permission: folder ? .folder : .emptyFile) { [weak self] browser, _, shown, directory, history, current in
            let title = folder ? "New Folder" : FilenamePrompt.newFileTitle
            let initial = folder ? "New Folder" : FilenamePrompt.newFileDefaultName
            let instructions = folder ? "Choose an unused name in your Koofr storage root." : FilenamePrompt.newFileInstructions
            guard let name = await browser.promptForName(title: title, initial: initial, message: instructions,
                validating: { KoofrRESTSession.acceptsNewFileName($0) ? nil : "Enter a valid Koofr \(noun) name." }),
                  current(), let self else { return nil }
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard current() else { return nil }
            setRootActionCaption("Creating and verifying the Koofr \(noun)…")
            let outcome = if folder {
                try await session.createFolder(named: name, in: shown, history: history, confirming: current)
            } else {
                try await session.createEmptyFile(named: name, in: shown, history: history, confirming: current)
            }
            return await finishFileCopy(outcome, in: shown, title: "Created", name: name, folder: folder)
        }
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let origin = visit, let listingPage = page, let index = listing.selectedSourceIndex,
              let browser = currentBrowser else { return }
        let item = listingPage.items[index]
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == listingPage.id && self?.listing.selectedSourceIndex == index
        }
        runFileAction("Reading the selected Koofr file…", permission: .read) { [weak self] browser, window, shown, _, _, current in
            guard let self, let engine = browser.recoverableFileOperations else { return nil }
            let currentSource: @MainActor @Sendable () -> Bool = {
                current() && remainsSelected() && !browser.isReadOnlyFileSession && browser.recoverableFileOperations === engine
            }
            guard currentSource() else { return nil }
            let draft = try await session.readEditorDraft(id: item.id, in: shown, confirming: currentSource)
            guard currentSource() else { return nil }
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: item.name,
                from: browser, in: window, connectedDraft: editorOrigin(draft, visit: origin, browser: browser),
                copyMessage: "Save a local draft of this Koofr file to edit in Traverse.", whileCurrent: currentSource)
        }
    }

    private func editorOrigin(_ draft: KoofrRESTEditorDraft, visit: Visit, browser: BrowserViewController) -> EditorConnectedDraft {
        let source = EditorOriginal(draft)
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.isActiveCommandPane && self.visit == visit && !browser.isReadOnlyFileSession
                && !ApplicationFileActivity.gate.isClosed
        }
        let ownsOriginal: @MainActor @Sendable () -> Bool = { [weak self] in
            ownsVisit() && self?.page?.showsOriginal(for: source.draft) == true
        }
        let available: @MainActor () -> Bool = { [weak self] in ownsOriginal() && self?.request == nil }
        let unavailable = "Open a local draft again from the Koofr folder containing the original."
        let original = EditorDraftOriginal(reference: .connectedOriginal(UUID()), name: draft.name, unavailable: unavailable,
            isAvailable: available, read: { [weak self] in
                guard let self, let shown = page, available() else { throw EditorComparisonLoadFailure.unavailable(unavailable) }
                let draft = source.draft
                return try await fileRequest("Checking the original Koofr file…", in: shown) { [session] in
                    try await session.checkEditorOriginal(draft, in: shown, confirming: ownsOriginal)
                }
            })
        let canPublish: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return available() && page?.canOfferFileCopies == true && copyHistoryDirectory != nil
        }
        let publication: EditorConnectedDraft.Publication? = if let page, page.canOfferFileCopies {
            .init(provider: .koofr, folderName: Self.folderTitle(for: page), isAvailable: canPublish,
                publish: { [weak self] contents, editor, suffix, current in
                    guard let self, canPublish() else { throw KoofrRESTFailure.changed }
                    return try await publishEditorCopy(contents, of: source.draft, editor: editor,
                        suggestedExtension: suffix, owningOriginal: ownsOriginal, whileCurrent: current)
                })
        } else { nil }
        let saveOriginal: EditorConnectedDraft.OriginalSave? = if draft.canSaveOriginal {
            originalEditorSave(source, isAvailable: available, ownsVisit: ownsVisit)
        } else { nil }
        return .init(providerName: "Koofr", original: original, publication: publication, originalSave: saveOriginal)
    }

    private func originalEditorSave(_ source: EditorOriginal, isAvailable: @escaping @MainActor () -> Bool,
                                    ownsVisit: @escaping @MainActor @Sendable () -> Bool) -> EditorConnectedDraft.OriginalSave {
        return .init(title: "Save Changes to Koofr…", isAvailable: { [weak self] in
            source.canSave && isAvailable() && self?.copyHistoryDirectory != nil
                && self?.page?.canSaveOriginal(from: source.draft) == true
        }, save: { [weak self] contents, editor, editorIsCurrent in
            let remembered = source.rememberedConfirmation
            source.resetConfirmation()
            guard let self, source.canSave, isAvailable(), let shown = page, shown.canSaveOriginal(from: source.draft),
                  let directory = copyHistoryDirectory
            else { throw KoofrRESTOriginalTextFailure.changed }
            let draft = source.draft
            let attempt = source.confirmationRevision
            let scope = OriginalSaveConfirmation(editor: ObjectIdentifier(editor), stopRevision: stopRevision)
            let editorStillCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak editor] in
                guard let self, let editor else { return false }
                return ownsVisit() && !Task.isCancelled && editorIsCurrent() && editor.isKeyWindow && editor.attachedSheet == nil
                    && stopRevision == scope.stopRevision && source.confirmationRevision == attempt
            }
            let current: @MainActor @Sendable () -> Bool = { [weak self] in editorStillCurrent() && self?.page?.id == shown.id }
            guard current() else { return nil }
            let skipsConfirmation = remembered == scope
            guard contents.encoded != draft.contents.encoded else {
                if skipsConfirmation { source.rememberedConfirmation = remembered }
                return KoofrRESTOriginalTextFailure.unchanged.userMessage
            }
            guard contents.encoded.count <= KoofrRESTSession.maximumEditorDraftBytes else {
                return KoofrRESTOriginalTextFailure.invalidText.userMessage
            }
            do { try await session.validateOriginalTextDraftForSave(draft, in: shown) }
            catch KoofrRESTOriginalTextFailure.changed {
                if current() { source.canSave = false }
                throw KoofrRESTOriginalTextFailure.changed
            }
            guard current(), isAvailable() else { return nil }
            let folder = shown.folderNames.last ?? "Primary Storage"
            let rememberNext: Bool
            if skipsConfirmation { rememberNext = true }
            else {
                guard let decision = try await confirmOriginalEditorSave(named: draft.name, in: folder, from: editor) else { return nil }
                rememberNext = decision
            }
            try Task.checkCancellation()
            guard source.canSave, isAvailable(), current() else { return nil }
            source.canSave = false
            let message = try await saveOriginalEditorText(contents, of: source, in: shown, state: directory,
                ownsVisit: ownsVisit, confirming: current)
            if rememberNext, source.canSave, editorStillCurrent(), page?.showsOriginal(for: source.draft) == true {
                source.rememberedConfirmation = scope
            }
            return message
        }, resetConfirmation: source.resetConfirmation)
    }

    private func confirmOriginalEditorSave(named name: String, in folder: String, from editor: NSWindow) async throws -> Bool? {
        let alert = NSAlert()
        alert.messageText = "Save changes to Koofr?"
        alert.informativeText = "Update the checked version of “\(name)” in “\(folder)”. Your draft stays open on this Mac."
        alert.addButton(withTitle: "Save Changes")
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Skip this confirmation for this draft"
        alert.suppressionButton?.state = .off
        alert.window.initialFirstResponder = cancel
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: editor)
        } onCancel: {
            Task { @MainActor in
                if alert.window.sheetParent === editor { editor.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        try Task.checkCancellation()
        guard response == .alertFirstButtonReturn else { return nil }
        return alert.suppressionButton?.state == .on
    }

    private func saveOriginalEditorText(_ contents: TextDocumentValue, of source: EditorOriginal,
        in shown: KoofrRESTFolderPage, state directory: URL, ownsVisit: @escaping @MainActor @Sendable () -> Bool,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        let draft = source.draft
        return try await fileRequest("Saving and checking the Koofr file…", in: shown, settling: true) { [self] in
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard current() else { throw KoofrRESTOriginalTextFailure.changed }
            let result: KoofrRESTOriginalTextSaveResult
            do {
                result = try await session.saveOriginalTextAdvancingDraft(contents, of: draft, in: shown,
                    history: .init(stateDirectory: directory), confirming: current)
            } catch let failure as KoofrRESTOriginalTextFailure {
                if failure == .awaitingReview { hasFileCopyActivity = true }
                return failure.userMessage
            }
            if let updated = result.refreshedPage, !closed {
                let canAdvance = current()
                lastPage = updated
                if ownsVisit() {
                    acceptedPageID = updated.id
                    hasCurrentStorageObservation = true
                    if canAdvance, let next = result.nextDraft {
                        source.draft = next
                        source.canSave = true
                    }
                    show(updated)
                }
            }
            return finishOriginalEditorSave(result.outcome, named: draft.name)
        }
    }

    private func finishOriginalEditorSave(_ outcome: KoofrRESTOriginalTextOutcome, named name: String) -> String {
        switch outcome {
        case .verified(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            let result = "Saved “\(name)” in Koofr."
            return retained ? result + " A record remains in Koofr Activity." : result
        case .conflict(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            return retained ? "Koofr refused the edit. Your draft and the local backup are available."
                : "Koofr refused the edit because the original changed. Your draft is still open."
        case .notSubmittedWithBackup:
            hasFileCopyActivity = true
            return "The edit stopped before upload. A local backup remains in Koofr Activity."
        case .needsReview:
            hasFileCopyActivity = true
            return "The upload is unconfirmed. Check Koofr Activity. Your draft is still open."
        }
    }

    private func publishEditorCopy(_ contents: TextDocumentValue, of draft: KoofrRESTEditorDraft,
        editor: NSWindow, suggestedExtension: String?, owningOriginal: @escaping @MainActor @Sendable () -> Bool,
        whileCurrent editorIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let shown = page, shown.canOfferFileCopies, copyHistoryDirectory != nil else { throw KoofrRESTFailure.changed }
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak editor] in
            guard let self, let editor else { return false }
            return owningOriginal() && page?.id == shown.id && editorIsCurrent() && !Task.isCancelled
                && editor.isKeyWindow && editor.attachedSheet == nil
        }
        guard current() else { return nil }
        guard contents.encoded.count <= KoofrRESTSession.maximumEditorDraftBytes else { throw KoofrRESTFileCopyFailure.unsupportedText }
        let file = draft.name as NSString
        let suffix = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggestion = file.deletingPathExtension + " Copy" + (suffix.isEmpty ? "" : "." + suffix)
        let original = draft.name
        let initial = KoofrRESTSession.acceptsTextCopyName(suggestion, differingFrom: original) ? suggestion : ""
        let form = NativeTextInputSheet(title: "Publish a New Koofr Copy", confirmTitle: "Publish Copy",
            message: "Publish the current editor text under an unused name in \(Self.folderTitle(for: shown)).",
            initial: initial, fieldLabel: "File name and extension") {
                KoofrRESTSession.acceptsTextCopyName($0, differingFrom: original) ? nil : "Enter a different, valid Koofr file name."
            }
        guard let name = await form.choose(in: editor) else { return nil }
        if form.isReturningKeyFocus { editor.makeKeyAndOrderFront(nil) }
        guard current() else { return nil }
        return try await publishNamedEditorCopy(contents, named: name, of: draft, in: shown, whileCurrent: current)
    }

    func publishNamedEditorCopy(_ contents: TextDocumentValue, named name: String, of draft: KoofrRESTEditorDraft,
                                in shown: KoofrRESTFolderPage,
                                whileCurrent current: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        guard let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              !ApplicationFileActivity.gate.isClosed, current(), shown.canOfferFileCopies,
              let directory = copyHistoryDirectory, let visit else {
            throw KoofrRESTFailure.changed
        }
        return try await fileRequest("Publishing and verifying the Koofr copy…", in: shown, settling: true) { [self] in
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard current() else { throw KoofrRESTFailure.changed }
            let outcome = try await session.publishTextCopy(contents, named: name, of: draft, in: shown,
                history: .init(stateDirectory: directory), confirming: current)
            let message = await finishFileCopy(outcome, in: shown, title: "Published", name: name)
            if self.visit == visit { notice = message }
            return message
        }
    }

    private func fileRequest<Value: Sendable>(_ caption: String, in shown: KoofrRESTFolderPage, settling: Bool = false,
        _ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        guard request == nil, self.page?.id == shown.id, let visit, currentBrowser != nil else { throw KoofrRESTFailure.changed }
        activityRead?.task.cancel()
        let pending = CloudDraftRead(work)
        request = pending.drain
        setRootActionCaption(caption)
        defer {
            request = nil
            rootActionCaption = nil
            if !closed, self.visit == visit { currentBrowser?.renderKoofrStatus() }
            else if !closed { serviceVisit() }
        }
        let value = try await pending.result(deliveringSettlement: settling)
        guard settling || (self.visit == visit && currentBrowser != nil) else { throw KoofrRESTFailure.changed }
        return value
    }

    @objc func uploadFile() { _ = requestFileUpload() }

    @objc func pasteLocalCopy() {
        guard canPasteLocalFile, let browser = currentBrowser, let page else { return }
        guard let offer = browser.captureLocalCopyOffer(upTo: page.maximumUploadFiles) else {
            notice = page.maximumUploadFiles == 1 ? "Copy one local file to upload here." : "Copy up to eight local files to upload here."
            browser.renderKoofrStatus()
            return
        }
        _ = requestFileUpload(offer)
    }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, on pageID: UUID) -> Bool {
        guard page?.id == pageID, canReceiveLocalPaneFiles(offer.urls.count), offer.isCurrent else { return false }
        return requestFileUpload(offer)
    }

    var transferProviderID: String { "koofr:\(root.connectionID.uuidString)" }
    var transferProviderName: String { "Koofr" }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderKoofrStatus()
    }

    func canExportSelectedItems() -> RemoteTransferDescriptor? {
        guard let shown = page else { return nil }
        let items = listing.selectedSourceIndices.compactMap { shown.items.indices.contains($0) ? shown.items[$0] : nil }
            .filter { $0.canOfferDownload }
        guard !items.isEmpty else { return nil }
        return RemoteTransferDescriptor(providerName: transferProviderName, itemCount: items.count, includesFolders: false)
    }

    func exportSelectedItems(into jobID: UUID, progress: @escaping @MainActor (String) -> Void) async throws -> [URL] {
        guard let shown = page else { return [] }
        let items = listing.selectedSourceIndices.compactMap { shown.items.indices.contains($0) ? shown.items[$0] : nil }
            .filter { $0.canOfferDownload }
        var staged: [URL] = []
        let current: @MainActor @Sendable () -> Bool = { [weak self] in self?.page?.id == shown.id }
        for item in items {
            progress("Staging “\(item.name)” from Koofr…")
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
        guard !urls.isEmpty, canReceiveLocalFile else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        guard requestFileUpload(offer, fromStagedTransfer: true) else { return false }
        let activeTask = request
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    private func requestFileUpload(_ copyOffer: BrowserLocalCopyOffer? = nil, fromStagedTransfer: Bool = false) -> Bool {
        runFileAction("Preparing a Koofr upload…", permission: .file, fromStagedTransfer: fromStagedTransfer) { [weak self] browser, window, shown, directory, history, current in
            guard let self else { return nil }
            try copyOffer?.requireCurrent()
            let files: [URL]?
            if let copyOffer {
                files = copyOffer.urls
            } else {
                #if DEBUG
                if browser.isControlledVerification, let uploadSourceForVerification { files = uploadSourceForVerification().map { [$0] } }
                else { files = await Self.chooseUploadFiles(in: window, maximum: shown.maximumUploadFiles) }
                #else
                files = await Self.chooseUploadFiles(in: window, maximum: shown.maximumUploadFiles)
                #endif
            }
            guard let files, let chosen = files.first, current() else { return nil }
            guard files.count <= shown.maximumUploadFiles else {
                return shown.maximumUploadFiles == 1 ? "Choose one local file to upload here." : "Choose up to eight local files to upload here."
            }
            let roots = browser.chosenCloudRoots
            let sources = try await CloudUploadPresentation.observe(files, from: copyOffer, in: browser, excluding: roots, whileCurrent: current) {
                file, roots, access, observed, row in
                try await KoofrRESTUploadSelection.observe(file, excluding: roots, retaining: access, matching: observed,
                    listedRow: row, allowingLargerSingleFile: files.count == 1)
            }
            if sources.count > 1 {
                return try await uploadGroup(sources, files: files, offer: copyOffer, excluding: roots, in: shown,
                    browser: browser, window: window, directory: directory, history: history, current: current)
            }
            guard let source = sources.first, current() else { return nil }
            let suggested = KoofrRESTSession.acceptsNewFileName(source.name) ? source.name : "Uploaded File"
            let hasConflict = shown.items.contains { $0.name.caseInsensitiveCompare(suggested) == .orderedSame }
            let reviewed = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: suggested,
                title: "Upload File to Koofr",
                detail: "Save a new file in \(Self.folderTitle(for: shown)). Existing files stay in place.",
                fieldLabel: "Name in Koofr",
                confirmTitle: "Upload Copy",
                in: browser,
                window: window,
                connectionKey: connectionPreferenceKey,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid Koofr filename.",
                acceptsName: KoofrRESTSession.acceptsNewFileName
            )
            guard let name = reviewed else { return nil }
            try copyOffer?.requireCurrent()
            return try await sendUpload(source, to: name, original: chosen, roots: roots, browser: browser,
                in: shown, directory: directory, history: history, current: { current() && copyOffer?.isCurrent != false })
        }
    }

    private static func folderTitle(for shown: KoofrRESTFolderPage) -> String {
        (["Primary Storage"] + shown.folderNames).joined(separator: " › ")
    }

    private static func chooseUploadFiles(in window: NSWindow, maximum: Int) async -> [URL]? {
        let message = maximum == 1 ? "Choose one local file up to 16 MiB."
            : "Choose one local file up to 16 MiB, or up to eight local files of up to 4 MiB each."
        return await ResidentFileChooser.chooseFiles(in: window, prompt: "Review Upload",
            message: message, allowsMultiple: maximum > 1)
    }

    private func uploadGroup(_ sources: [KoofrRESTUploadSelection], files: [URL], offer: BrowserLocalCopyOffer?,
        excluding roots: [URL], in shown: KoofrRESTFolderPage, browser: BrowserViewController, window: NSWindow,
        directory: URL, history: KoofrRESTFileCopyHistory, current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canSubmit: @MainActor @Sendable () -> Bool = { [weak browser] in
            guard let browser else { return false }
            return current() && offer?.isCurrent != false
                && files.allSatisfy { !KnownCloudLocation.contains($0, including: roots + browser.chosenCloudRoots) }
        }
        guard canSubmit(), await CloudUploadPresentation.review(sources.map(\.name), bytes: sources.map(\.byteCount),
            destination: "Koofr Primary Storage", in: browser, window: window,
            connectionKey: connectionPreferenceKey), canSubmit() else { return nil }
        try await AppStoragePreparation.owner(for: directory).prepare()
        guard canSubmit() else { return nil }
        setRootActionCaption("Uploading and verifying Koofr files…")
        let report = try await session.uploadFileCopies(sources, in: shown, excluding: Array(Set(roots + browser.chosenCloudRoots)),
            history: history, reporting: { [weak self] completed, total in
                guard let self, canSubmit() else { return }
                transferProgress = .init(completed: completed, total: total)
                currentBrowser?.renderKoofrStatus()
            }, confirming: canSubmit)
        let feedback = CloudUploadPresentation.message(for: report, reviewName: "Koofr Activity")
        hasFileCopyActivity = hasFileCopyActivity || feedback.review
        if report.verified > 0, !Task.isCancelled, current(), let updated = try? await session.refresh(shown), current() {
            lastPage = updated
            acceptedPageID = updated.id
            hasCurrentStorageObservation = true
            show(updated)
        }
        return feedback.message
    }

    private func sendUpload(_ source: KoofrRESTUploadSelection, to name: String, original: URL, roots: [URL],
        browser: BrowserViewController, in shown: KoofrRESTFolderPage, directory: URL, history: KoofrRESTFileCopyHistory,
        current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        let canSubmit: @MainActor @Sendable () -> Bool = { [weak browser] in
            guard let browser else { return false }
            return current() && !KnownCloudLocation.contains(original, including: roots + browser.chosenCloudRoots)
        }
        guard canSubmit() else { return nil }
        try await AppStoragePreparation.owner(for: directory).prepare()
        guard canSubmit() else { return nil }
        setRootActionCaption("Uploading and verifying the Koofr file…")
        let outcome = try await session.uploadFileCopy(source, named: name, in: shown,
            excluding: Array(Set(roots + browser.chosenCloudRoots)), history: history,
            reportingReadback: { [weak self] received, total in
                guard let self, canSubmit() else { return }
                transferProgress = .init(completed: received, total: total)
                setRootActionCaption("Verifying the Koofr copy · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))")
            }, confirming: canSubmit)
        return await finishFileCopy(outcome, in: shown, title: "Uploaded", name: name)
    }

    private func finishFileCopy(_ outcome: KoofrRESTFileCopyOutcome, in shown: KoofrRESTFolderPage, title: String,
        name: String, folder: Bool = false, refreshingIf current: @MainActor () -> Bool = { true }) async -> String {
        switch outcome {
        case .verified(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            if current(), let updated = try? await session.refresh(shown), !closed {
                let showUpdate = current() && visit?.folder == location(of: updated)
                lastPage = updated
                if showUpdate {
                    acceptedPageID = updated.id
                    hasCurrentStorageObservation = true
                    show(updated)
                }
            }
            let result = "\(title) “\(name)” in Koofr."
            return retained ? result + " A record remains in Koofr Activity." : result
        case .nameInUse(let retained):
            hasFileCopyActivity = hasFileCopyActivity || retained
            return KoofrRESTFileCopyFailure.nameInUse.userMessage
        case .notSubmitted:
            hasFileCopyActivity = true
            return "The request stopped before submission. A local record remains in Koofr Activity."
        case .needsReview:
            hasFileCopyActivity = true
            return folder ? "The folder was not confirmed. Open Koofr Activity to check it."
                : "The file was not confirmed. Open Koofr Activity to check it."
        }
    }

    private let inlineRename = RemoteInlineRenameController()

    var canShowProperties: Bool { selectedListedItem != nil }

    private var selectedListedItem: KoofrRESTListedItem? {
        guard let shown = page, let idx = listing.selectedSourceIndex, shown.items.indices.contains(idx) else { return nil }
        return shown.items[idx]
    }

    @objc func showProperties() {
        guard let item = selectedListedItem, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = item.name
        var facts: [String] = [item.isFolder ? "Koofr folder" : "Koofr file"]
        if let bytes = item.byteCount { facts.append(FileSizeText.string(bytes)) }
        if let ms = item.modifiedMilliseconds {
            facts.append(Date(timeIntervalSince1970: Double(ms) / 1000.0).formatted(date: .abbreviated, time: .shortened))
        }
        alert.informativeText = facts.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    @objc func quickLookSelection() {
        guard let item = selectedDownload, let shown = page, let browser = currentBrowser else { return }
        if browser.quickLook.isActive {
            browser.quickLook.endSession()
            return
        }
        let key = "koofr:\(root.connectionID.uuidString):\(item.id.uuidString):\(item.modifiedMilliseconds ?? 0)"
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedDownload?.id == item.id
        }
        runFileAction("Preparing Quick Look for “\(item.name)”…", permission: .read) { [weak self, weak browser] _, _, shown, _, _, current in
            guard let self, let browser, remainsSelected() else { return nil }
            let url = try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: item.name) { [session] in
                try await session.readPreviewBytes(id: item.id, in: shown, confirming: current)
            }
            guard current() else { return nil }
            browser.quickLook.previewStagedURL(url)
            return nil
        }
    }

    @objc func renameSelectedFile() {
        guard canRenameFile, let browser = currentBrowser, let shown = page, let item = selectedDownload else { return }
        let remainsSelected = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == shown.id && self?.selectedDownload?.id == item.id
        }
        runFileAction("Renaming the Koofr file…", permission: .rename) { [weak self] _, window, shown, directory, _, current in
            guard let self, remainsSelected() else { return nil }
            let mayRename: @MainActor @Sendable () -> Bool = { current() && remainsSelected() }
            let name: String?
            if !browser.isControlledVerification, table.selectedRow >= 0 {
                let proposed = await inlineRename.prompt(in: table, row: table.selectedRow, currentName: item.name, isFolder: false)
                if let proposed, shown.acceptsFileRenameName(proposed, differingFrom: item.name), !shown.showsName(proposed) {
                    name = proposed
                } else {
                    name = nil
                }
            } else {
                let folder = shown.folderNames.joined(separator: " › ")
                let message = folder.isEmpty ? "Choose an unused name in Koofr." : "Choose an unused name in “\(folder)”."
                let form = NativeTextInputSheet(title: "Rename File", confirmTitle: "Rename",
                    message: message, initial: item.name, fieldLabel: "Filename",
                    validate: {
                        guard shown.acceptsFileRenameName($0, differingFrom: item.name) else {
                            return "Enter a different, valid filename."
                        }
                        return shown.showsName($0) ? KoofrRESTFileRenameFailure.nameInUse.userMessage : nil
                    })
                let chosen = await form.choose(in: window)
                if form.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                name = chosen
            }
            guard let name else { return nil }
            guard mayRename() else { return nil }
            try await AppStoragePreparation.owner(for: directory).prepare()
            guard mayRename() else { return nil }
            let history = KoofrRESTFileRenameHistory(stateDirectory: directory)
            setRootActionCaption("Renaming and verifying the Koofr file…")
            let outcome = try await session.renameFile(id: item.id, to: name, in: shown, history: history, confirming: mayRename)
            switch outcome {
            case .verified(let retained):
                hasFileCopyActivity = hasFileCopyActivity || retained
                if current(), let updated = try? await session.refresh(shown) {
                    lastPage = updated
                    if visit?.folder == location(of: updated), currentBrowser != nil {
                        acceptedPageID = updated.id
                        hasCurrentStorageObservation = true
                        show(updated)
                    }
                }
                return retained ? "Renamed “\(name)”. A record remains in Koofr Activity." : "Renamed “\(name)” in Koofr."
            case .conflict(let retained):
                hasFileCopyActivity = hasFileCopyActivity || retained
                return retained ? "Koofr declined the rename. A record remains in Koofr Activity."
                    : "Koofr declined the rename. The original still uses its previous name."
            case .notSubmitted:
                hasFileCopyActivity = true
                return "The rename stopped before submission. A record remains in Koofr Activity."
            case .needsReview:
                hasFileCopyActivity = true
                return "The rename is unconfirmed. Check its result in Koofr Activity."
            }
        }
    }

    private enum ActivityEntry {
        case copy(KoofrRESTFileCopyReview)
        case original(KoofrRESTOriginalTextReview)
        case rename(KoofrRESTFileRenameReview)

        var name: String {
            switch self {
            case .copy(let record): record.createsFolder ? "New Folder · " + record.displayName : record.displayName
            case .original(let record): "Text Save · " + record.displayName
            case .rename(let record):
                if let target = record.moveDestination {
                    "Move · \(record.originalName) · \(Self.path(record.folderNames)) → \(Self.path(target))"
                } else {
                    (["Rename · \(record.originalName) → \(record.newName)"] + record.folderNames).joined(separator: " › ")
                }
            }
        }

        private static func path(_ folder: [String]) -> String { (["Primary Storage"] + folder).joined(separator: " › ") }
    }

    private struct ActivityReport {
        let copies: [KoofrRESTFileCopyReview]?
        let originals: [KoofrRESTOriginalTextReview]?
        let renames: [KoofrRESTFileRenameReview]?

        var isPartial: Bool { copies == nil || originals == nil || renames == nil }
        var records: [ActivityEntry] {
            (copies ?? []).map(ActivityEntry.copy) + (originals ?? []).map(ActivityEntry.original)
                + (renames ?? []).map(ActivityEntry.rename)
        }
        var hasRecords: Bool { copies?.isEmpty == false || originals?.isEmpty == false || renames?.isEmpty == false }
    }

    private func readActivity(in shown: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        textHistory: KoofrRESTOriginalTextHistory, renameHistory: KoofrRESTFileRenameHistory) async throws -> ActivityReport {
        let copies: [KoofrRESTFileCopyReview]?
        do { copies = try await session.pendingFileCopies(in: shown, history: history) }
        catch KoofrRESTFileCopyFailure.activityUnavailable { copies = nil }
        let originals: [KoofrRESTOriginalTextReview]?
        do { originals = try await session.pendingOriginalTextSaves(in: shown, history: textHistory) }
        catch KoofrRESTOriginalTextFailure.activityUnavailable { originals = nil }
        let renames: [KoofrRESTFileRenameReview]?
        do { renames = try await session.pendingFileRenames(in: shown, history: renameHistory) }
        catch KoofrRESTFileRenameFailure.activityUnavailable { renames = nil }
        try Task.checkCancellation()
        return .init(copies: copies, originals: originals, renames: renames)
    }

    func checkLocalActivity() {
        guard request == nil, let shown = page, let origin = visit,
              let browser = currentBrowser, let directory = copyHistoryDirectory, !ApplicationFileActivity.gate.isClosed else { return }
        let previous = activityRead?.task
        previous?.cancel()
        let id = UUID()
        let task = Task { [weak self, weak browser] in
            defer {
                if let self, activityRead?.id == id {
                    activityRead = nil
                    currentBrowser?.renderKoofrStatus()
                }
            }
            await previous?.value
            guard let self, let browser, !Task.isCancelled, visit == origin,
                  currentBrowser === browser, page?.id == shown.id, request == nil else { return }
            let report = try? await readActivity(in: shown, history: .init(stateDirectory: directory),
                textHistory: .init(stateDirectory: directory), renameHistory: .init(stateDirectory: directory))
            guard let report, !Task.isCancelled, activityRead?.id == id, visit == origin, currentBrowser === browser,
                  page?.id == shown.id, copyHistoryDirectory == directory, request == nil, !ApplicationFileActivity.gate.isClosed else { return }
            hasFileCopyActivity = report.hasRecords
            activityUnavailable = report.isPartial
            if !report.isPartial, notice == Self.activityUnavailableMessage { notice = nil }
        }
        activityRead = (id, task)
    }

    @objc func reviewFileCopies() {
        runFileAction("Opening Koofr Activity…", permission: .read) { [weak self] browser, window, shown, directory, history, current in
            guard let self else { return nil }
            let textHistory = KoofrRESTOriginalTextHistory(stateDirectory: directory)
            let renameHistory = KoofrRESTFileRenameHistory(stateDirectory: directory)
            let report = try await readActivity(in: shown, history: history, textHistory: textHistory, renameHistory: renameHistory)
            guard current() else { return nil }
            let records = report.records
            hasFileCopyActivity = report.hasRecords
            activityUnavailable = report.isPartial
            guard !records.isEmpty else {
                return report.isPartial ? Self.activityUnavailableMessage : "There are no locally recorded Koofr requests."
            }
            let firstBackup = report.copies?.count ?? 0
            let choices = IndexSet(integersIn: firstBackup..<(firstBackup + (report.originals?.count ?? 0)))
            let choice = await chooseActivityRecord(records, withBackups: choices,
                hasFolders: report.copies?.contains(where: \.createsFolder) == true, partiallyAvailable: report.isPartial, in: window)
            guard let choice, records.indices.contains(choice.index), current() else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                return try await checkActivityRecord(record, in: shown, history: history, textHistory: textHistory,
                    renameHistory: renameHistory, confirming: current)
            case .saveBackup:
                guard case .original(let review) = record else { return nil }
                let contents = try await session.originalTextBackup(review, in: shown, history: textHistory)
                guard current() else { return nil }
                let snapshot = NativeTextSnapshotController(contents: contents, filename: review.name, title: review.name + " — Local Backup",
                    location: nil, status: "Read-only local backup · Koofr", settings: browser.settings)
                backupWindows[snapshot.id] = snapshot
                snapshot.didClose = { [weak self] id in self?.backupWindows[id] = nil }
                snapshot.show(visible: !browser.isControlledVerification)
                return "Opened the local backup."
            case .clear:
                guard await confirmClearingActivity(in: window), current() else { return nil }
                switch record {
                case .copy(let copy):
                    try await session.clearFileCopyRecord(copy, in: shown, history: history, confirming: current)
                case .original(let review):
                    try await session.clearOriginalTextSave(review, in: shown, history: textHistory, confirming: current)
                case .rename(let review):
                    try await session.clearFileRenameRecord(review, in: shown, history: renameHistory, confirming: current)
                }
                hasFileCopyActivity = records.count > 1
                return "Cleared the local Koofr record."
            }
        }
    }

    private func chooseActivityRecord(_ records: [ActivityEntry], withBackups backups: IndexSet, hasFolders: Bool,
        partiallyAvailable: Bool, in window: NSWindow) async -> (index: Int, action: CloudActivitySheet.BackupAction)? {
        let message = partiallyAvailable ? Self.activityUnavailableMessage
            : "Check the current item at the recorded location or clear its record from this Mac."
        let names = records.map(\.name)
        if !backups.isEmpty {
            return await CloudActivitySheet.chooseWithBackup(title: "Koofr Activity", names: names, message: message,
                checkTitle: "Check Result", backupTitle: "Open Local Backup", backupIndices: backups, in: window)
        }
        guard let chosen = await CloudActivitySheet.choose(title: "Koofr Activity", names: names,
            message: message, checkTitle: hasFolders ? "Check Name" : "Check File", in: window) else { return nil }
        return (chosen.index, chosen.action == .check ? .check : .clear)
    }

    private func checkActivityRecord(_ entry: ActivityEntry, in shown: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        textHistory: KoofrRESTOriginalTextHistory, renameHistory: KoofrRESTFileRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String {
        setRootActionCaption("Checking the recorded Koofr item…")
        switch entry {
        case .copy(let record):
            let result = try await session.checkFileCopy(record, in: shown, history: history, confirming: current)
            return switch result {
            case .matches: "The current Koofr file matches the recorded copy."
            case .folderVisible: "A folder currently uses the recorded name in Koofr."
            case .missing: record.createsFolder ? "Koofr has no folder at the recorded name." : "Koofr has no file at the recorded name."
            case .different: record.createsFolder ? "A different item uses the recorded name."
                : "The current item in Koofr differs from the recorded copy."
            }
        case .original(let review):
            let state = try await session.checkOriginalTextSave(review, in: shown, history: textHistory, confirming: current)
            return switch state {
            case .matchesSavedText: "The current Koofr file matches the submitted text."
            case .matchesPreviousText: "The current Koofr file matches the previous text."
            case .different: "The current Koofr text differs from both saved versions."
            case .unavailable: "Traverse couldn’t check the current text in Koofr."
            }
        case .rename(let review):
            let state = try await session.checkFileRename(review, in: shown, history: renameHistory, confirming: current)
            return switch state {
            case .originalName: review.moveDestination != nil ? "The checked file is still in its original folder."
                : "The checked file still uses its previous name."
            case .newName: review.moveDestination != nil ? "The checked file is in the destination folder."
                : "The checked file is present under the new name."
            case .different: review.moveDestination != nil ? "Koofr’s current files differ from the recorded move."
                : "Koofr’s current files differ from the recorded rename."
            }
        }
    }

    private func confirmClearingActivity(in window: NSWindow) async -> Bool {
        let confirm = NSAlert()
        confirm.messageText = "Clear the local Koofr record?"
        confirm.informativeText = "Remove this review and any local backup from this Mac. The file in Koofr stays where it is."
        confirm.addButton(withTitle: "Clear Local Record")
        confirm.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let choice = await withTaskCancellationHandler { await confirm.beginSheetModal(for: window) } onCancel: {
            Task { @MainActor in
                if confirm.window.sheetParent === window { window.endSheet(confirm.window, returnCode: .cancel) }
            }
        }
        return choice == .alertFirstButtonReturn
    }

    private enum FileActionPermission { case read, file, emptyFile, folder, rename, move }

    @discardableResult private func runFileAction(_ caption: String, permission: FileActionPermission,
        fromStagedTransfer: Bool = false,
        _ work: @escaping @MainActor (BrowserViewController, NSWindow, KoofrRESTFolderPage, URL, KoofrRESTFileCopyHistory,
            @escaping @MainActor @Sendable () -> Bool) async throws -> String?) -> Bool {
        let available = switch permission {
        case .read: canReviewFileCopies
        case .file: fromStagedTransfer ? canReceiveLocalFile : canCreateFiles
        case .emptyFile: canCreateEmptyFile
        case .folder: canCreateFolder
        case .rename: canRenameFile
        case .move: canMoveToKoofrPane
        }
        guard available, let browser = currentBrowser,
              let origin = visit, let shown = page, let directory = copyHistoryDirectory,
              let window = browser.viewIfLoaded?.window else { return false }
        let history = KoofrRESTFileCopyHistory(stateDirectory: directory)
        let current: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window, self.visit == origin, self.currentBrowser === browser,
                  browser.isActiveCommandPane, permission == .read || !browser.isReadOnlyFileSession,
                  browser.viewIfLoaded?.window === window, window.attachedSheet == nil,
                  (fromStagedTransfer || window.isKeyWindow || browser.isControlledVerification), self.page?.id == shown.id else { return false }
            return !Task.isCancelled && !ApplicationFileActivity.gate.isClosed
        }
        activityRead?.task.cancel()
        notice = nil
        rootActionCaption = caption
        request = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            var message: String?
            defer {
                request = nil
                rootActionCaption = nil
                transferProgress = nil
                if !closed, visit == origin, let browser = currentBrowser {
                    notice = message
                    browser.renderKoofrStatus()
                } else if !closed { serviceVisit() }
            }
            guard let browser, let window, current() else { return }
            do { message = try await work(browser, window, shown, directory, history, current) }
            catch is CancellationError { message = "The Koofr request was stopped." }
            catch let issue as BrowserLocalCopyOffer.Changed { message = issue.message }
            catch {
                if error as? KoofrRESTFileCopyFailure == .awaitingReview
                    || error as? KoofrRESTFileRenameFailure == .awaitingReview { hasFileCopyActivity = true }
                message = (error as? KoofrRESTOriginalTextFailure)?.userMessage
                    ?? (error as? KoofrRESTFileRenameFailure)?.userMessage
                    ?? (error as? KoofrRESTFileCopyFailure)?.userMessage ?? (error as? KoofrRESTFailure)?.userMessage
                    ?? "Traverse couldn’t prepare the Koofr request."
            }
        }
        browser.renderKoofrStatus()
        return true
    }

    private func setRootActionCaption(_ caption: String) {
        rootActionCaption = caption
        currentBrowser?.renderKoofrStatus()
    }

    private func menu() -> NSMenu? {
        guard currentBrowser?.isActiveCommandPane == true else { return nil }
        let menu = NSMenu()
        if canOpenSelection { menu.addItem(BrowserMenus.item("Open Folder", #selector(activateSelection), target: self)) }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canDownloadSelection { menu.addItem(BrowserMenus.item("Download from Koofr…", #selector(downloadSelection), target: self)) }
        if canDownloadFolder { menu.addItem(BrowserMenus.item("Download Folder from Koofr…", #selector(downloadFolderSelection), target: self)) }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToKoofrPane { menu.addItem(BrowserMenus.item("Copy to Koofr Pane…", #selector(copyToKoofrPane), target: self)) }
        if canMoveToKoofrPane { menu.addItem(BrowserMenus.item("Move to Koofr Pane…", #selector(moveToKoofrPane), target: self)) }
        if canDuplicateFile { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateSelectedFile), target: self)) }
        if canRenameFile { menu.addItem(BrowserMenus.item("Rename…", #selector(renameSelectedFile), target: self)) }
        if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
        if canCreateEmptyFile {
            menu.addItem(BrowserMenus.item(FilenamePrompt.newFileTitle + "…", #selector(createEmptyFile), target: self))
        }
        if canCreateFiles {
            menu.addItem(BrowserMenus.item(uploadCommandTitle, #selector(uploadFile), target: self))
            if canPasteLocalFile { menu.addItem(BrowserMenus.item("Paste", #selector(pasteLocalCopy), target: self)) }
        }
        if canReviewFileCopies { menu.addItem(BrowserMenus.item("Koofr Activity…", #selector(reviewFileCopies), target: self)) }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
        return menu.items.isEmpty ? nil : menu
    }

    private var connectionPreferenceKey: String {
        "koofr:\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: "Koofr",
            providerMark: .webDAV(.koofr),
            settings: browser.settings,
            in: window
        )
    }

    private func location(of page: KoofrRESTFolderPage) -> KoofrFolderLocation {
        .init(connectionID: root.connectionID, folderNames: page.folderNames)
    }

    private func serviceVisit() {
        guard let visit, let browser = currentBrowser else { return }
        if request == nil, acceptedPageID == lastPage.id, location(of: lastPage) == visit.folder {
            show(lastPage)
        } else {
            listing.clear(whileLoading: .koofrAPI(visit.folder))
            if request == nil { reopen(visit.folder) }
        }
        browser.renderKoofrStatus()
    }

    private func reopen(_ location: KoofrFolderLocation) {
        let source = lastPage
        read { [session] in try await session.reopen(location.folderNames, from: source) }
    }

    private func show(_ page: KoofrRESTFolderPage) {
        let rows: [CloudFileListingView.Row] = page.items.map { item in
            let date = item.modifiedMilliseconds.flatMap { value in
                value <= 253_402_300_799_999 ? Date(timeIntervalSince1970: Double(value) / 1000) : nil
            }
            return .init(name: item.name, isFolder: item.isFolder, byteCount: item.byteCount, modifiedAt: date)
        }
        listing.show(rows, in: .koofrAPI(location(of: page)))
        checkLocalActivity()
    }

    private func read(navigatingIf selected: (@MainActor () -> Bool)? = nil,
                      _ work: @escaping @Sendable () async throws -> KoofrRESTFolderPage) {
        guard request == nil, let origin = visit, let browser = currentBrowser,
              !ApplicationFileActivity.gate.isClosed else { return }
        activityRead?.task.cancel()
        failure = nil
        notice = nil
        hasCurrentStorageObservation = false
        request = Task { [weak self] in
            let result: Result<KoofrRESTFolderPage, any Error>
            do { result = .success(try await work()) } catch { result = .failure(error) }
            guard let self else { return }
            request = nil
            guard !closed else { return }
            let onOrigin = visit == origin && currentBrowser != nil && !ApplicationFileActivity.gate.isClosed
            let mayNavigate = onOrigin && !Task.isCancelled && selected?() == true
            if case .success(let updated) = result { lastPage = updated }
            guard onOrigin, let browser = currentBrowser else { serviceVisit(); return }
            if Task.isCancelled {
                failure = "The Koofr request was stopped."
                if acceptedPageID != lastPage.id { listing.clear(whileLoading: .koofrAPI(origin.folder)) }
            } else {
                switch result {
                case .success(let updated) where mayNavigate:
                    acceptedPageID = updated.id
                    hasCurrentStorageObservation = true
                    browser.navigate(to: .koofrAPI(location(of: updated)))
                    return
                case .success(let updated) where location(of: updated) == origin.folder:
                    acceptedPageID = updated.id
                    hasCurrentStorageObservation = true
                    show(updated)
                case .success:
                    serviceVisit()
                    return
                case .failure(is CancellationError):
                    failure = "The Koofr request was stopped."
                case .failure(let error):
                    failure = (error as? KoofrRESTFailure)?.userMessage ?? "Could not read the Koofr folder."
                }
            }
            browser.renderKoofrStatus()
        }
        browser.renderKoofrStatus()
    }
}

@MainActor extension BrowserViewController {
    @objc func downloadKoofrSelection(_ sender: Any?) { currentKoofrAPITab?.downloadSelection() }
    @objc func downloadKoofrFolderSelection(_ sender: Any?) { currentKoofrAPITab?.downloadFolderSelection() }
    @objc func copyKoofrToKoofrPane(_ sender: Any?) { currentKoofrAPITab?.copyToKoofrPane() }
    @objc func moveKoofrToKoofrPane(_ sender: Any?) { currentKoofrAPITab?.moveToKoofrPane() }
    @objc func uploadKoofrFile(_ sender: Any?) { currentKoofrAPITab?.uploadFile() }
    @objc func reviewKoofrFileCopies(_ sender: Any?) { currentKoofrAPITab?.reviewFileCopies() }

    func savedKoofrAPIMenu(_ shortcut: KoofrRESTSavedConnection.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open Koofr", open: #selector(openSavedKoofrAPI(_:)),
            manage: #selector(manageSavedKoofrAPI(_:)), enabled: canAddNetworkConnection)
    }

    @objc private func openSavedKoofrAPI(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? KoofrRESTSavedConnection.SavedShortcut else { return }
        _ = ApplicationKoofrAPI.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageSavedKoofrAPI(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? KoofrRESTSavedConnection.SavedShortcut else { return }
        ApplicationKoofrAPI.shared.manage(shortcut, from: self)
    }

    func installKoofrAPITab(_ owner: KoofrAPITabController, nickname: String?) -> Bool {
        installCloudTab(location: .koofrAPI(owner.root), nickname: nickname) { koofrAPITabs[$0] = owner }
    }

    func loadKoofrAPILocation(_ location: KoofrFolderLocation) {
        let owner = currentKoofrAPITab.flatMap { $0.isConnected && $0.root.connectionID == location.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: koofrAPIHost) { renderKoofrStatus() }
        owner?.attach(to: self, location: location)
    }

    func updateKoofrBreadcrumbs() -> Bool {
        guard case .koofrAPI(let folder) = location else { return false }
        let parts = (0...folder.folderNames.count).map { count in
            KoofrFolderLocation(connectionID: folder.connectionID, folderNames: Array(folder.folderNames.prefix(count)))
        }
        applyCloudBreadcrumbs(stops: parts.map { .koofrAPI($0) }, titles: parts.map(\.name),
            rootImage: BrowserProviderMark.webDAV(.koofr).image(maximumSize: 15))
        return true
    }

    func renderKoofrStatus() {
        guard isKoofrAPILocation else { return }
        let owner = currentKoofrAPITab
        let busy = owner?.isLoading == true
        let showsActivity = owner?.page != nil
        let activityUnavailable = showsActivity && owner?.activityUnavailable == true
        let caption: String
        if owner?.isConnected != true { caption = "Koofr API is disconnected." }
        else if busy { caption = owner?.busyCaption ?? "Reading the Koofr folder…" }
        else if let failure = owner?.failure { caption = failure }
        else if let notice = owner?.notice { caption = notice }
        else if let owner, owner.page != nil { caption = owner.listing.statusDetails.joined(separator: " · ") }
        else { caption = "Refresh to read this Koofr folder." }
        status.stringValue = caption
        status.toolTip = caption
        loadingIndicator.show(busy, delayingFor: sessionID)
        let action: StatusContextAction? = if busy {
            currentStatusAction(title: "Stop", description: owner?.stopDescription ?? "Stop the Koofr request") {
                $0.currentKoofrAPITab?.stop()
            }
        } else if showsActivity, owner?.hasFileCopyActivity == true {
            currentStatusAction(title: "Koofr Activity…", description: "Check unconfirmed Koofr requests") {
                $0.currentKoofrAPITab?.reviewFileCopies()
            }
        } else if activityUnavailable {
            currentStatusAction(title: "Check Again", description: "Check this Mac’s Koofr records") {
                if let tab = $0.currentKoofrAPITab, !tab.isCheckingActivity { tab.checkLocalActivity() }
            }
        } else if owner?.isConnected == true {
            currentStatusAction(title: "Refresh", description: "Refresh the Koofr folder") { $0.currentKoofrAPITab?.refresh() }
        } else { nil }
        var context = owner?.page.map { "Koofr API · " + $0.accountDisplayName } ?? "Koofr API"
        if activityUnavailable { context += " · " + KoofrAPITabController.activityUnavailableMessage }
        showStatusContext(context, action: action, progress: owner?.transferProgress, storage: owner?.storageUsage)
        let phase: ConnectionIndicatorPhase = if owner?.isConnected != true { .disconnected }
            else if busy { .connecting }
            else if owner?.failure != nil { .attention }
            else { .connected }
        connectionIndicator.contextAction = nil
        connectionIndicator.configure(phase, detail: "Koofr API · " + caption, motion: settings.motion)
        validateNavigationButtons()
    }
}
