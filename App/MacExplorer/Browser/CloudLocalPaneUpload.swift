import AppKit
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

    static func available(from source: BrowserViewController, in window: NSWindow) -> [Self] {
        Destination.available(from: source, in: window) { peer in
            guard let (folder, _) = writableFolder(in: peer) else { return nil }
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
              Self.writableFolder(in: peer)?.0.id == destination.page.id else { return false }
        workspace.activate(peer, focus: !source.isControlledVerification)
        guard offer.isCurrent, window.attachedSheet == nil, peer.isActiveCommandPane,
              window.isKeyWindow || source.isControlledVerification,
              destination.currentBrowser(from: source, in: window) === peer,
              let (folder, upload) = Self.writableFolder(in: peer), folder.id == destination.page.id
        else { return false }
        return upload(offer, folder.id)
    }

    private static func writableFolder(in browser: BrowserViewController)
        -> (Folder, (BrowserLocalCopyOffer, UUID) -> Bool)? {
        if let tab = browser.currentWebDAVTab, let page = tab.page, tab.canReceiveFileCopy {
            return (.init(id: page.id, provider: "Nextcloud", title: page.folder.name), tab.receiveLocalPaneFiles)
        }
        if let tab = browser.currentS3BucketTab, let page = tab.page, tab.canImportLocalCopies {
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
        return nil
    }
}
