import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
@_spi(ApplicationOwnership) import CloudStorage
import Combine
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) import FileOperations
import SwiftUI

@MainActor
final class BrowserViewController: NSViewController {
    let settings: BrowserSettings
    let paneID: UUID
    weak var workspace: BrowserWorkspaceController?
    var paneViewMode: BrowserViewMode
    var effectiveViewMode: BrowserViewMode { location.isRemote || location.isArchive ? .details : tabs[activeIndex].presentationMode ?? (workspace == nil ? settings.viewMode : paneViewMode) }
    lazy var folderViews: ApplicationFolderViews = isVerificationSession || isReadOnlyFileSession
        ? ApplicationFolderViews(store: FolderViewStore(directory: nil)) : .shared
    var folderViewRevision = UUID()
    var showsComputerVolumes: Bool { location == .computer && !metadataSearch.isShowingResults }
    lazy var metadataSearch = BrowserSearchController(browser: self)
    lazy var inlineRename = BrowserInlineRenameController(browser: self)
    lazy var selectionGroupDraft = BrowserSelectionGroupDraftController(browser: self)
    var isActiveCommandPane: Bool { workspace.map { $0.activeBrowser === self } ?? true }
    var paneBody: NSStackView?
    lazy var pinsController = BrowserPinsController(stateDirectory: isVerificationSession ? nil : developmentStateDirectory)
    // Share one layout owner per private profile before view loading.
    lazy var sidebarLayoutOwner = BrowserSidebarLayoutRegistry.controller(directory: isVerificationSession ? nil : developmentStateDirectory)
    lazy var sidebarLayout = BrowserSidebarLayoutAdapter(browser: self, owner: sidebarLayoutOwner)
    lazy var savedServerLocations = SavedServerLocations.controller(directory: isVerificationSession ? nil : developmentStateDirectory)
    lazy var connectionService = ApplicationSMBConnections.shared
    var disconnectedServerSnapshot: [WorkspaceConnectionBookmark] = []
    let pinnedSidebar = BrowserPinnedSidebar()
    var connectionProperties: ConnectionPropertiesController?
    var addressEditingContext: BrowserAddressEditingContext?
    let fileSystem = LocalFileSystem(activityGate: ApplicationFileActivity.gate)
    let ordering = RowOrdering()
    var tabs: [BrowserTab]
    var smbTabs: [UUID: SMBTabController] = [:]
    let smbHost = NSView()
    var sftpTabs: [UUID: SFTPTabController] = [:]
    var googleDriveTabs: [UUID: GoogleDriveBrowserTabController] = [:]
    let googleDriveHost = ArchiveFocusHost()
    var isGoogleDriveLocation: Bool { if case .googleDrive = location { true } else { false } }
    var currentGoogleDriveTab: GoogleDriveBrowserTabController? { isGoogleDriveLocation ? googleDriveTabs[activeID] : nil }
    var webDAVTabs: [UUID: WebDAVTabController] = [:]
    let webDAVHost = ArchiveFocusHost()
    var isWebDAVLocation: Bool { if case .webDAV = location { true } else { false } }
    var currentWebDAVTab: WebDAVTabController? { isWebDAVLocation ? webDAVTabs[activeID] : nil }
    var dropboxTabs: [UUID: DropboxTabController] = [:]
    let dropboxHost = ArchiveFocusHost()
    var isDropboxLocation: Bool { if case .dropbox = location { true } else { false } }
    var currentDropboxTab: DropboxTabController? { isDropboxLocation ? dropboxTabs[activeID] : nil }
    var oneDriveTabs: [UUID: OneDriveTabController] = [:]
    let oneDriveHost = ArchiveFocusHost()
    var isOneDriveLocation: Bool { if case .oneDrive = location { true } else { false } }
    var currentOneDriveTab: OneDriveTabController? { isOneDriveLocation ? oneDriveTabs[activeID] : nil }
    var seafileTabs: [UUID: SeafileTabController] = [:]
    let seafileHost = ArchiveFocusHost()
    var isSeafileLocation: Bool { if case .seafile = location { true } else { false } }
    var currentSeafileTab: SeafileTabController? { isSeafileLocation ? seafileTabs[activeID] : nil }
    var s3BucketTabs: [UUID: S3BucketTabController] = [:]
    let s3BucketHost = ArchiveFocusHost()
    var isS3BucketLocation: Bool { if case .s3Bucket = location { true } else { false } }
    var currentS3BucketTab: S3BucketTabController? { isS3BucketLocation ? s3BucketTabs[activeID] : nil }
    var kDriveAPITabs: [UUID: KDriveAPITabController] = [:]
    let kDriveAPIHost = ArchiveFocusHost()
    var isKDriveAPILocation: Bool { if case .kDriveAPI = location { true } else { false } }
    var currentKDriveAPITab: KDriveAPITabController? { isKDriveAPILocation ? kDriveAPITabs[activeID] : nil }
    var pCloudAPITabs: [UUID: PCloudAPITabController] = [:]
    let pCloudAPIHost = ArchiveFocusHost()
    var isPCloudAPILocation: Bool { if case .pCloudAPI = location { true } else { false } }
    var currentPCloudAPITab: PCloudAPITabController? { isPCloudAPILocation ? pCloudAPITabs[activeID] : nil }
    var koofrAPITabs: [UUID: KoofrAPITabController] = [:]
    let koofrAPIHost = ArchiveFocusHost()
    var isKoofrAPILocation: Bool { if case .koofrAPI = location { true } else { false } }
    var currentKoofrAPITab: KoofrAPITabController? { isKoofrAPILocation ? koofrAPITabs[activeID] : nil }
    var archiveTabs: [UUID: ArchiveTabController] = [:]
    let archiveHost = ArchiveFocusHost()
    var isArchiveLocation: Bool { location.isArchive }
    #if DEBUG
    var reconnectPresenterForVerification: ((WorkspaceReconnectTarget) -> Void)?
    var defaultOpenForVerification: ((URL) -> Bool)?
    var finderRevealForVerification: (([URL]) -> Void)?
    var finderOpenFolderForVerification: ((URL) -> Bool)?
    #endif
    var sftpClosedUploadNotices: [UUID: RemoteClosedTransferNotice] = [:]
    let sftpHost = NSView()
    var isSFTPLocation: Bool { if case .sftp = location { true } else { false } }
    var isRemoteLocation: Bool { location.isRemote }

    var activeRemoteTransferReceiver: (any RemoteTransferReceiver)? {
        if let t = currentGoogleDriveTab { return t }
        if let t = currentWebDAVTab { return t }
        if let t = currentDropboxTab { return t }
        if let t = currentOneDriveTab { return t }
        if let t = currentSeafileTab { return t }
        if let t = currentS3BucketTab { return t }
        if let t = currentKDriveAPITab { return t }
        if let t = currentPCloudAPITab { return t }
        if let t = currentKoofrAPITab { return t }
        if isSFTPLocation, let t = sftpTabs[activeID] { return t }
        if isSMBLocation, let t = smbTabs[activeID] { return t }
        return nil
    }

    var activeRemoteTransferSource: (any RemoteTransferSource)? {
        if let t = currentGoogleDriveTab { return t }
        if let t = currentWebDAVTab { return t }
        if let t = currentDropboxTab { return t }
        if let t = currentOneDriveTab { return t }
        if let t = currentSeafileTab { return t }
        if let t = currentS3BucketTab { return t }
        if let t = currentKDriveAPITab { return t }
        if let t = currentPCloudAPITab { return t }
        if let t = currentKoofrAPITab { return t }
        if isSFTPLocation, let t = sftpTabs[activeID] { return t }
        if isSMBLocation, let t = smbTabs[activeID] { return t }
        return nil
    }
    var isSMBLocation: Bool { if case .smb = location { true } else { false } }
    var activeID: UUID
    /// Native editor end/selection notifications may reenter persistence while
    /// a new logical visit is replacing the previously visible surface.
    var isInstallingLocation = false
    var closedTabs: [ClosedBrowserTab] = []
    var activeIndex: Int { tabs.firstIndex { $0.id == activeID } ?? 0 }
    var location: BrowserLocation { tabs[activeIndex].location }
    var isControlledVerification: Bool {
        #if DEBUG
        isVerificationSession && ProcessInfo.processInfo.arguments.contains("--offscreen")
        #else
        false
        #endif
    }

    let tabStrip = TabStripView()
    var navigationSurface: NavigationGlassSurface?
    var sidebarSurface: NavigationGlassSurface?
    var contentSurface: NavigationGlassSurface?
    var statusSurface: NavigationGlassSurface?
    var statusRow: NSStackView?
    var addressLayout: BrowserAddressLayout?
    let pathControl = ExplorerPathControl()
    lazy var quickLook = BrowserQuickLookController(browser: self)
    lazy var openAndShare = BrowserOpenAndShareController(browser: self)
    lazy var dragDrop = BrowserDragDropController(browser: self)
    lazy var paneTransfers = BrowserPaneTransfers(browser: self)
    lazy var sftpDownload = BrowserSFTPDownload(browser: self)
    lazy var remoteBatchDownload = BrowserRemoteBatchDownload(browser: self)
    lazy var smbDownload = BrowserSMBDownload(browser: self)
    lazy var smbFolderDownload = BrowserRemoteFolderDownload(browser: self, kind: .smb)
    lazy var sftpFolderDownload = BrowserRemoteFolderDownload(browser: self, kind: .sftp)
    lazy var sftpUpload = BrowserSFTPUpload(browser: self)
    lazy var sftpNewFile = BrowserSFTPNewFile(browser: self)
    lazy var smbUpload = BrowserSMBUpload(browser: self)
    lazy var smbNewItems = BrowserSMBNewItems(browser: self)
    var smbClosedUploadNotices: [UUID: RemoteClosedTransferNotice] = [:]
    lazy var sftpFolderUpload = BrowserSFTPFolderUpload(browser: self)
    lazy var sftpPaneUpload = BrowserSFTPPaneUpload(browser: self)
    lazy var sftpDropUpload = BrowserSFTPDropUpload(browser: self)
    lazy var sftpFileActions = BrowserSFTPFileActions(browser: self)
    lazy var smbFileActions = BrowserSMBFileActions(browser: self)
    lazy var pinDrop = BrowserPinDrop(browser: self)
    var breadcrumbLocations: [BrowserLocation] = []
    let pathField = NSTextField()
    lazy var addressCompletion = BrowserAddressCompletionController(browser: self)
    let pathContainer = BrowserAddressRow()
    var navigationButtons: [(NSButton, Selector)] = []
    let filterField = BrowserToolbarSearchField()
    lazy var folderFilter = BrowserLocalFilterController(browser: self)
    lazy var commandFinder = CommandFinderController(browser: self)
    lazy var nameSelection = BrowserNameSelection(browser: self)
    lazy var gitControls = BrowserGitControls(browser: self)
    var contentSearchWindow: ContentSearchWindowController?
    var smartCleanupWindow: SmartCleanupWindowController?
    lazy var sidebarCustomization: BrowserSidebarCustomizationController = BrowserSidebarCustomizationRegistry.owner(
        for: isVerificationSession ? nil : developmentStateDirectory
    )
    let sidebarCustomizationWindow = SidebarCustomizationWindowController()
    var sidebarTintView: NSView?
    let gitFooterButton = BrowserKeyboardButton()
    let outline = BrowserSidebarOutlineView()
    let table = FileTableView()
    var detailsHeader: NSTableHeaderView?
    let tableCornerView = ThemedTableCornerView()
    let tableHeaderLeadingFill = ThemedTableCornerView()
    let folderScroll = NSScrollView()
    let iconBrowser = FileIconBrowserView()
    let columnBrowser = MillerColumnsBrowserView()
    var presentedFileViewMode = BrowserViewMode.details
    var filePresentationID = UUID()
    let volumeBrowser = VolumeBrowserView()
    var computerScroll: NSScrollView { volumeBrowser.scrollView }
    let overlay = NSView()
    let overlayTitle = label("Loading…", size: 18, weight: .semibold)
    let overlayDetail = label("", size: 13, color: .secondaryLabelColor)
    let overlayActions = NSStackView()
    private var overlayFolderAction: NSButton?
    var overlayPrivacyAction: NSButton?
    var overlayDriveAction: NSButton?
    var accessDiagnostic: FolderAccessDiagnostic?
    private var onlineFolderFinderVisit: UUID?
    lazy var folderAccess = FolderAccessController(stateDirectory: isVerificationSession ? nil : developmentStateDirectory)
    var rememberedFolders: [FolderAccessRestoreResult] = []
    lazy var sessionPersistence = BrowserSessionController(stateDirectory: isVerificationSession ? nil : developmentStateDirectory)
    let rememberedFolderSidebar = RememberedFolderSidebar()
    let directoryMonitor = DirectoryMonitor(activityGate: ApplicationFileActivity.gate)
    lazy var folderSummary = BrowserFolderSummaryController(browser: self)
    var directoryObservation: DirectoryObservation?
    /// Exact access already acquired for the successfully listed visit. Hover
    /// may retain it, but must never activate another saved/bookmarked grant.
    var summaryBrowsingAccess: FileAccessLifetimes?
    var directoryRefreshTask: Task<Void, Never>?
    var directoryRefreshPending: DirectoryRefreshReason?
    var pendingICloudPublicationReveal: ICloudPublicationReveal?
    var isBackgroundRefreshing = false
    private var isBrowserClosed = false
    var isBrowserSuspended: Bool {
        get { isBrowserClosed || ApplicationFileActivity.gate.isClosed }
        set {
            isBrowserClosed = newValue
            if newValue { sidebarLayout.invalidate() }
        }
    }
    var browserObservers: [BrowserNotificationObservation] = []
    var fileOperations = LocalFileOperations(activity: ApplicationFileActivity.beginOperation)
    let operationCoordinator = ApplicationOperationCoordinator.shared
    var privateNames = ApplicationPrivateNames.shared { didSet { if isViewLoaded { installPrivateNamesAttention() } } }
    var privateNamesAttentionObservation: AnyCancellable?
    var privateNamesSheet: PrivateNamesSheet?
    lazy var recoverableFileOperations: RecoverableFileOperations? = {
        // Cold SMB Saved Versions needs the history context, not persistent
        // local browsing, pins, folder grants or workspace restoration.
        let historyRoot = GeneratedSandboxReview.smbOriginalSaveReviewAdmitted
            ? AppStorageLocations.stateDirectory : developmentStateDirectory
        guard !isVerificationSession,
              !isReadOnlyFileSession || GeneratedSandboxReview.smbOriginalSaveReviewAdmitted
                  || GeneratedSandboxReview.retainedEditorReadOnlyAdmitted,
              let directory = historyRoot else { return nil }
        return operationCoordinator.engine(at: directory.appendingPathComponent("operation-recovery", isDirectory: true))
    }()
    var recoveryRecords: [OperationRecoveryRecord] {
        get { operationHistory.recoveryRecords }
        set { operationHistory.recoveryRecords = newValue }
    }
    var refusedRecoveryEntries: [URL] {
        get { operationHistory.refusedRecoveryEntries }
        set { operationHistory.refusedRecoveryEntries = newValue }
    }
    var recoveryNextCursor: UUID? {
        get { operationHistory.recoveryNextCursor }
        set { operationHistory.recoveryNextCursor = newValue }
    }
    var recoveryUnfinishedCount: Int {
        get { operationHistory.recoveryUnfinishedCount }
        set { operationHistory.recoveryUnfinishedCount = newValue }
    }
    var recoveryHistoryReadiness: OperationHistoryReadiness {
        get { operationHistory.recoveryHistoryReadiness }
        set { operationHistory.recoveryHistoryReadiness = newValue }
    }
    var recoveryLookupTask: Task<Void, Never>?
    var recoveryLookupID: UUID?
    #if DEBUG
    var recoveryInspectionTask: Task<Void, Never>? { recoveryLookupTask ?? operationHistory.recoveryInspectionTask }
    var beforeRecoveryInspectionReturnsForVerification: (@MainActor () async -> Void)?
    var beforeRecoveryReminderBatchReturnsForVerification: (@MainActor () async -> Void)?
    var beforeOrdinaryUndoWorkerForVerification: (@MainActor () async -> Void)?
    var beforeSelectionGroupPerformForVerification: (@MainActor () async -> Void)?
    var beforeSelectionGroupReviewActionForVerification: (@MainActor () async -> Void)?
    var operationFolderAccessRequestForVerification: ((URL?) -> Void)?
    var requiresUndoFolderSelectionForVerification = false
    var undoFolderSelectionForVerification: ((URL) async -> FolderAccessChoice?)?
    #endif
    var recoveryWindow: OperationRecoveryWindowController?
    lazy var ownedTrash = BrowserOwnedTrash(browser: self)
    var groupedCopyRecoveryWindow: GroupedCopyRecoveryWindowController?
    var selectionGroupWindow: SelectionGroupResultsWindow?
    var retentionInspectionTask: Task<Void, Never>?
    var operationDiagnosticTrace: UUID?
    var completedOperationDiagnosticTrace: UUID?
    var retentionInspectionID: UUID?
    #if DEBUG
    var beforeRetentionInspectionForVerification: (@MainActor () async -> Void)?
    #endif
    var retentionRecords: [RecoveryRetentionRecord] = []
    var operationHistory = BrowserOperationHistory()
    var lastRecoveryRecordID: UUID? { get { operationHistory.recoveryRecordID } set { operationHistory.recoveryRecordID = newValue } }
    var transferConflictPrompt: (([TransferConflict]) async -> [UUID: TransferConflictResolution]?)?
    var transferMetadataPrompt: ((TransferMetadataPolicy) async -> TransferMetadataPolicy?)?
    var operationTask: Task<Void, Never>?
    var operationPreparationTask: Task<Void, Never>?
    var operationPreparationID: UUID?
    var clipboardState = BrowserClipboardState()
    var presentedScopedItemID: UUID?
    var cutPreparationTask: Task<Void, Never>? { get { clipboardState.cutPreparation } set { clipboardState.cutPreparation = newValue } }
    var clipboardRevision: UUID { get { clipboardState.revision } set { clipboardState.revision = newValue } }
    var pendingCut: FileOperationSelection? { get { clipboardState.pendingCut } set { clipboardState.pendingCut = newValue } }
    var pendingCutChangeCount: Int? { get { clipboardState.pendingCutChangeCount } set { clipboardState.pendingCutChangeCount = newValue } }
    var cutURLs: Set<URL> { get { clipboardState.cutURLs } set { clipboardState.cutURLs = newValue } }
    var transferPasteboard: NSPasteboard { get { clipboardState.pasteboard } set { clipboardState.pasteboard = newValue } }
    var transferFeedback: TransferClipboardFeedback? { get { clipboardState.feedback } set { clipboardState.feedback = newValue } }
    var transferClipboardTask: Task<Void, Never>? { get { clipboardState.observationTask } set { clipboardState.observationTask = newValue } }
    var lastOperationResult: FileOperationResult? { get { operationHistory.lastResult } set { operationHistory.lastResult = newValue } }
    var lastRecoveryAction: CopyRecoveryAction? { get { operationHistory.recoveryAction } set { operationHistory.recoveryAction = newValue } }
    var lastTransferContinuation: TransferContinuation? { get { operationHistory.continuation } set { operationHistory.continuation = newValue } }
    var continuationMoveClipboard: MoveClipboardContext? { get { operationHistory.moveClipboard } set { operationHistory.moveClipboard = newValue } }
    var operationNamePrompt: ((String, String) async -> String?)?
    var operationConflictPrompt: (([URL]) async -> Bool)?
    var operationTrashPrompt: ((Int) async -> Bool)?
    var operationResultPresenter: ((FileOperationResult) -> Void)?
    var operationErrorPresenter: ((String) -> Void)?
    #if DEBUG
    var queuedTransferStatusPresentedForVerification: ((UUID, String) -> Void)?
    // Explicit offscreen verification bypasses only foreground command gating.
    // It does not establish native focus/input delivery or privacy permission.
    var permitsBackgroundVerification = false
    #endif
    let footerOperationButton = OperationProgressButton(frame: .zero)
    let navigationOperationButton = OperationProgressButton(frame: .zero)
    let operationDetailsContainer = OperationProgressCardSurface(frame: .zero)
    let operationDetails = OperationProgressDetailsView(frame: .zero)
    let transferQueueDetails = TransferQueueInspectionView(frame: .zero)
    var operationFooterHeight: NSLayoutConstraint?
    var operationPresentationID: UUID?
    var operationPresentation: OperationProgressPresentation?
    var operationIndicatorDelay: Task<Void, Never>?
    var operationProgressMailbox: OperationProgressMailbox?
    var operationProgressTask: Task<Void, Never>?
    var operationProgressSink: (@Sendable (OperationProgress) -> Void)?
    var operationProgressState = OperationProgressState()
    var operationStopRequested = false
    var listedItemPropertiesController: ListedItemPropertiesController?
    lazy var propertiesController: FilePropertiesWindowController = FilePropertiesWindowController(retainAccess: { [weak self] urls in
        await self?.accessLifetime(for: urls)
    }, settings: settings, namesOwner: privateNames, fileSystem: fileSystem, copyText: { [weak self] value in
        _ = self?.clipboardWriter(value, [])
    }, revealInFinder: { [weak self] url in
        guard let self, !self.isBrowserSuspended, !self.isMetadataAccessQualification,
              let window = self.propertiesController.window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        self.revealInFinder(urls: [url])
        return true
    }, permitsCloudDownloadRemoval: { [weak self] in
        guard let self else { return false }
        return !self.isBrowserSuspended && !self.isReadOnlyFileSession
    }, copyPaths: { [weak self] urls in
        _ = self?.clipboardWriter(urls.map(\.path).joined(separator: "\n"), [])
    })
    let status = statusBarLabel("", size: 12, color: .secondaryLabelColor)
    let statusContext = statusBarLabel("", size: 11, color: .secondaryLabelColor)
    let statusContextMetrics = label("", size: 11, color: .secondaryLabelColor)
    let gitIndexStatus = label("", size: 11, color: .secondaryLabelColor)
    let statusStorage = BrowserStorageUsageView()
    let statusContextProgress: NSProgressIndicator = {
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.controlSize = .mini
        indicator.isIndeterminate = false
        indicator.isHidden = true
        indicator.translatesAutoresizingMaskIntoConstraints = false
        indicator.setAccessibilityLabel("Transfer progress")
        indicator.setAccessibilityIdentifier("browser-status-context-progress")
        return indicator
    }()
    let statusContextButton: BrowserKeyboardButton = {
        let button = BrowserKeyboardButton(title: "", action: {})
        button.isBordered = false
        InterfaceMetrics.setFont(button, base: .systemFont(ofSize: 11, weight: .medium))
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setAccessibilityIdentifier("browser-status-context-action")
        button.isHidden = true
        return button
    }()
    private var statusContextHeight: NSLayoutConstraint?
    private weak var statusContextRows: BrowserStatusContextRows?
    #if DEBUG
    var statusContextContainerForVerification: NSView? { statusContextHeight?.firstItem as? NSView }
    var renderLocalStatusContextForVerification: (() -> Void)?
    #endif
    struct StatusContextState {
        let message: String
        let action: StatusContextAction?
        let progress: StatusContextProgress?
        let storage: BrowserStorageUsage?
        let metrics: String?
        let isTransfer: Bool

        init(message: String, action: StatusContextAction?, progress: StatusContextProgress?,
             storage: BrowserStorageUsage?, metrics: String?, isTransfer: Bool = false) {
            self.message = message
            self.action = action
            self.progress = progress
            self.storage = storage
            self.metrics = metrics
            self.isTransfer = isTransfer
        }

        var isActiveTransfer: Bool {
            !message.isEmpty && (isTransfer || progress != nil || action?.title == "Stop")
        }
    }
    private(set) var ownStatusContext = StatusContextState(message: "", action: nil, progress: nil, storage: nil, metrics: nil)
    private weak var mirroredTransferSource: BrowserViewController?
    private var showsStatusContext = false
    private static let statusContextRowHeight: CGFloat = 22
    private static let statusMetricsRowHeight: CGFloat = 18
    static let maximumStatusHeight: CGFloat = 40 + statusContextRowHeight + statusMetricsRowHeight
    private(set) var displayedOnlineOnlyCount = 0
    lazy var cloudAvailabilityShortcut: BrowserKeyboardButton = .init(title: "", image: symbol("icloud", "Cloud Availability"),
        action: { [weak self] in
            guard let self, !self.cloudAvailabilityShortcut.isHidden else { return }
            self.showDownloadOptions(nil)
        })
    lazy var incompleteListingAction = BrowserKeyboardButton(title: "Retry Listing", action: { [weak self] in
        self?.recoverIncompleteListing()
    })
    lazy var driveStatus = DriveStatusControl(browser: self)
    lazy var connectionIndicator = ConnectionStatusControl { [weak self] in self?.reconnectFromConnectionStatus(nil) }
    var reconnectAfterDisconnect: ConnectionReconnectIntent?
    let clipboardStatus = ClipboardFeedbackView(frame: .zero)
    let operationResultsButton = NSButton(title: "Results", target: nil, action: nil)
    let recoveryAttentionButton = NSButton(title: "Recovery needs attention", target: nil, action: nil)
    let privateNamesAttentionButton = NSButton(title: "Saved Names", target: nil, action: nil)
    let viewModeControl = NSSegmentedControl()
    let loadingIndicator = NativeActivityIndicator()
    private(set) var standaloneSidebarSplit: NativeSidebarSplitView?
    private(set) var paneContentView: NSView!
    var sidebarRoots: [SidebarNode] = []
    var connectedLocationSnapshot: [BrowserConnectedLocation] = []
    var displayedEntries: [FileEntry] = []
    var rowsByURL: [URL: Int] = [:]
    var rawEntries: [FileEntry] = []
    var recordsNextExplicitVisit = false
    var volumes: [VolumeInfo] = []
    var listingTask: Task<Void, Never>?
    var orderingTask: Task<Void, Never>?
    var sidebarTasks: [Task<Void, Never>] = []
    var sessionID = UUID()
    private(set) var locationVisitID = UUID()
    // An exact folder in the active cloud visit supplies read-only
    // availability and Preview context for directly listed items.
    var cloudAvailabilityFolder: BrowserCloudFolderVisit?
    var cloudFolderHistory: [UUID: BrowserCloudFolderVisit] = [:]
    var syncedCloudLocations: [URL: BrowserSyncedCloudLocation] = [:]
    var savedSyncedCloudVisits: [UUID: SavedSyncedCloudVisit] = [:]
    var iCloudFolderActivity: BrowserICloudFolderActivity?
    var iCloudReviewObservation: (id: UUID, task: Task<Void, Never>)?
    var cloudFolderNavigation: (id: UUID, task: Task<Void, Never>)?
    var orderRevision = 0
    var isLoading = false
    var folderLoadingFeedbackTask: Task<Void, Never>?
    var folderLoadingFeedbackDeadline: ContinuousClock.Instant?
    var canvasTransition: BrowserCanvasTransition?
    var loadError: String?
    var issueCount = 0
    var updatingSelection = false
    var updatingSortIndicators = false
    var updatingSidebarSelection = false
    var restoringScroll = true
    var subscriptions: Set<AnyCancellable> = []
    var settingsWindow: NSWindow?
    var volumeObservers: [BrowserNotificationObservation] = []
    var volumeSessionID = UUID()
    #if DEBUG
    var queueRevisionCallbacksPendingForVerification = 0
    var operationProgressRendersForVerification = 0
    var beforeBeginReferencesForVerification: (() async -> Void)?
    var didFinishBeginForVerification: (() -> Void)?
    var readVolumesForVerification: (() async throws -> [VolumeInfo])?
    #endif
    var loadStarted = Date()
    var lastOrderRequest = Date.distantPast
    var firstRowsMilliseconds: Double?
    var enumerationMilliseconds: Double?
    var completeDisplayMilliseconds: Double?
    var clipboardWriter: (String?, [URL]) -> BrowserClipboard.Publication = { text, urls in
        BrowserClipboard.publish(text, urls: urls)
    }

    init(settings: BrowserSettings, paneID: UUID = UUID()) {
        self.settings = settings
        self.paneID = paneID
        paneViewMode = settings.viewMode
        let tab = BrowserTab(location: .computer)
        tabs = [tab]
        activeID = tab.id
        super.init(nibName: nil, bundle: nil)
        operationCoordinator.register(self)
        privateNames.configure(self)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        // Child split controllers may lay themselves out during construction.
        // Give them a real initial allocation before the containing window or
        // workspace installs the final frame.
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1140, height: 760))
        buildAddressRow()
        buildContent()
        table.onShortcut = { [weak self] in self?.routeBrowserShortcut($0) ?? false }
        iconBrowser.collectionView.onShortcut = { [weak self] in self?.routeBrowserShortcut($0) ?? false }
        columnBrowser.onShortcut = { [weak self] in self?.routeBrowserShortcut($0) ?? false }
        configureMillerColumnsPresentation()
        volumeBrowser.collectionView.onShortcut = { [weak self] in self?.routeBrowserShortcut($0) ?? false }
        volumeBrowser.onLocationMenu = { [weak self] in self?.locationMenu(for: $0) }
        volumeBrowser.onDriveMenu = { [weak self] in self?.driveMenu(for: $0) }
        volumeBrowser.connectedServers.onOpen = { [weak self] in self?.focusConnectedLocation($0) }
        volumeBrowser.connectedServers.onOpenSaved = { [weak self] in self?.openSavedServer($0) }
        volumeBrowser.connectedServers.onOpenCloud = { [weak self] route in
            guard let self, showsComputerVolumes, !isBrowserSuspended, view.window?.attachedSheet == nil else { return false }
            let started: Bool
            let providerTitle: String?
            switch route {
            case .live(.googleDrive(let drive)): return focusGoogleDriveLocation(drive)
            case .live(let root): return focusCloudStorageLocation(root)
            case .savedGoogleDrive(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "Google Drive"
                started = ApplicationGoogleDrive.shared.openSaved(shortcut, from: self)
            case .savedOneDrive(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "OneDrive"
                started = ApplicationOneDrive.shared.openSaved(shortcut, from: self)
            case .savedDropbox(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "Dropbox"
                started = ApplicationDropbox.shared.openSaved(shortcut, from: self)
            case .savedWebDAV(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = shortcut.provider.name
                started = ApplicationWebDAV.shared.openSaved(shortcut, from: self)
            case .savedSeafile(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "Seafile"
                started = ApplicationSeafile.shared.openSaved(shortcut, from: self)
            case .savedS3(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = shortcut.provider.service.name
                started = ApplicationS3Bucket.shared.openSaved(shortcut, from: self)
            case .savedKDriveAPI(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "kDrive"
                started = ApplicationKDriveAPI.shared.openSaved(shortcut, from: self)
            case .savedPCloudAPI(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "pCloud"
                started = ApplicationPCloudAPI.shared.openSaved(shortcut, from: self)
            case .savedKoofrAPI(let shortcut):
                workspace?.activate(self, focus: false)
                providerTitle = "Koofr"
                started = ApplicationKoofrAPI.shared.openSaved(shortcut, from: self)
            }
            if started, let providerTitle {
                beginCloudConnectionFeedback(providerTitle)
            }
            return started
        }
        volumeBrowser.connectedServers.onCloudMenu = { [weak self] route in
            switch route {
            case .live(let root): self?.cloudConnectionMenu(root)
            case .savedGoogleDrive(let shortcut): self?.savedGoogleDriveMenu(shortcut)
            case .savedOneDrive(let shortcut): self?.savedOneDriveMenu(shortcut)
            case .savedDropbox(let shortcut): self?.savedDropboxMenu(shortcut)
            case .savedWebDAV(let shortcut): self?.savedWebDAVMenu(shortcut)
            case .savedSeafile(let shortcut): self?.savedSeafileMenu(shortcut)
            case .savedS3(let shortcut): self?.savedS3Menu(shortcut)
            case .savedKDriveAPI(let shortcut): self?.savedKDriveAPIMenu(shortcut)
            case .savedPCloudAPI(let shortcut): self?.savedPCloudAPIMenu(shortcut)
            case .savedKoofrAPI(let shortcut): self?.savedKoofrAPIMenu(shortcut)
            }
        }
        volumeBrowser.connectedServers.onAdd = { [weak self] in
            guard let self, showsComputerVolumes, !isBrowserSuspended, view.window?.isKeyWindow == true else { return }
            workspace?.activate(self, focus: false)
            addNetworkConnection(nil)
        }
        volumeBrowser.connectedServers.onHideEmpty = { [weak self] in
            guard let self, showsComputerVolumes, !isBrowserSuspended else { return }
            settings.showsEmptyNetworkStorage = false
        }
        volumeBrowser.connectedServers.onToggleExpansion = { [weak self] in
            guard let self, showsComputerVolumes, !isBrowserSuspended else { return }
            settings.expandsNetworkStorage.toggle()
        }
        let connectionMenu: (BrowserConnectionIdentity) -> NSMenu? = { [weak self] identity in
            guard let self, let value = self.connectedLocationSnapshot.first(where: { $0.id == identity }) else { return nil }
            return self.connectedLocationMenu(value)
        }
        volumeBrowser.connectedServers.onMenu = connectionMenu
        volumeBrowser.connectedServers.onSavedMenu = { [weak self] in self?.savedServerMenu($0) }
        outline.onConnectionMenu = connectionMenu
        outline.onSavedServerMenu = { [weak self] in self?.savedServerMenu($0) }
        outline.onLocationMenu = { [weak self] in self?.locationMenu(for: $0) }
        outline.onRemotePinMenu = { [weak self] in self?.remotePinMenu($0) }
        loadingIndicator.style = .spinning
        loadingIndicator.controlSize = .small
        loadingIndicator.isDisplayedWhenStopped = false
        viewModeControl.segmentCount = BrowserViewMode.allCases.count
        viewModeControl.trackingMode = .selectOne
        viewModeControl.segmentStyle = .separated
        viewModeControl.controlSize = .small
        viewModeControl.target = self
        viewModeControl.action = #selector(changeViewFromControl(_:))
        viewModeControl.setAccessibilityLabel("File view")
        for (index, mode) in BrowserViewMode.allCases.enumerated() {
            viewModeControl.setImage(symbol(mode.symbolName, mode.rawValue), forSegment: index)
            viewModeControl.setToolTip(mode.rawValue, forSegment: index)
            viewModeControl.setWidth(28, forSegment: index)
        }
        let flexible = NSView()
        flexible.setContentHuggingPriority(.defaultLow, for: .horizontal)
        clipboardStatus.isHidden = true
        clipboardStatus.lineBreakMode = .byTruncatingTail
        clipboardStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        operationResultsButton.target = self
        operationResultsButton.action = #selector(showLastOperationResult(_:))
        operationResultsButton.bezelStyle = .recessed
        operationResultsButton.image = symbol("list.clipboard", "Last operation results")
        operationResultsButton.imagePosition = .imageLeading
        operationResultsButton.toolTip = "Inspect the last operation's individual results"
        operationResultsButton.setAccessibilityLabel("Last operation results")
        operationResultsButton.isHidden = true
        if !isVerificationSession { operationCoordinator.drives.startDiscovery() }
        recoveryAttentionButton.target = self
        recoveryAttentionButton.action = #selector(showOperationRecovery(_:))
        recoveryAttentionButton.bezelStyle = .recessed
        recoveryAttentionButton.image = symbol("exclamationmark.circle", "Recovery needs attention")
        recoveryAttentionButton.imagePosition = .imageLeading
        recoveryAttentionButton.contentTintColor = InterfaceStatusTone.warning.nativeColor
        recoveryAttentionButton.isHidden = true
        installPrivateNamesAttention()
        gitFooterButton.bezelStyle = .recessed
        gitFooterButton.controlSize = .small
        gitFooterButton.image = symbol("arrow.triangle.branch", "Git")
        gitFooterButton.imagePosition = .imageLeading
        gitFooterButton.target = self
        gitFooterButton.action = #selector(showGitMenu(_:))
        gitFooterButton.setAccessibilityLabel("Git branch and actions")
        gitFooterButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        gitFooterButton.cell?.lineBreakMode = .byTruncatingMiddle
        gitFooterButton.isHidden = true
        gitFooterButton.widthAnchor.constraint(lessThanOrEqualToConstant: 168).interfaceScaled.isActive = true
        incompleteListingAction.bezelStyle = .recessed
        incompleteListingAction.controlSize = .small
        incompleteListingAction.isHidden = true
        cloudAvailabilityShortcut.bezelStyle = .recessed
        cloudAvailabilityShortcut.controlSize = .small
        cloudAvailabilityShortcut.imagePosition = .imageOnly
        cloudAvailabilityShortcut.isHidden = true
        let footer = stack([loadingIndicator, connectionIndicator, status, cloudAvailabilityShortcut, incompleteListingAction,
                            flexible, clipboardStatus, privateNamesAttentionButton, recoveryAttentionButton, operationResultsButton,
                            footerOperationButton, driveStatus, viewModeControl], orientation: .horizontal)
        statusRow = footer
        footer.edgeInsets = NSEdgeInsets(top: 3, left: 14, bottom: 3, right: 14)
        let tabs = addressLayout!.tabRow
        let navigation = stack([tabs, pathContainer, metadataSearch.view], orientation: .vertical, spacing: 0)
        navigation.alignment = .leading
        for child in [tabs, pathContainer, metadataSearch.view] { child.widthAnchor.constraint(equalTo: navigation.widthAnchor).isActive = true }
        let surface = NavigationGlassSurface(contentView: navigation, embedsContentInGlass: false)
        // Visible arranged rows determine the surface's height atomically.
        // Updating a separate 78/118 constraint after hiding Search leaves an
        // intermediate layout with contradictory required heights.
        metadataSearch.onVisibilityChanged = { [weak self] in
            guard let self else { return }
            self.view.needsLayout = true
        }
        navigationSurface = surface
        let footerSurface = NavigationGlassSurface(contentView: makeStatusFooter(containing: footer), embedsContentInGlass: false)
        operationFooterHeight = footerSurface.heightAnchor.constraint(equalToConstant: InterfaceMetrics.points(28))
        operationFooterHeight?.isActive = true
        statusSurface = footerSurface
        let body = stack([surface, paneContentView, addressLayout!.bottomSurface, footerSurface], orientation: .vertical, spacing: 0)
        paneBody = body
        body.distribution = .fill
        body.alignment = .leading
        paneContentView.setContentHuggingPriority(.defaultLow, for: .vertical)
        paneContentView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        for child in body.arrangedSubviews { child.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        pin(body, inside: view, belowTitlebar: workspace == nil)
        buildOperationDetails()
        tabStrip.onNew = { [weak self] in self?.newTab(nil) }
        tabStrip.onSelect = { [weak self] in self?.selectTab($0) }
        tabStrip.connectionDetails = { [weak self] in self?.cloudConnectionDetails(for: $0) ?? [] }
        tabStrip.onAccessibleActivation = { [weak self] id in
            guard let self, self.tabs.contains(where:{$0.id == id}) else { return false }
            return self.prepareAccessibleBrowsingInteraction()
        }
        tabStrip.onClose = { [weak self] in self?.closeTab(id: $0) }
        tabStrip.onDuplicate = { [weak self] in self?.duplicateTab(id: $0) }
        tabStrip.canDuplicate = { [weak self] id in self?.canDuplicateTab(id: id) ?? false }
        tabStrip.onReopenClosed = { [weak self] in self?.reopenClosedTab() }
        tabStrip.onMove = { [weak self] in self?.moveTab(id: $0, before: $1) }
        tabStrip.canManageTabs = { [weak self] in self?.canManageBrowserTabs ?? false }
        tabStrip.canCreateTab = { [weak self] in self?.canOpenBrowserTab ?? false }
        tabStrip.canReopenClosed = { [weak self] in
            guard let self else { return false }
            return self.canManageBrowserTabs && !self.closedTabs.isEmpty
        }
        dragDrop.configureDestinationViews()
        connectSidebarLayout()
        table.onOpen = { [weak self] in self?.openSelection(nil) }
        table.onBack = { [weak self] in self?.goBack(nil) }
        table.onCopy = { [weak self] in self?.copyFileURLs(nil) }
        table.onCut = { [weak self] in self?.cutFileURLs(nil) }
        table.onPaste = { [weak self] in self?.pasteFileURLs(nil) }
        table.nameClickRenameEnabled = { [weak self] in self?.settings.renamesSelectedNameOnClick == true }
        table.onRename = { [weak self] in self?.renameSelection(nil) }
        table.onTrash = { [weak self] in self?.trashSelection(nil) }
        table.onPermanentDelete = { [weak self] in self?.deleteSelectionPermanently(nil) }
        table.onQuickLook = { [weak self] in self?.showQuickLook(nil) }
        table.onUndo = { [weak self] in self?.undoFileOperation(nil) }
        table.quickLookController = quickLook
        table.commandValidation = { [weak self] action in self?.fileResponderCommandEnabled(action) ?? false }
        configureFileIconPresentation()
        volumeBrowser.onOpen = { [weak self] url in
            self?.navigate(to: .directory(url))
            self?.focusBrowserContent()
        }
        volumeBrowser.onAccessibleActivation = { [weak self] in self?.prepareAccessibleBrowsingInteraction() ?? false }
        volumeBrowser.onBack = { [weak self] in self?.goBack(nil) }
        volumeBrowser.onCopy = { [weak self] in self?.copyFileURLs(nil) }
        volumeBrowser.onSelectionChange = { [weak self] in
            guard let self, self.showsComputerVolumes, !self.updatingSelection else { return }
            self.tabs[self.activeIndex].state.selection = self.selectedURLs
            self.recordBrowserSession()
            self.refreshStatus()
        }
        volumeBrowser.onCopyPath = { [weak self] urls in _ = self?.clipboardWriter(urls.map(\.path).joined(separator: "\n"), []) }
        volumeBrowser.onProperties = { [weak self] _ in self?.showProperties(nil) }
        connectPreferences()
        connectPins()
        if clipboardState.didChange == nil {
            // Standalone browser hosts also observe clipboard expiry. A real
            // workspace replaces this with its fan-out once all panes attach.
            clipboardState.didChange = { [weak self] in
                guard let self else { return }
                self.renderTransferFeedback()
                self.reloadFileRows(preserving: self.selectedURLs)
            }
        }
        configureAddressLayoutPreference()
        connectDisplayPreferences()
        InterfacePresentation.shared.register(view)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            browserObservers.append(BrowserNotificationObservation(name: name) { [weak self] notification in
                // The wrapper delivers on OperationQueue.main. A Settings or
                // another browser window must not revalidate this toolbar.
                let observedWindow = (notification.object as? NSWindow).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let window = self.viewIfLoaded?.window,
                          observedWindow == ObjectIdentifier(window) else { return }
                    Task { @MainActor [weak self, weak window] in
                        guard let self, let window, self.viewIfLoaded?.window === window else { return }
                        self.validateNavigationButtons()
                        self.gitControls.updateBadges(windowBecameKey: name == NSWindow.didBecomeKeyNotification)
                        if name == NSWindow.didBecomeKeyNotification {
                            self.refreshTrashIndicator()
                            if !self.retryOnlineFolderAfterFinder(in: window) {
                                self.gitControls.update(refreshingCheckout: true)
                            }
                            self.workspace?.preview.resumeFinderAvailability(in: window, from: self)
                            self.addressCompletion.resumeIfEditing()
                        }
                    }
                }
            })
        }
        updateMaterialSurfaces()
        for scroll in [folderScroll, iconBrowser.scrollView, columnBrowser.scrollView] {
            scroll.contentView.postsBoundsChangedNotifications = true
            browserObservers.append(BrowserNotificationObservation(name: NSView.boundsDidChangeNotification,
                object: scroll.contentView) { [weak self, weak scroll] _ in
                    Task { @MainActor [weak self, weak scroll] in
                        guard let self, let scroll, self.activeFileScrollView === scroll,
                              !self.updatingSelection, !self.restoringScroll else { return }
                        self.recordBrowserSession()
                        self.gitControls.updateBadges()
                    }
                })
        }
        browserObservers.append(BrowserNotificationObservation(center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { [weak self] _ in
                Task { @MainActor [weak self] in self?.updateMaterialSurfaces() }
            })
        updateNavigation()
        _ = folderSummary
    }

    func begin() {
        // Reference restoration can wait for macOS access. A new pane has no
        // current directory snapshot during that interval, even on a local path.
        isLoading = true
        beginFolderLoadingFeedback()
        let feedbackDeadline = folderLoadingFeedbackDeadline
        let initialVisit = sessionID
        Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            defer { self.didFinishBeginForVerification?() }
            #endif
            let restoresSession = self.settings.restoresSession
            #if DEBUG
            if let barrier = self.beforeBeginReferencesForVerification { await barrier() }
            #endif
            await self.refreshRememberedFolderReferences()
            if self.workspace != nil {
                // The window owns the complete pane snapshot and its writer.
            } else if self.settings.restoresSession == restoresSession {
                _ = await self.restoreBrowserSessionIfEnabled(expectedVisit: initialVisit)
            } else {
                self.sessionPersistence.setEnabled(self.settings.restoresSession)
                self.recordBrowserSession()
            }
            if self.sessionID == initialVisit, !self.isBrowserSuspended {
                self.loadLocation(initialFeedbackDeadline: feedbackDeadline)
            }
            if !self.isBrowserSuspended {
                if let workspace = self.workspace { workspace.requestInitialVolumeObservationIfNeeded() }
                else if self.location != .computer { await self.refreshVolumes() }
            }
            if self.workspace == nil || self.workspace?.primaryBrowser === self {
                if let engine = self.recoverableFileOperations {
                    await self.operationCoordinator.restoreCopyPreviewIfNeeded(engine: engine, settings: self.settings)
                }
                self.readOperationRecovery()
            }
        }
        _ = view
        rebuildSidebar()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(BrowserNotificationObservation(center: center, name: name) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isBrowserSuspended else { return }
                    await self.refreshVolumes()
                    if name == NSWorkspace.didUnmountNotification && self.location != .computer { self.refresh(nil) }
                }
            })
        }
    }

    func buildAddressRow() {
        pathControl.pathStyle = .standard
        pathControl.isEditable = false
        configureBreadcrumbContext(pathControl)
        pathControl.onNavigate = { [weak self] destination in
            guard let self else { return }
            if let url = destination.directoryURL, self.openSyncedDriveBreadcrumb(url) { return }
            self.navigate(to: destination)
        }
        pathControl.setAccessibilityLabel("Folder breadcrumbs")
        pathControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.cell = VerticallyCenteredTextFieldCell(textCell: "")
        pathField.isEditable = true
        pathField.isSelectable = true
        pathField.usesSingleLineMode = true
        pathField.cell?.wraps = false
        pathField.cell?.isScrollable = true
        pathField.font = .systemFont(ofSize: 13)
        pathField.placeholderString = "Enter a folder path"
        pathField.target = self
        pathField.action = #selector(locationEntered(_:))
        pathField.delegate = self
        pathField.setAccessibilityLabel("Folder path")
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathControl.onEdit = { [weak self] in self?.focusLocation(nil) }
        pathControl.onLocationMenu = { [weak self] location in
            guard let self else { return NSMenu() }
            self.workspace?.activate(self, focus: false)
            return self.locationMenu(for: location)
        }
        pathField.isBordered = false
        pathField.isBezeled = false
        pathField.drawsBackground = false
        let pathArea = AddressSurfaceView()
        pathArea.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathArea.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        pathArea.heightAnchor.constraint(equalToConstant: 28).interfaceScaled.isActive = true
        pathArea.installAddressControl(pathControl)
        pathArea.installAddressControl(pathField)
        pathArea.onEdit = { [weak self] in self?.toggleLocationEditing(nil) }
        pathField.isHidden = true
        let definitions: [(String, String, Selector, MicroAnimatedIconButton.MicroStyle)] = [
            ("Back", "arrow.left", #selector(goBack(_:)), .nudgeLeft),
            ("Forward", "arrow.right", #selector(goForward(_:)), .nudgeRight),
            ("Up", "arrow.up", #selector(goUp(_:)), .nudgeUp),
            ("Refresh", "arrow.clockwise", #selector(refresh(_:)), .spinClockwise),
            ("Open Terminal Here", "terminal", #selector(openTerminalHere(_:)), .subtlePop),
            ("Git Tools", "arrow.triangle.branch", #selector(showGitMenu(_:)), .subtlePop)
        ]
        let navigation = definitions.map { title, icon, action, microStyle -> NSButton in
            let button = MicroAnimatedIconButton(image: symbol(icon, title) ?? NSImage(), style: microStyle, target: self, action: action)
            button.motion = settings.motion
            button.isBordered = false
            button.bezelStyle = .recessed
            button.image = button.image?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            button.widthAnchor.constraint(equalToConstant: BrowserAddressLayout.buttonWidth(inWorkspace: workspace != nil)).interfaceScaled.isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).interfaceScaled.isActive = true
            button.toolTip = title
            button.setAccessibilityLabel(title)
            if action == #selector(showGitMenu(_:)) { button.isHidden = true }
            navigationButtons.append((button, action))
            return button
        }
        filterField.placeholderString = "Filter loaded filenames"
        filterField.delegate = self
        filterField.target = self
        filterField.action = #selector(clearEmptyFolderFilter(_:))
        filterField.setAccessibilityLabel("Filter filenames in this folder")
        filterField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderFilter.updateLayout(paneWidth: view.bounds.width)
        addressCompletion.layout()
        let address = stack(navigation + [pathArea, folderFilter.view, navigationOperationButton], orientation: .horizontal, spacing: workspace == nil ? 8 : 4)
        address.edgeInsets = NSEdgeInsets(top: 4, left: workspace == nil ? 12 : 8, bottom: 4, right: workspace == nil ? 12 : 8)
        address.heightAnchor.constraint(equalToConstant: 42).interfaceScaled.isActive = true
        pathArea.setContentHuggingPriority(.defaultLow, for: .horizontal)
        pin(address, inside: pathContainer)
        addressLayout = BrowserAddressLayout(browser: self, addressRow: address, pathArea: pathArea)
    }

    func buildContent() {
        let sidebarContent = SidebarBackgroundHostView()
        sidebarContent.onEmptySpaceMenu = { [weak self] in self?.outline.onEmptySpaceMenu?() }
        let tintOverlay = NSView()
        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false
        sidebarContent.addSubview(tintOverlay)
        NSLayoutConstraint.activate([
            tintOverlay.leadingAnchor.constraint(equalTo: sidebarContent.leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: sidebarContent.trailingAnchor),
            tintOverlay.topAnchor.constraint(equalTo: sidebarContent.topAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: sidebarContent.bottomAnchor)
        ])
        sidebarTintView = tintOverlay
        // Keep the live outline on the window's palette while its material adapts.
        let sidebarMaterial = NavigationGlassSurface(contentView: sidebarContent, embedsContentInGlass: false,
                                                     opaqueColor: .windowBackgroundColor)
        sidebarSurface = sidebarMaterial
        let outlineScroll = SidebarGlassyScrollView()
        let column = NSTableColumn(identifier: .init("location"))
        column.width = 184
        column.minWidth = 80
        column.resizingMask = .autoresizingMask
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        InterfaceMetrics.setRowHeight(outline, base: 27)
        outline.indentationPerLevel = 13
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.disclosureMotion = { [weak self] in self?.settings.motion ?? .init() }
        outline.setAccessibilityLabel("Locations and folders")
        outlineScroll.documentView = outline
        pin(outlineScroll, inside: sidebarContent, inset: 8)
        let fileContent = NSView()
        let fileMaterial = NavigationGlassSurface(contentView: fileContent, isGlassEnabled: false, embedsContentInGlass: false)
        contentSurface = fileMaterial
        // The workspace already has a native sidebar split. A pane only
        // needs its file surface, even when it supplies the active sidebar.
        if workspace != nil {
            paneContentView = fileMaterial
        } else {
            installStandaloneSidebar(sidebarMaterial, beside: fileMaterial)
        }
        setupTable()
        folderScroll.documentView = table
        folderScroll.hasVerticalScroller = true
        table.columnSizing.managesHorizontalScroller = true
        folderScroll.hasHorizontalScroller = false
        folderScroll.autohidesScrollers = true
        folderScroll.translatesAutoresizingMaskIntoConstraints = false; fileContent.addSubview(folderScroll)
        tableHeaderLeadingFill.translatesAutoresizingMaskIntoConstraints = false
        fileContent.addSubview(tableHeaderLeadingFill)
        NSLayoutConstraint.activate([folderScroll.leadingAnchor.constraint(equalTo: fileContent.leadingAnchor, constant: 12).interfaceScaled,
            folderScroll.trailingAnchor.constraint(equalTo: fileContent.trailingAnchor), folderScroll.topAnchor.constraint(equalTo: fileContent.topAnchor),
            folderScroll.bottomAnchor.constraint(equalTo: fileContent.bottomAnchor),
            tableHeaderLeadingFill.leadingAnchor.constraint(equalTo: fileContent.leadingAnchor),
            tableHeaderLeadingFill.trailingAnchor.constraint(equalTo: folderScroll.leadingAnchor),
            tableHeaderLeadingFill.topAnchor.constraint(equalTo: folderScroll.topAnchor),
            tableHeaderLeadingFill.heightAnchor.constraint(equalToConstant: 28).interfaceScaled])
        table.marquee = TableMarqueeSelection(table: table, scroll: folderScroll, parent: fileContent)
        table.marquee?.onBegin = { [weak self] in guard let self else { return }; workspace?.activate(self, focus: false); folderSummary.cancel() }
        pin(iconBrowser, inside: fileContent)
        iconBrowser.isHidden = true
        pin(columnBrowser, inside: fileContent)
        columnBrowser.isHidden = true
        pin(volumeBrowser, inside: fileContent)
        pin(smbHost, inside: fileContent); smbHost.isHidden = true
        pin(sftpHost, inside: fileContent); sftpHost.isHidden = true
        pin(googleDriveHost, inside: fileContent); googleDriveHost.isHidden = true
        pin(webDAVHost, inside: fileContent); webDAVHost.isHidden = true
        pin(dropboxHost, inside: fileContent); dropboxHost.isHidden = true
        pin(kDriveAPIHost, inside: fileContent); kDriveAPIHost.isHidden = true
        pin(pCloudAPIHost, inside: fileContent); pCloudAPIHost.isHidden = true
        pin(koofrAPIHost, inside: fileContent); koofrAPIHost.isHidden = true
        pin(oneDriveHost, inside: fileContent)
        oneDriveHost.isHidden = true
        pin(seafileHost, inside: fileContent)
        seafileHost.isHidden = true
        pin(s3BucketHost, inside: fileContent)
        s3BucketHost.isHidden = true
        pin(archiveHost, inside: fileContent); archiveHost.isHidden = true
        overlayTitle.alignment = .center
        overlayDetail.alignment = .center
        overlayDetail.maximumNumberOfLines = 4
        overlayDetail.lineBreakMode = .byWordWrapping
        overlayActions.orientation = .horizontal
        overlayActions.spacing = 8
        overlayActions.addArrangedSubview(BrowserKeyboardButton(title: "Retry", action: { [weak self] in self?.refresh(nil) }))
        let folderAction = BrowserKeyboardButton(title: "Choose Folder…", action: { [weak self] in
            guard let self else { return }
            if accessDiagnostic?.kind == .onlineOnly { openOnlineFolderInFinder() }
            else { chooseFolder(nil) }
        })
        overlayFolderAction = folderAction
        overlayActions.addArrangedSubview(folderAction)
        let privacy = BrowserKeyboardButton(title: "Privacy Settings…", action: { [weak self] in self?.openDeniedFolderSettings() })
        overlayPrivacyAction = privacy; overlayActions.addArrangedSubview(privacy)
        let drives = BrowserKeyboardButton(title: "Drives…", action: { [weak self] in self?.showDriveControls(nil) })
        overlayDriveAction = drives; overlayActions.addArrangedSubview(drives); drives.isHidden = true
        overlayActions.isHidden = true
        let message = stack([overlayTitle, overlayDetail, overlayActions], orientation: .vertical, spacing: 10)
        message.alignment = .centerX
        overlay.addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            message.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, constant: -40)
        ])
        pin(overlay, inside: fileContent)
        overlay.isHidden = true
    }

    private func installStandaloneSidebar(_ sidebar: NavigationGlassSurface, beside files: NavigationGlassSurface) {
        let split = NativeSidebarSplitView()
        standaloneSidebarSplit = split
        split.motion = settings.motion
        split.canCollapse = { [weak self] in self?.canToggleSidebar == true }
        split.onToggleRequested = { [weak self] in self?.toggleSidebar(nil) }
        split.onCollapsedChanged = { [weak self, weak split, weak sidebar] in
            guard let self, let window = self.viewIfLoaded?.window else { return }
            if split?.isSidebarCollapsed == true, let sidebar,
               let responder = window.firstResponder as? NSView, responder.isDescendant(of: sidebar) {
                self.focusBrowserContent()
            }
            window.recalculateKeyViewLoop()
        }
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: split.bounds.height))
        files.frame = NSRect(x: host.frame.maxX + split.dividerThickness, y: 0,
            width: split.bounds.width - host.frame.maxX - split.dividerThickness, height: split.bounds.height)
        for child in [host, files] {
            child.translatesAutoresizingMaskIntoConstraints = true
            child.autoresizingMask = []
            split.addArrangedSubview(child)
        }
        split.installSidebarContent(sidebar)
        split.adjustSubviews()
        let body = NSView(frame: split.bounds)
        pin(split, inside: body)
        paneContentView = body
    }

    func adoptWorkspaceFileSurface() {
        guard let split = standaloneSidebarSplit, let files = contentSurface else { return }
        split.finishAnimation()
        split.installSidebarContent(nil)
        split.removeArrangedSubview(files)
        files.removeFromSuperview()
        split.removeFromSuperview()
        standaloneSidebarSplit = nil
        pin(files, inside: paneContentView)
    }

    func setupTable() {
        table.cornerView = tableCornerView
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for definition in BrowserColumn.allCases {
            let id = definition.rawValue
            let column = NSTableColumn(identifier: .init(id))
            column.title = definition.title
            column.width = definition.width
            column.minWidth = id == "name" ? 180 : 75
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            column.resizingMask = .userResizingMask
            column.isHidden = id != "name" && (settings.viewMode == .list || !isColumnVisible(definition))
            table.addTableColumn(column)
        }
        let parent = NSTableColumn(identifier: .init("searchParent"))
        parent.title = "Containing Folder"; parent.width = 260; parent.minWidth = 140
        parent.resizingMask = .userResizingMask; parent.isHidden = true
        table.addTableColumn(parent)
        let reason = NSTableColumn(identifier: .init("searchReason"))
        reason.title = "Matched By"; reason.width = 240; reason.minWidth = 120
        reason.resizingMask = .userResizingMask; reason.isHidden = true; table.addTableColumn(reason)
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .controlBackgroundColor
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        InterfaceMetrics.setRowHeight(table, base: 25)
        table.intercellSpacing = NSSize(width: 12, height: 2)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelection(_:))
        table.setAccessibilityLabel("Files in the current folder")
        table.contextMenuProvider = { [weak self] in
            guard let self else { return nil }; return BrowserMenus.fileContextMenu(target: self)
        }
        let header = FileTableHeaderView(frame: table.headerView?.frame ?? NSRect(x: 0, y: 0, width: 1000, height: 28))
        header.columnMenu = BrowserMenus.columnMenu(target: self)
        table.headerView = header
    }

    func connectPreferences() {
        savedServerLocations.$snapshot.dropFirst().sink { [weak self] _ in
            // Published values arrive before assignment; render on the next turn.
            Task { @MainActor [weak self] in self?.refreshConnectedLocations(force: true) }
        }.store(in: &subscriptions)
        savedServerLocations.$connectionProgress.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshConnectedLocations(force: true) }
        }.store(in: &subscriptions)
        savedServerLocations.restoreIfNeeded()
        settings.$showsSidebarEject.combineLatest(settings.$hiddenEjectVolumes, settings.$hiddenEjectSessions)
            .dropFirst().sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.outline.reloadData() }
            }.store(in: &subscriptions)
        operationCoordinator.drives.$volumes.combineLatest(operationCoordinator.drives.$isPreparing, operationCoordinator.drives.$pending,
                                                         operationCoordinator.drives.$protectionRevision)
            .dropFirst().sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.outline.reloadData() }
            }.store(in: &subscriptions)
        settings.$addressPresentation.combineLatest(settings.$addressSuggestionLimit, settings.$showsHiddenFiles, settings.$symbolTolerantNames)
            .dropFirst().sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.addressCompletion.changed() }
            }.store(in: &subscriptions)
        settings.$reviewsRecoveryAtStartup.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.validateNavigationButtons() }
        }.store(in: &subscriptions)
        settings.$trashIndicator.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshTrashIndicator() }
        }.store(in: &subscriptions)
        operationCoordinator.trashIndicator.$status.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.renderTrashIndicator() }
        }.store(in: &subscriptions)
        operationCoordinator.trashIndicator.contentsChanges.sink { [weak self] in
            Task { @MainActor [weak self] in self?.ownedTrash.homeContentsDidChange() }
        }.store(in: &subscriptions)
        Publishers.Merge(settings.$keyboardProfile.map { _ in () }, settings.$customBehavior.map { _ in () })
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.table.behavior = self.settings.behavior
                    self.iconBrowser.collectionView.behavior = self.settings.behavior
                    self.volumeBrowser.behavior = self.settings.behavior
                    for owner in self.smbTabs.values { owner.rows.table.behavior = self.settings.behavior }
                    for owner in self.sftpTabs.values { owner.rows.table.behavior = self.settings.behavior }
                    self.currentArchive?.render()
                }
            }.store(in: &subscriptions)
        settings.$showsHiddenFiles.removeDuplicates().dropFirst().sink { [weak self] _ in
            // @Published emits before assignment; refresh on the next main-actor turn.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.saveViewState()
                self.rebuildSidebar()
                if self.metadataSearch.isShowingResults {
                    self.metadataSearch.submit()
                } else {
                    self.loadLocation()
                }
            }
        }.store(in: &subscriptions)
    }

    func saveViewState() {
        if isArchiveLocation { captureArchiveViewState(); recordBrowserSession(); return }
        // A pending restoration still owns the visit's saved state. An empty or
        // partial table must not erase it when navigation happens again quickly.
        guard !restoringScroll else { return }
        if metadataSearch.isShowingResults {
            metadataSearch.resultViewState = NavigationState(selection: selectedURLs, scrollOffset: currentScrollOffset)
            return
        }
        tabs[activeIndex].state = NavigationState(selection: selectedURLs, scrollOffset: showsComputerVolumes ? 0 : currentScrollOffset)
        recordBrowserSession()
    }

    var currentScrollOffset: Double {
        activeFileScrollOffset
    }

    var selectedURLs: Set<URL> {
        if isRemoteLocation || isArchiveLocation { return [] }
        if showsComputerVolumes { return Set(volumeBrowser.selectedURLs) }
        if usesFileIcons { return iconBrowser.selectedURLs }
        if usesMillerColumns { return columnBrowser.selectedURLs }
        return Set(orderedSelectedURLs)
    }

    private var cloudSearchReveal: (visit: UUID, tab: UUID, items: [FileEntry])?

    func navigate(to next: BrowserLocation, followingLinkedPane: Bool = false, fromCloudChooser: Bool = false, continuingCloudVisit: Bool = false,
                  cloudFolderObservation: CloudFolderObservation? = nil, iCloudTextFolder: BrowserICloudTextFolder? = nil,
                  cloudFolderNickname: String? = nil, revealingCloudSearchItems items: [FileEntry] = []) {
        guard !isBrowserSuspended else { return }
        let oldPath = location.directoryURL?.path, newPath = next.directoryURL?.path
        let ascending: Bool
        if let oldPath, let newPath { ascending = newPath == "/" || oldPath.hasPrefix(newPath + "/") }
        else { ascending = next == .computer }
        let direction = next == location ? 0 : ascending ? -1 : 1
        if !followingLinkedPane, let url = next.directoryURL { operationCoordinator.drives.acknowledgeNavigation(to: url) }
        saveViewState()
        tabs[activeIndex].navigate(to: next)
        if !fromCloudChooser { tabs[activeIndex].syncedDriveState = nil }
        if !continuingCloudVisit || cloudFolderNickname != nil {
            tabs[activeIndex].nameCurrentChosenCloudFolder(fromCloudChooser ? cloudFolderNickname : nil)
        }
        if !continuingCloudVisit || !fromCloudChooser {
            savedSyncedCloudVisits.removeValue(forKey: activeID)
            clearCloudFolderVisit()
        }
        if fromCloudChooser, let folder = next.directoryURL {
            installCloudFolderVisit(.init(tab: activeID, url: folder, observation: cloudFolderObservation?.url == folder ? cloudFolderObservation : nil,
                iCloudTextFolder: iCloudTextFolder?.folder.url == folder ? iCloudTextFolder : nil))
        }
        let reveal = fromCloudChooser && cloudFolderObservation?.url == next.directoryURL
            && (1...CloudFolderObservation.maximumSearchRevealItems).contains(items.count) && items.allSatisfy { item in
                (item.hasListedFileIdentity || item.hasListedDirectoryIdentity)
                    && item.url.deletingLastPathComponent().path == next.directoryURL?.path
            }
        if reveal { tabs[activeIndex].state = NavigationState() }
        recordsNextExplicitVisit = next.directoryURL != nil && !followingLinkedPane
        loadLocation(directoryDirection: direction)
        if reveal { cloudSearchReveal = (sessionID, activeID, items) }
    }

    func loadLocation(preservingVisibleRows: Bool = false, recheckingPreview: Bool = false,
                      animatingTab: Bool = false, directoryDirection: Int = 0,
                      createdFolderRename: UUID? = nil, initialFeedbackDeadline: ContinuousClock.Instant? = nil) {
        cloudSearchReveal = nil
        cancelCloudFolderNavigation()
        iCloudReviewObservation?.task.cancel()
        for tab in googleDriveTabs.values { tab.leaveVisit() }
        for tab in webDAVTabs.values { tab.leaveVisit() }
        for tab in dropboxTabs.values { tab.leaveVisit() }
        for tab in oneDriveTabs.values { tab.leaveVisit() }
        for tab in seafileTabs.values { tab.leaveVisit() }
        for tab in s3BucketTabs.values { tab.leaveVisit() }
        for tab in kDriveAPITabs.values { tab.leaveVisit() }
        for tab in pCloudAPITabs.values { tab.leaveVisit() }
        for tab in koofrAPITabs.values { tab.leaveVisit() }
        if let cloudAvailabilityFolder,
           cloudAvailabilityFolder.tab != activeID || location.directoryURL != cloudAvailabilityFolder.url {
            clearCloudFolderVisit()
        }
        if !preservingVisibleRows { nameSelection.cancel() }
        let previousInstallation = isInstallingLocation
        isInstallingLocation = true
        defer {
            isInstallingLocation = previousInstallation
            updateCloudListingMaterial()
            updateConnectionStatusIndicator()
            gitControls.update()
            restoreICloudFolderReview()
        }
        // Replacing an active file view can make AppKit advance its responder
        // into a neighbouring pane. Preserve only existing content focus here;
        // background refreshes and address/search editing must never steal it.
        let hadContentFocus: Bool
        if let window = viewIfLoaded?.window, let responder = window.firstResponder as? NSView,
           let content = contentSurface?.contentView {
            hadContentFocus = window.isKeyWindow && isActiveCommandPane
                && (responder.isDescendant(of: content) || responder === incompleteListingAction)
        } else { hadContentFocus = false }
        defer {
            if hadContentFocus, !isBrowserSuspended, isActiveCommandPane, view.window?.isKeyWindow == true {
                focusBrowserContent()
            }
        }
        let animate = animatingTab ? settings.motion.allows(.tabContent) : directoryDirection != 0 && settings.motion.allows(.folders)
        let replacingFileView = volumeBrowser.isHidden && location == .computer
        prepareCanvasTransition(enabled: animate, directoryDirection: directoryDirection)
        folderSummary.cancel()
        let recordsExplicitVisit = recordsNextExplicitVisit
        recordsNextExplicitVisit = false
        addressCompletion.cancel()
        inlineRename.prepareForLocationChange(preservingCreatedFolder: createdFolderRename, preservingVisibleRows: preservingVisibleRows)
        selectionGroupDraft.contextChanged()
        guard !isBrowserSuspended else { return }
        folderFilter.contextWillChange()
        let keepsFolderRows = preservingVisibleRows && location.directoryURL != nil && !isOfflineCurrentFolder
        workspace?.locationWillChange(in: self, recheckingPreview: recheckingPreview && keepsFolderRows)
        metadataSearch.locationWillChange(preservingIdleScope: preservingVisibleRows)
        quickLook.endSession()
        openAndShare.selectionDidChange()
        dragDrop.selectionDidChange()
        cancelDirectoryObservation()
        summaryBrowsingAccess = nil
        listingTask?.cancel()
        orderingTask?.cancel()
        orderingTask = nil
        sessionID = UUID()
        if !keepsFolderRows {
            locationVisitID = UUID()
            iCloudFolderActivity = nil
            pendingICloudPublicationReveal = nil
        }
        for archive in archiveTabs.values where !archive.isPresented { archive.hideActivityFeedback() }
        onlineFolderFinderVisit = nil
        inlineRename.createdFolderListingStarted(createdFolderRename)
        orderRevision += 1
        let token = sessionID
        ApplicationDiagnostics.shared.event(.browse, .reading, trace: token)
        isBackgroundRefreshing = keepsFolderRows
        rawEntries = []
        if !isBackgroundRefreshing { displayedEntries = []; rowsByURL = [:]; displayedOnlineOnlyCount = 0 }
        loadError = nil
        accessDiagnostic = nil
        overlayActions.isHidden = true
        if !tabs[activeIndex].folderViewResolved { tabs[activeIndex].sort.foldersFirst = settings.foldersFirst }
        issueCount = 0
        isLoading = true
        restoringScroll = true
        firstRowsMilliseconds = nil
        enumerationMilliseconds = nil
        completeDisplayMilliseconds = nil
        loadStarted = Date()
        beginFolderLoadingFeedback(at: initialFeedbackDeadline)
        canvasTransition?.bind(to: token)
        lastOrderRequest = .distantPast
        updatingSelection = true
        if !isBackgroundRefreshing {
            if isArchiveLocation {
                // A hidden previous large folder must not remain a second
                // selection model or retain its native grid/row snapshot.
                table.reloadData()
                iconBrowser.update(OrderedRows(entries: [], rowsByURL: [:]), selected: [], cut: [], showsExtensions: settings.showsFileExtensions)
                columnBrowser.clear()
            } else { renderFilePresentation(selection: []) }
        }
        updatingSelection = false
        refreshCurrentConnectionBookmark()
        updateNavigation()
        recordBrowserSession()
        refreshStatus()
        updateFilePresentationVisibility()
        if case .smb(let value) = location {
            isLoading = false; folderLoadingFeedbackTask?.cancel(); folderLoadingFeedbackTask = nil
            loadSMBLocation(value); return
        }
        if case .sftp(let value) = location {
            isLoading = false; folderLoadingFeedbackTask?.cancel(); folderLoadingFeedbackTask = nil
            loadSFTPLocation(value); return
        }
        if case .googleDrive(let value) = location { loadGoogleDriveLocation(value); return }
        if case .webDAV(let value) = location { loadWebDAVLocation(value); return }
        if case .dropbox(let value) = location { loadDropboxLocation(value); return }
        if case .oneDrive(let value) = location { loadOneDriveLocation(value); return }
        if case .seafile(let value) = location { loadSeafileLocation(value); return }
        if case .s3Bucket(let value) = location { loadS3BucketLocation(value); return }
        if case .kDriveAPI(let value) = location { loadKDriveAPILocation(value); return }
        if case .pCloudAPI(let value) = location { loadPCloudAPILocation(value); return }
        if case .koofrAPI(let value) = location { loadKoofrAPILocation(value); return }
        if case .archive(let value) = location { loadArchiveLocation(value); return }
        if let url = location.directoryURL, let offline = operationCoordinator.drives.offlineVolume(containing: url) {
            ApplicationDiagnostics.shared.event(.browse, .blocked, trace: token)
            isLoading = false
            loadError = "\(offline.name) is unmounted or disconnected. Mount it in Drives or choose another location."
            refreshStatus()
            return
        }
        if location == .computer {
            renderVolumes()
            if replacingFileView, let canvasTransition {
                volumeBrowser.layoutSubtreeIfNeeded()
                // The new heading owns its own area. An outgoing file row
                // can dissolve inside the drive grid while the heading settles.
                canvasTransition.restrictForeground(to: volumeBrowser.collectionView)
            }
            updateCanvasTransition()
            listingTask = Task { [weak self] in await self?.refreshVolumes() }
            restoreWorkspaceSyncedDriveIfNeeded()
        } else if let url = location.directoryURL {
            let chosenFolder = cloudAvailabilityFolder?.observation
            listingTask = Task { [weak self, fileSystem, hidden = settings.showsHiddenFiles] in
                do {
                    await self?.resolveSavedFolderView(for: url.standardizedFileURL.path, session: token)
                    guard !Task.isCancelled else { return }
                    let lease = await self?.folderAccess.acquireAccess(to: url)
                    guard !Task.isCancelled else { return }
                    await self?.startDirectoryObservation(for: url, retaining: lease, token: token)
                    guard !Task.isCancelled else { return }
                    let listing = chosenFolder.map { fileSystem.entries(in: $0, showHidden: hidden, retaining: lease) }
                        ?? fileSystem.entries(in: url, showHidden: hidden, retaining: lease)
                    for try await event in listing {
                        guard let self, self.sessionID == token, !Task.isCancelled else { return }
                        switch event {
                        case .batch(let batch):
                            self.rawEntries.append(contentsOf: batch)
                            if !self.isBackgroundRefreshing && ((self.displayedEntries.isEmpty && self.orderingTask == nil) || Date().timeIntervalSince(self.lastOrderRequest) > 0.2) {
                                self.requestOrdering()
                            }
                        case .finished(let issues):
                            ApplicationDiagnostics.shared.event(.browse, issues.isEmpty ? .completed : .partial, trace: token,
                                count: UInt64(self.rawEntries.count))
                            self.summaryBrowsingAccess = FileAccessLifetimes(leases: lease.map { [$0] } ?? [])
                            self.pinsController.recordNavigation(to: url, successful: true)
                            if recordsExplicitVisit { self.settings.directoryVisits.record(url) }
                            self.isLoading = false
                            self.issueCount = issues.count
                            self.enumerationMilliseconds = Date().timeIntervalSince(self.loadStarted) * 1000
                            self.requestOrdering()
                            if recordsExplicitVisit {
                                self.workspace?.folderNavigation.folderDidLoad(in: self, at: url)
                            }
                        }
                        self.refreshStatus()
                    }
                } catch {
                    guard let self, self.sessionID == token, !Task.isCancelled else { return }
                    if chosenFolder != nil {
                        self.cancelDirectoryObservation()
                        self.rawEntries.removeAll()
                        self.displayedEntries.removeAll()
                        self.rowsByURL.removeAll()
                        self.displayedOnlineOnlyCount = 0
                        self.renderFilePresentation(selection: [])
                    }
                    ApplicationDiagnostics.shared.event(.browse, self.rawEntries.isEmpty ? .failed : .partial, trace: token,
                        count: UInt64(self.rawEntries.count), error: DiagnosticErrors.project(error))
                    self.isLoading = false
                    self.loadError = self.message(for: error)
                    self.summaryBrowsingAccess = nil
                    self.pinsController.recordNavigation(to: url, successful: false)
                    self.accessDiagnostic = FolderAccessDiagnostic.describe(error)
                    self.requestOrdering()
                    self.refreshStatus()
                }
            }
        }
    }

    func requestOrdering() {
        guard !isArchiveLocation else { return }
        inlineRename.orderingWillChange()
        orderingTask?.cancel()
        orderRevision += 1
        let revision = orderRevision
        let token = sessionID
        let source = rawEntries
        let sort = tabs[activeIndex].sort
        let filter = metadataSearch.isShowingResults ? "" : tabs[activeIndex].filter
        let availability = fileAvailabilityFilter
        lastOrderRequest = Date()
        orderingTask = Task { [weak self, ordering] in
            do {
                let result = try await ordering.order(source, sort: sort, filter: filter, availability: availability)
                guard let self, self.sessionID == token, self.orderRevision == revision, !Task.isCancelled else { return }
                let state = self.metadataSearch.isShowingResults ? self.metadataSearch.resultViewState : self.tabs[self.activeIndex].state
                let scroll = self.restoringScroll ? state.scrollOffset : self.currentScrollOffset
                self.updatingSelection = true
                // Native operation outcomes may omit a directory URL's trailing
                // slash. Match the local location, then render its actual listed
                // URL; do not lose folder selections when a Copy refreshes rows.
                let selection: Set<URL>
                let listedRename = self.inlineRename.consumeListedRename(in: result)
                let revealedICloudItem = listedRename == nil ? self.consumeICloudPublicationReveal(in: result, selection: state.selection) : nil
                let revealedCloudItems = self.consumeCloudSearchReveal(in: result, userSelection: state.selection)
                if let listedRename {
                    selection = Set(listedRename.destination.map { [$0] } ?? [])
                    self.tabs[self.activeIndex].state.selection = selection
                } else if let revealed = revealedICloudItem {
                    selection = [revealed]
                    self.tabs[self.activeIndex].state.selection = selection
                } else if let revealedCloudItems {
                    selection = Set(revealedCloudItems)
                    self.tabs[self.activeIndex].state.selection = selection
                } else {
                    let unresolved = state.selection.filter { result.rowsByURL[$0] == nil }
                    if unresolved.isEmpty { selection = state.selection }
                    else {
                        let paths = Set(unresolved.map(\.path))
                        selection = state.selection.subtracting(unresolved).union(result.entries.lazy.filter { paths.contains($0.url.path) }.map(\.url))
                    }
                }
                let renameOrigins = self.inlineRename.reflowOrigins(for: selection, matching: listedRename?.source)
                self.displayedEntries = result.entries
                self.rowsByURL = result.rowsByURL
                let availabilityChanged = (self.displayedOnlineOnlyCount > 0) != (result.onlineOnlyCount > 0)
                self.displayedOnlineOnlyCount = result.onlineOnlyCount
                self.renderFilePresentation(selection: selection, scrollOffset: scroll)
                if let revealed = revealedICloudItem ?? revealedCloudItems?.first { self.revealFile(revealed) }
                if let renameOrigins { self.inlineRename.animateReflow(from: renameOrigins) }
                self.updatingSelection = false
                // A tall first batch may still omit selected items. Keep the
                // visit pending until both selection and scroll can be restored.
                let selectionLoaded = selection.count == state.selection.count
                if !self.isLoading || (selectionLoaded && self.activeFileView.bounds.height > scroll + self.activeFileScrollView.contentView.bounds.height) {
                    self.restoringScroll = false
                }
                if self.firstRowsMilliseconds == nil && !result.entries.isEmpty {
                    self.firstRowsMilliseconds = Date().timeIntervalSince(self.loadStarted) * 1000
                }
                if !self.isLoading { self.completeDisplayMilliseconds = Date().timeIntervalSince(self.loadStarted) * 1000 }
                self.orderingTask = nil
                if !self.isLoading { self.isBackgroundRefreshing = false }
                self.workspace?.displayedRowsDidChange(in: self)
                self.recordBrowserSession()
                if availabilityChanged { self.folderFilter.synchronize() }
                self.refreshStatus()
                self.consumePendingDirectoryRefresh()
                self.inlineRename.consumeCreatedFolderIfReady()
            } catch {
                guard let self, self.orderRevision == revision else { return }
                self.orderingTask = nil
            }
        }
    }

    private func consumeCloudSearchReveal(in listing: OrderedRows, userSelection: Set<URL>) -> [URL]? {
        guard let reveal = cloudSearchReveal else { return nil }
        guard reveal.tab == activeID, reveal.visit == sessionID, !metadataSearch.isShowingResults, userSelection.isEmpty else {
            cloudSearchReveal = nil
            return nil
        }
        var selected: [URL] = []
        for expected in reveal.items {
            guard let index = listing.rowsByURL[expected.url], listing.entries.indices.contains(index) else {
                if !isLoading { cloudSearchReveal = nil }
                return nil
            }
            let item = listing.entries[index]
            guard item.identifiesSameListedItem(as: expected), item.byteCount == expected.byteCount, item.modifiedAt == expected.modifiedAt else {
                cloudSearchReveal = nil
                return nil
            }
            selected.append(item.url)
        }
        cloudSearchReveal = nil
        return selected
    }

    func message(for error: Error) -> String {
        if let error = error as? LocalStorageError { return error.userMessage }
        return "This location is unavailable. Check that it is connected and that you have permission, then refresh."
    }

    func refreshVolumes() async {
        let token = UUID()
        volumeSessionID = token
        let sharedTicket = workspace?.beginVolumeRefresh(from: self)
        guard workspace == nil || sharedTicket != nil else { return }
        defer {
            // Cancellation or local-token supersession can skip both result
            // branches. Only this still-current request may end shared loading.
            if let sharedTicket { workspace?.cancelVolumeRefresh(from: self, ticket: sharedTicket) }
        }
        do {
            #if DEBUG
            let result: [VolumeInfo]
            if let readVolumesForVerification { result = try await readVolumesForVerification() }
            else { result = try await fileSystem.volumes() }
            #else
            let result = try await fileSystem.volumes()
            #endif
            guard volumeSessionID == token, !Task.isCancelled, !isBrowserSuspended else { return }
            if let sharedTicket {
                workspace?.completeVolumeRefresh(.success(result), from: self, ticket: sharedTicket)
                return
            }
            guard workspace == nil else { return }
            volumes = result
            updateSidebarVolumes()
            if showsComputerVolumes {
                isLoading = false
                loadError = nil
                renderVolumes()
                refreshStatus()
            }
        } catch {
            guard volumeSessionID == token, !Task.isCancelled, !isBrowserSuspended else { return }
            if let sharedTicket {
                workspace?.completeVolumeRefresh(.failure(message(for: error)), from: self, ticket: sharedTicket)
                return
            }
            guard workspace == nil else { return }
            if showsComputerVolumes {
                isLoading = false
                loadError = message(for: error)
                renderVolumes()
                refreshStatus()
            }
        }
    }

    func syncSortIndicators() {
        guard !isArchiveLocation else { return }
        let sort = tabs[activeIndex].sort
        updatingSortIndicators = true
        table.sortDescriptors = [NSSortDescriptor(key: sort.field.rawValue, ascending: sort.ascending)]
        table.headerView?.needsDisplay = true
        updatingSortIndicators = false
    }

    /// Late volume names can refresh breadcrumbs without discarding an address
    /// draft, editor focus, tab identity or search/filter state.
    func updateBreadcrumbs() {
        if updateArchiveBreadcrumbs() || updateSMBBreadcrumbs() || updateSFTPBreadcrumbs()
            || updateGoogleDriveBreadcrumbs() || updateWebDAVBreadcrumbs() || updateDropboxBreadcrumbs()
            || updateOneDriveBreadcrumbs() || updateSeafileBreadcrumbs() || updateS3BucketBreadcrumbs()
            || updateKDriveBreadcrumbs() || updatePCloudBreadcrumbs() || updateKoofrBreadcrumbs()
            || updateSyncedDriveBreadcrumbs() { return }
        // Supplying lexical items avoids NSPathControl's automatic filesystem
        // icon/title resolution on the main actor, including for remote mounts.
        breadcrumbLocations = []
        let items: [NSPathControlItem]
        if let url = location.directoryURL {
            let volume = volumes.filter {
                url.path == $0.url.path || url.path.hasPrefix($0.url.path == "/" ? "/" : $0.url.path + "/")
            }.max { $0.url.path.count < $1.url.path.count }
            var current = volume?.url ?? URL(fileURLWithPath: "/", isDirectory: true)
            let components = [volume?.name ?? "/"] + Array(url.pathComponents.dropFirst(current.pathComponents.count))
            items = components.enumerated().map { index, component in
                if index > 0 { current.appendPathComponent(component, isDirectory: true) }
                let item = NSPathControlItem()
                item.title = component
                breadcrumbLocations.append(.directory(current))
                // One root icon gives the address a stable anchor; repeated folder
                // symbols make narrow paths much harder to scan.
                if index == 0 {
                    item.image = breadcrumbSymbol(volume?.kind == .network ? "network" : "externaldrive", "Volume")
                }
                return item
            }
        } else {
            let item = NSPathControlItem()
            item.title = "This Mac"
            item.image = breadcrumbSymbol("desktopcomputer", "This Mac")
            items = [item]
            breadcrumbLocations = [.computer]
        }
        pathControl.setBreadcrumbs(items: items, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = (location.directoryURL?.path ?? "This Mac")
            + "\nClick a folder or … for omitted parents. Use Edit folder path, double-click the current folder, click unused space, or press ⌘L to type a path."
    }

    func updateNavigation() {
        addressEditingContext = nil
        tabStrip.update(tabs: tabs, activeID: activeID)
        pathField.isHidden = true
        pathControl.isHidden = false
        updateBreadcrumbs()
        pathField.stringValue = location.directoryURL?.path ?? "This Mac"
        if isSMBLocation { pathField.stringValue = "SMB · " + location.displayName }
        if isSFTPLocation { pathField.stringValue = "SFTP · " + location.displayName }
        if isGoogleDriveLocation { pathField.stringValue = "Google Drive · " + location.displayName }
        if isWebDAVLocation { pathField.stringValue = location.displayName }
        if isDropboxLocation { pathField.stringValue = "Dropbox · " + location.displayName }
        if isOneDriveLocation { pathField.stringValue = "OneDrive · " + location.displayName }
        if isSeafileLocation { pathField.stringValue = "Seafile · " + location.displayName }
        if isS3BucketLocation { pathField.stringValue = "S3 · " + location.displayName }
        if isKDriveAPILocation { pathField.stringValue = "kDrive · " + location.displayName }
        if isPCloudAPILocation { pathField.stringValue = "pCloud · " + location.displayName }
        if case .koofrAPI(let folder) = location {
            pathField.stringValue = folder.folderNames.isEmpty ? folder.name : "Koofr API · " + folder.name
        }
        if isArchiveLocation { pathField.stringValue = location.displayName }
        (pathField.superview as? AddressSurfaceView)?.setEditing(false)
        if !isRemoteLocation {
            filterField.isEnabled = !showsComputerVolumes && !metadataSearch.isShowingResults
            filterField.stringValue = tabs[activeIndex].filter
        }
        folderFilter.synchronize()
        syncSortIndicators()
        if isActiveCommandPane { view.window?.title = "\(tabs[activeIndex].displayName) — Traverse" }
        syncSidebarSelection()
        validateNavigationButtons()
    }

    func updateFileViewControl() {
        viewModeControl.isEnabled = !isRemoteLocation && !isArchiveLocation
        viewModeControl.selectedSegment = BrowserViewMode.allCases.firstIndex(of: effectiveViewMode) ?? 0
    }

    func validateNavigationButtons() {
        updateFileViewControl()
        updateCloudAvailabilityShortcut()
        tabStrip.refreshManagementAvailability()
        recoveryAttentionButton.isHidden = !hasRecoveryAttention
        recoveryAttentionButton.title = recoveryAttentionCount > 0 ? "Review (\(recoveryAttentionCount))" : "Review History"
        recoveryAttentionButton.isEnabled = !isBrowserSuspended && view.window?.attachedSheet == nil
        recoveryAttentionButton.toolTip = "Open interrupted file operations and see the actions available."
        recoveryAttentionButton.setAccessibilityLabel(recoveryAttentionCount > 0
            ? "Review \(recoveryAttentionCount) unfinished operations" : "Review interrupted operation history")
        let needsAttention = operationCoordinator.transfers.reviewResult != nil
        let resultTitle = needsAttention ? "Needs attention" : "Results"
        if operationResultsButton.title != resultTitle {
            operationResultsButton.title = resultTitle
            operationResultsButton.image = symbol(needsAttention ? "exclamationmark.circle.fill" : "list.clipboard", resultTitle)
        }
        operationResultsButton.contentTintColor = needsAttention ? InterfaceStatusTone.warning.nativeColor : nil
        operationResultsButton.toolTip = needsAttention
            ? "Open the transfer queue to review the paused job. Resume starts only waiting transfers."
            : "Inspect the last operation's individual results"
        operationResultsButton.setAccessibilityLabel(needsAttention ? "Transfers need attention. Open transfer queue" : "Last operation results")
        operationResultsButton.isHidden = !needsAttention && lastOperationResult == nil
        operationResultsButton.isEnabled = canInspectLastOperationResult
        for (button, action) in navigationButtons {
            button.isEnabled = commandEnabled(action)
        }
        updateGitButton()
        view.window?.toolbar?.validateVisibleItems()
    }

    private var lastLayoutWidth: CGFloat = -1
    private var applyingResizeLayout = false

    override func viewDidLayout() {
        super.viewDidLayout()
        addressCompletion.layout()
        let width = view.bounds.width
        guard abs(width - lastLayoutWidth) > 0.5, !applyingResizeLayout else { return }
        applyingResizeLayout = true
        lastLayoutWidth = width
        defer { applyingResizeLayout = false }
        folderFilter.updateLayout(paneWidth: width)
        addressLayout?.updateCommandVisibility()
    }

    private func openOnlineFolderInFinder() {
        guard !isMetadataAccessQualification, !isBrowserSuspended, isActiveCommandPane,
              accessDiagnostic?.kind == .onlineOnly, let url = location.directoryURL,
              onlineFolderFinderVisit != sessionID else { return }
        let visit = sessionID
        onlineFolderFinderVisit = visit
        #if DEBUG
        if isVerificationSession {
            if finderOpenFolderForVerification?(url) != true { onlineFolderFinderFailed(visit: visit) }
            return
        }
        #endif
        // Explicitly target Finder even if macOS routes ordinary folder Open
        // to Traverse. Opening the folder there can load the provider listing.
        NSWorkspace.shared.open([url], withApplicationAt: FolderDefaultIdentityPolicy.systemFinderURL,
                                configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, error in
            guard app == nil || error != nil else { return }
            Task { @MainActor [weak self] in self?.onlineFolderFinderFailed(visit: visit) }
        }
    }

    private func recoverIncompleteListing() {
        guard !incompleteListingAction.isHidden, isActiveCommandPane, !isBrowserSuspended else { return }
        if accessDiagnostic?.kind == .onlineOnly { openOnlineFolderInFinder() }
        else { refresh(nil) }
    }

    private func onlineFolderFinderFailed(visit: UUID) {
        guard onlineFolderFinderVisit == visit, sessionID == visit else { return }
        onlineFolderFinderVisit = nil
        guard accessDiagnostic?.kind == .onlineOnly else { return }
        let message = "Finder couldn’t open this folder. Check your provider connection, then try again."
        if incompleteListingAction.isHidden { overlayDetail.stringValue = message }
        else { status.stringValue = message; status.toolTip = message }
    }

    private func retryOnlineFolderAfterFinder(in window: NSWindow) -> Bool {
        guard onlineFolderFinderVisit == sessionID else { return false }
        onlineFolderFinderVisit = nil
        guard window.isKeyWindow, window.attachedSheet == nil, isActiveCommandPane, !isBrowserSuspended,
              !hasExclusiveBrowserOperation, accessDiagnostic?.kind == .onlineOnly, !metadataSearch.isShowingResults,
              pathField.currentEditor() == nil, folderFilter.displayedField.currentEditor() == nil,
              !folderFilter.hasUnsubmittedDraft else { return false }
        refresh(nil)
        return true
    }

    struct StatusContextAction {
        let title: String
        let description: String
        let perform: () -> Void
    }

    struct StatusContextProgress: Equatable {
        let completed: Int
        let total: Int
    }

    private func makeStatusFooter(containing controls: NSStackView) -> NSView {
        let footer = NSView()
        statusContext.translatesAutoresizingMaskIntoConstraints = false
        statusContext.isHidden = true
        statusContext.lineBreakMode = .byTruncatingTail
        statusContext.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        statusContext.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusContext.setAccessibilityIdentifier("browser-status-context")
        statusContextMetrics.isHidden = true
        statusContextMetrics.lineBreakMode = .byTruncatingTail
        statusContextMetrics.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        statusContextMetrics.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        statusContextMetrics.setAccessibilityIdentifier("browser-status-context-metrics")
        statusContextMetrics.setAccessibilityHidden(true)
        gitIndexStatus.isHidden = true
        gitIndexStatus.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        gitIndexStatus.setAccessibilityIdentifier("browser-git-index-count")
        let details = stack([statusContext, statusContextMetrics, statusStorage, gitFooterButton, gitIndexStatus,
                             statusContextProgress, statusContextButton, NSView()],
            orientation: .horizontal)
        let context = BrowserStatusContextRows(primary: details, metrics: statusContextMetrics,
            primaryHeight: Self.statusContextRowHeight, metricsHeight: Self.statusMetricsRowHeight)
        statusContextRows = context
        context.onWidthChange = { [weak self] in
            guard let self, refitStatusMetrics() else { return }
            updateStatusContextGeometry(animate: false)
        }
        context.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(context)
        footer.addSubview(controls)
        NSLayoutConstraint.activate([
            context.topAnchor.constraint(equalTo: footer.topAnchor),
            context.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            context.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            statusContextProgress.widthAnchor.constraint(equalToConstant: 80).interfaceScaled,
            controls.topAnchor.constraint(equalTo: context.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: footer.bottomAnchor)
        ])
        statusContextHeight = context.heightAnchor.constraint(equalToConstant: 0)
        statusContextHeight?.isActive = true
        return footer
    }

    func statusFooterHeight(showsOperation: Bool) -> CGFloat {
        InterfaceMetrics.points(showsOperation ? 40 : 28) + desiredStatusContextHeight
    }

    var desiredStatusContextHeight: CGFloat {
        guard showsStatusContext else { return 0 }
        let extra = statusContextRows?.showsSecondRow == true ? Self.statusMetricsRowHeight : 0
        return InterfaceMetrics.points(Self.statusContextRowHeight + extra)
    }

    var displayedStatusContextHeight: CGFloat { statusContextHeight?.constant ?? desiredStatusContextHeight }

    func updateStatusFooter(showsOperation: Bool, contextHeight: CGFloat? = nil) {
        let height = contextHeight ?? desiredStatusContextHeight
        statusContextHeight?.constant = height
        operationFooterHeight?.constant = InterfaceMetrics.points(showsOperation ? 40 : 28) + height
        statusContext.alphaValue = min(1, max(0, height / InterfaceMetrics.points(Self.statusContextRowHeight)))
        statusContextMetrics.alphaValue = if statusContextRows?.showsSecondRow == true {
            min(1, max(0, (height - InterfaceMetrics.points(Self.statusContextRowHeight)) / InterfaceMetrics.points(Self.statusMetricsRowHeight)))
        } else { statusContext.alphaValue }
        statusContextButton.alphaValue = statusContext.alphaValue
        statusStorage.alphaValue = statusContext.alphaValue
        statusContextProgress.alphaValue = statusContext.alphaValue
        gitFooterButton.alphaValue = statusContext.alphaValue
        gitIndexStatus.alphaValue = statusContext.alphaValue
        if height == 0, !showsStatusContext, !statusContext.isHidden {
            statusContext.isHidden = true
            statusContext.stringValue = ""
        }
    }

    func showStatusContext(_ message: String, action: StatusContextAction? = nil, progress: StatusContextProgress? = nil,
                           storage: BrowserStorageUsage? = nil, metrics: String? = nil, isTransfer: Bool = false) {
        let wasActiveTransfer = ownStatusContext.isActiveTransfer
        ownStatusContext = StatusContextState(message: message, action: action, progress: progress, storage: storage, metrics: metrics, isTransfer: isTransfer)
        if let workspace {
            if workspace.activeBrowser === self {
                if !ownStatusContext.isActiveTransfer, let sibling = workspace.activeTransferSibling(for: self) {
                    applyMirroredSiblingTransfer(sibling)
                    return
                }
                mirroredTransferSource = nil
                renderStatusContext(ownStatusContext)
                return
            }
            mirroredTransferSource = nil
            renderStatusContext(ownStatusContext)
            if wasActiveTransfer && !ownStatusContext.isActiveTransfer {
                let summary = status.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty, workspace.activeBrowser.isMirroringTransfer(from: self) {
                    workspace.activeBrowser.status.stringValue = summary
                }
            }
            workspace.syncSiblingTransferStatus(from: self)
            return
        }
        mirroredTransferSource = nil
        renderStatusContext(ownStatusContext)
    }

    func applyMirroredSiblingTransfer(_ sibling: BrowserViewController?) {
        guard let sibling, sibling !== self, !ownStatusContext.isActiveTransfer, sibling.ownStatusContext.isActiveTransfer else {
            guard mirroredTransferSource != nil else { return }
            mirroredTransferSource = nil
            renderStatusContext(ownStatusContext)
            return
        }
        mirroredTransferSource = sibling
        let state = sibling.ownStatusContext
        let caption = sibling.status.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let combinedMessage: String = if !caption.isEmpty, !state.message.contains(caption) {
            caption + " · " + state.message
        } else {
            state.message
        }
        renderStatusContext(StatusContextState(
            message: combinedMessage,
            action: state.action,
            progress: state.progress,
            storage: nil,
            metrics: state.metrics
        ))
    }

    func isMirroringTransfer(from sibling: BrowserViewController) -> Bool {
        mirroredTransferSource === sibling
    }

    private func renderStatusContext(_ state: StatusContextState) {
        let message = state.message
        let action = state.action
        let progress = state.progress
        let storage = state.storage
        let metrics = state.metrics
        let isRequested = !message.isEmpty
        let showsAction = isRequested && action != nil
        let metricsText = isRequested ? metrics ?? "" : ""
        if statusContextMetrics.stringValue != metricsText {
            statusContextMetrics.stringValue = metricsText
            statusContextMetrics.toolTip = metricsText.isEmpty ? nil : metricsText
            statusContextMetrics.isHidden = metricsText.isEmpty
            statusContextMetrics.setAccessibilityHidden(metricsText.isEmpty)
        }
        statusStorage.show(isRequested ? storage : nil)
        if isRequested, let progress, progress.total > 0, (0...progress.total).contains(progress.completed) {
            statusContextProgress.maxValue = Double(progress.total)
            statusContextProgress.doubleValue = Double(progress.completed)
            statusContextProgress.isHidden = false
            statusContextProgress.setAccessibilityHidden(false)
        } else {
            statusContextProgress.isHidden = true
            statusContextProgress.setAccessibilityHidden(true)
        }
        let restoresFocus = !showsAction && viewIfLoaded?.window?.firstResponder === statusContextButton
        statusContextButton.isHidden = !showsAction
        statusContextButton.setAccessibilityHidden(!showsAction)
        statusContextButton.title = action?.title ?? ""
        statusContextButton.toolTip = action?.description
        statusContextButton.setAccessibilityLabel(action?.description)
        statusContextButton.actionHandler = showsAction ? action?.perform : nil
        if restoresFocus, isActiveCommandPane, viewIfLoaded?.window?.isKeyWindow == true,
           viewIfLoaded?.window?.attachedSheet == nil { focusBrowserContent() }
        if isRequested, !showsStatusContext || statusContext.stringValue != message {
            statusContext.stringValue = message
        }
        if isRequested { statusContext.toolTip = metricsText.isEmpty ? message : message + " · " + metricsText }
        let visibilityChanged = showsStatusContext != isRequested
        if visibilityChanged {
            showsStatusContext = isRequested
            statusContext.setAccessibilityHidden(!isRequested)
            if isRequested { statusContext.isHidden = false }
            else { statusContext.toolTip = nil }
        }
        let placementChanged = refitStatusMetrics()
        if visibilityChanged || placementChanged { updateStatusContextGeometry(animate: true) }
    }

    private func refitStatusMetrics() -> Bool {
        statusContextRows?.refit(caption: statusContext, progress: statusContextProgress) == true
    }

    private func updateStatusContextGeometry(animate: Bool) {
        if let workspace, workspace.activeBrowser === self {
            workspace.layoutSharedStatusFooter(animateContext: animate)
        } else {
            updateStatusFooter(showsOperation: !footerOperationButton.isHidden)
        }
    }

    func currentStatusAction(title: String, description: String,
                             perform: @escaping @MainActor (BrowserViewController) -> Void) -> StatusContextAction {
        let tab = activeID, visit = sessionID, parent = viewIfLoaded?.window
        return .init(title: title, description: description) { [weak self, weak parent] in
            guard let self, let parent,
                  isActiveCommandPane || (title == "Stop" && workspace?.activeBrowser.isMirroringTransfer(from: self) == true),
                  !isBrowserSuspended, activeID == tab, sessionID == visit,
                  viewIfLoaded?.window === parent, parent.isKeyWindow, parent.attachedSheet == nil else { return }
            perform(self)
        }
    }

    private var showsCloudStatusContext: Bool {
        guard let folder = location.directoryURL else { return false }
        let chosen = cloudAvailabilityFolder?.tab == activeID && cloudAvailabilityFolder?.url == folder
        return chosen || KnownCloudLocation.contains(folder) || accessDiagnostic?.kind == .onlineOnly
    }

    var connectingCloudNotice: String?

    func beginCloudConnectionFeedback(_ providerTitle: String) {
        let message = "Connecting to \(providerTitle)…"
        connectingCloudNotice = message
        status.stringValue = message
        loadingIndicator.show(true)
        showStatusContext(message)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.connectingCloudNotice == message else { return }
            self.clearCloudConnectionFeedback()
        }
    }

    func clearCloudConnectionFeedback() {
        guard connectingCloudNotice != nil else { return }
        connectingCloudNotice = nil
        loadingIndicator.show(false)
        updateLocalStatusContext()
        refreshStatus()
    }

    func updateLocalStatusContext() {
        guard !isRemoteLocation else {
            connectingCloudNotice = nil
            return
        }
        if metadataSearch.renderChosenCloudStatusContextIfNeeded() { return }
        #if DEBUG
        if isVerificationSession, let renderLocalStatusContextForVerification {
            renderLocalStatusContextForVerification()
            return
        }
        #endif
        if isArchiveLocation {
            if let currentArchive { currentArchive.updateFooter(in: self) }
            else { showStatusContext("") }
            return
        }
        if showsComputerVolumes {
            if let connectingCloudNotice {
                showStatusContext(connectingCloudNotice)
            } else if case .restoring(let reference) = tabs[activeIndex].syncedDriveState {
                let saved = savedDriveStatus(reference)
                showStatusContext(saved.message, action: saved.action)
            } else if let volume = volumeBrowser.singleSelectedVolume {
                let mount = switch volume.isReadOnly {
                case true?: "Mounted read-only"
                case false?: "Mounted read/write"
                case nil: "Mount access unavailable"
                }
                showStatusContext("\(volume.name) · \(mount)")
            } else { showStatusContext("") }
            return
        }
        var details: [String] = []
        let availabilityAction = cloudAvailabilityFooterAction
        let showsCloudFolder = showsCloudStatusContext || availabilityAction != nil
        let cloudActivity = currentICloudFolderActivity
        let syncedDriveName = currentSyncedDrive?.connection.name
        let iCloudName = syncedDriveName ?? "iCloud Drive"
        if let cloudActivity { details.append(iCloudName + " · " + cloudActivity.phase.message) }
        else if chosenICloudTextFolder != nil { details.append(iCloudName) }
        else if let syncedDriveName { details.append(syncedDriveName + " · Synced folder") }
        else if showsCloudFolder { details.append("Cloud folder") }
        if let availability = workspace?.preview.selectedFileAvailabilityCaption(in: self) {
            details.append(availability)
        } else if showsCloudFolder {
            if selectedItemCount == 1, let url = orderedSelectedURLs.first, let row = rowsByURL[url],
               displayedEntries.indices.contains(row), displayedEntries[row].isDataless {
                details.append("Selected item online only")
            } else if displayedOnlineOnlyCount > 0 && !metadataSearch.isShowingResults {
                details.append("\(displayedOnlineOnlyCount.formatted()) online only")
            }
        }
        if !gitFooterButton.isHidden, let repository = gitControls.repository {
            details.append("Git · " + repository.root.lastPathComponent)
        } else if let pending = gitControls.refreshingRepositoryName {
            details.append("Git · \(pending) · Checking checkout…")
        }
        let action = cloudActivity.flatMap { iCloudFooterAction(for: $0) }
            ?? (cloudActivity?.phase.isSettled != false ? availabilityAction : nil)
        showStatusContext(details.joined(separator: " · "), action: action,
                          progress: cloudActivity?.phase.progress)
    }

    func refreshStatus() {
        let incomplete = location.directoryURL != nil && loadError != nil && !rawEntries.isEmpty
        incompleteListingAction.isHidden = !incomplete || displayedEntries.isEmpty || metadataSearch.isShowingResults
        if !incompleteListingAction.isHidden {
            let opensFinder = accessDiagnostic?.kind == .onlineOnly
            incompleteListingAction.isEnabled = !opensFinder || !isMetadataAccessQualification
            incompleteListingAction.title = opensFinder ? "Open in Finder" : "Retry Listing"
            incompleteListingAction.toolTip = opensFinder ? "Open this folder in Finder to load the rest of its listing."
                : "Try reading this folder again."
        }
        if isArchiveLocation { renderCurrentArchiveStatus(); return }
        if isSMBLocation { renderCurrentSMBStatus(); return }
        if isSFTPLocation { renderCurrentSFTPStatus(); return }
        if isGoogleDriveLocation { connectingCloudNotice = nil; renderGoogleDriveStatus(); return }
        if isWebDAVLocation { connectingCloudNotice = nil; renderWebDAVStatus(); return }
        if isDropboxLocation { connectingCloudNotice = nil; renderDropboxStatus(); return }
        if isOneDriveLocation { connectingCloudNotice = nil; renderOneDriveStatus(); return }
        if isSeafileLocation { connectingCloudNotice = nil; renderSeafileStatus(); return }
        if isS3BucketLocation { connectingCloudNotice = nil; renderS3BucketStatus(); return }
        if isKDriveAPILocation { connectingCloudNotice = nil; renderKDriveStatus(); return }
        if isPCloudAPILocation { connectingCloudNotice = nil; renderPCloudStatus(); return }
        if isKoofrAPILocation { connectingCloudNotice = nil; renderKoofrStatus(); return }
        updateCanvasTransition()
        quickLook.selectionDidChange()
        openAndShare.selectionDidChange()
        dragDrop.selectionDidChange()
        let feedbackReady = location.directoryURL == nil || folderLoadingFeedbackReady
        loadingIndicator.show((isLoading && loadError == nil && feedbackReady) || connectingCloudNotice != nil)
        if metadataSearch.renderStatusIfNeeded() { validateNavigationButtons(); return }
        if !isLoading && orderingTask == nil {
            folderLoadingFeedbackTask?.cancel(); folderLoadingFeedbackTask = nil
        }
        status.toolTip = nil
        if showsComputerVolumes {
            let selection = volumeBrowser.selectedCount == 0 ? "" : " · \(volumeBrowser.selectedCount) selected"
            status.stringValue = connectingCloudNotice ?? loadError ?? (isLoading ? "Loading locations…" : "\(volumes.count) mounted volume\(volumes.count == 1 ? "" : "s")" + selection)
            overlay.isHidden = loadError == nil && (!volumes.isEmpty || isLoading)
            overlayTitle.stringValue = loadError == nil ? "No mounted volumes" : "Unable to load locations"
            overlayDetail.stringValue = loadError ?? "Refresh to check connected drives."
            validateNavigationButtons()
            return
        }
        let selectedCount = selectedItemCount
        let suffix = selectedCount == 0 ? "" : " · \(selectedCount) selected"
        if let loadError {
            status.stringValue = incomplete ? "Incomplete listing · \(browserItemCount(rawEntries.count)) loaded" + suffix : loadError
            if incomplete { status.toolTip = loadError }
        } else if isLoading {
            let count = isBackgroundRefreshing && !feedbackReady ? displayedEntries.count : rawEntries.count
            if feedbackReady { status.stringValue = "Loading… \(browserItemCount(count))" + suffix }
            else { status.stringValue = count > 0 ? browserItemCount(count) + suffix : "" }
        } else {
            let hasFilter = !tabs[activeIndex].filter.isEmpty || fileAvailabilityFilter != .all
            let count = hasFilter ? "\(displayedEntries.count) of \(browserItemCount(rawEntries.count))" : browserItemCount(displayedEntries.count)
            let online: String
            switch fileAvailabilityFilter {
            case .onlineOnly: online = " · Online only"
            case .hideOnlineFiles: online = " · Online-only files hidden"
            case .all:
                online = displayedOnlineOnlyCount == 0 || showsCloudStatusContext ? "" : " · \(displayedOnlineOnlyCount) online only"
            }
            let linkedNotice = workspace?.folderNavigation.notice(in: self).map { " · " + $0 } ?? ""
            status.stringValue = count + online + suffix + (issueCount > 0 ? " · Some item details unavailable" : "") + linkedNotice
        }
        overlay.isHidden = !displayedEntries.isEmpty
        overlayActions.isHidden = overlay.isHidden || loadError == nil
        if displayedEntries.isEmpty {
            if let loadError {
                let onlineOnly = accessDiagnostic?.kind == .onlineOnly
                overlayTitle.stringValue = incomplete ? "Incomplete listing" : onlineOnly ? "This folder is online only" : "Unable to load this folder"
                overlayDetail.stringValue = onlineOnly
                    ? "Open this folder in Finder to load its listing. Traverse checks it again when you return."
                    : accessDiagnostic?.message ?? loadError
                overlayFolderAction?.title = onlineOnly ? "Open in Finder" : "Choose Folder…"
                overlayDriveAction?.isHidden = !isOfflineCurrentFolder
                let settings = accessDiagnostic?.settingsAction(requiresFolderSelection: TraverseAccessPolicy.requiresFolderSelection)
                overlayPrivacyAction?.isHidden = settings == nil
                if let settings { overlayPrivacyAction?.title = settings.title }
            } else if isLoading || orderingTask != nil {
                overlay.isHidden = !feedbackReady
                overlayTitle.stringValue = "Loading folder…"
                overlayDetail.stringValue = "You can continue navigating while items load."
            } else if showsOnlyOnlineItems {
                overlayTitle.stringValue = "No matching online-only items"
                overlayDetail.stringValue = "Change the name filter or turn off Online-Only Items in the filter menu."
            } else if fileAvailabilityFilter == .hideOnlineFiles {
                overlayTitle.stringValue = "No matching items"
                overlayDetail.stringValue = "Change the name filter or turn off Hide Online-Only Files in the filter menu."
            } else if !tabs[activeIndex].filter.isEmpty {
                overlayTitle.stringValue = "No matching filenames"
                overlayDetail.stringValue = "Try a different filter, or clear it to see all items."
            } else {
                overlayTitle.stringValue = "This folder is empty"
                overlayDetail.stringValue = settings.showsHiddenFiles ? "No items were found in this folder." : "Hidden items are not shown."
            }
        }
        if !overlayActions.isHidden, isActiveCommandPane, view.window?.firstResponder === activeFileView {
            focusBrowserContent()
        }
        validateNavigationButtons()
    }

    var showsOnlyOnlineItems: Bool { fileAvailabilityFilter == .onlineOnly }

    var fileAvailabilityFilter: BrowserTab.AvailabilityFilter {
        guard location.directoryURL != nil, !metadataSearch.isShowingResults else { return .all }
        return tabs[activeIndex].availabilityFilter
    }

    func renderVolumes() {
        updatingSelection = true
        volumeBrowser.update(volumes: volumes)
        volumeBrowser.setSelection(tabs[activeIndex].state.selection)
        updatingSelection = false
        restoringScroll = false
    }
}

private func browserItemCount(_ count: Int) -> String { "\(count) item\(count == 1 ? "" : "s")" }

/// Keeps the provider/account, quota and actions on the primary line. Dense
/// selection metrics get their own line when the current footer cannot fit them.
@MainActor private final class BrowserStatusContextRows: NSView {
    private let primary: NSStackView
    private let metrics: NSTextField
    private let secondRow = NSView()
    private var metricConstraints: [NSLayoutConstraint] = []
    private var resizeQueued = false
    private var lastLayoutWidth: CGFloat = 0
    private(set) var showsSecondRow = false
    var onWidthChange: (() -> Void)?

    init(primary: NSStackView, metrics: NSTextField, primaryHeight: CGFloat, metricsHeight: CGFloat) {
        self.primary = primary
        self.metrics = metrics
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        let firstRow = NSView()
        for row in [firstRow, secondRow] {
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
        }
        firstRow.addSubview(primary)
        NSLayoutConstraint.activate([
            firstRow.topAnchor.constraint(equalTo: topAnchor),
            firstRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            firstRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            firstRow.heightAnchor.constraint(equalToConstant: primaryHeight).interfaceScaled,
            secondRow.topAnchor.constraint(equalTo: firstRow.bottomAnchor),
            secondRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            secondRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            secondRow.heightAnchor.constraint(equalToConstant: metricsHeight).interfaceScaled,
            primary.leadingAnchor.constraint(equalTo: firstRow.leadingAnchor, constant: 14),
            primary.trailingAnchor.constraint(equalTo: firstRow.trailingAnchor, constant: -14),
            primary.centerYAnchor.constraint(equalTo: firstRow.centerYAnchor),
        ])
        secondRow.isHidden = true
        metricConstraints = [
            metrics.leadingAnchor.constraint(equalTo: secondRow.leadingAnchor, constant: 14),
            metrics.trailingAnchor.constraint(lessThanOrEqualTo: secondRow.trailingAnchor, constant: -14),
            metrics.centerYAnchor.constraint(equalTo: secondRow.centerYAnchor),
        ]
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        guard bounds.width != lastLayoutWidth else { return }
        lastLayoutWidth = bounds.width
        guard !resizeQueued else { return }
        resizeQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            resizeQueued = false
            onWidthChange?()
        }
    }

    func refit(caption: NSTextField, progress: NSProgressIndicator) -> Bool {
        let width = bounds.width - 28
        guard width > 0, !metrics.isHidden || showsSecondRow else { return false }
        let controls = primary.arrangedSubviews.filter { $0 !== metrics && !$0.isHidden }
        let controlsWidth = controls.reduce(CGFloat.zero) { widthSoFar, view in
            let intrinsic = max(0, view.intrinsicContentSize.width)
            if view === caption { return widthSoFar + min(intrinsic, width * 0.55) }
            if view === progress { return widthSoFar + InterfaceMetrics.points(80) }
            if view is BrowserStorageUsageView { return widthSoFar + view.fittingSize.width }
            return widthSoFar + intrinsic
        }
        let textWidth = metrics.cell?.cellSize.width ?? metrics.intrinsicContentSize.width
        let usedWidth = controlsWidth + textWidth + CGFloat(controls.count) * primary.spacing
        let resizeMargin = showsSecondRow ? InterfaceMetrics.points(12) : 0
        let needsSecondRow = !metrics.isHidden && usedWidth + resizeMargin > width
        guard needsSecondRow != showsSecondRow else { return false }
        showsSecondRow = needsSecondRow
        secondRow.isHidden = !needsSecondRow
        if needsSecondRow {
            primary.removeArrangedSubview(metrics)
            metrics.removeFromSuperview()
            metrics.translatesAutoresizingMaskIntoConstraints = false
            secondRow.addSubview(metrics)
            NSLayoutConstraint.activate(metricConstraints)
        } else {
            NSLayoutConstraint.deactivate(metricConstraints)
            metrics.removeFromSuperview()
            primary.insertArrangedSubview(metrics, at: 1)
        }
        return true
    }
}
