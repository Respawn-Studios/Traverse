import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations

@MainActor
extension BrowserViewController {
    // A grouping summary is observational, never an Undo capability. Treat a
    // newer unresolved group as a review barrier rather than skipping it and
    // undoing an unrelated older operation. The typed facade rechecks authority.
    private enum FileUndoCandidate {
        case ordinary(OperationRecoveryRecord)
        case review(OperationRecoveryRecord)
        case grouping(OperationRecoveryRecord, undo: Bool)
        case textVersions(OperationRecoveryRecord)

        var record: OperationRecoveryRecord {
            switch self {
            case .ordinary(let record), .review(let record), .grouping(let record, _), .textVersions(let record): record
            }
        }
    }
    private var nextFileUndoCandidate: FileUndoCandidate? {
        guard !isRecoveryHistoryOutdated else { return nil }
        if let engine = recoverableFileOperations, operationCoordinator.transfers.hasPendingRecoveryRefresh(for: engine) { return nil }
        for record in recoveryRecords {
            if record.kind == .textRevision {
                if ["undone", "notApplied"].contains(record.state) { continue }
                return .textVersions(record)
            }
            if record.kind == .selectionGroup {
                if ["undone", "closedRetained", "cleaned"].contains(record.state) { continue }
                return .grouping(record, undo: record.state == "completed")
            }
            if record.canUndo { return .ordinary(record) }
            if record.kind == .groupedCopy && ["active", "needsReview"].contains(record.state) {
                return .review(record)
            }
            // A recorded change or inverse may still need verification. An
            // explicit Undo should address that operation before older work.
            if ["mutating", "needsReview", "undoing"].contains(record.state),
               record.locationCheck != nil || record.canRecover || record.canRestoreOriginalArchive
                   || record.requiresManualTrashReview || record.selectedTrashRestoreNeedsCheck {
                return .review(record)
            }
        }
        return nil
    }
    var fileUndoCommandTitle: String {
        if case .review? = nextFileUndoCandidate { return "Review Latest File Operation…" }
        return "Undo File Operation"
    }
    private var admittedFileUndoCandidate: FileUndoCandidate? {
        guard !isBrowserSuspended, !isReadOnlyFileSession, hasFileCommandFocus,
              !(view.window?.firstResponder is NSTextView), canRunExclusiveFileCommand,
              view.window?.attachedSheet == nil, let candidate = nextFileUndoCandidate,
              !isSFTPLocation || !sftpFileActions.blocksImplicitUndo(for: candidate.record),
              !isSMBLocation || !smbFileActions.blocksImplicitUndo(for: candidate.record) else { return nil }
        if case .ordinary(let record) = candidate, !NativeLocalProtectionPolicy.permitsTrashRecovery(record) { return nil }
        return candidate
    }
    var canUndoFileOperation: Bool { admittedFileUndoCandidate != nil }
    #if DEBUG
    var fileUndoCandidateForVerification: OperationRecoveryRecord? { nextFileUndoCandidate?.record }
    #endif

    func inspectOperationRecovery(loadMore: Bool = false) {
        if loadMore { readOperationRecovery(loadMore: true); return }
        guard let engine = recoverableFileOperations else { return }
        operationCoordinator.refreshRecoveryHistory(for: engine, including: self)
    }

    private func openRecoveryReviews(for engine: RecoverableFileOperations) -> [BrowserViewController] {
        let panes = workspace.map { Array($0.browsers.values) } ?? [self]
        return panes.filter { !$0.isBrowserSuspended && $0.recoverableFileOperations === engine && $0.recoveryWindow?.isClosed == false }
    }

    /// Pagination belongs to this workspace; a changed journal head is shared
    /// with every open window using the same engine.
    func markRecoveryHistoryChanged(for engine: RecoverableFileOperations) {
        guard operationHistory.inspectedHistoryEngine === engine else { return }
        recoveryHistoryReadiness = .changed
        refreshWorkspaceRecoveryPresentation()
    }

    func readOperationRecovery(loadMore: Bool = false) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, let engine = recoverableFileOperations else { return }
        guard !loadMore || !isRecoveryHistoryOutdated else { return }
        let showsAttention = recoveryWindow?.isShowingAttention == true
        let reviews = openRecoveryReviews(for: engine)
        let selections = Set(reviews.compactMap { $0.recoveryWindow?.recordIDToKeepOnRefresh })
        let page: OperationRecoveryPage = if loadMore { showsAttention ? .attention : .history }
            else { (reviews.isEmpty && recoveryUnfinishedCount == 0) ? .history : .historyWithAttention(keeping: selections) }
        let cursor = loadMore ? (showsAttention ? operationHistory.attentionNextCursor : recoveryNextCursor) : nil
        if loadMore && cursor == nil { return }
        let inspectionWindow = view.window
        let hadWindow = inspectionWindow != nil
        guard let inspectionToken = operationCoordinator.beginInspection() else { return }
        let coordinator = operationCoordinator
        let history = operationHistory
        let acknowledgements = Set(settings.operationReviewAcknowledgements)
        history.beginRecoveryInspection(inspectionToken, owner: paneID)
        history.recoveryInspectionTask = Task { [weak self, weak inspectionWindow] in
            defer {
                coordinator.finishInspection(inspectionToken)
                history.finishRecoveryInspection(inspectionToken)
            }
            do {
                let inspection = try await engine.inspectExistingHistory(after: cursor, acknowledging: acknowledgements, page: page)
                #if DEBUG
                if !Task.isCancelled, let barrier = self?.beforeRecoveryInspectionReturnsForVerification { await barrier() }
                #endif
                guard let self, !Task.isCancelled, !self.isBrowserSuspended,
                      self.recoverableFileOperations === engine, self.view.window === inspectionWindow,
                      !hadWindow || inspectionWindow != nil else { return }
                if showsAttention && loadMore {
                    guard case .available = inspection.readiness else {
                        self.recoveryWindow?.showAttentionPageUnavailable()
                        return
                    }
                    self.applyRecoveryInspection(inspection, from: engine, mode: .loadEarlierAttention)
                } else {
                    if !loadMore, case .available = inspection.readiness {
                        let currentSelections = Set(self.openRecoveryReviews(for: engine).compactMap { $0.recoveryWindow?.recordIDToKeepOnRefresh })
                        if !currentSelections.isSubset(of: selections.union(inspection.records.map(\.id))) {
                            self.readOperationRecovery()
                            return
                        }
                    }
                    self.applyRecoveryInspection(inspection, from: engine, mode: loadMore ? .loadEarlier : .replace)
                }
                if case .available = inspection.readiness, self.recoveryWindow?.isClosed == false {
                    self.inspectRecoveryRetention()
                }
            } catch {
                guard let self, !Task.isCancelled, !self.isBrowserSuspended,
                      self.recoverableFileOperations === engine, self.view.window === inspectionWindow,
                      !hadWindow || inspectionWindow != nil else { return }
                if showsAttention && loadMore { self.recoveryWindow?.showAttentionPageUnavailable() }
                else {
                    self.recoveryHistoryReadiness = .unavailable
                    self.refreshWorkspaceRecoveryPresentation()
                }
            }
        }
    }

    private enum RecoveryInspectionMode { case replace, loadEarlier, loadEarlierAttention }

    private var isRecoveryHistoryOutdated: Bool {
        guard let inspected = operationHistory.inspectedHistoryEngine, recoverableFileOperations === inspected else { return false }
        switch recoveryHistoryReadiness {
        case .busy, .changed, .inspectionLimited, .unavailable: return true
        default: return false
        }
    }

    private func applyRecoveryInspection(_ inspection: OperationRecoveryInspection,
                                         from engine: RecoverableFileOperations, mode: RecoveryInspectionMode) {
        recoveryHistoryReadiness = inspection.readiness
        if isRecoveryHistoryOutdated {
            refreshWorkspaceRecoveryPresentation()
            return
        }
        if case .available = inspection.readiness {
            operationHistory.inspectedHistoryEngine = engine
            operationCoordinator.transfers.reconcileHistory(inspection.records + inspection.retainedSelections, using: engine)
        } else { operationHistory.inspectedHistoryEngine = nil }
        switch mode {
        case .loadEarlierAttention:
            let fresh = Set(inspection.records.map(\.id))
            operationHistory.attentionRecords.removeAll { fresh.contains($0.id) }
            operationHistory.attentionRecords += inspection.records
            operationHistory.attentionNextCursor = inspection.nextCursor
        case .loadEarlier:
            let fresh = Set(inspection.records.map(\.id))
            recoveryRecords.removeAll { fresh.contains($0.id) }
            recoveryRecords += inspection.records
            refusedRecoveryEntries = Array(Set(refusedRecoveryEntries + inspection.refusedEntries))
                .sorted { $0.path < $1.path }
        case .replace:
            recoveryRecords = inspection.records
            operationHistory.retainedRecoverySelections = inspection.retainedSelections
            refusedRecoveryEntries = inspection.refusedEntries
            operationHistory.attentionRecords = inspection.attentionRecords
            operationHistory.attentionNextCursor = inspection.nextAttentionCursor
        }
        recoveryRecords.sort { $0.createdAt > $1.createdAt }
        if mode != .loadEarlierAttention { recoveryNextCursor = inspection.nextCursor }
        recoveryUnfinishedCount = inspection.unfinishedCount
        operationHistory.currentReviewAcknowledgements = inspection.currentAcknowledgements
        refreshWorkspaceRecoveryPresentation()
        if mode == .replace, case .available = inspection.readiness {
            scheduleBackgroundRecoverySettlementIfNeeded(for: engine)
        }
    }

    func scheduleBackgroundRecoverySettlementIfNeeded(for engine: RecoverableFileOperations) {
        guard !isVerificationSession, !isControlledVerification,
              settings.autoSettleVerifiedOperations,
              !isBrowserSuspended, !isReadOnlyFileSession,
              operationCoordinator.activeOwner == nil,
              operationCoordinator.preparationOwner == nil,
              operationCoordinator.transfers.state.active == nil,
              operationHistory.backgroundRecoverySettlementTask == nil else { return }
        var seen = Set<UUID>()
        var candidates: [OperationRecoveryRecord] = []
        let acknowledged = acknowledgedRecoveries
        for record in recoveryRecords + operationHistory.attentionRecords {
            guard record.requiresReviewAttention,
                  let request = record.locationCheck,
                  seen.insert(record.id).inserted else { continue }
            if let token = record.acknowledgement, acknowledged.contains(token) { continue }
            if operationHistory.attemptedBackgroundSettlements.contains(request) { continue }
            candidates.append(record)
        }
        guard !candidates.isEmpty else { return }
        if operationHistory.attemptedBackgroundSettlements.count > 128 {
            operationHistory.attemptedBackgroundSettlements.removeAll(keepingCapacity: true)
        }
        for candidate in candidates {
            if let request = candidate.locationCheck {
                operationHistory.attemptedBackgroundSettlements.insert(request)
            }
        }
        let roots = chosenCloudRoots
        let locations = Array(Set(candidates.flatMap(\.locations)))
        operationHistory.backgroundRecoverySettlementTask = Task { [weak self] in
            defer { self?.operationHistory.backgroundRecoverySettlementTask = nil }
            guard let self else { return }
            let access = await self.accessLifetime(for: locations)
            defer { withExtendedLifetime(access) {} }
            guard !Task.isCancelled, !self.isBrowserSuspended,
                  self.recoverableFileOperations === engine,
                  self.operationCoordinator.activeOwner == nil else { return }
            let prepOwner = UUID()
            guard self.operationCoordinator.beginPreparation(owner: prepOwner) else { return }
            defer { self.operationCoordinator.finishPreparation(owner: prepOwner) }
            let outcome = await engine.settleVerifiedInterruptedOperations(
                candidates: candidates,
                excluding: Array(Set(roots + self.chosenCloudRoots))
            )
            for item in outcome.settled {
                ApplicationDiagnostics.shared.event(
                    .recovery,
                    .completed,
                    context: .init(.backgroundRecoverySettle),
                    relatedTrace: item.recordID
                )
            }
            guard outcome.settledCount > 0, !Task.isCancelled, !self.isBrowserSuspended,
                  self.recoverableFileOperations === engine else { return }
            self.operationHistory.backgroundRecoverySettlementTask = nil
            self.inspectOperationRecovery()
        }
    }

    private func applyRequestedRecoveryRecord(_ record: OperationRecoveryRecord, from engine: RecoverableFileOperations) {
        operationCoordinator.transfers.reconcileHistory([record], using: engine)
        recoveryRecords.removeAll { $0.id == record.id }
        recoveryRecords.append(record)
        recoveryRecords.sort { $0.createdAt > $1.createdAt }
        if let index = operationHistory.attentionRecords.firstIndex(where: { $0.id == record.id }) {
            operationHistory.attentionRecords[index] = record
        }
        operationHistory.currentReviewAcknowledgements = operationHistory.currentReviewAcknowledgements.filter {
            $0.recordID != record.id
        }
        // Another window can dismiss this exact reminder while the lookup is running.
        if let acknowledgement = record.acknowledgement, settings.operationReviewAcknowledgements.contains(acknowledgement) {
            operationHistory.currentReviewAcknowledgements.insert(acknowledgement)
        }
        refreshWorkspaceRecoveryPresentation()
    }

    private func refreshWorkspaceRecoveryPresentation() {
        if let workspace { workspace.refreshRecoveryPresentations() }
        else { refreshRecoveryPresentation() }
    }

    func refreshRecoveryPresentation() {
        var displayedRecords = recoveryRecords
        if let id = recoveryWindow?.recordIDToKeepOnRefresh, !displayedRecords.contains(where: { $0.id == id }),
           let record = operationHistory.retainedRecoverySelections.first(where: { $0.id == id }) {
            displayedRecords.append(record)
        }
        recoveryWindow?.update(records: displayedRecords, refusedEntries: refusedRecoveryEntries,
                               hasMore: recoveryNextCursor != nil, unfinishedCount: recoveryAttentionCount,
                               historyMessage: operationHistoryMessage,
                               canPrepareHistory: operationHistoryNeedsPreparation, acknowledged: acknowledgedRecoveries,
                               attentionRecords: operationHistory.attentionRecords,
                               hasMoreAttention: operationHistory.attentionNextCursor != nil,
                               historyNeedsRefresh: isRecoveryHistoryOutdated)
        // Startup is observational; sharing the view does not prepare history.
        validateNavigationButtons()
    }

    var hasRecoveryAttention: Bool {
        guard settings.reviewsRecoveryAtStartup, !isReadOnlyFileSession else { return false }
        return recoveryAttentionCount > 0 || recoveryHistoryReadiness == .recoveryRequired
    }

    private var acknowledgedRecoveries: Set<OperationReviewAcknowledgement> {
        operationHistory.currentReviewAcknowledgements.intersection(settings.operationReviewAcknowledgements)
    }

    var recoveryAttentionCount: Int {
        max(0, recoveryUnfinishedCount - acknowledgedRecoveries.count)
    }

    func recoverySummary(for id: UUID) -> OperationRecoveryRecord? {
        recoveryRecords.first { $0.id == id } ?? operationHistory.attentionRecords.first { $0.id == id }
            ?? operationHistory.retainedRecoverySelections.first { $0.id == id } ?? recoveryWindow?.acknowledgedSummary(for: id)
    }

    private func setRecoveryAcknowledged(_ records: [OperationRecoveryRecord], acknowledged: Bool) async throws
        -> Set<OperationReviewAcknowledgement> {
        let acknowledgements = Set(records.compactMap(\.acknowledgement))
        guard !isBrowserSuspended, !isReadOnlyFileSession, !isRecoveryHistoryOutdated, recoveryWindow?.isClosed == false,
              !acknowledgements.isEmpty, acknowledgements.count == records.count,
              acknowledgements.count <= OperationReviewAcknowledgement.limit,
              acknowledgements.allSatisfy({ recoverySummary(for: $0.recordID)?.acknowledgement == $0 }),
              let review = recoveryWindow, let engine = recoverableFileOperations,
              let task = operationCoordinator.beginInspection() else { throw FileOperationFailure.sourceChanged }
        defer { operationCoordinator.finishInspection(task) }
        let snapshot = try await engine.inspectExistingHistory(limit: 1, acknowledging: acknowledgements)
        guard !Task.isCancelled, !isBrowserSuspended, !review.isClosed, recoveryWindow === review,
              recoverableFileOperations === engine, case .available = snapshot.readiness else { throw FileOperationFailure.unavailable }
        let current = snapshot.currentAcknowledgements.intersection(acknowledgements)
        guard !current.isEmpty else { throw FileOperationFailure.sourceChanged }
        guard settings.setOperationReviewsAcknowledged(current, acknowledged: acknowledged) else {
            throw OperationRecoveryWindowController.ReminderFailure.capacity
        }
        if acknowledged { operationHistory.currentReviewAcknowledgements.formUnion(current) }
        else { operationHistory.currentReviewAcknowledgements.subtract(current) }
        refreshWorkspaceRecoveryPresentation()
        inspectOperationRecovery()
        return current
    }

    private func dismissAllRecoveryReminders() async throws -> Set<OperationReviewAcknowledgement> {
        guard !isBrowserSuspended, !isReadOnlyFileSession, !isRecoveryHistoryOutdated,
              let review = recoveryWindow, !review.isClosed, let engine = recoverableFileOperations,
              let task = operationCoordinator.beginInspection() else { throw FileOperationFailure.unavailable }
        defer { operationCoordinator.finishInspection(task) }
        let stored = Set(settings.operationReviewAcknowledgements)
        let snapshot = try await engine.inspectExistingHistory(acknowledging: stored, page: .dismissibleReminders)
        #if DEBUG
        if !Task.isCancelled, let barrier = beforeRecoveryReminderBatchReturnsForVerification { await barrier() }
        #endif
        guard !Task.isCancelled, !isBrowserSuspended, !review.isClosed, recoveryWindow === review,
              recoverableFileOperations === engine,
              case .available = snapshot.readiness, let batch = snapshot.reminderBatch else { throw FileOperationFailure.unavailable }
        let liveInCatalog = Set(settings.operationReviewAcknowledgements.filter { batch.matchesCatalog(of: $0) })
        guard liveInCatalog == stored.filter({ batch.matchesCatalog(of: $0) }) else { throw FileOperationFailure.unavailable }
        guard !batch.exceedsCapacity, settings.setOperationReviewsAcknowledged(batch.records, acknowledged: true,
                discarding: batch.obsolete) else { throw OperationRecoveryWindowController.ReminderFailure.capacity }
        operationHistory.currentReviewAcknowledgements = snapshot.currentAcknowledgements.union(batch.records)
        refreshWorkspaceRecoveryPresentation()
        inspectOperationRecovery()
        return batch.records
    }

    @objc func showOperationRecovery(_ sender: Any?) {
        prepareOperationRecovery(presentingWindow: true)
    }

    private var selectedRecoveryFolder: FileEntry? {
        guard !metadataSearch.isShowingResults, !isOfflineCurrentFolder,
              selectedURLs.count == 1, let url = selectedURLs.first, let index = rowsByURL[url],
              displayedEntries.indices.contains(index), url.deletingLastPathComponent().path == location.directoryURL?.path,
              !ordinaryOperationRequiresFinder([url]) else { return nil }
        let entry = displayedEntries[index]
        return entry.url == url && RecoverableFileOperations.canLookUpRecoveryFolder(entry) ? entry : nil
    }

    var canReviewSelectedRecoveryFolder: Bool {
        !isBrowserSuspended && !isReadOnlyFileSession && !isLoading && isActiveCommandPane && canRunExclusiveFileCommand
            && recoverableFileOperations != nil && viewIfLoaded?.window?.attachedSheet == nil && selectedRecoveryFolder != nil
    }

    @objc func reviewSelectedRecoveryFolder(_ sender: Any?) {
        guard canReviewSelectedRecoveryFolder, let entry = selectedRecoveryFolder, let engine = recoverableFileOperations,
              let window = viewIfLoaded?.window, window.isKeyWindow || isControlledVerification else { return }
        let visit = sessionID, tab = activeID, roots = chosenCloudRoots
        func ownsSelection() -> Bool {
            !isBrowserSuspended && !isReadOnlyFileSession && isActiveCommandPane && sessionID == visit && activeID == tab
                && recoverableFileOperations === engine && viewIfLoaded?.window === window && window.attachedSheet == nil
                && (window.isKeyWindow || isControlledVerification) && selectedRecoveryFolder == entry
        }
        var checkedID: UUID?
        prepareOperation(observing: [entry.url], preventingMaterialization: true, onFinish: { [weak self] in
            guard let self, ownsSelection(), let checkedID else { return }
            openOperationRecovery(recordID: checkedID)
        }) { browser, _, _ in
            guard ownsSelection(), !Task.isCancelled else { return }
            do {
                let recordID = try await engine.recoveryRecordID(for: entry, excluding: Array(Set(roots + browser.chosenCloudRoots)))
                guard ownsSelection(), !Task.isCancelled else { return }
                checkedID = recordID
                if recordID == nil { browser.status.stringValue = "This folder doesn’t match an operation in Traverse’s history." }
            } catch {
                guard ownsSelection(), !Task.isCancelled else { return }
                browser.status.stringValue = "Traverse couldn’t verify this recovery folder. Refresh the listing or review Operation Recovery."
            }
        }
    }

    var canShowOwnedTrash: Bool {
        OwnedTrashFeature.browseAvailable && !isBrowserSuspended && !isReadOnlyFileSession && recoverableFileOperations != nil
    }
    func refreshTrashIndicator(afterChange: Bool = false) {
        guard TrashIndicator.isAvailable, !isVerificationSession, !isBrowserSuspended, !isReadOnlyFileSession else { return }
        operationCoordinator.trashIndicator.refresh(settings.trashIndicator, afterChange: afterChange)
    }
    func noteTrashContentsChanged() {
        guard TrashIndicator.isAvailable, !isVerificationSession, !isBrowserSuspended, !isReadOnlyFileSession else { return }
        operationCoordinator.trashIndicator.noteContentsChanged(settings.trashIndicator)
    }
    func renderTrashIndicator() {
        guard !isBrowserSuspended else { return }
        ownedTrash.updateHomeTrashStatus()
        guard let node = sidebarLayout.root(for: .places)?.children?.first(where: { $0.action == .openTrash }) else { return }
        let row = outline.row(forItem: node)
        if row >= 0, !outline.tableColumns.isEmpty {
            outline.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
        }
    }
    @objc func showOwnedTrash(_ sender: Any?) {
        guard canShowOwnedTrash else { return }
        ownedTrash.show()
    }
    private func prepareOperationRecovery(presentingWindow: Bool, refreshingHistory: Bool = true) {
        guard !isReadOnlyFileSession, recoverableFileOperations != nil else { return }
        if recoveryWindow == nil {
            recoveryWindow = OperationRecoveryWindowController(
                onUndo: { [weak self] record in self?.startRecoveryOperation(record, rollback: false) },
                onRecover: { [weak self] record in self?.startRecoveryOperation(record, rollback: true) },
                onRefresh: { [weak self] in self?.inspectOperationRecovery() },
                onCleanup: { [weak self] record in self?.confirmRecoveryCleanup(record) },
                onCompact: { [weak self] in self?.compactOperationJournal() },
                onInspectRetention: { [weak self] id in self?.inspectRecoveryRetention(id) },
                onLoadMore: { [weak self] in self?.inspectOperationRecovery(loadMore: true) },
                onReviewCopiedFiles: { [weak self] record in self?.openGroupedCopyRecovery(record) },
                onPrepareHistory: { [weak self] in self?.prepareOperationHistoryForReview(host: self?.recoveryWindow?.window) },
                onReviewGrouping: { [weak self] record in self?.showSelectionGroupResults(recordID: record.id) },
                onReviewTextVersions: LocalTextEditorFeature.ordinaryEnabled ? { [weak self] record in
                    guard let self else { return }
                    ApplicationLocalTextEditors.shared.review(record, from: self, in: self.recoveryWindow?.window)
                } : nil,
                onCheckTrashRestore: OwnedTrashFeature.singleItemRestoreAvailable ? { [weak self] record in
                    self?.ownedTrash.checkRestore(record)
                } : nil,
                onCheckLocations: { [weak self] record in
                    guard let self else { throw FileOperationFailure.unavailable }
                    return try await self.checkRecoveryLocations(record)
                },
                onVerifyOutcome: { [weak self] record, verification in
                    guard let self else { throw FileOperationFailure.unavailable }
                    try await self.verifyRecoveryOutcome(record, verification: verification)
                },
                onShowLogs: { [weak self] record in
                    guard let self else { return }
                    TraverseHelpController.shared.showOperationLogs(record.id, from: self)
                }, onSetAcknowledged: { [weak self] records, acknowledged in
                    guard let self else { throw FileOperationFailure.unavailable }
                    return try await self.setRecoveryAcknowledged(records, acknowledged: acknowledged)
                }, onDismissAllReminders: { [weak self] in
                    guard let self else { throw FileOperationFailure.unavailable }
                    return try await self.dismissAllRecoveryReminders()
                })
            recoveryWindow?.onSelectedRecordChange = { [weak self] id in
                guard let self else { return }
                if recoveryWindow?.selectedStorageRecordID == nil { retentionInspectionTask?.cancel() }
                guard let controller = groupedCopyRecoveryWindow, controller.recordID != id else { return }
                controller.showUnavailable("The selected operation changed. Select this job in Operation Recovery and open its review again.")
            }
            recoveryWindow?.onClose = { [weak self] in
                // This snapshot also serves Undo in the browser's other panes.
                // Closing its optional review must not cancel their refresh.
                self?.recoveryLookupTask?.cancel()
                self?.retentionInspectionTask?.cancel()
                self?.groupedCopyRecoveryWindow?.close()
                self?.selectionGroupWindow?.close()
            }
        }
        recoveryWindow?.beginReview()
        if let window = recoveryWindow?.window { ToolWindowChrome.install(in: window, settings: settings) }
        refreshRecoveryPresentation()
        if presentingWindow && !isControlledVerification {
            recoveryWindow?.showWindow(nil)
            recoveryWindow?.window?.makeKeyAndOrderFront(nil)
        }
        if refreshingHistory { inspectOperationRecovery() }
    }

    @objc func undoFileOperation(_ sender: Any?) {
        guard let candidate = admittedFileUndoCandidate else { return }
        let checkingCatalog = isSFTPLocation || isSMBLocation
        switch candidate {
        case .ordinary(let record):
            if record.canUndoApplicationGroupedCopy, AppFeatureAvailability.policy.edition == .development,
               !TraverseAccessPolicy.requiresFolderSelection {
                undoApplicationGroupedCopy(record, engine: recoverableFileOperations, checkingCatalog: checkingCatalog)
            } else {
                startRecoveryOperation(record, rollback: false, checkingUndoCatalog: checkingCatalog)
            }
        case .review(let record): openOperationRecovery(recordID: record.id)
        case .textVersions(let record): startRecoveryOperation(record, rollback: false)
        case .grouping(let record, let undo):
            if undo { beginSelectionGroupUndo(recordID: record.id, checkingCatalogOf: checkingCatalog ? record : nil) }
            else { showSelectionGroupResults(recordID: record.id) }
        }
    }

    private func undoApplicationGroupedCopy(_ record: OperationRecoveryRecord, engine: RecoverableFileOperations?,
                                            checkingCatalog: Bool) {
        guard let engine, startOperationPresentation("Undoing Copy…", delaysIndicator: true),
              let owner = operationPresentationID else { return }
        let tab = activeID, visit = sessionID
        let progress = operationProgressSink
        let coordinator = operationCoordinator, cloudRoots = chosenCloudRoots
        operationTask = Task { [weak self] in
            guard let self else { coordinator.finish(owner: owner); return }
            let outcome = if checkingCatalog {
                await engine.undo(checked: record, chosenCloudRoots: cloudRoots, requiringApplicationGroup: true, progress: progress)
            } else {
                await engine.undoApplicationGroupedCopy(recordID: record.id, chosenCloudRoots: cloudRoots, progress: progress)
            }
            coordinator.transfers.retireContinuations(afterGroupedUndo: outcome, using: engine)
            let stoppedBeforeChanges = OperationResultDescription(result: outcome.result,
                transferIsSettled: outcome.transferIsSettled).isVerifiedStopWithoutChanges
            completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit, refreshOrigin: !stoppedBeforeChanges)
        }
    }

    /// Review one captured record through the current live browser. Inspection
    /// is bounded and observational; Undo/Restore still acquire the writer lane.
    func openOperationRecovery(recordID: UUID, presentingWindow: Bool = true,
                               onUnavailable: (() -> Void)? = nil,
                               onSelected: ((OperationRecoveryRecord) -> Void)? = nil) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, canRunExclusiveFileCommand,
              view.window?.attachedSheet == nil, let engine = recoverableFileOperations,
              let inspectionToken = operationCoordinator.beginInspection() else { return }
        prepareOperationRecovery(presentingWindow: presentingWindow, refreshingHistory: false)
        let coordinator = operationCoordinator
        guard let controller = recoveryWindow else { coordinator.finishInspection(inspectionToken); return }
        controller.requestSelection(recordID: recordID)
        let inspectionWindow = view.window
        let hadWindow = inspectionWindow != nil
        // An exact link belongs to this review window. Siblings and the
        // workspace's recent-history refresh have separate lifetimes.
        let previous = recoveryLookupTask
        previous?.cancel()
        recoveryLookupID = inspectionToken
        recoveryLookupTask = Task { [weak self, weak controller, weak inspectionWindow] in
            defer {
                coordinator.finishInspection(inspectionToken)
                if let self, self.recoveryLookupID == inspectionToken {
                    self.recoveryLookupID = nil
                    self.recoveryLookupTask = nil
                    if controller?.isClosed == true, !self.isBrowserSuspended,
                       self.recoverableFileOperations === engine, self.view.window === inspectionWindow,
                       !hadWindow || inspectionWindow != nil {
                        self.inspectOperationRecovery()
                    }
                }
            }
            await previous?.value
            guard !Task.isCancelled, controller?.isRequestingRecord(recordID) == true else { return }
            let inspection: OperationRecoveryInspection?
            do {
                inspection = try await engine.inspectExistingHistory(limit: 1, page: .record(recordID))
            } catch { inspection = nil }
            #if DEBUG
            if !Task.isCancelled, let barrier = self?.beforeRecoveryInspectionReturnsForVerification { await barrier() }
            #endif
            guard let self, let controller, !Task.isCancelled, !self.isBrowserSuspended, self.recoveryLookupID == inspectionToken,
                  self.recoveryWindow === controller, self.recoverableFileOperations === engine,
                  self.view.window === inspectionWindow, !hadWindow || inspectionWindow != nil,
                  controller.isRequestingRecord(recordID) else { return }
            if let inspection, case .available = inspection.readiness, let record = inspection.records.first, record.id == recordID {
                controller.confirmRequestedRecord(recordID)
                self.applyRequestedRecoveryRecord(record, from: engine)
                if controller.selectedRecordID == recordID {
                    self.inspectRecoveryRetention(recordID)
                    onSelected?(record)
                }
                return
            }
            let message = switch inspection?.readiness {
            case .some(.available), .some(.absent): "The requested operation is unavailable in this history. Its result and reported locations remain available. No recovery action has started."
            case .some(.busy): "Operation history is in use. Open this result again after the current work finishes."
            default: "The requested operation could not be read. Existing data was preserved."
            }
            controller.showRequestedRecordUnavailable(message)
            onUnavailable?()
        }
    }

    var operationHistoryMessage: String? {
        switch recoveryHistoryReadiness {
        case .absent, .available(catalogVersion: 3), .available(catalogVersion: 4), .available(catalogVersion: 7), .available(catalogVersion: 9), .available(catalogVersion: 10): nil
        case .available: "Earlier operation history is available. It will be updated only when you choose an operation."
        case .legacyImportRequired: "Earlier operation history is preserved and needs explicit preparation before review."
        case .initializationIncomplete: "Operation history setup is incomplete. Existing data was preserved."
        case .busy: isRecoveryHistoryOutdated ? "Operation history is in use. Showing last checked results. Use Refresh to check again."
            : "Operation history is in use. Refresh when it is available."
        case .recoveryRequired: "Operation history needs explicit recovery before it can be reviewed."
        case .inspectionLimited: isRecoveryHistoryOutdated ? "The check didn’t finish. Showing last checked results. Use Refresh to check again."
            : "Operation history inspection could not finish. Existing history was preserved."
        case .changed: isRecoveryHistoryOutdated ? "Operation history changed. Showing last checked results. Use Refresh to check again."
            : "Operation history changed during inspection. Refresh to inspect it again."
        case .unavailable: isRecoveryHistoryOutdated ? "Operation history couldn’t be read. Showing last checked results. Use Refresh to check again."
            : "Operation history could not be read. Existing records were preserved."
        }
    }

    var operationHistoryNeedsPreparation: Bool {
        switch recoveryHistoryReadiness {
        case .legacyImportRequired, .initializationIncomplete, .recoveryRequired, .available(catalogVersion: 2): true
        default: false
        }
    }

    func startRecoveryOperation(_ record: OperationRecoveryRecord, rollback: Bool,
                                checkingUndoCatalog: Bool = false,
                                presentsResult: Bool = true,
                                qaOwnedTrashOriginals: [URL]? = nil,
                                ownedTrashEntryID: Int? = nil,
                                ownedTrashAlternateName: String? = nil,
                                onComplete: ((RecoverableOperationResult) -> Void)? = nil) {
        if !NativeLocalProtectionPolicy.permitsTrashRecovery(record) {
            status.stringValue = OrdinaryNativeTrashFeature.recoveryHoldMessage
            showOperationRecovery(nil)
            return
        }
        let qaTrash = GeneratedSandboxReview.ownedTrashRequested
        if ownedTrashEntryID != nil {
            guard !rollback, OwnedTrashFeature.singleItemRestoreAvailable, record.kind == .ordinary,
                  record.operation == "Move to Trash" else { return }
        }
        if qaTrash {
            guard GeneratedSandboxReview.ownedTrashPhase == .resolve,
                  GeneratedSandboxReview.ownedTrashRuntimeReady,
                  !rollback, record.kind == .ordinary, record.operation == "Move to Trash",
                  record.canUndo, let originals = qaOwnedTrashOriginals,
                  GeneratedSandboxReview.ownedTrashGroupAllowed(originals),
                  originals.allSatisfy({ record.locations.contains($0) }) else { return }
        }
        if record.kind == .textRevision {
            guard !isBrowserSuspended, !isReadOnlyFileSession, canRunExclusiveFileCommand,
                  let host = view.window, host.attachedSheet == nil else { return }
            guard LocalTextEditorFeature.ordinaryEnabled else {
                status.stringValue = "This saved text change needs the editor’s version review. Its recorded versions are preserved."
                showOperationRecovery(nil)
                return
            }
            ApplicationLocalTextEditors.shared.review(record, from: self, in: host)
            return
        }
        if record.kind == .selectionGroup {
            if !rollback, record.canUndo { beginSelectionGroupUndo(recordID: record.id) }
            else { showSelectionGroupResults(recordID: record.id) }
            return
        }
        if record.kind == .groupedCopy {
            guard !rollback, record.canUndo, !isBrowserSuspended, !isReadOnlyFileSession,
                  canRunExclusiveFileCommand, let host = view.window, host.attachedSheet == nil,
                  let engine = recoverableFileOperations else { return }
            // Cmd-Z and the menu capture a job without an inspector selection.
            // Select that exact job through bounded fresh inspection before
            // presenting review; opening this review does not authorize Undo.
            openOperationRecovery(recordID: record.id, onSelected: { [weak self, weak host] selected in
                guard let self, let host, !self.isBrowserSuspended, !self.isReadOnlyFileSession,
                      self.view.window === host, host.attachedSheet == nil,
                      self.recoverableFileOperations === engine, self.canRunExclusiveFileCommand,
                      selected.id == record.id, selected.kind == .groupedCopy, selected.canUndo else { return }
                self.openGroupedCopyRecovery(selected)
            })
            return
        }
        guard !isBrowserSuspended, !isReadOnlyFileSession, canRunExclusiveFileCommand,
              let host = view.window, host.attachedSheet == nil,
              let engine = recoverableFileOperations,
              rollback ? (record.canRecover || record.canRestoreOriginalArchive) : record.canUndo else { return }
        if !isControlledVerification && (presentsResult || TraverseAccessPolicy.requiresFolderSelection) {
            host.makeKeyAndOrderFront(nil)
        }
        let tab = activeID, visit = sessionID
        let capturedCloudRoots = chosenCloudRoots
        let coordinator = operationCoordinator, preparation = UUID()
        guard coordinator.beginPreparation(owner: preparation) else { return }
        operationPreparationID = preparation
        status.stringValue = "Checking folder access…"
        operationPreparationTask = Task { [weak self, weak host] in
            guard let self else { coordinator.finishPreparation(owner: preparation); return }
            defer {
                coordinator.finishPreparation(owner: preparation)
                if self.operationPreparationID == preparation {
                    self.operationPreparationID = nil; self.operationPreparationTask = nil
                }
                self.validateNavigationButtons(); self.consumePendingDirectoryRefresh()
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.isBrowserSuspended && self.activeID == tab && self.sessionID == visit
                    && self.view.window === host && host?.attachedSheet == nil
                    && self.recoverableFileOperations === engine && coordinator.preparationOwner == preparation
            }
            do {
                guard isCurrent(), let host else { throw CancellationError() }
                let selected: OwnedTrashRestorePlan? = if let ownedTrashEntryID {
                    try await engine.prepareOwnedTrashRestore(recordID: record.id, entryID: ownedTrashEntryID,
                        alternateName: ownedTrashAlternateName)
                } else { nil }
                let requirement = rollback || selected != nil ? nil : try await engine.undoAccessRequirement(recordID: record.id)
                guard isCurrent() else { throw CancellationError() }
                let locations = selected.map { [$0.destinationURL, $0.entry.trashedURL] } ?? record.locations
                var leases = await self.accessLifetime(for: locations).leases
                if let requirement {
                    var selectionRequired = TraverseAccessPolicy.requiresFolderSelection
                    #if DEBUG
                    selectionRequired = selectionRequired || self.requiresUndoFolderSelectionForVerification
                    #endif
                    if selectionRequired && !self.folderAccess.hasSelectedAccess(to: requirement.directory) {
                        guard isCurrent() else { throw CancellationError() }
                        let choice: FolderAccessChoice?
                        #if DEBUG
                        if self.isVerificationSession, let choose = self.undoFolderSelectionForVerification {
                            choice = await choose(requirement.directory)
                        } else {
                            choice = await self.folderAccess.chooseFolder(in: host, initialDirectory: requirement.directory,
                                remember: true, purpose: .undoFileOperation, requiredDirectory: requirement.directory)
                        }
                        #else
                        choice = await self.folderAccess.chooseFolder(in: host, initialDirectory: requirement.directory,
                            remember: true, purpose: .undoFileOperation, requiredDirectory: requirement.directory)
                        #endif
                        guard isCurrent(), let choice else { throw CancellationError() }
                        guard choice.selection.url.isFileURL,
                              choice.selection.url.standardizedFileURL.pathComponents == requirement.directory.standardizedFileURL.pathComponents else {
                            throw FileOperationFailure.accessDenied
                        }
                        leases.append(choice.lease)
                        if case .saved = choice.remembering {
                            await self.refreshRememberedFolderReferences()
                        }
                    } else {
                        let lease = await self.folderAccess.acquireAccess(to: requirement.directory)
                        guard !selectionRequired || lease != nil else { throw FileOperationFailure.accessDenied }
                        if let lease { leases.append(lease) }
                    }
                    // The chooser is an access request, not permission to act
                    // on an old history projection. Re-read the exact record.
                    guard isCurrent(), try await engine.undoAccessRequirement(recordID: record.id) == requirement else {
                        throw CancellationError()
                    }
                }
                guard isCurrent() else { throw CancellationError() }
                guard self.beginPreparedRecoveryOperation(record, rollback: rollback, engine: engine,
                    preparation: preparation, lifetime: .init(leases: leases), tab: tab, visit: visit,
                    qaTrash: qaTrash, presentsResult: presentsResult, selectedTrashRestore: selected,
                    capturedCloudRoots: capturedCloudRoots, checkingUndoCatalog: checkingUndoCatalog,
                    onComplete: onComplete) else {
                    throw FileOperationFailure.unavailable
                }
            } catch {
                // No inverse was submitted. In particular, cancelling a folder
                // grant must not turn a completed operation into Needs Review.
                let cancelled = error is CancellationError
                let outcome = RecoverableOperationResult(result: FileOperationResult(items: [
                    FileOperationOutcome(source: nil, destination: nil,
                        status: cancelled ? .cancelled : .failed((error as? FileOperationFailure) ?? .unsupported), recoveryURLs: [])
                ], cancellationRequested: cancelled), recordID: record.id)
                if !self.isBrowserSuspended, self.view.window === host, self.sessionID == visit {
                    let action = rollback ? "Restore" : "Undo"
                    self.status.stringValue = cancelled ? "\(action) was not started. Your files are unchanged."
                        : "Folder access could not be prepared. No \(action) started; the recorded operation is unchanged."
                }
                onComplete?(outcome)
            }
        }
        validateNavigationButtons()
    }

    private func beginPreparedRecoveryOperation(_ record: OperationRecoveryRecord, rollback: Bool,
                                               engine: RecoverableFileOperations, preparation: UUID,
                                               lifetime: FileAccessLifetimes, tab: UUID, visit: UUID,
                                               qaTrash: Bool, presentsResult: Bool,
                                               selectedTrashRestore: OwnedTrashRestorePlan?,
                                               capturedCloudRoots: [URL],
                                               checkingUndoCatalog: Bool,
                                               onComplete: ((RecoverableOperationResult) -> Void)?) -> Bool {
        let title = rollback ? (record.canRestoreOriginalArchive ? "Restoring original " + record.originalArchiveFormatName + "…" : "Restoring original state…")
            : selectedTrashRestore != nil ? "Restoring selected Trash item…" : "Undoing file operation…"
        guard startOperationPresentation(title, preparation: preparation) else { return false }
        // Transfer the existing preparation to the operation without yielding.
        // The actual worker retains all scope-bearing URLs through its unwind.
        operationPreparationTask = nil; operationPreparationID = nil
        operationTask = Task { [weak self, lifetime] in
            guard let self else { return }
            defer { withExtendedLifetime(lifetime) {} }
            let archiveLocations: [URL]?
            do {
                archiveLocations = selectedTrashRestore != nil ? nil : try await engine.archiveUpdateReferenceLocations(recordID: record.id)
                if let archiveLocations {
                    try await ArchiveOriginalReferences.requireUnreferenced(archiveLocations,
                        names: self.privateNames, retaining: lifetime)
                }
                if qaTrash {
                    guard await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "before") else {
                        throw FileOperationFailure.unavailable
                    }
                }
                try Task.checkCancellation()
            } catch {
                // This is an admission refusal, not a new journal mutation.
                // Complete the ordinary owner/callback even when no engine
                // action starts, so the recovery window cannot stay busy.
                let cancelled = error is CancellationError
                let outcome = RecoverableOperationResult(result: FileOperationResult(items: [
                    FileOperationOutcome(source: nil, destination: nil,
                        status: cancelled ? .cancelled : .failed((error as? FileOperationFailure) ?? .unsupported), recoveryURLs: [])
                ], cancellationRequested: cancelled), recordID: record.id)
                self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit, presentsResult: false)
                let message = qaTrash && !cancelled ? "QA container accounting failed before Restore. No Restore action began."
                    : cancelled ? "Stopped before changing any files."
                    : (error as? ArchiveOriginalReferences.Failure)?.message
                        ?? "This operation could not be checked. Its files and saved versions remain protected."
                self.status.stringValue = message
                self.recoveryWindow?.showRequestedRecordUnavailable(message)
                onComplete?(outcome)
                return
            }
            let names = rollback || selectedTrashRestore != nil ? nil
                : await self.privateNames.prepareMoveUndoNames(operationID: record.id, engine: engine)
            let outcome: RecoverableOperationResult
            if let selectedTrashRestore {
                outcome = await engine.restoreOwnedTrashEntry(selectedTrashRestore,
                    chosenCloudRoots: capturedCloudRoots + self.chosenCloudRoots,
                    progress: self.operationProgressSink)
            } else if rollback, record.canRestoreOriginalArchive {
                outcome = await engine.restoreInterruptedOriginalArchive(recordID: record.id, progress: self.operationProgressSink)
            } else if rollback {
                outcome = await engine.recover(recordID: record.id, chosenCloudRoots: capturedCloudRoots + self.chosenCloudRoots,
                    progress: self.operationProgressSink)
            } else {
                #if DEBUG
                if let beforeOrdinaryUndoWorkerForVerification { await beforeOrdinaryUndoWorkerForVerification() }
                #endif
                let roots = capturedCloudRoots + self.chosenCloudRoots
                if checkingUndoCatalog {
                    outcome = await engine.undo(checked: record, chosenCloudRoots: roots, progress: self.operationProgressSink)
                } else {
                    outcome = await engine.undo(recordID: record.id, chosenCloudRoots: roots, progress: self.operationProgressSink)
                }
                self.operationCoordinator.transfers.retireContinuations(afterOrdinaryUndo: outcome, of: record, using: engine)
            }
            var qaCounted = true
            if qaTrash {
                qaCounted = await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "after")
                if outcome.result.disposition != .succeeded {
                    GeneratedSandboxReview.stopOwnedTrashQualification()
                }
            }
            await self.privateNames.finishMoveNames(names, engine: engine)
            var v7ContainerVerified = true
            if !rollback, record.operation == "Download", GeneratedSandboxReview.v7DownloadAdmitted {
                v7ContainerVerified = await GeneratedSandboxReview.accountV7Container(phase: "after")
            }
            let stoppedBeforeChanges = OperationResultDescription(result: outcome.result,
                transferIsSettled: outcome.transferIsSettled).isVerifiedStopWithoutChanges
            let cloudRefusedBeforeChanges = outcome.transferIsSettled && outcome.result.disposition == .failed
                && outcome.result.items.contains { $0.role == .job && $0.status == .failed(.cloudOperationUnsupported) }
            self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit,
                presentsResult: presentsResult, refreshOrigin: !stoppedBeforeChanges && !cloudRefusedBeforeChanges)
            if record.operation == "Move to Trash" { self.noteTrashContentsChanged() }
            if !v7ContainerVerified {
                self.status.stringValue = "QA container accounting is incomplete after Undo. Stop this qualification and review the recorded result."
            }
            if !qaCounted {
                self.status.stringValue = "QA container accounting is incomplete after Restore. Stop this qualification and review the recorded result."
            }
            if let original = archiveLocations?.first {
                ArchiveOriginalReferences.refresh(original, in: self.operationCoordinator)
            }
            onComplete?(outcome)
        }
        return true
    }

    /// Historical review is bound to a live pane, engine and selected record,
    /// rather than to the folder or tab that happens to be browsed now.
    func openGroupedCopyRecovery(_ record: OperationRecoveryRecord) {
        guard record.kind == .groupedCopy, !isBrowserSuspended, !isReadOnlyFileSession,
              let engine = recoverableFileOperations, let host = view.window,
              let history = recoveryWindow, history.selectedRecordID == record.id else { return }
        if let old = groupedCopyRecoveryWindow, old.recordID != record.id || old.isClosed { old.close() }
        if groupedCopyRecoveryWindow == nil {
            let controller = GroupedCopyRecoveryWindowController(recordID: record.id,
                onAction: { [weak self] action, review, generation in
                    self?.startGroupedCopyRecovery(action: action, review: review, presentationID: generation)
                }, onUndo: { [weak self] review, generation in
                    self?.startGroupedCopyRecovery(action: nil, review: review, presentationID: generation)
                }, onRefresh: { [weak self] in
                    guard let self, let controller = self.groupedCopyRecoveryWindow,
                          let record = self.recoverySummary(for: controller.recordID),
                          let engine = self.recoverableFileOperations, let host = self.view.window,
                          let history = self.recoveryWindow else { return }
                    self.refreshGroupedCopyRecovery(record, controller: controller, engine: engine, host: host, history: history)
                })
            controller.onClose = { [weak self, weak controller] in
                if self?.groupedCopyRecoveryWindow === controller { self?.groupedCopyRecoveryWindow = nil }
            }
            controller.hostObservation = BrowserNotificationObservation(name: NSWindow.willCloseNotification, object: host) { [weak controller] _ in
                Task { @MainActor [weak controller] in controller?.close() }
            }
            groupedCopyRecoveryWindow = controller
        }
        guard let controller = groupedCopyRecoveryWindow else { return }
        if let window = controller.window { ToolWindowChrome.install(in: window, settings: settings) }
        if !isControlledVerification { controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil) }
        if !controller.isBusy {
            refreshGroupedCopyRecovery(record, controller: controller, engine: engine, host: host, history: history)
        }
    }

    private func groupedReviewIsCurrent(_ controller: GroupedCopyRecoveryWindowController,
        engine: RecoverableFileOperations, host: NSWindow, history: OperationRecoveryWindowController) -> Bool {
        !isBrowserSuspended && !isReadOnlyFileSession && view.window === host
            && recoverableFileOperations === engine && recoveryWindow === history
            && history.selectedRecordID == controller.recordID
            && groupedCopyRecoveryWindow === controller && !controller.isClosed
    }

    private var groupedReviewAccessRoots: [URL] {
        (location.directoryURL.map { [$0] } ?? []) + rememberedFolders.compactMap(\.url)
    }

    private func refreshGroupedCopyRecovery(_ record: OperationRecoveryRecord,
        controller: GroupedCopyRecoveryWindowController, engine: RecoverableFileOperations,
        host: NSWindow, history: OperationRecoveryWindowController) {
        guard groupedReviewIsCurrent(controller, engine: engine, host: host, history: history),
              !controller.isBusy else { return }
        guard let inspectionToken = operationCoordinator.beginInspection() else { return }
        let coordinator = operationCoordinator
        let generation = controller.beginLoading()
        let roots = record.locations + groupedReviewAccessRoots
        controller.inspectionTask = Task { [weak self, weak controller] in
            defer { coordinator.finishInspection(inspectionToken) }
            guard let self, let controller else { return }
            let access = await self.accessLifetime(for: roots)
            defer { withExtendedLifetime(access) {} }
            do {
                guard !Task.isCancelled, controller.inspectionID == generation,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else { return }
                let review = try await engine.prepareGroupedRecovery(recordID: record.id)
                guard !Task.isCancelled, controller.inspectionID == generation,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else { return }
                guard review.items.count <= 1024 else {
                    controller.showUnavailable("This job exceeds the review limit. Existing files remain preserved."); return
                }
                let itemAccess = await self.accessLifetime(for: review.items.flatMap {
                    [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()]
                })
                guard !Task.isCancelled, controller.inspectionID == generation,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else { return }
                controller.update(review, retaining: FileAccessLifetimes(leases: access.leases + itemAccess.leases))
                controller.inspectionTask = nil
            } catch {
                guard !Task.isCancelled, controller.inspectionID == generation,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else { return }
                controller.showUnavailable("Current copied-file evidence could not be read. Check folder access and refresh the review. Existing data remains preserved.")
            }
        }
    }

    private static func sameGroupedReview(_ lhs: GroupedCopyRecoveryReview, _ rhs: GroupedCopyRecoveryReview) -> Bool {
        lhs.recordID == rhs.recordID && lhs.revision == rhs.revision && lhs.state == rhs.state
            && lhs.availableActions == rhs.availableActions && lhs.canUndo == rhs.canUndo
            && lhs.items.count == rhs.items.count && zip(lhs.items, rhs.items).allSatisfy { pair in
                let (left, right) = pair
                return left.id == right.id && left.source == right.source && left.destination == right.destination
                    && left.state == right.state && left.protectionReason == right.protectionReason
            }
    }

    /// A nil action requests a fresh guarded Undo. Confirmation consumes the
    /// displayed opaque token; a replacement inspection never grants consent.
    private func startGroupedCopyRecovery(action: CopyRecoveryAction?, review: GroupedCopyRecoveryReview,
                                          presentationID: UUID) {
        guard let controller = groupedCopyRecoveryWindow, let history = recoveryWindow,
              let engine = recoverableFileOperations, let host = view.window,
              groupedReviewIsCurrent(controller, engine: engine, host: host, history: history),
              controller.presentationID == presentationID, controller.review?.revision == review.revision,
              !controller.isBusy else { return }
        guard canRunExclusiveFileCommand, host.attachedSheet == nil, controller.window?.attachedSheet == nil else {
            controller.showNotice("Another operation or dialog is active. Finish it, then choose this action again."); return
        }
        guard action.map({ review.availableActions.contains($0) }) ?? review.canUndo else { return }
        let title = action?.title ?? "Undo Verified Copies"
        guard startOperationPresentation(title + "…") else { return }
        let writer = operationPresentationID
        let tab = activeID, visit = sessionID
        let retainedAccess = controller.retainedAccess
        controller.setWorking("Rechecking current evidence before \(title.lowercased())…")
        operationTask = Task { [weak self] in
            guard let self else { return }
            let access = await self.accessLifetime(for: review.items.flatMap {
                [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()]
            })
            defer { withExtendedLifetime(access) {}; withExtendedLifetime(retainedAccess) {} }
            do {
                guard !Task.isCancelled, self.operationPresentationID == writer,
                      controller.presentationID == presentationID,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else {
                    if self.operationPresentationID == writer { self.finishOperationPresentation() }
                    if self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) {
                        controller.showUnavailable("Review stopped before an action began. Refresh to inspect current evidence.")
                    }
                    return
                }
                let fresh = try await engine.prepareGroupedRecovery(recordID: review.recordID, progress: self.operationProgressSink)
                guard !Task.isCancelled, self.operationPresentationID == writer,
                      controller.presentationID == presentationID,
                      self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else {
                    if self.operationPresentationID == writer { self.finishOperationPresentation() }
                    if self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) {
                        controller.showUnavailable("Review stopped before an action began. Refresh to inspect current evidence.")
                    }
                    return
                }
                guard Self.sameGroupedReview(review, fresh) else {
                    self.finishOperationPresentation()
                    controller.update(fresh, retaining: FileAccessLifetimes(leases: (retainedAccess?.leases ?? []) + access.leases))
                    controller.showNotice("Evidence changed. Review the updated status, then choose an available action again.")
                    return
                }
                // The engine rechecks revision, inventory and one-attempt consent
                // again inside its writer operation, including guarded Undo.
                let outcome: RecoverableOperationResult
                if let action {
                    outcome = await engine.performGroupedRecovery(action: action, from: review, progress: self.operationProgressSink)
                } else {
                    guard fresh.canUndo else { self.finishOperationPresentation(); controller.showUnavailable("Undo is no longer safe. Refresh this review."); return }
                    outcome = await engine.undo(recordID: review.recordID, progress: self.operationProgressSink)
                }
                if action == nil || action == .confirmUndo {
                    self.operationCoordinator.transfers.retireContinuations(afterGroupedUndo: outcome, using: engine)
                }
                // Once dispatched, collect the outcome even if the host retired
                // or Stop was requested while the engine drained its mutation.
                if !self.isBrowserSuspended, self.view.window === host,
                   self.recoverableFileOperations === engine, self.isActiveCommandPane {
                    self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit, recoveryAction: action)
                } else {
                    self.lastOperationResult = outcome.result; self.lastRecoveryRecordID = outcome.recordID
                    self.lastRecoveryAction = action
                    self.lastTransferContinuation = outcome.continuation; self.continuationMoveClipboard = nil
                    if self.operationPresentationID == writer { self.finishOperationPresentation() }
                    self.workspace?.refreshRecoveryViews()
                }
                if self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history),
                   let record = self.recoverySummary(for: review.recordID) {
                    controller.showUnavailable("Reading the completed action’s current evidence…")
                    self.refreshGroupedCopyRecovery(record, controller: controller, engine: engine, host: host, history: history)
                }
            } catch {
                if self.operationPresentationID == writer { self.finishOperationPresentation() }
                guard self.groupedReviewIsCurrent(controller, engine: engine, host: host, history: history) else { return }
                controller.showUnavailable(error is CancellationError
                    ? "Review stopped before an action began. Refresh to inspect current evidence."
                    : "Current evidence could not be rechecked. No recovery action began. Refresh after checking folder access.")
            }
        }
    }

    func beginRecoverableOperation(_ request: FileOperationRequest, title: String, roots: [URL],
                                   observing observation: FileOperationSelection?, engine: RecoverableFileOperations,
                                   moveClipboard: MoveClipboardContext? = nil, metadataPolicy: TransferMetadataPolicy = .strict,
                                   copyExecution: CopyExecutionRequest = .standard,
                                   retaining retainedAccess: FileAccessLifetimes? = nil,
                                   guardedTrash: GuardedTrashSelection? = nil,
                                   completion: (@MainActor (RecoverableOperationResult) -> Void)? = nil,
                                   createdFolderRename: UUID? = nil) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, operationTask == nil else { return }
        if case .trash = request, !NativeLocalProtectionPolicy.regularFileTrashAvailable {
            status.stringValue = OrdinaryNativeTrashFeature.moveHoldMessage
            return
        }
        let qaTrash = GeneratedSandboxReview.ownedTrashRequested
        let releasePreviewTrash: Bool
        if case .trash = request {
            releasePreviewTrash = operationCoordinator.ownsReleasePreviewAdditiveRootEngine(engine)
        } else { releasePreviewTrash = false }
        if qaTrash {
            guard case .trash(let sources) = request,
                  GeneratedSandboxReview.ownedTrashSourceAllowed(sources) else { return }
        }
        switch request {
        case .copy(let sources, let destination), .move(let sources, let destination):
            let move: Bool
            if case .move = request { move = true } else { move = false }
            _ = operationCoordinator.transfers.enqueue(sources: sources, destination: destination, move: move,
                title: title, origin: self, engine: engine, observation: observation, retaining: retainedAccess,
                clipboard: moveClipboard, metadataPolicy: metadataPolicy, copyExecution: move ? .standard : copyExecution)
            return
        case .moveObserved(let selection, let destination):
            _ = operationCoordinator.transfers.enqueue(sources: selection.urls, destination: destination, move: true,
                title: title, origin: self, engine: engine,
                observation: observation.map { selection.combining($0) } ?? selection,
                retaining: retainedAccess, clipboard: moveClipboard, metadataPolicy: metadataPolicy)
            return
        default: break
        }
        let tab = activeID, visit = sessionID, initialCloudRoots = chosenCloudRoots
        guard startOperationPresentation(title, for: request) else { return }
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.inlineRename.creationOperationFinished(createdFolderRename) }
            let lifetime = await self.accessLifetime(for: roots)
            defer { withExtendedLifetime(lifetime) {}; withExtendedLifetime(retainedAccess) {} }
            do {
                if let guardedTrash {
                    guard case .trash(let sources) = request, sources == guardedTrash.selection.urls else {
                        throw FileOperationFailure.invalidRequest
                    }
                } else if case .rename = request {
                    // The spelling-aware engine distinguishes a case alias from
                    // another occupied entry. Legacy conflict preflight cannot.
                } else {
                    let conflicts = try await self.fileOperations.conflicts(for: request, observing: observation,
                        chosenCloudRoots: Array(Set(initialCloudRoots + self.chosenCloudRoots)))
                    guard conflicts.isEmpty else {
                        self.finishOperationPresentation()
                        if !Task.isCancelled, !self.isBrowserSuspended, self.activeID == tab, self.sessionID == visit {
                            self.showOperationError(FileOperationFailure.conflict, beforeFileChanges: true)
                        }
                        return
                    }
                }
                try await self.operationCoordinator.prepareOperationState(for: engine)
                try Task.checkCancellation()
                if releasePreviewTrash {
                    // v9 is selected for every Trash job in this engine, even
                    // file-only jobs. Prepare its existing catalog before native work.
                    let upgrade = await engine.upgradeLocalTextHistory()
                    guard upgrade.status == .succeeded, upgrade.catalogVersion == 10 else {
                        throw FileOperationFailure.unavailable
                    }
                    try Task.checkCancellation()
                }
                if qaTrash {
                    guard case .trash(let sources) = request,
                          GeneratedSandboxReview.ownedTrashSourceAllowed(sources) else {
                        throw FileOperationFailure.invalidRequest
                    }
                    // This fresh generated QA history must explicitly reach
                    // catalog 10 before the first native Trash call.
                    let upgrade = await engine.upgradeLocalTextHistory()
                    guard upgrade.status == .succeeded, upgrade.catalogVersion == 10 else {
                        GeneratedSandboxReview.stopOwnedTrashQualification()
                        throw FileOperationFailure.unavailable
                    }
                    fputs("TRAVERSE_OWNED_TRASH_QA catalog=10\n", stderr)
                    guard await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "before"),
                          GeneratedSandboxReview.ownedTrashSourceAllowed(sources) else {
                        throw FileOperationFailure.unavailable
                    }
                }
                let outcome: RecoverableOperationResult
                if let guardedTrash { outcome = await engine.performGuardedTrash(guardedTrash, progress: self.operationProgressSink) }
                else {
                    outcome = await engine.perform(request, observing: observation,
                        chosenCloudRoots: Array(Set(initialCloudRoots + self.chosenCloudRoots)), progress: self.operationProgressSink)
                }
                var qaCounted = true
                if qaTrash { qaCounted = await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "after") }
                if qaTrash, outcome.result.disposition != .succeeded {
                    GeneratedSandboxReview.stopOwnedTrashQualification()
                }
                self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit, moveClipboard: moveClipboard,
                                                     createdFolderRename: createdFolderRename)
                if case .trash = request { self.noteTrashContentsChanged() }
                if !qaCounted {
                    self.status.stringValue = "QA container accounting is incomplete after Trash. Stop this qualification and review the recorded result."
                }
                completion?(outcome)
            } catch {
                self.finishOperationPresentation()
                if !(error is CancellationError) { self.showOperationError(error) }
            }
        }
    }

    func completeRecoverablePresentation(_ outcome: RecoverableOperationResult, initiatingTab: UUID, visit: UUID,
                                        moveClipboard: MoveClipboardContext? = nil, recoveryAction: CopyRecoveryAction? = nil,
                                        presentsResult: Bool = true, createdFolderRename: UUID? = nil, refreshOrigin: Bool = true) {
        let result = outcome.result
        lastOperationResult = result
        operationHistory.transferIsSettled = outcome.transferIsSettled
        lastRecoveryAction = recoveryAction
        lastTransferContinuation = outcome.continuation
        continuationMoveClipboard = moveClipboard
        lastRecoveryRecordID = outcome.recordID
        finishOperationPresentation(result: result)
        consumeMoveClipboard(moveClipboard, after: result)
        if refreshOrigin {
            refreshDirectoryAfterOperation(result, initiatingTab: initiatingTab, visit: visit,
                                           createdFolderRename: createdFolderRename)
        } else { operationCoordinator.reloadLocalDirectories(affectedBy: result, includingSources: false, excluding: nil) }
        inspectOperationRecovery()
        if presentsResult { presentOperationResult(result, recoveryAction: recoveryAction, transferIsSettled: outcome.transferIsSettled) }
    }

    func chooseTransferConflicts(_ conflicts: [TransferConflict]) async -> [UUID: TransferConflictResolution]? {
        if let prompt = transferConflictPrompt { return await prompt(conflicts) }
        guard let window = view.window else { return nil }
        let (alert, resolutions) = makeTransferConflictAlert(conflicts)
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn ? resolutions() : nil
    }
}

@MainActor
func makeTransferConflictAlert(_ conflicts: [TransferConflict]) -> (NSAlert, () -> [UUID: TransferConflictResolution]) {
        let choices = TransferConflictChoices(conflicts: conflicts)
        let alert = NSAlert()
        alert.messageText = "Choose how to handle \(conflicts.count) existing item\(conflicts.count == 1 ? "" : "s")"
        alert.informativeText = "Skip keeps the destination. Keep Both uses a new numbered name. Replace retains the destination original for Undo. Merge combines folders and keeps unrelated destination items. Changed items stop safely. A merged move leaves skipped or changed items at the source."
        if conflicts.contains(where: { $0.destinationProtectionMessage != nil }) {
            alert.informativeText += " Traverse’s live history is protected; those destinations offer only Skip or Keep Both."
        }
        alert.accessoryView = choices
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        // Do not let automatic focus scroll a virtualized row control into
        // the middle of a newly presented list of conflicts.
        alert.window.initialFirstResponder = alert.buttons.first
        return (alert, { choices.resolutions })
}

@MainActor
private final class TransferConflictChoices: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum BulkAction: String {
        case skip, keepBoth, replace, replaceIfNewer, merge
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    let conflicts: [TransferConflict]
    private(set) var resolutions: [UUID: TransferConflictResolution]
    private let table = NSTableView()
    private let scroll = NSScrollView()

    init(conflicts: [TransferConflict]) {
        self.conflicts = conflicts
        resolutions = Dictionary(uniqueKeysWithValues: conflicts.map { ($0.id, $0.canMerge ? .merge : .keepBoth) })
        super.init(frame: NSRect(x: 0, y: 0, width: 680, height: 420))
        for (id, title, width) in [("item", "Destination & Comparison", 470.0), ("choice", "Action", 180.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.title = title; column.width = width
            column.resizingMask = id == "item" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.allowsEmptySelection = false
        table.dataSource = self; table.delegate = self; InterfaceMetrics.setRowHeight(table, base: 58)
        let headerHeight: CGFloat = conflicts.count > 1 ? 84 : 52
        setFrameSize(NSSize(width: 680, height: min(420,
            headerHeight + CGFloat(conflicts.count) * (table.rowHeight + table.intercellSpacing.height))))
        scroll.documentView = table; scroll.hasVerticalScroller = true

        var topViews: [NSView] = []
        if conflicts.count > 1 {
            let all = NSPopUpButton(frame: .zero, pullsDown: true)
            all.addItem(withTitle: "Apply to All…")
            addBulk("Set all to Skip", .skip, to: all)
            addBulk("Set all to Keep Both", .keepBoth, to: all)
            if conflicts.contains(where: \.canReplace) {
                addBulk("Replace if Newer (skip older)", .replaceIfNewer, to: all)
                addBulk("Replace eligible items; skip others", .replace, to: all)
            }
            if conflicts.contains(where: \.canMerge) {
                addBulk("Merge folders; skip others", .merge, to: all)
            }
            all.target = self; all.action = #selector(setAll(_:))
            topViews.append(all)
        }
        let hint = label("Keys: R Replace · S Skip · K Keep Both · M Merge", size: 11, color: .secondaryLabelColor)
        topViews.append(hint)
        let topBar = stack(topViews, orientation: .horizontal, spacing: 12)
        topBar.alignment = .centerY

        let layout = stack([topBar, scroll], orientation: .vertical, spacing: 8)
        layout.alignment = .leading
        scroll.widthAnchor.constraint(equalToConstant: 680).isActive = true
        pin(layout, inside: self)
        if !conflicts.isEmpty {
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let ch = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        let resolution: TransferConflictResolution?
        switch ch {
        case "r": resolution = .replace
        case "s": resolution = .skip
        case "k": resolution = .keepBoth
        case "m": resolution = .merge
        default: resolution = nil
        }
        guard let resolution else { return super.performKeyEquivalent(with: event) }
        let row = table.selectedRow >= 0 ? table.selectedRow : 0
        guard conflicts.indices.contains(row) else { return false }
        let conflict = conflicts[row]
        if resolution == .replace && !conflict.canReplace { return true }
        if resolution == .merge && !conflict.canMerge { return true }
        resolutions[conflict.id] = resolution
        table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 1))
        return true
    }

    override func layout() {
        super.layout()
        subviews.forEach { $0.layoutSubtreeIfNeeded() }
        let width = scroll.contentSize.width
        guard width.isFinite, width > 0, let destination = table.tableColumns.first else { return }
        let overflow = table.frame.width - width
        guard overflow > 0.5 else { return }
        let fitted = max(destination.minWidth, destination.width - overflow)
        if destination.width - fitted > 0.5 {
            destination.width = fitted
            table.sizeToFit()
        } else {
            scroll.hasHorizontalScroller = true
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.layoutSubtreeIfNeeded()
            self.scroll.contentView.scroll(to: NSPoint(x: 0, y: -self.scroll.contentView.contentInsets.top))
            self.scroll.reflectScrolledClipView(self.scroll.contentView)
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { conflicts.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let conflict = conflicts[row]
        if tableColumn?.identifier.rawValue == "item" {
            let name = label(conflict.destination.lastPathComponent)
            name.font = .systemFont(ofSize: 13, weight: .medium)
            name.toolTip = "From: \(conflict.source.path)\nTo: \(conflict.destination.path)"
            if let reason = conflict.destinationProtectionMessage { name.toolTip! += "\n\n" + reason }

            let comparison = comparisonSummary(for: conflict)
            let compLabel = label(comparison.text, size: 11, color: comparison.color)
            compLabel.cell?.lineBreakMode = .byTruncatingTail

            let path = label(conflict.destination.deletingLastPathComponent().path, size: 10.5, color: .tertiaryLabelColor)
            path.cell?.lineBreakMode = .byTruncatingMiddle

            let container = stack([name, compLabel, path], orientation: .vertical, spacing: 2)
            container.toolTip = name.toolTip
            return container
        }
        let menu = NSPopUpButton()
        addChoice("Skip", .skip, to: menu)
        addChoice("Keep Both", .keepBoth, to: menu)
        if conflict.canReplace { addChoice("Replace", .replace, to: menu) }
        if conflict.canMerge { addChoice("Merge", .merge, to: menu) }
        let resolution = resolutions[conflict.id] ?? .skip
        menu.select(menu.itemArray.first { $0.representedObject as? TransferConflictResolution == resolution })
        menu.setAccessibilityLabel("Action for \(conflict.destination.lastPathComponent)")
        menu.tag = row; menu.target = self; menu.action = #selector(change(_:))
        return menu
    }

    private func comparisonSummary(for conflict: TransferConflict) -> (text: String, color: NSColor) {
        var parts: [String] = []
        var color: NSColor = .secondaryLabelColor
        if conflict.kind == .regularFiles, let srcSize = conflict.sourceSize, let dstSize = conflict.destinationSize {
            let delta = srcSize - dstSize
            let deltaText: String
            if delta > 0 { deltaText = " (+\(FileSizeText.string(delta)))" }
            else if delta < 0 { deltaText = " (−\(FileSizeText.string(-delta)))" }
            else { deltaText = " (same size)" }
            parts.append("Src \(FileSizeText.string(srcSize)) vs Dst \(FileSizeText.string(dstSize))\(deltaText)")
        } else if conflict.kind == .folders {
            parts.append("Folder")
        }
        if let srcDate = conflict.sourceModifiedAt, let dstDate = conflict.destinationModifiedAt {
            if srcDate > dstDate {
                parts.append("Source is Newer (\(Self.dateFormatter.string(from: srcDate)))")
                color = InterfaceStatusTone.success.nativeTextColor
            } else if dstDate > srcDate {
                parts.append("Existing is Newer (\(Self.dateFormatter.string(from: dstDate)))")
                color = InterfaceStatusTone.warning.nativeTextColor
            } else {
                parts.append("Same modified date")
            }
        }
        return (parts.isEmpty ? "Existing destination item" : parts.joined(separator: " · "), color)
    }

    private func addChoice(_ title: String, _ resolution: TransferConflictResolution, to menu: NSPopUpButton) {
        menu.addItem(withTitle: title)
        menu.lastItem?.representedObject = resolution
    }
    private func addBulk(_ title: String, _ action: BulkAction, to menu: NSPopUpButton) {
        menu.addItem(withTitle: title)
        menu.lastItem?.representedObject = action.rawValue
    }
    private func permitted(_ resolution: TransferConflictResolution, for conflict: TransferConflict) -> TransferConflictResolution {
        if resolution == .replace && !conflict.canReplace || resolution == .merge && !conflict.canMerge { return .skip }
        return resolution
    }
    @objc private func change(_ sender: NSPopUpButton) {
        guard conflicts.indices.contains(sender.tag),
              let resolution = sender.selectedItem?.representedObject as? TransferConflictResolution else { return }
        let conflict = conflicts[sender.tag]
        resolutions[conflict.id] = permitted(resolution, for: conflict)
    }
    @objc private func setAll(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let action = BulkAction(rawValue: raw) else { return }
        for conflict in conflicts {
            switch action {
            case .skip:
                resolutions[conflict.id] = .skip
            case .keepBoth:
                resolutions[conflict.id] = .keepBoth
            case .replace:
                resolutions[conflict.id] = permitted(.replace, for: conflict)
            case .merge:
                resolutions[conflict.id] = permitted(.merge, for: conflict)
            case .replaceIfNewer:
                if conflict.canReplace,
                   let src = conflict.sourceModifiedAt,
                   let dst = conflict.destinationModifiedAt,
                   src > dst {
                    resolutions[conflict.id] = .replace
                } else {
                    resolutions[conflict.id] = .skip
                }
            }
        }
        table.reloadData()
    }
}
