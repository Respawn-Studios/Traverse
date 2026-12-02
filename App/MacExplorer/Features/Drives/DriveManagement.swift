import AppKit
import Combine
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage
import SwiftUI

enum DriveManagementFeature { static let ordinaryEnabled = true }

/// One actual snapshot reader and one latest refresh. Closing suppresses
/// publication while retaining the worker until its real native return.
@MainActor final class ApplicationDriveManagement: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = ApplicationDriveManagement(reader: VolumeLifecycle.shared)
    @Published private(set) var page = DriveWorkspacePage.overview
    @Published private(set) var snapshot: DriveTopologySnapshot?
    @Published private(set) var selectedRootID: UInt64?
    @Published private(set) var selectedNodeID: UInt64?
    @Published private(set) var isReading = false
    @Published private(set) var showsReadingFeedback = false
    @Published private(set) var notice = ""
    @Published private(set) var diskUtilityNotice = ""
    @Published private(set) var isPreparingPrivateCopyStorage = false
    @Published private(set) var isRenamingVolume = false
    @Published private var topologyIsCurrent = false
    @Published private var pendingFormatReviewID: UUID?
    @Published var formatReview: DriveFormattingReview?
    @Published private(set) var recentAnalyses: RecentAnalysisInventory = .loading
    @Published private(set) var showsRecentFeedback = false
    @Published var showsVolumeCreation = false
    @Published var showsVolumeFormat = false
    private let reader: any DriveTopologyReading
    let health: ApplicationDriveDetails
    let benchmark: ApplicationDriveBenchmark
    let volumeCreation = ApplicationAPFSVolumeCreation()
    let volumeFormat = ApplicationAPFSVolumeFormat()
    private let volumeLabel = APFSVolumeLabel()
    private let detailsHandler: @MainActor (ManagedVolume, BrowserSettings) -> Void
    private let utilityHandoff: @MainActor () -> Bool
    private var controller: NSWindowController?
    private var generation = UUID(), pending = false
    private var work: Task<Void, Never>?
    private var privateCopyStorageWork: Task<Void, Never>?
    private var volumeLabelWork: Task<Void, Never>?
    private var readingFeedback: Task<Void, Never>?
    private var utilityVisit: (refreshCount: Int, leftWindow: Bool)?
    private var recentGeneration = UUID(), recentPending = false
    private var recentWork: Task<Void, Never>?
    private var recentFeedback: Task<Void, Never>?
    private var subscriptions: [AnyCancellable] = []
    private var drives: ApplicationVolumeCoordinator?
    private var protectedLocations: [URL] = []
    private var benchmarkHandler: ((ManagedVolume?) -> Void)?
    private weak var sourceBrowser: BrowserViewController?
    private weak var settings: BrowserSettings?
    private var requestedVolume: ManagedVolume?
    private var drainingEmbeddedBenchmark = false
    private(set) var refreshCount = 0
    private(set) var selectionCount = 0
    var window: NSWindow? { controller?.window }
    func copyHealthReading() {
        guard let window, health.window === window else { return }
        health.copyHealthReading(from: sourceBrowser)
    }
    var selectedRoot: DriveTopologyNode? { selectedRootID.flatMap { snapshot?.node($0) } }
    var selectedNode: DriveTopologyNode? { selectedNodeID.flatMap { snapshot?.node($0) } }
    var deviceRoots: [DriveTopologyNode] {
        (snapshot?.roots ?? []).sorted { left, right in
            func priority(_ node: DriveTopologyNode) -> Int {
                node.volume.deviceKind == .internalDisk ? 0 : node.volume.deviceKind == .externalDisk ? 1 : 2
            }
            return priority(left) == priority(right)
                ? left.name.localizedStandardCompare(right.name) == .orderedAscending : priority(left) < priority(right)
        }
    }
    init(reader: any DriveTopologyReading,
         health: ApplicationDriveDetails = .shared, benchmark: ApplicationDriveBenchmark = .shared,
         utilityHandoff: @escaping @MainActor () -> Bool = { DriveDiskUtilityHandoff.open() },
         details: @escaping @MainActor (ManagedVolume, BrowserSettings) -> Void = {
             ApplicationDriveDetails.shared.show($0, settings: $1)
         }) {
        self.reader = reader; self.health = health; self.benchmark = benchmark
        self.utilityHandoff = utilityHandoff; detailsHandler = details; super.init()
    }

    func show(settings: BrowserSettings, drives: ApplicationVolumeCoordinator? = nil,
              protectedLocations: [URL] = [], offscreen: Bool = false,
              benchmark: ((ManagedVolume?) -> Void)? = nil, browser: BrowserViewController? = nil,
              initialPage: DriveWorkspacePage? = nil) {
        drives?.loadNativeDriveJobIfNeeded()
        self.drives = drives; self.protectedLocations = protectedLocations
        self.settings = settings
        benchmarkHandler = benchmark
        if let browser { sourceBrowser = browser }
        if let initialPage { page = initialPage }
        if controller == nil {
            let host = InterfaceHostingController(rootView: DriveWorkspaceView(model: self, settings: settings))
            let window = ToolWindowChrome.makeWindow(title: "Drives", size: .init(width: 1040, height: 760),
                minimumSize: DriveWorkspaceView.minimumContentSize, content: host)
            _ = ToolWindowChrome.install(in: window, settings: settings)
            if offscreen { window.setFrameOrigin(NSPoint(x: -12000, y: -12000)) }
            else { ToolWindowChrome.position(window, relativeTo: NSApp.mainWindow) }
            window.delegate = self; controller = NSWindowController(window: window)
            window.makeKeyAndOrderFront(nil)
        } else { window?.makeKeyAndOrderFront(nil) }
        subscriptions.removeAll()
        subscriptions.append(NotificationCenter.default.publisher(for: .recentAnalysesDidChange)
            .sink { [weak self] _ in
                guard let self else { return }
                // The catalog may have been removed by Settings while Drives
                // is on another page. No former row should reappear on return.
                recentAnalyses = self.settings?.analysisKeepsResults == false ? .disabled : .loading
                refreshRecentAnalyses()
            })
        subscriptions.append(settings.$analysisKeepsResults.dropFirst()
            .sink { [weak self] keeping in self?.refreshRecentAnalyses(keepingResults: keeping) })
        subscriptions.append(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification, object: NSApp)
            .sink { [weak self] _ in self?.utilityVisit?.leftWindow = true })
        subscriptions.append(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification, object: NSApp)
            .sink { [weak self] _ in self?.refreshAfterUtilityReturn() })
        if let drives {
            // Share the app's broadcast publisher, never consume its single
            // AsyncStream a second time and steal discovery events.
            subscriptions.append(drives.$volumes.dropFirst().removeDuplicates().sink { [weak self] _ in self?.refresh() })
            subscriptions.append(drives.$protectionRevision.sink { [weak self] _ in self?.objectWillChange.send() })
            subscriptions.append(Publishers.CombineLatest4(drives.$pending, drives.$isPreparing,
                drives.$isFormatting, drives.$isEditingProtection)
                .map { pending, preparing, formatting, editingProtection in
                    pending != nil || preparing || formatting || editingProtection
                }.removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.objectWillChange.send() })
            subscriptions.append(drives.$isRenamingVolume.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() })
        }
        refresh(); prepareSelectedPage()
    }
    func refresh() {
        refresh(recheckingFormat: nil)
    }
    private func refresh(recheckingFormat reviewID: UUID?) {
        pendingFormatReviewID = reviewID
        generation = UUID(); pending = true; notice = ""; diskUtilityNotice = ""; refreshCount += 1; startNext()
    }
    func refreshDevices() {
        refresh()
        if let window, health.window === window { health.refresh() }
    }
    private func startNext() {
        guard work == nil, pending, controller != nil else { return }
        pending = false
        if !isReading { isReading = true }
        if readingFeedback == nil, !showsReadingFeedback {
            readingFeedback = InterfaceFeedback.schedule(at: .now + InterfaceFeedback.briefDelay) { [weak self] in
                guard let self, self.work != nil, self.window != nil else { return }
                self.showsReadingFeedback = true
            }
        }
        let ticket = generation
        work = Task { [self] in
            defer {
                work = nil
                if pending, controller != nil { startNext() }
                else {
                    clearReadingFeedback()
                    isReading = false
                    if !Task.isCancelled, generation == ticket { finishFormatHandoff() }
                }
            }
            do {
                let result = try await reader.readTopology()
                guard !Task.isCancelled, generation == ticket, controller != nil else { return }
                snapshot = result
                topologyIsCurrent = true
                let runningHere = window.map { benchmark.isEmbedded(in: $0) && benchmark.hasPendingWork } == true
                if !result.roots.contains(where: { $0.id == selectedRootID }) {
                    // Losing the test device must not silently put another
                    // drive's live health beside the still-draining workload.
                    selectedRootID = runningHere ? nil : deviceRoots.first?.id
                    selectedNodeID = selectedRootID
                }
                let nodeRoot = selectedNodeID.flatMap { result.path(to: $0).first?.id }
                if nodeRoot == nil || nodeRoot != selectedRootID {
                    if runningHere {
                        selectedRootID = nil; selectedNodeID = nil
                        notice = "The selected volume is no longer available. The benchmark keeps its original folder until its work and cleanup finish."
                    } else {
                        if selectedNodeID != nil { notice = "The selected storage changed. Showing the selected device." }
                        selectedNodeID = selectedRootID
                    }
                }
                if requestedVolume == nil || !permitsSelectionChange || !applyRequestedVolume() { prepareSelectedPage() }
            } catch {
                guard !Task.isCancelled, generation == ticket, controller != nil else { return }
                topologyIsCurrent = false
                notice = "The drive observations changed or are unavailable. Refresh to read their current state."
            }
        }
    }
    private func clearReadingFeedback() {
        readingFeedback?.cancel()
        readingFeedback = nil
        if showsReadingFeedback { showsReadingFeedback = false }
    }
    func canSelectRoot(_ id: UInt64) -> Bool {
        snapshot?.roots.contains(where: { $0.id == id }) == true && permitsSelectionChange
    }
    func selectRoot(_ id: UInt64) {
        guard canSelectRoot(id) else { return }
        selectStorage(root: id, node: id)
    }
    func selectVolume(_ volume: ManagedVolume) {
        guard permitsSelectionChange else { return }
        requestedVolume = volume
        _ = applyRequestedVolume()
    }
    private func applyRequestedVolume() -> Bool {
        guard let volume = requestedVolume, let snapshot, let node = snapshot.nodes.first(where: {
            $0.volume.id == volume.id || volume.mediaID != nil && $0.volume.mediaID == volume.mediaID
        }),
              let root = snapshot.path(to: node.id).first else { return false }
        selectStorage(root: root.id, node: node.id)
        return true
    }
    func canSelectNode(_ id: UInt64) -> Bool {
        guard let snapshot, let root = selectedRootID,
              snapshot.path(to: id).first?.id == root else { return false }
        return permitsSelectionChange
    }
    func selectNode(_ id: UInt64) {
        guard let root = selectedRootID, canSelectNode(id) else { return }
        selectStorage(root: root, node: id)
    }
    private func selectStorage(root: UInt64, node: UInt64) {
        requestedVolume = nil
        if selectedRootID != root || selectedNodeID != node { diskUtilityNotice = "" }
        if selectedRootID != root { selectedRootID = root }
        selectedNodeID = node; selectionCount += 1; prepareSelectedPage()
    }
    private var permitsSelectionChange: Bool {
        guard !isRenamingVolume else { notice = "Finish renaming the volume before switching drives."; return false }
        guard !volumeCreation.isWorking else { notice = "Finish the volume check or creation before switching drives."; return false }
        guard !volumeFormat.isWorking else { notice = "Finish the volume check or Format request before switching drives."; return false }
        guard let window, benchmark.isEmbedded(in: window),
              benchmark.hasPendingWork else { return true }
        notice = "Stop the current benchmark before switching drives."
        return false
    }
    var volumeCoordinator: ApplicationVolumeCoordinator? { drives }
    var selectedMediaIDs: Set<UInt64> {
        guard let snapshot, let root = selectedRootID else { return [] }
        return Set(snapshot.nodes.filter { snapshot.path(to: $0.id).contains { $0.id == root } }.map(\.id))
    }
    var selectedMountedVolume: ManagedVolume? {
        guard let snapshot, let selected = selectedNode ?? selectedRoot else { return nil }
        if selected.volume.url != nil { return selected.volume }
        let children = snapshot.nodes.filter { $0.volume.url != nil && snapshot.path(to: $0.id).contains { $0.id == selected.id } }
        return (children.first { $0.volume.url?.path == "/" }
            ?? children.first { $0.volume.url?.path.hasPrefix("/Volumes/") == true }
            ?? children.first)?.volume
    }
    var hasBrowser: Bool { sourceBrowser != nil }
    var operationCoordinator: ApplicationOperationCoordinator? { sourceBrowser?.operationCoordinator }
    func showVolumeCreation() {
        guard canReviewVolumeChanges, let target = volumeCreationTarget else { return }
        volumeCreation.configure(target: target, operations: operationCoordinator, changed: { [weak self] in self?.refresh() })
        showsVolumeCreation = true
    }
    var volumeFormatTarget: ManagedVolume? {
        guard let selected = selectedNode, selected.kind == .volume,
              selected.fields.fileSystem?.lowercased() == "apfs",
              selected.volume.deviceKind == .diskImage,
              selected.volume.isInternal == false, selected.volume.url != nil else { return nil }
        return selected.volume
    }
    func showVolumeFormat() {
        guard NativeAPFSFormatFeature.ordinaryEnabled, canReviewVolumeChanges,
              let target = volumeFormatTarget else { return }
        volumeFormat.configure(target: target, operations: operationCoordinator,
                               changed: { [weak self] in self?.refresh() })
        showsVolumeFormat = true
        if volumeFormat.canReview { volumeFormat.review() }
    }
    var canReviewVolumeChanges: Bool {
        (page == .overview || page == .volumes) && window != nil && !isReading
            && !benchmark.hasPendingWork && !volumeCreation.isWorking && !volumeFormat.isWorking
            && !isPreparingPrivateCopyStorage && !isRenamingVolume && drives?.isBusy != true && !ApplicationFileActivity.gate.isClosed
    }

    var volumeLabelTarget: ManagedVolume? {
        guard TraverseAccessPolicy.current == .localUser, !GeneratedDriveImageReview.requested,
              !GeneratedArchiveDriveReview.requested,
              AppFeatureAvailability.policy.edition == .development || AppFeatureAvailability.hasReleasePreviewProfile,
              let selected = selectedNode, selected.kind == .volume, selected.fields.fileSystem?.lowercased() == "apfs",
              selected.fields.writable == true, selected.volume.deviceKind == .diskImage, selected.volume.isInternal != true,
              selected.volume.url != nil, drives != nil else { return nil }
        return selected.volume
    }

    var canRenameVolume: Bool {
        guard canReviewVolumeChanges, topologyIsCurrent, window?.attachedSheet == nil,
              let target = volumeLabelTarget else { return false }
        return drives?.canRenameMountedImage(target) == true
    }

    func showVolumeRename() {
        guard canRenameVolume, let target = volumeLabelTarget, let window, let drives else { return }
        let visit = selectionCount, snapshot = generation
        isRenamingVolume = true
        volumeLabelWork = Task { [self] in
            defer { isRenamingVolume = false; volumeLabelWork = nil }
            guard let name = await EditorCopyNameChooser.choose(in: window, title: "Rename APFS Volume",
                      detail: "Change the name of the selected mounted disk image volume.", name: target.name,
                      label: "Volume name", action: "Rename"), self.window === window,
                  generation == snapshot, selectionCount == visit, volumeLabelTarget == target else { return }
            diskUtilityNotice = "Checking the selected volume…"
            do {
                let plan = try await volumeLabel.prepare(target, name: name)
                guard !Task.isCancelled, self.window === window, generation == snapshot,
                      selectionCount == visit, volumeLabelTarget == target else { return }
                let result = try await drives.renameMountedImage(plan, using: volumeLabel)
                guard self.window === window, selectionCount == visit else { return }
                switch result {
                case .renamed:
                    refresh()
                    diskUtilityNotice = "Volume renamed to \(plan.name)."
                case .unchanged:
                    diskUtilityNotice = "macOS kept the existing volume name."
                case .refused(let reason):
                    diskUtilityNotice = Self.volumeRenameMessage(reason)
                case .needsReview:
                    diskUtilityNotice = "The volume name could not be confirmed. Refresh Devices and check the volume before trying again."
                }
            } catch {
                guard self.window === window, selectionCount == visit else { return }
                diskUtilityNotice = (error as? APFSVolumeCreationFailure).map(Self.volumeRenameMessage)
                    ?? "The selected volume could not be verified for renaming."
            }
        }
    }

    private static func volumeRenameMessage(_ reason: APFSVolumeCreationFailure) -> String {
        switch reason {
        case .invalidName, .changed: reason.userMessage
        case .nameConflict: "Choose a different volume name. This name is already in use in the container."
        case .busy: "A volume name check is still finishing."
        case .cancelled: "Volume rename cancelled before submission."
        case .denied: "macOS denied the volume name change."
        case .unsupported: "Choose a supported writable APFS disk image volume."
        default: "Traverse couldn’t verify the volume for renaming. Refresh Devices before trying again."
        }
    }

    var privateCopyStorageTarget: ManagedVolume? {
        guard TraverseAccessPolicy.current == .localUser, let selected = selectedNode, selected.kind == .volume,
              selected.fields.fileSystem?.lowercased() == "apfs", selected.fields.writable != false,
              selected.volume.deviceKind == .externalDisk, selected.volume.isInternal == false,
              selected.volume.url != nil, selected.volume.volumeUUID != nil,
              sourceBrowser?.recoverableFileOperations != nil else { return nil }
        return selected.volume
    }

    var canReviewPrivateCopyStorage: Bool {
        canReviewVolumeChanges && topologyIsCurrent && privateCopyStorageTarget != nil && window?.attachedSheet == nil
    }

    func showPrivateCopyStorageSetup() {
        guard canReviewPrivateCopyStorage, let volume = privateCopyStorageTarget, let mount = volume.url,
              let uuid = volume.volumeUUID, let browser = sourceBrowser, let engine = browser.recoverableFileOperations,
              let window else { return }
        let visit = selectionCount, snapshot = generation
        let cloudRoots = browser.chosenCloudRoots
        isPreparingPrivateCopyStorage = true
        diskUtilityNotice = "Checking private copy storage…"
        privateCopyStorageWork = Task { [self] in
            defer { privateCopyStorageWork = nil; isPreparingPrivateCopyStorage = false }
            let result: Result<PrivateCopyStorageStatus, Error>
            do {
                result = .success(try await engine.privateCopyStorageStatus(on: mount, volumeID: uuid, excluding: cloudRoots))
            } catch { result = .failure(error) }
            guard self.window === window, sourceBrowser === browser, !browser.isBrowserSuspended,
                  selectionCount == visit, generation == snapshot, privateCopyStorageTarget == volume,
                  topologyIsCurrent, page == .overview || page == .volumes else {
                if self.window === window, diskUtilityNotice == "Checking private copy storage…" { diskUtilityNotice = "" }
                return
            }
            switch result {
            case .success(.ready):
                diskUtilityNotice = "Private copy storage is ready on \(volume.name)."
            case .success(.registeredUnavailable):
                diskUtilityNotice = "Traverse couldn’t verify the registered private copy folder on \(volume.name). Eligible copies can’t start until that folder is available. Reconnect the original drive and check the recorded locations in Operation Recovery."
            case .success(.notConfigured):
                diskUtilityNotice = ""
                guard window.attachedSheet == nil, !ApplicationFileActivity.gate.isClosed else { return }
                confirmPrivateCopyStorageSetup(volume, mount: mount, uuid: uuid, engine: engine, browser: browser,
                                               window: window, visit: visit, snapshot: snapshot)
            case .failure:
                diskUtilityNotice = "Traverse couldn’t verify private copy storage on \(volume.name). The drive needs a writable volume root owned by your account, with ownership enabled."
            }
        }
    }

    private func confirmPrivateCopyStorageSetup(_ volume: ManagedVolume, mount: URL, uuid: UUID,
                                               engine: RecoverableFileOperations, browser: BrowserViewController,
                                               window: NSWindow, visit: Int, snapshot: UUID) {
        let coordinator = browser.operationCoordinator
        let alert = NSAlert()
        alert.messageText = "Use private copy storage on \(volume.name)?"
        alert.informativeText = "Traverse keeps staging data for eligible file and folder copies in one private folder on this drive. Your account must own the top-level folder and be able to write there. Existing recovery copies keep their recorded locations."
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self, weak window, weak browser] response in
            guard response == .alertFirstButtonReturn, let self, let window, let browser,
                  self.window === window, self.selectionCount == visit, self.privateCopyStorageTarget == volume,
                  self.generation == snapshot, self.sourceBrowser === browser,
                  self.canReviewVolumeChanges, self.topologyIsCurrent, !browser.isBrowserSuspended else { return }
            let job = UUID()
            guard coordinator.begin(owner: job) else {
                self.diskUtilityNotice = "Finish the current file operation before setting up private copy storage."
                return
            }
            self.isPreparingPrivateCopyStorage = true
            self.diskUtilityNotice = "Checking the selected volume…"
            let cloudRoots = browser.chosenCloudRoots
            self.privateCopyStorageWork = Task {
                defer {
                    self.privateCopyStorageWork = nil
                    self.isPreparingPrivateCopyStorage = false
                    coordinator.finish(owner: job)
                }
                do {
                    try await coordinator.prepareOperationState(for: engine)
                    try await engine.configurePrivateCopyStorage(on: mount, volumeID: uuid, excluding: cloudRoots)
                    guard self.window === window, self.selectionCount == visit, self.generation == snapshot else { return }
                    self.diskUtilityNotice = "Private copy storage is ready on \(volume.name)."
                } catch {
                    guard self.window === window, self.selectionCount == visit, self.generation == snapshot else { return }
                    self.diskUtilityNotice = (error as? FileOperationFailure)?.userMessage
                        ?? "Traverse could not set up private copy storage on this volume."
                }
            }
        }
    }

    var canReviewFormat: Bool { canReviewVolumeChanges && topologyIsCurrent && selectedNode != nil }

    func showFormatReview() {
        guard canReviewFormat, let snapshot, let selectedNode, let selectedRoot else { return }
        diskUtilityNotice = ""
        formatReview = .init(node: selectedNode, root: selectedRoot, protection: protectionLabel(for: selectedNode),
                             impact: .init(node: selectedNode, in: snapshot))
    }

    func isCurrentFormatReview(_ review: DriveFormattingReview) -> Bool {
        guard let snapshot else { return false }
        return canReviewFormat && formatReview?.id == review.id && review.node == selectedNode
            && review.root == selectedRoot && review.protection == protectionLabel(for: review.node)
            && review.impact == .init(node: review.node, in: snapshot)
    }

    @discardableResult
    func copyFormatIdentifier(_ review: DriveFormattingReview, to board: NSPasteboard = .general) -> Bool {
        guard isCurrentFormatReview(review), let identifier = review.identifier else { return false }
        return BrowserClipboard.write(identifier, urls: [], to: board)
    }

    func continueFormatReview(_ review: DriveFormattingReview) {
        guard pendingFormatReviewID == nil, isCurrentFormatReview(review) else { return }
        refresh(recheckingFormat: review.id)
    }

    func isCheckingFormatReview(_ review: DriveFormattingReview) -> Bool {
        pendingFormatReviewID == review.id
    }

    func dismissFormatReview(_ review: DriveFormattingReview) {
        guard formatReview?.id == review.id else { return }
        pendingFormatReviewID = nil
        formatReview = nil
    }

    private func finishFormatHandoff() {
        guard let id = pendingFormatReviewID else { return }
        pendingFormatReviewID = nil
        guard let review = formatReview, review.id == id, isCurrentFormatReview(review), openDiskUtility() else { return }
        formatReview = nil
    }

    @discardableResult
    func openDiskUtility() -> Bool {
        guard canReviewVolumeChanges else { return false }
        guard utilityHandoff() else {
            utilityVisit = nil
            diskUtilityNotice = "Disk Utility could not be opened."
            return false
        }
        utilityVisit = (refreshCount, !NSApp.isActive)
        if let selected = selectedNode ?? selectedRoot {
            let device = selected.name == selected.deviceName ? "" : " (\(selected.deviceName))"
            diskUtilityNotice = "Disk Utility opened. Look for “\(selected.name)”\(device) under View → Show All Devices."
        } else {
            diskUtilityNotice = "Disk Utility opened. Use View → Show All Devices to find your storage."
        }
        return true
    }
    /// A container/device selection can choose its sole observed APFS
    /// container. Multiple containers require an explicit volume selection.
    var volumeCreationTarget: ManagedVolume? {
        guard let snapshot, let selected = selectedNode else { return nil }
        if selected.kind == .volume { return selected.fields.fileSystem?.lowercased() == "apfs" ? selected.volume : nil }
        let candidates = snapshot.nodes.filter {
            $0.kind == .volume && $0.fields.fileSystem?.lowercased() == "apfs" && $0.volume.url != nil
                && snapshot.path(to: $0.id).contains(where: { $0.id == selected.id })
        }
        guard Set(candidates.compactMap(\.parentID)).count == 1 else { return nil }
        return candidates.first?.volume
    }
    func selectPage(_ selected: DriveWorkspacePage) { page = selected; prepareSelectedPage() }
    func prepareSelectedPage() {
        guard let window else { return }
        if page == .analysis { refreshRecentAnalyses() }
        else { stopRecentAnalyses() }
        if let selected = selectedMountedVolume ?? selectedNode?.volume {
            if health.target != selected || health.window !== window {
                health.attach(selected, to: window, settings: settings)
            }
        } else { health.detach(from: window) }
        switch page {
        case .health:
            break
        case .benchmark:
            if let sourceBrowser { _ = benchmark.attach(from: sourceBrowser, to: window, target: selectedMountedVolume, health: health) }
        default: break
        }
    }
    func inspectQueue() { sourceBrowser?.showTransferQueue(nil) }
    func refreshRecentAnalyses() {
        refreshRecentAnalyses(keepingResults: settings?.analysisKeepsResults ?? true)
    }
    private func refreshRecentAnalyses(keepingResults: Bool) {
        guard controller != nil else { return }
        // @Published sends before storage changes. Its subscriber supplies the
        // new value; manual/notification refreshes use the stored preference.
        guard keepingResults else {
            stopRecentAnalyses()
            recentAnalyses = .disabled
            return
        }
        guard page == .analysis else { return }
        recentGeneration = UUID(); recentPending = true
        if case .disabled = recentAnalyses { recentAnalyses = .loading }
        startRecentAnalyses()
    }
    private func startRecentAnalyses() {
        guard recentWork == nil, recentPending, controller != nil, page == .analysis else { return }
        recentPending = false
        let ticket = recentGeneration
        if recentFeedback == nil, !showsRecentFeedback {
            recentFeedback = InterfaceFeedback.schedule(at: .now + InterfaceFeedback.briefDelay) { [weak self] in
                guard let self, recentWork != nil else { return }
                showsRecentFeedback = true
            }
        }
        recentWork = Task { [weak self] in
            guard let self else { return }
            defer {
                recentWork = nil
                startRecentAnalyses()
                if recentWork == nil { clearRecentFeedback() }
            }
            let inventory = await ApplicationStorageAnalysis.shared.recentSavedAnalyses(keepingResults: true)
            guard !Task.isCancelled, controller != nil, page == .analysis,
                  recentGeneration == ticket else { return }
            recentAnalyses = inventory
        }
    }
    private func stopRecentAnalyses() {
        recentGeneration = UUID(); recentPending = false; recentWork?.cancel()
        clearRecentFeedback()
    }
    private func clearRecentFeedback() {
        recentFeedback?.cancel(); recentFeedback = nil
        if showsRecentFeedback { showsRecentFeedback = false }
    }
    func openRecentAnalysis(_ id: UUID) {
        guard page == .analysis, settings?.analysisKeepsResults != false, let browser = sourceBrowser,
              case .ready(let records) = recentAnalyses,
              let row = records.first(where: { $0.id == id }) else { return }
        ApplicationStorageAnalysis.shared.showSavedFromDriveWorkspace(from: browser, row: row)
    }
    func analyzeSelectedVolume() {
        guard let browser = sourceBrowser, let root = selectedMountedVolume?.url else { return }
        ApplicationStorageAnalysis.shared.show(from: browser, root: root)
    }
    func openMountedVolume(_ selected: ManagedVolume) {
        guard page == .overview, selectedNode?.volume == selected, let url = selected.url else { return }
        guard !isReading, let drives, drives.volumes.contains(selected), !drives.hasDriveRequest else {
            notice = "The volume’s mount may have changed. Refresh Devices before opening it."
            return
        }
        guard let sourceBrowser, sourceBrowser.workspace?.isClosing != true else {
            notice = "Open Drives from an Explorer window to browse this volume."
            return
        }
        let browser = sourceBrowser.workspace?.activeBrowser ?? sourceBrowser
        guard !browser.isBrowserSuspended, !browser.hasExclusiveBrowserOperation,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else {
            notice = "Finish the current work in the Explorer window before opening this volume."
            return
        }
        if browser.location != .directory(url) { browser.navigate(to: .directory(url)) }
        notice = ""
        window.makeKeyAndOrderFront(nil)
        browser.focusBrowserContent()
    }
    func chooseAnalysisFolder() { if let sourceBrowser { ApplicationStorageAnalysis.shared.chooseFromDriveWorkspace(from: sourceBrowser) } }
    func showDetails(settings: BrowserSettings) {
        if sourceBrowser != nil { selectPage(.health) }
        else if let node = selectedNode { detailsHandler(node.volume, settings) }
    }
    var canBenchmarkSelection: Bool {
        // In the shared workspace this command only opens its existing page.
        // A device root has no mount path; that page uses the observed mounted
        // child and still requires a freshly verified folder before any work.
        if sourceBrowser != nil {
            return DriveBenchmarkFeature.available && selectedMountedVolume != nil
        }
        return benchmarkHandler != nil && selectedNode?.volume.url != nil
            && selectedNode?.volume.fileSystemID != nil && selectedNode?.volume.group != nil
    }
    func benchmarkSelection() {
        if sourceBrowser != nil { selectPage(.benchmark) }
        else if let node = selectedNode, node.volume.url != nil { benchmarkHandler?(node.volume) }
    }
    func protectionLabel(for node: DriveTopologyNode) -> String? {
        guard let snapshot else { return nil }
        if snapshot.containsSystemStorage(node.id) { return "System storage" }
        let members = snapshot.subtree(at: node.id)
        if members.contains(where: { member in
            guard let root = member.volume.url else { return false }
            return protectedLocations.contains { location in
                let base = root.pathComponents, path = location.pathComponents
                return path.starts(with: base)
            }
        }) { return "Contains Traverse data" }
        guard let drives else { return nil }
        guard drives.protectionReady else { return "Protection needs review" }
        let levels = members.map { drives.protectionLevel(for: $0.volume) }
        if levels.contains(.keepMounted) { return "Keep Mounted" }
        if levels.contains(.preventEject) { return "Prevent Eject" }
        return nil
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        guard !volumeFormat.isWorking, !isPreparingPrivateCopyStorage else { return false }
        if benchmark.isEmbedded(in: sender) {
            guard benchmark.windowShouldClose(sender) else { return false }
        }
        return ToolWindowCloseMotion.shouldClose(sender)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let native = notification.object as? NSWindow, native === window,
              formatReview == nil, native.attachedSheet == nil else { return }
        utilityVisit?.leftWindow = true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let native = notification.object as? NSWindow, native === window else { return }
        refreshAfterUtilityReturn()
    }

    private func refreshAfterUtilityReturn() {
        // Ending the review sheet can give Drives key focus before the
        // user has visited Disk Utility.
        guard NSApp.isActive, let window, window.isKeyWindow, window.attachedSheet == nil,
              formatReview == nil, let visit = utilityVisit, visit.leftWindow else { return }
        utilityVisit = nil
        if refreshCount == visit.refreshCount { refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === controller?.window else { return }
        health.detach(from: window)
        showsVolumeCreation = false
        volumeCreation.dismiss()
        showsVolumeFormat = false
        volumeFormat.dismiss()
        volumeLabelWork?.cancel()
        formatReview = nil
        pendingFormatReviewID = nil
        topologyIsCurrent = false
        drainingEmbeddedBenchmark = benchmark.isEmbedded(in: window) && benchmark.hasPendingWork
        benchmark.detach(from: window)
        generation = UUID(); pending = false; subscriptions.removeAll(); drives = nil; protectedLocations = []; sourceBrowser = nil
        utilityVisit = nil
        clearReadingFeedback()
        stopRecentAnalyses(); recentAnalyses = .loading
        settings = nil
        snapshot = nil; selectedRootID = nil; selectedNodeID = nil; requestedVolume = nil; work?.cancel(); benchmarkHandler = nil; controller = nil
    }
    func drain() async {
        while let work { await work.value }
        while let recentWork { await recentWork.value }
        while let privateCopyStorageWork { await privateCopyStorageWork.value }
        while let volumeLabelWork { await volumeLabelWork.value }
        await volumeFormat.drain()
        if drainingEmbeddedBenchmark { await benchmark.drain(); drainingEmbeddedBenchmark = false }
        await volumeCreation.drain()
    }
    func closeAndDrain() async { window?.close(); await drain() }
}

struct DriveOverviewContent: View {
    // Values belong to this rendered page. The shared native page host can
    // fade its outgoing tree without that tree switching to the new device.
    // Commands still go to the live owner and retain its current admission.
    private let model: ApplicationDriveManagement
    private let snapshot: DriveTopologySnapshot?
    private let root: DriveTopologyNode?
    private let selected: DriveTopologyNode?
    private let notice: String
    private let isReading: Bool
    private let protectionLabel: String?
    private let canBenchmark: Bool
    private let volumeSpace: DriveOverviewVolumeSpace?
    @ObservedObject var settings: BrowserSettings
    init(model: ApplicationDriveManagement, settings: BrowserSettings) {
        self.model = model; self.settings = settings
        snapshot = model.snapshot; root = model.selectedRoot; selected = model.selectedNode
        notice = model.notice; isReading = model.isReading
        protectionLabel = model.selectedRoot.flatMap { model.protectionLabel(for: $0) }
        canBenchmark = model.canBenchmarkSelection
        let health = model.health
        if let volume = selected?.volume, volume.url != nil, let inspection = health.inspection,
           inspection.volume == volume, let space = inspection.space {
            volumeSpace = .init(value: space, title: "Space on " + volume.name,
                sharesCapacity: inspection.fields.fileSystem?.lowercased() == "apfs",
                notice: health.observationIsStale
                    ? (health.isReading ? "Refreshing filesystem space…" : "Previous filesystem check") : nil)
        } else { volumeSpace = nil }
    }
    var body: some View {
    ScrollView {
        VStack(alignment: .leading, spacing: 18) {
            if !notice.isEmpty { Text(notice).interfaceFont(.callout).foregroundStyle(.secondary) }
            if let snapshot, let root {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: icon(root)).interfaceFont(.system(size: 34)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(root.name).interfaceFont(.title2.bold()).textSelection(.enabled)
                        Text(bytes(root.capacity)).interfaceFont(.title3.monospacedDigit())
                        if let label = protectionLabel {
                            Label(label, systemImage: "lock.shield").interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if let volume = selected?.volume, volume.url != nil, model.hasBrowser {
                            Button("Open in Traverse", systemImage: "folder") { model.openMountedVolume(volume) }
                                .disabled(isReading)
                        }
                    }
                    Spacer()
                }
                let layout = snapshot.partitionMap(for: root.id)
                if let layout {
                    DrivePartitionMapView(map: layout, snapshot: snapshot, selected: selected?.id,
                        scale: settings.interfaceSize.scale, select: model.selectNode,
                        allowsSelection: model.canSelectNode)
                }
                if let volumeSpace { volumeSpace }
                GroupBox("Storage relationships") {
                    DriveRelationshipBranch(node: root, snapshot: snapshot, selected: selected?.id,
                        motion: settings.motion, select: model.selectNode).id(root.id).padding(10)
                }
                if let selected {
                    HStack(spacing: 4) {
                        ForEach(snapshot.path(to: selected.id)) { ancestor in
                            if ancestor.id != root.id { Image(systemName: "chevron.right").interfaceFont(.caption2).foregroundStyle(.tertiary) }
                            Button(ancestor.name) { model.selectNode(ancestor.id) }.buttonStyle(.link).lineLimit(1)
                        }
                    }
                    GroupBox("Selected storage") {
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                            fact("Name", selected.name)
                            fact("Type", kind(selected))
                            fact("Device identifier", selected.deviceName)
                            fact("Reported media size", bytes(selected.capacity))
                            if let range = layout?.partitions.first(where: { $0.id == selected.id })?.range {
                                fact("Partition byte range", "\(range.lowerBound.formatted())–\((range.upperBound - 1).formatted())")
                            }
                            fact("Filesystem", selected.fields.fileSystem?.uppercased())
                            fact("Mount point", selected.volume.url?.path ?? "Not mounted")
                            fact("Connection", selected.fields.transport)
                            fact("Model", selected.fields.model)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    }
                    HStack {
                        Button("Drive Details…") { model.showDetails(settings: settings) }
                        if DriveBenchmarkFeature.available {
                            Button("Benchmark…", action: model.benchmarkSelection).disabled(!canBenchmark)
                        }
                        Spacer()
                    }
                }
                if snapshot.hasUnresolvedRelationships {
                    Label("Some storage relationships are unavailable in this observation.", systemImage: "info.circle")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
            } else if !isReading {
                ContentUnavailableView("No drive observations", systemImage: "externaldrive",
                    description: Text("Refresh to read the devices currently reported by macOS."))
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder private func fact(_ title: String, _ value: String?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).frame(width: 138, alignment: .leading)
            Text(value ?? "Unavailable").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.interfaceFont(.callout)
    }
}

private struct DriveOverviewVolumeSpace: View {
    let value: VolumeInspection.Space
    let title: String
    let sharesCapacity: Bool
    let notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StorageVolumeAccountingView(value: value, title: title, compact: true, sharesCapacity: sharesCapacity)
                .accessibilityIdentifier("overview-volume-space")
            if let notice {
                Label(notice, systemImage: "clock")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct DrivePartitionMapView: View {
    let map: DrivePartitionMap
    let snapshot: DriveTopologySnapshot
    let selected: UInt64?
    let scale: CGFloat
    let select: @MainActor @Sendable (UInt64) -> Void
    let allowsSelection: (UInt64) -> Bool
    @State private var showsRanges = false

    var body: some View {
        let path = Set(selected.map { snapshot.path(to: $0).map(\.id) } ?? [])
        VStack(alignment: .leading, spacing: 7) {
            Text("Partition map").interfaceFont(.headline)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.12)).accessibilityHidden(true)
                    ForEach(map.partitions) { partition in
                        if let node = snapshot.node(partition.id) {
                            let start = width * CGFloat(partition.range.lowerBound) / CGFloat(map.capacity)
                            let end = width * CGFloat(partition.range.upperBound) / CGFloat(map.capacity)
                            let active = path.contains(node.id)
                            let tint = nodeTint(node)
                            Button { select(node.id) } label: {
                                ZStack {
                                    Rectangle().fill(tint.opacity(active ? 0.32 : 0.17))
                                    Rectangle().strokeBorder(tint.opacity(active ? 0.9 : 0.5), lineWidth: active ? 2 : 1)
                                    if end - start > 80 * scale {
                                        Text(node.name).interfaceFont(.caption.weight(.medium))
                                            .lineLimit(1).padding(.horizontal, 6)
                                    }
                                }.frame(width: max(0, end - start)).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .offset(x: start)
                                .help("\(node.name) · \(bytes(node.capacity))")
                                .accessibilityLabel("\(node.name), \(bytes(node.capacity))")
                                .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                }.clipShape(.rect(cornerRadius: 6))
            }.frame(height: ceil(28 * scale))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Reported partition ranges")
                .help("Gray areas can contain partition tables or other space that macOS does not describe here.")
            DisclosureGroup(isExpanded: $showsRanges) {
                let rows = map.partitions.compactMap { partition -> ToolPageNavigationItem<UInt64>? in
                    guard let node = snapshot.node(partition.id) else { return nil }
                    let detail = "\(bytes(node.capacity)) · starts at byte \(partition.range.lowerBound.formatted())"
                    return .init(id: node.id, title: node.name, symbolName: icon(node), subtitle: detail)
                }
                NativeToolPageNavigation(selection: Binding(
                    get: { map.partitions.first { path.contains($0.id) }?.id ?? 0 }, set: select),
                    scale: scale, items: rows, identifier: "drive-partition-ranges",
                    accessibilityLabel: "Partition ranges", allowsSelection: allowsSelection)
                    .frame(height: CGFloat(min(rows.count, 4)) * (ceil(48 * scale) + 4) + 20)
                if map.bytesOutsideReportedRanges > 0 {
                    Text("\(bytes(map.bytesOutsideReportedRanges)) outside the reported partition ranges")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                        .help("These areas can contain partition tables or other space that macOS does not describe here.")
                }
            } label: {
                Text("Partition Ranges").interfaceFont(.callout.weight(.medium))
            }
        }
    }
}

private struct DriveRelationshipBranch: View {
    let node: DriveTopologyNode
    let snapshot: DriveTopologySnapshot
    let selected: UInt64?
    let motion: BrowserMotionPreferences
    let select: (UInt64) -> Void
    @State private var expanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func toggle() {
        let animation = ToolPageMotionPolicy.detailAnimation(.disclosure, motion: motion, reduceMotion: reduceMotion)
        withAnimation(animation) { expanded.toggle() }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                let children = snapshot.children(of: node.id)
                if !children.isEmpty {
                    Button {
                        toggle()
                    } label: {
                        Image(systemName: "chevron.right").interfaceFont(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 32, height: 36).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(expanded ? "Collapse \(node.name)" : "Expand \(node.name)")
                        .help(expanded ? "Collapse \(node.name)" : "Expand \(node.name)")
                } else { Color.clear.frame(width: 32, height: 36).accessibilityHidden(true) }
                Button {
                    select(node.id)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: icon(node)).foregroundStyle(nodeTint(node))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(node.name).interfaceFont(.callout.weight(.medium)).lineLimit(1)
                            Text(node.sharesContainerSpace ? "APFS · shared container capacity" : kind(node))
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        if !node.sharesContainerSpace { Text(bytes(node.capacity)).interfaceFont(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected == node.id ? InterfaceAccent.color.opacity(0.13) : Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected == node.id ? InterfaceAccent.color.opacity(0.7) : Color.clear, lineWidth: 1))
                }.buttonStyle(.plain)
                    .accessibilityHint("Show drive details")
            }
            if expanded {
                ForEach(snapshot.children(of: node.id)) { child in
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1).fill(.tertiary).frame(width: 1).padding(.leading, 12)
                        DriveRelationshipBranch(node: child, snapshot: snapshot, selected: selected,
                            motion: motion, select: select)
                    }.padding(.leading, 8)
                        .transition(.opacity)
                }
            }
        }
    }
}

private func bytes(_ value: UInt64?) -> String {
    guard let value, value <= UInt64(Int64.max) else { return "Capacity unavailable" }
    return FileSizeText.string(Int64(value))
}
private func kind(_ node: DriveTopologyNode) -> String {
    switch node.kind {
    case .device: node.volume.deviceKind == .diskImage ? "Disk image" : "Storage device"
    case .partition: "Partition"
    case .apfsContainer: "APFS container"
    case .volume: "Volume"
    case .unresolved: "Relationship unavailable"
    }
}
private func icon(_ node: DriveTopologyNode) -> String {
    switch node.kind {
    case .device: node.volume.deviceKind == .internalDisk ? "internaldrive" : "externaldrive"
    case .partition: "rectangle.split.2x1"
    case .apfsContainer: "square.stack.3d.up"
    case .volume: "externaldrive"
    case .unresolved: "externaldrive.badge.questionmark"
    }
}
private func nodeTint(_ node: DriveTopologyNode) -> Color {
    switch node.kind {
    case .device: .blue
    case .partition: .orange
    case .apfsContainer: .purple
    case .volume: .teal
    case .unresolved: .secondary
    }
}

extension BrowserViewController {
    @objc func showDriveManagement(_ sender: Any?) {
        openDrives(.overview)
    }
    func openDrives(_ page: DriveWorkspacePage, volume: ManagedVolume? = nil) {
        guard DriveManagementFeature.ordinaryEnabled else { return }
        ApplicationDriveManagement.shared.show(settings: settings, drives: operationCoordinator.drives,
            protectedLocations: operationCoordinator.protectedStorageLocations, benchmark: { [weak self] volume in
                guard let self, !self.isBrowserSuspended else { return }
                ApplicationDriveBenchmark.shared.show(from: self, target: volume)
            }, browser: self, initialPage: page)
        if let volume { ApplicationDriveManagement.shared.selectVolume(volume) }
    }
}
