import AppKit
@_spi(ApplicationOwnership) import FileOperations

@MainActor
extension BrowserViewController {
    var availableTransferContinuation: TransferContinuation? {
        guard let continuation = lastTransferContinuation, continuation.isUnclaimed else { return nil }
        return continuation
    }

    var canContinueRemainingTransfer: Bool {
        guard let continuation = availableTransferContinuation, let engine = recoverableFileOperations else { return false }
        return canContinue(continuation, using: engine)
    }

    func canContinue(_ continuation: TransferContinuation, using engine: RecoverableFileOperations) -> Bool {
        continuation.isUnclaimed && recoverableFileOperations === engine && !isBrowserSuspended && !isReadOnlyFileSession
            && canRunExclusiveFileCommand && view.window?.attachedSheet == nil
    }

    @objc func continueRemainingTransfer(_ sender: Any?) {
        guard let continuation = availableTransferContinuation, let engine = recoverableFileOperations else { return }
        continueTransfer(continuation, using: engine, clipboard: continuationMoveClipboard)
    }

    func continueTransfer(_ continuation: TransferContinuation, using engine: RecoverableFileOperations, clipboard: MoveClipboardContext?) {
        guard canContinue(continuation, using: engine) else { return }
        let conflicts = settings.conflictPreferences
        let tab = activeID, visit = sessionID
        let admittedCloudRoots = chosenCloudRoots
        // Keep the original clipboard generation/URLs. Only the operation's
        // expected sources narrow to engine-approved remaining units. Retained
        // merge-container outcomes still prevent physical-root completion.
        let oldClipboard = clipboard.map {
            MoveClipboardContext(changeCount: $0.changeCount, sources: $0.sources,
                                 operationSources: continuation.remainingSources, revision: $0.revision)
        }
        guard startOperationPresentation("Checking remaining items…") else { return }
        operationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.operationCoordinator.transfers.continuationDidFinish(continuation) }
            @MainActor func showOccupiedName() {
                self.finishOperationPresentation()
                guard self.activeID == tab, self.sessionID == visit else { return }
                self.status.stringValue = "A destination name is in use. Free the name, then choose Continue Remaining."
            }
            @MainActor func showChangedSelection() {
                if self.lastTransferContinuation?.id == continuation.id {
                    self.lastTransferContinuation = nil
                    self.continuationMoveClipboard = nil
                }
                self.finishOperationPresentation()
                guard self.activeID == tab, self.sessionID == visit else { return }
                self.status.stringValue = "A source or destination changed. Start a new Copy or Move for the remaining items."
            }
            let access = await self.accessLifetime(for: continuation.remainingSources + [continuation.destinationDirectory])
            defer { withExtendedLifetime(access) {} }
            do {
                let plan = try await engine.prepareContinuation(continuation, chosenCloudRoots: admittedCloudRoots,
                    progress: self.operationProgressSink)
                let proposed = conflicts.choices(for: plan.conflicts)
                var resolutions = proposed.automatic
                if !proposed.asking.isEmpty {
                    guard !Task.isCancelled, let choices = await self.chooseTransferConflicts(proposed.asking) else {
                        self.finishOperationPresentation()
                        self.status.stringValue = "Continuation cancelled before making changes."
                        return
                    }
                    resolutions.merge(choices) { _, explicit in explicit }
                }
                guard !Task.isCancelled else {
                    self.finishOperationPresentation()
                    self.status.stringValue = "Continuation cancelled before making changes."
                    return
                }
                let savedNames = await self.privateNames.prepareMoveNames(plan: plan, choices: resolutions, engine: engine)
                let outcome = await engine.perform(savedNames?.plan ?? plan, resolutions: resolutions,
                    chosenCloudRoots: self.chosenCloudRoots, progress: self.operationProgressSink)
                await self.privateNames.finishMoveNames(savedNames, engine: engine, result: outcome)
                if !continuation.isUnclaimed, outcome.transferIsSettled, outcome.recordID == nil,
                   outcome.result.disposition == .failed,
                   outcome.result.items.contains(where: { $0.status == .failed(.sourceChanged) || $0.status == .failed(.destinationChanged) }) {
                    showChangedSelection()
                    return
                }
                if continuation.isUnclaimed, outcome.transferIsSettled, outcome.recordID == nil,
                   outcome.result.items.contains(where: { $0.status == .failed(.conflict) }) {
                    showOccupiedName()
                    return
                }
                self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit,
                                                     moveClipboard: oldClipboard)
            } catch FileOperationFailure.conflict {
                showOccupiedName()
            } catch {
                if !continuation.isUnclaimed, let failure = error as? FileOperationFailure,
                   failure == .sourceChanged || failure == .destinationChanged {
                    showChangedSelection()
                    return
                }
                self.finishOperationPresentation()
                if let failure = error as? FileOperationFailure,
                   [.invalidRequest, .sourceChanged, .destinationChanged, .recoveryUncertain].contains(failure),
                   self.lastTransferContinuation?.id == continuation.id {
                    self.lastTransferContinuation = nil
                    self.continuationMoveClipboard = nil
                }
                if !(error is CancellationError) { self.showOperationError(error) }
            }
        }
    }
}
