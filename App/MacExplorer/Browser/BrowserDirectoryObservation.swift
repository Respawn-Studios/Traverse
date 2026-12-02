import AppKit
@_spi(ApplicationOwnership) import FileOperations
import LocalStorage

enum DirectoryRefreshReason { case observedChange, completedOperation }

struct ICloudPublicationReveal {
    let visit: UUID, folder: UUID, previousListing: UUID
    let selection: Set<URL>
    let publication: ICloudTextCopyPublication
}

@MainActor
extension BrowserViewController {
    func cancelDirectoryObservation() {
        directoryObservation?.cancel()
        directoryObservation = nil
        directoryRefreshTask?.cancel()
        directoryRefreshTask = nil
        directoryRefreshPending = nil
    }

    func startDirectoryObservation(for url: URL, retaining lease: FolderAccessLease?, token: UUID) async {
        guard settings.autoRefreshFolders, sessionID == token, !Task.isCancelled else { return }
        let observation = directoryMonitor.observe(url, retaining: lease) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == token, self.settings.autoRefreshFolders else { return }
                switch event {
                case .changed, .invalidated:
                    if self.directoryRefreshPending == nil { self.directoryRefreshPending = .observedChange }
                    self.consumePendingDirectoryRefresh()
                case .unavailable:
                    // Enumeration supplies the truthful access/error state;
                    // unavailable monitoring never prevents manual refresh.
                    break
                }
            }
        }
        directoryObservation = observation
        _ = await observation.waitUntilStarted()
        if sessionID != token || Task.isCancelled {
            observation.cancel()
            if directoryObservation === observation { directoryObservation = nil }
        }
    }

    func refreshAfterDirectoryOperation() {
        directoryRefreshPending = .completedOperation
        consumePendingDirectoryRefresh()
    }

    var canApplyDirectoryRefresh: Bool {
        !isBrowserSuspended && !isLoading && orderingTask == nil && operationTask == nil && operationPreparationTask == nil
            && pathField.currentEditor() == nil && folderFilter.displayedField.currentEditor() == nil
            && metadataSearch.view.isHidden && !folderFilter.hasUnsubmittedDraft
    }

    func revealICloudPublicationOnRefresh(_ publication: ICloudTextCopyPublication, ifStillSelecting selection: Set<URL>) {
        guard isActiveCommandPane, let folder = chosenICloudTextFolder, selectedURLs == selection,
              publication.destination.deletingLastPathComponent().path.utf8.elementsEqual(folder.folder.url.path.utf8) else { return }
        pendingICloudPublicationReveal = .init(visit: locationVisitID, folder: folder.id, previousListing: sessionID,
            selection: selection, publication: publication)
    }

    func consumeICloudPublicationReveal(in rows: OrderedRows, selection: Set<URL>) -> URL? {
        guard !isLoading, let pending = pendingICloudPublicationReveal, pending.previousListing != sessionID else { return nil }
        pendingICloudPublicationReveal = nil
        guard pending.visit == locationVisitID, pending.folder == chosenICloudTextFolder?.id,
              selection == pending.selection, isActiveCommandPane, viewIfLoaded?.window?.isKeyWindow == true else { return nil }
        let destination = pending.publication.destination
        let item = rows.rowsByURL[destination].map { rows.entries[$0] }
            ?? rows.entries.first { $0.url.path.utf8.elementsEqual(destination.path.utf8) }
        guard let item, pending.publication.matchesListedItem(item) else { return nil }
        return item.url
    }

    func cloudAvailabilityRefresh() -> ((Set<URL>) -> Void)? {
        guard metadataSearch.view.isHidden, !metadataSearch.isShowingResults, let folder = location.directoryURL else { return nil }
        let tab = activeID, visit = locationVisitID
        return { [weak self] files in
            guard let self, self.activeID == tab, self.locationVisitID == visit, self.location.directoryURL == folder,
                  !self.isBrowserSuspended, self.workspace?.isClosing != true,
                  self.metadataSearch.view.isHidden, !self.metadataSearch.isShowingResults,
                  files.contains(where: { $0.deletingLastPathComponent().path.utf8.elementsEqual(folder.path.utf8) }) else { return }
            self.refreshAfterDirectoryOperation()
        }
    }

    func consumePendingDirectoryRefresh() {
        guard let reason = directoryRefreshPending, reason == .completedOperation || settings.autoRefreshFolders,
              location.directoryURL != nil else { return }
        directoryRefreshTask?.cancel()
        let token = sessionID
        directoryRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, self.sessionID == token, self.directoryRefreshPending != nil,
                  self.canApplyDirectoryRefresh else { return }
            self.saveViewState()
            self.loadLocation(preservingVisibleRows: true)
        }
    }

    func updateDirectoryObservationPreference(_ enabled: Bool) {
        if !enabled {
            let operationPending = directoryRefreshPending == .completedOperation
            cancelDirectoryObservation()
            if operationPending { refreshAfterDirectoryOperation() }
            return
        }
        guard location.directoryURL != nil else { return }
        saveViewState()
        loadLocation(preservingVisibleRows: true)
    }
}
