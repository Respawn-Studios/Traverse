import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class S3BucketTabController: NSView, RemoteTransferSource, RemoteTransferReceiver {
    private static let stopUploadNotice = "Stopping. Check S3 Activity for any submitted upload."
    private static let stopReadNotice = "S3 request stopped."
    let root: S3BucketLocation
    let serverName: String
    let service: S3ObjectStorageService
    let reconnectIdentity: S3ReconnectIdentity
    fileprivate(set) var savedShortcut: S3SavedConnection.SavedShortcut?
    let listing = CloudFileListingView()
    private(set) lazy var localFileDrag = makeLocalFileDrag()
    var table: RemoteFileTableView { listing.table }
    var scroll: NSScrollView { listing.scroll }

    private let session: S3BucketSession
    private weak var browser: BrowserViewController?
    private var prepared: S3BucketPage?
    private var selectAfterNavigation: UUID?
    private var request: (id: UUID, task: Task<Void, Never>, stopNotice: String)?
    private struct DraftPublication: Sendable {
        let outcome: S3UploadOutcome
        let refreshed: S3BucketPage?
    }
    struct DeletedObjectChoice: Sendable {
        let id: UUID
        var copyToS3 = false
    }
    private enum DeletedObjectResult: Sendable {
        case status(String)
        case copied(S3UploadOutcome, S3BucketPage?, String)
    }
    private var draftPublication: (id: UUID, task: Task<DraftPublication, Error>)?
    private var activityRead: (id: UUID, task: Task<Void, Never>)?
    private var snapshots: [UUID: NativeTextSnapshotController] = [:]
    private let versions = CloudVersionPresentation()
    private var versionReport: (count: CloudVersionPresentation.ReportedCount, glacierArchiveCount: Int)?
    private let rasters = CloudRasterPresentation()
    private var acceptedDrops: [LocalFileDropKey] = []
    private var archiveReview: S3ArchiveReview?
    private var lastCheckedVersioning: S3BucketVersioning?
    private var lastCheckedPublicAccess: S3BucketPublicAccess?
    private var lastCheckedEncryption: S3BucketEncryption?
    private var lastCheckedLifecycle: S3BucketLifecycle?
    private var lastCheckedBucketObjectLock: S3BucketObjectLock?
    private var lastCheckedWasabiCompliance: (page: UUID, status: WasabiBucketCompliance.Status)?
    private var lastCheckedObjectLifecycle: (page: UUID, item: UUID, report: S3ObjectLockStatus)?
    private(set) var page: S3BucketPage?
    private(set) var notice: String?
    private(set) var hasFailure = false
    private(set) var isConnected = true
    private(set) var hasUploadActivity = false
    private(set) var hasAWSOriginalSaveActivity = false
    private(set) var hasEarlierVersionActivity = false
    private(set) var activityUnavailable = false
    private(set) var transferProgress: BrowserViewController.StatusContextProgress?

    var isLoading: Bool { request != nil || draftPublication != nil }
    var canStop: Bool { request?.task.isCancelled == false || draftPublication?.task.isCancelled == false }
    fileprivate var reportedVersions: String? {
        guard let versionReport, let caption = versionReport.count.caption(for: page?.id, selection: listing.selectionRevision)
        else { return nil }
        let archived = versionReport.glacierArchiveCount
        return archived > 0 ? caption + " · \(archived.formatted()) in Glacier archive storage" : caption
    }
    fileprivate var versioningCaption: String? {
        guard isConnected, let lastCheckedVersioning else { return nil }
        return switch lastCheckedVersioning.state {
        case .neverEnabled: "Versioning off"
        case .enabled: "Versioning on"
        case .suspended: "Versioning suspended"
        }
    }
    fileprivate var versioningDetails: String? {
        guard let versioningCaption, let report = lastCheckedVersioning else { return nil }
        let detail = "Last checked · " + versioningCaption
        return switch report.mfaDelete {
        case .enabled: detail + " · MFA Delete enabled"
        case .disabled: detail + " · MFA Delete disabled"
        case nil: detail
        }
    }
    fileprivate var wasabiComplianceCaption: String? {
        guard isConnected, offersWasabiCompliance, let lastCheckedWasabiCompliance,
              page?.id == lastCheckedWasabiCompliance.page else { return nil }
        return lastCheckedWasabiCompliance.status == .enabled ? "Wasabi Compliance enabled" : "Wasabi Compliance disabled"
    }
    fileprivate var publicAccessCaption: String? {
        guard isConnected, let access = lastCheckedPublicAccess else { return nil }
        let enabled = [access.blocksNewPublicACLs, access.ignoresPublicACLs, access.blocksNewPublicPolicies,
            access.restrictsPublicBuckets].count(where: { $0 })
        return "Block Public Access \(enabled)/4"
    }
    fileprivate var encryptionCaption: String? {
        guard isConnected, let mode = lastCheckedEncryption?.algorithm else { return nil }
        let label = switch mode {
        case .s3Managed: "SSE-S3"
        case .kms: "SSE-KMS"
        case .dualLayerKMS: "DSSE-KMS"
        }
        return "Default \(label)"
    }
    fileprivate var objectLifecycleCaption: String? {
        guard let checked = lastCheckedObjectLifecycle, page?.id == checked.page, selected?.id == checked.item
        else { return nil }
        if let expiry = checked.report.lifecycleExpiry {
            return "Lifecycle expiry \(expiry.formatted(date: .abbreviated, time: .omitted))"
        }
        return checked.report.replication.map { "Replication · " + Self.replicationText($0) }
    }

    fileprivate var bucketLifecycleCaption: String? {
        guard isConnected, offersBucketSettings, let count = lastCheckedLifecycle?.enabledRules else { return nil }
        return "\(count.formatted()) enabled lifecycle \(count == 1 ? "rule" : "rules")"
    }

    fileprivate var bucketObjectLockCaption: String? {
        guard isConnected, offersBucketSettings, let report = lastCheckedBucketObjectLock else { return nil }
        if let retention = report.defaultRetention { return "Default retention · " + Self.bucketLockPeriod(retention.period) }
        if let hold = report.defaultEventHold { return "Default event hold · " + Self.bucketLockPeriod(hold) }
        return "Object Lock enabled"
    }

    private static func bucketLockPeriod(_ period: S3BucketObjectLock.Period) -> String {
        switch period {
        case .days(let count): "\(count.formatted()) \(count == 1 ? "day" : "days")"
        case .years(let count): "\(count.formatted()) \(count == 1 ? "year" : "years")"
        }
    }

    private static func replicationText(_ state: S3ObjectLockStatus.Replication) -> String {
        switch state {
        case .pending: "Pending"
        case .completed: "Completed"
        case .failed: "Failed"
        case .replica: "Replica"
        }
    }
    var canShowProperties: Bool { !isLoading && selected != nil && currentBrowser != nil }
    var hasDownloadGroup: Bool { downloadGroup != nil }
    var canDownload: Bool {
        !isLoading && !hasFailure && currentBrowser?.isReadOnlyFileSession == false
            && currentBrowser?.recoverableFileOperations != nil && (selected.map(canDownloadItem) == true || hasDownloadGroup)
    }
    var canDownloadFolder: Bool {
        guard canShowProperties, isConnected, !hasFailure, let selected, page?.canDownloadFolder(selected) == true,
              let browser = currentBrowser, browser.isActiveCommandPane, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil else { return false }
        return RemoteDownloadPublicationFeature.qualifiesPublicQuarantineFolderDownload
    }
    var canCheckArchiveAvailability: Bool {
        canShowProperties && isConnected && !hasFailure && page?.folder.nameSearch == nil
            && selected?.canCheckArchiveAvailability == true && currentBrowser?.isActiveCommandPane == true
    }
    var canDownloadRestoredArchive: Bool {
        guard canCheckArchiveAvailability, let review = currentArchiveReview, review.canDownload,
              !review.requiresDownloadStaging || downloadStagingDirectory != nil,
              currentBrowser?.isReadOnlyFileSession == false else { return false }
        return currentBrowser?.recoverableFileOperations != nil
    }
    var canReviewArchiveRestores: Bool {
        session.allowsArchiveRestores && isConnected && !isLoading && currentBrowser?.isActiveCommandPane == true
            && page?.canReviewArchiveRestores == true && archiveRestoreHistory != nil
    }
    var canReviewAWSOriginalSaves: Bool {
        ApplicationS3Bucket.allowsAWSOriginalTextSave && isConnected && request == nil
            && page?.canReviewEarlierTextPromotions == true && awsOriginalSaveHistory != nil
    }

    var canReviewR2OriginalSaves: Bool {
        guard session.allowsR2OriginalTextSave, isConnected, !isLoading,
              currentBrowser?.isActiveCommandPane == true, let page, page.service == .cloudflare,
              page.folder.nameSearch == nil else { return false }
        return r2OriginalSaveHistory != nil
    }
    var canRequestArchiveRestore: Bool {
        canReviewArchiveRestores && canCheckArchiveAvailability && page?.canUpload == true
            && page?.allowsArchiveRestoreRequests == true
            && currentBrowser?.isReadOnlyFileSession == false && currentArchiveReview?.canRequestRestore == true
            && selected.map { S3BucketSession.acceptsUploadName($0.name) } == true
    }
    private var currentArchiveReview: S3ArchiveReview? {
        guard let archiveReview, let selected, let page, archiveReview.matches(selected, in: page) else { return nil }
        return archiveReview
    }
    var archiveCaption: String? {
        guard let review = currentArchiveReview else { return nil }
        return switch review.availability {
        case .archived: canRequestArchiveRestore ? "Archived · Ready to request a restore" : "Archived · Restore in Amazon S3 to retrieve it"
        case .restoring: "Amazon S3 is restoring this object"
        case .restored(let until) where until > .now:
            "Restored until \(until.formatted(date: .abbreviated, time: .shortened))"
        case .restored, .expired: "The restored copy has expired"
        case .unreported: "Amazon S3 didn’t report a usable restore status"
        }
    }
    private func canDownloadItem(_ item: S3BucketItem) -> Bool {
        item.canDownload && (!item.requiresDownloadStaging || downloadStagingDirectory != nil)
    }

    private var downloadStagingDirectory: URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return downloadStagingForVerification }
        #endif
        return AppStorageLocations.stateDirectory
    }
    var canOpenSelection: Bool {
        guard canShowProperties, let item = selected else { return false }
        if page?.folder.nameSearch != nil { return item.canShowInFolder }
        return item.isFolder || item.canPreviewImage || snapshots.count < 8 && item.canReadText
            && EditorOpeningSupport.key(forFilename: item.name).map(EditorOpeningSupport.extensions.contains) == true
    }
    var canOpenFolderInNewTab: Bool {
        guard isConnected, !hasFailure, page?.reconnectIdentity.scalewayProjectID == nil,
              canOpenSelection, selected?.folderToOpenInNewTab != nil, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(in: window)
    }
    var canOpenCurrentFolderInNewTab: Bool {
        guard isConnected, !isLoading, !hasFailure, let page, page.canOpenCurrentFolderInNewTab,
              let browser = currentBrowser, browser.location == .s3Bucket(page.folder),
              let window = browser.viewIfLoaded?.window else { return false }
        return canPresentFolderTab(in: window, requiresFileFocus: false)
    }
    var openFolderTabTitle: String { page?.folder.nameSearch == nil ? "Open Folder in New Tab" : "Show in Folder in New Tab" }
    var canEditLocalCopy: Bool {
        guard LocalTextEditorFeature.ordinaryEnabled, canShowProperties, let selected, selected.canReadText,
              let browser = currentBrowser, browser.hasFileCommandFocus, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil, let window = browser.viewIfLoaded?.window,
              window.attachedSheet == nil, !(window.firstResponder is NSTextView) else { return false }
        return EditorOpeningSupport.supportsExplicitTextDraft(forFilename: selected.name)
    }
    var offersNameSearch: Bool { service == .amazon }
    var canFindNames: Bool {
        offersNameSearch && isConnected && !isLoading && !hasFailure && page != nil && page?.folder.nameSearch == nil
            && currentBrowser?.isActiveCommandPane == true
    }
    var canCopyFolderAddress: Bool { canCopyAddress && page?.folderAddress != nil }
    var canCopyObjectAddress: Bool { canCopyAddress && selectedObjectAddress != nil }
    private var selectedObjectAddress: String? {
        guard let selected else { return nil }
        return page?.objectAddress(for: selected)
    }
    private var canCopyAddress: Bool {
        guard isConnected, !isLoading, !hasFailure,
              let browser = currentBrowser, browser.isActiveCommandPane, let window = browser.viewIfLoaded?.window
        else { return false }
        return window.attachedSheet == nil && !(window.firstResponder is NSTextView)
    }
    var offersAmazonVersionHistory: Bool { service == .amazon && page?.folder.nameSearch == nil }
    var offersVersionHistory: Bool {
        if offersAmazonVersionHistory { return true }
        #if DEBUG
        guard ApplicationS3Bucket.available, AppFeatureAvailability.policy.edition == .development else { return false }
        if service == .scaleway { return page?.canBrowseScalewayVersions == true }
        return (service == .backblaze || service == .digitalOcean || service == .wasabi)
            && page?.service == service && page?.folder.nameSearch == nil
        #else
        return false
        #endif
    }
    var canBrowseVersions: Bool {
        offersVersionHistory && isConnected && !hasFailure && canShowProperties && selected?.canDownload == true
            && currentBrowser?.isActiveCommandPane == true
    }
    var offersEarlierVersionCopy: Bool {
        offersVersionHistory && (service == .amazon && offersUploadCommands || service == .scaleway && offersScalewayUpload)
    }
    var canCopyEarlierVersion: Bool { offersEarlierVersionCopy && canBrowseVersions && canChooseUploadFile }
    var copyEarlierVersionTitle: String {
        service == .scaleway ? "Copy Earlier Version in Scaleway" : "Copy Earlier S3 Version"
    }
    var canReviewEarlierVersionActivity: Bool {
        isConnected && !isLoading && currentBrowser?.isActiveCommandPane == true && offersEarlierVersionActivity
            && earlierVersionHistory != nil
    }
    private var offersEarlierVersionActivity: Bool {
        ApplicationS3Bucket.allowsAWSVersionPromotion && page?.canReviewEarlierTextPromotions == true
    }
    var canInspectObjectVersionMetadata: Bool {
        canCopyAddress && selected.map { page?.canCheckObjectVersionMetadata($0) == true } == true
    }
    var offersDeletedObjects: Bool { page?.canReviewDeletedObjects == true }
    var canReviewDeletedObjects: Bool {
        offersDeletedObjects && isConnected && !isLoading && !hasFailure && currentBrowser?.isActiveCommandPane == true
    }
    var offersBucketSettings: Bool { page?.canCheckBucketSettings == true }
    var canCheckBucketVersioning: Bool { offersBucketSettings && canCopyAddress }
    var canShowBucketSettings: Bool {
        guard canCheckBucketVersioning, let window = currentBrowser?.viewIfLoaded?.window else { return false }
        return canPresentMetadata(in: window)
    }
    var offersScalewayVersioning: Bool {
        #if DEBUG
        guard ApplicationS3Bucket.available, AppFeatureAvailability.policy.edition == .development,
              let page, page.canCheckScalewayVersioning, let browser = currentBrowser else { return false }
        return browser.location == .s3Bucket(page.folder)
        #else
        false
        #endif
    }
    var canCheckScalewayVersioning: Bool {
        guard offersScalewayVersioning, canCopyAddress, let window = currentBrowser?.viewIfLoaded?.window else { return false }
        return canPresentMetadata(in: window)
    }
    var offersWasabiCompliance: Bool {
        #if DEBUG
        guard ApplicationS3Bucket.available, AppFeatureAvailability.policy.edition == .development,
              let page, page.canCheckWasabiCompliance, let browser = currentBrowser else { return false }
        return browser.location == .s3Bucket(page.folder)
        #else
        false
        #endif
    }
    var canCheckWasabiCompliance: Bool {
        guard offersWasabiCompliance, canCopyAddress, let window = currentBrowser?.viewIfLoaded?.window else { return false }
        return canPresentMetadata(in: window)
    }

    var offersBackblazeLifecycle: Bool {
        #if DEBUG
        guard ApplicationS3Bucket.available, AppFeatureAvailability.policy.edition == .development,
              let page, page.canCheckBackblazeLifecycle, let browser = currentBrowser else { return false }
        return browser.location == .s3Bucket(page.folder)
        #else
        false
        #endif
    }

    var canCheckBackblazeLifecycle: Bool {
        guard offersBackblazeLifecycle, canCopyAddress, let window = currentBrowser?.viewIfLoaded?.window else { return false }
        return canPresentMetadata(in: window)
    }

    var canCopyToLocalPane: Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane else { return false }
        if canDownloadFolder, let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        guard canDownload else { return false }
        if let selected { return CloudDownloadPresentation.canCopyToPane(named: selected.name, from: browser) }
        return !CloudDownloadPresentation.paneDestinations(from: browser).isEmpty
    }
    var localPaneCopyTitle: String { selected?.isFolder == true ? "Copy Folder to Local Pane…" : "Copy to Local Pane…" }
    var canCopyToNextcloudPane: Bool {
        guard canShowProperties, !hasFailure, let selected, selected.canCopyToNextcloud, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentPaneCopy(in: window) else { return false }
        return !WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window,
            requiringStaging: selected.nextcloudCopyRequiresStaging).isEmpty
    }
    var canCopyToS3Pane: Bool {
        guard canShowProperties, !hasFailure, let selected, let page, page.canProvidePaneCopy(selected),
              let browser = currentBrowser, let window = browser.viewIfLoaded?.window, canPresentPaneCopy(in: window)
        else { return false }
        return !Self.copyDestinations(from: browser, in: window, matching: page).isEmpty
    }

    private func canPresentPaneCopy(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
              !browser.isReadOnlyFileSession, window.attachedSheet == nil, !(window.firstResponder is NSTextView) else { return false }
        return browser.isControlledVerification || (window.isKeyWindow && window.isVisible)
    }
    var selectedTextForPaneComparison: ConnectedTextComparisonSelection? {
        guard canShowProperties, let page, let selected, selected.canReadText, let browser = currentBrowser,
              EditorOpeningSupport.key(forFilename: selected.name).map(EditorOpeningSupport.extensions.contains) == true else { return nil }
        var checked: S3TextComparisonSnapshot?
        return .init(name: selected.name, provider: service.name, folderName: page.folder.name,
            isCurrent: listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.canShowProperties == true && self?.page?.id == page.id && self?.selected?.id == selected.id
            }, read: { [session] in
                let snapshot = try await session.readTextForComparison(selected, in: page, matching: checked)
                checked = snapshot
                return snapshot.contents
            }, validate: { [session] in
                guard let checked else { throw S3Failure.changed }
                try await session.validateTextComparison(checked, item: selected, in: page)
            })
    }
    var offersUploadCommands: Bool { page?.canReviewUploads == true }
    private var offersScalewayActivity: Bool {
        ApplicationS3Bucket.allowsScalewayProjects && page?.canReviewScalewayUploads == true
    }
    var offersUploadActivity: Bool { offersUploadCommands || offersScalewayActivity }
    var canReviewUploads: Bool {
        isConnected && !isLoading && currentBrowser != nil && offersUploadActivity && uploadHistory != nil
    }
    var canUploadFile: Bool {
        canReviewUploads && !hasFailure && page?.canUpload == true && currentBrowser?.isReadOnlyFileSession == false
    }
    private var offersScalewayUpload: Bool { offersScalewayActivity && page?.canUploadScalewayFile == true }
    private var canUploadScalewayFile: Bool {
        offersScalewayUpload && canReviewUploads && !hasFailure && currentBrowser?.isReadOnlyFileSession == false
    }
    var offersFileUpload: Bool { offersUploadCommands || offersScalewayUpload }
    var canChooseUploadFile: Bool { canUploadFile || canUploadScalewayFile }
    private var uploadProviderName: String {
        switch service {
        case .scaleway: "Scaleway"
        case .cloudflare: service.name
        default: "S3"
        }
    }
    var fileUploadTitle: String { "Upload to \(uploadProviderName)…" }
    var uploadActivityTitle: String { offersScalewayActivity ? "Scaleway Upload Activity" : "S3 Activity" }
    var offersLocalFolderUpload: Bool { offersUploadCommands && page?.service == .amazon }
    var canCreateFolder: Bool { canCreate(.folder) }
    var canCreateTextFile: Bool { canCreate(.textFile) }
    private func canCreate(_ kind: S3EmptyItemKind) -> Bool {
        canChooseUploadFile && page?.canCreate(kind) == true && currentBrowser?.hasFileCommandFocus == true
    }
    var canUploadLocalFolder: Bool { canReceiveLocalFolder && currentBrowser?.hasFileCommandFocus == true }
    private var canReceiveLocalFolder: Bool { canUploadFile && page?.canUploadLocalFolder == true }
    var canImportLocalCopies: Bool { canUploadFile && (page?.service == .amazon || page?.service == .cloudflare) }
    private var canAcceptLocalFileOffer: Bool { canImportLocalCopies || canUploadScalewayFile }
    func canReceiveLocalPaneFiles(_ count: Int) -> Bool {
        canAcceptLocalFileOffer && (1...CloudUploadGroupReport.maximumFiles).contains(count)
    }
    var canPasteLocalFiles: Bool { canAcceptLocalFileOffer && currentBrowser?.canPasteLocalCopies == true }
    private var canReceivePaneCopy: Bool { canUploadFile && (page?.service == .amazon || page?.service == .cloudflare) }
    var canDuplicateSelection: Bool {
        guard canChooseUploadFile, currentBrowser?.hasFileCommandFocus == true, let page, let selected else { return false }
        return page.canDuplicate(selected)
    }

    private var uploadHistory: S3UploadHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return uploadHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { S3UploadHistory(stateDirectory: $0) }
    }

    private var archiveRestoreHistory: S3ArchiveRestoreHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return archiveRestoreHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { S3ArchiveRestoreHistory(stateDirectory: $0) }
    }

    private var earlierVersionHistory: S3EarlierTextPromotionHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return earlierVersionHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { S3EarlierTextPromotionHistory(stateDirectory: $0) }
    }

    private var awsOriginalSaveHistory: S3AWSOriginalTextSaveHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return awsOriginalSaveHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { S3AWSOriginalTextSaveHistory(stateDirectory: $0) }
    }

    private var r2OriginalSaveHistory: R2OriginalTextSaveHistory? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return r2OriginalSaveHistoryForVerification }
        #endif
        return AppStorageLocations.stateDirectory.map { R2OriginalTextSaveHistory(stateDirectory: $0) }
    }

    private var selected: S3BucketItem? {
        guard let index = listing.selectedSourceIndex, let items = page?.items, items.indices.contains(index) else { return nil }
        return items[index]
    }

    private var downloadGroup: CloudDownloadGroup<S3BucketItem>? {
        listing.downloadGroup(from: page?.items ?? [], maximumFileBytes: Int64(S3BucketSession.maximumAmazonDownloadBytes),
            accepting: canDownloadItem)
    }

    private var currentBrowser: BrowserViewController? {
        guard let browser, !browser.isBrowserSuspended, browser.currentS3BucketTab === self,
              case .s3Bucket(let folder) = browser.location, folder.connectionID == root.connectionID else { return nil }
        return browser
    }

    init(session: S3BucketSession, page: S3BucketPage, initiallySelecting selection: UUID? = nil,
         savedShortcut: S3SavedConnection.SavedShortcut? = nil) {
        self.session = session
        root = page.folder
        serverName = page.serverName
        service = page.service
        reconnectIdentity = page.reconnectIdentity
        self.savedShortcut = savedShortcut
        prepared = page
        selectAfterNavigation = selection
        super.init(frame: .zero)
        table.target = self
        table.doubleAction = #selector(activateSelection)
        table.onOpen = { [weak self] in self?.activateSelection() }
        table.onBack = { [weak self] in self?.browser?.goBack(nil) }
        table.onUp = { [weak self] in self?.browser?.goUp(nil) }
        table.onQuickLook = { [weak self] in self?.quickLookSelection() }
        table.pasteAllowed = { [weak self] in self?.canPasteLocalFiles == true }
        table.onPaste = { [weak self] in self?.pasteLocalCopies() }
        table.registerForDraggedTypes([.fileURL, RemoteDownloadDrag.pasteboardType])
        listing.allowsFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.allowsUniversalTransfer(to: self, intoFolderRow: nil)
            }
            return self.checkedLocalDrop(info) != nil
        }
        listing.acceptFileDrop = { [weak self] info in
            guard let self else { return false }
            if let remote = RemoteDownloadDrag.capture(info) {
                return remote.admitUniversalTransfer(to: self, intoFolderRow: nil) { [weak self] msg in
                    self?.notice = msg
                    self?.currentBrowser?.renderS3BucketStatus()
                }
            }
            return self.acceptLocalDrop(info)
        }
        table.setAccessibilityLabel("Objects in this S3 folder")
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
        listing.selectionDidChange = { [weak self] in
            guard let self else { return }
            if !isLoading { notice = nil }
            currentBrowser?.renderS3BucketStatus()
        }
        pin(listing, inside: self)
    }

    required init?(coder: NSCoder) { nil }

    private func makeLocalFileDrag() -> CloudLocalFileDrag {
        CloudLocalFileDrag(listing: listing,
            browser: { [weak self] in self?.currentBrowser },
            selected: { [weak self] in
                guard let self, isConnected, let page, let selected,
                      canDownloadItem(selected) || selected.isFolder && canDownloadFolder
                else { return nil }
                return .init(page: page.id, item: selected.id, name: selected.name, isFolder: selected.isFolder)
            }, selectedItems: { [weak self] in
                guard let self, isConnected, let page else { return [] }
                return listing.selectedSourceIndices.compactMap { idx -> CloudLocalFileDrag.Item? in
                    guard page.items.indices.contains(idx) else { return nil }
                    let item = page.items[idx]
                    guard canDownloadItem(item) || item.isFolder && canDownloadFolder else { return nil }
                    return .init(page: page.id, item: item.id, name: item.name, isFolder: item.isFolder)
                }
            }, isIdle: { [weak self] in
                guard let self else { return false }
                return !isLoading && !hasFailure
            }, submit: { [weak self] file, observed, publish in
                guard let self, let page, let selected, page.id == file.page, selected.id == file.item else { return false }
                read(message: "Copying to the local pane…", deliveringAfterStop: true,
                    { [weak self] current in
                        guard let self else { throw S3Failure.changed }
                        return try await publish(current) { url, operations, roots, access, admit in
                            try await prepareSelectedDownload(selected, in: page, to: url, using: operations,
                                roots: roots, access: access, observing: observed, confirming: admit)
                        }
                    }, delivering: { [weak self] result, _ in
                        if let status = CloudLocalFileDrag.status(result) { self?.notice = status }
                    })
                return true
            }, submitFolder: { [weak self] folder, peer, drop in
                guard let self, page?.id == folder.page, selected?.id == folder.item else { return false }
                return publishFolderSelection(copyToPane: true, to: peer, dropping: drop)
            })
    }

    func rebind(to browser: BrowserViewController) {
        leaveVisit()
        self.browser = browser
    }

    func attach(to browser: BrowserViewController, location: S3BucketLocation) {
        self.browser = browser
        table.behavior = browser.settings.behavior
        InterfaceMetrics.setRowHeight(table, base: 25)
        let ready = prepared
        prepared = nil
        if let ready, ready.folder == location { show(ready) }
        else {
            page = nil
            listing.clear(whileLoading: isConnected ? .s3Bucket(location) : nil)
            if isConnected { refresh() }
            else { browser.renderS3BucketStatus() }
        }
    }

    func leaveVisit() {
        localFileDrag.retire()
        request?.task.cancel()
        draftPublication?.task.cancel()
        activityRead?.task.cancel()
        archiveReview = nil
    }

    func disconnect() -> Task<Void, Never> {
        localFileDrag.retire()
        let pending = request?.task
        let pendingDraft = draftPublication?.task
        let activity = activityRead?.task
        pending?.cancel()
        pendingDraft?.cancel()
        activity?.cancel()
        let texts = Array(snapshots.values)
        snapshots.removeAll()
        let comparison = versions.takeComparison()
        let raster = rasters.takeWindow()
        isConnected = false
        page = nil
        archiveReview = nil
        lastCheckedVersioning = nil
        lastCheckedPublicAccess = nil
        lastCheckedEncryption = nil
        lastCheckedLifecycle = nil
        lastCheckedBucketObjectLock = nil
        lastCheckedWasabiCompliance = nil
        lastCheckedObjectLifecycle = nil
        prepared = nil
        notice = nil
        hasUploadActivity = false
        hasEarlierVersionActivity = false
        hasAWSOriginalSaveActivity = false
        activityUnavailable = false
        transferProgress = nil
        listing.clear()
        currentBrowser?.renderS3BucketStatus()
        browser?.refreshCloudStorageLocations()
        return Task { [session] in
            await session.disconnect()
            await pending?.value
            _ = await pendingDraft?.result
            await activity?.value
            for text in texts { await text.closeAndDrain() }
            await comparison?.closeAndDrain()
            await raster?.closeAndDrain()
        }
    }

    @objc func refresh() {
        guard let browser = currentBrowser, case .s3Bucket(let folder) = browser.location else { return }
        read({ [session] _ in try await session.list(folder) }) { [weak self] result, _ in self?.show(result) }
    }

    @objc func findNames() {
        guard canFindNames, let browser = currentBrowser, let page, let window = browser.viewIfLoaded?.window,
              canPresentNameSearch(in: window) else { return }
        read(message: "Finding names in Amazon S3…", { [weak self, weak browser, weak window, session] current in
            guard let browser, let window else { throw S3Failure.changed }
            let query: String?
            if let prompt = browser.operationNamePrompt { query = await prompt("Find by Name in Amazon S3", "") }
            else {
                query = await NativeTextInputSheet(title: "Find by Name in Amazon S3", confirmTitle: "Find",
                    message: "Find object names under this prefix. Results can be partial in large buckets.",
                    initial: "", fieldLabel: "Name contains") { text in
                        S3BucketSession.acceptsNameSearch(text) ? nil : "Enter part of an object name, without a slash."
                    }.choose(in: window)
            }
            guard let query else { return nil as S3BucketPage? }
            return try await session.findNames(query, in: page, confirming: { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && canPresentNameSearch(in: window)
            })
        }) { [weak self] result, browser in
            guard let result else { return }
            self?.prepared = result
            browser.navigate(to: .s3Bucket(result.folder))
        }
    }

    private func canPresentNameSearch(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return browser.operationNamePrompt != nil }
        #endif
        return window.isVisible && window.isKeyWindow
    }

    func stop() {
        if let draftPublication, !draftPublication.task.isCancelled {
            draftPublication.task.cancel()
            notice = "Stopping. Check S3 Activity for any submitted draft copy."
            currentBrowser?.renderS3BucketStatus()
            return
        }
        guard let request, !request.task.isCancelled else { return }
        request.task.cancel()
        notice = request.stopNotice
        currentBrowser?.renderS3BucketStatus()
    }

    @objc func activateSelection() {
        guard canOpenSelection, let selected, let page, let browser = currentBrowser else { return }
        if page.folder.nameSearch != nil {
            let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
                self?.page?.id == page.id && self?.selected?.id == selected.id
            }
            read(selected: selected.id, message: "Checking the S3 folder…", { [session] current in
                try await session.openContainingFolder(selected, in: page, confirming: { current() && selectionIsCurrent() })
            }) { [weak self] result, browser in
                self?.prepared = result.page
                self?.selectAfterNavigation = result.selectedID
                browser.navigate(to: .s3Bucket(result.page.folder))
            }
        } else if selected.isFolder {
            read(selected: selected.id, { [session] _ in try await session.open(selected, in: page) }) { [weak self] next, browser in
                self?.prepared = next
                browser.navigate(to: .s3Bucket(next.folder))
            }
        } else if selected.canPreviewImage {
            guard let window = browser.viewIfLoaded?.window, CloudRasterPresentation.canPresent(in: window, from: browser) else { return }
            read(selected: selected.id, message: "Preparing the S3 preview…",
                { [session] _ in try await session.readImage(selected, in: page) }) { [weak self, weak window] image, browser in
                    guard let window else { return }
                    self?.rasters.present(image, named: selected.name, provider: "S3", in: window, from: browser)
                }
        } else if canEditLocalCopy, browser.settings.cloudTextOpenMode == .editable {
            editLocalCopy()
        } else {
            read(selected: selected.id, message: "Opening the checked S3 object…",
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

    @discardableResult private func openFolderInNewTab(_ selected: S3BucketItem?) -> Bool {
        guard let page, let browser = currentBrowser, let window = browser.viewIfLoaded?.window else { return false }
        let folderIsCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
            guard let self, let window else { return false }
            return self.page?.id == page.id && (selected == nil || self.selected?.id == selected?.id)
                && canPresentFolderTab(in: window, requiresFileFocus: selected != nil)
        }
        let remainsCurrent = selected == nil ? folderIsCurrent : listing.selectionIsCurrent(in: browser, matching: folderIsCurrent)
        read(selected: selected?.id, message: "Opening the S3 folder in a new tab…", { [weak browser, session] current in
            let opened = try await session.openFolderInNewTab(selected, in: page) { current() && remainsCurrent() }
            guard current(), remainsCurrent(), let browser,
                  ApplicationS3Bucket.shared.installFolderTab(opened.session, page: opened.page, from: page,
                    selected: selected, marking: opened.selectedID, in: browser) else {
                await opened.session.disconnect()
                throw S3Failure.changed
            }
        }) { _, _ in }
        return true
    }

    private func canPresentFolderTab(in window: NSWindow, requiresFileFocus: Bool = true) -> Bool {
        guard let browser = currentBrowser, browser.canOpenBrowserTab,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        if requiresFileFocus { return browser.hasFileCommandFocus && (window.isVisible || browser.isControlledVerification) }
        return browser.isActiveCommandPane && (window.isKeyWindow || browser.isControlledVerification)
    }

    @objc func downloadSelection() { publish(copyToPane: false) }
    @objc func checkArchiveAvailability() {
        guard canCheckArchiveAvailability, let item = selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == item.id
        }
        archiveReview = nil
        read(selected: item.id, message: "Checking S3 archive availability…",
             { [session] current -> S3ArchiveReview? in
            let review = try await session.checkArchiveAvailability(item, in: page)
            guard current(), selection() else { return nil }
            return review
        }) { [weak self] review, _ in self?.archiveReview = review }
    }

    @objc func downloadRestoredArchive() {
        guard canDownloadRestoredArchive, let review = currentArchiveReview else { return }
        publish(copyToPane: false, restoredArchive: review)
    }

    @objc func requestArchiveRestore() {
        guard canRequestArchiveRestore, let item = selected, let page, let review = currentArchiveReview,
              let history = archiveRestoreHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentArchiveSheet(in: window) else { return }
        let selection = listing.selectionIsCurrent(in: browser) { [weak self, weak browser] in
            self?.page?.id == page.id && self?.selected?.id == item.id && browser?.isReadOnlyFileSession == false
        }
        read(selected: item.id, message: "Reviewing Amazon S3 restore…", deliveringAfterStop: true,
             stopNotice: "Stopping. Check Archive Activity for any submitted request.", {
            [weak self, weak window, session] current -> S3ArchiveRestoreOutcome? in
            guard let self, let window, current(), selection(), canPresentArchiveSheet(in: window) else { return nil }
            let detail = "Amazon S3 will prepare a temporary copy of “\(item.name)” using Standard retrieval for one day. "
                + "This may take several hours. AWS may charge for the request, retrieval and temporary storage."
            guard await confirmS3Action("Request Amazon S3 Restore?", detail: detail, button: "Request Restore", in: window),
                  current(), selection(), canPresentArchiveSheet(in: window) else { return nil }
            notice = "Requesting the Amazon S3 restore…"
            currentBrowser?.renderS3BucketStatus()
            return try await session.requestArchiveRestore(review, for: item, in: page, history: history, confirming: {
                current() && selection() && self.canPresentArchiveSheet(in: window)
            })
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            archiveReview = nil
            notice = switch result {
            case .accepted: "Amazon S3 accepted the request. Use Check Availability or Archive Activity for updates."
            case .needsReview: "The request could not be confirmed. Check Archive Activity before trying again."
            case .notSubmittedWithLocalRecord: "The restore was not submitted. Clear its local record in Archive Activity."
            }
        }
    }

    @objc func reviewArchiveRestores() {
        guard canReviewArchiveRestores, let history = archiveRestoreHistory, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentArchiveSheet(in: window) else { return }
        read(message: "Opening Archive Activity…", { [weak self, weak window, session] current -> String? in
            let records = try await session.pendingArchiveRestores(in: page, history: history)
            guard let self, let window, current(), canPresentArchiveSheet(in: window) else { throw S3Failure.changed }
            if records.isEmpty { return "There are no local archive requests here." }
            guard let choice = await CloudActivitySheet.choose(title: "Archive Activity", names: records.map(\.displayName),
                message: "Check Amazon S3 for the recorded version or clear its local record.", checkTitle: "Check Restore Status", in: window)
            else { return nil }
            guard current(), canPresentArchiveSheet(in: window), records.indices.contains(choice.index) else { throw S3Failure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                guard await confirmS3Action("Clear Local Archive Record?",
                    detail: "Amazon S3 may still be processing this request. Check its status before requesting another restore.",
                    button: "Clear Local Record", in: window), current(), canPresentArchiveSheet(in: window) else { return nil }
                try await session.clearArchiveRestore(record, in: page, history: history)
                return "Local archive record cleared."
            }
            let status = try await session.checkArchiveRestore(record, in: page, history: history)
            return switch status {
            case .restoring: "Amazon S3 reports that the recorded version is restoring."
            case .restored(let until): "The recorded version is restored until \(until.formatted(date: .abbreviated, time: .shortened))."
            case .expired: "Amazon S3 reports that the temporary copy has expired."
            case .archived: "Amazon S3 shows no restore yet for the recorded version."
            case .unreported: "Amazon S3 did not confirm the recorded version or its restore status."
            }
        }) { [weak self] message, _ in self?.notice = message }
    }

    private func canPresentArchiveSheet(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        return window.isVisible && window.isKeyWindow || browser.isControlledVerification && archiveRestoreHistory != nil
    }

    private func confirmS3Action(_ title: String, detail: String, button: String,
        returningKeyFocus: Bool = false, in window: NSWindow) async -> Bool {
        guard !Task.isCancelled else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: button).keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let answer = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if alert.window.sheetParent === window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        let accepted = answer == .alertFirstButtonReturn && !Task.isCancelled
        if accepted, returningKeyFocus, window.isVisible, NSApp.keyWindow === alert.window,
           !alert.window.isVisible, alert.window.sheetParent == nil { window.makeKeyAndOrderFront(nil) }
        return accepted
    }

    @objc func reviewAWSOriginalSaves() {
        guard canReviewAWSOriginalSaves, let page, let history = awsOriginalSaveHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentAWSActivity(in: window) else { return }
        read(message: "Opening S3 Save Activity…", { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { return nil }
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && self.canPresentAWSActivity(in: window)
            }
            let records = try await session.pendingAWSOriginalTextSaves(in: page, history: history)
            guard isCurrent() else { throw S3AWSOriginalTextSaveFailure.changed }
            if records.isEmpty { return "No saved S3 records in this folder." }
            guard let choice = await CloudActivitySheet.chooseWithBackup(title: "S3 Save Activity", names: records.map(\.displayName),
                message: "Check the current numbered version or save the previous text to this Mac.",
                checkTitle: "Check Current Version", backupTitle: "Save Previous Text…", in: window),
                isCurrent(), records.indices.contains(choice.index) else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                let status = try await session.checkAWSOriginalTextSave(record, in: page, history: history)
                guard isCurrent() else { throw S3AWSOriginalTextSaveFailure.changed }
                return switch status {
                case .verifiedCurrentVersion: "The edited text is the verified current S3 version. The previous version is still available."
                case .priorVersionStillCurrent: "The recorded previous version is current."
                case .needsReview: "S3 could not confirm the save. The previous text is still available in this local record."
                }
            case .saveBackup:
                guard !browser.isReadOnlyFileSession else { throw S3AWSOriginalTextSaveFailure.unavailable }
                let contents = try await session.readAWSOriginalTextBackup(record, in: page, history: history)
                guard isCurrent() else { throw S3AWSOriginalTextSaveFailure.changed }
                return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: contents, suggestedName: record.filename,
                    from: browser, in: window, copyMessage: "Save the previous text as a new local file.", whileCurrent: isCurrent)
            case .clear:
                guard !browser.isReadOnlyFileSession, await confirmS3Action("Clear Local S3 Backup?",
                    detail: "This clears the local copy of the previous text. Save any text you still need first.",
                    button: "Clear Local Backup", in: window), isCurrent() else { return nil }
                try await session.clearAWSOriginalTextRecord(record, in: page, history: history, confirming: isCurrent)
                return "Local S3 backup cleared."
            }
        }) { [weak self] message, _ in self?.notice = message }
    }

    private func canPresentAWSActivity(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return awsOriginalSaveHistoryForVerification != nil }
        #endif
        return window.isVisible && window.isKeyWindow
    }

    @objc func reviewR2OriginalSaves() {
        guard canReviewR2OriginalSaves, let page, let history = r2OriginalSaveHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentR2Activity(in: window) else { return }
        read(message: "Opening R2 Original Save Activity…", { [weak self, weak browser, weak window, session] current -> String? in
            guard let self, let browser, let window else { return nil }
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && self.canPresentR2Activity(in: window)
            }
            let activity = try await session.r2OriginalTextSaveActivity(in: page, history: history)
            let records = activity.entries
            guard isCurrent() else { throw R2OriginalTextSaveFailure.changed }
            if records.isEmpty {
                return activity.verifiedBackupsUnavailable
                    ? "Couldn’t read verified backups on this Mac." : "There are no saved R2 backups in this folder."
            }
            let names = records.map { record in
                if let date = record.verifiedAt { return record.displayName + " · Saved " + date.formatted(date: .abbreviated, time: .shortened) }
                return record.displayName + " · Review"
            }
            let message = "Check the current R2 object, save the previous text on this Mac, or clear the local backup."
                + (activity.verifiedBackupsUnavailable ? " Some verified backups couldn’t be read." : "")
            guard let choice = await CloudActivitySheet.chooseWithBackup(title: "R2 Original Save Activity",
                names: names, message: message,
                checkTitle: "Check Current Object", backupTitle: "Save Previous Text…", in: window),
                isCurrent(), records.indices.contains(choice.index) else { return nil }
            let record = records[choice.index]
            switch choice.action {
            case .check:
                let status = try await session.checkR2OriginalTextSave(record, in: page, history: history)
                guard isCurrent() else { throw R2OriginalTextSaveFailure.changed }
                return switch status {
                case .matchingSubmission: "R2 has the verified edited text."
                case .matchingOriginal: "R2 still has the recorded previous text."
                case .missingObject: "The recorded object is missing from R2."
                case .differentObject: "R2 has different content or metadata. The local backup is still available."
                }
            case .saveBackup:
                guard !browser.isReadOnlyFileSession else { throw R2OriginalTextSaveFailure.unavailable }
                let contents = try await history.readBackup(record)
                guard isCurrent() else { throw R2OriginalTextSaveFailure.changed }
                return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: contents, suggestedName: record.filename,
                    from: browser, in: window, copyMessage: "Save this backup as a new local file.", whileCurrent: isCurrent)
            case .clear:
                guard await confirmS3Action("Clear Local R2 Backup?",
                    detail: "Traverse will remove the copy of the previous text from this Mac. Check the current object and save any text you still need first.",
                    button: "Clear Local Backup", in: window), isCurrent() else { return nil }
                try await session.retireR2OriginalTextSaveBackup(record, in: page, history: history, confirming: isCurrent)
                return "Local R2 backup cleared."
            }
        }) { [weak self] message, _ in self?.notice = message }
    }

    private func canPresentR2Activity(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return r2OriginalSaveHistoryForVerification != nil }
        #endif
        return window.isVisible && window.isKeyWindow
    }

    @objc func downloadFolderSelection() { publishFolderSelection(copyToPane: false) }

    @discardableResult private func publishFolderSelection(copyToPane: Bool, to peer: LocalPaneDestination? = nil,
                                                           dropping drop: ArchiveExtractionDestination? = nil) -> Bool {
        guard canDownloadFolder, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        guard !copyToPane || canCopyToLocalPane else { return false }
        let panes = copyToPane ? (peer.map { [$0] } ?? CloudDownloadPresentation.paneDestinations(from: browser)) : nil
        let roots = browser.chosenCloudRoots
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Checking the S3 folder…", deliveringAfterStop: true,
            requiresActiveSelectionPane: drop == nil,
            { [weak self, weak browser, weak window, session] current -> RecoverableOperationResult? in
                guard let self, let browser, let window else { return nil }
                let download = try await session.inspectFolderDownload(selected, in: page)
                let stillSelected: @MainActor @Sendable () -> Bool = {
                    current() && selection() && !browser.isReadOnlyFileSession && browser.viewIfLoaded?.window === window
                }
                guard stillSelected(), window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification
                else { throw S3Failure.changed }
                let verification: (() -> URL?)?
                #if DEBUG
                verification = downloadDestinationForVerification
                #else
                verification = nil
                #endif
                return try await CloudDownloadPresentation.chooseAndPublishFolder(named: download.name, provider: "S3",
                    files: download.fileCount, folders: download.folderCount, bytes: download.logicalBytes, from: browser,
                    in: window, initialCloudRoots: roots, current: stillSelected, copyingTo: panes, dropping: drop,
                    chooseForVerification: verification) {
                        target, operations, roots, access, expected, ready in
                        notice = "Downloading the checked S3 folder…"
                        if download.fileCount > 0 { transferProgress = .init(completed: 0, total: download.fileCount) }
                        browser.renderS3BucketStatus()
                        return try await session.prepareFolderDownload(download, in: page, to: target, using: operations,
                            chosenCloudRoots: roots, retaining: access, observing: expected, progress: { [weak self, weak browser] count in
                                guard ready(), let self else { return }
                                transferProgress = .init(completed: count, total: download.fileCount)
                                if count == download.fileCount { notice = "Verifying the downloaded folder…" }
                                browser?.renderS3BucketStatus()
                            }, confirming: ready)
                    }
            }) { [weak self] result, _ in
                guard let result else { return }
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied the folder to the local pane." : "Folder downloaded from S3.")
            }
        return true
    }
    @objc func copyToLocalPane() {
        if selected?.isFolder == true { publishFolderSelection(copyToPane: true) }
        else { publish(copyToPane: true) }
    }

    @objc func copyToS3Pane() {
        guard canCopyToS3Pane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let destinations = Self.copyDestinations(from: browser, in: window, matching: page)
        let service = page.service.name
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Preparing a copy in \(service)…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> S3UploadOutcome? in
                guard let self, let browser, let window, current(), selection(), canPresentPaneCopy(in: window)
                else { throw S3Failure.changed }
                let title = "Copy to \(service)"
                guard let destination = await CopyDestination.choose(destinations, title: title, in: window) else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { current() && selection() && self.canPresentPaneCopy(in: window) }
                guard admit(), Self.copyReceiver(destination, from: browser, in: window, matching: page) != nil
                else { throw S3Failure.changed }
                let initial = S3BucketSession.acceptsUploadName(selected.name) ? selected.name : "Object Copy"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
                else {
                    let proof = selected.canDuplicateWithServerChecksum
                        ? " Amazon S3 copies the checked version directly and verifies a full-object SHA-256 checksum."
                        : ""
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                        message: "Copy the data of “\(selected.name)” to \(destination.title). The new object uses the access rules for that S3 prefix." + proof,
                        initial: initial, fieldLabel: "New object name") {
                            S3BucketSession.acceptsUploadName($0) ? nil : "Enter a valid S3 object name."
                        }.choose(in: window)
                }
                guard let name else { return nil }
                guard admit(), Self.copyReceiver(destination, from: browser, in: window, matching: page) != nil
                else { throw S3Failure.changed }
                let source = try await session.bucketCopySource(selected, in: page)
                guard admit(), let receiver = Self.copyReceiver(destination, from: browser, in: window, matching: page)
                else { throw S3Failure.changed }
                notice = "Copying to the other \(service) folder…"
                browser.renderS3BucketStatus()
                return try await receiver.receivePaneCopy(from: service, completed: "Copied from the other \(service) folder.",
                                                          in: destination.page, whileSourceIsCurrent: admit) {
                    try await $0.copyWithinBucket(source, named: name, in: destination.page, history: $1, confirming: $2)
                }
            }) { [weak self] result, _ in
                guard let result else { return }
                switch result {
                case .created, .createdWithLocalRecord: self?.notice = "Copied to the other \(service) folder."
                case .nameInUse: self?.notice = S3Failure.nameInUse.userMessage
                case .needsReview, .stoppedWithLocalRecord: self?.notice = "Check S3 Activity in the receiving folder before trying this copy again."
                }
            }
    }

    @objc func copyToNextcloudPane() {
        guard canCopyToNextcloudPane, let selected, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        let large = selected.nextcloudCopyRequiresStaging
        let destinations = WebDAVTabController.nextcloudCopyDestinations(from: browser, in: window, requiringStaging: large)
        let selection = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Preparing a copy to Nextcloud…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> String? in
                guard let self, let browser, let window, current(), selection(), canPresentPaneCopy(in: window)
                else { throw S3Failure.changed }
                let title = "Copy to Nextcloud"
                guard let destination = await WebDAVTabController.CopyDestination.choose(destinations, title: title, in: window)
                else { return nil }
                guard current(), selection(), canPresentPaneCopy(in: window),
                      WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window, requiringStaging: large) != nil
                else { throw WebDAVFailure.changed }
                let initial = WebDAVSession.acceptsFileCopyName(selected.name) ? selected.name : "Amazon S3 Copy"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
                else {
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                        message: "Copy the data of “\(selected.name)” to \(destination.title). The new file uses that folder’s sharing settings.",
                        initial: initial, fieldLabel: "Name in Nextcloud") {
                            WebDAVSession.acceptsFileCopyName($0) ? nil : "Enter a valid Nextcloud filename."
                        }.choose(in: window)
                }
                guard let name else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { current() && selection() && self.canPresentPaneCopy(in: window) }
                guard admit(), WebDAVTabController.nextcloudCopyReceiver(destination, from: browser, in: window, requiringStaging: large) != nil
                else { throw WebDAVFailure.changed }
                let source = try await session.nextcloudCopySource(selected, in: page)
                guard admit(), let receiver = WebDAVTabController.nextcloudCopyReceiver(
                    destination, from: browser, in: window, requiringStaging: large)
                else { throw WebDAVFailure.changed }
                notice = "Copying from Amazon S3 to Nextcloud…"
                browser.renderS3BucketStatus()
                let outcome = try await receiver.receiveAmazonS3Copy(source, named: name, in: destination.page, whileSourceIsCurrent: admit)
                return WebDAVTabController.paneCopyMessage(outcome, from: "Amazon S3")
            }) { [weak self] message, _ in self?.notice = message }
    }

    private func publish(copyToPane: Bool, restoredArchive: S3ArchiveReview? = nil) {
        guard restoredArchive == nil ? canDownload : canDownloadRestoredArchive, let page,
              let browser = currentBrowser, browser.isActiveCommandPane,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification, !copyToPane || canCopyToLocalPane else { return }
        let roots = browser.chosenCloudRoots
        if restoredArchive == nil, let group = downloadGroup {
            publish(group, in: page, from: browser, in: window, copyToPane: copyToPane, roots: roots)
            return
        }
        guard let selected else { return }
        let destinations = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : []
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        read(selected: selected.id, message: "Keeping a checked local S3 copy…", { [weak self, weak browser, weak window] current in
            guard let self, let browser, let window else { return nil as RecoverableOperationResult? }
            let admit: @MainActor @Sendable () -> Bool = { current() && selectionIsCurrent() }
            let plan: CloudDownloadPresentation.Prepare = { destination, operations, roots, access in
                if let restoredArchive {
                    return try await self.session.prepareRestoredArchiveDownload(restoredArchive, for: selected, in: page, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: self.downloadStagingDirectory,
                        receivedBytes: self.downloadProgress(confirming: admit), confirming: admit)
                }
                return try await self.prepareSelectedDownload(selected, in: page, to: destination, using: operations,
                    roots: roots, access: access, confirming: admit)
            }
            if copyToPane {
                return try await CloudDownloadPresentation.copyToPane(named: selected.name, from: browser, in: window,
                    destinations: destinations, initialCloudRoots: roots, current: admit, preparing: plan)
            }
            var fixture: (() -> URL?)?
            #if DEBUG
            if browser.isControlledVerification { fixture = downloadDestinationForVerification }
            #endif
            return try await CloudDownloadPresentation.chooseAndPublish(named: selected.name, provider: "S3", from: browser,
                in: window, initialCloudRoots: roots, current: admit, chooseForVerification: fixture, preparing: plan)
        }) { [weak self] result, _ in
            if let result {
                self?.notice = CloudDownloadPresentation.status(for: result, completed:
                    copyToPane ? "Copied to the local pane." : "Downloaded from S3.")
            }
        }
    }

    private func prepareSelectedDownload(_ item: S3BucketItem, in page: S3BucketPage, to url: URL,
        using operations: RecoverableFileOperations, roots: [URL], access: any Sendable,
        observing parent: FileOperationSelection? = nil, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> ReceivedFilePlan {
        try await session.prepareDownload(item, in: page, to: url, using: operations, chosenCloudRoots: roots,
            retaining: access, observing: parent, stagingIn: downloadStagingDirectory,
            receivedBytes: downloadProgress(confirming: current), confirming: current)
    }

    private func downloadProgress(confirming current: @escaping @MainActor @Sendable () -> Bool)
        -> @Sendable (Int, Int) async -> Void {
        { @MainActor [weak self] received, total in
            guard let self, current() else { return }
            transferProgress = .init(completed: received, total: total)
            notice = "Downloading from Amazon S3 · \(FileSizeText.unsigned(UInt64(received))) of \(FileSizeText.unsigned(UInt64(total)))"
            currentBrowser?.renderS3BucketStatus()
        }
    }

    private func publish(_ group: CloudDownloadGroup<S3BucketItem>, in page: S3BucketPage, from browser: BrowserViewController,
                         in window: NSWindow, copyToPane: Bool, roots: [URL]) {
        let provider = service.name
        let paneChoices = copyToPane ? CloudDownloadPresentation.paneDestinations(from: browser) : nil
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.downloadGroup?.ids == group.ids
        }
        read(message: "Reading selected \(provider) files…", deliveringAfterStop: true,
            { [weak self, weak browser, weak window] current -> RemoteDownloadBatchPresentation? in
                guard let self, let browser, let window else { return nil }
                return try await CloudDownloadPresentation.publishGroup(group, provider: provider, from: browser,
                    in: window, paneChoices: paneChoices, initialCloudRoots: roots,
                    current: { current() && selectionIsCurrent() },
                    progress: { [weak self] progress in
                        self?.transferProgress = progress
                        browser.renderS3BucketStatus()
                    }) { item, destination, operations, roots, access, observed, admit in
                        try await self.prepareSelectedDownload(item, in: page, to: destination, using: operations,
                            roots: roots, access: access, observing: observed, confirming: admit)
                    }
            }) { [weak self] batch, browser in
                guard let batch else { return }
                self?.notice = batch.summary
                browser.recordRemoteDownloadBatch(batch, reloadingParent: false)
            }
    }

    private enum VersionHistoryResult: Sendable {
        case display(CloudVersionPresentation.Result)
        case localDraft(String)
        case promotion(S3EarlierTextPromotionOutcome, S3BucketPage?)
    }

    @objc func showVersions() {
        guard canBrowseVersions, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentVersions(in: window) else { return }
        let provider = switch service {
        case .backblaze, .digitalOcean, .wasabi: service.name
        case .scaleway: "Scaleway"
        default: "S3"
        }
        let roots = browser.chosenCloudRoots
        let revision = listing.selectionRevision
        versionReport = nil
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        let promotionHistory: S3EarlierTextPromotionHistory? = if offersEarlierVersionActivity
            && page.permitsAWSVersionPromotion && !page.isIncomplete
            && !browser.isReadOnlyFileSession { earlierVersionHistory } else { nil }
        let stopNotice = promotionHistory == nil ? nil : "Stopping. Check S3 Version Activity if you confirmed the version change."
        let load: (@escaping @MainActor @Sendable () -> Bool) async throws -> VersionHistoryResult? = {
            [weak self, weak browser, weak window, session] current in
            let report = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw S3Failure.changed }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.viewIfLoaded?.window === window
            }
            guard stillCurrent(), canPresentVersions(in: window) else { throw S3Failure.changed }
            let count = CloudVersionPresentation.ReportedCount(page: page.id, selection: revision,
                count: report.entries.count, isIncomplete: report.isIncomplete)
            versionReport = (count, report.glacierArchiveCount)
            browser.renderS3BucketStatus()
            guard !report.entries.isEmpty else { return .display(.empty(isIncomplete: report.isIncomplete)) }
            let rows = report.entries.map {
                CloudVersionPresentation.Row(id: $0.id, timestamp: $0.timestamp, byteCount: $0.byteCount,
                    canOpen: $0.canReadText, canDownload: $0.canDownload && (!$0.requiresDownloadStaging || downloadStagingDirectory != nil),
                    storageClass: $0.storageClass.map(Self.storageClassName))
            }
            let canDownload = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
            let canDraft = canDownload && AppFeatureAvailability.policy.edition == .development
                && browser.canRunExclusiveFileCommand && browser.isActiveCommandPane
            let canPromote: ((UUID) -> Bool)? = promotionHistory == nil ? nil : { id in
                report.canOfferEarlierTextPromotion(id)
            }
            let choice = await versions.choose(provider: provider, file: selected.name, versions: rows,
                isIncomplete: report.isIncomplete, canCompare: report.canCompareCurrentText, canOpenMore: snapshots.count < 8,
                canDownload: canDownload, canDraft: canDraft, in: window, whileCurrent: stillCurrent,
                canMakeCurrent: canPromote,
                verification: versionChoiceProbe(report))
            guard let choice else { return nil }
            guard stillCurrent(), canPresentVersions(in: window), let version = report.entries.first(where: { $0.id == choice.id })
            else { throw S3Failure.changed }
            if choice.makesEarlierVersionCurrent {
                guard let promotionHistory, report.canOfferEarlierTextPromotion(version.id) else {
                    throw S3EarlierTextPromotionFailure.unavailable
                }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return stillCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                        && self.page?.permitsAWSVersionPromotion == true && self.canPresentVersions(in: window)
                }
                return try await promoteEarlierVersion(version, from: report, page: page, history: promotionHistory,
                    in: window, browser: browser, confirming: admit)
            }
            switch choice.action {
            case .open:
                let text = try await session.readTextVersion(version.id, from: report, in: page)
                guard choice.opensEditableDraft else { return .display(.snapshot(version.timestamp, text)) }
                guard canDraft, stillCurrent(), canPresentVersions(in: window), !browser.isReadOnlyFileSession,
                      browser.canRunExclusiveFileCommand else { throw S3Failure.changed }
                let status = try await ApplicationLocalTextEditors.shared.editLocalCopy(of: text,
                    suggestedName: CloudVersionPresentation.suggestedDownloadName(for: selected.name), from: browser, in: window,
                    copyMessage: "Choose a local folder and an unused name for the selected earlier version.",
                    whileCurrent: { stillCurrent() && !browser.isReadOnlyFileSession })
                return status.map(VersionHistoryResult.localDraft)
            case .compare:
                return .display(.comparison(version.timestamp, try await session.compareTextVersion(version.id, from: report, in: page)))
            case .download:
                guard canDownload, !browser.isReadOnlyFileSession else { throw S3Failure.changed }
                let admit: @MainActor @Sendable () -> Bool = { stillCurrent() && !browser.isReadOnlyFileSession }
                notice = "Downloading the earlier \(provider) version…"
                browser.renderS3BucketStatus()
                let result = try await CloudDownloadPresentation.chooseAndPublish(
                    named: CloudVersionPresentation.suggestedDownloadName(for: selected.name), provider: provider, from: browser,
                    in: window, initialCloudRoots: roots, current: admit, chooseForVerification: versionDownloadProbe) {
                        destination, operations, roots, access in
                        try await session.prepareVersionDownload(version.id, from: report, in: page, to: destination,
                            using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: downloadStagingDirectory,
                            receivedBytes: downloadProgress(confirming: admit), confirming: admit)
                    }
                guard let result else { return nil }
                return .display(.download(result))
            }
        }
        let present: (VersionHistoryResult?, BrowserViewController) -> Void = { [weak self, weak window] result, browser in
            guard let self, let result else { return }
            if case .promotion(let outcome, let refreshed) = result {
                showEarlierVersionOutcome(outcome, refreshed: refreshed)
                return
            }
            if case .localDraft(let status) = result {
                notice = status
                return
            }
            guard case .display(let result) = result else { return }
            if case .download(let settled) = result {
                notice = CloudVersionPresentation.downloadStatus(for: settled)
                return
            }
            guard !Task.isCancelled, selectionIsCurrent(), let window, canPresentVersions(in: window) else { return }
            switch result {
            case .empty(let incomplete):
                notice = incomplete ? "\(provider) returned no earlier versions that Traverse could show." : "\(provider) returned no earlier object versions."
            case .snapshot(let date, let text):
                showSnapshot(text, named: selected.name, from: browser, savedAt: date)
                notice = "Opened a read-only \(provider) version."
            case .comparison(let date, let pair):
                let opened = versions.showComparison(pair, provider: provider, file: selected.name, savedAt: date, in: window, from: browser)
                notice = opened ? "Opened the saved and current \(provider) versions." : "The comparison is busy."
            case .download: break
            }
        }
        read(selected: selected.id, message: "Checking \(provider) version history…", deliveringAfterStop: true,
             stopNotice: stopNotice, load, delivering: present)
    }

    private func promoteEarlierVersion(_ version: S3VersionHistory.Entry, from versions: S3VersionHistory, page: S3BucketPage,
        history: S3EarlierTextPromotionHistory, in window: NSWindow, browser: BrowserViewController,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> VersionHistoryResult? {
        notice = "Checking both Amazon S3 versions…"
        browser.renderS3BucketStatus()
        let activity = try await session.earlierTextPromotionActivity(in: page, history: history)
        guard !activity.isAtCapacity else { throw S3EarlierTextPromotionFailure.capacityReached }
        guard current() else { throw S3EarlierTextPromotionFailure.changed }
        let plan = try await session.prepareEarlierTextPromotion(version.id, from: versions, in: page, confirming: current)
        guard current() else { throw S3EarlierTextPromotionFailure.changed }
        let destination = page.folder.bucketName + "/" + page.prefix + plan.filename
        let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
        let info = """
            \(destination)

            Currently in use: \(plan.priorVersionID) · \(FileSizeText.string(Int64(plan.currentByteCount)))
            Earlier text selected: \(plan.earlierVersionID) · \(date) · \(FileSizeText.string(Int64(plan.earlierByteCount)))

            This requests a new current version at the same key. Traverse checks both recorded versions afterward and keeps the text currently in use as a private backup on this Mac.
            """
        guard await confirmS3Action("Make Earlier Version Current?", detail: info, button: "Make Current",
                                    returningKeyFocus: true, in: window) else { return nil }
        guard current() else { throw S3EarlierTextPromotionFailure.changed }
        notice = "Making the earlier Amazon S3 text current…"
        transferProgress = .init(completed: 0, total: 1)
        browser.renderS3BucketStatus()
        let outcome = try await session.promoteEarlierTextVersion(plan, in: page, history: history, confirming: current)
        let refreshed: S3BucketPage?
        if case .verified = outcome, current() { refreshed = try? await session.list(page.folder) }
        else { refreshed = nil }
        return .promotion(outcome, refreshed)
    }

    private func showEarlierVersionOutcome(_ outcome: S3EarlierTextPromotionOutcome, refreshed: S3BucketPage?) {
        if let refreshed { show(refreshed) }
        hasEarlierVersionActivity = true
        notice = switch outcome {
        case .verified: "S3 verified the new current version and both recorded versions. The local backup is in S3 Version Activity."
        case .notSubmitted: "Traverse stopped before sending the version change. The local backup is in S3 Version Activity."
        case .sawPreconditionFailure: "S3 rejected a request condition. Check the current version in S3 Version Activity."
        case .needsReview: "Traverse couldn’t confirm this version change. Check S3 Version Activity before trying again."
        }
    }

    @objc func reviewEarlierVersionActivity() {
        guard canReviewEarlierVersionActivity, let page, let history = earlierVersionHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentEarlierVersionActivity(in: window) else { return }
        read(message: "Opening S3 Version Activity…", { [weak self, weak browser, weak window, session] current -> (Bool, String)? in
            guard let self, let browser, let window else { return nil }
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && self.canPresentEarlierVersionActivity(in: window)
            }
            let activity = try await session.earlierTextPromotionActivity(in: page, history: history)
            guard isCurrent() else { throw S3EarlierTextPromotionFailure.changed }
            let records = activity.entries
            if records.isEmpty {
                return (activity.isAtCapacity, activity.isAtCapacity
                    ? "S3 version backup storage is full. Open the starting folder of your original S3 connection to find its backups."
                    : "There are no local S3 version backups in this folder.")
            }
            let message = "Check the current version in Amazon S3, save the previously current text as a local file, or clear the private backup."
                + (activity.isAtCapacity ? "\n\nBackup storage is full. Clear a backup you no longer need before making another version current." : "")
            let names = records.map { "\($0.displayName) · \(FileSizeText.string(Int64($0.backupByteCount))) local backup" }
            guard let choice = await CloudActivitySheet.chooseWithBackup(title: "S3 Version Activity", names: names, message: message,
                checkTitle: "Check Current Version", backupTitle: "Save Previous Text…", in: window),
                isCurrent(), records.indices.contains(choice.index) else { return nil }
            let selected = records[choice.index]
            switch choice.action {
            case .check:
                let result = try await session.checkEarlierTextPromotion(selected, in: page, history: history)
                guard isCurrent() else { throw S3EarlierTextPromotionFailure.changed }
                let resultMessage = switch result {
                case .matchingCurrentVersion: "The recorded earlier text is current in the marked new version. Both recorded versions are available."
                case .previousVersionStillCurrent: "The previously recorded current version is still current."
                case .needsReview: "The current version could not be matched. The local backup is still available."
                }
                return (true, resultMessage)
            case .saveBackup:
                guard !browser.isReadOnlyFileSession else { throw S3EarlierTextPromotionFailure.unavailable }
                let contents = try await session.readEarlierTextPromotionBackup(selected, in: page, history: history)
                guard isCurrent() else { throw S3EarlierTextPromotionFailure.changed }
                guard let message = try await ApplicationLocalTextEditors.shared.editLocalCopy(of: contents, suggestedName: selected.filename,
                    from: browser, in: window, copyMessage: "Save the text that was previously current as a new local file.", whileCurrent: isCurrent)
                else { return nil }
                return (true, message)
            case .clear:
                guard await confirmS3Action("Clear Local S3 Version Backup?",
                    detail: "Traverse will remove this private backup from this Mac. Save a local copy first if you need it. Versions in Amazon S3 stay as they are.",
                    button: "Clear Local Backup", returningKeyFocus: true, in: window), isCurrent() else { return nil }
                try await session.clearEarlierTextPromotionBackup(selected, in: page, history: history, confirming: isCurrent)
                return (records.count > 1, "Local S3 version backup cleared.")
            }
        }) { [weak self] result, _ in
            guard let self, let (hasRecords, message) = result else { return }
            hasEarlierVersionActivity = hasRecords
            notice = message
        }
    }

    private func canPresentEarlierVersionActivity(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return earlierVersionHistoryForVerification != nil }
        #endif
        return window.isVisible && window.isKeyWindow
    }

    private static func storageClassName(_ storageClass: S3VersionStorageClass) -> String {
        switch storageClass {
        case .standard: "Standard"
        case .reducedRedundancy: "Reduced Redundancy"
        case .standardInfrequentAccess: "Standard-IA"
        case .oneZoneInfrequentAccess: "One Zone-IA"
        case .intelligentTiering: "Intelligent-Tiering"
        case .glacierInstantRetrieval: "Glacier Instant Retrieval"
        case .glacierFlexibleRetrieval: "Glacier Flexible Retrieval"
        case .glacierDeepArchive: "Glacier Deep Archive"
        case .outposts: "Outposts"
        case .expressOneZone: "Express One Zone"
        }
    }

    @objc func checkBucketVersioning() {
        guard canCheckBucketVersioning, let page else { return }
        read(message: "Checking S3 bucket versioning…", { [session] _ in
            try await session.bucketVersioning(in: page)
        }) { [weak self] report, browser in
            guard let self, self.page?.id == page.id, browser.isActiveCommandPane else { return }
            lastCheckedVersioning = report
            let state = switch report.state {
            case .neverEnabled: "S3 Versioning has never been enabled"
            case .enabled: "S3 Versioning is enabled"
            case .suspended: "S3 Versioning is suspended"
            }
            notice = switch report.mfaDelete {
            case .enabled: "\(state) · MFA Delete enabled"
            case .disabled: "\(state) · MFA Delete disabled"
            case nil: state
            }
        }
    }

    @objc func checkBucketPublicAccess() {
        guard canShowBucketSettings, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        lastCheckedPublicAccess = nil
        read(message: "Checking Amazon S3 Block Public Access…", { [session] _ in
            try await session.bucketPublicAccess(in: page)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            lastCheckedPublicAccess = report
            let rows = [
                ("Block new public ACLs", report.blocksNewPublicACLs),
                ("Ignore public ACLs", report.ignoresPublicACLs),
                ("Block new public bucket policies", report.blocksNewPublicPolicies),
                ("Restrict buckets with public policies", report.restrictsPublicBuckets)
            ].map { "\($0.0) · \($0.1 ? "On" : "Off")" }
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Block Public Access"
            alert.informativeText = "Settings reported for “\(page.folder.bucketName)”.\n\n" + rows.joined(separator: "\n")
                + "\n\nAWS also applies account and organization settings."
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkBucketEncryption() {
        guard canShowBucketSettings, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        lastCheckedEncryption = nil
        read(message: "Checking Amazon S3 default encryption…", { [session] _ in
            try await session.bucketEncryption(in: page)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            lastCheckedEncryption = report
            let rows = [
                encryptionCaption ?? "Default encryption · Unreported",
                "S3 Bucket Key · " + (report.bucketKeyEnabled.map { $0 ? "On" : "Off" } ?? "Unreported"),
                "Uploads using customer-provided keys · "
                    + (report.blocksCustomerProvidedKeys.map { $0 ? "Blocked" : "Not blocked by this setting" } ?? "Unreported")
            ]
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Default Encryption"
            alert.informativeText = "Settings reported for new objects in “\(page.folder.bucketName)”.\n\n" + rows.joined(separator: "\n")
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkBucketLifecycle() {
        guard canShowBucketSettings, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        lastCheckedLifecycle = nil
        read(message: "Checking Amazon S3 lifecycle rules…", { [session] _ in
            try await session.bucketLifecycle(in: page)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            lastCheckedLifecycle = report
            var rows = [
                "\(report.enabledRules.formatted()) enabled · \(report.disabledRules.formatted()) disabled",
                "Enabled rules with filters · \(report.filteredRules.formatted())"
            ]
            for action in S3BucketLifecycle.Action.allCases {
                let count = report.enabledRules(with: action)
                if count > 0 { rows.append(action.rawValue + " · " + count.formatted()) }
            }
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Lifecycle Rules"
            alert.informativeText = "Rules reported for “\(page.folder.bucketName)”.\n\n" + rows.joined(separator: "\n")
                + "\n\nOne rule can have several actions. Filters can limit which objects each rule applies to."
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkBucketObjectLock() {
        guard canShowBucketSettings, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        lastCheckedBucketObjectLock = nil
        read(message: "Checking Amazon S3 Object Lock defaults…", { [session] _ in
            try await session.bucketObjectLock(in: page)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            lastCheckedBucketObjectLock = report
            var facts = ["Object Lock · Enabled"]
            if let retention = report.defaultRetention {
                let mode = retention.mode == .governance ? "Governance" : "Compliance"
                facts.append("Default retention · " + mode + " for " + Self.bucketLockPeriod(retention.period))
            }
            if let hold = report.defaultEventHold { facts.append("Default event hold · " + Self.bucketLockPeriod(hold)) }
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Object Lock Defaults"
            alert.informativeText = "Settings reported for new object versions in “\(page.folder.bucketName)”.\n\n"
                + facts.joined(separator: "\n")
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkScalewayVersioning() {
        guard canCheckScalewayVersioning, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        read(message: "Checking Scaleway bucket versioning…", { [weak self, weak window, session] current in
            guard let self, let window else { throw S3Failure.changed }
            let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && self.offersScalewayVersioning && self.canPresentMetadata(in: window)
            }
            return try await session.scalewayBucketVersioning(in: page, confirming: stillCurrent)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, offersScalewayVersioning,
                  canPresentMetadata(in: window) else { return }
            let alert = NSAlert()
            alert.messageText = "Scaleway Bucket Versioning"
            let status = switch report {
            case .enabled: "Enabled"
            case .suspended: "Suspended"
            case .unreported: "Unreported"
            }
            alert.informativeText = "“\(page.folder.bucketName)”\n\nStatus · \(status)"
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkWasabiCompliance() {
        guard canCheckWasabiCompliance, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        lastCheckedWasabiCompliance = nil
        read(message: "Checking Wasabi bucket Compliance…", { [session] _ in
            try await session.wasabiBucketCompliance(in: page)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, offersWasabiCompliance,
                  canPresentMetadata(in: window) else { return }
            lastCheckedWasabiCompliance = (page.id, report.status)
            let lockState = report.isLocked.map { $0 ? "Locked" : "Unlocked" } ?? "Unreported"
            let lockTime = switch report.lockTime {
            case .off: "Off"
            case .immediate: "Immediate"
            case .date(let date): date.formatted(date: .abbreviated, time: .shortened)
            case nil: "Unreported"
            }
            let retention = report.retentionDays.map { $0.formatted() + ($0 == 1 ? " day" : " days") } ?? "Unreported"
            let rows = [
                "Compliance policy · " + (report.status == .enabled ? "Enabled" : "Disabled"),
                "Policy lock · " + lockState,
                "Lock time · " + lockTime,
                "Minimum retention · " + retention,
                "Conditional hold for new objects · " + (report.conditionalHold.map { $0 ? "On" : "Off" } ?? "Unreported"),
                "Delete after retention · " + (report.deletesAfterRetention.map { $0 ? "On" : "Off" } ?? "Unreported")
            ]
            let alert = NSAlert()
            alert.messageText = "Wasabi Bucket Compliance"
            alert.informativeText = "Bucket-wide settings reported by Wasabi for “\(page.folder.bucketName)”.\n\n"
                + rows.joined(separator: "\n")
            presentMetadata(alert, in: window)
        }
    }

    @objc func checkBackblazeLifecycle() {
        guard canCheckBackblazeLifecycle, let page, let window = currentBrowser?.viewIfLoaded?.window else { return }
        read(message: "Checking Backblaze B2 lifecycle rules…", { [weak self, weak window, session] current in
            let currentPresentation: @MainActor @Sendable () -> Bool = { [weak self, weak window] in
                guard let self, let window else { return false }
                return current() && self.page?.id == page.id && self.offersBackblazeLifecycle && self.canPresentMetadata(in: window)
            }
            return try await session.backblazeBucketLifecycle(in: page, confirming: currentPresentation)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, offersBackblazeLifecycle,
                  canPresentMetadata(in: window) else { return }
            let alert = NSAlert()
            alert.messageText = "Backblaze B2 Lifecycle Rules"
            let bucket = "“\(page.folder.bucketName)”"
            switch report {
            case .configured(let rules):
                var rows = ["Reported rules · \(rules.reportedRules.formatted())", "Rules with a prefix · \(rules.prefixFilteredRules.formatted())"]
                for (label, count) in [("Hide current files", rules.hideCurrent), ("Delete earlier versions", rules.deleteEarlier),
                                       ("Remove orphaned delete markers", rules.removeOrphanMarkers),
                                       ("Cancel unfinished large file uploads", rules.abortIncompleteUploads)] where count > 0 {
                    rows.append(label + " · " + count.formatted())
                }
                alert.informativeText = "Rules reported for \(bucket).\n\n" + rows.joined(separator: "\n")
            case .unconfigured:
                alert.informativeText = "Backblaze reports no lifecycle configuration for \(bucket)."
            case .unavailable:
                alert.informativeText = "Lifecycle configuration unavailable for \(bucket)."
            }
            presentMetadata(alert, in: window)
        }
    }

    @objc func showDeletedObjects() {
        guard canReviewDeletedObjects, let page, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentDeletedObjects(in: window) else { return }
        let roots = browser.chosenCloudRoots
        let history = page.canUpload && !browser.isReadOnlyFileSession ? uploadHistory : nil
        read(message: "Checking deleted S3 objects…", trackingUpload: history != nil, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> DeletedObjectResult? in
            let report = try await session.deletedObjects(in: page)
            guard let self, let browser, let window else { throw S3Failure.changed }
            let stillCurrent: @MainActor @Sendable () -> Bool = {
                current() && self.page?.id == page.id && browser.isActiveCommandPane && browser.viewIfLoaded?.window === window
            }
            guard stillCurrent(), canPresentDeletedObjects(in: window) else { throw S3Failure.changed }
            guard !report.items.isEmpty else {
                return .status(report.isIncomplete ? "No deleted objects in the checked part of this prefix." : "No deleted objects in this prefix.")
            }
            let canDownload = !browser.isReadOnlyFileSession && browser.recoverableFileOperations != nil
            let staging = downloadStagingDirectory
            let copyIDs = Set(report.items.filter { history != nil && !report.isIncomplete && $0.canSaveNewCopy }.map(\.id))
            let downloadIDs = Set(report.items.filter {
                canDownload && $0.canDownloadCopy && (!$0.requiresDownloadStaging || staging != nil)
            }.map(\.id))
            typealias Sheet = NativeChoiceSheet<DeletedObjectChoice>
            let rows = report.items.map { item in
                let date = item.deletedAt.formatted(date: .abbreviated, time: .shortened)
                let details = item.previousByteCount.map(FileSizeText.string)
                let size = item.canDownloadCopy ? details ?? "" : "Earlier version unavailable"
                let storage = item.requiresDownloadStaging && staging == nil ? " · Private staging unavailable" : ""
                return Sheet.Row(title: item.name, detail: "\(date) · \(size)\(storage)", value: .init(id: item.id),
                    isEnabled: downloadIDs.contains(item.id) || copyIDs.contains(item.id))
            }
            let note = report.isIncomplete ? "Showing part of this prefix’s history." : "The original object stays deleted in S3."
            let alternate: Sheet.Button? = copyIDs.isEmpty ? nil : .init(title: "Save a New S3 Copy…",
                identifier: "s3-deleted-copy", admits: { copyIDs.contains($0.id) }) { selection, _ in
                    .init(id: selection.id, copyToS3: true)
                }
            let sheet = Sheet(title: "Deleted S3 Objects", heading: page.folder.name, rows: rows,
                primary: .init(title: "Download a Copy…", admits: { downloadIDs.contains($0.id) }) { selection, _ in selection },
                alternate: alternate, note: note, size: .init(width: 510, height: 310))
            let chosen: DeletedObjectChoice?
            #if DEBUG
            if browser.isControlledVerification, let chooser = deletedObjectChoiceForVerification,
               let view = sheet.contentForVerification {
                chosen = chooser(report, view)
            } else { chosen = await sheet.choose(in: window) }
            #else
            chosen = await sheet.choose(in: window)
            #endif
            guard let chosen else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard stillCurrent(), canPresentDeletedObjects(in: window),
                  let item = report.items.first(where: { $0.id == chosen.id }) else { throw S3Failure.changed }
            let admit: @MainActor @Sendable () -> Bool = { stillCurrent() && !browser.isReadOnlyFileSession }
            if chosen.copyToS3 {
                guard let history, copyIDs.contains(item.id), admit() else { throw S3Failure.changed }
                let title = "Save a New S3 Copy"
                let proposal = CloudVersionPresentation.suggestedDownloadName(for: item.name)
                let initial = S3BucketSession.acceptsDraftName(proposal, differingFrom: item.name) ? proposal : "Recovered Object"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
                else {
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Create New Object",
                        message: "Copy these earlier bytes to an unused name in “\(page.folder.name)”. The new object uses the bucket’s access rules.",
                        initial: initial, fieldLabel: "Object name") {
                            S3BucketSession.acceptsDraftName($0, differingFrom: item.name) ? nil : "Enter a different object name."
                        }.choose(in: window)
                }
                guard let name else { return nil }
                let canSubmit: @MainActor @Sendable () -> Bool = { admit() && self.canPresentDeletedObjects(in: window) }
                guard canSubmit() else { throw S3Failure.changed }
                transferProgress = .init(completed: 0, total: 1)
                notice = "Checking and copying the earlier version…"
                browser.renderS3BucketStatus()
                let outcome = try await session.copyDeletedObject(item.id, from: report, named: name, in: page,
                    history: history, confirming: canSubmit)
                let created = outcome == .created || outcome == .createdWithLocalRecord
                let refreshed = created && canSubmit() ? try? await session.list(page.folder) : nil
                return .copied(outcome, refreshed, name)
            }
            guard downloadIDs.contains(item.id) else { throw S3Failure.changed }
            notice = "Downloading a copy of the deleted S3 object…"
            browser.renderS3BucketStatus()
            let settled = try await CloudDownloadPresentation.chooseAndPublish(
                named: item.name, provider: "S3", from: browser, in: window, initialCloudRoots: roots,
                current: admit, chooseForVerification: versionDownloadProbe) { destination, operations, roots, access in
                    try await session.prepareDeletedObjectDownload(item.id, from: report, in: page, to: destination,
                        using: operations, chosenCloudRoots: roots, retaining: access, stagingIn: staging,
                        receivedBytes: downloadProgress(confirming: admit), confirming: admit)
                }
            return settled.map { .status(CloudVersionPresentation.downloadStatus(for: $0)) }
        }) { [weak self] outcome, _ in
            guard let self, let outcome else { return }
            switch outcome {
            case .status(let message): notice = message
            case .copied(let outcome, let refreshed, let name):
                showPublication(outcome, refreshed: refreshed, completed: "Created “\(name)” from the earlier version.")
            }
        }
    }

    private func canPresentDeletedObjects(in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return deletedObjectChoiceForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func copyEarlierVersion() {
        guard canCopyEarlierVersion, let page, let selected, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let selectionIsCurrent = listing.selectionIsCurrent(in: browser) { [weak self] in
            self?.page?.id == page.id && self?.selected?.id == selected.id
        }
        let provider = service == .scaleway ? "Scaleway" : "S3"
        let title = copyEarlierVersionTitle
        read(selected: selected.id, message: "Checking \(provider) version history…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (S3UploadOutcome?, S3BucketPage?, String)? in
            let versions = try await session.versionHistory(for: selected, in: page)
            guard let self, let browser, let window else { throw S3Failure.changed }
            let admit: @MainActor @Sendable () -> Bool = {
                current() && selectionIsCurrent() && browser.isActiveCommandPane && !browser.isReadOnlyFileSession
                    && self.canPresentUpload(in: window)
            }
            guard admit() else { throw S3Failure.changed }
            guard !versions.isIncomplete else { return (nil, nil, "\(provider) returned an incomplete version history.") }
            let rows = versions.entries.filter(\.canCopyToNewObject).map {
                NativeChoiceSheet<UUID>.Row(title: $0.timestamp.formatted(date: .abbreviated, time: .shortened),
                    detail: $0.byteCount.map(FileSizeText.string) ?? "", value: $0.id)
            }
            guard !rows.isEmpty else { return (nil, nil, "There are no eligible earlier versions of 1 byte to 4 MiB.") }
            let sheet = NativeChoiceSheet(title: title, heading: selected.name, confirm: "Choose Version", rows: rows)
            let chosen: UUID?
            #if DEBUG
            if browser.isControlledVerification, let chooser = versionCopyChoiceForVerification,
               let view = sheet.contentForVerification {
                chosen = chooser(versions, view).flatMap { id in rows.first { $0.value == id }?.value }
            } else { chosen = await sheet.choose(in: window) }
            #else
            chosen = await sheet.choose(in: window)
            #endif
            guard let chosen else { return nil }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard admit() else { throw S3Failure.changed }
            let proposed = CloudVersionPresentation.suggestedDownloadName(for: selected.name)
            let initial = S3BucketSession.acceptsDraftName(proposed, differingFrom: selected.name) ? proposed : "Recovered Version"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create New Object",
                    message: "Copy the earlier data to an unused name in “\(page.folder.name)”. The new object uses the bucket’s access rules.",
                    initial: initial, fieldLabel: "Object name") {
                        S3BucketSession.acceptsDraftName($0, differingFrom: selected.name) ? nil : "Enter a different object name."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard admit() else { throw S3Failure.changed }
            transferProgress = .init(completed: 0, total: 1)
            notice = "Checking and copying the earlier version…"
            browser.renderS3BucketStatus()
            let outcome = try await session.copyEarlierVersion(chosen, from: versions, named: name, in: page,
                history: history, confirming: admit)
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && admit() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed, name) = result else { return }
            if let outcome { showPublication(outcome, refreshed: refreshed, completed: "Created “\(name)” from the earlier version.") }
            else { notice = name }
        }
    }

    private func canPresentVersions(in window: NSWindow) -> Bool {
        guard currentBrowser?.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return versionChoiceForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    private func versionChoiceProbe(_ report: S3VersionHistory) -> ((NSView) -> CloudVersionPresentation.Choice?)? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true {
            return { [weak self] view in self?.versionChoiceForVerification?(report, view) }
        }
        #endif
        return nil
    }

    private var versionDownloadProbe: (() -> URL?)? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return versionDownloadDestinationForVerification }
        #endif
        return nil
    }

    private func showSnapshot(_ text: TextDocumentValue, named name: String, from browser: BrowserViewController, savedAt: Date? = nil) {
        let date = savedAt?.formatted(date: .abbreviated, time: .shortened)
        let switchToEdit: (() -> Void)? = (savedAt == nil && canEditLocalCopy) ? { [weak self] in self?.editLocalCopy() } : nil
        let document = NativeTextSnapshotController(contents: text, filename: name,
            title: date == nil ? nil : name + " — Saved Version",
            location: .remoteSnapshot(server: "S3", path: name, captured: .now),
            status: ["Read-only snapshot · S3", date].compactMap { $0 }.joined(separator: " · "), settings: browser.settings,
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
        let key = "s3:\(root.connectionID.uuidString):\(selected.id.uuidString):\(selected.modifiedAt?.timeIntervalSince1970 ?? 0)"
        read(selected: selected.id, message: "Preparing Quick Look for “\(selected.name)”…", { [session] _ in
            try await ManagedCloudCache.shared.stageForQuickLook(key: key, filename: selected.name) {
                try await session.readPreviewBytes(selected, in: page)
            }
        }) { [weak browser] url, _ in
            guard let browser else { return }
            browser.quickLook.previewStagedURL(url)
        }
    }

    @objc func showProperties() {
        guard canShowProperties, let selected, let window = currentBrowser?.viewIfLoaded?.window,
              window.isKeyWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = selected.name
        alert.informativeText = [selected.isFolder ? "S3 prefix" : "S3 object", selected.byteCount.map(FileSizeText.string),
            selected.modifiedAt?.formatted(date: .abbreviated, time: .shortened),
            archiveCaption ?? (selected.canCheckArchiveAvailability ? "Archived · Check Archive Availability for the current restore status" : nil)]
            .compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "Done")
        alert.beginSheetModal(for: window)
    }

    @objc func showObjectTags() {
        guard canInspectObjectVersionMetadata, let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window, canPresentMetadata(in: window) else { return }
        read(selected: item.id, message: "Checking Amazon S3 object tags…", { [session] current in
            try await session.objectTags(for: item, in: page, confirming: current)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Object Tags"
            alert.informativeText = report.tags.isEmpty ? "Amazon S3 returned no tags for “\(item.name)”."
                : "Tags reported for the checked version of “\(item.name)”."
            if !report.tags.isEmpty {
                let scroll = NSTextView.scrollableTextView()
                scroll.frame = NSRect(x: 0, y: 0, width: InterfaceMetrics.points(410),
                    height: InterfaceMetrics.points(CGFloat(min(240, report.tags.count * 55 + 8))))
                if let text = scroll.documentView as? NSTextView {
                    text.isEditable = false; text.isRichText = false; text.importsGraphics = false
                    text.font = .systemFont(ofSize: InterfaceMetrics.points(13))
                    text.textContainerInset = .init(width: 6, height: 5)
                    text.string = report.tags.map { tag in
                        tag.key + "\n" + (tag.value.isEmpty ? "(Empty value)" : tag.value)
                    }.joined(separator: "\n\n")
                    text.setAccessibilityLabel("Object tag keys and values")
                }
                alert.accessoryView = scroll
            }
            presentMetadata(alert, in: window)
        }
    }

    @objc func showObjectLockStatus() {
        guard canInspectObjectVersionMetadata, let item = selected, let page,
              let window = currentBrowser?.viewIfLoaded?.window, canPresentMetadata(in: window) else { return }
        lastCheckedObjectLifecycle = nil
        read(selected: item.id, message: "Checking Amazon S3 Object Lock…", { [session] current in
            try await session.objectLockStatus(for: item, in: page, confirming: current)
        }) { [weak self, weak window] report, _ in
            guard let self, let window, self.page?.id == page.id, canPresentMetadata(in: window) else { return }
            let alert = NSAlert()
            alert.messageText = "Amazon S3 Object Lock"
            let mode = switch report.mode {
            case .governance: "Governance"
            case .compliance: "Compliance"
            case nil: "Unreported"
            }
            let date = report.retainUntil?.formatted(date: .abbreviated, time: .shortened) ?? "Unreported"
            func hold(_ value: S3ObjectLockStatus.Hold?) -> String {
                switch value {
                case .on: "On"
                case .off: "Off"
                case nil: "Unreported"
                }
            }
            var rows = ["Retention mode · \(mode)", "Retain until · \(date)", "Legal hold · \(hold(report.legalHold))",
                        "Event hold · \(hold(report.eventHold))"]
            if let duration = report.eventHoldDuration {
                switch duration {
                case .days(let count): rows.append("After event release · \(count.formatted()) \(count == 1 ? "day" : "days")")
                case .years(let count): rows.append("After event release · \(count.formatted()) \(count == 1 ? "year" : "years")")
                }
            }
            if let expiry = report.lifecycleExpiry {
                rows.append("Lifecycle expiry · " + expiry.formatted(date: .abbreviated, time: .shortened))
            }
            if let replication = report.replication { rows.append("Replication · " + Self.replicationText(replication)) }
            lastCheckedObjectLifecycle = (page.id, item.id, report)
            alert.informativeText = "For the checked version of “\(item.name)”.\n\n" + rows.joined(separator: "\n")
                + "\n\nAmazon S3 may omit fields your key can’t read."
            presentMetadata(alert, in: window)
        }
    }

    private func presentMetadata(_ alert: NSAlert, in window: NSWindow) {
        alert.addButton(withTitle: "Done")
        #if DEBUG
        if currentBrowser?.isControlledVerification == true, let observe = metadataAlertForVerification {
            observe(alert)
            return
        }
        #endif
        alert.beginSheetModal(for: window)
    }

    private func canPresentMetadata(in window: NSWindow) -> Bool {
        guard let browser = currentBrowser, browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
              window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return metadataAlertForVerification != nil }
        #endif
        return window.isKeyWindow && window.isVisible
    }

    @objc func editLocalCopy() {
        guard canEditLocalCopy, let page, let selected, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window else { return }
        read(selected: selected.id, message: "Reading the selected S3 object…", { [weak self, weak browser, weak window, session] current in
            let draft = try await session.readEditorDraft(selected, in: page)
            guard current(), let self, let browser, let window, browser.viewIfLoaded?.window === window else { throw S3Failure.changed }
            let origin = S3DraftOrigin(tab: self, draft: draft, page: page,
                offersPublishing: uploadHistory != nil && (page.canUpload || offersScalewayUpload),
                offersOriginalSave: page.permitsR2OriginalTextSave && !page.isIncomplete && r2OriginalSaveHistory != nil,
                offersAWSOriginalSave: page.permitsAWSOriginalTextSave && !page.isIncomplete && awsOriginalSaveHistory != nil)
            return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: draft.contents, suggestedName: draft.name,
                from: browser, in: window, connectedDraft: origin.editorDraft,
                copyMessage: "Save a local draft of this object to edit in Traverse.", whileCurrent: current)
        }) { [weak self] message, _ in self?.notice = message }
    }

    func draftOriginalReader(_ original: S3EditorDraft) -> (@MainActor () async throws -> TextDocumentValue)? {
        guard isConnected, !isLoading, let browser = currentBrowser, let page, page.showsOriginal(for: original) else { return nil }
        let visit = browser.locationVisitID
        return { [weak self, weak browser, session] in
            @MainActor func ownsPage() -> Bool {
                guard let self, let browser else { return false }
                return self.currentBrowser === browser && self.isConnected && self.page?.id == page.id && browser.locationVisitID == visit
            }
            guard let self, let browser, ownsPage(), !isLoading else { throw S3Failure.changed }
            activityRead?.task.cancel()
            let reading = CloudDraftRead { try await session.readDraftOriginal(original, in: page) }
            let message = "Checking the original S3 object…"
            request = (reading.id, reading.drain, Self.stopReadNotice)
            notice = message
            browser.renderS3BucketStatus()
            defer {
                if request?.id == reading.id {
                    request = nil
                    if notice == message { notice = nil }
                    currentBrowser?.renderS3BucketStatus()
                    checkLocalUploadActivity()
                }
            }
            let text = try await reading.result()
            guard ownsPage(), request?.id == reading.id, !reading.drain.isCancelled else { throw S3Failure.changed }
            return text
        }
    }

    func canPublishDraft(_ draft: S3EditorDraft) -> Bool {
        (canUploadScalewayFile || canUploadFile && (service == .amazon || service == .cloudflare))
            && page?.showsOriginal(for: draft) == true
    }

    func canSaveAWSDraft(_ draft: S3EditorDraft) -> Bool {
        guard canReviewAWSOriginalSaves, currentBrowser?.isReadOnlyFileSession == false, let page,
              page.permitsAWSOriginalTextSave, !page.isIncomplete else { return false }
        return page.showsOriginal(for: draft)
    }

    func saveAWSDraft(_ contents: TextDocumentValue, of original: S3EditorDraft, in window: NSWindow,
        confirming currentEditor: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (message: String, rebound: S3EditorDraft?, needsFreshDraft: Bool)? {
        guard canSaveAWSDraft(original), let page, let history = awsOriginalSaveHistory, let browser = currentBrowser,
              currentEditor(), window.attachedSheet == nil else { throw S3AWSOriginalTextSaveFailure.changed }
        #if DEBUG
        let controlledWindow = browser.isControlledVerification && awsOriginalSaveHistoryForVerification != nil
            && browser.viewIfLoaded?.window === window
        #else
        let controlledWindow = false
        #endif
        guard window.isKeyWindow || controlledWindow else { throw S3AWSOriginalTextSaveFailure.changed }
        let visit = browser.locationVisitID
        let ownsPage: @MainActor @Sendable (UUID) -> Bool = { [weak self, weak browser] pageID in
            guard let self, let browser else { return false }
            return isConnected && currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == pageID
        }
        let editorCanSave: @MainActor @Sendable () -> Bool = { [weak window, weak browser] in
            guard let window, browser?.isActiveCommandPane == true else { return false }
            return currentEditor() && (window.isKeyWindow || controlledWindow)
                && window.attachedSheet == nil && !Task.isCancelled
        }
        let maySave: @MainActor @Sendable () -> Bool = { ownsPage(page.id) && editorCanSave() }
        let checking = "Checking the current Amazon S3 version…", publishing = "Saving a new Amazon S3 version…"
        let reading = CloudDraftRead { [weak self, weak window, session] () async throws
            -> (S3AWSOriginalTextSaveOutcome, S3EditorDraft?)? in
            guard let self, let window else { throw S3AWSOriginalTextSaveFailure.changed }
            let draft = try await session.readAWSOriginalTextDraft(matching: original, in: page, confirming: maySave)
            guard maySave() else { throw S3AWSOriginalTextSaveFailure.changed }
            let detail = "Save the edited text as a new version of “\(original.name)”? This requires the bucket to stay versioned. Traverse keeps a local backup until it verifies the saved version and the previous one in S3."
            guard await confirmS3Action("Save New Amazon S3 Version?", detail: detail, button: "Save Version", returningKeyFocus: true, in: window)
            else { return nil }
            guard maySave() else { throw S3AWSOriginalTextSaveFailure.changed }
            notice = publishing
            currentBrowser?.renderS3BucketStatus()
            let outcome = try await session.saveAWSOriginalText(contents, from: draft, in: page, history: history, confirming: maySave)
            guard case .verified(let receipt, let retained) = outcome, ownsPage(page.id), !Task.isCancelled,
                  let refreshed = try? await session.list(page.folder), ownsPage(page.id) else { return (outcome, nil) }
            // The session already adopted this page. Keep the visible table in step even
            // if its pane or the editor lost focus while the listing was loading.
            show(refreshed)
            guard !retained, receipt.canSaveAnotherVersion else { return (outcome, nil) }
            let rebound = try? await session.rebindAWSOriginalTextDraft(receipt, in: refreshed) {
                ownsPage(refreshed.id) && editorCanSave()
            }
            return (outcome, rebound)
        }
        activityRead?.task.cancel()
        request = (reading.id, reading.drain, "Stopping. Check S3 Save Activity for any submitted save.")
        notice = checking
        browser.renderS3BucketStatus()
        defer {
            if request?.id == reading.id {
                request = nil
                if notice == checking || notice == publishing { notice = nil }
                currentBrowser?.renderS3BucketStatus()
                checkLocalUploadActivity()
            }
        }
        guard let (outcome, rebound) = try await reading.result(deliveringSettlement: true) else { return nil }
        if currentBrowser === browser, browser.locationVisitID == visit, request?.id == reading.id {
            switch outcome {
            case .verified(_, let retained): hasAWSOriginalSaveActivity = hasAWSOriginalSaveActivity || retained
            case .stoppedWithLocalRecord, .needsReview: hasAWSOriginalSaveActivity = true
            case .refused: break
            }
        }
        return switch outcome {
        case .verified(let receipt, let retained):
            if retained { ("Saved and verified. A local backup remains in S3 Save Activity.", nil, true) }
            else if !receipt.canSaveAnotherVersion { ("Saved and verified. This file reached Traverse’s checked version limit.", nil, true) }
            else if rebound == nil { ("Saved and verified. Reopen the current S3 file to save another version.", nil, true) }
            else { ("Saved and verified the new S3 version.", rebound, false) }
        case .refused: ("S3 refused the save because the current version changed. Your local draft is still here.", nil, true)
        case .stoppedWithLocalRecord: ("The save stopped. Review the local record in S3 Save Activity.", nil, true)
        case .needsReview: ("Check S3 Save Activity before saving again. Your local draft is still here.", nil, true)
        }
    }

    func canSaveR2Draft(_ draft: S3EditorDraft) -> Bool {
        guard canReviewR2OriginalSaves, currentBrowser?.isReadOnlyFileSession == false, let page,
              page.permitsR2OriginalTextSave, !page.isIncomplete else { return false }
        return page.showsOriginal(for: draft)
    }

    func saveR2Draft(_ contents: TextDocumentValue, of original: S3EditorDraft, in window: NSWindow,
                     confirming currentEditor: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (message: String, rebound: S3EditorDraft?, needsFreshDraft: Bool)? {
        guard canSaveR2Draft(original), let page, let history = r2OriginalSaveHistory, let browser = currentBrowser,
              currentEditor(), window.attachedSheet == nil else { throw R2OriginalTextSaveFailure.changed }
        #if DEBUG
        let controlledWindow = browser.isControlledVerification && r2OriginalSaveHistoryForVerification != nil
            && browser.viewIfLoaded?.window === window
        #else
        let controlledWindow = false
        #endif
        guard window.isKeyWindow || controlledWindow else { throw R2OriginalTextSaveFailure.changed }
        let visit = browser.locationVisitID
        let ownsPage: @MainActor @Sendable (UUID) -> Bool = { [weak self, weak browser] pageID in
            guard let self, let browser else { return false }
            return isConnected && currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == pageID
        }
        let editorCanSave: @MainActor @Sendable () -> Bool = { [weak browser, weak window] in
            guard let window, browser?.isActiveCommandPane == true else { return false }
            return currentEditor() && (window.isKeyWindow || controlledWindow)
                && window.attachedSheet == nil && !Task.isCancelled
        }
        let maySave: @MainActor @Sendable () -> Bool = { ownsPage(page.id) && editorCanSave() }
        let message = "Checking the original R2 object…"
        let reading = CloudDraftRead { [weak self, weak window, session] () async throws -> (R2OriginalTextSaveOutcome, S3EditorDraft?)? in
            guard let self, let window else { throw R2OriginalTextSaveFailure.changed }
            let checked = try await session.readR2OriginalTextDraft(matching: original, in: page)
            guard maySave() else { throw R2OriginalTextSaveFailure.changed }
            let detail = "Save your edits to “\(original.name)”? Traverse keeps the previous text on this Mac and checks the result in R2. Bucket access rules still apply."
            guard await confirmS3Action("Save Changes to Cloudflare R2?", detail: detail, button: "Save Changes", returningKeyFocus: true, in: window)
            else { return nil }
            guard maySave() else { throw R2OriginalTextSaveFailure.changed }
            notice = "Saving changes to Cloudflare R2…"
            currentBrowser?.renderS3BucketStatus()
            let outcome = try await session.saveR2OriginalText(contents, from: checked, in: page, history: history,
                                                              confirming: maySave)
            guard case .verified(let receipt) = outcome, ownsPage(page.id), !Task.isCancelled,
                  let refreshed = try? await session.list(page.folder), ownsPage(page.id), !Task.isCancelled else { return (outcome, nil) }
            show(refreshed)
            guard receipt.canContinueEditing else { return (outcome, nil) }
            let rebound = try? await session.rebindR2OriginalTextDraft(receipt, in: refreshed) {
                ownsPage(refreshed.id) && editorCanSave()
            }
            return (outcome, rebound)
        }
        activityRead?.task.cancel()
        request = (reading.id, reading.drain, "Stopping. Check R2 Original Save Activity for any submitted save.")
        notice = message
        browser.renderS3BucketStatus()
        defer {
            if request?.id == reading.id {
                request = nil
                if notice == message || notice == "Saving changes to Cloudflare R2…" { notice = nil }
                currentBrowser?.renderS3BucketStatus()
                checkLocalUploadActivity()
            }
        }
        guard let (outcome, rebound) = try await reading.result(deliveringSettlement: true) else { return nil }
        let result: String
        let needsFreshDraft: Bool
        switch outcome {
        case .verified(let receipt):
            if receipt.verifiedAt == nil {
                result = "R2 verified your changes. Review the local backup in R2 Original Save Activity before saving again."
            } else if rebound == nil {
                result = "R2 verified your changes. Reopen the current object to make another save."
            } else {
                result = "R2 verified your changes. The previous text is in R2 Original Save Activity."
            }
            needsFreshDraft = rebound == nil
        case .notSubmitted:
            result = "Traverse stopped before sending the save. The previous text is in R2 Original Save Activity."
            needsFreshDraft = false
        case .sawPreconditionFailure:
            result = "The R2 object changed before the save. Review the local backup in R2 Original Save Activity."
            needsFreshDraft = true
        case .needsReview:
            result = "The save needs verification. Check R2 Original Save Activity. Your editor text is still here."
            needsFreshDraft = true
        }
        if request?.id == reading.id, currentBrowser === browser, browser.locationVisitID == visit { notice = result }
        return (result, rebound, needsFreshDraft)
    }

    func publishDraft(_ contents: TextDocumentValue, named name: String, of original: S3EditorDraft,
                      confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard canPublishDraft(original), let browser = currentBrowser, let page, let history = uploadHistory, current() else {
            throw S3Failure.changed
        }
        let id = UUID(), visit = browser.locationVisitID
        let ownsVisit: @MainActor @Sendable () -> Bool = { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return currentBrowser === browser && browser.locationVisitID == visit && self.page?.id == page.id
                && request == nil && draftPublication?.id == id
        }
        activityRead?.task.cancel()
        let task = Task { [session] in
            let outcome = try await session.publishTextCopy(contents, named: name, of: original, in: page, history: history) {
                ownsVisit() && current() && !Task.isCancelled
            }
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && ownsVisit() && !Task.isCancelled ? try? await session.list(page.folder) : nil
            return DraftPublication(outcome: outcome, refreshed: refreshed)
        }
        let caption = "Publishing a draft copy to \(uploadProviderName)…"
        draftPublication = (id, task)
        notice = caption
        transferProgress = .init(completed: 0, total: 1)
        browser.renderS3BucketStatus()
        defer {
            if draftPublication?.id == id {
                draftPublication = nil
                transferProgress = nil
                if notice == caption { notice = nil }
                currentBrowser?.renderS3BucketStatus()
                checkLocalUploadActivity()
            }
        }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        if ownsVisit() {
            if let refreshed = result.refreshed { show(refreshed) }
            switch result.outcome {
            case .created: notice = "Published “\(name)” to \(uploadProviderName)."
            case .createdWithLocalRecord:
                hasUploadActivity = true
                notice = "Published “\(name)” to \(uploadProviderName). A record remains in \(uploadActivityTitle)."
            case .nameInUse: notice = S3Failure.nameInUse.userMessage
            case .needsReview, .stoppedWithLocalRecord:
                hasUploadActivity = true
                notice = "Check \(uploadActivityTitle) before trying this name again."
            }
        }
        return result.outcome
    }

    @objc func createFolder() { createEmptyItem(.folder) }
    @objc func createTextFile() { createEmptyItem(.textFile) }

    private func createEmptyItem(_ kind: S3EmptyItemKind) {
        guard canCreate(kind), let history = uploadHistory, let browser = currentBrowser, let page,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let isFolder = kind == .folder
        let isCloudflareFolder = isFolder && service == .cloudflare
        let provider = service.name
        let title = "\(isFolder ? "New Folder" : "New File") in \(provider)"
        let target = page.prefix.isEmpty ? page.folder.bucketName : page.folder.bucketName + "/" + page.prefix
        read(message: "Preparing a new item in \(provider)…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (S3UploadOutcome, S3BucketPage?, String)? in
            guard let self, let browser, let window else { throw S3Failure.changed }
            let initial = isFolder ? "New Folder" : FilenamePrompt.newFileDefaultName
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, initial) }
            else {
                let message = isFolder
                    ? "Create a folder in “\(target)”. \(provider) represents it with an empty marker. The bucket’s access rules apply."
                    : "Create an empty file in “\(target)”. The bucket’s access rules apply. " + FilenamePrompt.newFileInstructions
                name = await NativeTextInputSheet(title: title, confirmTitle: isFolder ? "Create Folder" : "Create File",
                    message: message, initial: initial, fieldLabel: isFolder ? "Folder name" : "File name") { text in
                        kind.acceptsName(text) ? nil : (isFolder ? "Enter a valid folder name." : "Enter a valid filename.")
                    }.choose(in: window)
            }
            guard let name else { return nil }
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && self.page?.id == page.id && !browser.isReadOnlyFileSession && canPresentUpload(in: window)
            }
            guard canSubmit() else { throw S3Failure.changed }
            transferProgress = .init(completed: 0, total: 1)
            notice = "Creating \(isFolder ? "a folder" : "a file") in \(provider)…"
            browser.renderS3BucketStatus()
            let outcome = try await session.createEmptyItem(kind, named: name, in: page, history: history, confirming: canSubmit)
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && canSubmit() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let self, let (outcome, refreshed, name) = result else { return }
            let completed = isCloudflareFolder ? "Created folder placeholder “\(name)” in \(provider)." : "Created “\(name)” in \(provider)."
            showPublication(outcome, refreshed: refreshed, completed: completed)
            if let refreshed, let index = refreshed.items.firstIndex(where: {
                $0.name.utf8.elementsEqual(name.utf8) && $0.isFolder == isFolder
            }) { listing.selectSourceIndex(index) }
        }
    }

    @objc func uploadFile() { prepareLocalUpload(nil) }

    func receiveLocalPaneFiles(_ offer: BrowserLocalCopyOffer, for pageID: UUID) -> Bool {
        guard canReceiveLocalPaneFiles(offer.urls.count), page?.id == pageID, offer.isCurrent else { return false }
        return prepareLocalUpload(offer)
    }

    @objc func pasteLocalCopies() {
        guard canPasteLocalFiles, let browser = currentBrowser else { return }
        guard let offer = browser.captureLocalCopyOffer(upTo: CloudUploadGroupReport.maximumFiles) else {
            notice = S3Failure.invalidUploadGroup.userMessage
            browser.renderS3BucketStatus()
            return
        }
        prepareLocalUpload(offer)
    }

    private func checkedLocalDrop(_ dragging: NSDraggingInfo) -> LocalFileDropSource? {
        guard canAcceptLocalFileOffer, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window, requiresActivePane: false),
              let source = BrowserDragDropController.captureLocalFileCopies(dragging, upTo: CloudUploadGroupReport.maximumFiles,
                excluding: browser.chosenCloudRoots, controlAliases: table.behavior.controlAliasesEnabled,
                allowingSingleFolder: canReceiveLocalFolder),
              !acceptedDrops.contains(source.key) else { return nil }
        return source
    }

    private func acceptLocalDrop(_ dragging: NSDraggingInfo) -> Bool {
        guard let source = checkedLocalDrop(dragging), let browser = currentBrowser else { return false }
        if !browser.isActiveCommandPane { browser.workspace?.activate(browser, focus: false) }
        let offer = BrowserLocalCopyOffer(drop: source)
        let accepted = source.urls.first?.hasDirectoryPath == true
            ? prepareLocalFolderUpload(offer) : prepareLocalUpload(offer)
        guard accepted else { return false }
        acceptedDrops.append(source.key)
        if acceptedDrops.count > 64 { acceptedDrops.removeFirst() }
        return true
    }

    var transferProviderID: String { "s3:\(root.connectionID.uuidString)" }
    var transferProviderName: String { uploadProviderName }
    var transferHostBrowser: BrowserViewController? { currentBrowser }
    func clearTransferNotice() {
        notice = nil
        currentBrowser?.renderS3BucketStatus()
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
            progress("Staging “\(item.name)” from \(transferProviderName)…")
            let data = try await session.readPreviewBytes(item, in: page)
            let url = try await ManagedCloudCache.shared.stageStreamingFile(jobID: jobID, filename: item.name) { handle in
                try handle.write(contentsOf: data)
            }
            staged.append(url)
        }
        return staged
    }

    func canAcceptStagedTransfer(fileCount: Int, includesFolders: Bool, intoFolderRow: Int?) -> Bool {
        fileCount > 0 && !includesFolders && canChooseUploadFile
    }

    func acceptStagedTransfer(urls: [URL], intoFolderRow: Int?, onComplete: @escaping @MainActor () -> Void) -> Bool {
        guard !urls.isEmpty, canChooseUploadFile else { return false }
        if let browser = currentBrowser, !browser.isActiveCommandPane {
            browser.workspace?.activate(browser, focus: false)
        }
        let offer = BrowserLocalCopyOffer(urls: urls)
        guard prepareLocalUpload(offer, fromStagedTransfer: true) else { return false }
        let activeTask = request?.task
        Task { @MainActor in
            defer { onComplete() }
            await activeTask?.value
        }
        return true
    }

    @discardableResult private func prepareLocalUpload(_ offer: BrowserLocalCopyOffer?, fromStagedTransfer: Bool = false) -> Bool {
        guard canChooseUploadFile, offer.map({ $0.urls.count <= CloudUploadGroupReport.maximumFiles }) != false,
              let history = uploadHistory, let browser = currentBrowser, let page,
              let window = browser.viewIfLoaded?.window else { return false }
        let presentable = fromStagedTransfer
            ? (!browser.isBrowserSuspended && window.attachedSheet == nil)
            : canPresentUpload(in: window)
        guard presentable else { return false }
        let isR2 = page.service == .cloudflare
        let isScaleway = page.service == .scaleway
        let provider = uploadProviderName
        let activityTitle = uploadActivityTitle
        let capturedRoots = browser.chosenCloudRoots
        typealias Result = CloudUploadPresentation.Result<(S3UploadOutcome, String), S3BucketPage>
        let stop = isScaleway ? "Stopping. Check \(activityTitle) for any submitted upload." : nil
        read(message: "Preparing an upload to \(provider)…", trackingUpload: true, deliveringAfterStop: true, stopNotice: stop,
             { [weak self, weak browser, weak window, session] current -> Result? in
            guard let self, let browser, let window else { throw S3Failure.changed }
            try offer?.requireCurrent()
            let files = if let offer { offer.urls } else { await chooseLocalUpload(in: window, service: page.service) }
            guard let files else { return nil }
            guard (1...CloudUploadGroupReport.maximumFiles).contains(files.count), Set(files).count == files.count
            else { throw S3Failure.invalidUploadGroup }
            let canSubmit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && self.page?.id == page.id && canPresentUpload(in: window)
                    && (!isScaleway || self.page?.canUploadScalewayFile == true)
                    && !browser.isReadOnlyFileSession && offer?.isCurrent != false
                    && !files.contains(where: { KnownCloudLocation.contains($0, including: browser.chosenCloudRoots) })
            }
            let observed = try await CloudUploadPresentation.observe(files, from: offer, in: browser,
                excluding: capturedRoots, whileCurrent: canSubmit) { url, roots, access, selection, row in
                do {
                    return try await S3UploadSource.observe(url, excluding: roots, retaining: access, matching: selection, listedRow: row,
                        allowsStagedFile: page.service == .amazon && files.count == 1)
                } catch S3Failure.responseLimit where isR2 {
                    throw files.count == 1 ? S3Failure.cloudflareUploadSize : S3Failure.invalidUploadGroup
                }
            }
            guard let source = observed.first, canSubmit() else { throw S3Failure.changed }
            if isScaleway, observed.count == 1, !(1...S3BucketSession.maximumScalewayUploadBytes).contains(source.byteCount) {
                throw S3Failure.localUploadUnavailable
            }
            let target = page.prefix.isEmpty ? page.folder.bucketName : page.folder.bucketName + "/" + page.prefix
            if observed.count > 1 {
                guard observed.allSatisfy({ $0.byteCount <= CloudUploadGroupReport.maximumFileBytes && (!isScaleway || $0.byteCount > 0) })
                else { throw S3Failure.invalidUploadGroup }
                let names = observed.map(\.name)
                if isScaleway {
                    let keys = Set(names.map { Data($0.utf8) })
                    guard keys.count == names.count, names.allSatisfy(S3BucketSession.acceptsUploadName)
                    else { throw S3Failure.invalidUploadGroup }
                    guard !page.items.contains(where: { keys.contains(Data($0.name.utf8)) })
                    else { throw S3Failure.nameInUse }
                }
                guard await CloudUploadPresentation.review(names, bytes: observed.map(\.byteCount),
                    destination: target, in: browser, window: window, kind: .objectStorage,
                    connectionKey: connectionPreferenceKey) else { return nil }
                try offer?.requireCurrent()
                guard canSubmit() else { throw S3Failure.changed }
                let roots = Array(Set(capturedRoots + browser.chosenCloudRoots))
                let report = try await session.uploadLocalFiles(observed, in: page, excluding: roots, history: history,
                    confirming: canSubmit, reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, canSubmit() else { return }
                        showGroupProgress(completed: completed, total: total, in: browser)
                    })
                let refreshed = report.verified > 0 && current() ? try? await session.list(page.folder) : nil
                return .group(report, refreshed)
            }
            let initial = S3BucketSession.acceptsUploadName(source.name) ? source.name : "New Object"
            let title = isScaleway ? "Upload File to Scaleway" : "Upload to \(provider)"
            let hasConflict = page.items.contains { $0.name.caseInsensitiveCompare(initial) == .orderedSame }
            let name = await CloudUploadPresentation.resolveSingleUploadName(
                suggestedName: initial,
                title: title,
                detail: "Create one object in “\(target)”. It will use the bucket’s access rules. \(provider) refuses an existing object with the same key.",
                fieldLabel: isScaleway ? "File name" : "Object name",
                confirmTitle: isScaleway ? "Upload File" : "Upload New Object",
                in: browser,
                window: window,
                connectionKey: connectionPreferenceKey,
                hasConflict: hasConflict,
                invalidNameMessage: "Enter a valid object name.",
                acceptsName: S3BucketSession.acceptsUploadName
            )
            guard let name else { return nil }
            try offer?.requireCurrent()
            guard canSubmit() else { throw S3Failure.changed }
            let isStaged = source.byteCount > S3UploadSource.maximumSingleFileBytes
            let uploading = "Uploading to \(provider)…", verifying = "Verifying the object in \(provider)…"
            transferProgress = .init(completed: 0, total: isStaged ? source.byteCount : 1)
            notice = isScaleway ? "Uploading and verifying in Scaleway…" : isStaged ? "Preparing the local upload…" : uploading
            browser.renderS3BucketStatus()
            let roots = Array(Set(capturedRoots + browser.chosenCloudRoots))
            let outcome: S3UploadOutcome
            if isScaleway {
                outcome = try await session.uploadScalewayFile(source, named: name, in: page, excluding: roots, history: history,
                    confirming: canSubmit)
            } else {
                outcome = try await session.upload(source, named: name, in: page, excluding: roots, history: history,
                    reporting: { [weak self, weak browser] update in
                        guard let self, let browser, canSubmit() else { return }
                        switch update {
                        case .transmitting(let count, let total):
                            guard notice != verifying, count > (transferProgress?.completed ?? 0) else { return }
                            notice = uploading
                            transferProgress = .init(completed: count, total: total)
                        case .verifying(let total):
                            notice = verifying
                            transferProgress = .init(completed: total, total: total)
                        }
                        browser.renderS3BucketStatus()
                    }, confirming: canSubmit)
            }
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && canSubmit() ? try? await session.list(page.folder) : nil
            return .single((outcome, name), refreshed)
        }) { [weak self] result, _ in
            guard let self, let result else { return }
            switch result {
            case .single(let (outcome, name), let refreshed):
                showPublication(outcome, refreshed: refreshed, completed: "Uploaded “\(name)” to \(provider).")
            case .group(let report, let refreshed):
                if let refreshed { show(refreshed) }
                let feedback = CloudUploadPresentation.message(for: report, reviewName: activityTitle)
                hasUploadActivity = hasUploadActivity || feedback.review
                notice = feedback.message
            }
        }
        return true
    }

    @objc func uploadLocalFolder() { prepareLocalFolderUpload() }

    @discardableResult private func prepareLocalFolderUpload(_ offer: BrowserLocalCopyOffer? = nil) -> Bool {
        guard offer == nil ? canUploadLocalFolder : canReceiveLocalFolder,
              let history = uploadHistory, let browser = currentBrowser, let page,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return false }
        let originalRoots = browser.chosenCloudRoots
        read(message: offer == nil ? "Choosing a local folder to upload…" : "Checking the dropped folder…",
            trackingUpload: true, deliveringAfterStop: true,
            { [weak self, weak browser, weak window, session] current -> (S3FolderUploadReport, S3BucketPage?, String)? in
                guard let self, let browser, let window, current(), canPresentUpload(in: window) else { throw S3Failure.changed }
                let selected = if let offer { offer.urls.first } else { await chooseLocalFolder(in: window) }
                guard let url = selected else { return nil }
                let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                    guard let self, let browser, let window else { return false }
                    return current() && self.page?.id == page.id && canPresentUpload(in: window) && !browser.isReadOnlyFileSession
                        && offer?.isCurrent != false
                        && !KnownCloudLocation.contains(url, including: originalRoots + browser.chosenCloudRoots)
                }
                guard admit() else { throw S3Failure.invalidUploadFolder }
                let lease = try await FolderAccessLease.acquireWithoutMaterializing(url)
                guard admit() else { throw S3Failure.changed }
                let source = try await S3UploadFolder.observe(lease.url, excluding: originalRoots + browser.chosenCloudRoots,
                    retaining: FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease]), matching: offer?.observation)
                guard admit() else { throw S3Failure.changed }
                let title = "Upload Folder to Amazon S3"
                let name: String?
                if let prompt = browser.operationNamePrompt { name = await prompt(title, source.name) }
                else {
                    let files = source.fileNames.map { String($0.prefix(100)) }.joined(separator: "\n")
                    let target = page.prefix.isEmpty ? page.folder.bucketName : page.folder.bucketName + "/" + page.prefix
                    let detail = files.isEmpty ? "Create an empty folder in “\(target)”." :
                        "Create a folder in “\(target)” and upload these files under a new prefix. The new objects use the bucket’s access rules. Completed files stay in S3 if the transfer stops.\n\n" + files
                    name = await NativeTextInputSheet(title: title, confirmTitle: "Upload Folder", message: detail,
                        initial: source.name, fieldLabel: "Folder name") { value in
                            S3BucketSession.acceptsUploadName(value) ? nil : "Enter a valid name for the new S3 folder."
                        }.choose(in: window)
                }
                guard let name else { return nil }
                guard admit() else { throw S3Failure.changed }
                notice = "Creating the new Amazon S3 folder…"
                browser.renderS3BucketStatus()
                let result = try await session.uploadLocalFolder(source, named: name, in: page,
                    excluding: originalRoots + browser.chosenCloudRoots, history: history, confirming: admit,
                    reporting: { [weak self, weak browser] completed, total in
                        guard let self, let browser, admit() else { return }
                        showGroupProgress(completed: completed, total: total, in: browser)
                    })
                let created = result.folder == .created || result.folder == .createdWithLocalRecord
                let refreshed = created && admit() ? try? await session.list(page.folder) : nil
                return (result, refreshed, name)
            }) { [weak self] reply, _ in
                guard let self, let (result, refreshed, name) = reply else { return }
                guard let files = result.files else {
                    showPublication(result.folder, refreshed: refreshed, completed: "Created “\(name)” in Amazon S3.")
                    return
                }
                if let refreshed { show(refreshed) }
                let feedback = CloudUploadPresentation.message(for: files, reviewName: "S3 Activity")
                hasUploadActivity = hasUploadActivity || feedback.review
                notice = files.stop == nil ? "Uploaded the folder to Amazon S3." : "Folder created. " + feedback.message
            }
        return true
    }

    private func showGroupProgress(completed: Int, total: Int, in browser: BrowserViewController) {
        transferProgress = .init(completed: completed, total: total)
        let provider = service == .amazon ? service.name : uploadProviderName
        notice = "Uploading \(completed + 1) of \(total) files to \(provider)…"
        browser.renderS3BucketStatus()
    }

    private func chooseLocalFolder(in window: NSWindow) async -> URL? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return localFolderForVerification }
        #endif
        return await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
            message: "Choose a local folder with up to eight files of 1 byte to 4 MiB each and no subfolders.")
    }

    typealias CopyDestination = CloudPaneCopyDestination<S3BucketPage>

    static func copyDestinations(from browser: BrowserViewController, in window: NSWindow, matching source: S3BucketPage? = nil)
        -> [CopyDestination] {
        CopyDestination.available(from: browser, in: window) { peer in
            guard let receiver = peer.currentS3BucketTab, receiver.canReceivePaneCopy, let page = receiver.page,
                  source.map({ page.canReceiveCopy(from: $0) }) ?? (page.service == .amazon) else { return nil }
            return (page, page.path.map(\.name))
        }
    }

    static func copyReceiver(_ destination: CopyDestination, from browser: BrowserViewController, in window: NSWindow,
                             matching source: S3BucketPage? = nil)
        -> S3BucketTabController? {
        guard let peer = destination.currentBrowser(from: browser, in: window), let receiver = peer.currentS3BucketTab,
              receiver.page?.id == destination.page.id, receiver.canReceivePaneCopy,
              source.map({ destination.page.canReceiveCopy(from: $0) }) ?? (destination.page.service == .amazon) else { return nil }
        return receiver
    }

    func receiveNextcloudCopy(_ source: WebDAVCopySource, named name: String, in expected: S3BucketPage,
                              whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        try await receivePaneCopy(from: "Nextcloud", completed: "Copied from Nextcloud to Amazon S3.",
                                 in: expected, whileSourceIsCurrent: whileSourceIsCurrent) {
            try await $0.copyFromNextcloud(source, named: name, in: expected, history: $1, confirming: $2)
        }
    }

    private func receivePaneCopy(from provider: String, completed: String, in expected: S3BucketPage,
        whileSourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
        publishing copy: @escaping (S3BucketSession, S3UploadHistory, @escaping @MainActor @Sendable () -> Bool)
            async throws -> S3UploadOutcome) async throws -> S3UploadOutcome {
        guard canReceivePaneCopy, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, page?.id == expected.id,
              whileSourceIsCurrent() else { throw S3Failure.changed }
        activityRead?.task.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let ownsDestination: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return isConnected && currentBrowser === browser && request?.id == id && browser.activeID == tab
                && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                && !browser.isReadOnlyFileSession && page?.id == expected.id
        }
        let transfer = Task { [session] in
            let outcome = try await copy(session, history) {
                !Task.isCancelled && ownsDestination() && whileSourceIsCurrent()
            }
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && !Task.isCancelled && ownsDestination() ? try? await session.list(expected.folder) : nil
            return (outcome, refreshed)
        }
        let drain = Task { [weak self, weak browser] in
            let result = await withTaskCancellationHandler { await transfer.result } onCancel: { transfer.cancel() }
            guard let self, request?.id == id else { return }
            let canDeliver = ownsDestination()
            request = nil
            transferProgress = nil
            guard canDeliver, let browser else { return }
            switch result {
            case .success(let (outcome, refreshed)):
                showPublication(outcome, refreshed: refreshed, completed: completed)
            case .failure(let error):
                notice = if error is CancellationError { "Copy stopped." }
                    else if let issue = error as? WebDAVFailure { issue.userMessage }
                    else { (error as? S3Failure ?? .unavailable).userMessage }
            }
            browser.renderS3BucketStatus()
            checkLocalUploadActivity()
        }
        request = (id, drain, Self.stopUploadNotice)
        notice = "Receiving a copy from \(provider)…"
        transferProgress = .init(completed: 0, total: 1)
        browser.renderS3BucketStatus()
        return try await withTaskCancellationHandler { try await transfer.value.0 } onCancel: { transfer.cancel() }
    }

    @objc func duplicateSelection() {
        guard canDuplicateSelection, let selected, let page, let history = uploadHistory, let browser = currentBrowser,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let revision = listing.selectionRevision
        let provider = page.service.name
        let title = "Duplicate in \(provider)"
        read(selected: selected.id, message: "Preparing a copy in \(provider)…", trackingUpload: true, deliveringAfterStop: true,
             { [weak self, weak browser, weak window, session] current -> (S3UploadOutcome, S3BucketPage?, String)? in
            guard let self, let browser, let window else { throw S3Failure.changed }
            let admit: @MainActor @Sendable () -> Bool = { [weak self, weak browser, weak window] in
                guard let self, let browser, let window else { return false }
                return current() && self.page?.id == page.id && self.listing.selectionRevision == revision
                    && !browser.isReadOnlyFileSession && canPresentUpload(in: window)
            }
            let original = selected.name as NSString
            let suffix = original.pathExtension
            let suggested = original.deletingPathExtension + " Copy" + (suffix.isEmpty ? "" : "." + suffix)
            let proposed = S3BucketSession.acceptsDraftName(suggested, differingFrom: selected.name) ? suggested : "Object Copy"
            let name: String?
            if let prompt = browser.operationNamePrompt { name = await prompt(title, proposed) }
            else {
                let proof = selected.canDuplicateWithServerChecksum
                    ? " Amazon S3 copies the object directly and must report a version ID and full-object SHA-256 checksum."
                    : ""
                name = await NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                    message: "Create a data copy in this prefix. It uses the bucket’s access and encryption settings and starts with fresh metadata and tags." + proof,
                    initial: proposed, fieldLabel: "New object name") { text in
                        S3BucketSession.acceptsDraftName(text, differingFrom: selected.name) ? nil : "Enter a different object name."
                    }.choose(in: window)
            }
            guard let name else { return nil }
            guard admit() else { throw S3Failure.changed }
            transferProgress = .init(completed: 0, total: 1)
            notice = "Copying and verifying the object in \(provider)…"
            browser.renderS3BucketStatus()
            let outcome = try await session.duplicate(selected, named: name, in: page, history: history, confirming: admit)
            let created = outcome == .created || outcome == .createdWithLocalRecord
            let refreshed = created && admit() ? try? await session.list(page.folder) : nil
            return (outcome, refreshed, name)
        }) { [weak self] result, _ in
            guard let (outcome, refreshed, name) = result else { return }
            self?.showPublication(outcome, refreshed: refreshed, completed: "Duplicated as “\(name)”.")
        }
    }

    private func showPublication(_ outcome: S3UploadOutcome, refreshed: S3BucketPage?, completed: String) {
        if let refreshed { show(refreshed) }
        switch outcome {
        case .created: notice = completed + (refreshed == nil ? " Refresh to see it." : "")
        case .createdWithLocalRecord:
            hasUploadActivity = true
            notice = completed + " A record remains in \(uploadActivityTitle)."
        case .nameInUse: notice = S3Failure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord:
            hasUploadActivity = true
            notice = "Check \(uploadActivityTitle) before trying this name again."
        }
    }

    private func chooseLocalUpload(in window: NSWindow, service: S3ObjectStorageService) async -> [URL]? {
        #if DEBUG
        if currentBrowser?.isControlledVerification == true { return localUploadsForVerification }
        #endif
        let message = switch service {
        case .scaleway: "Choose one available local file of 1 byte to 16 MiB, or up to eight files of 1 byte to 4 MiB each."
        case .cloudflare: "Choose one available local file up to 16 MiB or up to eight files of 4 MiB each."
        default: "Choose one available local file up to 64 MiB or up to eight files of 4 MiB each."
        }
        return await ResidentFileChooser.chooseFiles(in: window, prompt: "Choose Files", message: message, allowsMultiple: true)
    }

    private func canPresentUpload(in window: NSWindow, requiresActivePane: Bool = true) -> Bool {
        guard let browser = currentBrowser, !requiresActivePane || browser.isActiveCommandPane,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification { return uploadHistoryForVerification != nil }
        #endif
        return window.isVisible && window.isKeyWindow
    }

    @objc func reviewUploads() {
        guard canReviewUploads, let history = uploadHistory, let browser = currentBrowser, let page,
              let window = browser.viewIfLoaded?.window, canPresentUpload(in: window) else { return }
        let isScaleway = page.canReviewScalewayUploads
        let title = uploadActivityTitle
        read(message: "Opening \(title)…", { [weak self, weak window, session] current -> (Bool, String)? in
            let records = if isScaleway { try await session.pendingScalewayUploads(in: page, history: history) }
                else { try await session.pendingUploads(in: page, history: history) }
            guard let self, let window, current(), canPresentUpload(in: window) else { throw S3Failure.changed }
            if records.isEmpty {
                return (false, isScaleway ? "There are no local Scaleway upload records here." : "There are no local records for new S3 items here.")
            }
            let message = isScaleway ? "Check the current version and file bytes, or clear the record on this Mac."
                : "Check what currently uses the name on the server, or clear its local record."
            guard let choice = await CloudActivitySheet.choose(title: title, names: records.map(\.displayName),
                message: message, checkTitle: isScaleway ? "Check Uploaded File" : "Check Name", in: window) else { return nil }
            guard current(), canPresentUpload(in: window), records.indices.contains(choice.index) else { throw S3Failure.changed }
            let record = records[choice.index]
            if choice.action == .clear {
                if isScaleway { try await session.clearScalewayUpload(record, in: page, history: history) }
                else { try await session.clearUpload(record, in: page, history: history) }
                return (records.count > 1, "Local record cleared.")
            }
            let check = if isScaleway { try await session.checkScalewayUpload(record, in: page, history: history) }
                else { try await session.checkUpload(record, in: page, history: history) }
            let result = switch check {
            case .matchingObject: isScaleway ? "The current Scaleway version matches the local upload record."
                : "The current S3 object matches the local record."
            case .missingObject: isScaleway ? "Scaleway reports no file at the recorded name." : "S3 reports no object at the recorded key."
            case .differentObject: "The current object could not be matched to the local record."
            }
            return (true, result)
        }) { [weak self] result, _ in
            guard let self, let (hasRecords, message) = result else { return }
            activityUnavailable = false
            hasUploadActivity = hasRecords
            notice = message
        }
    }

    func checkLocalUploadActivity() {
        guard let page, let browser = currentBrowser else { return }
        let history = canReviewUploads ? uploadHistory : nil
        let aws = canReviewAWSOriginalSaves ? awsOriginalSaveHistory : nil
        guard history != nil || aws != nil else { return }
        let previous = activityRead?.task
        previous?.cancel()
        let id = UUID(), visit = browser.locationVisitID
        let task = Task { [weak self, weak browser, session] in
            defer {
                if let self, activityRead?.id == id {
                    activityRead = nil
                    currentBrowser?.renderS3BucketStatus()
                }
            }
            await previous?.value
            guard !Task.isCancelled else { return }
            let uploadRecords: [S3UploadReview]?
            if let history {
                uploadRecords = if page.canReviewScalewayUploads { try? await session.pendingScalewayUploads(in: page, history: history) }
                    else { try? await session.pendingUploads(in: page, history: history) }
            } else { uploadRecords = nil }
            let saves = if let aws { try? await session.pendingAWSOriginalTextSaves(in: page, history: aws) }
                else { nil as [S3AWSOriginalTextSaveReview]? }
            guard let self, let browser, currentBrowser === browser, browser.locationVisitID == visit,
                  self.page?.id == page.id, activityRead?.id == id, !isLoading, !Task.isCancelled else { return }
            if history != nil { activityUnavailable = uploadRecords == nil }
            if let uploadRecords { hasUploadActivity = !uploadRecords.isEmpty }
            if let saves { hasAWSOriginalSaveActivity = !saves.isEmpty }
        }
        activityRead = (id, task)
    }

    private func read<Value: Sendable>(selected: UUID? = nil, message: String? = nil,
        trackingUpload: Bool = false, deliveringAfterStop: Bool = false, stopNotice: String? = nil,
        requiresActiveSelectionPane: Bool = true,
        _ load: @escaping (@escaping @MainActor @Sendable () -> Bool) async throws -> Value,
        delivering deliver: @escaping (Value, BrowserViewController) -> Void) {
        guard let browser = currentBrowser, isConnected, draftPublication == nil else { return }
        activityRead?.task.cancel()
        let prior = request?.task
        prior?.cancel()
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        notice = message
        hasFailure = false
        transferProgress = nil
        let task = Task { [weak self, weak browser] in
            let ownsVisit: @MainActor @Sendable () -> Bool = {
                guard let self, let browser, self.currentBrowser === browser, self.request?.id == id,
                      browser.activeID == tab, browser.locationVisitID == visit else { return false }
                return selected == nil || ((!requiresActiveSelectionPane || browser.isActiveCommandPane) && self.selected?.id == selected)
            }
            let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && ownsVisit() }
            defer {
                if let self, request?.id == id {
                    request = nil
                    transferProgress = nil
                    if message == notice { notice = nil }
                    currentBrowser?.renderS3BucketStatus()
                    checkLocalUploadActivity()
                }
            }
            await prior?.value
            guard current() else { return }
            do {
                let result = try await load(current)
                guard current() || deliveringAfterStop && ownsVisit(), let browser else { return }
                self?.notice = nil
                deliver(result, browser)
            } catch {
                guard current(), let self else { return }
                hasFailure = message == nil
                if error as? S3Failure == .uploadNeedsReview { hasUploadActivity = true }
                if error as? S3Failure == .activityUnavailable { activityUnavailable = true }
                if let failure = error as? S3EarlierTextPromotionFailure, failure == .awaitingReview || failure == .capacityReached {
                    hasEarlierVersionActivity = true
                }
                notice = CloudRasterPresentation.failureMessage(error) ?? (error as? BrowserLocalCopyOffer.Changed)?.message
                    ?? (error as? FileOperationFailure)?.userMessage
                    ?? (error as? S3AWSOriginalTextSaveFailure)?.userMessage
                    ?? (error as? S3AWSOriginalTextBucketFailure)?.userMessage
                    ?? (error as? R2OriginalTextSaveFailure)?.userMessage
                    ?? (error as? S3EarlierTextPromotionFailure)?.userMessage
                    ?? (error as? WasabiBucketComplianceFailure)?.userMessage
                    ?? (error as? S3Failure ?? .unavailable).userMessage
            }
        }
        request = (id, task, stopNotice ?? (trackingUpload ? Self.stopUploadNotice : Self.stopReadNotice))
        browser.renderS3BucketStatus()
    }

    private func show(_ page: S3BucketPage) {
        if lastCheckedWasabiCompliance?.page != page.id { lastCheckedWasabiCompliance = nil }
        if !page.canReviewEarlierTextPromotions || self.page?.folder != page.folder { hasAWSOriginalSaveActivity = false }
        if !page.canReviewEarlierTextPromotions || self.page?.folder != page.folder { hasEarlierVersionActivity = false }
        if !(page.canReviewUploads || page.canReviewScalewayUploads) || self.page?.folder != page.folder {
            activityUnavailable = false
            hasUploadActivity = false
        }
        self.page = page
        archiveReview = nil
        listing.show(page.items.map { .init(name: $0.name, isFolder: $0.isFolder, byteCount: $0.byteCount,
            modifiedAt: $0.modifiedAt, location: $0.containingPath) }, in: .s3Bucket(page.folder),
            locationTitle: page.folder.nameSearch == nil ? nil : "Folder")
        if let selected = selectAfterNavigation {
            selectAfterNavigation = nil
            if let index = page.items.firstIndex(where: { $0.id == selected }) { listing.selectSourceIndex(index) }
        }
        currentBrowser?.updateNavigation()
        currentBrowser?.renderS3BucketStatus()
        currentBrowser?.refreshCloudStorageLocations()
        checkLocalUploadActivity()
    }

    @objc private func disconnectHere() { ApplicationS3Bucket.shared.disconnect(self) }
    @objc private func reconnectHere() {
        if let browser = currentBrowser { ApplicationS3Bucket.shared.reconnect(from: browser) }
    }

    @objc func copyFolderAddress() {
        guard canCopyFolderAddress, let browser = currentBrowser, let address = page?.folderAddress else { return }
        copyAddress(address, kind: "folder", in: browser)
    }

    @objc func copyObjectAddress() {
        guard canCopyObjectAddress, let browser = currentBrowser, let address = selectedObjectAddress else { return }
        copyAddress(address, kind: "object", in: browser)
    }

    private func copyAddress(_ address: String, kind: String, in browser: BrowserViewController) {
        if case .text = browser.clipboardWriter(address, []) {
            browser.clipboardState.clear()
            notice = "Copied the S3 \(kind) address."
        } else {
            notice = "Couldn’t copy the S3 \(kind) address."
        }
        browser.renderS3BucketStatus()
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        if canOpenSelection {
            let title = if page?.folder.nameSearch != nil { "Show in Folder" }
                else if selected?.isFolder == true { "Open Folder" }
                else if selected?.canPreviewImage == true { "Preview" }
                else { "Open Read-Only" }
            menu.addItem(BrowserMenus.item(title, #selector(activateSelection), target: self))
        }
        if canOpenFolderInNewTab {
            menu.addItem(BrowserMenus.item(openFolderTabTitle, #selector(openSelectedFolderInNewTab), target: self))
        }
        if canEditLocalCopy { menu.addItem(BrowserMenus.item("Edit a Local Copy…", #selector(editLocalCopy), target: self)) }
        if canReviewDeletedObjects { menu.addItem(BrowserMenus.item("Deleted Objects…", #selector(showDeletedObjects), target: self)) }
        if canCheckBucketVersioning { menu.addItem(BrowserMenus.item("Check Bucket Versioning", #selector(checkBucketVersioning), target: self)) }
        if canShowBucketSettings {
            menu.addItem(BrowserMenus.item("Block Public Access…", #selector(checkBucketPublicAccess), target: self))
            menu.addItem(BrowserMenus.item("Default Encryption…", #selector(checkBucketEncryption), target: self))
            menu.addItem(BrowserMenus.item("Lifecycle Rules…", #selector(checkBucketLifecycle), target: self))
            menu.addItem(BrowserMenus.item("Object Lock Defaults…", #selector(checkBucketObjectLock), target: self))
        }
        if canCheckScalewayVersioning {
            menu.addItem(BrowserMenus.item("Check Bucket Versioning…", #selector(checkScalewayVersioning), target: self))
        }
        if canCheckWasabiCompliance {
            menu.addItem(BrowserMenus.item("Check Wasabi Compliance…", #selector(checkWasabiCompliance), target: self))
        }
        if canCheckBackblazeLifecycle {
            menu.addItem(BrowserMenus.item("Check Lifecycle Rules…", #selector(checkBackblazeLifecycle), target: self))
        }
        if canBrowseVersions { menu.addItem(BrowserMenus.item("Version History…", #selector(showVersions), target: self)) }
        if canReviewEarlierVersionActivity {
            menu.addItem(BrowserMenus.item("S3 Version Activity…", #selector(reviewEarlierVersionActivity), target: self))
        }
        if canCopyEarlierVersion { menu.addItem(BrowserMenus.item(copyEarlierVersionTitle + "…", #selector(copyEarlierVersion), target: self)) }
        if canDownload {
            menu.addItem(BrowserMenus.item(hasDownloadGroup ? "Download Selected Files…" : "Download…",
                #selector(downloadSelection), target: self))
        }
        if canDownloadFolder { menu.addItem(BrowserMenus.item("Download Folder…", #selector(downloadFolderSelection), target: self)) }
        if canCheckArchiveAvailability { menu.addItem(BrowserMenus.item("Check Archive Availability", #selector(checkArchiveAvailability), target: self)) }
        if canRequestArchiveRestore { menu.addItem(BrowserMenus.item("Request Restore…", #selector(requestArchiveRestore), target: self)) }
        if canDownloadRestoredArchive { menu.addItem(BrowserMenus.item("Download Restored Copy…", #selector(downloadRestoredArchive), target: self)) }
        if canReviewArchiveRestores { menu.addItem(BrowserMenus.item("Archive Activity…", #selector(reviewArchiveRestores), target: self)) }
        if canReviewAWSOriginalSaves {
            menu.addItem(BrowserMenus.item("S3 Save Activity…", #selector(reviewAWSOriginalSaves), target: self))
        }
        if canReviewR2OriginalSaves {
            menu.addItem(BrowserMenus.item("R2 Original Save Activity…", #selector(reviewR2OriginalSaves), target: self))
        }
        if canCopyToLocalPane { menu.addItem(BrowserMenus.item(localPaneCopyTitle, #selector(copyToLocalPane), target: self)) }
        if canCopyToS3Pane, let page { menu.addItem(BrowserMenus.item("Copy to \(page.service.name) Pane…", #selector(copyToS3Pane), target: self)) }
        if canCopyToNextcloudPane { menu.addItem(BrowserMenus.item("Copy to Nextcloud Pane…", #selector(copyToNextcloudPane), target: self)) }
        if canShowProperties { menu.addItem(BrowserMenus.item("Get Info", #selector(showProperties), target: self)) }
        if canInspectObjectVersionMetadata {
            menu.addItem(BrowserMenus.item("Object Tags…", #selector(showObjectTags), target: self))
            menu.addItem(BrowserMenus.item("Object Lock Status…", #selector(showObjectLockStatus), target: self))
        }
        if isConnected {
            if canFindNames { menu.addItem(BrowserMenus.item("Find by Name in Amazon S3…", #selector(findNames), target: self)) }
            if canCopyFolderAddress { menu.addItem(BrowserMenus.item("Copy S3 Folder Address", #selector(copyFolderAddress), target: self)) }
            if canCopyObjectAddress { menu.addItem(BrowserMenus.item("Copy S3 Object Address", #selector(copyObjectAddress), target: self)) }
            if canCreateFolder { menu.addItem(BrowserMenus.item("New Folder…", #selector(createFolder), target: self)) }
            if canCreateTextFile {
                menu.addItem(BrowserMenus.item(FilenamePrompt.newFileTitle + "…", #selector(createTextFile), target: self))
            }
            if canChooseUploadFile { menu.addItem(BrowserMenus.item(fileUploadTitle, #selector(uploadFile), target: self)) }
            if canPasteLocalFiles { menu.addItem(BrowserMenus.item("Paste a Copy…", #selector(pasteLocalCopies), target: self)) }
            if canUploadLocalFolder { menu.addItem(BrowserMenus.item("Upload Folder to Amazon S3…", #selector(uploadLocalFolder), target: self)) }
            if canDuplicateSelection { menu.addItem(BrowserMenus.item("Duplicate…", #selector(duplicateSelection), target: self)) }
            if canReviewUploads { menu.addItem(BrowserMenus.item(uploadActivityTitle + "…", #selector(reviewUploads), target: self)) }
            menu.addItem(BrowserMenus.item("Connection Preferences…", #selector(openConnectionPreferences), target: self))
            menu.addItem(BrowserMenus.item("Refresh", #selector(refresh), target: self))
            menu.addItem(BrowserMenus.item("Disconnect S3", #selector(disconnectHere), target: self))
        } else if currentBrowser?.canConnectS3Bucket == true {
            menu.addItem(BrowserMenus.item("Reconnect…", #selector(reconnectHere), target: self))
        }
        return menu
    }

    private var connectionPreferenceKey: String {
        "s3:\(root.connectionID.uuidString.lowercased())"
    }

    @objc private func openConnectionPreferences() {
        guard let browser = currentBrowser, let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        CloudConnectionPreferencesSheet.present(
            connectionKey: connectionPreferenceKey,
            displayName: root.service.name,
            providerMark: .objectStorage(root.service),
            settings: browser.settings,
            in: window
        )
    }

    #if DEBUG
    var verifiedSnapshotContents: TextDocumentValue? { snapshots.values.first?.capturedContents }
    var verifiedComparison: EditorComparisonPlan? { versions.verifiedComparison }
    var versionChoiceForVerification: ((S3VersionHistory, NSView) -> CloudVersionPresentation.Choice?)?
    var metadataAlertForVerification: ((NSAlert) -> Void)?
    var deletedObjectChoiceForVerification: ((S3DeletedObjects, NSView) -> DeletedObjectChoice?)?
    var versionCopyChoiceForVerification: ((S3VersionHistory, NSView) -> UUID?)?
    var versionDownloadDestinationForVerification: (() -> URL?)?
    var downloadDestinationForVerification: (() -> URL?)?
    var downloadStagingForVerification: URL?
    var localUploadsForVerification: [URL]?
    var localFolderForVerification: URL?
    var uploadHistoryForVerification: S3UploadHistory? { didSet { checkLocalUploadActivity() } }
    var archiveRestoreHistoryForVerification: S3ArchiveRestoreHistory? { didSet { currentBrowser?.renderS3BucketStatus() } }
    var awsOriginalSaveHistoryForVerification: S3AWSOriginalTextSaveHistory?
    var r2OriginalSaveHistoryForVerification: R2OriginalTextSaveHistory?
    var earlierVersionHistoryForVerification: S3EarlierTextPromotionHistory?
    #endif
}

struct S3ReconnectVisit: Equatable {
    let location: S3BucketLocation
    let identity: S3ReconnectIdentity
    let visit: UUID
    let tab: UUID

    @MainActor init?(from browser: BrowserViewController) {
        guard case .s3Bucket(let location) = browser.location, let owner = browser.currentS3BucketTab,
              !owner.isConnected, owner.root.connectionID == location.connectionID else { return nil }
        self.location = location
        identity = owner.reconnectIdentity
        visit = browser.locationVisitID
        tab = browser.activeID
    }

    @MainActor func isCurrent(in browser: BrowserViewController) -> Bool {
        browser.isActiveCommandPane && Self(from: browser) == self
    }

    func accepts(_ candidate: S3ReconnectIdentity) -> Bool {
        if identity.scalewayProjectID != nil { return identity.permitsReadOnlyScalewayReconnect(to: candidate) }
        return identity == candidate
    }
}

@MainActor extension BrowserViewController {
    func savedS3Menu(_ shortcut: S3SavedConnection.SavedShortcut) -> NSMenu {
        savedCloudConnectionMenu(shortcut, title: "Open \(shortcut.provider.service.name)", open: #selector(openSavedS3(_:)),
            manage: #selector(manageSavedS3(_:)), enabled: canConnectS3Bucket && ApplicationS3Bucket.shared.savedShortcuts.contains(shortcut))
    }

    @objc private func openSavedS3(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? S3SavedConnection.SavedShortcut else { return }
        ApplicationS3Bucket.shared.openSaved(shortcut, from: self)
    }

    @objc private func manageSavedS3(_ item: NSMenuItem) {
        guard let shortcut = item.representedObject as? S3SavedConnection.SavedShortcut,
              canConnectS3Bucket, ApplicationS3Bucket.shared.savedShortcuts.contains(shortcut) else { return }
        ApplicationS3Bucket.shared.manage(shortcut, from: self)
    }

    func updateSavedS3Shortcut(_ updated: S3SavedConnection.SavedShortcut, replacing prior: S3SavedConnection.SavedShortcut) {
        var changed = false
        for index in tabs.indices {
            guard let owner = s3BucketTabs[tabs[index].id], owner.savedShortcut == prior else { continue }
            owner.savedShortcut = updated
            tabs[index].setConnectionDisplayName(updated.nickname, for: .s3Bucket(owner.root))
            changed = true
        }
        guard changed else { return }
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane { viewIfLoaded?.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
    }

    func installS3BucketTab(_ owner: S3BucketTabController, replacing disconnected: S3ReconnectVisit? = nil,
                           nickname: String? = nil) -> Bool {
        guard !isBrowserSuspended else { return false }
        var name = nickname
        if let disconnected {
            guard owner.isConnected, disconnected.accepts(owner.reconnectIdentity), disconnected.isCurrent(in: self) else { return false }
            if let prior = currentS3BucketTab, name == nil { name = tabs[activeIndex].connectionName(for: .s3Bucket(prior.root)) }
            guard tabs[activeIndex].replaceDisconnectedS3Location(disconnected.location, with: owner.root) else { return false }
            s3BucketTabs[activeID] = owner
        } else {
            guard canOpenBrowserTab else { return false }
            saveViewState()
            let tab = BrowserTab(location: .s3Bucket(owner.root))
            s3BucketTabs[tab.id] = owner
            tabs.append(tab)
            activeID = tab.id
        }
        if let name { tabs[activeIndex].nameCurrentConnection(name) }
        loadLocation(animatingTab: disconnected == nil)
        refreshCloudStorageLocations()
        return true
    }

    func loadS3BucketLocation(_ folder: S3BucketLocation) {
        let owner = currentS3BucketTab.flatMap { $0.root.connectionID == folder.connectionID ? $0 : nil }
        mountCloudTabView(owner, in: s3BucketHost) { renderS3BucketStatus() }
        owner?.attach(to: self, location: folder)
    }

    func renderS3BucketStatus() {
        guard isS3BucketLocation else { return }
        let owner = currentS3BucketTab
        let busy = owner?.isLoading == true, connected = owner?.isConnected == true
        let service = owner?.service ?? .compatible
        let label = service == .compatible ? "S3" : service.name
        loadingIndicator.show(busy, delayingFor: sessionID)
        let caption: String
        if let notice = owner?.notice { caption = notice }
        else if busy { caption = "Reading \(label) storage…" }
        else if let owner, let page = owner.page {
            var info = owner.listing.statusDetails
            if let archive = owner.archiveCaption { info.append(archive) }
            if let lifecycle = owner.objectLifecycleCaption { info.append(lifecycle) }
            if page.isIncomplete { info.append(page.folder.nameSearch == nil ? "Partial listing" : "Partial search") }
            caption = info.joined(separator: " · ")
        } else { caption = "\(label) storage is disconnected." }
        status.stringValue = caption
        status.toolTip = caption
        let action: StatusContextAction? = if busy {
            owner?.canStop == true
                ? currentStatusAction(title: "Stop", description: "Stop the S3 request") { $0.currentS3BucketTab?.stop() }
                : nil
        } else if owner?.page?.folder.nameSearch != nil {
            currentStatusAction(title: "Back to Folder", description: "Return to the prefix searched in S3") { $0.goUp(nil) }
        } else if owner?.hasAWSOriginalSaveActivity == true && owner?.canReviewAWSOriginalSaves == true {
            currentStatusAction(title: "Review Save…", description: "Review S3 Save Activity") { $0.currentS3BucketTab?.reviewAWSOriginalSaves() }
        } else if owner?.hasEarlierVersionActivity == true && owner?.canReviewEarlierVersionActivity == true {
            currentStatusAction(title: "Review Versions…", description: "Review S3 Version Activity") {
                $0.currentS3BucketTab?.reviewEarlierVersionActivity()
            }
        } else if owner?.activityUnavailable == true && owner?.canReviewUploads == true {
            currentStatusAction(title: "Check Again", description: "Check this Mac’s S3 upload records") { $0.currentS3BucketTab?.checkLocalUploadActivity() }
        } else if owner?.hasUploadActivity == true && owner?.canReviewUploads == true {
            currentStatusAction(title: "Review…", description: "Review \(owner?.uploadActivityTitle ?? "S3 Activity")") {
                $0.currentS3BucketTab?.reviewUploads()
            }
        } else if owner?.canDownloadRestoredArchive == true {
            currentStatusAction(title: "Download…", description: "Download a local copy of the restored S3 object") { $0.currentS3BucketTab?.downloadRestoredArchive() }
        } else if owner?.canRequestArchiveRestore == true {
            currentStatusAction(title: "Request Restore…", description: "Review a request to restore the selected S3 archive") { $0.currentS3BucketTab?.requestArchiveRestore() }
        } else if owner?.canCheckArchiveAvailability == true {
            currentStatusAction(title: "Check Availability", description: "Read the selected Amazon S3 archive’s restore status") { $0.currentS3BucketTab?.checkArchiveAvailability() }
        } else if owner?.canCheckBucketVersioning == true && owner?.versioningCaption == nil {
            currentStatusAction(title: "Check Versioning", description: "Read versioning for this Amazon S3 bucket") { $0.currentS3BucketTab?.checkBucketVersioning() }
        } else if owner?.canShowBucketSettings == true && owner?.publicAccessCaption == nil && owner?.listing.selectedSourceIndices.isEmpty == true {
            currentStatusAction(title: "Block Public Access…", description: "Read the bucket’s Block Public Access settings") { $0.currentS3BucketTab?.checkBucketPublicAccess() }
        } else if owner?.canCheckWasabiCompliance == true && owner?.wasabiComplianceCaption == nil
                    && owner?.listing.selectedSourceIndices.isEmpty == true {
            currentStatusAction(title: "Check Compliance…", description: "Check the reported Wasabi bucket Compliance policy") {
                $0.currentS3BucketTab?.checkWasabiCompliance()
            }
        } else if connected {
            currentStatusAction(title: "Refresh", description: "Refresh this S3 prefix") { $0.currentS3BucketTab?.refresh() }
        } else if owner != nil, canConnectS3Bucket {
            currentStatusAction(title: "Reconnect…", description: "Reopen this bucket and prefix") { ApplicationS3Bucket.shared.reconnect(from: $0) }
        } else if canConnectS3Bucket {
            currentStatusAction(title: "Connect…", description: "Open an S3 storage connection") { $0.connectS3Bucket(nil) }
        } else { nil }
        var context = connected ? "\(label) · \(owner?.root.bucketName ?? "Storage")" : "\(label) · Disconnected"
        if connected {
            if let prefix = owner?.page?.prefix, !prefix.isEmpty { context += " · " + prefix }
            if let query = owner?.page?.folder.nameSearch { context += " · Name Search · “\(query)”" }
            else if owner?.page?.canUpload == false && owner?.offersFileUpload != true { context += " · Read-only" }
            if let compliance = owner?.wasabiComplianceCaption { context += " · " + compliance }
            if let objectLock = owner?.bucketObjectLockCaption { context += " · " + objectLock }
            if let versioning = owner?.versioningCaption { context += " · " + versioning }
            if let access = owner?.publicAccessCaption { context += " · " + access }
            if let encryption = owner?.encryptionCaption { context += " · " + encryption }
            if let lifecycle = owner?.bucketLifecycleCaption { context += " · " + lifecycle }
            if owner?.activityUnavailable == true { context += " · Activity unavailable" }
        }
        showStatusContext(context, action: action, progress: busy ? owner?.transferProgress : nil,
            metrics: connected ? owner?.reportedVersions : nil)
        let phase: ConnectionIndicatorPhase = if !connected { .disconnected }
            else if busy { .connecting } else if owner?.hasFailure == true { .attention } else { .connected }
        connectionIndicator.contextAction = { [weak self] in
            guard let self else { return }
            if connected { currentS3BucketTab?.refresh() }
            else if currentS3BucketTab != nil { ApplicationS3Bucket.shared.reconnect(from: self) }
            else { connectS3Bucket(nil) }
        }
        let versioning = owner?.versioningDetails.map { "\n" + $0 } ?? ""
        let access = owner?.publicAccessCaption.map { "\nLast checked · " + $0 } ?? ""
        let encryption = owner?.encryptionCaption.map { "\nLast checked · " + $0 } ?? ""
        let lifecycle = owner?.bucketLifecycleCaption.map { "\nLast checked · " + $0 } ?? ""
        let objectLock = owner?.bucketObjectLockCaption.map { "\nLast checked · " + $0 } ?? ""
        connectionIndicator.configure(phase, detail: label + " · " + caption + versioning + access + encryption + lifecycle
            + objectLock, motion: settings.motion)
        validateNavigationButtons()
    }

    func updateS3BucketBreadcrumbs() -> Bool {
        guard case .s3Bucket(let location) = location else { return false }
        let path = currentS3BucketTab?.page?.path ?? [location]
        breadcrumbLocations = path.map(BrowserLocation.s3Bucket)
        pathControl.setBreadcrumbs(items: path.enumerated().map { index, folder in
            let item = NSPathControlItem()
            item.title = folder.name
            if index == 0 { item.image = BrowserProviderMark.forLocation(self.location)?.image(maximumSize: 15) ?? breadcrumbSymbol("cloud", "S3") }
            return item
        }, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = "Click a folder prefix in this S3 bucket."
        return true
    }

    @objc func downloadS3Selection(_ sender: Any?) { currentS3BucketTab?.downloadSelection() }
    @objc func checkS3ArchiveAvailability(_ sender: Any?) { currentS3BucketTab?.checkArchiveAvailability() }
    @objc func downloadS3RestoredArchive(_ sender: Any?) { currentS3BucketTab?.downloadRestoredArchive() }
    @objc func requestS3ArchiveRestore(_ sender: Any?) { currentS3BucketTab?.requestArchiveRestore() }
    @objc func reviewS3ArchiveRestores(_ sender: Any?) { currentS3BucketTab?.reviewArchiveRestores() }
    @objc func reviewAWSOriginalSaves(_ sender: Any?) { currentS3BucketTab?.reviewAWSOriginalSaves() }
    @objc func reviewR2OriginalSaves(_ sender: Any?) { currentS3BucketTab?.reviewR2OriginalSaves() }
    @objc func reviewS3EarlierVersionActivity(_ sender: Any?) { currentS3BucketTab?.reviewEarlierVersionActivity() }
    @objc func downloadS3FolderSelection(_ sender: Any?) { currentS3BucketTab?.downloadFolderSelection() }
    @objc func openS3FolderInNewTab(_ sender: Any?) { currentS3BucketTab?.openSelectedFolderInNewTab() }
    @objc func findNamesInS3(_ sender: Any?) { currentS3BucketTab?.findNames() }
    @objc func copyS3FolderAddress(_ sender: Any?) { currentS3BucketTab?.copyFolderAddress() }
    @objc func copyS3ObjectAddress(_ sender: Any?) { currentS3BucketTab?.copyObjectAddress() }
    @objc func showS3VersionHistory(_ sender: Any?) { currentS3BucketTab?.showVersions() }
    @objc func showS3ObjectTags(_ sender: Any?) { currentS3BucketTab?.showObjectTags() }
    @objc func showS3ObjectLockStatus(_ sender: Any?) { currentS3BucketTab?.showObjectLockStatus() }
    @objc func showDeletedS3Objects(_ sender: Any?) { currentS3BucketTab?.showDeletedObjects() }
    @objc func checkS3BucketVersioning(_ sender: Any?) { currentS3BucketTab?.checkBucketVersioning() }
    @objc func checkS3BucketPublicAccess(_ sender: Any?) { currentS3BucketTab?.checkBucketPublicAccess() }
    @objc func checkS3BucketEncryption(_ sender: Any?) { currentS3BucketTab?.checkBucketEncryption() }
    @objc func checkS3BucketLifecycle(_ sender: Any?) { currentS3BucketTab?.checkBucketLifecycle() }
    @objc func checkS3BucketObjectLock(_ sender: Any?) { currentS3BucketTab?.checkBucketObjectLock() }
    @objc func checkScalewayBucketVersioning(_ sender: Any?) { currentS3BucketTab?.checkScalewayVersioning() }
    @objc func checkWasabiBucketCompliance(_ sender: Any?) { currentS3BucketTab?.checkWasabiCompliance() }
    @objc func checkBackblazeBucketLifecycle(_ sender: Any?) { currentS3BucketTab?.checkBackblazeLifecycle() }
    @objc func copyEarlierS3Version(_ sender: Any?) { currentS3BucketTab?.copyEarlierVersion() }
    @objc func uploadS3File(_ sender: Any?) { currentS3BucketTab?.uploadFile() }
    @objc func uploadS3Folder(_ sender: Any?) { currentS3BucketTab?.uploadLocalFolder() }
    @objc func reviewS3Uploads(_ sender: Any?) { currentS3BucketTab?.reviewUploads() }
}
