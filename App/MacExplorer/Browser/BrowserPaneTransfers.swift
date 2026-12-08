import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage

enum PaneTransferFeature {
    static let enabled = true
    static var available: Bool {
        #if DEBUG
            enabled || ProcessInfo.processInfo.arguments.contains("--check-pane-transfers")
        #else
            enabled
        #endif
    }
}

@MainActor extension BrowserViewController {
    var canTransferToOtherPane: Bool { paneTransfers.canRequest }
    var copyToOtherPaneTitle: String {
        if isDropboxLocation, currentDropboxTab?.canCopyToOneDrivePane == true { return "Copy to OneDrive Pane…" }
        if isDropboxLocation, let owner = currentDropboxTab, owner.canCopyToNextcloudPane { return owner.copyToNextcloudPaneTitle }
        if isWebDAVLocation, let owner = currentWebDAVTab, owner.canCopyToNextcloudPane { return owner.copyToNextcloudPaneTitle }
        if isWebDAVLocation, currentWebDAVTab?.canCopyToOwnCloudPane == true { return "Copy to ownCloud Server Pane…" }
        if isWebDAVLocation, let owner = currentWebDAVTab, owner.canCopyToOneDrivePane { return owner.copyToOneDrivePaneTitle }
        if isWebDAVLocation, currentWebDAVTab?.canCopyToAmazonS3Pane == true { return "Copy to Amazon S3 Pane…" }
        if isWebDAVLocation, let owner = currentWebDAVTab, owner.canCopyToDropboxPane { return owner.copyToDropboxPaneTitle }
        if isWebDAVLocation, currentWebDAVTab?.canCopyFolderToGoogleDrivePane == true { return "Copy Folder to Google Drive Pane…" }
        if isOneDriveLocation, let owner = currentOneDriveTab, owner.canCopyToGoogleDrivePane { return owner.copyToGoogleDrivePaneTitle }
        if isOneDriveLocation, currentOneDriveTab?.canCopyToDropboxPane == true { return "Copy to Dropbox Pane…" }
        if isOneDriveLocation, let owner = currentOneDriveTab, owner.canCopyToNextcloudPane { return owner.copyToNextcloudPaneTitle }
        if isOneDriveLocation, let owner = currentOneDriveTab, owner.canCopyToOneDrivePane { return owner.copyToOneDrivePaneTitle }
        if isSeafileLocation, let owner = currentSeafileTab, owner.canCopyToSeafilePane { return owner.copyToSeafilePaneTitle }
        if isS3BucketLocation, currentS3BucketTab?.canCopyToS3Pane == true { return "Copy to Amazon S3 Pane…" }
        if isS3BucketLocation, currentS3BucketTab?.canCopyToNextcloudPane == true { return "Copy to Nextcloud Pane…" }
        if isKDriveAPILocation {
            if currentKDriveAPITab?.canCopyToKDrivePane == true { return "Copy to kDrive Pane…" }
            return currentKDriveAPITab?.localPaneCopyTitle ?? "Copy to Local Pane…"
        }
        if isDropboxLocation, let owner = currentDropboxTab { return owner.localPaneCopyTitle }
        if isWebDAVLocation, let owner = currentWebDAVTab { return owner.localPaneCopyTitle }
        if isOneDriveLocation, let owner = currentOneDriveTab { return owner.localPaneCopyTitle }
        if isSeafileLocation, let owner = currentSeafileTab { return owner.localPaneCopyTitle }
        if isS3BucketLocation, let owner = currentS3BucketTab { return owner.localPaneCopyTitle }
        if isPCloudAPILocation, let owner = currentPCloudAPITab { return owner.localPaneCopyTitle }
        if isKoofrAPILocation, let owner = currentKoofrAPITab { return owner.localPaneCopyTitle }
        if isGoogleDriveLocation, let owner = currentGoogleDriveTab, owner.canCopyToOneDrivePane { return owner.copyToOneDrivePaneTitle }
        if isGoogleDriveLocation, currentGoogleDriveTab?.canCopyToDropboxPane == true { return "Copy to Dropbox Pane…" }
        if isGoogleDriveLocation, currentGoogleDriveTab?.canCopyToNextcloudPane == true { return "Copy to Nextcloud Pane…" }
        if isGoogleDriveLocation, currentGoogleDriveTab?.canCopyFolderToNextcloudPane == true { return "Copy Folder to Nextcloud Pane…" }
        if isGoogleDriveLocation, currentGoogleDriveTab?.canCopyFolderToLocalPane == true { return "Copy Folder to Local Pane…" }
        if isGoogleDriveLocation, currentGoogleDriveTab?.canCopyFilesToLocalPane == true { return "Copy to Local Pane…" }
        if isDropboxLocation || isWebDAVLocation || isOneDriveLocation || isSeafileLocation || isS3BucketLocation
            || isPCloudAPILocation || isKoofrAPILocation { return "Copy to Local Pane…" }
        if offersSyncedFileCopy { return syncedFileCopyTitle }
        if chosenICloudTextFolder != nil { return "Copy iCloud File to Other Pane…" }
        return "Copy to Other Pane"
    }

    var universalRemoteTransferReceiver: (any RemoteTransferReceiver)? {
        guard let source = activeRemoteTransferSource, let window = viewIfLoaded?.window else { return nil }
        let peers = workspace?.browsers.values.filter { $0 !== self && $0.viewIfLoaded?.window === window } ?? []
        for peer in peers {
            if let receiver = peer.activeRemoteTransferReceiver,
               RemoteTransferBridge.shared.canTransfer(from: source, to: receiver, intoFolderRow: nil) {
                return receiver
            }
        }
        return nil
    }

    var canCopyToOtherPane: Bool {
        guard !isBrowserSuspended, view.window != nil, view.window?.attachedSheet == nil,
              !(view.window?.firstResponder is NSTextView), canRunExclusiveFileCommand else { return false }
        if isArchiveLocation { return currentArchive?.canCopyToLocalPane == true }
        if isSFTPLocation {
            guard let owner = sftpTabs[activeID], owner.rows.onDownloadToPane != nil else { return false }
            return owner.rows.paneDownloadAllowed?() == true
        }
        if isSMBLocation {
            guard let owner = smbTabs[activeID], owner.rows.onDownloadToPane != nil else { return false }
            return owner.rows.paneDownloadAllowed?() == true
        }
        if isGoogleDriveLocation {
            return currentGoogleDriveTab?.canCopyToOneDrivePane == true || currentGoogleDriveTab?.canCopyFolderToNextcloudPane == true
                || currentGoogleDriveTab?.canCopyToDropboxPane == true || currentGoogleDriveTab?.canCopyFolderToLocalPane == true
                || currentGoogleDriveTab?.canCopyFilesToLocalPane == true || currentGoogleDriveTab?.canCopyToNextcloudPane == true
                || universalRemoteTransferReceiver != nil
        }
        if isDropboxLocation {
            return currentDropboxTab?.canCopyToOneDrivePane == true || currentDropboxTab?.canCopyToNextcloudPane == true
                || currentDropboxTab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil
        }
        if isWebDAVLocation {
            return currentWebDAVTab?.canCopyToNextcloudPane == true || currentWebDAVTab?.canCopyToOwnCloudPane == true
                || currentWebDAVTab?.canCopyToOneDrivePane == true
                || currentWebDAVTab?.canCopyToAmazonS3Pane == true || currentWebDAVTab?.canCopyToDropboxPane == true
                || currentWebDAVTab?.canCopyFolderToGoogleDrivePane == true
                || currentWebDAVTab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil
        }
        if isOneDriveLocation {
            return currentOneDriveTab?.canCopyToGoogleDrivePane == true || currentOneDriveTab?.canCopyToDropboxPane == true
                || currentOneDriveTab?.canCopyToNextcloudPane == true
                || currentOneDriveTab?.canCopyToOneDrivePane == true || currentOneDriveTab?.canCopyToLocalPane == true
                || universalRemoteTransferReceiver != nil
        }
        if isSeafileLocation {
            return currentSeafileTab?.canCopyToSeafilePane == true || currentSeafileTab?.canCopyToLocalPane == true
                || universalRemoteTransferReceiver != nil
        }
        if isS3BucketLocation {
            return currentS3BucketTab?.canCopyToS3Pane == true || currentS3BucketTab?.canCopyToNextcloudPane == true
                || currentS3BucketTab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil
        }
        if isPCloudAPILocation { return currentPCloudAPITab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil }
        if isKoofrAPILocation { return currentKoofrAPITab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil }
        if isKDriveAPILocation {
            return currentKDriveAPITab?.canCopyToKDrivePane == true || currentKDriveAPITab?.canCopyToLocalPane == true || universalRemoteTransferReceiver != nil
        }
        if offersSyncedFileCopy { return !syncedFileCopyPeers.isEmpty }
        if chosenICloudTextFolder != nil { return !iCloudCopyPeers.isEmpty }
        if currentSyncedDrive != nil { return false }
        return paneTransfers.canRequest || sftpPaneUpload.canRequest || paneTransfers.canUploadFilesToSMBPane
            || paneTransfers.canUploadFilesToCloudPane
            || (!iCloudPaneCopyDestinations.isEmpty && captureLocalFilesForICloudPaneCopy() != nil)
    }
    @objc func copyToOtherPane(_ sender: Any?) {
        guard canCopyToOtherPane else { return }
        if isArchiveLocation { currentArchive?.copySelectionToLocalPane() }
        else if isSFTPLocation { sftpTabs[activeID]?.rows.onDownloadToPane?() }
        else if isSMBLocation { smbTabs[activeID]?.rows.onDownloadToPane?() }
        else if let owner = currentGoogleDriveTab, isGoogleDriveLocation {
            if owner.canCopyToOneDrivePane { owner.copyToOneDrivePane() }
            else if owner.canCopyToDropboxPane { owner.copyToDropboxPane() }
            else if owner.canCopyToNextcloudPane { owner.copyToNextcloudPane() }
            else if owner.canCopyFolderToNextcloudPane { owner.copyFolderToNextcloudPane() }
            else if owner.canCopyFolderToLocalPane { owner.copyFolderToLocalPane() }
            else if owner.canCopyFilesToLocalPane { owner.downloadToPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentDropboxTab, isDropboxLocation {
            if owner.canCopyToOneDrivePane { owner.copyToOneDrivePane() }
            else if owner.canCopyToNextcloudPane { owner.copyToNextcloudPane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentWebDAVTab, isWebDAVLocation {
            if owner.canCopyToNextcloudPane { owner.copyToNextcloudPane() }
            else if owner.canCopyToOwnCloudPane { owner.copyToOwnCloudPane() }
            else if owner.canCopyToOneDrivePane { owner.copyToOneDrivePane() }
            else if owner.canCopyToAmazonS3Pane { owner.copyToAmazonS3Pane() }
            else if owner.canCopyToDropboxPane { owner.copyToDropboxPane() }
            else if owner.canCopyFolderToGoogleDrivePane { owner.copyFolderToGoogleDrivePane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentOneDriveTab, isOneDriveLocation {
            if owner.canCopyToGoogleDrivePane { owner.copyToGoogleDrivePane() }
            else if owner.canCopyToDropboxPane { owner.copyToDropboxPane() }
            else if owner.canCopyToNextcloudPane { owner.copyToNextcloudPane() }
            else if owner.canCopyToOneDrivePane { owner.copyToOneDrivePane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentSeafileTab, isSeafileLocation {
            if owner.canCopyToSeafilePane { owner.copyToSeafilePane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentS3BucketTab, isS3BucketLocation {
            if owner.canCopyToS3Pane { owner.copyToS3Pane() }
            else if owner.canCopyToNextcloudPane { owner.copyToNextcloudPane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentPCloudAPITab, isPCloudAPILocation {
            if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentKoofrAPITab, isKoofrAPILocation {
            if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if let owner = currentKDriveAPITab, isKDriveAPILocation {
            if owner.canCopyToKDrivePane { owner.copyToKDrivePane() }
            else if owner.canCopyToLocalPane { owner.copyToLocalPane() }
            else if let receiver = universalRemoteTransferReceiver {
                _ = RemoteTransferBridge.shared.transfer(from: owner, to: receiver, intoFolderRow: nil) { [weak self] msg in self?.status.stringValue = msg }
            }
        }
        else if offersSyncedFileCopy { copySyncedFileToLocalPane() }
        else if chosenICloudTextFolder != nil { copyICloudFileToLocalPane() }
        else { paneTransfers.requestCopy() }
    }
    @objc func moveToOtherPane(_ sender: Any?) {
        if isGoogleDriveLocation { currentGoogleDriveTab?.moveSelectedItemToOtherPane(); return }
        if isDropboxLocation { currentDropboxTab?.moveToDropboxPane(); return }
        if isOneDriveLocation { currentOneDriveTab?.moveToOneDrivePane(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.moveToKDrivePane(); return }
        if isWebDAVLocation { currentWebDAVTab?.moveToWebDAVPane(); return }
        if chosenICloudTextFolder != nil { moveICloudFileToPane(); return }
        paneTransfers.request(move: true)
    }
}

/// Native intent capture only. The shared queue owns access, fresh observations,
/// planning, conflicts and all mutations; the clipboard is never involved.
@MainActor final class BrowserPaneTransfers: NSObject {
    private weak var browser: BrowserViewController?
    private var menu: NSMenu?
    private var chosen: UUID?
    #if DEBUG
        var presentForVerification: ((NSMenu) -> Void)?
    #endif

    private typealias Peer = LocalPaneDestination
    private struct SMBPeer {
        let pane: UUID, tab: UUID, visit: UUID, connection: UUID
        let snapshot: SMBDirectorySnapshot, components: [SMBRemoteName], title: String
        let browser: BrowserViewController, owner: SMBTabController
    }
    private struct Intent {
        let tab: UUID
        let visit: UUID
        let directory: URL
        let sources: [URL]
        let peers: [Peer]
        let move: Bool
        let engine: RecoverableFileOperations
        let metadata: TransferMetadataPolicy
        let execution: CopyExecutionRequest
    }

    init(browser: BrowserViewController) { self.browser = browser }

    var canRequest: Bool { !eligiblePeers().isEmpty }
    func copyDestination(in pane: UUID) -> LocalPaneDestination? { eligiblePeers().first { $0.pane == pane } }

    private func eligiblePeers() -> [Peer] {
        guard PaneTransferFeature.available, menu == nil, let browser,
            browser.canAdmitTransfer, browser.recoverableFileOperations != nil,
            (1...1_024).contains(browser.selectedItemCount),
            !browser.ordinaryOperationRequiresFinder(browser.selectedURLs),
            !(browser.view.window?.firstResponder is NSTextView),
            let workspace = browser.workspace, !workspace.isClosing,
            workspace.browsers[browser.paneID] === browser
        else { return [] }
        return peers(in: workspace, from: browser)
    }

    var canUploadFilesToSMBPane: Bool {
        guard menu == nil, let browser, let source = selectedSMBSource(browser) else { return false }
        return smbPeers(browser).contains { !source.hasFolders || $0.browser.smbUpload.acceptsFolders(from: $0.owner) }
    }

    var canUploadFilesToCloudPane: Bool {
        guard menu == nil, let browser, let window = browser.viewIfLoaded?.window,
              let offer = browser.captureLocalFilesForPaneCopy(upTo: CloudUploadGroupReport.maximumFiles) else { return false }
        return !CloudLocalPaneUpload.available(from: browser, in: window, itemCount: offer.urls.count).isEmpty
    }

    private func selectedSMBSource(_ browser: BrowserViewController) -> LocalPaneUploadSelection? {
        guard SMBUploadFeature.paneCopyAvailable, PaneTransferFeature.available, browser.hasFileCommandFocus,
              !(browser.view.window?.firstResponder is NSTextView), browser.canAdmitTransfer,
              browser.canRunExclusiveFileCommand, let source = LocalPaneUploadSelection(browser: browser),
              source.isCurrent, source.urls.count <= SMBUploadFeature.selectionLimit else { return nil }
        return source
    }

    private func smbPeers(_ browser: BrowserViewController) -> [SMBPeer] {
        guard let workspace = browser.workspace, !workspace.isClosing,
              workspace.browsers[browser.paneID] === browser else { return [] }
        return workspace.layout.paneIDs.enumerated().compactMap { index, id in
            guard id != browser.paneID, let peer = workspace.browsers[id],
                  let owner = peer.smbTabs[peer.activeID], peer.smbUpload.canRequest(from: owner),
                  let destination = owner.uploadDestination else { return nil }
            return .init(pane: id, tab: peer.activeID, visit: peer.sessionID, connection: owner.connectionID,
                snapshot: destination.snapshot, components: destination.components,
                title: "Pane \(index + 1) — \(peer.location.displayName)", browser: peer, owner: owner)
        }
    }

    private func admitSMB(_ source: LocalPaneUploadSelection, to peer: SMBPeer) {
        guard SMBUploadFeature.paneCopyAvailable, source.isCurrent, let browser, browser.workspace === peer.browser.workspace,
              browser.workspace?.browsers[peer.pane] === peer.browser,
              peer.browser.activeID == peer.tab, peer.browser.sessionID == peer.visit,
              peer.browser.smbTabs[peer.tab] === peer.owner, peer.owner.connectionID == peer.connection,
              let current = peer.owner.uploadDestination, current.snapshot == peer.snapshot,
              current.components == peer.components, peer.browser.smbUpload.canRequest(from: peer.owner) else {
            browser?.status.stringValue = "The selection or SMB destination changed. Choose Copy to Other Pane again."
            return
        }
        guard !source.hasFolders || peer.browser.smbUpload.acceptsFolders(from: peer.owner) else { return }
        peer.browser.smbUpload.request(from: peer.owner, selectedGroup: source)
    }

    /// One native choice across local, server and checked cloud destinations.
    /// Each existing owner still admits, revalidates and performs its operation.
    func requestCopy() {
        guard menu == nil, let browser else { return }
        let remote = browser.sftpPaneUpload.destinations
        let smbSource = selectedSMBSource(browser)
        let smb = smbSource.map { source in smbPeers(browser).filter { !source.hasFolders || $0.browser.smbUpload.acceptsFolders(from: $0.owner) } } ?? []
        let iCloudOffer = browser.captureLocalFilesForICloudPaneCopy()
        let iCloud = iCloudOffer == nil ? [] : browser.iCloudPaneCopyDestinations
        let cloudOffer = browser.captureLocalFilesForPaneCopy(upTo: CloudUploadGroupReport.maximumFiles)
        let cloud = if let window = browser.viewIfLoaded?.window, let cloudOffer {
            CloudLocalPaneUpload.available(from: browser, in: window, itemCount: cloudOffer.urls.count)
        } else { [CloudLocalPaneUpload]() }
        if remote.isEmpty && smb.isEmpty && iCloud.isEmpty && cloud.isEmpty { request(move: false); return }
        let local = eligiblePeers()
        if local.isEmpty && iCloud.isEmpty && cloud.isEmpty {
            if smb.isEmpty { browser.sftpPaneUpload.request(); return }
            if remote.isEmpty && smb.count == 1, let source = smbSource { admitSMB(source, to: smb[0]); return }
        }
        if local.isEmpty && remote.isEmpty && smb.isEmpty {
            if iCloud.isEmpty, cloud.count == 1, let cloudOffer, let window = browser.viewIfLoaded?.window {
                cloud[0].admit(cloudOffer, from: browser, in: window)
                return
            }
            if cloud.isEmpty, iCloud.count == 1, let iCloudOffer {
                browser.copyLocalFilesToICloudPane(iCloud[0], offer: iCloudOffer)
                return
            }
        }
        guard let engine = browser.recoverableFileOperations, let directory = browser.location.directoryURL,
              let workspace = browser.workspace else { return }
        let intent = Intent(tab: browser.activeID, visit: browser.sessionID, directory: directory,
            sources: browser.orderedSelectedURLs(upTo: 1_025), peers: local, move: false, engine: engine,
            metadata: browser.settings.transferMetadata.policy, execution: browser.settings.copyExecutionRequest)
        let offered = NSMenu(title: "Copy to Pane"); offered.autoenablesItems = false
        for peer in local {
            let item = offered.addItem(withTitle: "Copy to " + peer.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = peer.pane
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            item.toolTip = peer.directory.path
        }
        for peer in remote {
            let item = offered.addItem(withTitle: "Upload to " + peer.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = peer.pane
            item.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
            item.toolTip = "Upload to this SFTP folder. Existing items are kept."
        }
        for peer in smb {
            let item = offered.addItem(withTitle: "Upload to " + peer.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = peer.pane
            item.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
            item.toolTip = "Upload the selection to this SMB folder. Existing names are kept."
        }
        for peer in iCloud {
            let item = offered.addItem(withTitle: "Copy to iCloud · " + peer.pane.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = peer.pane.pane
            item.image = NSImage(systemSymbolName: "icloud", accessibilityDescription: nil)
            item.toolTip = "Review a new iCloud copy. The local files stay in place."
        }
        for peer in cloud {
            let item = offered.addItem(withTitle: "Upload to " + peer.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = peer.pane
            item.image = NSImage(systemSymbolName: "cloud", accessibilityDescription: nil)
            item.toolTip = "Review new copies in this folder. The local files stay in place."
        }
        menu = offered; chosen = nil
        #if DEBUG
        if let presentForVerification { presentForVerification(offered) }
        else { present(offered, browser: browser) }
        #else
        present(offered, browser: browser)
        #endif
        let selected = chosen; menu = nil; chosen = nil
        guard selected != nil else { return }
        guard browser.workspace === workspace, !workspace.isClosing, browser.activeID == intent.tab,
              browser.sessionID == intent.visit, browser.location.directoryURL == directory,
              browser.orderedSelectedURLs(upTo: 1_025) == intent.sources,
              browser.recoverableFileOperations === engine else {
            browser.status.stringValue = "The selection or destination changed. Choose Copy to Other Pane again."; return
        }
        if let peer = local.first(where: { $0.pane == selected }) { admit(intent, to: peer) }
        else if let peer = remote.first(where: { $0.pane == selected }) { browser.sftpPaneUpload.request(to: peer) }
        else if let peer = smb.first(where: { $0.pane == selected }), let source = smbSource { admitSMB(source, to: peer) }
        else if let peer = iCloud.first(where: { $0.pane.pane == selected }), let iCloudOffer {
            browser.copyLocalFilesToICloudPane(peer, offer: iCloudOffer)
        } else if let peer = cloud.first(where: { $0.pane == selected }), let cloudOffer, let window = browser.viewIfLoaded?.window {
            peer.admit(cloudOffer, from: browser, in: window)
        }
    }

    @discardableResult
    func request(move: Bool, to pane: UUID? = nil) -> Bool {
        let options = eligiblePeers()
        guard !options.isEmpty, let browser,
            let engine = browser.recoverableFileOperations,
            let directory = browser.location.directoryURL
        else { return false }
        let sources = browser.orderedSelectedURLs(upTo: 1_025)
        guard (1...1_024).contains(sources.count), Set(sources).count == sources.count,
            sources.allSatisfy({ $0.isFileURL && BrowserLocation.directory($0.deletingLastPathComponent()) == .directory(directory) })
        else { return false }
        let intent = Intent(tab: browser.activeID, visit: browser.sessionID, directory: directory,
            sources: sources, peers: pane.map { id in options.filter { $0.pane == id } } ?? options, move: move, engine: engine,
            metadata: browser.settings.transferMetadata.policy,
            execution: move ? .standard : browser.settings.copyExecutionRequest)
        guard let first = intent.peers.first else { return false }
        if intent.peers.count == 1 { return admit(intent, to: first) }

        let offered = NSMenu(title: move ? "Move to Pane" : "Copy to Pane")
        offered.autoenablesItems = false
        for peer in intent.peers {
            let item = offered.addItem(withTitle: peer.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = peer.pane
            item.toolTip = peer.directory.path
        }
        menu = offered
        chosen = nil
        #if DEBUG
            if let presentForVerification { presentForVerification(offered) }
            else { present(offered, browser: browser) }
        #else
            present(offered, browser: browser)
        #endif
        let selected = chosen
        menu = nil
        chosen = nil
        guard let peer = intent.peers.first(where: { $0.pane == selected }) else { return false }
        return admit(intent, to: peer)
    }

    private func peers(in workspace: BrowserWorkspaceController, from source: BrowserViewController) -> [Peer] {
        guard source.workspace === workspace, let current = source.location.directoryURL else { return [] }
        return LocalPaneDestination.available(from: source, excluding: current)
            .filter { !source.ordinaryOperationRequiresFinder([$0.directory]) }
    }

    @discardableResult
    private func admit(_ intent: Intent, to peer: Peer) -> Bool {
        guard canRequest, let browser, let workspace = browser.workspace,
            browser.activeID == intent.tab, browser.sessionID == intent.visit,
            browser.location.directoryURL == intent.directory,
            browser.orderedSelectedURLs(upTo: 1_025) == intent.sources,
            browser.recoverableFileOperations === intent.engine,
            peers(in: workspace, from: browser).contains(where: {
                $0.pane == peer.pane && $0.tab == peer.tab && $0.visit == peer.visit && $0.directory == peer.directory
            })
        else {
            browser?.status.stringValue = "The selection or destination pane changed. Choose the transfer again."
            return false
        }
        let id = browser.operationCoordinator.transfers.enqueue(sources: intent.sources, destination: peer.directory,
            move: intent.move, title: intent.move ? "Moving to another pane…" : "Copying to another pane…",
            origin: browser, engine: intent.engine, metadataPolicy: intent.metadata, copyExecution: intent.execution)
        browser.status.stringValue = id == nil ? "The transfer queue is full or another command is active."
            : "\(intent.move ? "Move" : "Copy") to \(peer.directory.lastPathComponent) added to the queue."
        return id != nil
    }

    private func present(_ menu: NSMenu, browser: BrowserViewController) {
        let surface = browser.activeFileView
        let point = surface.convert(browser.view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        let anchor = surface.bounds.contains(point) ? point : NSPoint(x: 24, y: surface.bounds.minY + 24)
        menu.popUp(positioning: nil, at: anchor, in: surface)
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard menu?.items.contains(where: { $0 === item }) == true,
            let id = item.representedObject as? UUID else { return }
        chosen = id
    }
}
