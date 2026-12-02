import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor extension BrowserViewController {
    private enum SyncedCopyKind { case text, media }

    private var syncedFileCopySource: (connection: BrowserSyncedCloudLocation, folder: CloudFolderObservation,
                                       row: FileEntry, kind: SyncedCopyKind)? {
        guard offersChosenCloudLocalCopy, let drive = currentSyncedDrive,
              isActiveCommandPane, workspace?.isClosing == false, !metadataSearch.isShowingResults,
              selectedItemCount == 1, let url = orderedSelectedURLs.first, let index = rowsByURL[url],
              displayedEntries.indices.contains(index),
              url.deletingLastPathComponent().path.utf8.elementsEqual(drive.folder.url.path.utf8) else { return nil }
        let row = displayedEntries[index]
        if row.hasListedFileIdentity && isCloudTextPreviewCandidate(row) { return (drive.connection, drive.folder, row, .text) }
        if LocalFileSystem.supportsSyncedMediaCopy(row) { return (drive.connection, drive.folder, row, .media) }
        return nil
    }

    var syncedFileCopyTitle: String {
        syncedFileCopySource?.kind == .text ? "Copy Available Text to Local Pane…" : "Copy Available File to Local Pane…"
    }
    var offersSyncedFileCopy: Bool { syncedFileCopySource != nil }
    var selectedSyncedFileForPaneCopy: FileEntry? { syncedFileCopySource?.row }

    var syncedFileCopyPeers: [LocalPaneDestination] {
        guard canAdmitTransfer, let source = syncedFileCopySource,
              let engine = recoverableFileOperations else { return [] }
        return LocalPaneDestination.available(from: self, excluding: source.folder.url).filter { peer in
            workspace?.browsers[peer.pane]?.recoverableFileOperations === engine
                && !ordinaryOperationRequiresFinder([peer.directory])
        }
    }

    @discardableResult
    func copySyncedFileToLocalPane(_ requested: LocalPaneDestination? = nil, matchingDroppedFile: FileEntry? = nil) -> Bool {
        guard let source = syncedFileCopySource, let engine = recoverableFileOperations,
              matchingDroppedFile.map({ $0 == source.row }) != false,
              let window = viewIfLoaded?.window, window.isKeyWindow else { return false }
        let tab = activeID, visit = sessionID, presentation = filePresentationID
        @MainActor func ownsSelection() -> Bool {
            guard !isBrowserSuspended, window.isVisible, viewIfLoaded?.window === window, isActiveCommandPane,
                  activeID == tab, sessionID == visit, filePresentationID == presentation,
                  recoverableFileOperations === engine, let current = syncedFileCopySource else { return false }
            return current.connection.matches(source.connection) && current.folder == source.folder
                && current.row == source.row && current.kind == source.kind
        }
        let peers = syncedFileCopyPeers
        let choices = requested.map { expected in peers.filter { $0 == expected } } ?? peers
        guard let target = LocalPaneDestination.choose(choices, from: self, in: activeFileView,
                  title: source.kind == .text ? "Copy Available Text to Local Pane" : "Copy Available File to Local Pane"),
              window.isKeyWindow, ownsSelection(), syncedFileCopyPeers.contains(target),
              let peer = target.currentBrowser(from: self),
              startOperationPresentation("Checking the selected file…", delaysIndicator: true),
              let owner = operationPresentationID else { return false }

        let capturedRoots = chosenCloudRoots
        operationTask = Task {
            defer { if operationPresentationID == owner { finishOperationPresentation() } }
            @MainActor func requireCurrent() throws {
                try Task.checkCancellation()
                guard ownsSelection() else { throw FileOperationFailure.sourceChanged }
                guard target.currentBrowser(from: self, acceptingDirectoryRefresh: true) === peer,
                      peer.recoverableFileOperations === engine, !ordinaryOperationRequiresFinder([target.directory]) else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            do {
                let sourceAccess = await accessLifetime(for: [source.row.url])
                let targetAccess = await peer.accessLifetime(for: [target.directory])
                defer { withExtendedLifetime((sourceAccess, targetAccess)) {} }
                try requireCurrent()
                let roots = Array(Set(capturedRoots + chosenCloudRoots))
                let destination = try await engine.observeSyncedFileCopyDestination(target.directory,
                    name: source.row.url.lastPathComponent, chosenCloudRoots: roots)
                try requireCurrent()
                guard window.isKeyWindow, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = "Copy “\(source.row.name)” to the local pane?"
                let details = source.kind == .text
                    ? "Traverse copies the available text with owner-only permissions. Your synced original stays in place."
                    : "Traverse copies the available file’s data with owner-only permissions. The synced original keeps its metadata and stays in place."
                alert.informativeText = target.title + "\n\n" + details
                alert.addButton(withTitle: "Copy File")
                alert.addButton(withTitle: "Cancel")
                guard try await OperationWindowPrompt().present(alert, in: window) == .alertFirstButtonReturn else { return }
                try requireCurrent()

                let plan: ReceivedFilePlan
                switch source.kind {
                case .text:
                    let asSourceText = EditorOpeningSupport.inlineSourceLanguage(forFilename: source.row.name) != nil
                    let preview = if source.connection.drive == .iCloud {
                        try await fileSystem.prepareICloudDrivePreview(source.row, asSourceText: asSourceText, in: source.folder, retaining: sourceAccess)
                    } else {
                        try await fileSystem.prepareChosenCloudTextPreview(source.row, asSourceText: asSourceText,
                            in: source.folder, offersLocalCopy: true, retaining: sourceAccess)
                    }
                    guard case .sourceText(let value, _, let selection?) = preview else {
                        if ownsSelection() { status.stringValue = "This text is unavailable for a local copy. Check availability in the sync app." }
                        return
                    }
                    try requireCurrent()
                    try await operationCoordinator.prepareOperationState(for: engine)
                    try requireCurrent()
                    plan = try await engine.prepareSyncedTextFileCopy(selection, contents: value, into: target.directory,
                        observing: destination, chosenCloudRoots: Array(Set(roots + chosenCloudRoots)))
                case .media:
                    try await operationCoordinator.prepareOperationState(for: engine)
                    try requireCurrent()
                    plan = try await fileSystem.prepareSyncedDriveMediaCopy(source.row, in: source.folder, into: target.directory,
                        observing: destination, excluding: Array(Set(roots + chosenCloudRoots)), using: engine, retaining: sourceAccess)
                }
                do { try requireCurrent() }
                catch { await engine.discardUnusedReceivedFile(plan); throw error }
                let outcome = await engine.performReceivedFile(plan, progress: operationProgressSink)
                completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit,
                    presentsResult: ownsSelection(), refreshOrigin: false)
            } catch FileOperationFailure.conflict {
                if ownsSelection() { status.stringValue = FileOperationFailure.conflict.userMessage }
            } catch {
                finishOperationPresentation()
                if ownsSelection(), window.isKeyWindow, !(error is CancellationError) { showOperationError(error) }
            }
        }
        return true
    }
}
