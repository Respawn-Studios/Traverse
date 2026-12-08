import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import LocalStorage
@_spi(Qualification) import LocalStorage

/// The native source and sequence authorize a sealed selection. The marker is
/// only a dragged type for AppKit negotiation and is never decoded on hover.
@MainActor final class RemoteDownloadDragOffer {
    enum Selection {
        case single(SFTPFilePromiseExport)
        case batch(SFTPDownloadBatchPlan)
        case folder(SFTPFolderDownloadSelection)
        case smbFile(SMBDownloadSelection)
        case smbFiles(SMBDownloadBatchPlan)
        case smbFolder(SMBFolderDownloadSelection)
        case googleDrive(GoogleDriveBrowserTabController.DownloadDragSelection)
        case cloudFile(CloudLocalFileDrag.Selection)
    }
    let token: UUID, rows: IndexSet, selection: Selection
    weak var browser: BrowserViewController?, owner: SFTPTabController?, table: RemoteFileTableView?
    private weak var smbOwner: SMBTabController?
    private weak var driveOwner: GoogleDriveBrowserTabController?
    private weak var cloudOwner: CloudLocalFileDrag?
    private(set) var admitted = false
    private var writtenRows = Set<Int>()
    var wroteEveryRow: Bool {
        switch selection {
        case .single(let job): rows.count == 1 && job.hasPreparedWriter
        case .batch, .folder, .smbFile, .smbFiles, .smbFolder, .googleDrive, .cloudFile: writtenRows == Set(rows)
        }
    }

    init(browser: BrowserViewController, owner: SFTPTabController, rows: IndexSet,
         selection: Selection, token: UUID = UUID()) {
        self.browser = browser; self.owner = owner; table = owner.rows.table
        self.rows = rows; self.selection = selection; self.token = token
    }
    init(browser: BrowserViewController, owner: SMBTabController, rows: IndexSet, selection: Selection) {
        self.browser = browser; smbOwner = owner; table = owner.rows.table
        self.rows = rows; self.selection = selection; token = UUID()
    }
    init(browser: BrowserViewController, owner: GoogleDriveBrowserTabController, rows: IndexSet,
         selection: GoogleDriveBrowserTabController.DownloadDragSelection) {
        self.browser = browser; driveOwner = owner; table = owner.table
        self.rows = rows; self.selection = .googleDrive(selection); token = UUID()
    }

    init(browser: BrowserViewController, owner: CloudLocalFileDrag, rows: IndexSet, selection: CloudLocalFileDrag.Selection) {
        self.browser = browser
        cloudOwner = owner
        table = owner.table
        self.rows = rows
        self.selection = .cloudFile(selection)
        token = UUID()
    }
    func markerWriter(for row: Int) -> NSPasteboardItem {
        writtenRows.insert(row)
        let item = NSPasteboardItem()
        item.setString(token.uuidString, forType: RemoteDownloadDrag.pasteboardType)
        return item
    }
    func isCurrent() -> Bool {
        guard !admitted, let browser, let table, table.window != nil,
              table.selectedRowIndexes == rows, !browser.isBrowserSuspended,
              !ApplicationFileActivity.gate.isClosed else { return false }
        if case .googleDrive(let selected) = selection {
            return driveOwner?.isCurrentDownloadDrag(selected) == true
        }
        if case .cloudFile(let selected) = selection {
            return cloudOwner?.isCurrent(selected) == true
        }
        if let owner {
            guard SFTPFilePromiseFeature.internalAvailable, owner.rows.table === table,
                  browser.sftpTabs[browser.activeID] === owner, !owner.isClosing,
                  owner.session.latest.failure == nil else { return false }
        switch selection {
        case .single(let job):
            return rows.count == 1 && job.canReceiveInternal
                && job.candidate.matches(owner.rows.selectedDownload)
        case .batch(let plan):
            return (2...SFTPDownloadBatchPlan.maximumFiles).contains(rows.count)
                && RemoteBatchDownloadSource(owner)?.matchesSFTP(plan) == true
                && browser.remoteBatchDownload.canRequest(from: owner)
        case .folder(let selected):
            return rows.count == 1
                && Self.matchesFolder(selected, owner.rows.selectedFolderDownload)
                && browser.sftpFolderDownload.canRequest(from: owner)
        case .smbFile, .smbFiles, .smbFolder, .googleDrive, .cloudFile: return false
        }
        }
        guard RemoteDownloadDrag.smbAvailable, let owner = smbOwner, owner.rows.table === table,
              browser.smbTabs[browser.activeID] === owner, !owner.isClosing,
              owner.session.latest.failure == nil else { return false }
        switch selection {
        case .smbFile(let selected):
            return rows.count == 1 && Self.matchesFile(selected, owner.selectedDownload)
                && browser.smbDownload.canRequest(from: owner)
        case .smbFiles(let plan):
            return RemoteBatchDownloadSource(owner)?.matchesSMB(plan) == true
                && browser.remoteBatchDownload.canRequest(from: owner)
        case .smbFolder(let selected):
            return rows.count == 1 && Self.matchesFolder(selected, owner.selectedFolderDownload)
                && browser.smbFolderDownload.canRequest(from: owner)
        case .single, .batch, .folder, .googleDrive, .cloudFile: return false
        }
    }
    static func matchesFolder(_ selected: SFTPFolderDownloadSelection,
        _ current: SFTPFolderDownloadSelection?) -> Bool {
        current?.generation == selected.generation && current?.read == selected.read
            && current?.revision == selected.revision && current?.row == selected.row
    }
    static func matchesFile(_ selected: SMBDownloadSelection, _ current: SMBDownloadSelection?) -> Bool {
        current?.connection == selected.connection && current?.snapshot == selected.snapshot
            && current?.observation == selected.observation
    }
    static func matchesFolder(_ selected: SMBFolderDownloadSelection, _ current: SMBFolderDownloadSelection?) -> Bool {
        current?.connection == selected.connection && current?.snapshot == selected.snapshot
            && current?.observation == selected.observation
    }
    /// Reserve before entering the operation owner; native callbacks can
    /// reenter synchronously. A rejected admission leaves the offer retryable.
    func allowsDestination(_ directory: URL, in receiver: BrowserViewController, onFileCanvas: Bool) -> Bool {
        switch selection {
        case .googleDrive: onFileCanvas && driveOwner?.downloadDragDestination(directory, in: receiver) != nil
        case .cloudFile: onFileCanvas && cloudOwner?.destination(directory, in: receiver) != nil
        default: true
        }
    }

    var isOneDriveFile: Bool {
        if case .cloudFile = selection { return oneDriveOwner != nil }
        return false
    }

    func allowsDriveCopy(to receiver: GoogleDriveBrowserTabController, into child: GoogleDriveSelectedItem? = nil) -> Bool {
        guard isCurrent() else { return false }
        switch selection {
        case .googleDrive(let source): return child == nil && driveOwner?.allowsDraggedCopy(source, to: receiver) == true
        case .cloudFile(let source): return oneDriveOwner?.allowsDraggedCopy(source, to: receiver, into: child) == true
        default: return false
        }
    }

    func admitDriveCopy(to receiver: GoogleDriveBrowserTabController, into child: GoogleDriveSelectedItem? = nil) -> Bool {
        guard allowsDriveCopy(to: receiver, into: child) else { return false }
        admitted = true
        let accepted = switch selection {
        case .googleDrive(let source): driveOwner?.copyDraggedItem(source, to: receiver) == true
        case .cloudFile(let source): oneDriveOwner?.copyDraggedItem(source, to: receiver, into: child) == true
        default: false
        }
        if !accepted { admitted = false }
        return accepted
    }

    private var oneDriveOwner: OneDriveTabController? {
        guard let owner = browser?.currentOneDriveTab, owner.localFileDrag === cloudOwner else { return nil }
        return owner
    }

    private var dropboxOwner: DropboxTabController? {
        guard let owner = browser?.currentDropboxTab, owner.localFileDrag === cloudOwner else { return nil }
        return owner
    }

    private var webDAVOwner: WebDAVTabController? {
        guard let owner = browser?.currentWebDAVTab, owner.localFileDrag === cloudOwner else { return nil }
        return owner
    }

    private var pCloudOwner: PCloudAPITabController? {
        guard let owner = browser?.currentPCloudAPITab, owner.localFileDrag === cloudOwner else { return nil }
        return owner
    }

    func allowsOneDriveCopy(to receiver: OneDriveTabController, into child: OneDriveItem? = nil) -> Bool {
        guard isCurrent() else { return false }
        switch selection {
        case .googleDrive(let source):
            return driveOwner?.allowsDraggedCopy(source, to: receiver, into: child) == true
        case .cloudFile(let source):
            guard child == nil else { return false }
            if let dropboxOwner { return dropboxOwner.allowsDraggedCopy(source, to: receiver) }
            if let oneDriveOwner { return oneDriveOwner.allowsDraggedCopy(source, to: receiver) }
            if let webDAVOwner { return webDAVOwner.allowsDraggedCopy(source, to: receiver) }
            if let pCloudOwner { return pCloudOwner.allowsDraggedCopy(source, to: receiver) }
            return false
        default: return false
        }
    }

    func admitOneDriveCopy(to receiver: OneDriveTabController, into child: OneDriveItem? = nil) -> Bool {
        guard allowsOneDriveCopy(to: receiver, into: child) else { return false }
        admitted = true
        let accepted: Bool
        switch selection {
        case .googleDrive(let source):
            accepted = driveOwner?.copyDraggedItem(source, to: receiver, into: child) == true
        case .cloudFile(let source):
            if let dropboxOwner { accepted = dropboxOwner.copyDraggedItem(source, to: receiver) }
            else if let oneDriveOwner { accepted = oneDriveOwner.copyDraggedItem(source, to: receiver) }
            else if let webDAVOwner { accepted = webDAVOwner.copyDraggedItem(source, to: receiver) }
            else if let pCloudOwner { accepted = pCloudOwner.copyDraggedItem(source, to: receiver) }
            else { accepted = false }
        default: accepted = false
        }
        if !accepted { admitted = false }
        return accepted
    }

    func allowsDropboxCopy(to receiver: DropboxTabController) -> Bool {
        guard isCurrent() else { return false }
        switch selection {
        case .googleDrive(let source):
            return driveOwner?.allowsDraggedCopy(source, to: receiver) == true
        case .cloudFile(let source):
            if let oneDriveOwner { return oneDriveOwner.allowsDraggedCopy(source, to: receiver) }
            if let webDAVOwner { return webDAVOwner.allowsDraggedCopy(source, to: receiver) }
            if let pCloudOwner { return pCloudOwner.allowsDraggedCopy(source, to: receiver) }
            return false
        default: return false
        }
    }

    func admitDropboxCopy(to receiver: DropboxTabController) -> Bool {
        guard allowsDropboxCopy(to: receiver) else { return false }
        admitted = true
        let accepted: Bool
        switch selection {
        case .googleDrive(let source):
            accepted = driveOwner?.copyDraggedItem(source, to: receiver) == true
        case .cloudFile(let source):
            if let oneDriveOwner { accepted = oneDriveOwner.copyDraggedItem(source, to: receiver) }
            else if let webDAVOwner { accepted = webDAVOwner.copyDraggedItem(source, to: receiver) }
            else if let pCloudOwner { accepted = pCloudOwner.copyDraggedItem(source, to: receiver) }
            else { accepted = false }
        default: accepted = false
        }
        if !accepted { admitted = false }
        return accepted
    }

    func allowsNextcloudCopy(to receiver: WebDAVTabController) -> Bool {
        guard isCurrent() else { return false }
        switch selection {
        case .googleDrive(let source):
            return driveOwner?.allowsDraggedCopy(source, to: receiver) == true
        case .cloudFile(let source):
            if let oneDriveOwner { return oneDriveOwner.allowsDraggedCopy(source, to: receiver) }
            if let dropboxOwner { return dropboxOwner.allowsDraggedCopy(source, to: receiver) }
            return false
        default: return false
        }
    }

    func admitNextcloudCopy(to receiver: WebDAVTabController) -> Bool {
        guard allowsNextcloudCopy(to: receiver) else { return false }
        admitted = true
        let accepted: Bool
        switch selection {
        case .googleDrive(let source):
            accepted = driveOwner?.copyDraggedItem(source, to: receiver) == true
        case .cloudFile(let source):
            if let oneDriveOwner { accepted = oneDriveOwner.copyDraggedItem(source, to: receiver) }
            else if let dropboxOwner { accepted = dropboxOwner.copyDraggedItem(source, to: receiver) }
            else { accepted = false }
        default: accepted = false
        }
        if !accepted { admitted = false }
        return accepted
    }

    func allowsPCloudCopy(to receiver: PCloudAPITabController) -> Bool {
        guard isCurrent(), receiver.canReceiveLocalFile else { return false }
        switch selection {
        case .cloudFile(let source):
            if let pCloudOwner, pCloudOwner !== receiver { return pCloudOwner.allowsDraggedCopy(source, to: receiver) }
            if let oneDriveOwner { return oneDriveOwner.canStageDraggedCopy(source) }
            if let dropboxOwner { return dropboxOwner.canStageDraggedCopy(source) }
            return false
        default: return false
        }
    }

    func admitPCloudCopy(to receiver: PCloudAPITabController) -> Bool {
        guard allowsPCloudCopy(to: receiver) else { return false }
        admitted = true
        let accepted: Bool
        switch selection {
        case .cloudFile(let source):
            if let pCloudOwner, pCloudOwner !== receiver { accepted = pCloudOwner.copyDraggedItem(source, to: receiver) }
            else if let oneDriveOwner { accepted = oneDriveOwner.stageDraggedCopy(source, to: receiver) }
            else if let dropboxOwner { accepted = dropboxOwner.stageDraggedCopy(source, to: receiver) }
            else { accepted = false }
        default: accepted = false
        }
        if !accepted { admitted = false }
        return accepted
    }

    weak var universalSource: (any RemoteTransferSource)?

    /// Resolves any participating remote/cloud tab controller that conforms to `RemoteTransferSource`.
    var resolvedTransferSource: (any RemoteTransferSource)? {
        if let universalSource { return universalSource }
        if let sftp = owner { return sftp }
        if let smb = smbOwner { return smb }
        if let drive = driveOwner { return drive }
        if let oneDrive = oneDriveOwner { return oneDrive }
        if let dropbox = dropboxOwner { return dropbox }
        if let pCloud = pCloudOwner { return pCloud }
        if let webDAV = webDAVOwner { return webDAV }
        if let s3 = browser?.currentS3BucketTab, s3.table === table { return s3 }
        if let seafile = browser?.currentSeafileTab, seafile.table === table { return seafile }
        if let kDrive = browser?.currentKDriveAPITab, kDrive.table === table { return kDrive }
        if let koofr = browser?.currentKoofrAPITab, koofr.table === table { return koofr }
        return nil
    }

    func allowsUniversalTransfer(to receiver: any RemoteTransferReceiver, intoFolderRow: Int? = nil) -> Bool {
        guard isCurrent(), let source = resolvedTransferSource else { return false }
        if (source as AnyObject) === (receiver as AnyObject) { return false }
        return RemoteTransferBridge.shared.canTransfer(from: source, to: receiver, intoFolderRow: intoFolderRow)
    }

    func admitUniversalTransfer(
        to receiver: any RemoteTransferReceiver,
        intoFolderRow: Int? = nil,
        statusHandler: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard !admitted, isCurrent(), let source = resolvedTransferSource else { return false }
        if (source as AnyObject) === (receiver as AnyObject) { return false }
        admitted = true
        if RemoteTransferBridge.shared.transfer(from: source, to: receiver, intoFolderRow: intoFolderRow, statusHandler: statusHandler) {
            return true
        }
        admitted = false
        return false
    }

    func admit(to destination: ArchiveExtractionDestination, in receiver: BrowserViewController,
        current: @escaping @MainActor () -> Bool) -> Bool {
        guard isCurrent(), let browser, current() else { return false }
        admitted = true
        let accepted: Bool
        switch selection {
        case .single(let job): accepted = job.requestInternal(to: destination, current: current)
        case .batch(let plan):
            guard let owner else { admitted = false; return false }
            accepted = browser.remoteBatchDownload.requestDropped(from: owner, expected: plan,
                destination: destination, current: current)
        case .folder(let selected):
            guard let owner else { admitted = false; return false }
            accepted = browser.sftpFolderDownload.requestDropped(from: owner, expected: selected,
                destination: destination, current: current)
        case .smbFile(let selected):
            guard let owner = smbOwner else { admitted = false; return false }
            accepted = browser.smbDownload.requestDropped(from: owner, expected: selected,
                destination: destination, current: current)
        case .smbFiles(let plan):
            guard let owner = smbOwner else { admitted = false; return false }
            accepted = browser.remoteBatchDownload.requestDropped(from: owner, expected: plan,
                destination: destination, current: current)
        case .smbFolder(let selected):
            guard let owner = smbOwner else { admitted = false; return false }
            accepted = browser.smbFolderDownload.requestDropped(from: owner, expected: selected,
                destination: destination, current: current)
        case .googleDrive(let selected):
            accepted = driveOwner?.downloadDroppedItems(selected, to: destination, in: receiver) == true
        case .cloudFile(let selected):
            accepted = cloudOwner?.copy(selected, to: destination, in: receiver) == true
        }
        if !accepted { admitted = false }
        return accepted
    }
}

@MainActor enum RemoteDownloadDrag {
    static let smbEnabledInPreview = true
    static var smbAvailable: Bool {
        guard RemoteDownloadPublicationFeature.smbSingleFileAvailable, SMBDownloadFeature.available else { return false }
        #if DEBUG
        if SMBDownloadFeature.qualifying { return true }
        #endif
        return smbEnabledInPreview
    }
    nonisolated static let pasteboardType = NSPasteboard.PasteboardType("com.respawnstudios.traverse.remote-selected-download")
    private final class Active {
        weak var table: RemoteFileTableView?, offer: RemoteDownloadDragOffer?
        let sequence: Int, board: NSPasteboard.Name, revision: Int
        let types: [[NSPasteboard.PasteboardType]]
        init(table: RemoteFileTableView, offer: RemoteDownloadDragOffer,
             sequence: Int, board: NSPasteboard.Name, revision: Int,
             types: [[NSPasteboard.PasteboardType]]) {
            self.table = table; self.offer = offer; self.sequence = sequence
            self.board = board; self.revision = revision; self.types = types
        }
    }
    private static var active: [ObjectIdentifier: Active] = [:]
    static func begin(_ offer: RemoteDownloadDragOffer, session: NSDraggingSession) -> Bool {
        begin(offer, board: session.draggingPasteboard, sequence: session.draggingSequenceNumber)
    }
    private static func begin(_ offer: RemoteDownloadDragOffer, board: NSPasteboard, sequence: Int) -> Bool {
        guard offer.isCurrent(), offer.wroteEveryRow, let table = offer.table else { return false }
        guard let items = board.pasteboardItems, items.count == offer.rows.count,
              items.allSatisfy({ $0.types.contains(pasteboardType) }) else { return false }
        active[ObjectIdentifier(table)] = Active(table: table, offer: offer,
            sequence: sequence, board: board.name,
            revision: board.changeCount, types: items.map(\.types))
        return true
    }
    #if DEBUG
    static func beginForVerification(_ offer: RemoteDownloadDragOffer, board: NSPasteboard, sequence: Int) -> Bool {
        guard offer.browser?.isControlledVerification == true else { return false }
        return begin(offer, board: board, sequence: sequence)
    }
    #endif
    static func end(table: RemoteFileTableView, sequence: Int) {
        let key = ObjectIdentifier(table)
        if active[key]?.sequence == sequence { active[key] = nil }
    }
    static func capture(_ info: NSDraggingInfo) -> RemoteDownloadDragOffer? {
        guard info.draggingSourceOperationMask.contains(.copy),
              let table = info.draggingSource as? RemoteFileTableView,
              let source = active[ObjectIdentifier(table)], source.table === table,
              source.sequence == info.draggingSequenceNumber, let offer = source.offer,
              offer.table === table, offer.isCurrent() else { return nil }
        let board = info.draggingPasteboard
        // Inspect bounded type metadata only. No untrusted pasteboard string,
        // URL, or lazy file-promise representation is read during negotiation.
        guard board.name == source.board, board.changeCount == source.revision,
              let items = board.pasteboardItems, items.count == offer.rows.count,
              items.map(\.types) == source.types,
              items.allSatisfy({ $0.types.contains(pasteboardType) }),
              board.changeCount == source.revision, offer.isCurrent() else { return nil }
        return offer
    }
}

