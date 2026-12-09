import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(Qualification) import LocalStorage
@_spi(Qualification) import NetworkStorage

/// Only the exact, fully consumed move clipboard may be cleared on completion.
struct MoveClipboardContext {
    let changeCount: Int
    let sources: [URL]
    let operationSources: [URL]
    let revision: UUID
}

@MainActor
extension BrowserViewController {
    var canModifyCurrentFolder: Bool {
        !isBrowserSuspended && !isOfflineCurrentFolder && !isReadOnlyFileSession && !metadataSearch.isShowingResults && location.directoryURL != nil && operationTask == nil && operationPreparationTask == nil
            && cutPreparationTask == nil && !isLoading && view.window?.attachedSheet == nil
            && operationCoordinator.activeOwner == nil && operationCoordinator.preparationOwner == nil
            && operationCoordinator.transfers.canRunExclusiveCommand
            && hasFileCommandFocus
    }

    var ordinaryRenameRequiresFinder: Bool {
        guard let folder = location.directoryURL else { return false }
        if KnownCloudLocation.contains(folder, including: chosenCloudRoots) { return true }
        guard selectedItemCount == 1, let item = orderedSelectedURLs.first,
              let row = rowsByURL[item], displayedEntries.indices.contains(row) else { return false }
        return displayedEntries[row].isDataless
    }

    var canRenameLocalSelection: Bool {
        canModifyCurrentFolder && selectedItemCount == 1 && !ordinaryRenameRequiresFinder
    }

    var canTrashCurrentSelection: Bool {
        if isArchiveLocation {
            // In an archive, Delete uses only a checked original update.
            return ZIPOriginalUpdateFeature.available && hasFileCommandFocus && !isBrowserSuspended
                && view.window?.attachedSheet == nil && !(view.window?.firstResponder is NSTextView)
                && currentArchive?.canRemoveOriginal == true
        }
        return canModifyCurrentFolder && currentTrashSelectionSupported
    }

    /// The kind/policy check is also used after our own preparation has reserved
    /// the command. Requiring an idle browser again would reject that reservation.
    private var currentTrashSelectionSupported: Bool {
        let items = selectedURLs
        guard !items.isEmpty, !ordinaryOperationRequiresFinder(items) else { return false }
        switch NativeLocalProtectionPolicy.trashPolicy {
        case .held: return false
        case .existingVerifiedPaths: return true
        case .regularFilesOnly:
            return items.allSatisfy { url in
                guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return false }
                return displayedEntries[row].kind == .file
            }
        case .regularFilesAndDirectories:
            return items.allSatisfy { url in
                guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return false }
                let kind = displayedEntries[row].kind
                return kind == .file || kind == .directory || kind == .package || kind == .symbolicLink
            }
        }
    }

    func ordinaryOperationRequiresFinder(_ urls: some Sequence<URL>) -> Bool {
        let roots = chosenCloudRoots
        return urls.contains { url in
            guard let index = rowsByURL[url], displayedEntries.indices.contains(index) else {
                return KnownCloudLocation.contains(url, including: roots)
            }
            let entry = displayedEntries[index]
            let location = entry.kind == .directory || entry.kind == .package ? url : url.deletingLastPathComponent()
            return entry.isDataless || KnownCloudLocation.contains(location, including: roots)
        }
    }

    var canTransferIntoCurrentLocalFolder: Bool {
        guard canAdmitTransfer, let directory = location.directoryURL else { return false }
        return !ordinaryOperationRequiresFinder([directory])
    }

    var hasFileCommandFocus: Bool {
        guard isActiveCommandPane else { return false }
        #if DEBUG
        if isVerificationSession && permitsBackgroundVerification { return true }
        #endif
        guard let window = view.window else { return false }
        return NSApplication.shared.keyWindow === window
    }


    func clearCutSelection() {
        let selected = selectedURLs
        clipboardState.clear()
        renderTransferFeedback()
        reloadFileRows(preserving: selected)
    }

    func reloadFileRows(preserving selection: Set<URL>) {
        let previous = updatingSelection
        updatingSelection = true
        refreshFilePresentation(selection: selection, scrollOffset: currentScrollOffset)
        updatingSelection = previous
    }

    @objc func cutFileURLs(_ sender: Any?) {
        if isArchiveLocation { captureArchiveClipboard(.move); return }
        if isRemoteLocation { cutRemoteSelection(); return }
        guard canPrepareTransferClipboard, !orderedSelectedURLs.isEmpty else { return }
        let urls = orderedSelectedURLs
        guard !ordinaryOperationRequiresFinder(urls) else {
            status.stringValue = FileOperationFailure.cloudOperationUnsupported.userMessage
            return
        }
        clearCutSelection()
        let revision = clipboardRevision
        let tab = activeID, visit = sessionID
        let state = clipboardState
        let board = transferPasteboard
        let feedbackID = transferFeedback?.id
        let pasteboardChange = board.changeCount
        cutPreparationTask = Task { [weak self, fileOperations] in
            guard let self else { return }
            let lifetime = await self.accessLifetime(for: urls)
            defer {
                withExtendedLifetime(lifetime) {}
                if self.clipboardState === state, self.clipboardRevision == revision { self.cutPreparationTask = nil }
            }
            do {
                let selection = try await fileOperations.observeSelection(urls, preventingMaterialization: true)
                let stillCurrent = {
                    !Task.isCancelled && !self.isBrowserSuspended && self.activeID == tab && self.sessionID == visit
                        && self.clipboardState === state && self.transferPasteboard === board
                        && self.clipboardRevision == revision && self.transferFeedback?.id == feedbackID
                }
                guard board.changeCount == pasteboardChange, stillCurrent() else { return }
                let publication = self.clipboardWriter(nil, selection.urls)
                let publishedGeneration: Int?
                switch publication {
                case .files(let receipt):
                    publishedGeneration = receipt.urls == selection.urls && receipt.isCurrent(on: board) ? receipt.changeCount : nil
                case .unownedFiles(let proof):
                    publishedGeneration = selection.urls.count > 1024 && proof.isCurrent(on: board) ? proof.changeCount : nil
                case .text, .failed:
                    publishedGeneration = nil
                }
                @MainActor func refusePublication() {
                    // A writer/native read may have installed a newer Copy.
                    guard stillCurrent() else { return }
                    self.clearCutSelection()
                    self.status.stringValue = "The file references could not be placed on the clipboard. Try again."
                }
                guard stillCurrent() else { return }
                guard let publishedGeneration else { refusePublication(); return }
                // Cut always decodes native references; publication is provenance,
                // never an owned Copy cache or source/access observation.
                guard let capture = BrowserClipboard.readFiles(from: board, isCurrent: stillCurrent),
                      capture.urls == selection.urls, capture.changeCount == publishedGeneration,
                      capture.isCurrent(on: board) else { refusePublication(); return }
                // Last native IPC has returned; fence local context before install.
                guard stillCurrent() else { return }
                self.pendingCut = selection
                self.pendingCutChangeCount = capture.changeCount
                self.cutURLs = Set(urls)
                self.transferFeedback = TransferClipboardFeedback(intent: .move, urls: selection.urls,
                    changeCount: capture.changeCount)
                state.beginObservation()
                self.reloadFileRows(preserving: self.selectedURLs)
                self.renderTransferFeedback()
            } catch {
                if !Task.isCancelled { self.showOperationError(error) }
            }
        }
    }

    @objc func pasteFileURLs(_ sender: Any?) {
        if pasteScopedItem() { return }
        if isArchiveLocation { pasteLocalCopiesIntoArchive(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.pasteLocalCopies(); return }
        if isDropboxLocation { currentDropboxTab?.pasteLocalCopy(); return }
        if isOneDriveLocation { currentOneDriveTab?.pasteLocalCopy(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.pasteLocalCopy(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.pasteLocalCopy(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.pasteLocalFile(); return }
        if isSeafileLocation { currentSeafileTab?.pasteLocalCopy(); return }
        if isS3BucketLocation { currentS3BucketTab?.pasteLocalCopies(); return }
        if isWebDAVLocation { currentWebDAVTab?.pasteLocalCopy(); return }
        if isSFTPLocation, let owner = sftpTabs[activeID] { _ = sftpDropUpload.pasteClipboard(to: owner); return }
        if isSMBLocation, let owner = smbTabs[activeID] { _ = smbUpload.pasteClipboard(to: owner); return }
        if let folder = chosenICloudTextFolder { pasteLocalCopiesIntoICloud(folder); return }
        guard canAdmitTransfer, let destination = location.directoryURL else { return }
        pasteFiles(into: destination)
    }

    @objc func pasteWithOptions(_ sender: Any?) {
        guard canAdmitTransfer, recoverableFileOperations != nil,
              !(view.window?.firstResponder is NSTextView), let destination = location.directoryURL else { return }
        pasteFiles(into: destination, chooseMetadata: true)
    }

    /// Finder's explicit Move Copied Items command observes clipboard sources
    /// before execution; text editing continues through the native responder.
    @objc func moveCopiedFiles(_ sender: Any?) {
        guard canAdmitTransfer, !(view.window?.firstResponder is NSTextView),
              let destination = location.directoryURL else { return }
        pasteFiles(into: destination, forceMove: true)
    }

    var selectedFolderURL: URL? {
        guard selectedItemCount == 1, let url = orderedSelectedURLs.first,
              let row = rowsByURL[url], displayedEntries.indices.contains(row), displayedEntries[row].kind == .directory else { return nil }
        return url
    }

    @objc func pasteIntoSelection(_ sender: Any?) {
        guard canAdmitTransfer, let destination = selectedFolderURL else { return }
        pasteFiles(into: destination)
    }

    func pasteFiles(into destination: URL, forceMove: Bool = false, chooseMetadata: Bool = false) {
        let diagnostic = ApplicationDiagnostics.shared.workflow(.browse, context: .init(.clipboardCapture))
        guard !hasScopedItemPasteboardType else {
            diagnostic.event(.blocked, context: .init(.clipboardCapture))
            status.stringValue = "Paste this item in another folder in its original server tab."
            return
        }
        guard canAdmitTransfer else {
            let state = ApplicationDiagnostics.shared.dispatchSnapshot(self)
            diagnostic.event(.blocked, context: .init(.queueAdmission, flags: (state?.flags ?? []) + [.queueUnavailable],
                queueDepth: state?.queueDepth.map(Int.init)))
            return
        }
        guard !ordinaryOperationRequiresFinder([destination]) else {
            let error = FileOperationFailure.cloudOperationUnsupported
            status.stringValue = error.userMessage
            diagnostic.event(.blocked, context: .init(.clipboardCapture), error: DiagnosticErrors.project(error))
            return
        }
        synchronizeTransferClipboard()
        guard let capture = clipboardState.readFiles(allowOwnedCopy: !forceMove && pendingCut == nil) else {
            status.stringValue = "The clipboard changed. Choose Paste or Move Copied Items again."
            diagnostic.event(.blocked, context: .init(.clipboardCapture, flags: [.clipboardChanged]))
            return
        }
        let urls = capture.urls
        guard !urls.isEmpty else {
            status.stringValue = "Copy files or folders before pasting here."
            diagnostic.event(.blocked, context: .init(.clipboardCapture, flags: [.clipboardEmpty]), count: 0)
            return
        }
        guard !clipboardState.copyRequiresFinder(changeCount: capture.changeCount),
              !ordinaryOperationRequiresFinder(urls) else {
            let error = FileOperationFailure.cloudOperationUnsupported
            status.stringValue = error.userMessage
            diagnostic.event(.blocked, context: .init(.clipboardCapture), error: DiagnosticErrors.project(error))
            return
        }
        diagnostic.event(.completed, context: .init(.clipboardCapture), count: UInt64(urls.count))
        let pasteboardChange = capture.changeCount
        let cut = pendingCutChangeCount == pasteboardChange && pendingCut?.urls == urls ? pendingCut : nil
        if cut == nil && pendingCut != nil { clearCutSelection() }
        let tab = activeID, visit = sessionID
        let revision = clipboardRevision
        let metadata = settings.transferMetadata.policy
        let copyExecution = settings.copyExecutionRequest
        if let engine = recoverableFileOperations {
            guard capture.isCurrent(on: transferPasteboard) else {
                diagnostic.event(.blocked, context: .init(.clipboardCapture, flags: [.clipboardChanged]))
                return
            }
            let move = forceMove || cut != nil
            let context = move ? MoveClipboardContext(changeCount: pasteboardChange,
                sources: urls, operationSources: cut?.urls ?? urls, revision: revision) : nil
            let admitted = operationCoordinator.transfers.enqueue(sources: urls, destination: destination,
                move: move, title: move ? "Moving items…" : "Copying items…", origin: self, engine: engine,
                observation: cut, clipboard: context, metadataPolicy: metadata,
                copyExecution: move ? .standard : copyExecution, chooseMetadata: chooseMetadata)
            status.stringValue = admitted == nil ? "The transfer queue is full or another command is active."
                : "\(move ? "Move" : "Copy") added to the queue."
            diagnostic.event(admitted == nil ? .blocked : .admitted,
                context: .init(.queueAdmission, flags: admitted == nil ? [.queueUnavailable] : [],
                    queueDepth: operationCoordinator.transfers.state.waiting.count), count: UInt64(urls.count))
            return
        }
        prepareOperation(observing: [destination], directory: true, preventingMaterialization: true) { browser, observation, preparedAccess in
            guard capture.isCurrent(on: browser.transferPasteboard) else {
                browser.status.stringValue = "The clipboard changed. Choose Paste or Move Copied Items again."
                diagnostic.event(.blocked, context: .init(.clipboardCapture, flags: [.clipboardChanged]))
                return
            }
            let policy: TransferMetadataPolicy
            if chooseMetadata {
                guard let chosen = await browser.chooseTransferMetadata(default: metadata) else { return }
                policy = chosen
            } else { policy = metadata }
            let moveSelection: FileOperationSelection?
            if forceMove && cut == nil {
                do {
                    let lifetime = await browser.accessLifetime(for: urls)
                    defer { withExtendedLifetime(lifetime) {} }
                    moveSelection = try await browser.fileOperations.observeSelection(urls, preventingMaterialization: true)
                } catch { browser.showOperationError(error); return }
            } else { moveSelection = cut }
            guard !Task.isCancelled, !browser.isBrowserSuspended, browser.activeID == tab, browser.sessionID == visit,
                  capture.isCurrent(on: browser.transferPasteboard) else { return }
            let request: FileOperationRequest = moveSelection.map { .moveObserved(selection: $0, destinationDirectory: destination) }
                ?? .copy(sources: urls, destinationDirectory: destination)
            browser.beginFileOperation(request, title: moveSelection == nil ? "Copying items…" : "Moving items…",
                                       roots: urls + [destination], observing: observation,
                                       moveClipboard: moveSelection.map { MoveClipboardContext(changeCount: pasteboardChange,
                                           sources: urls, operationSources: $0.urls, revision: revision) }, metadataPolicy: policy,
                                       copyExecution: moveSelection == nil ? copyExecution : .standard,
                                       retaining: preparedAccess)
        }
    }

    var canOpenSelectionInNewTab: Bool {
        !isMetadataAccessQualification && canOpenBrowserTab && selectedFolderURL != nil
            && (!metadataSearch.isShowingResults || currentSyncedDrive == nil)
    }

    @objc func openSelectionInNewTab(_ sender: Any?) {
        guard canOpenSelectionInNewTab, let url = selectedFolderURL else { return }
        if currentSyncedDrive != nil {
            guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return }
            _ = openChosenCloudNeighbor(url, fromSelectedRow: displayedEntries[row], inNewTab: true)
            return
        }
        _ = openNewTab(at: .directory(url))
    }

    @objc func revealInFinder(_ sender: Any?) {
        let urls = orderedSelectedURLs.isEmpty ? location.directoryURL.map { [$0] } ?? [] : orderedSelectedURLs
        revealInFinder(urls: urls)
    }

    func revealInFinder(urls: [URL]) {
        guard !isMetadataAccessQualification, !urls.isEmpty else { return }
        #if DEBUG
        if isVerificationSession, let finderRevealForVerification {
            finderRevealForVerification(urls)
            return
        }
        #endif
        SystemFinderReveal.reveal(urls)
    }
}

@MainActor
enum SystemFinderReveal {
    private static let finderAppURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)

    /// Reveals items in macOS Finder even when Traverse is configured as the system `NSFileViewer`.
    static func reveal(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let viewer = (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["NSFileViewer"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let usesFinder = viewer == nil || viewer?.isEmpty == true || viewer == "com.apple.finder"
        if usesFinder {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
            return
        }
        // Explicitly open parent folder(s) in Finder.app so we never loop back into Traverse.
        var parents: [URL] = []
        var seen = Set<URL>()
        for url in urls {
            let parent = url.deletingLastPathComponent().standardizedFileURL
            if seen.insert(parent).inserted {
                parents.append(parent)
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(parents, withApplicationAt: finderAppURL, configuration: config)
    }
}

@MainActor
extension BrowserViewController {

    var canOpenContainingFolder: Bool {
        metadataSearch.showsChosenCloudResults ? metadataSearch.canOpenChosenContainingFolder : searchResultParentSelection != nil
    }

    private var searchResultParentSelection: (parent: URL, urls: [URL])? {
        guard metadataSearch.isShowingResults else { return nil }
        let urls = orderedSelectedURLs
        guard let parent = LocalPaneFileSelection.commonParent(of: urls) else { return nil }
        return (parent, urls)
    }

    @objc func openContainingFolder(_ sender: Any?) {
        if metadataSearch.showsChosenCloudResults { metadataSearch.openChosenContainingFolder(); return }
        guard let selection = searchResultParentSelection else { return }
        // Opening the parent is an ordinary fresh navigation; the search hint
        // grants no access, mutation or launch authority over the old results.
        navigate(to: .directory(selection.parent))
        tabs[activeIndex].state.selection = Set(selection.urls)
        focusBrowserContent()
    }

    var canCreateTextFile: Bool {
        if isArchiveLocation { return currentArchive?.canCreateFile == true }
        if isGoogleDriveLocation { return currentGoogleDriveTab?.canCreateTextFile == true }
        if isDropboxLocation { return currentDropboxTab?.canAddFiles == true }
        if isOneDriveLocation { return currentOneDriveTab?.canCreateTextFile == true }
        if isWebDAVLocation { return currentWebDAVTab?.canCreateEmptyTextFile == true }
        if isSeafileLocation { return currentSeafileTab?.canCreateTextFile == true }
        if isS3BucketLocation { return currentS3BucketTab?.canCreateTextFile == true }
        if isPCloudAPILocation { return currentPCloudAPITab?.canUploadFile == true }
        if isKoofrAPILocation { return currentKoofrAPITab?.canCreateEmptyFile == true }
        if isKDriveAPILocation { return currentKDriveAPITab?.canCreateFiles == true }
        if chosenICloudTextFolder != nil { return canRunICloudFolderAction(.createItem) }
        return LocalTextEditorFeature.ordinaryEnabled && canModifyCurrentFolder && recoverableFileOperations != nil
            && ApplicationLocalTextEditors.shared.documentReservationCount
                + ApplicationRemoteTextEditors.shared.allTextReservationCount < 4
    }

    @objc func createTextFile(_ sender: Any?) {
        if isArchiveLocation { currentArchive?.createFile(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.createTextFile(); return }
        if isDropboxLocation { currentDropboxTab?.createTextFile(); return }
        if isOneDriveLocation { currentOneDriveTab?.createTextFile(); return }
        if isSeafileLocation { currentSeafileTab?.createTextFile(); return }
        if isWebDAVLocation { currentWebDAVTab?.createTextFile(); return }
        if isS3BucketLocation { currentS3BucketTab?.createTextFile(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.createTextFile(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.createEmptyFile(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.createEmptyFile(); return }
        if isSFTPLocation, let owner = sftpTabs[activeID] { sftpNewFile.request(from: owner); return }
        if isSMBLocation, let owner = smbTabs[activeID] { smbNewItems.request(.textFile, from: owner); return }
        if let cloud = chosenICloudTextFolder { ApplicationLocalTextEditors.shared.createICloudItem(in: cloud, from: self, asFolder: false); return }
        guard canCreateTextFile else { return }
        ApplicationLocalTextEditors.shared.createTextFile(from: self)
    }

    @objc func createFolder(_ sender: Any?) {
        if isArchiveLocation { currentArchive?.createFolder(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.createFolder(); return }
        if isWebDAVLocation { currentWebDAVTab?.createFolder(); return }
        if isDropboxLocation { currentDropboxTab?.createFolder(); return }
        if isOneDriveLocation { currentOneDriveTab?.createFolder(); return }
        if isSeafileLocation { currentSeafileTab?.createFolder(); return }
        if isS3BucketLocation { currentS3BucketTab?.createFolder(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.createFolder(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.createFolder(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.createFolder(); return }
        if isSFTPLocation, let owner = sftpTabs[activeID] { sftpFileActions.request(.newFolder, from: owner); return }
        if isSMBLocation, let owner = smbTabs[activeID] { smbNewItems.request(.folder, from: owner); return }
        if let cloud = chosenICloudTextFolder { ApplicationLocalTextEditors.shared.createICloudItem(in: cloud, from: self, asFolder: true); return }
        guard canModifyCurrentFolder, let parent = location.directoryURL else { return }
        guard !ordinaryOperationRequiresFinder([parent]) else {
            status.stringValue = FileOperationFailure.cloudOperationUnsupported.userMessage
            return
        }
        let named = (sender as? NSMenuItem)?.representedObject as? String == "named-local-folder"
        let tab = activeID, visit = sessionID, presentation = filePresentationID
        let rename = named ? nil : inlineRename.reserveCreatedFolder(in: parent)
        prepareOperation(observing: [parent], directory: true, preventingMaterialization: true, onFinish: { [weak self] in
            self?.inlineRename.creationPreparationFinished(rename)
        }) { browser, observation, preparedAccess in
            let name: String
            if named {
                guard let chosen = await browser.promptForName(title: "New Folder", initial: "New Folder") else { return }
                name = chosen
            } else {
                do { name = try await LocalAvailableName.available(in: parent, preferredName: "New Folder") }
                catch { if !Task.isCancelled { browser.showOperationError(error) }; return }
                guard !Task.isCancelled, browser.location.directoryURL == parent,
                      browser.activeID == tab, browser.sessionID == visit, browser.filePresentationID == presentation,
                      rename == nil || browser.inlineRename.canAdmitCreatedFolder(rename) else { return }
            }
            browser.beginFileOperation(.createFolder(parent: parent, name: name), title: "Creating folder…", roots: [parent],
                                       observing: observation, retaining: preparedAccess, createdFolderRename: rename)
        }
        if operationPreparationTask == nil { inlineRename.creationPreparationFinished(rename) }
    }

    @objc func renameSelection(_ sender: Any?) {
        renameCurrentSelection(requiringContentFocus: false)
    }

    func renameCreatedFolderSelection() {
        renameCurrentSelection(requiringContentFocus: true)
    }

    private func renameCurrentSelection(requiringContentFocus: Bool) {
        if isGoogleDriveLocation { currentGoogleDriveTab?.renameSelectedItem(); return }
        if isDropboxLocation { currentDropboxTab?.renameSelectedItem(); return }
        if isOneDriveLocation { currentOneDriveTab?.renameSelectedItem(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.renameFolder(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.renameSelectedFile(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.renameSelectedItem(); return }
        if isWebDAVLocation { currentWebDAVTab?.renameSelection(); return }
        if isSMBLocation, let owner = smbTabs[activeID] { smbFileActions.request(.rename, from: owner); return }
        if isArchiveLocation { currentArchive?.renameSelection(); return }
        if isSFTPLocation, let owner = sftpTabs[activeID] { sftpFileActions.requestRename(from: owner); return }
        if let cloud = iCloudRenameItemSelection {
            ApplicationLocalTextEditors.shared.renameICloudItem(cloud.row, in: cloud.folder, from: self)
            return
        }
        guard canRenameLocalSelection, let source = orderedSelectedURLs.first else { return }
        let entry = rowsByURL[source].flatMap { row in displayedEntries.indices.contains(row) ? displayedEntries[row] : nil }
        // Foundation may normalize URL path components. The listing retains the
        // stored filename bytes, including intentional Unicode spelling changes.
        let name = entry?.name ?? source.lastPathComponent
        let ordinaryFile = entry?.kind == .file
        let tab = activeID, visit = sessionID, presentation = filePresentationID
        let requestID = inlineRename.reserve(source: source, requiresContentFocus: requiringContentFocus)
        prepareOperation(observing: [source], preventingMaterialization: true,
                         onFinish: { [weak self] in self?.inlineRename.cancel(requestID: requestID) }) { browser, observation, preparedAccess in
            let answer: String?
            if let prompt = browser.operationNamePrompt { answer = await prompt("Rename", name) }
            else { answer = await browser.inlineRename.begin(source: source, name: name, ordinaryFile: ordinaryFile, requestID: requestID) }
            guard let name = answer,
                  !Task.isCancelled, !browser.isBrowserSuspended, browser.isActiveCommandPane,
                  browser.activeID == tab, browser.sessionID == visit, browser.filePresentationID == presentation,
                  browser.selectedURLs == [source], !browser.metadataSearch.isShowingResults,
                  !browser.ordinaryRenameRequiresFinder,
                  browser.inlineRename.consume(requestID: requestID, source: source) else { return }
            browser.beginFileOperation(.rename(source: source, name: name), title: "Renaming item…", roots: [source],
                                       observing: observation, retaining: preparedAccess)
        }
    }

    var trashCommandTitle: String {
        if isGoogleDriveLocation { return "Move to Google Drive Trash…" }
        if isDropboxLocation { return "Move to Dropbox Deleted Files…" }
        if isOneDriveLocation { return "Move to OneDrive Recycle Bin…" }
        if isPCloudAPILocation { return "Move to pCloud Trash…" }
        if isKDriveAPILocation { return "Move to kDrive Trash…" }
        if isArchiveLocation && ZIPOriginalUpdateFeature.available { return "Remove from ZIP…" }
        if isArchiveLocation || isRemoteLocation { return "Move to Trash…" }
        return settings.asksBeforeMovingToTrash ? "Move to Trash…" : "Move to Trash"
    }

    @objc func trashSelection(_ sender: Any?) {
        if isGoogleDriveLocation { currentGoogleDriveTab?.moveSelectedItemToTrash(); return }
        if isDropboxLocation { currentDropboxTab?.moveSelectedFileToTrash(); return }
        if isOneDriveLocation { currentOneDriveTab?.moveSelectedItemToTrash(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.moveSelectedFileToTrash(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.moveSelectedFileToTrash(); return }
        if isSFTPLocation, let owner = sftpTabs[activeID] { sftpFileActions.requestDelete(from: owner); return }
        if isSMBLocation, let owner = smbTabs[activeID] { smbFileActions.request(.delete, from: owner); return }
        if isArchiveLocation {
            if canTrashCurrentSelection { currentArchive?.removeSelection() }
            return
        }
        moveLocalSelectionToTrash()
    }

    func toggleFinderTagByName(_ tagName: String, colorIndex: Int? = nil) {
        guard !isRemoteLocation, !isArchiveLocation, !showsComputerVolumes else { return }
        let urls = orderedSelectedURLs.filter(\.isFileURL)
        guard !urls.isEmpty else { return }
        let resolvedColor = colorIndex ?? FinderTagCatalogStore.shared.colorIndex(forTagNamed: tagName)
        let tab = activeID, visit = sessionID
        Task { @MainActor [weak self] in
            guard let self else { return }
            let access = await self.accessLifetime(for: urls)
            let outcome: (allPresent: Bool, updated: Int, failed: Int, updatedByURL: [URL: [FinderTagItem]]) = await Task.detached(priority: .userInitiated) {
                defer { withExtendedLifetime(access) {} }
                let lowered = tagName.lowercased()
                let existingByURL = Dictionary(uniqueKeysWithValues: urls.map { ($0, LocalMetadataMutation.readFinderTagItems(at: $0)) })
                let allPresent = urls.allSatisfy { url in
                    existingByURL[url]?.contains { $0.name.lowercased() == lowered } == true
                }
                var updated = 0
                var failed = 0
                var finalMap: [URL: [FinderTagItem]] = [:]
                for url in urls {
                    var items = existingByURL[url] ?? []
                    if allPresent {
                        items.removeAll { $0.name.lowercased() == lowered }
                    } else if !items.contains(where: { $0.name.lowercased() == lowered }) {
                        items.append(FinderTagItem(name: tagName, colorIndex: resolvedColor))
                    }
                    do {
                        try LocalMetadataMutation.setFinderTagItems(items, at: url)
                        finalMap[url] = LocalMetadataMutation.readFinderTagItems(at: url)
                        updated += 1
                    } catch {
                        failed += 1
                    }
                }
                return (allPresent, updated, failed, finalMap)
            }.value
            guard !self.isBrowserSuspended else { return }
            if outcome.updated > 0 {
                NotificationCenter.default.post(
                    name: FinderTagCatalogStore.tagsDidMutateNotification,
                    object: nil,
                    userInfo: ["tagsByURL": outcome.updatedByURL]
                )
            }
            guard self.activeID == tab, self.sessionID == visit else { return }
            if outcome.updated == 0 {
                self.status.stringValue = "Could not update tag “\(tagName)”. Check folder permissions or item lock status."
            } else if outcome.failed > 0 {
                self.status.stringValue = outcome.allPresent
                    ? "Removed “\(tagName)” from \(outcome.updated) item\(outcome.updated == 1 ? "" : "s") (\(outcome.failed) failed)."
                    : "Added “\(tagName)” to \(outcome.updated) item\(outcome.updated == 1 ? "" : "s") (\(outcome.failed) failed)."
            } else {
                self.status.stringValue = outcome.allPresent
                    ? "Removed “\(tagName)” tag from \(outcome.updated) item\(outcome.updated == 1 ? "" : "s")."
                    : "Added “\(tagName)” tag to \(outcome.updated) item\(outcome.updated == 1 ? "" : "s")."
            }
            self.applyMutatedFinderTags(outcome.updatedByURL)
        }
    }

    func applyMutatedFinderTags(_ updatedByURL: [URL: [FinderTagItem]]) {
        guard !updatedByURL.isEmpty else { return }
        var changed = false
        for idx in rawEntries.indices {
            if let items = updatedByURL[rawEntries[idx].url] {
                let entry = rawEntries[idx]
                rawEntries[idx] = FileEntry(
                    url: entry.url, name: entry.name, kind: entry.kind,
                    byteCount: entry.byteCount, modifiedAt: entry.modifiedAt,
                    createdAt: entry.createdAt, accessedAt: entry.accessedAt,
                    isDataless: entry.isDataless, finderTags: items.map(\.name),
                    finderTagItems: items
                )
                changed = true
            }
        }
        for idx in displayedEntries.indices {
            if let items = updatedByURL[displayedEntries[idx].url] {
                let entry = displayedEntries[idx]
                displayedEntries[idx] = FileEntry(
                    url: entry.url, name: entry.name, kind: entry.kind,
                    byteCount: entry.byteCount, modifiedAt: entry.modifiedAt,
                    createdAt: entry.createdAt, accessedAt: entry.accessedAt,
                    isDataless: entry.isDataless, finderTags: items.map(\.name),
                    finderTagItems: items
                )
                changed = true
            }
        }
        if changed {
            FinderTagCatalogStore.shared.observeEntries(displayedEntries)
            let selection = Set(orderedSelectedURLs)
            renderFilePresentation(selection: selection)
        }
    }

    func openSidebarFinderTag(_ tagName: String) {
        if isRemoteLocation || isArchiveLocation {
            navigate(to: .computer)
        }
        metadataSearch.searchFinderTag(tagName, scopeThisMac: true)
        syncSidebarSelection()
    }

    @objc func deleteSelectionPermanently(_ sender: Any?) {
        guard canModifyCurrentFolder, !isRemoteLocation, !isArchiveLocation, !showsComputerVolumes else { return }
        let urls = orderedSelectedURLs
        guard !urls.isEmpty, !ordinaryOperationRequiresFinder(urls),
              let window = view.window, window.attachedSheet == nil else { return }
        let tab = activeID, visit = sessionID
        let alert = NSAlert()
        alert.alertStyle = .warning
        if urls.count == 1 {
            alert.messageText = "Delete “\(urls[0].lastPathComponent)” permanently?"
            alert.informativeText = "This item will be deleted immediately. You can’t undo this action."
        } else {
            alert.messageText = "Delete \(urls.count.formatted()) items permanently?"
            alert.informativeText = "These items will be deleted immediately. You can’t undo this action."
        }
        let deleteButton = alert.addButton(withTitle: "Delete")
        deleteButton.hasDestructiveAction = true
        deleteButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = cancelButton
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self,
                  !self.isBrowserSuspended, self.activeID == tab, self.sessionID == visit,
                  self.orderedSelectedURLs == urls else { return }
            let token = UUID()
            guard self.operationCoordinator.beginPreparation(owner: token) else { return }
            self.operationPreparationID = token
            self.operationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.operationCoordinator.finishPreparation(owner: token)
                    if self.operationPreparationID == token { self.operationPreparationID = nil }
                    self.operationTask = nil
                }
                let access = await self.accessLifetime(for: urls)
                let (failed, firstError): (Int, String?) = await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime(access) {} }
                    var failureCount = 0
                    var firstMessage: String?
                    for url in urls {
                        do {
                            try FileManager.default.removeItem(at: url)
                        } catch {
                            failureCount += 1
                            if firstMessage == nil { firstMessage = error.localizedDescription }
                        }
                    }
                    return (failureCount, firstMessage)
                }.value
                if failed == 0 {
                    self.status.stringValue = urls.count == 1 ? "Deleted “\(urls[0].lastPathComponent)”." : "Deleted \(urls.count.formatted()) items."
                } else if let firstError, urls.count == 1 {
                    self.status.stringValue = "Could not delete “\(urls[0].lastPathComponent)”: \(firstError)"
                } else {
                    self.status.stringValue = "Deleted \((urls.count - failed).formatted()) of \(urls.count.formatted()) items."
                }
                self.refresh(nil)
            }
        }
    }

    @discardableResult
    func moveLocalSelectionToTrash(matching dragChoice: FileOperationSelection? = nil,
                                   retaining dragAccess: FileAccessLifetimes? = nil) -> Bool {
        guard canModifyCurrentFolder, currentTrashSelectionSupported else {
            status.stringValue = ordinaryOperationRequiresFinder(orderedSelectedURLs) ? FileOperationFailure.cloudOperationUnsupported.userMessage
                : OrdinaryNativeTrashFeature.moveHoldMessage
            return false
        }
        if GeneratedSandboxReview.ownedTrashRequested,
           !GeneratedSandboxReview.ownedTrashSourceAllowed(orderedSelectedURLs) { return false }
        let urls = orderedSelectedURLs
        guard dragChoice == nil || dragChoice?.urls == urls else { return false }
        let tab = activeID, visit = sessionID, originalLocation = location
        let presentation = filePresentationID
        // The gesture captures its confirmation policy. A controlled caller's
        // explicit override remains authoritative even when the default is direct.
        let asksBeforeMoving = settings.asksBeforeMovingToTrash
        let injectedPrompt = operationTrashPrompt
        prepareOperation(observing: urls, preventingMaterialization: true, retaining: dragAccess) { browser, observation, preparedAccess in
            guard let preparation = browser.operationPreparationID else { return }
            if let dragChoice, !dragChoice.matchesSelection(observation) || browser.filePresentationID != presentation {
                browser.status.stringValue = "The dragged items changed. Drag the current items to Trash again."
                return
            }
            let confirmed: Bool
            if let injectedPrompt { confirmed = await injectedPrompt(urls.count) }
            else if !asksBeforeMoving { confirmed = true }
            else if let window = browser.view.window {
                let alert = NSAlert()
                alert.messageText = urls.count == 1 ? "Move “\(urls[0].lastPathComponent)” to Trash?" : "Move \(urls.count) items to Trash?"
                alert.informativeText = "You can restore them from the system Trash."
                alert.addButton(withTitle: "Move to Trash")
                alert.addButton(withTitle: "Cancel")
                confirmed = await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
            } else { confirmed = false }
            guard confirmed else { return }
            guard !Task.isCancelled, !browser.isBrowserSuspended, !browser.isReadOnlyFileSession,
                  !browser.isOfflineCurrentFolder, !browser.metadataSearch.isShowingResults, !browser.isLoading,
                  browser.operationTask == nil, browser.activeID == tab, browser.sessionID == visit,
                  browser.location == originalLocation, browser.isActiveCommandPane,
                  browser.operationPreparationID == preparation,
                  browser.operationCoordinator.preparationOwner == preparation,
                  dragChoice == nil || browser.filePresentationID == presentation,
                  browser.orderedSelectedURLs == urls, browser.currentTrashSelectionSupported else {
                browser.status.stringValue = "The selection changed. Nothing was moved to Trash."
                return
            }
            browser.beginFileOperation(.trash(sources: urls), title: "Moving items to Trash…", roots: urls,
                                       observing: observation, retaining: preparedAccess)
        }
        return operationPreparationTask != nil
    }

    /// Observe before asking the user, and retain access through both the prompt
    /// and execution. A replacement occupant must never inherit that consent.
    func prepareOperation(observing urls: [URL], directory: Bool = false, preventingMaterialization: Bool = false,
                          retaining retainedAccess: FileAccessLifetimes? = nil,
                          onFinish: (@MainActor () -> Void)? = nil,
                          action: @escaping @MainActor (BrowserViewController, FileOperationSelection, FileAccessLifetimes) async -> Void) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, operationPreparationTask == nil, operationTask == nil else { return }
        let preparationID = UUID()
        guard operationCoordinator.beginPreparation(owner: preparationID) else { return }
        operationPreparationID = preparationID
        let tab = activeID
        let visit = sessionID
        operationPreparationTask = Task { [weak self, fileOperations] in
            guard let self else { return }
            let retained = retainedAccess ?? .init(leases: [])
            let fresh = await self.accessLifetime(for: urls.filter { !retained.covers($0) })
            let lifetime = FileAccessLifetimes(leases: retained.leases + fresh.leases)
            defer {
                withExtendedLifetime(lifetime) {}
                self.operationPreparationTask = nil
                self.operationPreparationID = nil
                self.operationCoordinator.finishPreparation(owner: preparationID)
                onFinish?()
                self.consumePendingDirectoryRefresh()
            }
            do {
                let observation: FileOperationSelection
                if directory {
                    observation = try await fileOperations.observeDirectory(urls[0], preventingMaterialization: preventingMaterialization)
                }
                else { observation = try await fileOperations.observeSelection(urls, preventingMaterialization: preventingMaterialization) }
                guard !Task.isCancelled, !self.isBrowserSuspended, self.activeID == tab, self.sessionID == visit else { return }
                await action(self, observation, lifetime)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), !self.isBrowserSuspended,
                      self.activeID == tab, self.sessionID == visit else { return }
                self.showOperationError(error, beforeFileChanges: true)
            }
        }
    }

    @objc func cancelFileOperation(_ sender: Any?) {
        if operationCoordinator.transfers.state.active != nil {
            operationCoordinator.transfers.stopActive()
            return
        }
        if let owner = workspace?.operationBrowser, owner !== self { owner.cancelFileOperation(sender); return }
        guard operationTask != nil else { return }
        operationStopRequested = true
        operationPresentation?.phaseTitle = "Stopping"
        operationPresentation?.stopping = true
        operationPresentation?.summary = "Stopping: finishing the current safe step. Completed changes are kept."
        updateOperationProgressControls()
        operationTask?.cancel()
    }

    func promptForName(title: String, initial: String, message: String? = nil,
                       lengthLimit: FilenamePrompt.LengthLimit = .utf8Bytes(255),
                       validating validation: ((String) -> String?)? = nil) async -> String? {
        if let prompt = operationNamePrompt { return await prompt(title, initial) }
        guard let window = view.window else { return nil }
        return await FilenamePrompt(title: title, initial: initial, message: message,
            lengthLimit: lengthLimit, validation: validation).choose(in: window)
    }

    func beginFileOperation(_ request: FileOperationRequest, title: String, roots: [URL], observing observation: FileOperationSelection? = nil,
                            moveClipboard: MoveClipboardContext? = nil, metadataPolicy: TransferMetadataPolicy = .strict,
                            copyExecution: CopyExecutionRequest = .standard, retaining retainedAccess: FileAccessLifetimes? = nil,
                            createdFolderRename: UUID? = nil) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, operationTask == nil else { return }
        if GeneratedSandboxReview.ownedTrashRequested {
            guard case .trash(let sources) = request,
                  GeneratedSandboxReview.ownedTrashSourceAllowed(sources),
                  recoverableFileOperations != nil else { return }
        }
        if let recoverable = recoverableFileOperations {
            beginRecoverableOperation(request, title: title, roots: roots, observing: observation, engine: recoverable,
                                      moveClipboard: moveClipboard, metadataPolicy: metadataPolicy, copyExecution: copyExecution,
                                      retaining: retainedAccess, createdFolderRename: createdFolderRename)
            return
        }
        guard metadataPolicy == .strict else { showOperationError(FileOperationFailure.unsupported); return }
        let initiatingTab = activeID
        let initiatingVisit = sessionID
        let initialCloudRoots = chosenCloudRoots
        guard startOperationPresentation(title, for: request) else { return }
        lastOperationResult = nil
        operationTask = Task { [weak self, fileOperations] in
            guard let self else { return }
            defer { self.inlineRename.creationOperationFinished(createdFolderRename) }
            let lifetime = await self.accessLifetime(for: roots)
            defer { withExtendedLifetime(lifetime) {}; withExtendedLifetime(retainedAccess) {} }
            var effective = request
            do {
                let conflicts = try await fileOperations.conflicts(for: request, observing: observation,
                    chosenCloudRoots: Array(Set(initialCloudRoots + self.chosenCloudRoots)))
                if !conflicts.isEmpty {
                    guard !Task.isCancelled, await self.confirmSkipping(conflicts) else {
                        self.finishOperationPresentation()
                        self.status.stringValue = "Operation cancelled before making changes."
                        return
                    }
                    guard let filtered = self.excludingConflicts(conflicts, from: request) else {
                        self.finishOperationPresentation()
                        self.status.stringValue = "All conflicting items were skipped."
                        return
                    }
                    effective = filtered
                }
                let result = await fileOperations.perform(effective, observing: observation,
                    chosenCloudRoots: Array(Set(initialCloudRoots + self.chosenCloudRoots)))
                self.lastOperationResult = result
                self.lastTransferContinuation = nil
                self.continuationMoveClipboard = nil
                self.finishOperationPresentation(result: result)
                self.consumeMoveClipboard(moveClipboard, after: result)
                self.refreshDirectoryAfterOperation(result, initiatingTab: initiatingTab, visit: initiatingVisit,
                                                    createdFolderRename: createdFolderRename)
                self.presentOperationResult(result)
            } catch {
                self.finishOperationPresentation()
                if !(error is CancellationError) { self.showOperationError(error) }
            }
        }
    }

    /// Both journaled and ordinary operations replace the listing in place.
    /// Current rows stay visible during the read; they grant no new authority.
    func refreshDirectoryAfterOperation(_ result: FileOperationResult, initiatingTab: UUID, visit: UUID,
                                        createdFolderRename: UUID? = nil) {
        var refreshed: BrowserViewController?
        defer { operationCoordinator.reloadLocalDirectories(affectedBy: result, excluding: refreshed) }
        guard activeID == initiatingTab, sessionID == visit, let parent = location.directoryURL else { return }
        let destinations = result.items.compactMap { $0.status == .succeeded ? $0.destination : nil }
        let rename = inlineRename.prepareCreatedFolderRefresh(createdFolderRename, result: result)
        if createdFolderRename == nil || rename != nil {
            let keepsSelection = result.items.allSatisfy { item in
                guard item.recoveryURLs.isEmpty else { return false }
                switch item.status {
                case .cancelled, .notStarted, .skipped, .failed(.conflict): return true
                default: return false
                }
            }
            tabs[activeIndex].state.selection = keepsSelection ? selectedURLs
                : Set(destinations.filter { $0.deletingLastPathComponent().path == parent.path })
        }
        tabs[activeIndex].state.scrollOffset = currentScrollOffset
        loadLocation(preservingVisibleRows: true, createdFolderRename: rename)
        refreshed = self
    }

    func consumeMoveClipboard(_ clipboard: MoveClipboardContext?, after result: FileOperationResult) {
        // Non-Move operations have no clipboard completion to render. Reloading
        // here would revoke a pending creation editor before its owned refresh.
        guard let clipboard else { return }
        clipboardState.consumeCompletedMove(clipboard, after: result)
        renderTransferFeedback()
        reloadFileRows(preserving: selectedURLs)
    }

    func finishOperationPresentation(result: FileOperationResult? = nil) {
        inlineRename.operationFinished(result)
        completedOperationDiagnosticTrace = operationDiagnosticTrace
        operationDiagnosticTrace = nil
        operationTask = nil
        endOperationProgressPresentation()
        validateNavigationButtons()
        consumePendingDirectoryRefresh()
    }

    func confirmSkipping(_ conflicts: [URL]) async -> Bool {
        if let prompt = operationConflictPrompt { return await prompt(conflicts) }
        guard let window = view.window else { return false }
        let alert = NSAlert()
        alert.messageText = "\(conflicts.count) destination item\(conflicts.count == 1 ? " already exists" : "s already exist")"
        alert.informativeText = conflicts.prefix(8).map(\.lastPathComponent).joined(separator: "\n") + "\n\nSkip these items and continue? Existing items will be kept."
        alert.addButton(withTitle: "Skip Conflicting Items")
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func excludingConflicts(_ conflicts: [URL], from request: FileOperationRequest) -> FileOperationRequest? {
        let names = Set(conflicts.map(\.lastPathComponent))
        switch request {
        case .copy(let sources, let destination):
            let remaining = sources.filter { !names.contains($0.lastPathComponent) }
            return remaining.isEmpty ? nil : .copy(sources: remaining, destinationDirectory: destination)
        case .move(let sources, let destination):
            let remaining = sources.filter { !names.contains($0.lastPathComponent) }
            return remaining.isEmpty ? nil : .move(sources: remaining, destinationDirectory: destination)
        case .moveObserved(let selection, let destination):
            let excluded = Set(selection.urls.filter { names.contains($0.lastPathComponent) })
            let remaining = selection.excluding(excluded)
            return remaining.urls.isEmpty ? nil : .moveObserved(selection: remaining, destinationDirectory: destination)
        default: return nil
        }
    }

    func presentOperationResult(_ result: FileOperationResult, recoveryAction: CopyRecoveryAction? = nil,
                                transferIsSettled: Bool = false) {
        let trace = completedOperationDiagnosticTrace ?? operationDiagnosticTrace
        ApplicationDiagnostics.shared.recordOperationResult(result, trace: trace)
        completedOperationDiagnosticTrace = nil
        lastOperationResult = result
        operationHistory.transferIsSettled = transferIsSettled
        operationHistory.diagnosticTrace = trace
        lastRecoveryAction = recoveryAction
        workspace?.browsers.values.forEach { $0.validateNavigationButtons() }
        operationResultsButton.isHidden = false
        operationResultsButton.isEnabled = canInspectLastOperationResult
        let description = OperationResultDescription(result: result, recoveryAction: recoveryAction, transferIsSettled: transferIsSettled)
        status.stringValue = description.summary
        if let presenter = operationResultPresenter { presenter(result); return }
        guard result.disposition != .succeeded, !description.canStayInFooter else { return }
        if settings.quietOperationFeedback && description.isQuietRoutineRefusal { return }
        showOperationResultSheet(result, recoveryAction: recoveryAction, transferIsSettled: transferIsSettled)
    }

    func showOperationError(_ error: Error, beforeFileChanges: Bool = false) {
        ApplicationDiagnostics.shared.recordOperationError(error)
        let failure = error as? FileOperationFailure
        if beforeFileChanges, let failure, failure.isTransferInputRefusal, failure != .accessDenied {
            status.stringValue = switch failure {
            case .notFound: "The selected item is unavailable. Refresh the folder and try again."
            case .sourceChanged: "The selected item changed. Refresh and try again."
            case .destinationChanged: "The destination changed. Choose it again."
            case .conflict: "An item already uses that name. Choose another name."
            default: failure.userMessage
            }
            return
        }
        let message = failure?.userMessage
            ?? (error as? StateDirectoryPreparationError)?.errorDescription ?? "The request could not be completed."
        if let presenter = operationErrorPresenter { presenter(message); return }
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "The operation could not start"
        alert.informativeText = message
        if failure == .accessDenied {
            alert.informativeText += "\n\n" + OperationResultDescription.folderAccessExplanation
            alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Choose Folder Access…")
            let initial = location.directoryURL
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertSecondButtonReturn else { return }
                DispatchQueue.main.async { self?.requestOperationFolderAccess(initialDirectory: initial) }
            }
        } else { alert.beginSheetModal(for: window) }
    }

    func fileResponderCommandEnabled(_ action: Selector?) -> Bool {
        synchronizeTransferClipboard()
        switch action {
        case #selector(FileTableView.undo(_:)): return canUndoFileOperation
        case #selector(FileTableView.cut(_:)): return commandEnabled(#selector(cutFileURLs(_:)), synchronizingClipboard: false)
        case #selector(FileTableView.copy(_:)): return commandEnabled(#selector(copyFileURLs(_:)), synchronizingClipboard: false)
        case #selector(FileTableView.paste(_:)): return commandEnabled(#selector(pasteFileURLs(_:)), synchronizingClipboard: false)
        default: return true
        }
    }
}
