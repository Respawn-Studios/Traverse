#if DEBUG && !TRAVERSE_NETWORK_QUALIFICATION
import AppKit
import Combine
import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import FileOperations
import LocalStorage
import NetworkStorage

/// Actual engine operations on marked generated fixtures, with private clipboard
/// and controlled prompt gates. No Finder delivery or power-loss claim is made.
@MainActor
enum QueueWorkflowVerification {
    static func run(in testRoot: URL, output: URL) async throws -> [String] {
        guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"],
              testRoot.standardizedFileURL == URL(fileURLWithPath: declared, isDirectory: true).standardizedFileURL,
              testRoot.standardizedFileURL == testRoot.resolvingSymlinksInPath().standardizedFileURL else {
            throw UIVerification.Failure(message: "Queue verification requires its explicit unredirected disposable root")
        }
        let coordinator = ApplicationOperationCoordinator.shared
        let queue = coordinator.transfers
        try require(!queue.hasOutstandingWork && coordinator.activeOwner == nil, "Queue fixture requires idle operation ownership")
        _ = queue.resume()
        let owned = testRoot.appendingPathComponent("transfer-queue-\(UUID().uuidString)", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: owned, withIntermediateDirectories: false)
            let marker = owned.appendingPathComponent(".fixture-owner")
            try Data("mac-explorer-queue-verification-v1".utf8).write(to: marker, options: .withoutOverwriting)
            try FileManager().setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        }.value
        let board = NSPasteboard.withUniqueName()
        let settings = BrowserSettings(persist: false)
        settings.autoRefreshFolders = false; settings.reviewsRecoveryAtStartup = false; settings.showsDockProgress = false
        let primary = BrowserViewController(settings: settings)
        primary.permitsBackgroundVerification = true
        primary.pinsController = BrowserPinsController(stateDirectory: nil)
        primary.folderAccess = FolderAccessController(stateDirectory: nil)
        primary.transferPasteboard = board
        primary.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
        let engine = RecoverableFileOperations(journalDirectory: owned.appendingPathComponent("journal", isDirectory: true))
        primary.recoverableFileOperations = engine
        let workspace = BrowserWorkspaceController(primaryBrowser: primary)
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 780),
                                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isRestorable = false
        window.browser = primary; window.workspace = workspace
        workspace.onActiveBrowserChanged = { [weak window] in window?.browser = $0 }
        window.contentViewController = workspace
        window.setContentSize(NSSize(width: 1300, height: 780))
        window.contentView?.layoutSubtreeIfNeeded()
        var initialBeginFinished = false
        primary.didFinishBeginForVerification = { initialBeginFinished = true }
        workspace.startBrowser(primary)
        primary.operationResultPresenter = { _ in }
        primary.operationErrorPresenter = { _ in }
        let state = RunState()
        let context = RunContext(coordinator: coordinator, queue: queue, owned: owned,
            board: board, settings: settings, primary: primary, engine: engine,
            workspace: workspace, window: window, output: output, state: state)
        defer {
            queue.beforeAdmissionObservationReturnsForVerification = nil
            workspace.isClosing = true
            workspace.browsers.values.forEach { $0.suspendBrowser() }
            window.orderOut(nil); window.close(); board.releaseGlobally()
        }
        do {
            try await waitUntil("Queue initial browser startup") { initialBeginFinished }
            primary.didFinishBeginForVerification = nil
            if ProcessInfo.processInfo.environment["MAC_EXPLORER_RECOVERY_DISMISSAL_ONLY"] == "1" {
                try await verifyBulkDismissalAcrossCatalogs(context, host: primary, makingSpace: false)
                try await verifyBulkDismissalAcrossCatalogs(context, host: primary, makingSpace: true)
                return state.checks
            }
            try await verifyPresentationBurst(workspace, primary: primary, fixture: owned)
            state.checks.append("queuePresentationBurst")
            let moved = try await verifyFIFO(context)
            let host = workspace.activeBrowser
            try await verifyRetiredOriginRecovery(context, host: host, moved: moved)
            try await verifySourceReplacement(context, host: host)
            try await verifyStopAndClipboard(context, host: host)
            try await verifyImmediateAdmissionCancellation(context, host: host)
            try await verifyImmediateDispatchStop(context, host: host)
            try await verifyNativeSheets(context, host: host)
            try await verifyClosingWaitingSheetHost(context, host: host)
            try await verifyDestinationReplacement(context, host: host)
            try await verifyAliasedTransferRefresh(context, host: host)
            try await verifyResultFooterVisit(context, host: host)
            try await verifyReplacementDuringConflictReview(context, host: host)
            try await verifyPartialCopy(context, host: host)
            let admission = try await beginAdmissionReview(context, host: host)
            let oldQueueInspector = TransferQueueInspectionView(frame: NSRect(origin: .zero, size: OperationProgressDetailsView.cardSize))
            let oldQueueWindow = NSWindow(contentRect: oldQueueInspector.frame, styleMask: [], backing: .buffered, defer: false)
            oldQueueWindow.isReleasedWhenClosed = false
            oldQueueWindow.contentView = oldQueueInspector
            defer { oldQueueWindow.orderOut(nil); oldQueueWindow.close() }
            try await finishAdmissionReview(context, host: host, admission: admission, oldQueueInspector: oldQueueInspector)
            try await verifyGuardedResultActions(context, host: host)
            try await verifyChangedContinuation(context, host: host)
            try await verifyUndoRetiresContinuation(context, host: host)
            try await verifyCapturedPolicies(context, host: host)
            try await verifyAdmissionCancellation(context, host: host)
            try await verifyAdmissionDrainLimit(context, host: host)
            try await verifySelectedWaitingCancellation(context, host: host)
            try await verifyStoppingThenWithdrawingWaiting(context, host: host)
            try await verifyRecoveryAfterFinalWaiter(context, host: host)
            try await verifyWorkerEntryRefusal(context, host: host)
            try await verifyOperationStorageRefusal(context, host: host)
            try await verifyStorageHoldRetirement(context, host: host)
            try await verifyDestinationCapacityHold(context, host: host)
            try await verifyAutomaticGroupedCopyUndo(context, host: host)
            try await verifyAutomaticGroupedCopyUndo(context, host: host, afterStop: true)
            try await verifyResolvedGroupedCopyReview(context, host: host)
            try await verifyGroupedCopyManifestRefusal(context, host: host)
            try await verifyReminderDuringHistoryLookup(context, host: host)
            try await verifyBulkDismissalAcrossCatalogs(context, host: host, makingSpace: false)
            try await verifyBulkDismissalAcrossCatalogs(context, host: host, makingSpace: true)
        } catch {
            state.gates.forEach { $0.release() }
            queue.beforeAdmissionObservationReturnsForVerification = nil
            queue.stopActive(); queue.cancelAllWaiting()
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .abort) }
            try? await waitUntil("Failed queue fixture cleanup drain") { !queue.hasOutstandingWork }
            throw error
        }
        _ = queue.resume()
        return state.checks
    }

    /// Queue-only state; checks and prompt gates survive any extracted phase throwing.
    @MainActor private final class RunState {
        var gates: [Gate] = []
        var checks: [String] = []
    }
    @MainActor private struct RunContext {
        let coordinator: ApplicationOperationCoordinator
        let queue: ApplicationTransferQueue
        let owned: URL
        let board: NSPasteboard
        let settings: BrowserSettings
        let primary: BrowserViewController
        let engine: RecoverableFileOperations
        let workspace: BrowserWorkspaceController
        let window: BrowserWindow
        let output: URL
        let state: RunState
    }
    @MainActor private struct AdmissionReviewPhase {
        let phase: Phase
        let missing: UUID
    }

    private static func admit(_ context: RunContext, _ phase: Phase, _ name: String, origin: BrowserViewController,
                   move: Bool = false, clipboard: MoveClipboardContext? = nil,
                   retaining access: FileAccessLifetimes? = nil, chooseMetadata: Bool = false,
                   admissionFailure: FileOperationFailure? = nil) throws -> UUID {
            let queue = context.queue, engine = context.engine
            let validateAdmission: (@Sendable () async throws -> Void)?
            if let admissionFailure { validateAdmission = { throw admissionFailure } }
            else { validateAdmission = nil }
            guard let id = queue.enqueue(sources: [phase.source(name)], destination: phase.destination,
                move: move, title: "Generated queued \(name)", origin: origin, engine: engine,
                retaining: access, clipboard: clipboard, metadataPolicy: .strict, chooseMetadata: chooseMetadata,
                validateAdmission: validateAdmission) else {
                throw UIVerification.Failure(message: "Generated queue admission was refused: \(name)")
            }
            return id
        }
    private static func waitReady(_ context: RunContext, _ ids: [UUID]) async throws {
            let queue = context.queue
            try await waitUntil("Queued fixture observations did not become ready") {
                ids.allSatisfy { id in queue.state.waiting.contains { $0.id == id && $0.phase == .ready } }
            }
        }

    private static func verifyProgressWithPendingRefresh(_ context: RunContext, in pane: BrowserViewController,
                                                          active id: UUID) async throws {
        let workspace = context.workspace
        guard let presenter = workspace.queuePresentation else {
            throw UIVerification.Failure(message: "Progress fixture has no workspace queue presenter")
        }
        try await waitUntil("Peer is ready for a scheduled folder refresh") {
            !workspace.queuePresentationPendingForVerification && pane.canApplyDirectoryRefresh
        }
        let structure = presenter.structuralRefreshesForVerification
        let renders = workspace.queueSharedRendersForVerification
        let paneRenders = pane.operationProgressRendersForVerification
        let detailRenders = pane.operationDetails.contentRendersForVerification
        let listing = pane.sessionID
        pane.refreshAfterDirectoryOperation()
        let ticks = 14
        for tick in 1...ticks {
            try require(context.queue.publishProgressForVerification(Double(tick) / 16, active: id),
                "The active generated job refused a presentation update")
            try await Task.sleep(for: .milliseconds(30))
        }
        try require(pane.sessionID != listing, "Transfer progress kept postponing the peer's pending folder refresh")
        try await waitUntil("Latest queued progress reaches the shared footer") {
            !workspace.queuePresentationPendingForVerification
                && workspace.operationButton.presentation?.percentage == Double(ticks) / 16
        }
        try require(presenter.structuralRefreshesForVerification == structure
            && workspace.queueSharedRendersForVerification > renders && !pane.transferQueueDetails.isHidden,
            "Byte progress repeated structural work or closed the queue inspector")
        let updates = pane.operationProgressRendersForVerification - paneRenders
        try require(updates > 0 && pane.operationDetails.contentRendersForVerification - detailRenders == updates
            && pane.operationDetails.presentation?.percentage == Double(ticks) / 16,
            "Queue progress must render the latest details once per pane update")
        context.state.checks.append("Byte progress updates the footer and details once per pane update while a peer folder refresh finishes")
    }

    private static func verifyFIFO(_ context: RunContext) async throws -> UUID {
        let queue = context.queue
        let owned = context.owned
        let board = context.board
        let primary = context.primary
        let workspace = context.workspace
        let state = context.state
            let fifo = try await makePhase(owned, "FIFO", names: ["Hold.txt", "Copy.txt", "Canceled.txt", "Move.txt"], conflicts: ["Hold.txt"])
            primary.navigate(to: .directory(fifo.sourceDirectory))
            try await waitUntil("Queue source listing") { !primary.isLoading && primary.orderingTask == nil }
            try require(workspace.splitActive(at: .trailing), "Queue fixture could not split its window")
            let peer = workspace.activeBrowser
            peer.permitsBackgroundVerification = true
            peer.operationResultPresenter = { _ in }; peer.operationErrorPresenter = { _ in }
            let firstGate = Gate(); state.gates.append(firstGate)
            primary.transferConflictPrompt = { await firstGate.answer($0) }
            let first = try admit(context, fifo, "Hold.txt", origin: primary)
            try await waitUntil("First real queue plan did not reach conflict review") { firstGate.entered }
            guard let conflictChoice = queue.pendingChoice, conflictChoice.jobID == first, conflictChoice.kind == .conflicts else {
                throw UIVerification.Failure(message: "The queue lost its active conflict choice")
            }
            let workGate = Gate(); state.gates.append(workGate)
            queue.beforeOperationStorageForVerification = { id in if id == first { await workGate.suspend() } }
            defer { queue.beforeOperationStorageForVerification = nil }
            // Paste starts in a destination pane, while its captured sources
            // still belong to the earlier folder. The result must name those
            // sources even after the origin pane navigates elsewhere.
            peer.navigate(to: .directory(fifo.destination))
            try await waitUntil("Queue destination-pane listing") { !peer.isLoading && peer.orderingTask == nil }
            let second = try admit(context, fifo, "Copy.txt", origin: peer)
            let canceled = try admit(context, fifo, "Canceled.txt", origin: peer)
            BrowserClipboard.write(nil, urls: [fifo.source("Move.txt")], to: board)
            primary.pendingCut = try await primary.fileOperations.observeSelection([fifo.source("Move.txt")])
            primary.pendingCutChangeCount = board.changeCount; primary.cutURLs = [fifo.source("Move.txt")]
            primary.showTransferFeedback(.move, urls: [fifo.source("Move.txt")])
            let clipboard = MoveClipboardContext(changeCount: board.changeCount, sources: [fifo.source("Move.txt")],
                operationSources: [fifo.source("Move.txt")], revision: primary.clipboardRevision)
            var retained: FolderAccessLease? = FolderAccessLease(url: owned, backend: LeaseBackend())
            let retainedProbe = LeaseProbe(retained)
            let moved = try admit(context, fifo, "Move.txt", origin: primary, move: true, clipboard: clipboard,
                                  retaining: FileAccessLifetimes(leases: [retained!]))
            retained = nil
            try await waitReady(context, [second, canceled, moved])
            try require(retainedProbe.value != nil && queue.state.active?.id == first,
                        "Waiting transfer lost access or overlapped the active engine")
            peer.showTransferQueue(nil)
            try require(queue.publishProgressForVerification(0.75, active: first)
                && queue.presentation?.phaseTitle == "Waiting for choices" && queue.presentation?.percentage == nil
                && peer.transferQueueDetails.summaryForVerification.hasPrefix("Waiting for choices")
                && descendantsForReview(peer.transferQueueDetails).compactMap({ $0 as? NSButton }).contains { $0.title == "Show Choices" },
                "A late planning update hid the queue’s pending conflict choice")
            guard let capturedPause = descendantsForReview(peer.transferQueueDetails).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Pause After Current" }) else {
                throw UIVerification.Failure(message: "Active queue inspector has no native Pause After Current control")
            }
            queue.pause()
            capturedPause.performClick(nil)
            try require(queue.state.isPaused && queue.state.active?.id == first && queue.state.active?.stopRequested == false
                        && queue.presentation?.queueSummary == "Pauses after current · 3 waiting",
                        "A stale Pause action resumed, stopped or misreported the running transfer")
            peer.transferQueueDetails.update(queue)
            guard let explicitResume = descendantsForReview(peer.transferQueueDetails).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Resume Queue" }) else {
                throw UIVerification.Failure(message: "Manual paused queue has no native explicit Resume action")
            }
            explicitResume.performClick(nil)
            try require(!queue.state.isPaused && queue.state.active?.id == first && queue.activeQueueHold == nil,
                        "A current Resume intent for a manual pause did not preserve its existing active transfer")
            peer.operationDetails.onClose?()
            try require(queue.cancelWaiting(canceled), "Waiting cancellation was refused")
            guard let feedback = primary.transferFeedback else { throw UIVerification.Failure(message: "Queued Move feedback missing") }
            let nativeBeforeDismiss = ClipboardSnapshot(board)
            try require(primary.clipboardState.dismiss(feedbackID: feedback.id), "Queued Move app dismissal failed")
            guard let retiredResume = primary.transferQueueDetails.onPauseOrResume else {
                throw UIVerification.Failure(message: "Origin pane did not own a queue pause/resume callback")
            }
            workspace.activate(primary)
            try require(workspace.closeActivePane() && primary.isBrowserSuspended,
                        "Origin pane cannot close independently of accepted jobs")
            try require(queue.state.active?.id == first && queue.hasOutstandingWork,
                        "Pane closure canceled application-owned queue work")
            queue.pause()
            guard let livePause = queue.pauseID else {
                throw UIVerification.Failure(message: "The current manual pause has no identity")
            }
            retiredResume(true, livePause)
            try require(queue.state.isPaused, "A retired pane's delayed Resume callback retained queue authority")
            try require(queue.resume(), "Live fixture host could not resume after rejecting retired pane authority")
            firstGate.release(resolvingWith: .keepBoth)
            try await waitUntil("Conflict choice should release the active worker") { workGate.entered }
            try require(queue.pendingChoice == nil && !queue.showChoice(conflictChoice),
                "A completed choice still had authority over the working transfer")
            peer.showTransferQueue(nil)
            try await verifyProgressWithPendingRefresh(context, in: peer, active: first)
            peer.operationDetails.onClose?()
            workGate.release()
            try await waitUntil("FIFO copies/move did not settle") { !queue.hasOutstandingWork }
            let expected = [first, second, moved]
            try require(queue.results.filter { expected.contains($0.id) }.map(\.id) == expected,
                        "Real transfer completion order violated FIFO")
            try require(queue.results.filter { expected.contains($0.id) }.allSatisfy {
                $0.originDescription == fifo.sourceDirectory.lastPathComponent
            }, "Queued source label came from the destination/origin pane instead of captured sources")
            try require(!queue.results.contains { $0.id == canceled } && !queue.state.isPaused,
                        "Waiting cancellation created an execution result or paused clean FIFO advancement")
            try await requireBytes(fifo.target("Hold (1).txt"), expected: fifo.bytes("Hold.txt"))
            try await requireBytes(fifo.target("Hold.txt"), expected: Data("Generated existing destination".utf8))
            try await requireBytes(fifo.target("Copy.txt"), expected: fifo.bytes("Copy.txt"))
            try await requireBytes(fifo.target("Move.txt"), expected: fifo.bytes("Move.txt"))
            try require(!FileManager().fileExists(atPath: fifo.source("Move.txt").path)
                        && !FileManager().fileExists(atPath: fifo.target("Canceled.txt").path)
                        && ClipboardSnapshot(board) == nativeBeforeDismiss && retainedProbe.value == nil,
                        "Queued Move changed a dismissed native clipboard, canceled job wrote, or access outlived drain")
            state.checks.append("Real gated FIFO Copy/Move jobs retain access, cancel waiting jobs without writes, survive origin-pane closure, reject retired Resume authority and preserve dismissed private clipboard bytes")
        return moved
    }

    private static func verifyRetiredOriginRecovery(_ context: RunContext, host: BrowserViewController, moved: UUID) async throws -> Void {
        let queue = context.queue
        let primary = context.primary
        let window = context.window
        let state = context.state
            guard let retiredOriginResult = queue.results.first(where: { $0.id == moved }),
                  let retiredOriginRecord = retiredOriginResult.outcome.recordID else {
                throw UIVerification.Failure(message: "Retired-origin transfer did not retain its recovery record")
            }
            queue.showResult(moved, in: host)
            guard let retiredSheet = window.attachedSheet,
                  let recoveryAction = descendantsForReview(retiredSheet.contentView ?? NSView()).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Open History" }) else {
                throw UIVerification.Failure(message: "Retired-origin queued result has no reachable Open History action")
            }
            try require(recoveryAction.isEnabled && host.canRunExclusiveFileCommand,
                        "Retired-origin Recovery action was disabled before its native click")
            recoveryAction.performClick(nil)
            try await waitUntil("Retired-origin result sheet did not close for Recovery") { window.attachedSheet == nil }
            try await waitUntil("Retired-origin Recovery action did not reach a live controller") { host.recoveryWindow != nil }
            await host.recoveryInspectionTask?.value
            try require(host.recoveryWindow?.selectedRecordID == retiredOriginRecord
                        && primary.isBrowserSuspended && !host.hasExclusiveBrowserOperation,
                        "Open Recovery selected an unrelated job or depended on the retired origin pane; selected=\(String(describing: host.recoveryWindow?.selectedRecordID)), expected=\(retiredOriginRecord), controller=\(host.recoveryWindow != nil), exclusive=\(host.hasExclusiveBrowserOperation), retired=\(primary.isBrowserSuspended), readOnly=\(host.isReadOnlyFileSession), live=\(!host.isBrowserSuspended), task=\(host.recoveryInspectionTask != nil), records=\(host.recoveryRecords.count)")
            host.recoveryWindow?.close()
            state.checks.append("A completed queued result survives origin-pane retirement and Open History selects its exact record")
    }

    private static func verifySourceReplacement(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let window = context.window
        let state = context.state
            let stale = try await makePhase(owned, "Replacement", names: ["Hold.txt", "Changed.txt", "Late conflict.txt", "Later.txt"], conflicts: ["Hold.txt"])
            let staleGate = Gate(); state.gates.append(staleGate)
            var lateConflicts = 0
            // Exercise actual automatic presentation for failures/Stop, rather
            // than hiding a modal regression behind the generic presenter seam.
            host.operationResultPresenter = nil
            host.transferConflictPrompt = { conflicts in
                if conflicts.contains(where: { $0.source.lastPathComponent == "Hold.txt" }) { return await staleGate.answer(conflicts) }
                lateConflicts += 1
                return Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .skip) })
            }
            _ = try admit(context, stale, "Hold.txt", origin: host)
            try await waitUntil("Replacement hold prompt") { staleGate.entered }
            let changed = try admit(context, stale, "Changed.txt", origin: host)
            let conflict = try admit(context, stale, "Late conflict.txt", origin: host)
            let later = try admit(context, stale, "Later.txt", origin: host)
            try await waitReady(context, [changed, conflict, later])
            try await Task.detached {
                try FileManager().moveItem(at: stale.source("Changed.txt"), to: stale.sourceDirectory.appendingPathComponent("Retained old occupant"))
                try stale.bytes("Changed.txt").write(to: stale.source("Changed.txt"), options: .withoutOverwriting)
                try Data("new conflict created while queued".utf8).write(to: stale.target("Late conflict.txt"), options: .withoutOverwriting)
            }.value
            staleGate.release()
            try await waitUntil("Independent jobs did not finish after the changed source") { !queue.hasOutstandingWork }
            let refused = queue.results.first(where: { $0.id == changed })?.outcome
            try require(window.attachedSheet == nil && !queue.state.isPaused && queue.reviewResult == nil,
                        "A refused selection stopped independent work or opened an automatic review")
            try require(refused?.recordID == nil && refused?.transferIsSettled == true
                        && refused?.result.items.contains(where: { $0.status == .failed(.sourceChanged) }) == true
                        && !FileManager().fileExists(atPath: stale.target("Changed.txt").path),
                        "Replaced source inherited the old intent or lacked its own failure result")
            try require(lateConflicts == 1 && queue.results.contains { $0.id == conflict } && queue.results.contains { $0.id == later },
                        "Start-time destination conflict was not reviewed before later work")
            try await requireBytes(stale.target("Late conflict.txt"), expected: Data("new conflict created while queued".utf8))
            try await requireBytes(stale.target("Later.txt"), expected: stale.bytes("Later.txt"))
            state.checks.append("Equal-byte source replacement keeps an individual result, later jobs proceed, and new destination conflicts receive fresh review")
    }

    private static func verifyStopAndClipboard(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let board = context.board
        let state = context.state
            let stopped = try await makePhase(owned, "Stop", names: ["Hold.txt", "Newer clipboard Move.txt"], conflicts: ["Hold.txt"])
            let stopGate = Gate(); state.gates.append(stopGate)
            host.navigate(to: .directory(stopped.destination))
            try await waitUntil("The destination lists its held item before Stop") {
                !host.isLoading && host.orderingTask == nil && host.rowsByURL[stopped.target("Hold.txt")] != nil
            }
            host.renderFilePresentation(selection: [stopped.target("Hold.txt")])
            let before = host.loadStarted
            host.transferConflictPrompt = { await stopGate.answer($0) }
            let stopping = try admit(context, stopped, "Hold.txt", origin: host)
            try await waitUntil("Stop hold prompt") { stopGate.entered }
            BrowserClipboard.write(nil, urls: [stopped.source("Newer clipboard Move.txt")], to: board)
            let oldContext = MoveClipboardContext(changeCount: board.changeCount, sources: [stopped.source("Newer clipboard Move.txt")],
                operationSources: [stopped.source("Newer clipboard Move.txt")], revision: host.clipboardRevision)
            let waitingMove = try admit(context, stopped, "Newer clipboard Move.txt", origin: host, move: true, clipboard: oldContext)
            try await waitReady(context, [waitingMove])
            BrowserClipboard.write("newer private clipboard remains", urls: [], to: board)
            let newerClipboard = ClipboardSnapshot(board)
            let workspace = context.workspace
            guard let presenter = workspace.queuePresentation else {
                throw UIVerification.Failure(message: "Stop fixture has no workspace queue presenter")
            }
            try await waitUntil("Queue renders before Stop") { !workspace.queuePresentationPendingForVerification }
            let stopStructure = presenter.structuralRefreshesForVerification
            queue.stopActive()
            try require(queue.state.isPaused && queue.state.active?.id == stopping && queue.state.active?.stopRequested == true
                        && !queue.resume(), "Stop released active ownership before controlled prompt drain")
            try await waitUntil("Stop updates the pending queue once") {
                !workspace.queuePresentationPendingForVerification && workspace.operationButton.presentation?.stopping == true
            }
            try require(presenter.structuralRefreshesForVerification == stopStructure + 1,
                "A single Stop repeated structural work or failed to refresh the workspace")
            stopGate.release()
            try await waitUntil("Stopped prompt did not drain") { queue.state.active == nil }
            try require(queue.state.isPaused && queue.state.waiting.map(\.id) == [waitingMove]
                        && !FileManager().fileExists(atPath: stopped.target("Newer clipboard Move.txt").path)
                        && host.loadStarted == before && host.selectedURLs == [stopped.target("Hold.txt")],
                        "Stop advanced waiting work or replaced the unchanged directory and selection")
            try await verifyPausedSheet(queue, id: stopping, browser: host, needsAttention: false)
            try require(queue.resume(), "Stopped queue could not explicitly resume")
            try await waitUntil("Move with newer clipboard did not complete") { !queue.hasOutstandingWork }
            try await requireBytes(stopped.target("Newer clipboard Move.txt"), expected: stopped.bytes("Newer clipboard Move.txt"))
            try await waitUntil("The verified Move refreshes the destination") {
                !host.isLoading && host.rowsByURL[stopped.target("Newer clipboard Move.txt")] != nil && host.loadStarted > before
            }
            try require(ClipboardSnapshot(board) == newerClipboard, "Older queued Move cleared a newer native clipboard")
            guard let result = queue.results.first(where: { $0.id == waitingMove })?.outcome.result else {
                throw UIVerification.Failure(message: "Move clipboard fixture lost its completed result")
            }
            let movedURL = stopped.source("Newer clipboard Move.txt")
            func captureMoveClipboard() throws -> MoveClipboardContext {
                try require(BrowserClipboard.write(nil, urls: [movedURL], to: board), "Could not seed the Move clipboard")
                return .init(changeCount: board.changeCount, sources: [movedURL], operationSources: [movedURL],
                             revision: host.clipboardRevision)
            }
            let beforeRead = try captureMoveClipboard()
            var copiedDuringCheck = false
            host.clipboardState.consumeCompletedMoveForVerification(beforeRead, after: result) {
                copiedDuringCheck = BrowserClipboard.write("Copied during Move verification", urls: [], to: board)
            }
            try require(copiedDuringCheck && board.string(forType: .string) == "Copied during Move verification",
                "Move cleared clipboard data placed during its final check")
            host.clipboardState.consumeCompletedMove(try captureMoveClipboard(), after: result)
            try require(board.availableType(from: [.fileURL]) == nil, "Move no longer clears the exact unchanged clipboard")
            state.checks.append("Stop keeps the unchanged listing and selection, pauses until controlled prompt drain and preserves newer private clipboard data; a completed Move refreshes the actual destination")
    }

    private static func verifyImmediateAdmissionCancellation(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Cancel at admission", names: ["First.txt", "Later.txt"], conflicts: [])
        var cancelled: UUID?
        var cancellationSucceeded = false
        var ownsPreparation = false
        var ownsDrain = false
        var preparationCalls = 0
        queue.beforeAdmissionObservationReturnsForVerification = { _ in preparationCalls += 1 }
        defer { queue.beforeAdmissionObservationReturnsForVerification = nil }
        let watch = queue.$revision.sink { _ in
            guard cancelled == nil, let head = queue.state.waiting.first, head.phase == .preparing else { return }
            cancelled = head.id
            ownsPreparation = !queue.isIdleForVolumeAction
            cancellationSucceeded = queue.cancelWaiting(head.id)
            ownsDrain = queue.hasUnfinishedWork && !queue.isIdleForVolumeAction
        }
        defer { watch.cancel() }
        let id = try admit(context, phase, "First.txt", origin: host)
        watch.cancel()
        try await waitUntil("Cancel and drain the first preparation") { !queue.hasUnfinishedWork }
        try require(cancelled == id && cancellationSucceeded && ownsPreparation && ownsDrain,
            "The queue published a preparing reservation before it owned the cancellable worker and its drain")
        try require(preparationCalls == 0 && !queue.results.contains { $0.id == id } && queue.reviewResultID == nil
            && !queue.state.isPaused && !FileManager().fileExists(atPath: phase.target("First.txt").path),
            "Cancelling the first preparing update touched the destination or presented a result")
        try await requireBytes(phase.source("First.txt"), expected: phase.bytes("First.txt"))
        let later = try admit(context, phase, "Later.txt", origin: host)
        try await waitUntil("A later transfer runs after the first preparation was cancelled") {
            !queue.hasUnfinishedWork && queue.results.contains { $0.id == later && $0.outcome.result.disposition == .succeeded }
        }
        try await requireBytes(phase.target("Later.txt"), expected: phase.bytes("Later.txt"))
        context.state.checks.append("Cancel on the first preparing update retains drain ownership without observing or writing the job")
    }

    private static func verifyImmediateDispatchStop(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Stop at dispatch", names: ["Immediate.txt", "Options.txt", "Later.txt"], conflicts: [])
        let previousPrompt = host.transferMetadataPrompt
        defer { host.transferMetadataPrompt = previousPrompt }
        var optionsPrompts = 0
        host.transferMetadataPrompt = { policy in
            optionsPrompts += 1
            return policy
        }
        for (name, waitsForOptions) in [("Immediate.txt", false), ("Options.txt", true)] {
            queue.pause()
            let stopping = try admit(context, phase, name, origin: host, chooseMetadata: true)
            try await waitReady(context, [stopping])
            var stop: Bool?
            var repeated: Bool?
            var repeatedRequest = false
            let watch = queue.$revision.sink { _ in
                guard let active = queue.state.active, active.id == stopping else { return }
                if active.stopRequested {
                    guard !repeatedRequest else { return }
                    repeatedRequest = true
                    repeated = queue.stopActive(expectedID: stopping)
                } else if stop == nil, !waitsForOptions || queue.pendingChoice?.kind == .options {
                    stop = queue.stopActive(expectedID: stopping)
                }
            }
            defer { watch.cancel() }
            try require(queue.resume(), "The prepared transfer could not begin")
            try await waitUntil("The transfer stopped at its first published update") { !queue.hasUnfinishedWork }
            let outcome = queue.results.first { $0.id == stopping }?.outcome
            try require(stop == true && repeated == false && optionsPrompts == 0 && outcome?.result.cancellationRequested == true
                && outcome?.transferIsSettled == true && outcome?.recordID == nil && queue.reviewResultID == nil
                && !queue.state.isPaused && !FileManager().fileExists(atPath: phase.target(name).path),
                "A repeated Stop, an options prompt or a queue hold escaped the immediate cancellation")
            try await requireBytes(phase.source(name), expected: phase.bytes(name))
        }
        let later = try admit(context, phase, "Later.txt", origin: host)
        try await waitUntil("A later transfer runs without resuming a clean Stop") {
            !queue.hasUnfinishedWork && queue.results.contains { $0.id == later && $0.outcome.result.disposition == .succeeded }
        }
        try await requireBytes(phase.target("Later.txt"), expected: phase.bytes("Later.txt"))
        context.state.checks.append("Stop on the first active or choice update cancels before options, ignores duplicate Stop and creates no History")
    }

    private static func verifyNativeSheets(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let window = context.window
        let state = context.state
            // The real queue-owned NSAlert must end on Stop. An unrelated sheet
            // instead delays metadata choice, and remains owned by its caller.
            let native = try await makePhase(owned, "Native sheets", names: ["Hold.txt", "Options.txt"], conflicts: ["Hold.txt"])
            host.transferConflictPrompt = nil; host.transferMetadataPrompt = nil
            let stoppedID = try admit(context, native, "Hold.txt", origin: host)
            try await waitUntil("Native queue conflict sheet did not attach") { window.attachedSheet != nil }
            do {
                try require(!queue.hasPendingRecoveryRefresh(for: context.engine),
                    "The native Stop fixture already had a queued history refresh")
                let previousReadHook = host.beforeRecoveryInspectionReturnsForVerification
                let historyGate = Gate()
                state.gates.append(historyGate)
                var historyReads = 0
                host.beforeRecoveryInspectionReturnsForVerification = {
                    historyReads += 1
                    if historyReads == 1 { await historyGate.suspend() }
                }
                defer {
                    historyGate.release()
                    host.beforeRecoveryInspectionReturnsForVerification = previousReadHook
                }
                host.inspectOperationRecovery()
                try await waitUntil("The manual history check reached the held return") { historyGate.entered }
                guard let inspection = host.operationHistory.recoveryInspectionTask else {
                    throw UIVerification.Failure(message: "The manual history check lost its owner")
                }
                let readiness = host.recoveryHistoryReadiness
                queue.stopActive()
                try await waitUntil("Native queue-owned sheet did not stop/drain") { window.attachedSheet == nil && queue.state.active == nil }
                let stopped = queue.results.first { $0.id == stoppedID }?.outcome
                try require(!queue.state.isPaused && queue.pauseID == nil && stopped?.transferIsSettled == true && stopped?.recordID == nil,
                    "Stop in a native prompt recorded a mutation or left an empty pause")
                try require(!inspection.isCancelled && !queue.hasPendingRecoveryRefresh(for: context.engine)
                    && host.recoveryHistoryReadiness == readiness,
                    "A settled Stop before mutation invalidated the independent manual history check")
                historyGate.release()
                await inspection.value
                try require(historyReads == 1 && host.operationHistory.recoveryInspectionTask == nil,
                    "A settled Stop before mutation repeated or displaced the manual history check")
            }
            state.checks.append("Stop in an empty native queue clears its temporary pause and keeps the checked manual Recovery read")
            let unrelated = NSAlert(); unrelated.messageText = "Generated unrelated sheet"
            unrelated.addButton(withTitle: "Done")
            unrelated.beginSheetModal(for: window) { _ in }
            let options = try admit(context, native, "Options.txt", origin: host, chooseMetadata: true)
            try await waitUntil("Metadata job did not reach active head") { queue.pendingChoice?.jobID == options }
            try require(window.attachedSheet === unrelated.window && !queue.results.contains { $0.id == options }
                        && queue.pendingChoice?.kind == .options && queue.presentation?.phaseTitle == "Waiting for choices",
                        "Busy prompt host silently canceled metadata admission or replaced an unrelated sheet")
            window.endSheet(unrelated.window, returnCode: .alertFirstButtonReturn)
            try await waitUntil("Metadata prompt did not attach after unrelated sheet") { window.attachedSheet != nil && window.attachedSheet !== unrelated.window }
            guard let metadataSheet = window.attachedSheet else { throw UIVerification.Failure(message: "Metadata sheet missing") }
            window.endSheet(metadataSheet, returnCode: .alertFirstButtonReturn)
            try await waitUntil("Metadata job did not finish") { !queue.hasOutstandingWork }
            try await requireBytes(native.target("Options.txt"), expected: native.bytes("Options.txt"))
            state.checks.append("Native queue-owned conflict sheet ends on Stop; a metadata job waits behind another owner's sheet and proceeds only after its explicit choice")
    }

    private static func verifyDestinationReplacement(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let state = context.state
            let replacedDestination = try await makePhase(owned, "Destination replacement", names: ["Preserved.txt"], conflicts: [])
            queue.pause()
            let destinationJob = try admit(context, replacedDestination, "Preserved.txt", origin: host)
            try await waitReady(context, [destinationJob])
            let retainedDestination = replacedDestination.destination.deletingLastPathComponent().appendingPathComponent("Retained original destination", isDirectory: true)
            try await Task.detached {
                try FileManager().moveItem(at: replacedDestination.destination, to: retainedDestination)
                try FileManager().createDirectory(at: replacedDestination.destination, withIntermediateDirectories: false)
            }.value
            try require(queue.resume(), "Destination-replacement queue could not resume")
            try await waitUntil("Replacement destination did not settle") { !queue.hasOutstandingWork }
            let refused = queue.results.first(where: { $0.id == destinationJob })?.outcome
            try require(!queue.state.isPaused && refused?.transferIsSettled == true
                        && refused?.result.items.contains(where: { $0.status == .failed(.destinationChanged) }) == true
                        && !FileManager().fileExists(atPath: replacedDestination.target("Preserved.txt").path),
                        "A replacement destination directory inherited admitted write authority")
            try await requireBytes(replacedDestination.source("Preserved.txt"), expected: replacedDestination.bytes("Preserved.txt"))
            state.checks.append("Replacing an observed destination directory before its turn refuses publication and preserves the generated source")
    }

    private static func verifyAliasedTransferRefresh(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Refresh captured aliases", names: ["Copy.txt", "Move.txt"], conflicts: [])
        let parent = phase.destination.deletingLastPathComponent()
        let destinationAlias = parent.appendingPathComponent("Destination Alias", isDirectory: true)
        let sourceAlias = parent.appendingPathComponent("Source Alias", isDirectory: true)
        try await Task.detached {
            try FileManager.default.createSymbolicLink(at: destinationAlias, withDestinationURL: phase.destination)
            try FileManager.default.createSymbolicLink(at: sourceAlias, withDestinationURL: phase.source("Move.txt").deletingLastPathComponent())
        }.value
        try require(!context.settings.autoRefreshFolders && !queue.hasUnfinishedWork && queue.resume(),
            "The alias test requires settled work and manual folder monitoring")
        host.navigate(to: .directory(destinationAlias))
        try await waitUntil("Show the destination through its captured alias") {
            host.location.directoryURL == destinationAlias && host.canApplyDirectoryRefresh
        }
        let copyVisit = host.locationVisitID
        guard let copy = queue.enqueue(sources: [phase.source("Copy.txt")], destination: destinationAlias, move: false,
            title: "Generated Copy through an alias", origin: host, engine: context.engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The queue refused the generated alias Copy") }
        try await waitUntil("Settle the alias Copy") { queue.results.contains { $0.id == copy } && !queue.hasUnfinishedWork }
        try require(queue.results.first(where: { $0.id == copy })?.outcome.result.disposition == .succeeded,
            "The checked Copy to the aliased destination failed")
        try await requireBytes(phase.target("Copy.txt"), expected: phase.bytes("Copy.txt"))
        try await waitUntil("Refresh the visible alias after its confirmed Copy") {
            host.locationVisitID == copyVisit && host.displayedEntries.contains(where: { $0.url == destinationAlias.appendingPathComponent("Copy.txt") })
        }

        host.navigate(to: .directory(sourceAlias))
        let movedFile = sourceAlias.appendingPathComponent("Move.txt")
        try await waitUntil("Show the captured source alias before Move") {
            host.location.directoryURL == sourceAlias && host.canApplyDirectoryRefresh && host.displayedEntries.contains(where: { $0.url == movedFile })
        }
        let moveVisit = host.locationVisitID
        guard let move = queue.enqueue(sources: [movedFile], destination: destinationAlias, move: true,
            title: "Generated Move from an alias", origin: host, engine: context.engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The queue refused the generated alias Move") }
        try await waitUntil("Settle the alias Move") { queue.results.contains { $0.id == move } && !queue.hasUnfinishedWork }
        try require(queue.results.first(where: { $0.id == move })?.outcome.result.disposition == .succeeded,
            "The checked Move from the aliased source failed")
        try await requireBytes(phase.target("Move.txt"), expected: phase.bytes("Move.txt"))
        try await waitUntil("Refresh the visible source alias after its confirmed Move") {
            host.locationVisitID == moveVisit && !host.isLoading && !host.displayedEntries.contains(where: { $0.url == movedFile })
        }
        context.state.checks.append("Queued Copy and Move refresh the captured browsed aliases in place with folder monitoring disabled")
    }

    private static func verifyResultFooterVisit(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Transfer completion in the current visit",
            names: ["Away.txt", "Refreshed.txt"], conflicts: [])
        let previousLocation = host.location
        let previousHook = queue.beforeOperationStorageForVerification
        let previousPresenter = host.operationResultPresenter
        let previousStatusObserver = host.queuedTransferStatusPresentedForVerification
        var announced: [UUID] = []
        host.operationResultPresenter = nil
        host.queuedTransferStatusPresentedForVerification = { id, _ in announced.append(id) }
        defer {
            queue.beforeOperationStorageForVerification = previousHook
            host.operationResultPresenter = previousPresenter
            host.queuedTransferStatusPresentedForVerification = previousStatusObserver
            host.navigate(to: previousLocation)
        }
        for (name, refreshesSameVisit) in [("Away.txt", false), ("Refreshed.txt", true)] {
            host.navigate(to: .directory(phase.sourceDirectory))
            try await waitUntil("Open the source visit for the queued completion") { !host.isLoading && host.orderingTask == nil }
            let visit = host.locationVisitID
            let gate = Gate()
            context.state.gates.append(gate)
            queue.beforeOperationStorageForVerification = { _ in await gate.suspend() }
            let job = try admit(context, phase, name, origin: host)
            try await waitUntil("Keep the exact Copy pending while the presentation changes") { gate.entered }
            if refreshesSameVisit { host.loadLocation(preservingVisibleRows: true) }
            else { host.navigate(to: .computer) }
            try await waitUntil("Settle the displayed browser visit") { !host.isLoading && host.orderingTask == nil }
            try require((host.locationVisitID == visit) == refreshesSameVisit, "Unexpected browser visit during the held Copy")
            let caption = host.status.stringValue
            gate.release()
            try await waitUntil("Record the queued Copy after the browser visit change") {
                !queue.hasUnfinishedWork && queue.results.contains { $0.id == job }
            }
            try require(queue.results.first(where: { $0.id == job })?.outcome.result.disposition == .succeeded
                && host.operationHistory.queuedResultID == job && !host.operationResultsButton.isHidden,
                "The completion lost its exact result or Results action")
            if refreshesSameVisit {
                try require(announced == [job], "A listing refresh consumed the current transfer completion notice")
            } else {
                try require(announced.isEmpty && host.status.stringValue == caption && context.window.attachedSheet == nil,
                    "A retired folder visit overwrote the This Mac footer or opened a sheet")
            }
            try await requireBytes(phase.target(name), expected: phase.bytes(name))
        }
        context.state.checks.append("A queued completion keeps its Results action without replacing a newer visit’s footer, and still announces after an in-place refresh")
    }

    private static func verifyClosingWaitingSheetHost(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let options = try await makePhase(context.owned, "Closing options host", names: ["Select.txt"], conflicts: [])
        let independent = try await makePhase(context.owned, "Independent after close", names: ["Copy.txt"], conflicts: [])
        let origin = BrowserViewController(settings: context.settings)
        origin.permitsBackgroundVerification = true
        origin.folderAccess = FolderAccessController(stateDirectory: nil)
        origin.operationResultPresenter = { _ in }
        origin.operationErrorPresenter = { _ in }
        let transient = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 550),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        transient.isReleasedWhenClosed = false
        transient.contentViewController = origin
        let blocking = NSAlert()
        blocking.messageText = "Unrelated generated sheet"
        blocking.addButton(withTitle: "Done")
        blocking.beginSheetModal(for: transient) { _ in }
        defer {
            if transient.attachedSheet === blocking.window { transient.endSheet(blocking.window, returnCode: .abort) }
            transient.orderOut(nil)
        }
        let waiting = try admit(context, options, "Select.txt", origin: origin, chooseMetadata: true)
        try await waitUntil("The closing fixture did not wait behind its unrelated sheet") { queue.state.active?.id == waiting }
        let later = try admit(context, independent, "Copy.txt", origin: host)
        try await waitReady(context, [later])
        try require(transient.attachedSheet === blocking.window, "The waiting transfer replaced another owner's sheet")
        transient.close()
        try await waitUntil("A closed sheet host must release the serial queue") { !queue.hasOutstandingWork }
        guard let stopped = queue.results.first(where: { $0.id == waiting }) else {
            throw UIVerification.Failure(message: "The unconfirmed transfer lost its result")
        }
        try require(!queue.state.isPaused && queue.reviewResult == nil
                    && stopped.outcome.transferIsSettled && stopped.outcome.recordID == nil
                    && stopped.outcome.result.cancellationRequested && stopped.preparationMessage != nil
                    && !FileManager().fileExists(atPath: options.target("Select.txt").path),
                    "A lost confirmation host created recovery, wrote a file, or blocked independent work")
        try await requireBytes(options.source("Select.txt"), expected: options.bytes("Select.txt"))
        try await requireBytes(independent.target("Copy.txt"), expected: independent.bytes("Copy.txt"))
        context.state.checks.append("Closing a window behind an unrelated sheet retires the unconfirmed transfer and allows independent queued work")
    }

    private static func verifyReplacementDuringConflictReview(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let stale = try await makePhase(context.owned, "Changed while reviewing", names: ["Reviewed.txt"], conflicts: ["Reviewed.txt"])
        let independent = try await makePhase(context.owned, "Independent after review", names: ["Later.txt"], conflicts: [])
        let gate = Gate()
        context.state.gates.append(gate)
        host.transferConflictPrompt = { await gate.answer($0) }
        var statusAtRefusal: [UUID: String] = [:]
        host.queuedTransferStatusPresentedForVerification = { statusAtRefusal[$0] = $1 }
        defer { host.queuedTransferStatusPresentedForVerification = nil }
        let reviewedJob = try admit(context, stale, "Reviewed.txt", origin: host)
        try await waitUntil("The checked conflict review did not open") { gate.entered }
        let laterJob = try admit(context, independent, "Later.txt", origin: host)
        try await waitReady(context, [laterJob])
        let retained = stale.destination.deletingLastPathComponent().appendingPathComponent("Original reviewed folder", isDirectory: true)
        try await Task.detached {
            try FileManager().moveItem(at: stale.destination, to: retained)
            try FileManager().createDirectory(at: stale.destination, withIntermediateDirectories: false)
        }.value
        gate.release(resolvingWith: .replace)
        try await waitUntil("The independent job did not finish after conflict review became stale") { !queue.hasOutstandingWork }
        let refused = queue.results.first(where: { $0.id == reviewedJob })?.outcome
        try require(!queue.state.isPaused && queue.reviewResult == nil && refused?.recordID == nil
                    && refused?.transferIsSettled == true
                    && refused?.result.items.contains(where: { $0.status == .failed(.destinationChanged) }) == true
                    && !FileManager().fileExists(atPath: stale.target("Reviewed.txt").path),
                    "Stale conflict review published to another folder or interrupted independent work")
        try await requireBytes(stale.source("Reviewed.txt"), expected: stale.bytes("Reviewed.txt"))
        try await requireBytes(independent.target("Later.txt"), expected: independent.bytes("Later.txt"))
        try require(statusAtRefusal[reviewedJob]?.contains("Destination changed") == true
                    && statusAtRefusal[reviewedJob]?.contains("needs review") == false,
                    "The footer described a definite input refusal as unfinished recovery")
        queue.showResult(reviewedJob, in: host)
        func requireRefusalDetails() throws -> NSWindow {
            guard let sheet = context.window.attachedSheet,
                  let results = descendantsForReview(sheet.contentView ?? NSView()).compactMap({ $0 as? OperationResultsView }).first,
                  let failed = results.resultDescription.result.items.first(where: { $0.status == .failed(.destinationChanged) })
            else { throw UIVerification.Failure(message: "The refused transfer did not retain its Results sheet") }
            try require(results.resultDescription.itemTitle(failed) == "Destination changed"
                        && results.resultDescription.summary.contains("Destination changed"),
                        "The completed refusal lost its checked presentation")
            return sheet
        }
        context.window.endSheet(try requireRefusalDetails(), returnCode: .alertFirstButtonReturn)
        try await waitUntil("The captured results sheet did not close") { context.window.attachedSheet == nil }
        host.showLastOperationResult(nil)
        context.window.endSheet(try requireRefusalDetails(), returnCode: .alertFirstButtonReturn)
        try await waitUntil("The latest results sheet did not close") { context.window.attachedSheet == nil }
        context.state.checks.append("A checked conflict that changed before submission refused its own job and left the independent queue running")
        context.state.checks.append("The footer, captured result and Latest Results explain the checked refusal directly")
    }

    private static func verifyPartialCopy(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let engine = context.engine
        let workspace = context.workspace
        let window = context.window
        let output = context.output
        let state = context.state
            // Deliberately overlapping generated namespaces: replacing the
            // first destination retains the original folder, then invalidates
            // the second source's captured parent. This produces a real partial
            // result deterministically, without timing or a synthetic result.
            let partial = try await makePhase(owned, "Overlapping partial", names: ["Later.txt"], conflicts: [])
            let sourceContainer = partial.sourceDirectory.appendingPathComponent("Container", isDirectory: true)
            let oldContainer = partial.destination.appendingPathComponent("Container", isDirectory: true)
            let nestedName = "Second.txt"
            let originalBytes = Data("Generated original subtree".utf8)
            let replacementBytes = Data("Generated replacement subtree".utf8)
            try await Task.detached {
                try FileManager().createDirectory(at: sourceContainer, withIntermediateDirectories: false)
                try FileManager().createDirectory(at: oldContainer, withIntermediateDirectories: false)
                try replacementBytes.write(to: sourceContainer.appendingPathComponent(nestedName), options: .withoutOverwriting)
                try originalBytes.write(to: oldContainer.appendingPathComponent(nestedName), options: .withoutOverwriting)
            }.value
            try require(workspace.splitActive(at: .trailing), "Partial review could not create its disposable origin pane")
            let partialOrigin = workspace.activeBrowser
            partialOrigin.permitsBackgroundVerification = true
            partialOrigin.operationResultPresenter = nil
            partialOrigin.transferConflictPrompt = { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .replace) }) }
            guard let partialJob = queue.enqueue(sources: [sourceContainer, oldContainer.appendingPathComponent(nestedName)],
                destination: partial.destination, move: false, title: "Generated overlapping partial Copy", origin: partialOrigin,
                engine: engine, metadataPolicy: .strict) else {
                throw UIVerification.Failure(message: "Partial review fixture admission was refused")
            }
            try await waitUntil("Overlapping partial Copy did not reach protected review") { queue.state.active == nil && queue.reviewResultID == partialJob }
            guard let partialResult = queue.reviewResult else { throw UIVerification.Failure(message: "Partial result was not retained") }
            try require(partialResult.outcome.result.disposition == .partial
                        && !partialResult.outcome.result.cancellationRequested && partialResult.outcome.recordID != nil
                        && partialResult.outcome.result.items.contains { $0.source == sourceContainer && $0.status == .succeeded }
                        && partialResult.outcome.result.items.contains { $0.source == oldContainer.appendingPathComponent(nestedName) && $0.status == .failed(.sourceChanged) }
                        && window.attachedSheet == nil && !FileManager().fileExists(atPath: partial.target(nestedName).path),
                        "Real partial Copy hid its failure, opened Results automatically or published the invalidated source")
            guard let displaced = partialResult.outcome.result.items.flatMap(\.recoveryURLs).first(where: {
                $0.lastPathComponent == "displaced" && $0.deletingLastPathComponent().deletingLastPathComponent() == partial.destination
            }) else { throw UIVerification.Failure(message: "Partial Copy did not expose its generated retained original") }
            try await requireBytes(displaced.appendingPathComponent(nestedName), expected: originalBytes)
            try await requireBytes(sourceContainer.appendingPathComponent(nestedName), expected: replacementBytes)
            try await requireBytes(oldContainer.appendingPathComponent(nestedName), expected: replacementBytes)
            try require(workspace.closeLastTab(in: partialOrigin) && partialOrigin.isBrowserSuspended
                        && workspace.activeBrowser === host && queue.reviewResultID == partialJob,
                        "Retiring the partial transfer's origin lost or changed its pinned review")
            let afterPartial = try admit(context, partial, "Later.txt", origin: host)
            try await waitReady(context, [afterPartial])
            try openAttentionCard(queue, id: partialJob, browser: host, reviewEnabled: true)
            try await UIVerification.snapshot(window, to: output.appendingPathComponent("queue-attention-partial.png"))
            host.transferQueueDetails.onClose?()
            try await verifyPausedSheet(queue, id: partialJob, browser: host)
            try require(queue.state.waiting.map(\.id) == [afterPartial] && queue.resume(), "Partial review could not explicitly resume only later work")
            try await waitUntil("Later work did not finish after partial review") { !queue.hasOutstandingWork }
            host.validateNavigationButtons()
            try require(queue.reviewResultID == nil && host.operationResultsButton.title == "Results"
                        && queue.results.first(where: { $0.id == partialJob })?.outcome.recordID == partialResult.outcome.recordID
                        && !FileManager().fileExists(atPath: partial.target(nestedName).path),
                        "Resume retained stale attention or retried/discarded the protected partial job")
            try await requireBytes(partial.target("Later.txt"), expected: partial.bytes("Later.txt"))
            state.checks.append("Real overlapping-namespace partial Copy stays quiet, retains both trees and its exact recovery record across origin-pane closure; explicit Resume starts only later work and clears attention")
    }

    private static func beginAdmissionReview(_ context: RunContext, host: BrowserViewController) async throws -> AdmissionReviewPhase {
        let queue = context.queue
        let owned = context.owned
        let settings = context.settings
        let engine = context.engine
        let window = context.window
        let output = context.output
        let state = context.state
            let review = try await makePhase(owned, "Admission review", names: ["Hold.txt", "After review.txt", "After newer review.txt"], conflicts: ["Hold.txt"])
            let reviewGate = Gate(); state.gates.append(reviewGate)
            host.transferConflictPrompt = { await reviewGate.answer($0) }
            let cleanActive = try admit(context, review, "Hold.txt", origin: host)
            try await waitUntil("Admission-review hold prompt") { reviewGate.entered }
            let vanished = try admit(context, review, "Vanished.txt", origin: host)
            let protected = try admit(context, review, "Protected.txt", origin: host, admissionFailure: .protectedLocation)
            let unreadable = try admit(context, review, "Unreadable.txt", origin: host, admissionFailure: .ioFailure)
            try await waitUntil("Input refusals did not settle alongside an active job") {
                queue.results.contains { $0.id == vanished && $0.outcome.transferIsSettled
                    && $0.outcome.result.items.contains { $0.status == .failed(.notFound) } }
                    && queue.results.contains { $0.id == protected && $0.outcome.transferIsSettled
                        && $0.outcome.result.items.contains { $0.status == .failed(.protectedLocation) } }
                    && queue.results.contains { $0.id == unreadable && $0.outcome.transferIsSettled
                        && $0.resultDescription.canStayInFooter
                        && $0.resultDescription.summary.contains("Couldn’t prepare this transfer")
                        && $0.outcome.recordID == nil && $0.outcome.result.items.contains { $0.status == .failed(.ioFailure) } }
            }
            try require(!queue.state.isPaused && queue.reviewResult == nil && queue.state.active?.id == cleanActive,
                        "A refused selection interrupted the active job or pinned a queue review")
            state.checks.append("Missing, protected and unreadable selections report their own refusal while existing work stays active")
            let missing = try admit(context, review, "Missing.txt", origin: host, admissionFailure: .recoveryUncertain)
            let afterReview = try admit(context, review, "After review.txt", origin: host)
            try await waitUntil("Later admission failure did not pause active queue") {
                queue.state.isPaused && queue.reviewResultID == missing && queue.state.active?.id == cleanActive
            }
            try await waitReady(context, [afterReview])
            try require(window.attachedSheet == nil,
                        "An admission failure interrupted the active transfer with an automatic Results sheet")
            try openAttentionCard(queue, id: missing, browser: host, reviewEnabled: false)
            try require(queue.state.active?.id == cleanActive
                        && queue.presentation?.queueSummary?.contains("Needs attention") == true,
                        "Inspecting attention changed the active job or hid the paused cause from progress")
            try await UIVerification.snapshot(window, to: output.appendingPathComponent("queue-attention-active.png"))
            host.transferQueueDetails.onClose?()
            do {
                // The generic presenter seam suppresses native sheets. Exercise
                // the actual completion→presentation path for this ordering.
                let previousPresenter = host.operationResultPresenter
                let previousStatusObserver = host.queuedTransferStatusPresentedForVerification
                defer {
                    host.operationResultPresenter = previousPresenter
                    host.queuedTransferStatusPresentedForVerification = previousStatusObserver
                }
                // Listing refresh may restore the item count before idle is
                // observed. Capture the real completion message at delivery;
                // this observer neither suppresses nor replaces presentation.
                var completionStatus: String?
                host.queuedTransferStatusPresentedForVerification = { id, text in
                    if id == cleanActive { completionStatus = text }
                }
                host.operationResultPresenter = nil
                reviewGate.release()
                try await waitUntil("Earlier clean job did not drain after admission failure") { queue.state.active == nil }
                try require(window.attachedSheet == nil,
                            "A successful queued transfer automatically reopened the older pinned review")
                guard let completed = queue.results.first(where: { $0.id == cleanActive }) else {
                    throw UIVerification.Failure(message: "Clean completion result disappeared before status inspection")
                }
                let completionSummary = OperationResultDescription(result: completed.outcome.result).summary
                let showsLatest = completionStatus?.hasPrefix("Latest transfer: \(completionSummary)") == true
                let showsAttention = completionStatus?.contains("Another transfer needs attention") == true
                try require(showsLatest && showsAttention
                            && host.lastOperationResult?.disposition == .failed,
                            "Completion status confused the latest transfer with another job's pinned review: "
                                + "latest=\(showsLatest); attention=\(showsAttention); "
                                + "pinned=\(String(describing: host.lastOperationResult?.disposition)); "
                                + "statusDelivered=\(completionStatus != nil)")
            }
            try require(queue.state.isPaused && queue.reviewResultID == missing && queue.pausedSummary.contains("Missing.txt")
                        && queue.results.first(where: { $0.id == cleanActive })?.outcome.result.disposition == .succeeded
                        && queue.state.waiting.map(\.id) == [afterReview],
                        "An earlier active success hid the later admission failure requiring review")
            host.refreshStatus()
            try require(host.operationResultsButton.title == "Needs attention" && !host.operationResultsButton.isHidden,
                        "A normal listing refresh cleared pinned transfer attention")
            try verifyAttentionInEmptyWindow(queue, id: missing, settings: settings, engine: engine)
            try verifyInspector(queue, waiting: afterReview, review: missing, continuation: cleanActive)
            try require(!queue.results.contains { $0.id == unreadable }, "Clear Finished kept a settled preparation refusal")
            state.checks.append("Clear Finished removes settled result cards without changing waiting work or the current review")
        return AdmissionReviewPhase(phase: review, missing: missing)
    }

    private static func finishAdmissionReview(_ context: RunContext, host: BrowserViewController, admission: AdmissionReviewPhase, oldQueueInspector: TransferQueueInspectionView) async throws -> Void {
        let queue = context.queue
        let window = context.window
        let state = context.state
        let review = admission.phase, missing = admission.missing
            let exclusive = UUID()
            try require(context.coordinator.begin(owner: exclusive) && !queue.resume(),
                        "Paused queue did not serialize exclusive recovery ownership")
            queue.showResult(missing, in: host)
            try require(window.attachedSheet == nil, "Queue results opened during exclusive ownership")
            context.coordinator.finish(owner: exclusive)
            try require(queue.state.isPaused && queue.state.active == nil, "Exclusive completion silently resumed queued writes")
            oldQueueInspector.onPauseOrResume = host.transferQueueDetails.onPauseOrResume
            oldQueueInspector.update(queue)
            guard let oldQueueResume = descendantsForReview(oldQueueInspector).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Resume Queue" }) else {
                throw UIVerification.Failure(message: "Captured review A inspector has no native Resume Queue control")
            }
            try openAttentionReview(queue, id: missing, browser: host)
            guard let reviewSheet = window.attachedSheet else {
                throw UIVerification.Failure(message: "Paused queue review did not open its native result sheet")
            }
            func reviewButtons(_ view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { reviewButtons($0) }
            }
            let reviewActions = reviewSheet.contentView.map { reviewButtons($0) } ?? []
            let hasResume = reviewActions.contains { $0.title == "Resume Queue" && $0.isEnabled }
            let hasLocations = ["Reveal Source", "Reveal Destination"].allSatisfy { title in
                reviewActions.contains { $0.title == title && $0.isEnabled }
            }
            try require(hasResume && hasLocations,
                        "Paused queue review results have no reachable Resume Queue and source/destination actions")
            let resultViews = reviewSheet.contentView.map { descendantsForReview($0) } ?? []
            try require(resultViews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("Missing.txt") }
                        && !reviewActions.contains { $0.title == "Continue Remaining" || $0.title == "Open Recovery" },
                        "Admission-review Results lost its captured job context or offered ungranted continuation/recovery")
            // Simulate another window's explicit Resume while review A's sheet
            // remains open, then a newer admission failure requiring review B.
            try require(queue.resume(), "Another host could not explicitly resume the reviewed queue")
            try await waitUntil("Earlier reviewed waiting job did not finish") { !queue.hasOutstandingWork }
            let newerMissing = try admit(context, review, "Missing newer.txt", origin: host, admissionFailure: .recoveryUncertain)
            let afterNewerReview = try admit(context, review, "After newer review.txt", origin: host)
            try await waitUntil("Newer review failure did not become the pinned cause") { queue.reviewResultID == newerMissing && queue.state.active == nil }
            try await waitReady(context, [afterNewerReview])
            oldQueueResume.performClick(nil)
            try require(queue.state.isPaused && queue.reviewResultID == newerMissing
                        && queue.state.waiting.map(\.id) == [afterNewerReview],
                        "An obsolete review A Queue card resumed or dismissed newer review B")
            var oldActionReturned = false
            guard let oldResultView = resultViews.compactMap({ $0 as? OperationResultsView }).first else {
                throw UIVerification.Failure(message: "Older native review result view is unavailable")
            }
            oldResultView.resultActionFinishedForVerification = { oldActionReturned = true }
            reviewActions.first { $0.title == "Resume Queue" }?.performClick(nil)
            try await waitUntil("Older native result action did not finish") { window.attachedSheet == nil && oldActionReturned }
            try require(queue.state.isPaused && queue.reviewResultID == newerMissing
                        && queue.state.waiting.map(\.id) == [afterNewerReview]
                        && !FileManager().fileExists(atPath: review.target("After newer review.txt").path),
                        "An obsolete review A Results action resumed or dismissed newer review B")
            try openAttentionReview(queue, id: newerMissing, browser: host)
            guard let newerSheet = window.attachedSheet,
                  let newerResume = descendantsForReview(newerSheet.contentView ?? NSView()).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Resume Queue" }) else {
                throw UIVerification.Failure(message: "Newer paused review has no explicit Resume Queue action")
            }
            newerResume.performClick(nil)
            try await waitUntil("Reviewed admission queue did not settle") { !queue.hasOutstandingWork }
            try require(!queue.state.isPaused && queue.results.first(where: { $0.id == missing })?.outcome.result.disposition == .failed
                        && !FileManager().fileExists(atPath: review.target("Missing.txt").path),
                        "Resume Queue changed or retried the reviewed admission failure")
            try await requireBytes(review.target("After review.txt"), expected: review.bytes("After review.txt"))
            try await requireBytes(review.target("After newer review.txt"), expected: review.bytes("After newer review.txt"))
            host.transferConflictPrompt = nil
            state.checks.append("Admission failure while another job runs remains pinned after older success; compact inspector routes review actions, and an obsolete review A sheet cannot resume newer review B")
            try await verifyFinishedResultDismissal(context, host: host, id: afterNewerReview)
            try await verifyVisibleResultDismissal(context, host: host)
    }

    private static func verifyFinishedResultDismissal(_ context: RunContext, host: BrowserViewController, id: UUID) async throws {
        let queue = context.queue
        guard let result = queue.results.first(where: { $0.id == id && $0.canClear }),
              let recordID = result.outcome.recordID,
              host.operationHistory.queuedResultID == id, host.lastRecoveryRecordID == recordID,
              queue.reviewResultID == nil else {
            throw UIVerification.Failure(message: "The finished transfer did not record an exact result and Undo location")
        }
        let peer = BrowserViewController(settings: context.settings)
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = context.engine
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isRestorable = false
        window.browser = peer; window.contentViewController = peer
        defer { peer.suspendBrowser(); window.orderOut(nil); window.close() }
        peer.presentQueuedTransferResult(id)
        let unrelated = BrowserViewController(settings: context.settings)
        unrelated.operationHistory.setQueuedResult(result.outcome.result, id: id)
        // A later direct operation can have identical outcomes. Its assignment
        // must detach the old queue ID before a different window clears it.
        unrelated.lastOperationResult = result.outcome.result
        try require(!host.operationResultsButton.isHidden && !peer.operationResultsButton.isHidden,
                    "The same queued result did not appear in both window footers")
        queue.pause()
        try require(queue.state.isPaused && !queue.hasOutstandingWork && queue.canInspect && queue.presentation == nil,
                    "Pausing an empty queue kept a progress message or hid its finished results")
        try require(queue.resume(), "The idle queue could not resume")
        host.showTransferQueue(nil)
        defer { host.transferQueueDetails.onClose?() }
        guard let clear = descendantsForReview(host.transferQueueDetails).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "Clear Finished" && !$0.isHidden }) else {
            throw UIVerification.Failure(message: "The queue did not offer Clear Finished for the settled result")
        }
        clear.performClick(nil)
        try await waitUntil("Clearing the result left its footer in either window") {
            host.operationResultsButton.isHidden && peer.operationResultsButton.isHidden
        }
        try require(host.lastOperationResult == nil && peer.lastOperationResult == nil
                    && unrelated.lastOperationResult != nil && unrelated.operationHistory.queuedResultID == nil
                    && host.lastRecoveryRecordID == recordID && peer.lastRecoveryRecordID == recordID,
                    "Clear Finished replaced an unrelated result or reset its Undo context")
        let history = try await context.engine.inspectExistingHistory()
        try require(history.records.contains { $0.id == recordID && $0.canUndo },
                    "Clear Finished removed the transfer’s durable Undo record")
        context.state.checks.append("Clear Finished dismisses matching result footers across windows and preserves unrelated results and durable Undo")
    }

    private static func verifyVisibleResultDismissal(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Dismiss visible finished", names: ["First.txt", "Second.txt", "Third.txt", "Fourth.txt"], conflicts: [])
        func enqueue(_ name: String) throws -> UUID {
            guard let id = queue.enqueue(sources: [phase.source(name)], destination: phase.destination, move: false,
                title: name, origin: host, engine: context.engine, metadataPolicy: .strict) else {
                throw UIVerification.Failure(message: "Could not enqueue a generated copy for finished result dismissal")
            }
            return id
        }

        let first = try enqueue("First.txt")
        try await waitUntil("First finished result settled") { !queue.hasOutstandingWork && queue.results.contains { $0.id == first } }
        let inspector = TransferQueueInspectionView(frame: NSRect(origin: .zero, size: OperationProgressDetailsView.cardSize))
        let window = NSWindow(contentRect: inspector.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = inspector
        defer { window.orderOut(nil); window.close() }
        inspector.onClearFinished = { [weak queue] ids in queue?.clearFinishedResults(ids) }
        inspector.update(queue)
        inspector.layoutSubtreeIfNeeded()
        guard let clear = descendantsForReview(inspector).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "Clear Finished" && !$0.isHidden }) else {
            throw UIVerification.Failure(message: "The visible queue snapshot did not offer Clear Finished")
        }
        let second = try enqueue("Second.txt")
        try await waitUntil("New result finished beyond the visible snapshot") { !queue.hasOutstandingWork && queue.results.contains { $0.id == second } }
        guard let newestRecord = queue.results.first(where: { $0.id == second })?.outcome.recordID else {
            throw UIVerification.Failure(message: "The newer transfer did not leave its own Undo record")
        }
        try require(!inspector.rowIDsForVerification.contains(second), "The held queue snapshot unexpectedly rendered the newer result")
        clear.performClick(nil)
        try require(!queue.results.contains { $0.id == first } && queue.results.contains { $0.id == second }
            && host.operationHistory.queuedResultID == second, "Clear Finished dismissed a result the inspector had not shown")

        let third = try enqueue("Third.txt"), fourth = try enqueue("Fourth.txt")
        try await waitUntil("Two more clearable results settled") {
            !queue.hasOutstandingWork && [third, fourth].allSatisfy { id in queue.results.contains { $0.id == id } }
        }
        inspector.update(queue)
        let table = inspector.tableForVerification
        guard let secondRow = inspector.rowIDsForVerification.firstIndex(of: second),
              let thirdRow = inspector.rowIDsForVerification.firstIndex(of: third),
              let fourthRow = inspector.rowIDsForVerification.firstIndex(of: fourth) else {
            throw UIVerification.Failure(message: "Three generated finished rows were missing")
        }
        let selection = IndexSet([secondRow, thirdRow])
        func dismissItem(row: Int, title: String) throws -> NSMenuItem {
            guard let item = inspector.menuForVerification(row: row)?.item(withTitle: title) else {
                throw UIVerification.Failure(message: "The selected finished results did not offer dismissal")
            }
            return item
        }
        func invoke(_ item: NSMenuItem) {
            if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        }
        table.selectRowIndexes(selection, byExtendingSelection: false)
        let staleMenu = try dismissItem(row: secondRow, title: "Dismiss 2 Results")
        table.selectRowIndexes(IndexSet(integer: fourthRow), byExtendingSelection: false)
        invoke(staleMenu)
        try require([second, third, fourth].allSatisfy { id in queue.results.contains { $0.id == id } },
            "An older multi-result menu dismissed files from the new selection")
        table.selectRowIndexes(selection, byExtendingSelection: false)
        invoke(try dismissItem(row: secondRow, title: "Dismiss 2 Results"))
        try require(!queue.results.contains { $0.id == second || $0.id == third }
            && queue.results.contains { $0.id == fourth } && host.operationHistory.queuedResultID == fourth,
            "Dismissing selected results did not preserve the unrelated result")
        table.selectRowIndexes(IndexSet(integer: fourthRow), byExtendingSelection: false)
        invoke(try dismissItem(row: fourthRow, title: "Dismiss Result"))
        try require(!queue.results.contains { $0.id == fourth }, "Single-result dismissal did not clear the selected row")

        let history = try await context.engine.inspectExistingHistory(limit: 10)
        try require(history.records.contains { $0.id == newestRecord && $0.canUndo }, "Dismissal altered durable Undo")
        for name in ["First.txt", "Second.txt", "Third.txt", "Fourth.txt"] {
            try await requireBytes(phase.target(name), expected: phase.bytes(name))
        }
        context.state.checks.append("Clear Finished stays bound to visible rows, and the native menu dismisses only the selected finished results while preserving files and Undo")
    }

    private static func verifyGuardedResultActions(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let engine = context.engine
        let window = context.window
        let state = context.state
            let remaining = try await makePhase(owned, "Guarded result actions",
                names: ["Completed.txt", "Remaining.txt", "Later.txt", "Independent.txt"], conflicts: ["Remaining.txt"])
            host.transferConflictPrompt = { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .skip) }) }
            guard let remainingJob = queue.enqueue(sources: [remaining.source("Completed.txt"), remaining.source("Remaining.txt")],
                destination: remaining.destination, move: false, title: "Generated remaining-work review", origin: host,
                engine: engine, metadataPolicy: .strict) else {
                throw UIVerification.Failure(message: "Remaining-work fixture admission was refused")
            }
            try await waitUntil("Remaining-work fixture did not finish") { !queue.hasOutstandingWork }
            guard let remainingResult = queue.results.first(where: { $0.id == remainingJob }),
                  let remainingToken = remainingResult.outcome.continuation,
                  let remainingRecord = remainingResult.outcome.recordID else {
                throw UIVerification.Failure(message: "Real skipped transfer lost its guarded continuation or recovery record")
            }
            queue.pause()
            let laterRemaining = try admit(context, remaining, "Later.txt", origin: host)
            try await waitReady(context, [laterRemaining])
            var continuationPromptCanceled = false
            host.transferConflictPrompt = { _ in continuationPromptCanceled = true; return nil }
            queue.showResult(remainingJob, in: host)
            guard let remainingSheet = window.attachedSheet else { throw UIVerification.Failure(message: "Guarded continuation Results missing") }
            let remainingButtons = descendantsForReview(remainingSheet.contentView ?? NSView()).compactMap { $0 as? NSButton }
            try require(["Continue Remaining", "Open History", "Resume Queue"].allSatisfy { title in
                remainingButtons.contains { $0.title == title && $0.isEnabled }
            }, "Queued Results did not expose distinct guarded continuation, recovery and waiting-only resume actions")
            remainingButtons.first { $0.title == "Continue Remaining" }?.performClick(nil)
            try await waitUntil("Canceled continuation did not drain") {
                window.attachedSheet == nil && host.operationTask == nil
                    && continuationPromptCanceled
            }
            try require(queue.state.isPaused && queue.state.waiting.map(\.id) == [laterRemaining]
                        && host.lastTransferContinuation?.id == remainingToken.id
                        && !FileManager().fileExists(atPath: remaining.target("Later.txt").path),
                        "Canceling guarded continuation resumed waiting work or discarded its original token")
            queue.showResult(remainingJob, in: host)
            guard let recoverySheet = window.attachedSheet,
                  let openRecovery = descendantsForReview(recoverySheet.contentView ?? NSView()).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Open History" }) else {
                throw UIVerification.Failure(message: "Guarded result recovery action missing")
            }
            openRecovery.performClick(nil)
            try await waitUntil("Guarded Results did not close for Recovery") { window.attachedSheet == nil }
            try await waitUntil("Guarded Results did not select its exact Recovery record") {
                host.recoveryWindow?.selectedRecordID == remainingRecord
            }
            try require(host.recoveryWindow?.selectedRecordID == remainingRecord && queue.state.isPaused,
                        "Open Recovery selected unrelated history or resumed waiting jobs")
            host.openOperationRecovery(recordID: UUID())
            await host.recoveryInspectionTask?.value
            let recoveryDetails = host.recoveryWindow?.window?.contentView.map { descendantsForReview($0).compactMap { $0 as? NSTextView } } ?? []
            try require(host.recoveryWindow?.selectedRecordID == nil
                        && recoveryDetails.contains { $0.string.contains("requested operation is unavailable") },
                        "Unavailable requested recovery record silently selected another operation")
            host.recoveryWindow?.close()
            queue.showResult(remainingJob, in: host)
            guard let resumeSheet = window.attachedSheet,
                  let resumeAction = descendantsForReview(resumeSheet.contentView ?? NSView()).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Resume Queue" }) else {
                throw UIVerification.Failure(message: "Guarded result resume action missing")
            }
            resumeAction.performClick(nil)
            try await waitUntil("Waiting-only Resume Queue did not settle") { window.attachedSheet == nil && !queue.hasOutstandingWork }
            try await requireBytes(remaining.target("Completed.txt"), expected: remaining.bytes("Completed.txt"))
            try await requireBytes(remaining.source("Remaining.txt"), expected: remaining.bytes("Remaining.txt"))
            try await requireBytes(remaining.target("Remaining.txt"), expected: Data("Generated existing destination".utf8))
            try await requireBytes(remaining.target("Later.txt"), expected: remaining.bytes("Later.txt"))
            try require(queue.results.first(where: { $0.id == remainingJob })?.outcome.recordID == remainingRecord,
                        "Resume Queue modified the earlier reviewed job")
            try require(queue.results.first(where: { $0.id == remainingJob })?.canClear == false,
                        "A settled result with unclaimed remaining work became clearable")
            queue.pause()
            let independent = try admit(context, remaining, "Independent.txt", origin: host)
            try await waitReady(context, [independent])
            let continuedTarget = remaining.target("Remaining (1).txt")
            let queueRevision = queue.structureRevision
            host.transferConflictPrompt = { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .keepBoth) }) }
            queue.showResult(remainingJob, in: host)
            guard let continueSheet = window.attachedSheet,
                  let continueButton = descendantsForReview(continueSheet.contentView ?? NSView()).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Continue Remaining" && $0.isEnabled }) else {
                throw UIVerification.Failure(message: "An unclaimed remaining-work action disappeared after a cancelled prompt")
            }
            try require(queue.resume(), "An independent window could not resume the waiting transfer")
            try await waitUntil("The newer Copy takes the footer while the older Results sheet remains open") {
                !queue.hasOutstandingWork && host.operationHistory.queuedResultID == independent && window.attachedSheet === continueSheet
            }
            try await requireBytes(remaining.target("Independent.txt"), expected: remaining.bytes("Independent.txt"))
            continueButton.performClick(nil)
            try await waitUntil("Continue Remaining still runs the transfer named in the open Results sheet") {
                window.attachedSheet == nil && host.operationTask == nil
                    && host.lastOperationResult?.items.contains(where: { $0.destination == continuedTarget && $0.status == .succeeded }) == true
            }
            try await requireBytes(continuedTarget, expected: remaining.bytes("Remaining.txt"))
            try await requireBytes(remaining.target("Remaining.txt"), expected: Data("Generated existing destination".utf8))
            try require(queue.structureRevision != queueRevision && queue.results.first(where: { $0.id == remainingJob })?.canClear == true,
                        "Claiming the continuation left the older settled result protected from clearing")
            queue.showResult(remainingJob, in: host)
            guard let oldResults = window.attachedSheet else {
                throw UIVerification.Failure(message: "The completed continuation removed the older result's history route")
            }
            let oldActions = descendantsForReview(oldResults.contentView ?? NSView()).compactMap { $0 as? NSButton }
            try require(!oldActions.contains { $0.title == "Continue Remaining" }
                        && oldActions.contains { $0.title == "Open History" && $0.isEnabled }
                        && !host.canContinueRemainingTransfer,
                        "Reopening an older result resurrected its claimed Continue action or hid History")
            window.endSheet(oldResults, returnCode: .alertFirstButtonReturn)
            try await waitUntil("The older Results did not close") { window.attachedSheet == nil }
            host.showTransferQueue(nil)
            defer { host.transferQueueDetails.onClose?() }
            guard let clear = descendantsForReview(host.transferQueueDetails).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Clear Finished" && !$0.isHidden && $0.isEnabled }) else {
                throw UIVerification.Failure(message: "The queue did not offer Clear Finished after claiming its continuation")
            }
            clear.performClick(nil)
            let afterClear = try await engine.inspectExistingHistory()
            try require(!queue.results.contains { $0.id == remainingJob }
                        && afterClear.records.contains { $0.id == remainingRecord && $0.canUndo },
                        "Clearing the older settled result changed its durable Undo record")
            host.transferConflictPrompt = nil
            state.checks.append("A cancelled prompt preserves Continue Remaining. A newer footer result cannot displace the exact transfer in an open Results sheet. Continuing retires its old action while History keeps Undo.")
    }

    private static func verifyChangedContinuation(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue, window = context.window
        let phase = try await makePhase(context.owned, "Replaced remaining Copy", names: ["Complete.txt", "Changed.txt"],
            conflicts: ["Changed.txt"])
        defer { host.transferConflictPrompt = nil }
        host.transferConflictPrompt = { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .skip) }) }
        guard let job = queue.enqueue(sources: ["Complete.txt", "Changed.txt"].map(phase.source),
            destination: phase.destination, move: false, title: "Generated outdated Continue Remaining", origin: host,
            engine: context.engine, metadataPolicy: .strict) else {
            throw UIVerification.Failure(message: "The generated partial Copy was refused")
        }
        try await waitUntil("The generated partial Copy did not finish") { !queue.hasOutstandingWork }
        guard let result = queue.results.first(where: { $0.id == job }),
              let token = result.availableContinuation, let record = result.outcome.recordID else {
            throw UIVerification.Failure(message: "The generated partial Copy lost its Continue or History")
        }
        let retained = phase.sourceDirectory.appendingPathComponent("Retained original")
        try await Task.detached {
            try FileManager().moveItem(at: phase.source("Changed.txt"), to: retained)
            try phase.bytes("Changed.txt").write(to: phase.source("Changed.txt"), options: .withoutOverwriting)
        }.value
        var askedAgain = false
        host.transferConflictPrompt = { _ in askedAgain = true; return nil }
        queue.showResult(job, in: host)
        guard let sheet = window.attachedSheet,
              let action = descendantsForReview(sheet.contentView ?? NSView()).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Continue Remaining" && $0.isEnabled }) else {
            throw UIVerification.Failure(message: "The queued result did not expose its prior Continue attempt")
        }
        action.performClick(nil)
        try await waitUntil("Retire the stale Continue with a footer message") {
            window.attachedSheet == nil && host.operationTask == nil
                && host.status.stringValue.contains("Start a new Copy or Move")
        }
        try require(!askedAgain && !token.isUnclaimed && queue.reviewResult == nil && !queue.state.isPaused
            && queue.results.first(where: { $0.id == job })?.canClear == true && host.lastRecoveryRecordID == record,
            "A definitively changed remaining source kept a queue hold, presented a prompt, or hid the earlier Undo")
        queue.showResult(job, in: host)
        guard let reopened = window.attachedSheet else { throw UIVerification.Failure(message: "The prior result was removed") }
        let actions = descendantsForReview(reopened.contentView ?? NSView()).compactMap { $0 as? NSButton }
        try require(actions.contains { $0.title == "Open History" && $0.isEnabled }
                    && !actions.contains { $0.title == "Continue Remaining" },
                    "Reopening a settled result restored the invalidated Continue action")
        window.endSheet(reopened, returnCode: .alertFirstButtonReturn)
        try await waitUntil("Close the settled partial Copy result") { window.attachedSheet == nil }
        host.showTransferQueue(nil)
        defer { host.transferQueueDetails.onClose?() }
        let clear = descendantsForReview(host.transferQueueDetails).compactMap { $0 as? NSButton }
            .first { $0.title == "Clear Finished" && !$0.isHidden && $0.isEnabled }
        try require(clear != nil, "The reviewed settled result prevented Clear Finished")
        clear?.performClick(nil)
        let history = try await context.engine.inspectExistingHistory()
        try require(!queue.results.contains { $0.id == job } && history.records.contains { $0.id == record && $0.canUndo },
                    "Clearing the settled card removed its durable Undo")
        try await requireBytes(retained, expected: phase.bytes("Changed.txt"))
        try await requireBytes(phase.source("Changed.txt"), expected: phase.bytes("Changed.txt"))
        try await requireBytes(phase.target("Changed.txt"), expected: Data("Generated existing destination".utf8))
        try await requireBytes(phase.target("Complete.txt"), expected: phase.bytes("Complete.txt"))
        context.state.checks.append("A changed remaining object retires Continue in Queue Results without a modal, and Clear Finished preserves its earlier Undo")
    }

    private static func verifyUndoRetiresContinuation(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue, window = context.window
        let phase = try await makePhase(context.owned, "Undo updates Continue", names: ["Published.txt", "Skipped.txt", "Independent.txt"],
            conflicts: ["Skipped.txt"])
        defer { host.transferConflictPrompt = nil; host.recoveryWindow?.close() }
        host.transferConflictPrompt = { conflicts in Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, .skip) }) }
        guard let partial = queue.enqueue(sources: ["Published.txt", "Skipped.txt"].map(phase.source), destination: phase.destination,
            move: false, title: "Generated Copy with remaining work", origin: host, engine: context.engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "Couldn’t admit the dependent Copy") }
        try await waitUntil("Finish the Copy with a skipped item") { !queue.hasOutstandingWork }
        guard let result = queue.results.first(where: { $0.id == partial }),
              let continued = result.availableContinuation, let recordID = result.outcome.recordID else {
            throw UIVerification.Failure(message: "The dependent Copy lost its remaining work or History")
        }
        let independent = try admit(context, phase, "Independent.txt", origin: host)
        try await waitUntil("Finish the unrelated Copy") { !queue.hasOutstandingWork }
        guard let separateID = queue.results.first(where: { $0.id == independent })?.outcome.recordID else {
            throw UIVerification.Failure(message: "The independent Copy lost its History")
        }
        func undoButton(for id: UUID) -> NSButton? {
            guard host.recoveryWindow?.selectedRecordID == id,
                  let view = host.recoveryWindow?.window?.contentView else { return nil }
            return descendantsForReview(view).compactMap { $0 as? NSButton }
                .first { $0.title == "Undo Selected" && $0.isEnabled }
        }
        func undoInHistory(_ id: UUID, stoppingBeforeWorker: Bool = false) async throws {
            host.openOperationRecovery(recordID: id)
            try await waitUntil("Show ordinary Undo for the exact History record") { undoButton(for: id) != nil }
            if stoppingBeforeWorker {
                let gate = Gate()
                context.state.gates.append(gate)
                let presenter = host.operationResultPresenter
                host.operationResultPresenter = nil
                host.beforeOrdinaryUndoWorkerForVerification = { await gate.suspend() }
                defer {
                    gate.release()
                    host.beforeOrdinaryUndoWorkerForVerification = nil
                    host.operationResultPresenter = presenter
                    host.recoveryWindow?.close()
                }
                let visit = host.sessionID
                undoButton(for: id)?.performClick(nil)
                try await waitUntil("Ordinary Undo reaches its worker handoff") { gate.entered }
                host.cancelFileOperation(nil)
                gate.release()
                try await waitUntil("Stop ordinary Undo before its worker starts") {
                    !host.hasExclusiveBrowserOperation && host.recoveryInspectionTask == nil
                }
                try require(host.lastOperationResult?.disposition == .cancelled && host.operationHistory.transferIsSettled
                            && host.status.stringValue == "Stopped before changing files." && window.attachedSheet == nil
                            && host.sessionID == visit,
                    "Stop before ordinary Undo opened a result, lost its status, or reloaded the folder")
                try require(host.recoveryRecords.contains { $0.id == id && $0.state == "committed" && $0.canUndo },
                    "Stop before ordinary Undo removed the original History action")
                return
            }
            undoButton(for: id)?.performClick(nil)
            try await waitUntil("Settle ordinary Undo for the selected record") {
                host.recoveryRecords.contains { $0.id == id && $0.state == "undone" } && !host.hasExclusiveBrowserOperation
            }
            host.recoveryWindow?.close()
        }
        try await undoInHistory(separateID)
        try require(continued.isUnclaimed && queue.results.first(where: { $0.id == partial })?.availableContinuation?.id == continued.id,
                    "Undo of an unrelated Copy retired Continue Remaining")
        try await undoInHistory(recordID, stoppingBeforeWorker: true)
        try require(continued.isUnclaimed && queue.results.first(where: { $0.id == partial })?.availableContinuation?.id == continued.id,
                    "Stop before the inverse worker retired Continue Remaining")
        try await requireBytes(phase.target("Published.txt"), expected: phase.bytes("Published.txt"))
        context.state.checks.append("Stop before the ordinary Undo worker keeps the original files and Undo and stays in the footer")
        do {
            let previousLocation = host.location
            let presenter = host.operationResultPresenter
            host.operationResultPresenter = nil
            defer {
                host.cloudAvailabilityFolder = nil
                host.recoveryWindow?.close()
                host.operationResultPresenter = presenter
                host.navigate(to: previousLocation)
            }
            host.navigate(to: .directory(phase.destination))
            try await waitUntil("Open the locally generated folder chosen for cloud browsing") {
                host.location.directoryURL == phase.destination && !host.isLoading
            }
            host.cloudAvailabilityFolder = .init(tab: host.activeID, url: phase.destination, observation: nil, iCloudTextFolder: nil)
            let visit = host.sessionID
            host.openOperationRecovery(recordID: recordID)
            try await waitUntil("Show the ordinary Undo from before the folder was chosen") { undoButton(for: recordID) != nil }
            undoButton(for: recordID)?.performClick(nil)
            try await waitUntil("Settle the cloud folder refusal in the footer") {
                !host.hasExclusiveBrowserOperation && host.recoveryInspectionTask == nil
                    && host.lastOperationResult?.items.contains { $0.status == .failed(.cloudOperationUnsupported) } == true
            }
            try require(host.operationHistory.transferIsSettled && window.attachedSheet == nil && host.sessionID == visit
                && host.status.stringValue.contains("Cloud location")
                && host.recoveryRecords.contains { $0.id == recordID && $0.state == "committed" && $0.canUndo }
                && continued.isUnclaimed, "The cloud refusal changed History, opened a sheet or reloaded the folder")
            try await requireBytes(phase.target("Published.txt"), expected: phase.bytes("Published.txt"))
            context.state.checks.append("A newly chosen cloud folder refuses ordinary Undo in the footer and keeps the original History")
        }
        try await waitUntil("Restore the earlier local browser visit") { !host.isLoading }
        try await undoInHistory(recordID)
        try require(!continued.isUnclaimed && queue.results.first(where: { $0.id == partial })?.canClear == true,
                    "Undo of the checked dependency left an obsolete Continue Remaining action")
        queue.showResult(partial, in: host)
        guard let sheet = window.attachedSheet else { throw UIVerification.Failure(message: "The earlier Copy result went missing") }
        let actions = descendantsForReview(sheet.contentView ?? NSView()).compactMap { $0 as? NSButton }
        try require(!actions.contains { $0.title == "Continue Remaining" } && actions.contains { $0.title == "Open History" && $0.isEnabled },
                    "The undone Copy still offered Continue or lost access to History")
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await waitUntil("Close the earlier Copy result") { window.attachedSheet == nil }
        try require(!FileManager.default.fileExists(atPath: phase.target("Independent.txt").path)
                    && !FileManager.default.fileExists(atPath: phase.target("Published.txt").path),
                    "The two selected ordinary Undo operations didn’t reverse their own outputs")
        try await requireBytes(phase.source("Published.txt"), expected: phase.bytes("Published.txt"))
        try await requireBytes(phase.source("Skipped.txt"), expected: phase.bytes("Skipped.txt"))
        try await requireBytes(phase.target("Skipped.txt"), expected: Data("Generated existing destination".utf8))
        context.state.checks.append("Ordinary History Undo retires Continue only for its exact dependency and leaves the earlier result’s History available")
    }

    private static func verifyCapturedPolicies(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let state = context.state
            let policies = try await makePhase(owned, "Captured conflict preferences",
                                               names: ["Automatic copy.txt", "Automatic move.txt", "Following copy.txt"],
                                               conflicts: ["Automatic copy.txt", "Automatic move.txt"])
            queue.pause()
            let originalPreferences = host.settings.conflictPreferences
            var unexpectedPrompts = 0
            var skippedStoragePreparations = 0
            host.transferConflictPrompt = { _ in unexpectedPrompts += 1; return nil }
            defer {
                host.settings.conflictPreferences = originalPreferences
                host.transferConflictPrompt = nil
                queue.beforeOperationStorageForVerification = nil
            }
            host.settings.conflictPreferences = TransferConflictPreferences(files: .keepBoth)
            let automaticCopy = try admit(context, policies, "Automatic copy.txt", origin: host)
            host.settings.conflictPreferences = TransferConflictPreferences(files: .skip)
            let automaticMove = try admit(context, policies, "Automatic move.txt", origin: host, move: true)
            let following = try admit(context, policies, "Following copy.txt", origin: host)
            queue.beforeOperationStorageForVerification = { id in
                guard id == automaticMove else { return }
                skippedStoragePreparations += 1
                throw StateDirectoryPreparationError.unavailable
            }
            host.settings.conflictPreferences = .init() // Waiting jobs must retain their earlier choices.
            try await waitReady(context, [automaticCopy, automaticMove, following])
            try require(queue.resume(), "Captured-policy queue failed to resume")
            try await waitUntil("Captured automatic policies did not settle") {
                !queue.hasOutstandingWork || queue.reviewResultID != nil || (queue.state.isPaused && queue.state.active == nil)
            }
            try require(!queue.hasOutstandingWork && !queue.state.isPaused && unexpectedPrompts == 0,
                        "Automatic nondestructive policies prompted, paused, or used changed Settings")
            guard let skipped = queue.results.first(where: { $0.id == automaticMove }) else {
                throw UIVerification.Failure(message: "The skipped Move did not appear in Results")
            }
            try require(skippedStoragePreparations == 0 && skipped.outcome.transferIsSettled && skipped.outcome.recordID == nil
                && skipped.outcome.continuation != nil
                && skipped.outcome.result.items.map(\.status) == [.skipped], "An all-skipped Move opened operation storage or lost its result")
            try await requireBytes(policies.target("Automatic copy (1).txt"), expected: policies.bytes("Automatic copy.txt"))
            try await requireBytes(policies.target("Automatic copy.txt"), expected: Data("Generated existing destination".utf8))
            try await requireBytes(policies.source("Automatic move.txt"), expected: policies.bytes("Automatic move.txt"))
            try await requireBytes(policies.target("Automatic move.txt"), expected: Data("Generated existing destination".utf8))
            try await requireBytes(policies.target("Following copy.txt"), expected: policies.bytes("Following copy.txt"))
            state.checks.append("Queued Keep Both and Skip retain captured settings. All Skip avoids writable storage, keeps both originals and Continue Remaining, and advances the next job")
    }

    private static func verifyWorkerEntryRefusal(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Unavailable transfer worker", names: ["Blocked.txt", "Later.txt"], conflicts: [])
        let gate = FileActivityGate()
        let engine = RecoverableFileOperations(journalDirectory: context.owned.appendingPathComponent("refused-worker-journal"),
            activity: {
                do { return try gate.begin() }
                catch { throw FileOperationFailure.unavailable }
            })
        var admission: FileActivityGate.DrainToken?
        defer {
            queue.beforeOperationStorageForVerification = nil
            if let admission { gate.reopen(admission) }
        }
        queue.pause()
        guard let blocked = queue.enqueue(sources: [phase.source("Blocked.txt")], destination: phase.destination,
            move: false, title: "Generated transfer from unavailable worker", origin: host, engine: engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The generated worker refusal did not reserve a transfer") }
        let later = try admit(context, phase, "Later.txt", origin: host)
        try await waitReady(context, [blocked, later])
        queue.beforeOperationStorageForVerification = { id in
            if id == blocked { admission = gate.closeAdmission() }
        }
        try require(queue.resume(), "Begin the checked worker-admission refusal")
        try await waitUntil("Classify refusal at the mutation worker entry") { queue.results.contains { $0.id == blocked } }
        guard let refused = queue.results.first(where: { $0.id == blocked }) else {
            throw UIVerification.Failure(message: "Missing the refused transfer result")
        }
        try require(admission != nil && refused.outcome.recordID == nil && refused.outcome.transferIsSettled
            && refused.outcome.result.items.map(\.status) == [.failed(.unavailable), .notStarted]
            && refused.resultDescription.canStayInFooter && !refused.summary.contains("review")
            && !queue.state.isPaused && queue.reviewResultID == nil && context.window.attachedSheet == nil,
            "The worker refused before any mutation, but the queue asked for Recovery")
        try await waitUntil("Run the next independent transfer after the refusal") { !queue.hasOutstandingWork }
        try await requireBytes(phase.source("Blocked.txt"), expected: phase.bytes("Blocked.txt"))
        try await requireBytes(phase.target("Later.txt"), expected: phase.bytes("Later.txt"))
        try require(!FileManager().fileExists(atPath: phase.target("Blocked.txt").path), "The queue replayed a refused transfer")
        guard let token = admission, gate.reopen(token) else {
            throw UIVerification.Failure(message: "The generated admission gate could not be reopened")
        }
        admission = nil
        let history = try await engine.inspectExistingHistory()
        try require(history.records.isEmpty, "The worker refusal created an operation record")
        context.state.checks.append("Refusal at the checked worker entry shows Results without Recovery and leaves the next transfer running.")
    }

    private static func verifyOperationStorageRefusal(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Storage refusal", names: ["Blocked.txt", "Later.txt"], conflicts: [])
        queue.pause()
        let blocked = try admit(context, phase, "Blocked.txt", origin: host)
        let later = try admit(context, phase, "Later.txt", origin: host)
        try await waitReady(context, [blocked, later])
        guard let manualPause = queue.pauseID, let prior = queue.results.last else {
            throw UIVerification.Failure(message: "Manual pause and prior generated result are needed for the stale Resume check")
        }
        let earlierCard = TransferQueueInspectionView(frame: NSRect(origin: .zero, size: OperationProgressDetailsView.cardSize))
        let earlierWindow = NSWindow(contentRect: earlierCard.frame, styleMask: [], backing: .buffered, defer: false)
        earlierWindow.isReleasedWhenClosed = false
        earlierWindow.contentView = earlierCard
        defer { earlierWindow.orderOut(nil); earlierWindow.close() }
        earlierCard.onPauseOrResume = host.transferQueueDetails.onPauseOrResume
        earlierCard.update(queue)
        guard let earlierCardResume = descendantsForReview(earlierCard).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "Resume Queue" && $0.isEnabled }) else {
            throw UIVerification.Failure(message: "Manual pause has no native card Resume action")
        }
        host.showOperationResultSheet(prior.outcome.result, queuedResult: prior)
        guard let earlierSheet = context.window.attachedSheet, let content = earlierSheet.contentView,
              let earlierResultResume = descendantsForReview(content).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Resume Queue" && $0.isEnabled }),
              let earlierResultView = descendantsForReview(content).compactMap({ $0 as? OperationResultsView }).first else {
            throw UIVerification.Failure(message: "Manual pause has no native Results Resume action")
        }
        queue.beforeOperationStorageForVerification = { if $0 == blocked { throw StateDirectoryPreparationError.unavailable } }
        defer { queue.beforeOperationStorageForVerification = nil }
        try require(queue.reviewResultID == nil && queue.resume(expectedPauseID: manualPause),
                    "The controlled storage check could not begin from the current manual pause")
        try await waitUntil("The storage refusal did not hold the later transfer") {
            queue.state.isPaused && queue.state.active == nil && queue.state.waiting.map(\.id) == [later]
        }
        guard let refused = queue.results.first(where: { $0.id == blocked }) else {
            throw UIVerification.Failure(message: "The storage refusal did not retain a result")
        }
        try require(queue.reviewResult == nil && queue.pausedSummary.contains("Operation storage unavailable")
            && refused.outcome.transferIsSettled && refused.outcome.recordID == nil && refused.preparationMessage != nil
            && refused.resultDescription.canStayInFooter && context.window.attachedSheet === earlierSheet
            && !FileManager().fileExists(atPath: phase.target("Blocked.txt").path)
            && !FileManager().fileExists(atPath: phase.target("Later.txt").path),
            "An operation storage refusal presented recovery or activated waiting work")
        guard let storagePause = queue.pauseID, storagePause != manualPause else {
            throw UIVerification.Failure(message: "The storage refusal did not create its own pause")
        }
        earlierCardResume.performClick(nil)
        try require(queue.state.isPaused && queue.pauseID == storagePause && queue.state.active == nil,
                    "A manual pause's stale Queue card resumed the newer storage hold")
        var earlierActionFinished = false
        earlierResultView.resultActionFinishedForVerification = { earlierActionFinished = true }
        earlierResultResume.performClick(nil)
        try await waitUntil("The stale manual-pause Results action did not return") {
            earlierActionFinished && context.window.attachedSheet == nil
        }
        try require(queue.state.isPaused && queue.pauseID == storagePause && queue.state.active == nil
            && queue.state.waiting.map(\.id) == [later], "A manual pause's stale Results action resumed the newer storage hold")
        earlierCard.update(queue)
        earlierCardResume.performClick(nil)
        try await waitUntil("The independent waiting transfer did not finish after current Resume") { !queue.hasOutstandingWork }
        try await requireBytes(phase.target("Later.txt"), expected: phase.bytes("Later.txt"))
        try await requireBytes(phase.source("Blocked.txt"), expected: phase.bytes("Blocked.txt"))
        try require(!FileManager().fileExists(atPath: phase.target("Blocked.txt").path) && queue.reviewResult == nil,
            "Resume replayed the refused transfer")
        context.state.checks.append("Storage refusal holds the queue without Recovery. An earlier pause's Queue and Results actions cannot resume it. Current Resume runs only waiting work.")
    }

    private static func verifyStorageHoldRetirement(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let lonePhase = try await makePhase(context.owned, "Storage refusal with no waiters", names: ["Blocked.txt"], conflicts: [])
        func refuseStorage(for job: UUID, preservingPause: Bool) {
            queue.beforeOperationStorageForVerification = { id in
                guard id == job else { return }
                if preservingPause { queue.pause() }
                throw StateDirectoryPreparationError.unavailable
            }
        }
        defer { queue.beforeOperationStorageForVerification = nil }

        let lone = try admit(context, lonePhase, "Blocked.txt", origin: host)
        refuseStorage(for: lone, preservingPause: false)
        try await waitUntil("A lone storage refusal settles") { queue.results.contains { $0.id == lone } && !queue.hasOutstandingWork }
        try require(!queue.state.isPaused && queue.pauseID == nil && queue.presentation == nil
            && queue.reviewResultID == nil && !FileManager().fileExists(atPath: lonePhase.target("Blocked.txt").path),
            "A settled storage refusal without waiting work left an artificial queue hold")

        for keepsPause in [false, true] {
            let phase = try await makePhase(context.owned, keepsPause ? "Storage hold with Pause" : "Storage hold cancelled",
                names: ["Earlier.txt", "Blocked.txt", "Discard One.txt", "Discard Two.txt", "Fresh.txt"], conflicts: [])
            queue.pause()
            let earlier = try admit(context, phase, "Earlier.txt", origin: host)
            let blocked = try admit(context, phase, "Blocked.txt", origin: host)
            let waiting = [try admit(context, phase, "Discard One.txt", origin: host),
                           try admit(context, phase, "Discard Two.txt", origin: host)]
            refuseStorage(for: blocked, preservingPause: keepsPause)
            try await waitReady(context, [earlier, blocked] + waiting)
            try require(queue.resume(), "The generated storage queue could not begin")
            try await waitUntil("The typed storage refusal holds both captured waiters") {
                queue.state.isPaused && queue.state.active == nil && queue.state.waiting.map(\.id) == waiting
                    && queue.results.contains { $0.id == blocked }
            }
            guard let spentPause = queue.pauseID,
                  let earlierRecord = queue.results.first(where: { $0.id == earlier })?.outcome.recordID,
                  let blockedResult = queue.results.first(where: { $0.id == blocked }) else {
                throw UIVerification.Failure(message: "The storage hold did not retain its separate results")
            }
            try require(queue.hasPendingRecoveryRefresh(for: context.engine)
                && blockedResult.outcome.recordID == nil && blockedResult.outcome.transferIsSettled,
                "The generated pre-history refusal changed the earlier checked history request")
            try require(queue.cancelSelectedWaiting(waiting) && queue.presentation == nil
                && !queue.resume(expectedPauseID: spentPause) && queue.state.isPaused == keepsPause
                && queue.reviewResultID == nil && queue.results.contains { $0.id == blocked },
                "Cancelling the last waiters kept a storage hold or released a separate Pause")
            try await waitUntil("The earlier exact Undo record becomes available after the hold leaves") {
                !queue.hasPendingRecoveryRefresh(for: context.engine)
                    && host.recoveryRecords.contains { $0.id == earlierRecord && $0.canUndo }
            }
            for name in ["Blocked.txt", "Discard One.txt", "Discard Two.txt"] {
                try require(!FileManager().fileExists(atPath: phase.target(name).path),
                    "Storage-hold cancellation ran one of the withdrawn transfers")
            }
            let fresh = try admit(context, phase, "Fresh.txt", origin: host)
            if keepsPause {
                try await waitReady(context, [fresh])
                try require(queue.state.active == nil && queue.state.isPaused, "A fresh transfer skipped the explicit Pause")
                guard let manualPause = queue.pauseID else {
                    throw UIVerification.Failure(message: "The remaining explicit Pause lost its resume identity")
                }
                try require(queue.resume(expectedPauseID: manualPause), "The remaining explicit Pause could not be resumed")
            }
            try await waitUntil("New work uses only the current queue hold") { queue.results.contains { $0.id == fresh } && !queue.hasUnfinishedWork }
            try await requireBytes(phase.target("Fresh.txt"), expected: phase.bytes("Fresh.txt"))
        }
        context.state.checks.append("An empty storage hold retires its progress and releases earlier Undo refresh, while an explicit Pause keeps its own Resume authority")
    }

    private static func verifyDestinationCapacityHold(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let limited = try await makePhase(context.owned, "Destination capacity refusal",
            names: ["Blocked.txt", "Waiting.txt", "Replacement.txt"], conflicts: [])
        let independent = try await makePhase(context.owned, "Different destination", names: ["Independent.txt", "Continues.txt"], conflicts: [])
        let state = context.owned.appendingPathComponent("capacity-copy-state", isDirectory: true)
        let alias = limited.destination.deletingLastPathComponent().appendingPathComponent("Same Destination Alias", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager().createSymbolicLink(at: alias, withDestinationURL: limited.destination)
        }.value
        let physical = try await host.fileOperations.observeDirectory(limited.destination, preventingMaterialization: true)
        let aliasObservation = try await host.fileOperations.observeDirectory(alias, preventingMaterialization: true)
        try require(alias != limited.destination
            && physical.directoryIdentity(at: limited.destination) != nil
            && physical.directoryIdentity(at: limited.destination) == aliasObservation.directoryIdentity(at: limited.destination),
            "The generated alias did not represent the same native directory")
        let engine = try RecoverableFileOperations(qualifyingPrivateCopyCapacityIn: context.owned)
        queue.pause()
        guard let blocked = queue.enqueue(sources: [limited.source("Blocked.txt")], destination: limited.destination, move: false,
            title: "Generated capacity refusal", origin: host, engine: engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The private Copy fixture was refused") }
        guard let waiting = queue.enqueue(sources: [limited.source("Waiting.txt")], destination: alias, move: false,
            title: "Generated alias successor", origin: host, engine: context.engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The queued directory alias was refused") }
        let later = try admit(context, independent, "Independent.txt", origin: host)
        try await waitReady(context, [blocked, waiting, later])
        try require(queue.resume(), "The generated copy could not start")
        try await waitUntil("Settle the original refusal and consider the successor") {
            queue.results.contains { $0.id == blocked }
        }
        try require(queue.state.active == nil && queue.state.isPaused && !queue.results.contains { $0.id == waiting },
            "An alternate spelling of the full directory bypassed the capacity hold")
        guard let hold = queue.pauseID, let refused = queue.results.first(where: { $0.id == blocked })?.outcome,
              let recordID = refused.recordID else { throw UIVerification.Failure(message: "Missing settled capacity result") }
        try require(refused.transferIsSettled && refused.result.items.contains { $0.status == .failed(.outOfSpace) }
            && queue.reviewResultID == nil && queue.state.waiting.map(\.id) == [waiting, later]
            && queue.pausedSummary.contains("ran out of space") && context.window.attachedSheet == nil,
            "A clean private Copy refusal should hold that destination without opening Recovery")
        let history = try await engine.inspectExistingHistory()
        try require(history.records.contains { $0.id == recordID && $0.state == "committed" },
            "The generated private Copy capacity refusal did not settle in durable History")
        try require(queue.moveWaiting(later, offset: -1, expectedOrder: [waiting, later])
            && !queue.resume(expectedPauseID: hold), "An independent priority change kept the old pause active")
        try await waitUntil("Run the independent destination, then hold the known full destination again") {
            queue.state.active == nil && queue.results.contains { $0.id == later } && queue.state.isPaused
                && queue.state.waiting.map(\.id) == [waiting]
        }
        guard let latestHold = queue.pauseID else { throw UIVerification.Failure(message: "Missing renewed capacity pause") }
        let former = limited.destination.deletingLastPathComponent().appendingPathComponent("Retained Destination", isDirectory: true)
        try await Task.detached {
            let manager = FileManager()
            try manager.moveItem(at: limited.destination, to: former)
            try manager.createDirectory(at: limited.destination, withIntermediateDirectories: false)
        }.value
        let replacement = try admit(context, limited, "Replacement.txt", origin: host)
        try await waitReady(context, [waiting, replacement])
        try require(latestHold != hold && !queue.results.contains { $0.id == waiting }
            && queue.cancelWaiting(waiting) && !queue.state.isPaused && !queue.resume(expectedPauseID: latestHold),
            "The replacement directory inherited the withdrawn transfer’s capacity hold")
        try await waitUntil("Copy into the separately checked replacement directory") {
            !queue.hasUnfinishedWork && queue.results.contains { $0.id == replacement && $0.outcome.result.disposition == .succeeded }
        }
        let continues = try admit(context, independent, "Continues.txt", origin: host)
        try await waitUntil("Accept new independent work without a stale capacity hold") {
            !queue.hasUnfinishedWork && queue.results.contains { $0.id == continues }
        }
        try await requireBytes(limited.source("Blocked.txt"), expected: limited.bytes("Blocked.txt"))
        try await requireBytes(limited.target("Replacement.txt"), expected: limited.bytes("Replacement.txt"))
        try await requireBytes(independent.target("Independent.txt"), expected: independent.bytes("Independent.txt"))
        try await requireBytes(independent.target("Continues.txt"), expected: independent.bytes("Continues.txt"))
        try require(!FileManager.default.fileExists(atPath: limited.target("Blocked.txt").path)
            && !FileManager.default.fileExists(atPath: limited.target("Waiting.txt").path)
            && !FileManager.default.fileExists(atPath: former.appendingPathComponent("Replacement.txt").path),
            "Capacity settlement published an incomplete or withdrawn transfer")
        context.state.checks.append("A settled capacity refusal holds the same directory through an alias and lets independently checked work use a replacement at that path")

        try await verifyCapacityHoldAfterAliasPreparation(context, host: host, engine: engine)

        let manual = try await makePhase(context.owned, "Manual pause and destination capacity", names: ["Blocked.txt", "Waiting.txt"], conflicts: [])
        queue.pause()
        guard let manualBlocked = queue.enqueue(sources: [manual.source("Blocked.txt")], destination: manual.destination, move: false,
            title: "Generated capacity refusal while paused", origin: host, engine: engine, metadataPolicy: .strict)
        else { throw UIVerification.Failure(message: "The manual-pause capacity fixture was refused") }
        let manualWaiting = try admit(context, manual, "Waiting.txt", origin: host)
        var explicitPause: UUID?
        queue.beforeOperationStorageForVerification = { id in
            guard id == manualBlocked else { return }
            queue.pause()
            explicitPause = queue.pauseID
        }
        defer { queue.beforeOperationStorageForVerification = nil }
        try await waitReady(context, [manualBlocked, manualWaiting])
        try require(queue.resume(), "The manual-pause capacity fixture could not start")
        try await waitUntil("Show the known capacity reason while the user pause is still in effect") {
            queue.state.active == nil && queue.results.contains { $0.id == manualBlocked }
                && queue.state.isPaused && queue.pausedSummary.contains("ran out of space")
        }
        guard let explicitPause, let capacityPause = queue.pauseID else {
            throw UIVerification.Failure(message: "Expected both queue pause identities")
        }
        try require(explicitPause != capacityPause && !queue.resume(expectedPauseID: explicitPause)
            && queue.cancelWaiting(manualWaiting) && !queue.resume(expectedPauseID: capacityPause)
            && queue.state.isPaused && !queue.pausedSummary.contains("ran out of space") && queue.reviewResultID == nil,
            "A full destination hid or replaced the user’s Pause")
        guard let remainingPause = queue.pauseID else { throw UIVerification.Failure(message: "Missing the remaining manual Pause") }
        try require(queue.resume(expectedPauseID: remainingPause) && !queue.state.isPaused,
            "The original user Pause could not be resumed after the blocked job was cancelled")
        context.state.checks.append("A known full destination is shown alongside a user Pause. Cancelling its waiting work leaves the explicit Pause in place.")
    }

    private static func verifyCapacityHoldAfterAliasPreparation(_ context: RunContext, host: BrowserViewController,
        engine: RecoverableFileOperations) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Capacity while alias prepares",
            names: ["Blocked.txt", "Via Alias.txt", "Direct.txt"], conflicts: [])
        let alias = phase.destination.deletingLastPathComponent().appendingPathComponent("Preparing Alias", isDirectory: true)
        try await Task.detached { try FileManager().createSymbolicLink(at: alias, withDestinationURL: phase.destination) }.value
        let gate = Gate()
        context.state.gates.append(gate)
        queue.pause()
        guard let blocked = queue.enqueue(sources: [phase.source("Blocked.txt")], destination: phase.destination, move: false,
            title: "Generated refusal behind an observing alias", origin: host, engine: engine, metadataPolicy: .strict),
            let waiting = queue.enqueue(sources: [phase.source("Via Alias.txt")], destination: alias, move: false,
                title: "Preparing alternate destination spelling", origin: host, engine: context.engine, metadataPolicy: .strict,
                validateAdmission: { await gate.suspend() })
        else { throw UIVerification.Failure(message: "The deferred capacity fixture was refused") }
        try await waitReady(context, [blocked])
        try await waitUntil("Hold the queued alias before its directory observation") { gate.entered }
        try require(queue.resume(), "The copy before the alias could not start")
        try await waitUntil("Settle the capacity failure before the alias identifies its directory") {
            queue.state.active == nil && queue.results.contains { $0.id == blocked }
        }
        try require(!queue.state.isPaused && queue.state.waiting.first?.phase == .preparing,
            "An unidentified directory should stay in preparation")
        gate.release()
        try await waitReady(context, [waiting])
        guard queue.state.active == nil, let hold = queue.pauseID, queue.pausedSummary.contains("ran out of space") else {
            throw UIVerification.Failure(message: "The prepared alias lost the settled capacity refusal")
        }
        let direct = try admit(context, phase, "Direct.txt", origin: host)
        try await waitReady(context, [waiting, direct])
        try require(queue.resume(expectedPauseID: hold), "The current directory capacity pause could not be resumed")
        try await waitUntil("A single Resume releases the alias and physical path") {
            !queue.hasUnfinishedWork && queue.results.contains { $0.id == waiting } && queue.results.contains { $0.id == direct }
        }
        try await requireBytes(phase.target("Via Alias.txt"), expected: phase.bytes("Via Alias.txt"))
        try await requireBytes(phase.target("Direct.txt"), expected: phase.bytes("Direct.txt"))
        context.state.checks.append("A capacity hold waits for an alternate spelling to identify its directory. One Resume releases both spellings.")
    }

    private static func verifyAdmissionCancellation(_ context: RunContext, host: BrowserViewController) async throws -> Void {
        let queue = context.queue
        let owned = context.owned
        let state = context.state
            let admission = try await makePhase(owned, "Admission cancellation", names: ["Deferred.txt", "Ready behind head.txt"], conflicts: [])
            let admissionGate = Gate(); state.gates.append(admissionGate)
            var suspendedID: UUID?
            queue.beforeAdmissionObservationReturnsForVerification = { id in if id == suspendedID { await admissionGate.suspend() } }
            var incoming: FolderAccessLease? = FolderAccessLease(url: owned, backend: LeaseBackend())
            let incomingProbe = LeaseProbe(incoming)
            let preparing = try admit(context, admission, "Deferred.txt", origin: host, retaining: FileAccessLifetimes(leases: [incoming!]))
            suspendedID = preparing
            incoming = nil
            try await waitUntil("Admission return hook did not suspend") { admissionGate.entered }
            let readyBehind = try admit(context, admission, "Ready behind head.txt", origin: host)
            try await waitReady(context, [readyBehind])
            try require(queue.state.active == nil && queue.state.waiting.map(\.id) == [preparing, readyBehind],
                        "A ready later job overtook a still-preparing FIFO head")
            try require(queue.cancelWaiting(preparing) && incomingProbe.value != nil && queue.state.active?.id == readyBehind,
                        "Canceling a suspended head released access early or failed to admit the ready successor")
            try await waitUntil("The ready successor did not finish while cancelled preparation was held") {
                !queue.hasOutstandingWork && queue.results.contains { $0.id == readyBehind }
            }
            try require(incomingProbe.value != nil && queue.hasUnfinishedWork
                        && !host.hasPendingFileOperation && host.hasPendingFileOperationForTermination,
                        "Quit lost the cancelled admission lifetime or it unnecessarily blocked ordinary window close")
            admissionGate.release()
            try await waitUntil("Cancelled admission did not release the Quit guard and held access") {
                incomingProbe.value == nil && !host.hasPendingFileOperationForTermination
            }
            queue.beforeAdmissionObservationReturnsForVerification = nil
            try require(!queue.results.contains { $0.id == preparing }
                        && queue.results.contains { $0.id == readyBehind }
                        && !FileManager().fileExists(atPath: admission.target("Deferred.txt").path),
                        "Late canceled-head completion affected the successor or performed writes")
            try await requireBytes(admission.target("Ready behind head.txt"), expected: admission.bytes("Ready behind head.txt"))
            state.checks.append("A preparing head blocks a ready successor. Cancel admits that successor and keeps Quit deferred only until the cancelled preparation releases its access. Ordinary window close stays available.")
    }

    private static func verifyAdmissionDrainLimit(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let phase = try await makePhase(context.owned, "Bound cancelled preparations", names: ["Transfer.txt"], conflicts: [])
        var suspended: [UUID: Gate] = [:]
        queue.beforeAdmissionObservationReturnsForVerification = { id in await suspended[id]?.suspend() }
        defer {
            queue.beforeAdmissionObservationReturnsForVerification = nil
            suspended.values.forEach { $0.release() }
        }
        for _ in 0..<16 {
            let gate = Gate()
            let id = try admit(context, phase, "Transfer.txt", origin: host)
            suspended[id] = gate
            try await waitUntil("Hold the cancelled preparation’s worker") { gate.entered }
            try require(queue.cancelWaiting(id), "The waiting reservation did not cancel")
        }
        try require(!queue.hasOutstandingWork && queue.hasUnfinishedWork && !queue.canAdmit
            && !FileManager.default.fileExists(atPath: phase.target("Transfer.txt").path),
            "Retained cancelled workers lost their admission limit or wrote a destination")
        suspended.values.forEach { $0.release() }
        try await waitUntil("Finishing preparation frees queue capacity") { !queue.hasUnfinishedWork && queue.canAdmit }
        let id = try admit(context, phase, "Transfer.txt", origin: host)
        try await waitUntil("Fresh work runs after cancelled preparations have drained") {
            queue.results.contains { $0.id == id } && !queue.hasUnfinishedWork
        }
        try await requireBytes(phase.target("Transfer.txt"), expected: phase.bytes("Transfer.txt"))
        context.state.checks.append("Cancelled preparations retain their queue capacity until their workers return")
    }

    private static func verifySelectedWaitingCancellation(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue, window = context.window
        let phase = try await makePhase(context.owned, "Cancel selected waiting",
            names: ["Running.txt", "Checking.txt", "Ready.txt", "Remaining.txt", "Additional.txt"], conflicts: ["Running.txt"])
        let activeGate = Gate(), preparationGate = Gate()
        context.state.gates += [activeGate, preparationGate]
        let previousPrompt = host.transferConflictPrompt
        host.transferConflictPrompt = { await activeGate.answer($0) }
        defer {
            host.transferConflictPrompt = previousPrompt
            queue.beforeAdmissionObservationReturnsForVerification = nil
            host.transferQueueDetails.onClose?()
        }

        try require(window.attachedSheet == nil && queue.resume(), "The generated cancellation window was not ready")
        let active = try admit(context, phase, "Running.txt", origin: host)
        try await waitUntil("The separate running transfer reached conflict review") { activeGate.entered && queue.state.active?.id == active }
        var heldID: UUID?
        queue.beforeAdmissionObservationReturnsForVerification = { id in if id == heldID { await preparationGate.suspend() } }
        var incoming: FolderAccessLease? = FolderAccessLease(url: context.owned, backend: LeaseBackend())
        let lease = LeaseProbe(incoming)
        let held = try admit(context, phase, "Checking.txt", origin: host, retaining: FileAccessLifetimes(leases: [incoming!]))
        heldID = held; incoming = nil
        try await waitUntil("The selected preparation retained its lease") { preparationGate.entered && lease.value != nil }
        let ready = try admit(context, phase, "Ready.txt", origin: host)
        let remaining = try admit(context, phase, "Remaining.txt", origin: host)
        try await waitReady(context, [ready, remaining])
        let initialOrder = queue.state.waiting.map(\.id)
        try require(initialOrder == [held, ready, remaining], "The generated selection did not have its exact waiting order")

        context.workspace.activate(host)
        host.showTransferQueue(nil)
        let inspector = host.transferQueueDetails, table = inspector.tableForVerification
        func select(_ ids: [UUID]) throws {
            let indexes = inspector.rowIDsForVerification.indices.filter { ids.contains(inspector.rowIDsForVerification[$0]) }
            try require(indexes.count == ids.count, "Some selected queue rows were absent")
            table.selectRowIndexes(IndexSet(indexes), byExtendingSelection: false)
        }
        func menu(on id: UUID) throws -> NSMenu? {
            guard let row = inspector.rowIDsForVerification.firstIndex(of: id),
                  let event = NSEvent.mouseEvent(with: .rightMouseDown,
                    location: table.convert(NSPoint(x: 12, y: table.rect(ofRow: row).midY), to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw UIVerification.Failure(message: "The generated queue context row was unavailable")
            }
            return table.menu(for: event)
        }
        func cancellationCommand() throws -> (NSMenu, Int) {
            guard let actions = try menu(on: held),
                  let cancel = actions.item(withTitle: "Cancel 2 Waiting Transfers") else {
                throw UIVerification.Failure(message: "Right-clicking the selected waiters did not offer their batch action")
            }
            return (actions, actions.index(of: cancel))
        }
        let beforeResults = queue.results.map(\.id)
        guard let finished = beforeResults.last else { throw UIVerification.Failure(message: "The preceding generated result was missing") }
        try select([held, finished])
        try require(try menu(on: held) == nil, "A selection that included Results offered waiting cancellation")
        try select([held, ready])
        let controls = descendantsForReview(inspector).compactMap { $0 as? NSButton }
        guard let earlier = controls.first(where: { $0.accessibilityLabel() == "Move waiting transfers earlier" }),
              let later = controls.first(where: { $0.accessibilityLabel() == "Move waiting transfers later" }) else {
            throw UIVerification.Failure(message: "Waiting transfer priority controls were missing")
        }
        try require(!earlier.isEnabled && later.isEnabled, "A selected block could move past the front of the queue")
        later.performClick(nil)
        try require(queue.state.waiting.map(\.id) == [remaining, held, ready]
            && table.selectedRowIndexes.map { inspector.rowIDsForVerification[$0] } == [held, ready]
            && queue.state.active?.id == active && lease.value != nil,
            "Moving waiting transfers changed their selection, active work, or access lease")
        inspector.update(queue)
        try require(earlier.isEnabled && !later.isEnabled, "A selected block could move past the back of the queue")
        earlier.performClick(nil)
        try require(queue.state.waiting.map(\.id) == initialOrder, "The waiting block did not return to its original order")
        inspector.update(queue)
        try select([held, remaining])
        let (staleMenu, staleIndex) = try cancellationCommand()
        try require(queue.cancelWaiting(remaining), "The other view could not remove a selected waiter")
        let replacement = try admit(context, phase, "Remaining.txt", origin: host)
        try await waitReady(context, [replacement])
        inspector.update(queue)
        let selected = table.selectedRowIndexes.map { inspector.rowIDsForVerification[$0] }
        try require(selected == [held], "Rerender selected a different reservation with the same path")
        staleMenu.performActionForItem(at: staleIndex)
        let currentOrder = [held, ready, replacement]
        try require(window.attachedSheet == nil && !queue.cancelSelectedWaiting([held, remaining])
            && queue.state.waiting.map(\.id) == currentOrder,
            "The stale selection removed another waiting transfer")

        queue.pause()
        let pauseID = queue.pauseID, reviewID = queue.reviewResultID
        inspector.update(queue)
        try select([held, ready])
        let (liveMenu, liveIndex) = try cancellationCommand()
        let additional = try admit(context, phase, "Additional.txt", origin: host)
        try await waitReady(context, [additional])
        try require(queue.moveWaiting(replacement, offset: -1, expectedOrder: currentOrder + [additional]),
            "The other view could not change the unrelated waiting order")
        inspector.update(queue)
        try require(table.selectedRowIndexes.map { inspector.rowIDsForVerification[$0] } == [held, ready],
            "An unrelated queue change changed which transfers were selected")
        liveMenu.performActionForItem(at: liveIndex)
        try require(window.attachedSheet == nil && queue.state.waiting.map(\.id) == [replacement, additional],
            "The same selected reservations did not cancel immediately after unrelated changes")
        try require(queue.state.active?.id == active && queue.state.active?.stopRequested == false
            && queue.state.isPaused && queue.pauseID == pauseID && queue.reviewResultID == reviewID
            && queue.results.map(\.id) == beforeResults && lease.value != nil,
            "The accepted cancellation changed the running transfer, pause, Results or preparing lease")
        activeGate.release(resolvingWith: .keepBoth)
        try await waitUntil("The active transfer completed independently") { queue.state.active == nil && queue.results.contains { $0.id == active } }
        try require(queue.results.first(where: { $0.id == active })?.outcome.result.disposition == .succeeded
            && queue.state.waiting.map(\.id) == [replacement, additional] && !queue.isIdleForVolumeAction,
            "The cancelled preparation drained early or the unselected waiter started during Pause")
        preparationGate.release()
        try await waitUntil("Only the cancelled preparation finishes draining") { lease.value == nil && queue.isIdleForVolumeAction }
        try require(queue.resume(), "The surviving waiters could not resume")
        try await waitUntil("The surviving transfers settled") { !queue.hasUnfinishedWork }
        try require(!queue.results.contains { $0.id == held || $0.id == ready || $0.id == remaining }
            && !FileManager().fileExists(atPath: phase.target("Checking.txt").path)
            && !FileManager().fileExists(atPath: phase.target("Ready.txt").path),
            "Cancelled waiting jobs wrote an output or created terminal Results")
        try await requireBytes(phase.target("Remaining.txt"), expected: phase.bytes("Remaining.txt"))
        try await requireBytes(phase.target("Additional.txt"), expected: phase.bytes("Additional.txt"))
        context.state.checks.append("One explicit menu action cancels only selected waiting transfers, without a sheet or changes to active work, Pause, or preparation lifetime")
    }

    private static func verifyStoppingThenWithdrawingWaiting(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        defer { host.transferConflictPrompt = nil }
        for manualPause in [false, true] {
            let phase = try await makePhase(context.owned, manualPause ? "Manual pause before Stop" : "Stop then withdraw",
                names: ["Stop.txt", "Withdraw.txt", "Fresh.txt"], conflicts: ["Stop.txt"])
            let gate = Gate()
            context.state.gates.append(gate)
            host.transferConflictPrompt = { _ in
                await gate.suspend()
                return nil
            }
            let stopping = try admit(context, phase, "Stop.txt", origin: host)
            try await waitUntil("Hold a running transfer before Stop") { gate.entered && queue.state.active?.id == stopping }
            let waiter = try admit(context, phase, "Withdraw.txt", origin: host)
            try await waitReady(context, [waiter])
            if manualPause { queue.pause() }
            try require(queue.stopActive(expectedID: stopping) && queue.state.active?.stopRequested == true,
                        "The controlled transfer did not accept Stop")
            gate.release()
            try await waitUntil("The stopped transfer drains without running waiting work") {
                queue.state.active == nil && queue.results.contains { $0.id == stopping }
            }
            guard let pause = queue.pauseID else {
                throw UIVerification.Failure(message: "Stop did not hold an existing waiting transfer")
            }
            try require(queue.state.isPaused && queue.state.waiting.map(\.id) == [waiter]
                        && queue.results.first(where: { $0.id == stopping })?.transferIsSettled == true,
                        "Stop advanced waiting work or reported Recovery")
            try require(queue.cancelWaiting(waiter) && queue.state.isPaused == manualPause,
                        "Withdrawing the last transfer did not preserve the exact Pause policy")
            if manualPause {
                try require(queue.pauseID == pause && queue.resume(expectedPauseID: pause),
                            "Withdrawing the last transfer displaced the user’s Pause")
            } else {
                try require(queue.pauseID == nil && !queue.resume(expectedPauseID: pause),
                            "An expired Stop action retained queue authority")
            }
            let fresh = try admit(context, phase, "Fresh.txt", origin: host)
            try await waitUntil("Fresh work runs with no stopped transfer left to resume") {
                !queue.hasUnfinishedWork && queue.results.contains { $0.id == fresh && $0.outcome.result.disposition == .succeeded }
            }
            try await requireBytes(phase.target("Fresh.txt"), expected: phase.bytes("Fresh.txt"))
            try await requireBytes(phase.target("Stop.txt"), expected: Data("Generated existing destination".utf8))
            try await requireBytes(phase.source("Withdraw.txt"), expected: phase.bytes("Withdraw.txt"))
            try require(!FileManager().fileExists(atPath: phase.target("Withdraw.txt").path),
                        "The withdrawn transfer left an output")
        }
        context.state.checks.append("Withdrawing the last job releases a settled Stop hold and preserves a separately selected Pause")
    }

    private static func verifyRecoveryAfterFinalWaiter(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        for rejects in [false, true] {
            // A previous explicit review may have left its hidden test controller open.
            host.recoveryWindow?.close()
            try require(host.recoveryWindow?.isClosed != false, "The previous Recovery fixture did not close")
            try require(context.window.attachedSheet == nil, "The final waiter started with an existing browser sheet")
            let phase = try await makePhase(context.owned, rejects ? "Refused final waiter" : "Cancelled final waiter",
                names: ["Committed.txt", "Never started.txt"], conflicts: ["Committed.txt"])
            host.inspectOperationRecovery()
            try await waitUntil("The surviving window must have checked its earlier history") {
                host.recoveryInspectionTask == nil && host.recoveryRecords.first != nil
            }
            let preceding = host.recoveryRecords.first?.id
            let panes = context.workspace.browsers.values.map { ($0, $0.beforeRecoveryInspectionReturnsForVerification) }
            let activeGate = Gate(), waiterGate = Gate(), historyGate = Gate()
            context.state.gates += [activeGate, waiterGate, historyGate]
            let origin = BrowserViewController(settings: context.settings)
            origin.permitsBackgroundVerification = true
            origin.folderAccess = FolderAccessController(stateDirectory: nil)
            origin.pinsController = BrowserPinsController(stateDirectory: nil)
            origin.recoverableFileOperations = context.engine
            origin.transferConflictPrompt = { await activeGate.answer($0) }
            let transient = BrowserWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 550),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            transient.isReleasedWhenClosed = false; transient.isRestorable = false
            transient.browser = origin; transient.contentViewController = origin
            var inspections = 0, retiredInspections = 0
            for (pane, _) in panes {
                pane.beforeRecoveryInspectionReturnsForVerification = {
                    inspections += 1
                    if inspections == 1 { await historyGate.suspend() }
                }
            }
            origin.beforeRecoveryInspectionReturnsForVerification = { retiredInspections += 1 }
            defer {
                activeGate.release(); waiterGate.release(); historyGate.release()
                for (pane, previous) in panes { pane.beforeRecoveryInspectionReturnsForVerification = previous }
                origin.beforeRecoveryInspectionReturnsForVerification = nil
                if !origin.isBrowserSuspended { origin.suspendBrowser(); transient.close() }
                host.transferQueueDetails.onClose?()
            }
            let committed = try admit(context, phase, "Committed.txt", origin: origin)
            try await waitUntil("The generated first transfer reached conflict review") { activeGate.entered }
            guard let waiter = queue.enqueue(sources: [phase.source("Never started.txt")], destination: phase.destination,
                move: false, title: "Generated final waiter", origin: host, engine: context.engine, metadataPolicy: .strict,
                validateAdmission: { await waiterGate.suspend(); if rejects { throw FileOperationFailure.sourceChanged } }) else {
                throw UIVerification.Failure(message: "The final waiter could not be admitted")
            }
            try await waitUntil("The final waiter stayed in observation") { waiterGate.entered }
            // The ordinary Close control still blocks active work. This
            // synthetic retirement exercises a captured job without a host.
            origin.suspendBrowser(); transient.close()
            let retiredInspectionBaseline = retiredInspections
            try require(queue.state.active?.id == committed, "Origin retirement stopped the captured transfer")
            activeGate.release(resolvingWith: .keepBoth)
            try await waitUntil("The first transfer completed behind the preparing waiter") {
                queue.state.active == nil && queue.state.waiting.map(\.id) == [waiter]
            }
            guard let id = queue.results.first(where: { $0.id == committed })?.outcome.recordID else {
                throw UIVerification.Failure(message: "The completed transfer did not retain its durable record")
            }
            try require(inspections == 0 && host.recoveryRecords.first?.id == preceding && preceding != id
                && queue.hasPendingRecoveryRefresh(for: context.engine),
                "History was inspected early or the surviving window had no older dashboard")
            if rejects { waiterGate.release() }
            else {
                host.showTransferQueue(nil)
                let card = host.transferQueueDetails
                guard let row = card.rowIDsForVerification.firstIndex(of: waiter),
                      let cancel = card.tableForVerification.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSButton,
                      cancel.title == "Cancel" else { throw UIVerification.Failure(message: "The final waiter had no native Cancel action") }
                cancel.performClick(nil)
                waiterGate.release()
            }
            try await waitUntil("The final waiter started the coalesced history read") { historyGate.entered }
            queue.startIfPossible()
            try require(host.recoveryHistoryReadiness == .changed && host.recoveryRecords.first?.id == preceding
                && !host.canUndoFileOperation && inspections == 1,
                "An older Undo remained actionable while the newly committed record was being read")
            historyGate.release()
            try await waitUntil("The surviving window read the exact committed record after its final waiter left") {
                !queue.hasOutstandingWork && host.recoveryInspectionTask == nil
                    && host.recoveryRecords.first?.id == id && host.recoveryRecords.first?.canUndo == true
            }
            try require(inspections == 1 && retiredInspections == retiredInspectionBaseline,
                "Settlement refreshed history \(inspections) times in the surviving workspace and \(retiredInspections - retiredInspectionBaseline) times after retirement")
            try require(!queue.state.isPaused && queue.reviewResult == nil,
                "A waiter that never started paused the queue for Review")
            try require(host.recoveryWindow?.isClosed != false, "Queue settlement opened Operation Recovery")
            try require(context.window.attachedSheet == nil, "Queue settlement attached a new browser sheet")
            try require(!FileManager().fileExists(atPath: phase.target("Never started.txt").path),
                "The waiter that never started reached publication")
            let waiterResult = queue.results.first(where: { $0.id == waiter })
            try require(rejects ? waiterResult?.outcome.transferIsSettled == true && waiterResult?.outcome.recordID == nil
                : waiterResult == nil, "The unstarted waiter entered durable history")
            try await requireBytes(phase.target("Committed (1).txt"), expected: phase.bytes("Committed.txt"))
        }
        context.state.checks.append("Cancel or refusal of the last waiting transfer refreshes each surviving matching workspace once with the exact newly committed Undo after origin retirement")
    }

    private static func verifyAutomaticGroupedCopyUndo(_ context: RunContext, host: BrowserViewController,
                                                       afterStop: Bool = false) async throws {
        let queue = context.queue
        let name = afterStop ? "Stopped grouped Copy" : "Automatic grouped Copy"
        let state = context.owned.appendingPathComponent(afterStop ? "stopped-private-copy-state" : "automatic-copy-state", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }.value
        let engine = if afterStop { try RecoverableFileOperations(qualifyingPrivateCopyStopIn: context.owned) }
        else {
            RecoverableFileOperations(journalDirectory: state.appendingPathComponent("journal", isDirectory: true),
                protecting: [state], prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
        }
        let previous = host.recoverableFileOperations
        host.recoverableFileOperations = engine
        defer { host.recoverableFileOperations = previous }
        let seed = try await makePhase(context.owned, name + " seed", names: ["Seed.txt"], conflicts: [])
        let names = (0..<(afterStop ? 17 : 128)).map { "Copy \($0).txt" }
        let phase = try await makePhase(context.owned, name, names: names, conflicts: [])
        func admitCopy(_ urls: [URL], into destination: URL) throws -> UUID {
            guard let job = queue.enqueue(sources: urls, destination: destination, move: false,
                title: "Generated private Copy", origin: host, engine: engine, metadataPolicy: .strict) else {
                throw UIVerification.Failure(message: "Automatic Copy was not admitted to the native queue")
            }
            return job
        }
        host.navigate(to: .directory(phase.destination))
        try await waitUntil("Open the automatic Copy destination") { !host.isLoading && host.orderingTask == nil }
        _ = queue.resume()
        let seedID = try admitCopy([seed.source("Seed.txt")], into: seed.destination)
        try await waitUntil("Seed the fresh application-owned operation history") {
            queue.results.contains { $0.id == seedID && $0.outcome.result.disposition == .succeeded }
        }
        try await requireBytes(seed.target("Seed.txt"), expected: seed.bytes("Seed.txt"))
        let jobID = try admitCopy(names.map(phase.source), into: phase.destination)
        try await waitUntil("Verified automatic Copy settles") { queue.results.contains { $0.id == jobID } }
        guard let finished = queue.results.first(where: { $0.id == jobID }), let id = finished.outcome.recordID,
              finished.outcome.result.disposition == (afterStop ? .partial : .succeeded),
              finished.outcome.transferIsSettled, case .groupedCopy? = finished.executionDecision else {
            throw UIVerification.Failure(message: "Ordinary Copy did not use the private grouped worker")
        }
        let published = finished.outcome.result.items.filter { $0.status == .succeeded }.compactMap(\.destination)
        try require(published.count == (afterStop ? 1 : names.count) && queue.reviewResultID == nil,
                    "Private Copy reported incorrect published items or needed review")
        if afterStop {
            try require(finished.availableContinuation != nil, "A verified partial Copy has no Continue Remaining action")
        }
        for url in published { try await requireBytes(url, expected: phase.bytes(url.lastPathComponent)) }
        context.workspace.activate(host)
        host.focusBrowserContent()
        try await waitUntil("Finished private Copy reaches the ordinary Undo command") {
            host.canUndoFileOperation && host.recoveryRecords.first?.id == id
        }
        let history = host.recoveryWindow
        if afterStop {
            let presenter = host.operationResultPresenter
            host.operationResultPresenter = nil
            defer { host.operationResultPresenter = presenter }
            host.undoFileOperation(nil)
            try await waitUntil("Stop grouped Undo before it writes an intent") {
                host.operationTask == nil && host.recoveryInspectionTask == nil && !host.isLoading
            }
            try require(host.lastOperationResult?.disposition == .cancelled && host.operationHistory.transferIsSettled,
                        "Grouped Undo did not settle its pre-intent Stop")
            try require(host.status.stringValue == "Stopped before changing files." && context.window.attachedSheet == nil,
                        "The pre-intent Stop did not stay in the footer: \(host.status.stringValue)")
            try require(host.recoveryWindow === history && host.groupedCopyRecoveryWindow == nil
                && host.canUndoFileOperation && host.lastRecoveryRecordID == id,
                "The pre-intent Stop retired its existing Undo or opened Recovery")
            for url in published { try await requireBytes(url, expected: phase.bytes(url.lastPathComponent)) }
            try require(finished.availableContinuation != nil, "Stopping before the inverse changed the Continue Remaining action")
            context.state.checks.append("Stop before the first grouped Undo intent stays in the footer and keeps Undo available")
        }
        host.undoFileOperation(nil)
        try require(host.operationTask != nil && host.recoveryWindow === history && host.groupedCopyRecoveryWindow == nil,
            "Ordinary Undo opened an extra Recovery window for a settled private Copy")
        try await waitUntil("Ordinary Undo finishes the private grouped Copy") {
            host.operationTask == nil && host.recoveryRecords.contains { $0.id == id && $0.state == "undone" }
        }
        for name in names {
            try await requireBytes(phase.source(name), expected: phase.bytes(name))
            try require(!FileManager().fileExists(atPath: phase.target(name).path), "An undone Copy remained in the public destination")
        }
        try await requireBytes(seed.target("Seed.txt"), expected: seed.bytes("Seed.txt"))
        if afterStop {
            try require(queue.results.first(where: { $0.id == jobID })?.canClear == true && finished.availableContinuation == nil,
                        "Undo left an expired Continue Remaining action in the queue")
        }
        context.state.checks.append(afterStop
            ? "Ordinary Undo removes only the published file and retires Continue Remaining in the same settled Copy"
            : "Automatic grouped Copy uses ordinary Undo and keeps all originals")
    }

    private enum CopyReviewPauseCase: String, CaseIterable {
        case waiting = "Waiting work"
        case cancelWaiting = "Cancel after review"
        case empty = "Empty queue"
        case manual = "Manual pause"
        case additionalReview = "Second review"
    }

    private static func verifyGroupedCopyManifestRefusal(_ context: RunContext, host: BrowserViewController) async throws {
        let state = context.owned.appendingPathComponent("refused-private-copy-state", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }.value
        let engine = try RecoverableFileOperations(qualifyingPrivateCopyReviewIn: context.owned, rollingBackFirstManifest: true)
        let queue = context.queue
        let other = try await makePhase(context.owned, "Alongside refused Copy manifest",
                                        names: ["Seed.txt", "Later.txt"], conflicts: [])
        let seed = try enqueueReviewCopy(["Seed.txt"], in: other, title: "Seed the generated journal",
                                         queue: queue, origin: host, engine: engine)
        try await waitUntil("Private Copy manifest refusal has an existing journal") {
            queue.results.contains { $0.id == seed && $0.outcome.result.disposition == .succeeded }
        }
        guard let seedRecordID = queue.results.first(where: { $0.id == seed })?.outcome.recordID else {
            throw UIVerification.Failure(message: "The generated seed Copy has no History record")
        }
        let names = (1...4).map { "Unstarted \($0).txt" }
        let group = try await makePhase(context.owned, "Refused grouped Copy manifest", names: names, conflicts: [])
        queue.pause()
        let refused = try enqueueReviewCopy(names, in: group, title: "Generated rolled-back Copy manifest",
                                            queue: queue, origin: host, engine: engine)
        let later = try enqueueReviewCopy(["Later.txt"], in: other, title: "Generated independent Copy",
                                          queue: queue, origin: host, engine: engine)
        try await waitReady(context, [refused, later])
        try require(queue.resume(), "The generated grouped Copy could not start")
        try await waitUntil("The rejected Copy manifest holds the waiting transfer") {
            queue.state.isPaused && queue.state.active == nil && queue.state.waiting.map(\.id) == [later]
        }
        guard let result = queue.results.first(where: { $0.id == refused }),
              case .groupedCopy? = result.executionDecision else {
            throw UIVerification.Failure(message: "The refusal did not reach the grouped Copy engine")
        }
        try require(result.outcome.recordID == nil && result.outcome.transferIsSettled && result.canClear
            && result.resultDescription.canStayInFooter && !result.resultDescription.offersFolderAccess && queue.reviewResultID == nil
            && queue.pausedSummary.contains("Operation storage unavailable")
            && !FileManager.default.fileExists(atPath: other.target("Later.txt").path),
            "Confirmed first-manifest rollback incorrectly opened Review or advanced the queue")
        host.showOperationResultSheet(result.outcome.result, queuedResult: result)
        guard let sheet = context.window.attachedSheet, let content = sheet.contentView else {
            throw UIVerification.Failure(message: "The known storage refusal has no native Results sheet")
        }
        let sheetActions = descendantsForReview(content).compactMap { ($0 as? NSButton)?.title }
        try require(sheetActions.contains("Resume Queue") && !sheetActions.contains("Choose Folder Access…")
            && !sheetActions.contains("Open Recovery"), "A private storage refusal offered unrelated access or Recovery")
        context.window.endSheet(sheet, returnCode: .abort)
        try await waitUntil("Close the known storage refusal details") { context.window.attachedSheet == nil }
        let history = try await engine.inspectExistingHistory(limit: 10)
        try require(history.records.map(\.id) == [seedRecordID],
                    "The rolled-back manifest left a new History record")
        try require(queue.resume(), "The current storage hold could not resume")
        try await waitUntil("Independent Copy settles after manifest refusal") { !queue.hasOutstandingWork }
        try await requireBytes(other.target("Later.txt"), expected: other.bytes("Later.txt"))
        for name in names {
            try await requireBytes(group.source(name), expected: group.bytes(name))
            try require(!FileManager.default.fileExists(atPath: group.target(name).path), "Resume replayed an unstarted grouped Copy")
        }
        context.state.checks.append("A rolled-back grouped Copy manifest leaves only its settled result. Waiting work needs a fresh Resume and the refused Copy never replays.")
    }

    private static func verifyResolvedGroupedCopyReview(_ context: RunContext, host: BrowserViewController) async throws {
        let queue = context.queue
        let state = context.owned.appendingPathComponent("reviewed-private-copy-state", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }.value
        let engine = try RecoverableFileOperations(qualifyingPrivateCopyReviewIn: context.owned)
        let previous = host.recoverableFileOperations
        host.recoverableFileOperations = engine
        defer {
            host.transferQueueDetails.onClose?()
            host.groupedCopyRecoveryWindow?.close()
            host.recoveryWindow?.close()
            host.recoverableFileOperations = previous
        }
        context.workspace.activate(host)

        // A normal Copy prepares the private history before grouped admission.
        _ = queue.resume()
        let seed = try await makePhase(context.owned, "Private Copy review seed", names: ["Seed.txt"], conflicts: [])
        let seedID = try enqueueReviewCopy(["Seed.txt"], in: seed, title: "Seed private Copy review history",
            queue: queue, origin: host, engine: engine)
        try await waitUntil("Prepare the generated private Copy review history") {
            queue.results.contains { $0.id == seedID && $0.outcome.result.disposition == .succeeded }
        }
        for scenario in CopyReviewPauseCase.allCases {
            try await verifyGroupedCopyReviewPause(scenario, in: context, host: host, engine: engine)
        }
        try await requireBytes(seed.source("Seed.txt"), expected: seed.bytes("Seed.txt"))
        try await requireBytes(seed.target("Seed.txt"), expected: seed.bytes("Seed.txt"))
    }

    private static func enqueueReviewCopy(_ names: [String], in phase: Phase, title: String,
                                           queue: ApplicationTransferQueue, origin: BrowserViewController,
                                           engine: RecoverableFileOperations) throws -> UUID {
        guard let id = queue.enqueue(sources: names.map(phase.source), destination: phase.destination, move: false,
            title: title, origin: origin, engine: engine, metadataPolicy: .strict) else {
            throw UIVerification.Failure(message: "Generated Copy review job was refused: \(title)")
        }
        return id
    }

    private static func verifyGroupedCopyReviewPause(_ scenario: CopyReviewPauseCase, in context: RunContext,
                                                     host: BrowserViewController, engine: RecoverableFileOperations) async throws {
        let queue = context.queue
        let names = (1...4).map { "Reviewed Copy \($0).txt" }
        let group = try await makePhase(context.owned, "\(scenario.rawValue) private Copy", names: names, conflicts: [])
        let otherNames = scenario == .additionalReview ? ["Next.txt", "Uncertain Preparation.txt"] : ["Next.txt"]
        let other = try await makePhase(context.owned, "After \(scenario.rawValue) Copy review", names: otherNames, conflicts: [])
        host.navigate(to: .directory(group.destination))
        try await waitUntil("Open the generated grouped Copy destination") { !host.isLoading && host.orderingTask == nil }
        host.focusBrowserContent()

        let startsWithWaitingWork = scenario == .waiting || scenario == .cancelWaiting
        if startsWithWaitingWork { queue.pause() }
        let copy = try enqueueReviewCopy(names, in: group, title: "Generated Copy requiring confirmation",
            queue: queue, origin: host, engine: engine)
        let waiting: UUID?
        if startsWithWaitingWork {
            let admitted = try enqueueReviewCopy(["Next.txt"], in: other, title: "Generated Copy waiting for Resume",
                queue: queue, origin: host, engine: engine)
            waiting = admitted
            try await waitReady(context, [copy, admitted])
            try require(queue.resume(), "The generated review Copy could not start")
        } else { waiting = nil }
        let expectedWaiters = waiting.map { [$0] } ?? []
        let additionalReview: UUID?
        if scenario == .additionalReview {
            try await waitUntil("Hold the first Copy review before admitting a second") { queue.reviewResultID == copy }
            let later = try admit(context, other, "Uncertain Preparation.txt", origin: host, admissionFailure: .recoveryUncertain)
            try await waitUntil("Record both unresolved transfers") {
                queue.reviewResultID == copy && queue.results.contains { $0.id == later && !$0.transferIsSettled }
            }
            additionalReview = later
        } else { additionalReview = nil }
        let confirmation = try await confirmQueuedGroupedCopy(copy, finalOutput: group.target(names[3]),
            waiting: expectedWaiters, explicitlyPaused: scenario == .manual, followedBy: additionalReview,
            in: context, host: host, engine: engine)

        try require(queue.state.active == nil && queue.state.waiting.map(\.id) == expectedWaiters
                    && !FileManager.default.fileExists(atPath: other.target("Next.txt").path),
                    "History resolution dispatched an independent Copy")
        if scenario == .empty {
            try require(!queue.state.isPaused && queue.pauseID == nil,
                        "History resolution left a hidden pause in the empty queue")
        } else {
            try require(queue.state.isPaused && queue.pauseID != nil && queue.pauseID != confirmation.oldPause,
                        "History resolution did not preserve a current waiting-work or explicit pause")
        }
        try require(!queue.resume(expectedPauseID: confirmation.oldPause),
                    "History resolution left the old Resume action current")
        try await clearResolvedCopyReview(copy, recordID: confirmation.recordID, in: context, host: host, engine: engine)
        if let additionalReview {
            try require(queue.reviewResultID == additionalReview && queue.reviewResult?.transferIsSettled == false
                        && queue.pausedSummary.contains("Uncertain Preparation.txt"),
                        "Clearing the settled Copy hid the distinct review still holding Queue")
        }

        var waitingToRun = waiting
        if scenario == .cancelWaiting {
            guard let waiting, let resolvedPause = queue.pauseID else {
                throw UIVerification.Failure(message: "The resolved review did not hold its waiting Copy")
            }
            host.showTransferQueue(nil)
            let details = host.transferQueueDetails
            let table = details.tableForVerification
            guard let row = details.rowIDsForVerification.firstIndex(of: waiting),
                  let cancel = table.view(atColumn: 1, row: row, makeIfNecessary: true) as? NSButton,
                  cancel.title == "Cancel", cancel.isEnabled else {
                throw UIVerification.Failure(message: "The native Queue did not offer Cancel for the last waiting Copy")
            }
            cancel.performClick(nil)
            try require(!queue.hasOutstandingWork && !queue.state.isPaused && queue.pauseID == nil
                        && !queue.resume(expectedPauseID: resolvedPause),
                        "Cancel left the empty queue silently paused after History resolved its review")
            try require(!FileManager.default.fileExists(atPath: other.target("Next.txt").path),
                        "The cancelled Copy wrote to the destination")
            waitingToRun = nil
            details.onClose?()
        }

        let existingResultIDs = Set(queue.results.map(\.id))
        let next = try waitingToRun ?? enqueueReviewCopy(["Next.txt"], in: other, title: "Generated Copy after History",
            queue: queue, origin: host, engine: engine)
        if scenario == .waiting || scenario == .manual || scenario == .additionalReview {
            try await waitReady(context, [next])
            try require(queue.state.isPaused && queue.state.active == nil && queue.state.waiting.map(\.id) == [next]
                        && !FileManager.default.fileExists(atPath: other.target("Next.txt").path),
                        "Copy started while its preserved pause was still active")
            host.showTransferQueue(nil)
            guard let resume = descendantsForReview(host.transferQueueDetails).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Resume Queue" && $0.isEnabled }) else {
                throw UIVerification.Failure(message: "The native Queue did not offer a fresh Resume after resolution")
            }
            resume.performClick(nil)
        }
        try await waitUntil("The sole Copy after \(scenario.rawValue) recovery did not finish") {
            !queue.hasOutstandingWork && queue.results.contains { $0.id == next && $0.outcome.result.disposition == .succeeded }
        }
        try require(Set(queue.results.map(\.id)).subtracting(existingResultIDs) == [next] && queue.reviewResultID == nil,
                    "Queue ran work other than the expected Copy")
        for name in names {
            try await requireBytes(group.source(name), expected: group.bytes(name))
            try await requireBytes(group.target(name), expected: group.bytes(name))
        }
        try await requireBytes(other.source("Next.txt"), expected: other.bytes("Next.txt"))
        try await requireBytes(other.target("Next.txt"), expected: other.bytes("Next.txt"))
        if scenario == .additionalReview {
            try await requireBytes(other.source("Uncertain Preparation.txt"), expected: other.bytes("Uncertain Preparation.txt"))
            try require(!FileManager.default.fileExists(atPath: other.target("Uncertain Preparation.txt").path),
                        "Continuing the queue replayed its unresolved preparation")
        }
        switch scenario {
        case .waiting:
            context.state.checks.append("Native History confirmation clears Queue attention and preserves durable Undo; fresh Resume starts only waiting work")
        case .cancelWaiting:
            context.state.checks.append("Cancelling the last waiter after History resolved its review lets the next Copy start with no Resume")
        case .empty:
            context.state.checks.append("Resolving the only Queue review retires its empty pause and the next Copy starts with no Resume")
        case .manual:
            context.state.checks.append("Resolving the only Queue review preserves an explicit Pause until a current native Resume")
        case .additionalReview:
            context.state.checks.append("Resolving and clearing the first Queue review reveals the next unresolved transfer and retires the earlier Resume")
        }
    }

    private static func confirmQueuedGroupedCopy(_ copy: UUID, finalOutput: URL, waiting: [UUID], explicitlyPaused: Bool,
                                                 followedBy additionalReview: UUID?,
                                                 in context: RunContext, host: BrowserViewController,
                                                 engine: RecoverableFileOperations) async throws -> (recordID: UUID, oldPause: UUID) {
        let queue = context.queue
        try await waitUntil("The unconfirmed fourth publication did not pause Queue") {
            queue.state.active == nil && queue.reviewResultID == copy
        }
        guard let original = queue.reviewResult, let recordID = original.outcome.recordID,
              case .groupedCopy? = original.executionDecision else {
            throw UIVerification.Failure(message: "The grouped Copy did not retain a real record and review pause")
        }
        let items = original.outcome.result.items
        try require(!original.outcome.transferIsSettled && !original.canClear && queue.state.isPaused
                    && queue.state.waiting.map(\.id) == waiting && items.filter { $0.status == .succeeded }.count == 3
                    && items.contains { $0.destination == finalOutput && $0.status == .failed(.recoveryUncertain) },
                    "The genuine unconfirmed publication did not protect its queue result and waiting work")
        let before = try await engine.inspectExistingHistory(limit: 1, page: .record(recordID))
        try require(before.records.contains { $0.id == recordID && $0.state == "needsReview" && $0.requiresReviewAttention },
                    "The generated Copy did not have a durable unresolved record")
        if explicitlyPaused { queue.pause() }
        guard let oldPause = queue.pauseID else {
            throw UIVerification.Failure(message: "Queue did not retain its review pause")
        }

        try openAttentionReview(queue, id: copy, browser: host)
        guard let sheet = context.window.attachedSheet,
              let openRecovery = descendantsForReview(sheet.contentView ?? NSView()).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Open Recovery" && $0.isEnabled }) else {
            throw UIVerification.Failure(message: "The pinned result did not offer native Recovery")
        }
        openRecovery.performClick(nil)
        try await waitUntil("Native Recovery did not select the queued Copy record") {
            context.window.attachedSheet == nil && host.recoveryWindow?.selectedRecordID == recordID
                && host.recoveryWindow?.verificationCanReviewCopiedFiles == true
        }
        host.recoveryWindow?.verificationReviewCopiedFiles()
        try await waitUntil("Native grouped review did not offer to confirm the existing copy") {
            host.groupedCopyRecoveryWindow?.verificationEnabledActions.contains(.confirmCopies) == true
        }
        guard let controller = host.groupedCopyRecoveryWindow, let review = controller.review, review.recordID == recordID else {
            throw UIVerification.Failure(message: "Native confirmation was not bound to the queued Copy record")
        }
        defer {
            controller.close()
            host.recoveryWindow?.close()
        }
        controller.verificationActivate(.confirmCopies)
        try require(host.operationTask != nil, "The native Confirm Existing Copies action did not start")
        try await waitUntil("Confirm Existing Copies did not finish through the native writer") {
            host.operationTask == nil && host.lastRecoveryAction == .confirmCopies && host.lastOperationResult?.disposition == .succeeded
        }
        let confirmed = try await engine.inspectExistingHistory(limit: 1, page: .record(recordID))
        try require(confirmed.records.contains { $0.id == recordID && $0.state == "completed" && $0.canUndo && !$0.requiresReviewAttention },
                    "Native confirmation did not durably settle the exact Copy and retain Undo")
        let buttonTitle = additionalReview == nil ? "Results" : "Needs attention"
        try await waitUntil("Queue advances past the settled review") {
            queue.reviewResultID == additionalReview && host.operationResultsButton.title == buttonTitle
        }
        return (recordID, oldPause)
    }

    private static func verifyReminderDuringHistoryLookup(_ context: RunContext, host: BrowserViewController) async throws {
        let name = "Changed after Copy.txt"
        let phase = try await makePhase(context.owned, "Dismiss an ordinary Recovery reminder", names: [name], conflicts: [])
        let engine = RecoverableFileOperations(journalDirectory: context.owned.appendingPathComponent("reminder-journal"))
        let copy = await engine.perform(.copy(sources: [phase.source(name)], destinationDirectory: phase.destination))
        guard copy.result.disposition == .succeeded, let id = copy.recordID else {
            throw UIVerification.Failure(message: "The generated ordinary Copy did not finish")
        }
        let edited = Data("The generated copy was edited.".utf8)
        try await Task.detached { try edited.write(to: phase.target(name)) }.value
        let refusal = await engine.undo(recordID: id)
        let inspection = try await engine.inspectExistingHistory(limit: 1, page: .record(id))
        guard refusal.result.disposition == .failed, let record = inspection.records.first, record.state == "needsReview",
              let acknowledgement = record.acknowledgement else {
            throw UIVerification.Failure(message: "The generated History record did not offer a reminder")
        }
        let previousEngine = host.recoverableFileOperations
        host.recoverableFileOperations = engine
        let previousQueue = context.queue.state
        let peer = BrowserViewController(settings: context.settings)
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.pinsController = BrowserPinsController(stateDirectory: nil)
        peer.recoverableFileOperations = engine
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = peer
        let gate = Gate()
        context.state.gates.append(gate)
        defer {
            gate.release()
            host.beforeRecoveryInspectionReturnsForVerification = nil
            host.recoveryWindow?.close()
            host.recoverableFileOperations = previousEngine
            peer.recoveryWindow?.close()
            peer.suspendBrowser()
            window.close()
        }

        host.inspectOperationRecovery()
        await host.operationHistory.recoveryInspectionTask?.value
        let previousAttention = host.recoveryAttentionCount
        try require(previousAttention > 0, "The unresolved Copy had no current History reminder")
        host.beforeRecoveryInspectionReturnsForVerification = { if !gate.entered { await gate.suspend() } }
        host.openOperationRecovery(recordID: record.id, presentingWindow: false)
        guard let lookup = host.recoveryLookupTask else {
            throw UIVerification.Failure(message: "The requested History lookup did not begin")
        }
        try await waitUntil("Hold the older History lookup before applying it") { gate.entered }
        peer.openOperationRecovery(recordID: record.id, presentingWindow: false)

        func button(_ title: String, in browser: BrowserViewController) -> NSButton? {
            guard browser.recoveryWindow?.selectedRecordID == record.id,
                  let content = browser.recoveryWindow?.window?.contentView else { return nil }
            return descendantsForReview(content).compactMap { $0 as? NSButton }
                .first { $0.title == title && $0.isEnabled && !$0.isHidden }
        }
        try await waitUntil("Offer Dismiss Reminder in the second Recovery window") { button("Dismiss Reminder", in: peer) != nil }
        button("Dismiss Reminder", in: peer)?.performClick(nil)
        try await waitUntil("Refresh the first workspace after dismissing the reminder in the second") {
            context.settings.operationReviewAcknowledgements.contains(acknowledgement)
                && host.operationHistory.currentReviewAcknowledgements.contains(acknowledgement)
                && host.recoveryAttentionCount == previousAttention - 1
        }
        gate.release()
        await lookup.value
        try require(host.operationHistory.currentReviewAcknowledgements.contains(acknowledgement)
            && host.recoveryAttentionCount == previousAttention - 1 && button("Return to Needs Attention", in: host) != nil,
            "An older History lookup brought back a dismissed reminder")
        let after = try await engine.inspectExistingHistory(limit: 1, page: .record(record.id))
        try require(context.queue.state == previousQueue && after.records.first?.acknowledgement == acknowledgement
            && after.records.first?.state == "needsReview", "Dismissing the reminder changed the durable operation or the Queue")
        try await requireBytes(phase.target(name), expected: edited)
        try await requireBytes(phase.source(name), expected: phase.bytes(name))
        context.state.checks.append("An older History lookup preserves a reminder dismissed from another window and keeps the exact operation in History")
    }

    private static func verifyBulkDismissalAcrossCatalogs(_ context: RunContext, host: BrowserViewController,
                                                         makingSpace: Bool) async throws {
        let name = "Changed Copy.txt", edited = Data("Generated edited copy.\n".utf8)
        func seed(_ label: String) async throws -> (Phase, RecoverableFileOperations, OperationRecoveryRecord) {
            let phase = try await makePhase(context.owned, label, names: [name], conflicts: [])
            let engine = RecoverableFileOperations(journalDirectory: phase.destination.deletingLastPathComponent()
                .appendingPathComponent("review-history", isDirectory: true))
            let copy = await engine.perform(.copy(sources: [phase.source(name)], destinationDirectory: phase.destination))
            guard copy.result.disposition == .succeeded, let id = copy.recordID else {
                throw UIVerification.Failure(message: "The generated catalog had no settled Copy")
            }
            try await Task.detached { try edited.write(to: phase.target(name)) }.value
            let undo = await engine.undo(recordID: id)
            let inspection = try await engine.inspectExistingHistory(limit: 1, page: .record(id))
            guard undo.result.disposition == .failed, let record = inspection.records.first, record.state == "needsReview",
                  record.acknowledgement != nil else {
                throw UIVerification.Failure(message: "The generated catalog had no dismissible reminder")
            }
            return (phase, engine, record)
        }
        let scenario = makingSpace ? "capacity" : "concurrent dismissal"
        let (firstPhase, firstEngine, first) = try await seed("Bulk catalog for \(scenario)")
        let (otherPhase, otherEngine, other) = try await seed("Independent catalog for \(scenario)")
        guard let firstToken = first.acknowledgement, let otherToken = other.acknowledgement else {
            throw UIVerification.Failure(message: "Could not bind the two generated Recovery reminders")
        }
        let previousAcknowledgements = Set(context.settings.operationReviewAcknowledgements)
        var foreignRecords = Set<OperationReviewAcknowledgement>()
        if makingSpace {
            let encoded = try JSONEncoder().encode(otherToken)
            guard var token = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw UIVerification.Failure(message: "Could not prepare generated reminder preferences")
            }
            let available = OperationReviewAcknowledgement.limit - previousAcknowledgements.count - 1
            try require(available > 0, "The generated preferences were already full")
            for index in 0..<available {
                // The first synthetic preference has the same record UUID in another catalog.
                token["recordID"] = (index == 0 ? first.id : UUID()).uuidString
                let bytes = try JSONSerialization.data(withJSONObject: token)
                foreignRecords.insert(try JSONDecoder().decode(OperationReviewAcknowledgement.self, from: bytes))
            }
            let full = foreignRecords.union([otherToken])
            try require(context.settings.setOperationReviewsAcknowledged(full, acknowledged: true)
                && context.settings.operationReviewAcknowledgements.count == OperationReviewAcknowledgement.limit,
                "The generated preference store did not reach its limit")
        }
        let previousEngine = host.recoverableFileOperations
        let queueState = context.queue.state
        host.recoverableFileOperations = firstEngine
        let peer = BrowserViewController(settings: context.settings)
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.pinsController = BrowserPinsController(stateDirectory: nil)
        peer.recoverableFileOperations = otherEngine
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = peer
        let gate = Gate()
        context.state.gates.append(gate)
        defer {
            gate.release()
            host.beforeRecoveryReminderBatchReturnsForVerification = nil
            host.recoveryWindow?.close()
            host.recoverableFileOperations = previousEngine
            peer.recoveryWindow?.close()
            peer.suspendBrowser()
            window.close()
            _ = context.settings.setOperationReviewsAcknowledged(foreignRecords.union([firstToken, otherToken]), acknowledged: false)
        }
        func button(_ title: String, in browser: BrowserViewController) -> NSButton? {
            guard let content = browser.recoveryWindow?.window?.contentView else { return nil }
            return descendantsForReview(content).compactMap { $0 as? NSButton }
                .first { $0.title == title && $0.isEnabled && !$0.isHidden }
        }

        host.showOperationRecovery(nil)
        guard let content = host.recoveryWindow?.window?.contentView,
              let filters = descendantsForReview(content).compactMap({ $0 as? NSSegmentedControl })
                .first(where: { $0.accessibilityIdentifier() == "operation-recovery-filter" }),
              let filterAction = filters.action else {
            throw UIVerification.Failure(message: "Missing the native Recovery filters")
        }
        filters.selectedSegment = 0
        NSApp.sendAction(filterAction, to: filters.target, from: filters)
        try await waitUntil("Offer Dismiss All Reminders in the first catalog") {
            host.recoveryAttentionCount == 1 && button("Dismiss All Reminders", in: host) != nil
        }
        host.beforeRecoveryReminderBatchReturnsForVerification = { if !gate.entered { await gate.suspend() } }
        button("Dismiss All Reminders", in: host)?.performClick(nil)
        try await waitUntil("Hold the first catalog's checked dismissal") { gate.entered }
        peer.openOperationRecovery(recordID: other.id, presentingWindow: false)
        let peerAction = makingSpace ? "Return to Needs Attention" : "Dismiss Reminder"
        try await waitUntil("Offer the independent catalog's reminder action") {
            peer.recoveryWindow?.selectedRecordID == other.id && button(peerAction, in: peer) != nil
        }
        button(peerAction, in: peer)?.performClick(nil)
        try await waitUntil("Update the independent reminder while the bulk request waits") {
            context.settings.operationReviewAcknowledgements.contains(otherToken) == !makingSpace
                && peer.recoveryAttentionCount == (makingSpace ? 1 : 0)
        }
        gate.release()
        var expected = previousAcknowledgements.union(foreignRecords).union([firstToken])
        if !makingSpace { expected.insert(otherToken) }
        try await waitUntil("Keep both catalog choices without asking to refresh") {
            Set(context.settings.operationReviewAcknowledgements) == expected
                && host.recoveryAttentionCount == 0 && peer.recoveryAttentionCount == (makingSpace ? 1 : 0)
        }
        if makingSpace {
            try require(!context.settings.setOperationReviewsAcknowledged([otherToken], acknowledged: true)
                && Set(context.settings.operationReviewAcknowledgements) == expected,
                "The final capacity check accepted too many reminders or lost an independent choice")
        }
        let firstAfter = try await firstEngine.inspectExistingHistory(limit: 1, page: .record(first.id))
        let otherAfter = try await otherEngine.inspectExistingHistory(limit: 1, page: .record(other.id))
        try require(firstAfter.records.first?.acknowledgement == firstToken && otherAfter.records.first?.acknowledgement == otherToken
            && context.queue.state == queueState, "Reminder dismissal changed one of the exact History revisions or the queue")
        try await requireBytes(firstPhase.source(name), expected: firstPhase.bytes(name))
        try await requireBytes(firstPhase.target(name), expected: edited)
        try await requireBytes(otherPhase.source(name), expected: otherPhase.bytes(name))
        try await requireBytes(otherPhase.target(name), expected: edited)
        context.state.checks.append(makingSpace
            ? "Bulk Recovery dismissal uses a slot freed by another catalog and preserves a foreign token with the same record ID"
            : "Bulk Recovery dismissal preserves an independent catalog's dismissal and keeps both exact operations in History")
    }

    private static func clearResolvedCopyReview(_ copy: UUID, recordID: UUID, in context: RunContext,
                                                host: BrowserViewController, engine: RecoverableFileOperations) async throws {
        let queue = context.queue
        guard let resolved = queue.results.first(where: { $0.id == copy }) else {
            throw UIVerification.Failure(message: "Queue lost the resolved Copy result")
        }
        try require(resolved.summary == "Resolved in History" && resolved.canClear && queue.finishedResultIDs.contains(copy)
                    && resolved.outcome.recordID == recordID, "Queue did not keep an inspectable, clearable History result")
        host.showTransferQueue(nil)
        guard let clear = descendantsForReview(host.transferQueueDetails).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == "Clear Finished" && !$0.isHidden && $0.isEnabled }) else {
            throw UIVerification.Failure(message: "The native Queue did not offer Clear Finished after resolution")
        }
        let before = queue.state, pauseID = queue.pauseID
        clear.performClick(nil)
        try require(!queue.results.contains { $0.id == copy } && queue.state == before && queue.pauseID == pauseID,
                    "Clear Finished retained the resolved result or changed Queue's pause")
        let retained = try await engine.inspectExistingHistory(limit: 1, page: .record(recordID))
        try require(retained.records.contains { $0.id == recordID && $0.state == "completed" && $0.canUndo },
                    "Clear Finished discarded the resolved Copy's durable Undo")
    }

    private struct Phase: Sendable {
        let sourceDirectory: URL
        let destination: URL
        func source(_ name: String) -> URL { sourceDirectory.appendingPathComponent(name) }
        func target(_ name: String) -> URL { destination.appendingPathComponent(name) }
        func bytes(_ name: String) -> Data { Data("Generated queue payload: \(name)".utf8) }
    }
    private static func verifyPresentationBurst(_ workspace: BrowserWorkspaceController,
                                               primary: BrowserViewController, fixture: URL) async throws {
        let queue = primary.operationCoordinator.transfers
        try require(workspace.browsers.count == 1 && !queue.hasOutstandingWork, "Presentation fixture requires one idle pane")
        primary.navigate(to: .directory(fixture))
        try await waitUntil("Presentation source listing") { !primary.isLoading && primary.orderingTask == nil }
        let oldHook = workspace.willStartBrowserForVerification
        var finished = Set<UUID>()
        workspace.willStartBrowserForVerification = { pane in
            pane.permitsBackgroundVerification = true
            pane.didFinishBeginForVerification = { finished.insert(pane.paneID) }
        }
        defer { workspace.willStartBrowserForVerification = oldHook }
        try require(workspace.splitActive(at: .trailing) && workspace.splitActive(at: .bottom), "Presentation fixture split")
        workspace.activate(primary)
        try require(workspace.splitActive(at: .bottom) && workspace.browsers.count == 4, "Presentation fixture four panes")
        try await waitUntil("Presentation pane startup") { finished.count == 3 }
        for pane in workspace.browsers.values {
            await pane.recoveryInspectionTask?.value
            pane.didFinishBeginForVerification = nil
        }
        try await waitUntil("Presentation callbacks before burst") { !workspace.queuePresentationPendingForVerification }
        guard let presenter = workspace.queuePresentation, presenter.structuralRefreshesForVerification > 0 else {
            throw UIVerification.Failure(message: "The initial workspace subscription did not refresh queue structure")
        }
        workspace.activate(primary)
        let responder = primary.view.window?.firstResponder
        let before = workspace.queueSharedRendersForVerification
        for _ in 0..<32 { queue.pause() }
        try await waitUntil("Presentation callbacks did not drain") { !workspace.queuePresentationPendingForVerification }
        try require(workspace.queueSharedRendersForVerification - before == 1,
                    "A synchronous queue revision burst repeated shared presentation per pane instead of coalescing once")
        try require(queue.state.isPaused && workspace.activeBrowser === primary
                    && primary.view.window?.firstResponder === responder,
                    "Presentation coalescing changed queue intent or active pane/focus")

        // A new revision during the native render callback must schedule a
        // following update even though the older callback is still on stack.
        let beforeReentry = workspace.queueSharedRendersForVerification
        presenter.beforeRefreshForVerification = { [weak presenter] in
            presenter?.beforeRefreshForVerification = nil
            queue.pause()
        }
        queue.pause()
        try await waitUntil("Reentrant queue presentation callbacks") { !workspace.queuePresentationPendingForVerification }
        try require(workspace.queueSharedRendersForVerification - beforeReentry == 2,
                    "A revision arriving during presentation was lost or rendered repeatedly")

        let beforeClosing = workspace.queueSharedRendersForVerification
        queue.pause()
        try require(workspace.queuePresentationPendingForVerification, "Closing test has no scheduled presentation")
        workspace.isClosing = true
        try require(!workspace.queuePresentationPendingForVerification, "Closing did not cancel scheduled presentation")
        workspace.isClosing = false
        queue.pause()
        try await waitUntil("New presentation after canceled ticket") { !workspace.queuePresentationPendingForVerification }
        try require(workspace.queueSharedRendersForVerification - beforeClosing == 1,
                    "A canceled presentation erased or duplicated a newer window update")
        let resumedStructure = presenter.structuralRefreshesForVerification
        presenter.schedule()
        try await waitUntil("Workspace resume refreshes queue structure") { !workspace.queuePresentationPendingForVerification }
        try require(presenter.structuralRefreshesForVerification == resumedStructure + 1,
            "Workspace resume skipped queue structure because the queue revision was unchanged")

        guard let retired = workspace.browsers.values.first(where: { $0 !== primary }) else {
            throw UIVerification.Failure(message: "Retired presentation pane is missing")
        }
        let retiredRenders = retired.operationProgressRendersForVerification
        queue.pause()
        try require(workspace.closeLastTab(in: retired), "Could not retire pane before scheduled presentation")
        try await waitUntil("Presentation after pane retirement") {
            !workspace.queuePresentationPendingForVerification && retired.queueRevisionCallbacksPendingForVerification == 0
        }
        try require(retired.operationProgressRendersForVerification == retiredRenders && retired.isBrowserSuspended,
                    "A delayed presentation rendered a retired pane")

        let standalone = BrowserViewController(settings: primary.settings)
        standalone.permitsBackgroundVerification = true
        standalone.loadViewIfNeeded()
        defer { standalone.suspendBrowser() }
        try await waitUntil("Standalone queue subscription") { standalone.queueRevisionCallbacksPendingForVerification == 0 }
        let beforeStandalone = standalone.operationProgressRendersForVerification
        queue.pause()
        try await waitUntil("Standalone queue callback") { standalone.queueRevisionCallbacksPendingForVerification == 0 }
        try require(standalone.workspace == nil && standalone.operationProgressRendersForVerification == beforeStandalone + 1,
                    "Window coalescing removed standalone queue presentation")
        _ = queue.resume()
        try await waitUntil("Presentation Resume callbacks") { !workspace.queuePresentationPendingForVerification }
        for pane in Array(workspace.browsers.values) where pane !== primary {
            try require(workspace.closeLastTab(in: pane), "Presentation fixture pane close")
        }
        workspace.activate(primary)
    }

    private static func makePhase(_ root: URL, _ name: String, names: [String], conflicts: [String]) async throws -> Phase {
        let phase = Phase(sourceDirectory: root.appendingPathComponent(name + "/Source", isDirectory: true),
                          destination: root.appendingPathComponent(name + "/Destination", isDirectory: true))
        try await Task.detached {
            try FileManager().createDirectory(at: phase.sourceDirectory, withIntermediateDirectories: true)
            try FileManager().createDirectory(at: phase.destination, withIntermediateDirectories: true)
            for item in names { try phase.bytes(item).write(to: phase.source(item), options: .withoutOverwriting) }
            for item in conflicts { try Data("Generated existing destination".utf8).write(to: phase.target(item), options: .withoutOverwriting) }
        }.value
        return phase
    }
    private static func requireBytes(_ url: URL, expected: Data) async throws {
        let actual = try await Task.detached { try Data(contentsOf: url) }.value
        try require(actual == expected, "Generated queue destination bytes differ")
    }
    private static func verifyInspector(_ queue: ApplicationTransferQueue, waiting: UUID, review: UUID, continuation: UUID) throws {
        let inspector = TransferQueueInspectionView(frame: NSRect(origin: .zero, size: OperationProgressDetailsView.cardSize))
        let window = NSWindow(contentRect: inspector.frame, styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = inspector
        defer { window.orderOut(nil); window.close() }
        inspector.onClearFinished = { [weak queue] ids in queue?.clearFinishedResults(ids) }
        inspector.update(queue)
        inspector.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        let controls = descendants(inspector)
        guard let table = controls.compactMap({ $0 as? NSTableView }).first,
              let result = table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSButton,
              let cancel = table.view(atColumn: 1, row: 1, makeIfNecessary: true) as? NSButton,
              let clear = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Clear Finished" }),
              !clear.isHidden else {
            throw UIVerification.Failure(message: "Native queue inspector did not materialize waiting/review actions")
        }
        var canceled: UUID?, inspected: UUID?
        var closed = false
        inspector.onCancel = { canceled = $0 }; inspector.onResult = { inspected = $0 }; inspector.onClose = { closed = true }
        let before = queue.state
        cancel.performClick(nil); result.performClick(nil)
        try require(canceled == waiting && inspected == review && result.title == "Review" && table.accessibilityLabel() == "Waiting transfers and recent results"
                    && cancel.accessibilityLabel()?.contains("Cancel waiting") == true && result.isEnabled,
                    "Queue inspector did not prioritize the review cause or expose distinct accessible row actions")
        for control in descendants(inspector).compactMap({ $0 as? NSButton }) where !control.isHiddenOrHasHiddenAncestor && !control.visibleRect.isEmpty {
            let rect = control.convert(control.bounds, to: inspector)
            try require(inspector.bounds.insetBy(dx: -1, dy: -1).contains(rect),
                        "Native queue inspector control clips outside its compact card: \(control.title), \(rect), card=\(inspector.bounds)")
        }
        inspector.focusPrimaryAction()
        try require((window.firstResponder as? NSButton)?.title == "Resume Queue", "Paused queue inspector cannot focus its Resume Queue action")
        guard let finished = queue.results.first(where: {
            $0.outcome.transferIsSettled && $0.outcome.continuation == nil && $0.outcome.result.disposition == .succeeded
        }), queue.results.first(where: { $0.id == continuation })?.outcome.continuation != nil else {
            throw UIVerification.Failure(message: "Clear Finished needs both a completed transfer and a skipped transfer with remaining work")
        }
        clear.performClick(nil)
        try require(queue.state == before && queue.reviewResultID == review
            && !queue.results.contains { $0.id == finished.id } && queue.results.contains { $0.id == review }
            && queue.results.contains { $0.id == continuation },
            "Clearing finished results changed waiting work, the active review or a continuation")
        inspector.cancelOperation(nil)
        try require(closed && queue.state == before, "Closing queue inspection canceled or resumed file work")
    }
    private static func descendantsForReview(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendantsForReview($0) }
    }
    private static func verifyPausedSheet(_ queue: ApplicationTransferQueue, id: UUID,
                                          browser: BrowserViewController, needsAttention: Bool = true) async throws {
        guard let window = browser.view.window else { throw UIVerification.Failure(message: "Paused review host is unavailable") }
        let before = queue.state
        try require(window.attachedSheet == nil,
                    "A stopped or failed transfer opened Results before an explicit Review action")
        if needsAttention { try openAttentionReview(queue, id: id, browser: browser) }
        else {
            browser.validateNavigationButtons()
            try require(queue.reviewResultID == nil && browser.operationResultsButton.title == "Results"
                && !browser.operationResultsButton.isHidden && browser.operationResultsButton.isEnabled,
                "A safe, user-requested Stop did not leave ordinary Results available")
            queue.showResult(id, in: browser)
        }
        guard let sheet = window.attachedSheet else { throw UIVerification.Failure(message: "Paused review has no native Results route") }
        let controls = descendantsForReview(sheet.contentView ?? NSView())
        let buttons = controls.compactMap { $0 as? NSButton }
        try require(buttons.contains { $0.title == "Resume Queue" && $0.isEnabled }
                    && buttons.contains { $0.title == "Reveal Source" && $0.isEnabled }
                    && buttons.contains { $0.title == "Reveal Destination" && $0.isEnabled },
                    "Stopped/failed review lost its safe Resume Queue and captured location routes")
        try require(controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("starts only waiting jobs") },
                    "Resume Queue does not explain that reviewed work stays protected")
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await waitUntil("Paused Results Done did not close its sheet") { window.attachedSheet == nil }
        try require(queue.state == before, "Closing paused Results resumed or changed queued work")
        browser.transferQueueDetails.onClose?()
    }

    @discardableResult
    private static func openAttentionCard(_ queue: ApplicationTransferQueue, id: UUID,
                                          browser: BrowserViewController, reviewEnabled: Bool) throws -> NSButton {
        browser.validateNavigationButtons()
        try require(queue.reviewResultID == id && !browser.operationResultsButton.isHidden
                    && browser.operationResultsButton.isEnabled && browser.operationResultsButton.title == "Needs attention"
                    && browser.operationResultsButton.accessibilityLabel()?.contains("attention") == true,
                    "Pinned transfer attention is unavailable from the native footer")
        let before = queue.state
        browser.operationResultsButton.performClick(nil)
        let host = browser.workspace?.activeBrowser ?? browser
        host.transferQueueDetails.layoutSubtreeIfNeeded()
        let controls = descendantsForReview(host.transferQueueDetails)
        guard let table = controls.compactMap({ $0 as? NSTableView }).first,
              let review = table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSButton else {
            throw UIVerification.Failure(message: "Attention card did not expose the pinned review row")
        }
        try require(!host.operationDetailsContainer.isHidden && !host.transferQueueDetails.isHidden
                    && host.view.window?.attachedSheet == nil && queue.state == before
                    && review.title == "Review" && review.isEnabled == reviewEnabled,
                    "Opening in-window attention changed work or misrepresented guarded Review availability")
        if !reviewEnabled {
            try require(controls.compactMap({ $0 as? NSTextField }).contains {
                $0.stringValue.contains("Review actions wait")
            }, "Busy attention did not explain why Review must wait for the current operation")
        }
        return review
    }

    private static func openAttentionReview(_ queue: ApplicationTransferQueue, id: UUID,
                                            browser: BrowserViewController) throws {
        let review = try openAttentionCard(queue, id: id, browser: browser, reviewEnabled: true)
        review.performClick(nil)
        try require(browser.view.window?.attachedSheet != nil,
                    "The explicit attention Review action did not open its guarded Results")
    }

    private static func verifyAttentionInEmptyWindow(_ queue: ApplicationTransferQueue, id: UUID,
                                                     settings: BrowserSettings, engine: RecoverableFileOperations) throws {
        let peer = BrowserViewController(settings: settings)
        let board = NSPasteboard.withUniqueName()
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.pinsController = BrowserPinsController(stateDirectory: nil)
        peer.transferPasteboard = board
        peer.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
        peer.recoverableFileOperations = engine
        let window = BrowserWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.isRestorable = false
        window.browser = peer; window.contentViewController = peer
        defer { peer.suspendBrowser(); window.orderOut(nil); window.close(); board.releaseGlobally() }
        try require(peer.lastOperationResult == nil, "The new attention window unexpectedly inherited local result history")
        _ = try openAttentionCard(queue, id: id, browser: peer, reviewEnabled: true)
        try require(queue.reviewResultID == id && peer.lastOperationResult == nil,
                    "Inspecting shared attention silently replaced the new window's local history")
    }
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw UIVerification.Failure(message: message) }
    }
    private static func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try require(condition(), message)
    }
    private struct ClipboardSnapshot: Equatable {
        let generation: Int
        let types: [[NSPasteboard.PasteboardType]]
        let data: [[Data?]]
        init(_ board: NSPasteboard) {
            generation = board.changeCount
            let items = board.pasteboardItems ?? []
            types = items.map(\.types)
            data = items.map { item in item.types.map { item.data(forType: $0) } }
        }
    }
    @MainActor private final class Gate {
        private(set) var entered = false
        private var conflicts: [TransferConflict] = []
        private var answerContinuation: CheckedContinuation<[UUID: TransferConflictResolution]?, Never>?
        private var suspension: CheckedContinuation<Void, Never>?
        func answer(_ conflicts: [TransferConflict]) async -> [UUID: TransferConflictResolution]? {
            self.conflicts = conflicts; entered = true
            return await withCheckedContinuation { answerContinuation = $0 }
        }
        func suspend() async { entered = true; await withCheckedContinuation { suspension = $0 } }
        func release(resolvingWith resolution: TransferConflictResolution = .skip) {
            answerContinuation?.resume(returning: Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, resolution) }))
            answerContinuation = nil
            suspension?.resume(); suspension = nil
        }
    }
    @MainActor private final class LeaseProbe {
        weak var value: FolderAccessLease?
        init(_ value: FolderAccessLease?) { self.value = value }
    }
    private final class LeaseBackend: FolderAccessBackend, @unchecked Sendable {
        func startAccess(to url: URL) -> Bool { true }
        func stopAccess(to url: URL) {}
        func bookmark(for url: URL) throws -> Data { Data(url.absoluteString.utf8) }
        func resolve(_ bookmark: Data) throws -> FolderBookmarkResolution {
            guard let value = String(data: bookmark, encoding: .utf8), let url = URL(string: value), url.isFileURL else {
                throw FileOperationFailure.invalidRequest
            }
            return FolderBookmarkResolution(url: url, isStale: false)
        }
    }
}
#endif
