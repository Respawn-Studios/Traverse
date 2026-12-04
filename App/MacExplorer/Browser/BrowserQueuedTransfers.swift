import AppKit
import FileOperations

@MainActor
extension BrowserViewController {
    /// Keep queued history and its captured action context together. An older
    /// clean completion must not replace the review cause in the shared UI.
    func presentQueuedTransferResult(_ id: UUID, announcingInFooter: Bool = true) {
        let queue = operationCoordinator.transfers
        guard let completed = queue.results.first(where: { $0.id == id }) else { return }
        let displayed = queue.reviewResult ?? completed
        operationHistory.setQueuedResult(displayed.outcome.result, id: displayed.id)
        operationHistory.transferIsSettled = displayed.transferIsSettled
        operationHistory.diagnosticTrace = displayed.diagnosticTrace
        lastTransferContinuation = displayed.engine === recoverableFileOperations ? displayed.availableContinuation : nil
        continuationMoveClipboard = displayed.clipboard
        lastRecoveryRecordID = displayed.engine === recoverableFileOperations ? displayed.outcome.recordID : nil
        if let workspace { workspace.browsers.values.forEach { $0.validateNavigationButtons() } }
        else { validateNavigationButtons() }
        if let presenter = operationResultPresenter { presenter(completed.outcome.result); return }
        guard announcingInFooter, !metadataSearch.isShowingResults else { return }
        if completed.id != displayed.id, completed.outcome.result.disposition == .succeeded {
            status.stringValue = "Latest transfer: \(completed.summary) · Another transfer needs attention"
        } else {
            status.stringValue = displayed.summary
        }
        #if DEBUG
        queuedTransferStatusPresentedForVerification?(completed.id, status.stringValue)
        #endif
        // Completion records attention in the window. Only an explicit Review
        // action opens Results; conflicts still use their existing choice sheet.
    }

    var canAdmitTransfer: Bool {
        !isBrowserSuspended && !isOfflineCurrentFolder && !isReadOnlyFileSession && !metadataSearch.isShowingResults
            && location.directoryURL != nil && operationTask == nil && operationPreparationTask == nil
            && cutPreparationTask == nil && !isLoading && view.window?.attachedSheet == nil
            && hasFileCommandFocus && operationCoordinator.transfers.canAdmit
    }

    var canPrepareTransferClipboard: Bool {
        !isBrowserSuspended && !isOfflineCurrentFolder && !isReadOnlyFileSession && !metadataSearch.isShowingResults
            && location.directoryURL != nil && operationTask == nil && operationPreparationTask == nil
            && cutPreparationTask == nil && !isLoading && view.window?.attachedSheet == nil
            && hasFileCommandFocus && operationCoordinator.activeOwner == nil && operationCoordinator.preparationOwner == nil
    }

    var displayedOperationPresentation: OperationProgressPresentation? {
        operationPresentation ?? operationCoordinator.transfers.presentation
    }

    var canRunExclusiveFileCommand: Bool {
        !hasExclusiveBrowserOperation && operationCoordinator.transfers.canRunExclusiveCommand
    }
}

@MainActor
extension BrowserClipboardState {
    /// Successful Move completion retains its existing exact-generation policy.
    /// Manual app-only dismissal invalidates revision and cannot reach this path.
    func consumeCompletedMove(_ clipboard: MoveClipboardContext?, after result: FileOperationResult) {
        consumeCompletedMove(clipboard, after: result, afterRead: {})
    }

    private func consumeCompletedMove(_ clipboard: MoveClipboardContext?, after result: FileOperationResult,
                                      afterRead: () -> Void) {
        guard let clipboard else { return }
        let board = pasteboard
        func isCurrent() -> Bool {
            pasteboard === board && clipboard.revision == revision && clipboard.changeCount == board.changeCount
        }
        guard isCurrent() else { return }
        let succeeded = Set(result.items.compactMap { $0.status == .succeeded ? $0.source : nil })
        let allMoved = !clipboard.operationSources.isEmpty && Set(clipboard.operationSources).isSubset(of: succeeded)
        if result.disposition != .succeeded || (!allMoved && !succeeded.isEmpty) {
            feedback?.moveAttemptIncomplete = true
        }
        guard result.disposition == .succeeded, allMoved,
              let captured = BrowserClipboard.readFiles(from: board, isCurrent: isCurrent),
              captured.urls == clipboard.sources else { return }
        afterRead()
        guard isCurrent() else { return }
        board.clearContents()
        clear()
    }

    #if DEBUG
    func consumeCompletedMoveForVerification(_ clipboard: MoveClipboardContext, after result: FileOperationResult,
                                             afterRead: () -> Void) {
        consumeCompletedMove(clipboard, after: result, afterRead: afterRead)
    }
    #endif
}
