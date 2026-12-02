import AppKit
import ExplorerCore
import FileOperations

/// A checked cloud row carries a private drag marker within its own window.
/// Each provider keeps ownership of the resulting checked copy.
@MainActor final class CloudLocalFileDrag {
    struct Item: Equatable {
        let page: UUID
        let item: UUID
        let name: String
        var isFolder = false
    }

    struct Selection {
        let row: Item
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
    private let isIdle: () -> Bool
    private let hasConnectedDestination: () -> Bool
    private let submit: (Item, FileOperationSelection, @escaping Publish) -> Bool
    private let submitFolder: ((Item, LocalPaneDestination, ArchiveExtractionDestination) -> Bool)?
    private var prepared: RemoteDownloadDragOffer?
    private var active: (offer: RemoteDownloadDragOffer, sequence: Int)?
    var table: RemoteFileTableView { listing.table }

    init(listing: CloudFileListingView, browser: @escaping () -> BrowserViewController?,
         selected: @escaping () -> Item?, isIdle: @escaping () -> Bool,
         hasConnectedDestination: @escaping () -> Bool = { false },
         submit: @escaping (Item, FileOperationSelection, @escaping Publish) -> Bool,
         submitFolder: ((Item, LocalPaneDestination, ArchiveExtractionDestination) -> Bool)? = nil) {
        self.listing = listing
        self.browser = browser
        self.selected = selected
        self.isIdle = isIdle
        self.hasConnectedDestination = hasConnectedDestination
        self.submit = submit
        self.submitFolder = submitFolder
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

    private func matches(_ source: Selection, in browser: BrowserViewController) -> Bool {
        self.browser() === browser && !browser.isBrowserSuspended && !browser.isReadOnlyFileSession
            && browser.locationVisitID == source.visit && listing.selectionRevision == source.rowRevision
            && selected() == source.row
    }

    func isCurrent(_ source: Selection) -> Bool {
        guard isIdle(), let browser = browser(), matches(source, in: browser), browser.isActiveCommandPane,
              let window = table.window, browser.viewIfLoaded?.window === window, window.attachedSheet == nil
        else { return false }
        return window.isKeyWindow || browser.isControlledVerification
    }

    private func writer(for row: Int) -> (any NSPasteboardWriting)? {
        guard let browser = browser(), let item = selected(), table.selectedRowIndexes == .init(integer: row),
              !item.isFolder || submitFolder != nil,
              hasConnectedDestination() || CloudDownloadPresentation.canCopyToPane(named: item.name, from: browser)
        else { return nil }
        let source = Selection(row: item, visit: browser.locationVisitID, rowRevision: listing.selectionRevision)
        guard isCurrent(source) else { return nil }
        let offer = RemoteDownloadDragOffer(browser: browser, owner: self, row: row, selection: source)
        prepared = offer
        return offer.markerWriter(for: row)
    }

    func destination(_ directory: URL, in receiver: BrowserViewController) -> LocalPaneDestination? {
        guard let browser = browser(), let item = selected(), let window = table.window,
              receiver.viewIfLoaded?.window === window, CloudDownloadPresentation.canCopyToPane(named: item.name, from: browser)
        else { return nil }
        return CloudDownloadPresentation.paneDestinations(from: browser).first {
            $0.pane == receiver.paneID && $0.directory == directory
        }
    }

    func copy(_ selection: Selection, to drop: ArchiveExtractionDestination, in receiver: BrowserViewController) -> Bool {
        guard isCurrent(selection), drop.matchesObservedDirectory, let browser = browser(), let window = table.window,
              let peer = destination(drop.directory, in: receiver) else { return false }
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
        result.map {
            $0.result.disposition == .succeeded ? "Copied to the local pane."
                : "The copy did not complete. Check Operation Recovery."
        }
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
