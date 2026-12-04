import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations

struct ICloudPaneCopyDestination {
    let pane: LocalPaneDestination
    let folderID: UUID
}

@MainActor extension BrowserViewController {
    var iCloudMovePeers: [LocalPaneDestination] {
        guard canAdmitTransfer, !(view.window?.firstResponder is NSTextView),
              let source = iCloudRenameSelection, let engine = recoverableFileOperations else { return [] }
        return LocalPaneDestination.available(from: self, excluding: source.folder.folder.url).filter { destination in
            guard let peer = workspace?.browsers[destination.pane], let choice = peer.chosenICloudTextFolder else { return false }
            return peer.recoverableFileOperations === engine && source.folder.folder.supportsPaneMove(to: choice.folder)
                && ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(choice, from: peer, requiresActivePane: false)
        }
    }

    var moveToOtherPaneTitle: String {
        if let currentGoogleDriveTab, isGoogleDriveLocation { return currentGoogleDriveTab.moveToOtherPaneTitle }
        if isDropboxLocation { return "Move to Dropbox Pane…" }
        if isOneDriveLocation { return currentOneDriveTab?.moveToOneDrivePaneTitle ?? "Move to OneDrive Pane…" }
        if isKDriveAPILocation { return "Move to kDrive Pane…" }
        if let provider = currentWebDAVTab?.root.provider, provider.usesClassicFileAPIs { return "Move to \(provider.name) Pane…" }
        if chosenICloudTextFolder != nil { return "Move iCloud File to Other Pane…" }
        return "Move to Other Pane"
    }

    func moveICloudFileToPane() {
        guard let selected = iCloudRenameSelection else { return }
        let tab = activeID, visit = locationVisitID, presentation = filePresentationID
        guard let target = LocalPaneDestination.choose(iCloudMovePeers, from: self, in: activeFileView,
                  title: "Move iCloud File to Pane"),
              activeID == tab, locationVisitID == visit, filePresentationID == presentation,
              iCloudRenameSelection?.row == selected.row, iCloudMovePeers.contains(target),
              let peer = target.currentBrowser(from: self), let destination = peer.chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.moveICloudFile(selected.row, from: selected.folder, browser: self,
            to: destination, pane: target)
    }

    var iCloudPaneCopyDestinations: [ICloudPaneCopyDestination] {
        guard ApplicationLocalTextEditors.iCloudFolderCommandsAvailable, let workspace, let engine = recoverableFileOperations else { return [] }
        return LocalPaneDestination.available(from: self).compactMap { destination in
            guard let peer = workspace.browsers[destination.pane], peer.recoverableFileOperations === engine,
                  let choice = peer.chosenICloudTextFolder, choice.folder.url == destination.directory,
                  ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(choice, from: peer, action: .copyFiles, requiresActivePane: false)
            else { return nil }
            return .init(pane: destination, folderID: choice.id)
        }
    }

    func captureLocalFilesForICloudPaneCopy() -> BrowserLocalCopyOffer? {
        guard ApplicationLocalTextEditors.iCloudFolderCommandsAvailable else { return nil }
        return captureLocalFilesForPaneCopy(upTo: ICloudLocalCopySource.maximumGroupCount)
    }

    func captureLocalFilesForPaneCopy(upTo limit: Int) -> BrowserLocalCopyOffer? {
        guard canAdmitTransfer,
              let workspace, let window = viewIfLoaded?.window, activeFileView.window === window,
              !(window.firstResponder is NSTextView), let directory = location.directoryURL,
              (1...limit).contains(selectedItemCount) else { return nil }
        let urls = orderedSelectedURLs
        guard !ordinaryOperationRequiresFinder(urls), !urls.isEmpty else { return nil }
        var entries: [FileEntry] = []
        for url in urls {
            guard BrowserLocation.directory(url.deletingLastPathComponent()) == .directory(directory), let index = rowsByURL[url],
                  displayedEntries.indices.contains(index) else { return nil }
            let entry = displayedEntries[index]
            guard entry.url == url, entry.hasListedFileIdentity, !entry.isDataless else { return nil }
            entries.append(entry)
        }
        let tab = activeID, visit = sessionID, presentation = filePresentationID, pane = paneID
        return .init(paneRows: entries) { [weak self, weak workspace, weak window] in
            guard let self, let workspace, let window, self.workspace === workspace, viewIfLoaded?.window === window,
                  !isBrowserSuspended, !isOfflineCurrentFolder, !isReadOnlyFileSession, !metadataSearch.isShowingResults,
                  workspace.browsers[pane] === self, activeID == tab, sessionID == visit, filePresentationID == presentation,
                  location.directoryURL == directory, orderedSelectedURLs == urls, !ordinaryOperationRequiresFinder(urls)
            else { return false }
            return entries.allSatisfy { entry in
                guard let index = rowsByURL[entry.url], displayedEntries.indices.contains(index) else { return false }
                let latest = displayedEntries[index]
                return latest.url == entry.url && latest.identifiesSameListedFile(as: entry) && !latest.isDataless
                    && latest.byteCount == entry.byteCount && latest.modifiedAt == entry.modifiedAt
            }
        }
    }

    @discardableResult
    func copyLocalFilesToICloudPane(_ destination: ICloudPaneCopyDestination, offer: BrowserLocalCopyOffer) -> Bool {
        guard offer.isCurrent, !offer.urls.isEmpty, offer.urls.allSatisfy({ offer.listedRow(for: $0) != nil }),
              canAdmitTransfer, let workspace, let window = viewIfLoaded?.window, window.isKeyWindow,
              let peer = destination.pane.currentBrowser(from: self), peer.viewIfLoaded?.window === window,
              peer.recoverableFileOperations === recoverableFileOperations,
              let choice = peer.chosenICloudTextFolder, choice.id == destination.folderID,
              ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(choice, from: peer, action: .copyFiles, requiresActivePane: false)
        else { return false }
        workspace.activate(peer)
        guard offer.isCurrent, destination.pane.currentBrowser(from: self) === peer,
              peer.chosenICloudTextFolder?.id == choice.id, window.isKeyWindow,
              ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(choice, from: peer, action: .copyFiles) else { return false }
        ApplicationLocalTextEditors.shared.uploadLocalFileToICloud(choice, from: peer, offer: offer)
        return true
    }

    private var listedICloudCopySource: (folder: BrowserICloudTextFolder, row: FileEntry)? {
        guard ApplicationLocalTextEditors.iCloudCopiesAvailable,
              let folder = chosenICloudTextFolder, selectedItemCount == 1,
              let url = orderedSelectedURLs.first, let index = rowsByURL[url],
              displayedEntries.indices.contains(index), ICloudResidentCopySelection.supports(displayedEntries[index])
        else { return nil }
        return (folder, displayedEntries[index])
    }

    private func hasSameICloudCopySource(folder: UUID, row: FileEntry) -> Bool {
        guard let current = listedICloudCopySource, current.folder.id == folder else { return false }
        return current.row.url == row.url && current.row.identifiesSameListedFile(as: row)
            && current.row.byteCount == row.byteCount && current.row.modifiedAt == row.modifiedAt
    }

    var iCloudCopyPeers: [LocalPaneDestination] {
        guard canAdmitTransfer, canRunExclusiveFileCommand, view.window?.attachedSheet == nil,
              !(view.window?.firstResponder is NSTextView),
              let selected = listedICloudCopySource,
              ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(selected.folder, from: self),
              let engine = recoverableFileOperations else { return [] }
        return LocalPaneDestination.available(from: self, excluding: selected.folder.folder.url).filter { peer in
            !ordinaryOperationRequiresFinder([peer.directory])
                && workspace?.browsers[peer.pane]?.recoverableFileOperations === engine
        }
    }

    @discardableResult
    func copyICloudFileToLocalPane(_ requested: LocalPaneDestination? = nil) -> Bool {
        let peers = iCloudCopyPeers
        guard let selected = listedICloudCopySource, let engine = recoverableFileOperations,
              let window = view.window, window.isKeyWindow else { return false }
        let tab = activeID, visit = sessionID, presentation = filePresentationID
        let peersForReview = requested.map { expected in peers.filter { $0 == expected } } ?? peers
        guard let target = LocalPaneDestination.choose(peersForReview, from: self, in: activeFileView,
                  title: "Copy iCloud File to Pane"),
              activeID == tab, sessionID == visit, filePresentationID == presentation,
              hasSameICloudCopySource(folder: selected.folder.id, row: selected.row),
              iCloudCopyPeers.contains(target), window.isKeyWindow,
              let peer = target.currentBrowser(from: self),
              startOperationPresentation("Checking the selected iCloud file…", delaysIndicator: true),
              let owner = operationPresentationID else { return false }
        let capturedRoots = chosenCloudRoots
        operationTask = Task { [weak self, weak window] in
            guard let self else { return }
            defer { if self.operationPresentationID == owner { self.finishOperationPresentation() } }
            guard let window else { return }
            @MainActor func ownsSelection() -> Bool {
                !self.isBrowserSuspended && self.view.window === window && window.isVisible
                    && self.activeID == tab && self.sessionID == visit && self.filePresentationID == presentation
                    && self.isActiveCommandPane
                    && self.hasSameICloudCopySource(folder: selected.folder.id, row: selected.row)
                    && self.recoverableFileOperations === engine
            }
            @MainActor func requireCurrent() throws {
                try Task.checkCancellation()
                guard ownsSelection(), target.currentBrowser(from: self) === peer,
                      peer.recoverableFileOperations === engine,
                      !self.ordinaryOperationRequiresFinder([target.directory]) else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            do {
                let snapshot = try await engine.observeICloudResidentCopy(selected.row, in: selected.folder.folder,
                    retaining: selected.folder.access)
                try requireCurrent()
                let peerAccess = await peer.accessLifetime(for: [target.directory])
                let access = FileAccessLifetimes(leases: selected.folder.access.leases + peerAccess.leases)
                defer { withExtendedLifetime(access) {} }
                let roots = Array(Set(capturedRoots + self.chosenCloudRoots))
                let destination = try await engine.observeLocalTextCopyDestination(target.directory, chosenCloudRoots: roots)
                try requireCurrent()
                guard window.isKeyWindow, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = "Copy “\(snapshot.name)” to the local pane?"
                alert.informativeText = target.title + "\n\n"
                    + "Traverse creates a new local data copy with owner-only permissions. The iCloud original and any existing local file stay in place. "
                    + "macOS may download this file during the copy."
                alert.addButton(withTitle: "Copy File")
                alert.addButton(withTitle: "Cancel")
                guard try await OperationWindowPrompt().present(alert, in: window) == .alertFirstButtonReturn else { return }
                try requireCurrent()
                try await self.operationCoordinator.prepareOperationState(for: engine)
                try requireCurrent()
                self.status.stringValue = "Reading the selected iCloud file…"
                let plan = try await engine.prepareICloudResidentCopy(snapshot, into: target.directory, observing: destination,
                    excluding: Array(Set(roots + self.chosenCloudRoots)), retaining: access)
                do { try requireCurrent() }
                catch { await engine.discardUnusedReceivedFile(plan); throw error }
                let outcome = await engine.performReceivedFile(plan, progress: self.operationProgressSink)
                let stillSelected = ownsSelection()
                self.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit,
                    presentsResult: stillSelected, refreshOrigin: false)
                if stillSelected, outcome.result.disposition == .succeeded {
                    self.status.stringValue = "Copied iCloud file to \(target.directory.lastPathComponent)."
                }
            } catch {
                self.finishOperationPresentation()
                if ownsSelection(), window.isKeyWindow, !(error is CancellationError) { self.showOperationError(error) }
            }
        }
        return true
    }
}
