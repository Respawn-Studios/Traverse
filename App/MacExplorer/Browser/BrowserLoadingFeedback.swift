import AppKit

@MainActor
extension BrowserViewController {
    var folderLoadingFeedbackReady: Bool {
        folderLoadingFeedbackDeadline.map { ContinuousClock.now >= $0 } ?? false
    }

    /// Use one delay for the canvas and footer when opening a folder.
    func beginFolderLoadingFeedback(at initialDeadline: ContinuousClock.Instant? = nil) {
        folderLoadingFeedbackTask?.cancel(); folderLoadingFeedbackTask = nil
        let deadline = initialDeadline ?? (ContinuousClock.now + InterfaceFeedback.briefDelay)
        folderLoadingFeedbackDeadline = deadline
        guard location.directoryURL != nil else { return }
        let visit = sessionID
        folderLoadingFeedbackTask = InterfaceFeedback.schedule(at: deadline) { [weak self] in
            guard let self, self.sessionID == visit, !self.isBrowserSuspended,
                  !self.metadataSearch.isShowingResults else { return }
            self.folderLoadingFeedbackTask = nil
            if self.isLoading || self.orderingTask != nil { self.refreshStatus() }
        }
    }
}
