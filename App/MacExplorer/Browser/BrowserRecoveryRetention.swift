import AppKit
import FileOperations

@MainActor
extension BrowserViewController {
    func checkRecoveryLocations(_ record: OperationRecoveryRecord) async throws -> OperationRecoveryLocationReport {
        guard !isBrowserSuspended, !isReadOnlyFileSession, let engine = recoverableFileOperations,
              let controller = recoveryWindow, !controller.isClosed, let request = record.locationCheck,
              controller.selectedLocationCheck == request,
              let token = operationCoordinator.beginInspection() else { throw FileOperationFailure.unavailable }
        let coordinator = operationCoordinator
        let roots = chosenCloudRoots
        defer { coordinator.finishInspection(token) }
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard !isBrowserSuspended, recoverableFileOperations === engine, recoveryWindow === controller,
                  !controller.isClosed, controller.selectedLocationCheck == request
            else { throw FileOperationFailure.sourceChanged }
        }
        let access = await accessLifetime(for: record.locations)
        defer { withExtendedLifetime(access) {} }
        try requireCurrent()
        let report = try await engine.checkRecoveryLocations(request, excluding: Array(Set(roots + chosenCloudRoots)))
        try requireCurrent()
        guard !ordinaryOperationRequiresFinder(report.foundItemURLs) else { throw FileOperationFailure.sourceChanged }
        return report
    }

    func verifyRecoveryOutcome(_ record: OperationRecoveryRecord, verification: OperationRecoveryLocationReport.Verification) async throws {
        guard !isBrowserSuspended, !isReadOnlyFileSession, canRunExclusiveFileCommand,
              let engine = recoverableFileOperations, let controller = recoveryWindow, !controller.isClosed,
              let request = record.locationCheck, controller.selectedLocationCheck == request else {
            throw FileOperationFailure.unavailable
        }
        let coordinator = operationCoordinator, preparation = UUID()
        guard coordinator.beginPreparation(owner: preparation) else { throw FileOperationFailure.unavailable }
        defer { coordinator.finishPreparation(owner: preparation) }
        let roots = chosenCloudRoots
        let access = await accessLifetime(for: record.locations)
        defer { withExtendedLifetime(access) {} }
        try Task.checkCancellation()
        guard !isBrowserSuspended, recoverableFileOperations === engine, recoveryWindow === controller,
              !controller.isClosed, controller.selectedLocationCheck == request else { throw FileOperationFailure.sourceChanged }
        let capturedRoots = Array(Set(roots + chosenCloudRoots))
        let message: String
        switch verification {
        case .publishedOutput:
            try await engine.verifyPublishedRecoveryOutput(request, excluding: capturedRoots)
            message = "Output verified. Undo is available in Operation Recovery."
        case .finishSaving:
            try await engine.finishStagedRecoveryOutput(request, excluding: capturedRoots)
            message = "Saved to the recorded location. Undo is available in Operation Recovery."
        case .keepNewName:
            try await engine.verifyCompletedRecoveryRename(request, excluding: capturedRoots)
            message = "New name verified. Undo is available in Operation Recovery."
        case .keepOriginalName:
            try await engine.verifyCompletedRecoveryRename(request, keepingOriginalName: true, excluding: capturedRoots)
            message = "Original name verified. The item stayed in place."
        }
        if !isBrowserSuspended, recoverableFileOperations === engine {
            status.stringValue = message
            inspectOperationRecovery()
        }
    }

    func inspectRecoveryRetention(_ recordID: UUID? = nil) {
        guard let controller = recoveryWindow, !controller.isClosed,
              let recordID = recordID ?? controller.selectedStorageRecordID,
              controller.selectedStorageRecordID == recordID else { return }
        guard !isBrowserSuspended, !isReadOnlyFileSession, let engine = recoverableFileOperations,
              let summary = recoverySummary(for: recordID),
              let inspectionToken = operationCoordinator.beginInspection() else {
            retentionRecords.removeAll { $0.id == recordID }
            controller.showStorageCheckUnavailable(for: recordID)
            return
        }
        let coordinator = operationCoordinator
        let previous = retentionInspectionTask
        previous?.cancel()
        let request = UUID()
        retentionInspectionID = request
        retentionRecords.removeAll { $0.id == recordID }
        controller.updateRetention(records: retentionRecords, checking: recordID)
        retentionInspectionTask = Task { [weak self, weak controller] in
            defer {
                coordinator.finishInspection(inspectionToken)
                if self?.retentionInspectionID == request {
                    self?.retentionInspectionID = nil
                    self?.retentionInspectionTask = nil
                    controller?.finishStorageCheck(for: recordID)
                }
            }
            await previous?.value
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.isBrowserSuspended
                    && self.retentionInspectionID == request
                    && self.recoverableFileOperations === engine
                    && self.recoveryWindow === controller
                    && controller?.isClosed == false
                    && controller?.selectedStorageRecordID == recordID
            }
            guard isCurrent() else { return }
            // Hold this request's remembered roots through the actual worker.
            let access = await self.accessLifetime(for: summary.locations)
            defer { withExtendedLifetime(access) {} }
            #if DEBUG
            if let hook = self.beforeRetentionInspectionForVerification { await hook() }
            #endif
            guard isCurrent() else { return }
            do {
                let record = try await engine.retentionRecord(recordID: recordID)
                guard isCurrent() else { return }
                self.retentionRecords.removeAll { $0.id == recordID }
                self.retentionRecords.append(record)
                self.recoveryWindow?.updateRetention(records: self.retentionRecords)
            } catch {
                guard isCurrent() else { return }
                controller?.showStorageCheckUnavailable(for: recordID)
                self.settings.recoveryMaintenanceStatus = "Backup verification is unavailable. Existing data was preserved."
            }
        }
    }

    func compactOperationJournal() {
        guard !isReadOnlyFileSession, let engine = recoverableFileOperations,
              canRunExclusiveFileCommand else {
            settings.recoveryMaintenanceStatus = "Wait for the current operation to finish before compacting."
            return
        }
        guard startOperationPresentation("Compacting journal metadata…") else { return }
        settings.recoveryMaintenanceStatus = "Compacting metadata…"
        operationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let summary = try await engine.compactJournal()
                self.settings.recoveryMaintenanceStatus = "Journal: \(FileSizeText.string(summary.databaseBytes)) · \(summary.eventCount) retained phase records. Recovery backups were kept."
            } catch {
                self.settings.recoveryMaintenanceStatus = "Compaction could not finish. Recovery records and backups were preserved."
            }
            self.finishOperationPresentation()
            self.inspectOperationRecovery()
        }
    }

    func confirmRecoveryCleanup(_ record: RecoveryRetentionRecord) {
        guard OrdinaryNativeTrashFeature.available else {
            settings.recoveryMaintenanceStatus = OrdinaryNativeTrashFeature.retirementHoldMessage
            return
        }
        if let summary = recoverySummary(for: record.id), summary.kind == .textRevision {
            ApplicationLocalTextEditors.shared.review(summary, from: self, in: recoveryWindow?.window)
            return
        }
        guard record.canCleanup, !isReadOnlyFileSession, canRunExclusiveFileCommand,
              let controller = recoveryWindow, controller.selectedStorageRecordID == record.id,
              let window = controller.window, window.attachedSheet == nil,
              let engine = recoverableFileOperations else { return }
        let alert = NSAlert()
        let grouping = recoverySummary(for: record.id)?.kind == .selectionGroup
        if grouping {
            alert.messageText = "Clean up this operation’s temporary folders?"
            alert.informativeText = "Traverse will check the temporary folders used for this grouping and move them to Trash. Your organized files stay where they are. This ends any remaining Undo for this operation. Folders that changed or cannot be checked will be kept."
            alert.addButton(withTitle: "Move Temporary Folders to Trash")
        } else if record.holdsOnlyEmptyStaging {
            alert.messageText = "Move this operation’s empty staging folders to Trash?"
            alert.informativeText = "Traverse checks these folders again before moving them. Your files stay where they are. This ends any remaining Undo for the operation."
            alert.addButton(withTitle: "Move Empty Staging to Trash")
        } else {
            alert.messageText = "Move this operation’s recovery copies to Trash?"
            alert.informativeText = "Traverse Undo and rollback will end for the entire operation. Completed changes and restored originals will stay where they are. Retained copies will be checked again before moving. Changed, missing or unproven staging will be preserved. Nothing will be permanently deleted."
                + (record.logicalBytes.map { "\n\n\(FileSizeText.string($0)) of logical storage was verified." } ?? "")
            alert.addButton(withTitle: "Move Copies to Trash")
        }
        if let actionButton = alert.buttons.first {
            actionButton.hasDestructiveAction = true
            actionButton.keyEquivalent = ""
        }
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = cancelButton
        alert.beginSheetModal(for: window) { [weak self, weak controller, weak window] response in
            guard response == .alertFirstButtonReturn, let self, let controller, let window,
                  self.recoveryWindow === controller, controller.window === window,
                  controller.selectedStorageRecordID == record.id, self.recoverableFileOperations === engine,
                  self.canRunExclusiveFileCommand,
                  self.startOperationPresentation("Verifying recovery backups…") else { return }
            self.operationTask = Task { [weak self, weak controller, weak window] in
                guard let self else { return }
                let lifetime = await self.accessLifetime(for: record.areas.map(\.url))
                defer { withExtendedLifetime(lifetime) {} }
                guard !Task.isCancelled, !self.isBrowserSuspended, let controller, let window,
                      self.recoveryWindow === controller, controller.window === window,
                      controller.selectedStorageRecordID == record.id, self.recoverableFileOperations === engine else {
                    self.finishOperationPresentation()
                    return
                }
                let outcome = await engine.cleanupRecovery(record, progress: self.operationProgressSink)
                if outcome.result.items.contains(where: { $0.status == .succeeded || !$0.recoveryURLs.isEmpty }) {
                    self.noteTrashContentsChanged()
                }
                if grouping {
                    self.completeSelectionGroupCleanup(outcome: outcome, recordID: record.id, engine: engine)
                    self.inspectRecoveryRetention()
                    return
                }
                self.lastOperationResult = outcome.result
                self.finishOperationPresentation()
                self.inspectOperationRecovery()
                self.inspectRecoveryRetention()
                self.presentOperationResult(outcome.result)
            }
        }
    }
}
