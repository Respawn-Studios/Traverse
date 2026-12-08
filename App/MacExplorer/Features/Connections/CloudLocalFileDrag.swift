import AppKit
import ExplorerCore
import FileOperations

/// A checked cloud row carries a private drag marker within its own window.
/// Each provider keeps ownership of the resulting checked copy.
@MainActor final class CloudLocalFileDrag {
    struct Item: Equatable {
        private enum Identity: Equatable { case row(UUID), provider(String) }
        let page: UUID
        private let identity: Identity
        let name: String
        let isFolder: Bool

        var item: UUID? { if case .row(let id) = identity { id } else { nil } }
        var providerItem: String? { if case .provider(let id) = identity { id } else { nil } }

        init(page: UUID, item: UUID, name: String, isFolder: Bool = false) {
            self.page = page; identity = .row(item); self.name = name; self.isFolder = isFolder
        }

        init(page: UUID, providerItem: String, name: String) {
            self.page = page; identity = .provider(providerItem); self.name = name; isFolder = false
        }
    }

    struct Selection {
        let items: [Item]
        var row: Item { items[0] }
        let visit: UUID
        let rowRevision: UUID
    }

    typealias Current = @MainActor @Sendable () -> Bool
    typealias Prepare = @MainActor (URL, RecoverableFileOperations, [URL], FolderAccessLease, @escaping Current) async throws
        -> ReceivedFilePlan
    typealias Publish = @MainActor (@escaping Current, Prepare) async throws -> RecoverableOperationResult?

    private let listing: CloudFileListingView
    private let browser: () -> BrowserViewController?
    private let selected: () -> Item?
    private let selectedItemsProvider: (() -> [Item])?
    private let isIdle: () -> Bool
    private let hasConnectedDestination: () -> Bool
    private let submit: (Item, FileOperationSelection, @escaping Publish) -> Bool
    private let submitFolder: ((Item, LocalPaneDestination, ArchiveExtractionDestination) -> Bool)?
    private let submitBatch: (([Item], LocalPaneDestination, ArchiveExtractionDestination) -> Bool)?
    private var prepared: RemoteDownloadDragOffer?
    private var active: (offer: RemoteDownloadDragOffer, sequence: Int)?
    var table: RemoteFileTableView { listing.table }

    init(listing: CloudFileListingView, browser: @escaping () -> BrowserViewController?,
         selected: @escaping () -> Item?,
         selectedItems: (() -> [Item])? = nil,
         isIdle: @escaping () -> Bool,
         hasConnectedDestination: @escaping () -> Bool = { false },
         submit: @escaping (Item, FileOperationSelection, @escaping Publish) -> Bool,
         submitFolder: ((Item, LocalPaneDestination, ArchiveExtractionDestination) -> Bool)? = nil,
         submitBatch: (([Item], LocalPaneDestination, ArchiveExtractionDestination) -> Bool)? = nil) {
        self.listing = listing
        self.browser = browser
        self.selected = selected
        self.selectedItemsProvider = selectedItems
        self.isIdle = isIdle
        self.hasConnectedDestination = hasConnectedDestination
        self.submit = submit
        self.submitFolder = submitFolder
        self.submitBatch = submitBatch
    }

    func install() {
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        listing.fileDragWriter = { [weak self] row in self?.writer(for: row) }
        listing.fileDragBegan = { [weak self] drag, rows in
            guard let self, let offer = takePrepared(), offer.rows == rows,
                  RemoteDownloadDrag.begin(offer, session: drag) else { return }
            active = (offer, drag.draggingSequenceNumber)
        }
        listing.fileDragEnded = { [weak self] drag in
            if self?.active?.sequence == drag.draggingSequenceNumber { self?.retire() }
        }
    }

    func retire() {
        if let active { RemoteDownloadDrag.end(table: table, sequence: active.sequence) }
        prepared = nil
        active = nil
    }

    private func takePrepared() -> RemoteDownloadDragOffer? {
        let offer = prepared
        retire()
        return offer
    }

    private func currentItems() -> [Item] {
        if let items = selectedItemsProvider?(), !items.isEmpty { return items }
        return selected().map { [$0] } ?? []
    }

    private func matches(_ source: Selection, in browser: BrowserViewController) -> Bool {
        self.browser() === browser && !browser.isBrowserSuspended && !browser.isReadOnlyFileSession
            && browser.locationVisitID == source.visit && listing.selectionRevision == source.rowRevision
            && currentItems() == source.items
    }

    func isCurrent(_ source: Selection) -> Bool {
        guard isIdle(), let browser = browser(), matches(source, in: browser), browser.isActiveCommandPane,
              let window = table.window, browser.viewIfLoaded?.window === window, window.attachedSheet == nil
        else { return false }
        return window.isKeyWindow || browser.isControlledVerification
    }

    private func hasUniversalRemoteDestination(from browser: BrowserViewController) -> Bool {
        browser.workspace?.browsers.values.contains { pane in
            pane !== browser && pane.activeRemoteTransferReceiver != nil
        } == true
    }

    private func writer(for row: Int) -> (any NSPasteboardWriting)? {
        let rows = table.selectedRowIndexes
        guard rows.contains(row) else { return nil }
        if let prepared, prepared.rows == rows, prepared.isCurrent() {
            return prepared.markerWriter(for: row)
        }
        let items = currentItems()
        guard let browser = browser(), !items.isEmpty, items.count == rows.count else { return nil }
        let canUseRemoteTarget = hasConnectedDestination() || hasUniversalRemoteDestination(from: browser)
        if items.count == 1 {
            let item = items[0]
            guard !item.isFolder || submitFolder != nil,
                  canUseRemoteTarget || CloudDownloadPresentation.canCopyToPane(named: item.name, from: browser)
            else { return nil }
        } else {
            guard items.allSatisfy({ !$0.isFolder }),
                  canUseRemoteTarget || (submitBatch != nil && !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty)
            else { return nil }
        }
        let source = Selection(items: items, visit: browser.locationVisitID, rowRevision: listing.selectionRevision)
        guard isCurrent(source) else { return nil }
        let offer = RemoteDownloadDragOffer(browser: browser, owner: self, rows: rows, selection: source)
        prepared = offer
        return offer.markerWriter(for: row)
    }

    func destination(_ directory: URL, in receiver: BrowserViewController) -> LocalPaneDestination? {
        let items = currentItems()
        guard let browser = browser(), !items.isEmpty, let window = table.window,
              receiver.viewIfLoaded?.window === window else { return nil }
        if items.count == 1 {
            guard CloudDownloadPresentation.canCopyToPane(named: items[0].name, from: browser) else { return nil }
        } else {
            guard submitBatch != nil, items.allSatisfy({ !$0.isFolder && CloudDownloadPresentation.canCopyToPane(named: $0.name, from: browser) }) else { return nil }
        }
        return CloudDownloadPresentation.paneDestinations(from: browser).first {
            $0.pane == receiver.paneID && $0.directory == directory
        }
    }

    func copy(_ selection: Selection, to drop: ArchiveExtractionDestination, in receiver: BrowserViewController) -> Bool {
        guard isCurrent(selection), drop.matchesObservedDirectory, let browser = browser(), let window = table.window,
              let peer = destination(drop.directory, in: receiver) else { return false }
        if selection.items.count > 1 {
            return submitBatch?(selection.items, peer, drop) == true
        }
        if selection.row.isFolder { return submitFolder?(selection.row, peer, drop) == true }
        let initialCloudRoots = browser.chosenCloudRoots
        return submit(selection.row, drop.observation) { [weak self, weak browser, weak receiver, weak window] current, prepare in
            guard let self, let browser, let receiver, let window else { return nil }
            let stillBound: Current = { [weak self, weak browser, weak receiver, weak window] in
                guard let self, let browser, let receiver, let window else { return false }
                return current() && matches(selection, in: browser) && peer.currentBrowser(from: browser) === receiver
                    && browser.recoverableFileOperations === receiver.recoverableFileOperations
                    && receiver.viewIfLoaded?.window === window && window.attachedSheet == nil
                    && (window.isKeyWindow || browser.isControlledVerification)
                    && !receiver.ordinaryOperationRequiresFinder([drop.directory])
            }
            return try await CloudDownloadPresentation.copyToPane(named: selection.row.name, from: browser, in: window,
                destinations: [peer], initialCloudRoots: initialCloudRoots, current: stillBound, dropping: drop) {
                url, operations, roots, access in try await prepare(url, operations, roots, access, stillBound)
            }
        }
    }

    static func status(_ result: RecoverableOperationResult?) -> String? {
        result.map { CloudDownloadPresentation.status(for: $0, completed: "Copied to the local pane.") }
    }

    #if DEBUG
    func beginForVerification(board: NSPasteboard, sequence: Int) -> Bool {
        guard let offer = takePrepared(), RemoteDownloadDrag.beginForVerification(offer, board: board, sequence: sequence)
        else { return false }
        active = (offer, sequence)
        return true
    }
    #endif
}
