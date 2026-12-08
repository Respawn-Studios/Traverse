import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import LocalStorage

/// A clipboard-free offer to the existing checked upload owner in another pane.
@MainActor struct CloudLocalPaneUpload {
    private struct Folder: Identifiable {
        let id: UUID
        let provider: String
        let title: String
    }

    private typealias Destination = CloudPaneCopyDestination<Folder>
    private let destination: Destination
    var pane: UUID { destination.pane }
    var title: String { destination.title + " · " + destination.page.provider }

    static func available(from source: BrowserViewController, in window: NSWindow, itemCount: Int = 1) -> [Self] {
        Destination.available(from: source, in: window) { peer in
            guard let (folder, _) = writableFolder(in: peer, itemCount: itemCount) else { return nil }
            return (folder, [folder.title])
        }.map { .init(destination: $0) }
    }

    @discardableResult
    func admit(_ offer: BrowserLocalCopyOffer, from source: BrowserViewController, in window: NSWindow) -> Bool {
        guard offer.isCurrent, source.isActiveCommandPane, source.canAdmitTransfer, source.canRunExclusiveFileCommand,
              window.attachedSheet == nil,
              window.isKeyWindow || source.isControlledVerification,
              let workspace = source.workspace,
              let peer = destination.currentBrowser(from: source, in: window),
              Self.writableFolder(in: peer, itemCount: offer.urls.count)?.0.id == destination.page.id else { return false }
        workspace.activate(peer, focus: !source.isControlledVerification)
        guard offer.isCurrent, window.attachedSheet == nil, peer.isActiveCommandPane,
              window.isKeyWindow || source.isControlledVerification,
              destination.currentBrowser(from: source, in: window) === peer,
              let (folder, upload) = Self.writableFolder(in: peer, itemCount: offer.urls.count), folder.id == destination.page.id
        else { return false }
        return upload(offer, folder.id)
    }

    private static func writableFolder(in browser: BrowserViewController, itemCount: Int)
        -> (Folder, (BrowserLocalCopyOffer, UUID) -> Bool)? {
        if let tab = browser.currentGoogleDriveTab, let page = tab.page, tab.canUploadFiles {
            return (.init(id: page.id, provider: "Google Drive", title: page.path.last ?? "Google Drive"), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentWebDAVTab, let page = tab.page, tab.canReceiveLocalPaneFiles(itemCount) {
            return (.init(id: page.id, provider: page.folder.provider.name, title: page.folder.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentS3BucketTab, let page = tab.page, tab.canReceiveLocalPaneFiles(itemCount) {
            let title = page.prefix.isEmpty ? page.folder.bucketName : page.prefix
            return (.init(id: page.id, provider: page.service.name, title: title), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentDropboxTab, let page = tab.page, tab.canReceivePaneCopy {
            return (.init(id: page.id, provider: "Dropbox", title: page.folder.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentOneDriveTab, let page = tab.page, tab.canUploadLocalFile {
            return (.init(id: page.id, provider: "OneDrive", title: page.folder.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentSeafileTab, let page = tab.page, tab.canUploadFile {
            return (.init(id: page.id, provider: "Seafile", title: page.folder.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentPCloudAPITab, let page = tab.page, tab.canReceiveLocalPaneFiles(itemCount) {
            return (.init(id: page.id, provider: "pCloud", title: page.location.name), { tab.receiveLocalPaneFiles($0, on: $1) })
        }
        if let tab = browser.currentKDriveAPITab, let page = tab.page, tab.canReceiveLocalPaneFiles(itemCount) {
            return (.init(id: page.id, provider: "kDrive", title: page.location.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentKoofrAPITab, let page = tab.page, tab.canReceiveLocalPaneFiles(itemCount) {
            return (.init(id: page.id, provider: "Koofr", title: "Primary Storage"), tab.receiveLocalPaneFiles)
        }
        return nil
    }
}

/// A local-file drop belongs to the checked receiver visit and listing.
@MainActor final class CloudLocalFileUploadDrop {
    private let listing: CloudFileListingView
    private let maximumFiles: () -> Int
    private let allowsSingleFolder: () -> Bool
    private let target: () -> (BrowserViewController, UUID)?
    private let upload: (BrowserLocalCopyOffer, UUID) -> Bool
    private var proposal: (source: LocalFileDropKey, visit: UUID, page: UUID)?
    private var accepted: [LocalFileDropKey] = []

    init(listing: CloudFileListingView, maximumFiles: @escaping () -> Int = { 1 }, allowsSingleFolder: @escaping () -> Bool = { false },
         target: @escaping () -> (BrowserViewController, UUID)?,
         upload: @escaping (BrowserLocalCopyOffer, UUID) -> Bool) {
        self.listing = listing
        self.maximumFiles = maximumFiles
        self.allowsSingleFolder = allowsSingleFolder
        self.target = target
        self.upload = upload
    }

    func install() {
        listing.table.registerForDraggedTypes([.fileURL])
        listing.allowsFileDrop = { [weak self] in self?.validate($0) == true }
        listing.acceptFileDrop = { [weak self] in self?.accept($0) == true }
    }

    func retire() { proposal = nil }

    private func source(_ info: NSDraggingInfo, in browser: BrowserViewController) -> LocalFileDropSource? {
        guard let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification,
              let copy = BrowserDragDropController.captureLocalFileCopies(info, upTo: maximumFiles(), excluding: browser.chosenCloudRoots,
                controlAliases: listing.table.behavior.controlAliasesEnabled, allowingSingleFolder: allowsSingleFolder()),
              !accepted.contains(copy.key) else { return nil }
        return copy
    }

    private func validate(_ info: NSDraggingInfo) -> Bool {
        proposal = nil
        guard let (browser, page) = target(), let copy = source(info, in: browser) else { return false }
        proposal = (copy.key, browser.locationVisitID, page)
        return true
    }

    private func accept(_ info: NSDraggingInfo) -> Bool {
        let reviewed = proposal
        proposal = nil
        guard let reviewed, let (browser, page) = target(), let copy = source(info, in: browser),
              copy.key == reviewed.source, browser.locationVisitID == reviewed.visit, page == reviewed.page else { return false }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        guard let (current, currentPage) = target(), current === browser, browser.locationVisitID == reviewed.visit,
              currentPage == page, upload(.init(drop: copy), page) else { return false }
        accepted.append(copy.key)
        if accepted.count > 64 { accepted.removeFirst() }
        return true
    }
}
