import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

protocol CloudDownloadRow: Sendable {
    var id: UUID { get }
    var name: String { get }
    var byteCount: Int64? { get }
    var canDownload: Bool { get }
}

extension DropboxItem: CloudDownloadRow {}
extension OneDriveItem: CloudDownloadRow {}
extension WebDAVItem: CloudDownloadRow {}
extension SeafileItem: CloudDownloadRow {}
extension S3BucketItem: CloudDownloadRow {}

struct CloudDownloadGroup<Item: CloudDownloadRow> {
    let items: [Item]
    let bytes: Int64

    var ids: [UUID] { items.map(\.id) }
    var names: [String] { items.map(\.name) }
}

extension CloudFileListingView {
    func downloadGroup<Item: CloudDownloadRow>(from items: [Item], maximumFileBytes: Int64 = 16 << 20,
                                                accepting: (Item) -> Bool = { _ in true }) -> CloudDownloadGroup<Item>? {
        guard (2...8).contains(table.numberOfSelectedRows) else { return nil }
        let indices = table.selectedRowIndexes.compactMap { sourceIndex(for: $0) }
        guard indices.count == table.numberOfSelectedRows, indices.allSatisfy(items.indices.contains) else { return nil }
        let selected = indices.map { items[$0] }
        var bytes: Int64 = 0
        for item in selected {
            guard item.canDownload, accepting(item), CloudDownloadPresentation.validPaneFilename(item.name),
                  let length = item.byteCount, (0...maximumFileBytes).contains(length) else { return nil }
            bytes += length
        }
        guard bytes <= 64 << 20 else { return nil }
        return .init(items: selected, bytes: bytes)
    }
}

@MainActor extension CloudDownloadPresentation {
    static func publishGroup<Item: CloudDownloadRow>(_ group: CloudDownloadGroup<Item>, provider: String,
        from browser: BrowserViewController, in window: NSWindow, paneChoices: [LocalPaneDestination]?,
        initialCloudRoots: [URL], current: @escaping @MainActor @Sendable () -> Bool,
        progress: (BrowserViewController.StatusContextProgress) -> Void,
        preparing: (Item, URL, RecoverableFileOperations, [URL], any Sendable, FileOperationSelection,
                    @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan) async throws -> RemoteDownloadBatchPresentation? {
        guard current(), browser.canRunExclusiveFileCommand, let engine = browser.recoverableFileOperations else { return nil }
        let pane: LocalPaneDestination?
        let parent: URL
        if let paneChoices {
            guard let selected = LocalPaneDestination.choose(paneChoices, from: browser,
                in: browser.activeFileView, title: "Copy Files to Local Pane") else { return nil }
            pane = selected
            parent = selected.directory
        } else {
            pane = nil
            guard let chosen = await chooseFolder(for: group, provider: provider, in: window) else { return nil }
            parent = chosen
        }
        let canPublish: @MainActor @Sendable () -> Bool = {
            guard current(), browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
                  window.attachedSheet == nil, window.isKeyWindow || browser.isControlledVerification,
                  browser.recoverableFileOperations === engine else { return false }
            if let pane { return pane.currentBrowser(from: browser)?.recoverableFileOperations === engine }
            return true
        }
        func cloudRoots() -> [URL] { Array(Set(initialCloudRoots + browser.chosenCloudRoots)) }
        guard canPublish() else { throw FileOperationFailure.destinationChanged }
        guard !KnownCloudLocation.contains(parent, including: cloudRoots()) else {
            throw FileOperationFailure.cloudTextDestinationUnsupported
        }
        let access: any Sendable
        if let pane {
            guard let peer = pane.currentBrowser(from: browser) else { throw FileOperationFailure.destinationChanged }
            access = await peer.accessLifetime(for: [parent])
        } else {
            guard let choice = await browser.folderAccess.acceptChosenFolder(parent) else { throw FileOperationFailure.accessDenied }
            access = choice.lease
        }
        let coordinator = browser.operationCoordinator, id = UUID()
        guard canPublish(), coordinator.begin(owner: id) else { throw FileOperationFailure.unavailable }
        defer { coordinator.finish(owner: id) }
        try await coordinator.prepareOperationState(for: engine)
        guard canPublish() else { throw FileOperationFailure.destinationChanged }
        let observed = try await engine.observeLocalDownloadGroup(parent: parent, names: group.names, chosenCloudRoots: cloudRoots())
        var batch = RemoteDownloadBatchPresentation(files: group.items.map { ($0.id, $0.name) }, parent: parent, engine: engine)
        for (index, item) in group.items.enumerated() {
            do {
                try Task.checkCancellation()
                guard canPublish() else { throw FileOperationFailure.sourceChanged }
                progress(.init(completed: index, total: group.items.count))
                let plan = try await preparing(item, batch.items[index].destination, engine, cloudRoots(), access, observed, canPublish)
                guard canPublish(), !KnownCloudLocation.contains(parent, including: cloudRoots()) else {
                    await engine.discardUnusedReceivedFile(plan)
                    throw FileOperationFailure.sourceChanged
                }
                let outcome = await engine.performReceivedFile(plan)
                batch.record(outcome, index: index, stagingRemoved: true)
                if outcome.result.disposition != .succeeded { break }
            } catch {
                batch.notice = if Task.isCancelled { "The download stopped." }
                    else { failureMessage(error, provider: provider) }
                break
            }
        }
        batch.stopped = Task.isCancelled
        if batch.stopped, batch.notice.isEmpty { batch.notice = "The download stopped." }
        coordinator.refreshRecoveryHistory(for: engine, including: browser)
        if batch.completed > 0 || batch.items.contains(where: { $0.outcome?.recordID != nil }) {
            coordinator.reloadLocalDirectory(parent)
        }
        return batch
    }

    private static func failureMessage(_ error: Error, provider: String) -> String {
        if let error = error as? FileOperationFailure { return error.userMessage }
        if let error = error as? DropboxFailure { return error.userMessage }
        if let error = error as? OneDriveFailure { return error.userMessage }
        if let error = error as? WebDAVFailure { return error.userMessage }
        if let error = error as? SeafileFailure { return error.userMessage }
        if let error = error as? S3Failure { return error.userMessage }
        return "A file from \(provider) could not be verified."
    }

    private static func chooseFolder<Item>(for group: CloudDownloadGroup<Item>, provider: String, in window: NSWindow) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Download Selected Files"
        panel.prompt = "Download Here"
        panel.message = "Choose a local folder for \(group.items.count) files from \(provider) (\(FileSizeText.string(group.bytes))). Existing items are kept."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        let response = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        guard response == .OK, !Task.isCancelled, let url = panel.url, url.isFileURL else { return nil }
        return url
    }
}
