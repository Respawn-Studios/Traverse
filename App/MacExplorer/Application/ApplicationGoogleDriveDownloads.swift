import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor extension ApplicationGoogleDrive {
    static func downloadGroup(_ items: [GoogleDriveSelectedItem], in page: GoogleDriveFolderPage,
                              using session: GoogleDriveSession, from browser: BrowserViewController,
                              in window: NSWindow, toPane pane: LocalPaneDestination?,
                              dropped: ArchiveExtractionDestination? = nil, dropTask: Task<Void, Never>? = nil,
                              isCurrent: () -> Bool, status: (String, BrowserViewController.StatusContextProgress?) -> Void,
                              chooseFolder: (() async -> URL?)? = nil) async throws -> String? {
        guard let engine = browser.recoverableFileOperations, browser.canRunExclusiveFileCommand,
              window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification,
              dropped == nil || (pane != nil && dropTask != nil),
              let bytes = GoogleDriveSession.downloadGroupBytes(items) else { throw FileOperationFailure.unavailable }
        let generatedChooser = browser.isControlledVerification && chooseFolder != nil
        let generatedPane = browser.isControlledVerification && pane != nil
        let firstRoots = browser.chosenCloudRoots
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard window.isVisible || generatedChooser || generatedPane, !browser.isBrowserSuspended, browser.view.window === window,
                  browser.recoverableFileOperations === engine, isCurrent() else { throw GoogleDriveFailure.changed }
            if let pane, pane.currentBrowser(from: browser)?.recoverableFileOperations !== engine {
                throw FileOperationFailure.destinationChanged
            }
        }
        func localRoots(for directory: URL) throws -> [URL] {
            let roots = Array(Set(firstRoots + browser.chosenCloudRoots))
            guard !KnownCloudLocation.contains(directory, including: roots) else {
                throw FileOperationFailure.cloudTextDestinationUnsupported
            }
            return roots
        }

        try requireCurrent()
        let directory: URL, access: any Sendable, observed: FileOperationSelection?
        if let pane {
            guard let peer = pane.currentBrowser(from: browser) else { throw FileOperationFailure.destinationChanged }
            directory = pane.directory
            if let dropped {
                guard dropped.matchesObservedDirectory, dropped.directory == directory else {
                    throw FileOperationFailure.destinationChanged
                }
                access = dropped.access
                observed = dropped.observation
            } else {
                access = await peer.accessLifetime(for: [directory])
                try requireCurrent()
                observed = try await engine.observeLocalTextCopyDestination(directory, chosenCloudRoots: localRoots(for: directory))
            }
        } else {
            let choice: URL?
            if generatedChooser, let chooseFolder { choice = await chooseFolder() }
            else { choice = await chooseDownloadFolder(in: window, count: items.count, bytes: bytes) }
            guard let choice, choice.isFileURL else { return nil }
            try requireCurrent()
            _ = try localRoots(for: choice)
            let lease = try await FolderAccessLease.acquireWithoutMaterializing(choice)
            directory = choice
            access = lease
            observed = nil
        }
        try requireCurrent()
        let coordinator = browser.operationCoordinator, owner = UUID()
        let operation: UUID?
        if let dropTask {
            guard browser.startOperationPresentation("Preparing the selected Google Drive files…"),
                  let id = browser.operationPresentationID else { throw FileOperationFailure.unavailable }
            browser.operationTask = dropTask
            operation = id
        } else {
            guard coordinator.begin(owner: owner) else { throw FileOperationFailure.unavailable }
            operation = nil
        }
        defer {
            if operation != nil { browser.finishOperationPresentation() }
            else { coordinator.finish(owner: owner) }
        }
        func report(_ phase: String, _ message: String, progress: BrowserViewController.StatusContextProgress) {
            guard !Task.isCancelled else { return }
            if let operation, browser.operationPresentationID == operation, !browser.operationStopRequested {
                browser.operationPresentation = .init(phaseTitle: phase,
                    percentage: Double(progress.completed) / Double(progress.total), summary: message, destinationPath: directory.path)
                browser.updateOperationProgressControls()
            }
            status(message, operation == nil ? progress : nil)
        }
        try await coordinator.prepareOperationState(for: engine)
        try requireCurrent()
        report("Download", "Downloading and checking \(items.count.formatted()) Drive files…", progress: .init(completed: 0, total: items.count))
        let plans = try await session.prepareDownloads(ids: items.map(\.id), in: page, to: directory, using: engine,
            chosenCloudRoots: localRoots(for: directory), retaining: access, observing: observed)
        do { try requireCurrent() }
        catch {
            for plan in plans { await engine.discardUnusedReceivedFile(plan) }
            throw error
        }

        var batch = RemoteDownloadBatchPresentation(files: items.map { (UUID(), $0.name) }, parent: directory, engine: engine)
        var submitted = 0
        for (index, plan) in plans.enumerated() {
            do {
                try requireCurrent()
                _ = try localRoots(for: directory)
            } catch {
                batch.notice = Task.isCancelled ? "Download stopped. Open Results to see the completed files."
                    : "The selection or destination changed. Open Results to see the completed files."
                break
            }
            report("Save", "Saving file \((index + 1).formatted()) of \(plans.count.formatted())…",
                   progress: .init(completed: index, total: plans.count))
            let outcome = await engine.performReceivedFile(plan)
            submitted = index + 1
            batch.record(outcome, index: index, stagingRemoved: true)
            if outcome.result.disposition != .succeeded { break }
        }
        for plan in plans.dropFirst(submitted) { await engine.discardUnusedReceivedFile(plan) }
        batch.stopped = Task.isCancelled
        if browser.recoverableFileOperations === engine && !browser.isBrowserSuspended {
            browser.recordRemoteDownloadBatch(batch)
        } else {
            coordinator.reloadLocalDirectory(directory)
        }
        return batch.summary
    }

    private static func chooseDownloadFolder(in window: NSWindow, count: Int, bytes: Int) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Download Selected Google Drive Files"
        panel.prompt = "Download Here"
        panel.message = "Choose a local folder for \(count.formatted()) files (\(FileSizeText.string(Int64(bytes)))). Existing files stay in place."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        let result: NSApplication.ModalResponse = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: { Task { @MainActor in panel.cancel(nil) } }
        return !Task.isCancelled && result == .OK ? panel.url : nil
    }
}
