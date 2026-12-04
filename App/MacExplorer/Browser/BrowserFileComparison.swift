import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor struct ConnectedTextComparisonSelection {
    let name: String
    let provider: String
    let folderName: String?
    let isCurrent: () -> Bool
    let read: () async throws -> TextDocumentValue
    let validate: () async throws -> Void

    var label: String { [provider, folderName, name].compactMap { $0 }.joined(separator: " › ") }
}

@MainActor extension BrowserViewController {
    private struct TextComparisonPeer {
        let destination: LocalPaneDestination
        let file: FileEntry
    }

    private struct ArchiveFilePair {
        let member: ArchiveTextComparisonMember
        let file: FileEntry
        let archiveFirst: Bool
    }

    private enum ConnectedTextPair {
        case cloud(ConnectedTextComparisonSelection, ConnectedTextComparisonSelection, title: String)
        case local(ConnectedTextComparisonSelection, FileEntry, browser: BrowserViewController, cloudFirst: Bool)
    }

    var textComparisonTitle: String {
        let count = if isArchiveLocation { currentArchive?.selectedCount ?? 0 }
            else if isGoogleDriveLocation { currentGoogleDriveTab?.table.numberOfSelectedRows ?? 0 }
            else if let table = activeFileView as? RemoteFileTableView, location.isLiveCloudStorageRoute { table.numberOfSelectedRows }
            else { selectedItemCount }
        return count == 1 ? "Compare Text with Other Pane…" : "Compare Text Files…"
    }

    var canCompareTextFiles: Bool {
        if isArchiveLocation {
            return hasFileCommandFocus && !isBrowserSuspended && view.window?.attachedSheet == nil
                && (currentArchive?.canCompareSelectedText == true || workspace?.canPerformDividerAction(.compareText) == true)
        }
        return comparisonFilePair != nil || acrossPaneTextSelection != nil
            || (hasFileCommandFocus && workspace?.canPerformDividerAction(.compareText) == true)
    }

    private var comparisonSingleFile: LocalPaneFileSelection? {
        guard !isLoading, selectedItemCount == 1, let directory = location.directoryURL, directory.isFileURL,
              let url = orderedSelectedURLs(upTo: 1).first else { return nil }
        let selection = LocalPaneFileSelection(browser: self, url: url, directory: directory)
        return selection.isCurrent ? selection : nil
    }

    private var acrossPaneTextSelection: (source: LocalPaneFileSelection, file: FileEntry, peers: [TextComparisonPeer])? {
        guard isViewLoaded, hasFileCommandFocus, isActiveCommandPane, view.window?.attachedSheet == nil,
              let source = comparisonSingleFile, let file = comparisonRow(at: source.url) else { return nil }
        let peers = LocalPaneDestination.available(from: self, for: .comparison).compactMap { destination -> TextComparisonPeer? in
            guard let target = workspace?.browsers[destination.pane]?.textComparisonTarget(for: source.url),
                  target.url.standardizedFileURL != source.url.standardizedFileURL else { return nil }
            return .init(destination: destination, file: target)
        }
        return peers.isEmpty ? nil : (source, file, peers)
    }

    private var selectedComparisonRow: FileEntry? {
        guard let selection = comparisonSingleFile else { return nil }
        return comparisonRow(at: selection.url)
    }

    private func comparisonRow(at url: URL) -> FileEntry? {
        guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return nil }
        let entry = displayedEntries[row]
        return entry.hasListedFileIdentity ? entry : nil
    }

    private func textComparisonTarget(for source: URL) -> FileEntry? {
        selectedComparisonRow ?? matchingTextFile(named: source.lastPathComponent)
    }

    private func matchingTextFile(named name: String) -> FileEntry? {
        guard selectedItemCount == 0,
              let type = EditorOpeningSupport.key(forFilename: name), EditorOpeningSupport.extensions.contains(type) else { return nil }
        guard let entry = matchingLocalItem(named: name, kind: .file),
              entry.hasListedFileIdentity, let bytes = entry.byteCount,
              (0...Int64(TextDocumentValue.maximumBytes)).contains(bytes) else { return nil }
        return entry
    }

    private var localFolderForNameMatch: URL? {
        guard isViewLoaded, !isBrowserSuspended, !isOfflineCurrentFolder, !isReadOnlyFileSession,
              !metadataSearch.isShowingResults, !isLoading, let directory = location.directoryURL, directory.isFileURL else { return nil }
        return directory
    }

    private func matchingLocalItem(named name: String, kind: FileKind) -> FileEntry? {
        guard let directory = localFolderForNameMatch else { return nil }
        let url = directory.appendingPathComponent(name, isDirectory: kind == .directory || kind == .package)
        guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return nil }
        let entry = displayedEntries[row]
        return entry.kind == kind && entry.name.utf8.elementsEqual(name.utf8) ? entry : nil
    }

    func unselectedNameMatch(for source: BrowserViewController) -> URL? {
        guard source !== self, source.localFolderForNameMatch != nil, source.selectedItemCount == 1,
              selectedItemCount == 0, let url = source.orderedSelectedURLs(upTo: 1).first,
              let row = source.rowsByURL[url], source.displayedEntries.indices.contains(row) else { return nil }
        let item = source.displayedEntries[row]
        return matchingLocalItem(named: item.name, kind: item.kind)?.url
    }

    private func comparisonWindow(with peer: BrowserViewController) -> NSWindow? {
        guard let workspace, !workspace.isClosing, peer.workspace === workspace,
              let parent = viewIfLoaded?.window, peer.viewIfLoaded?.window === parent, parent.attachedSheet == nil else { return nil }
        return parent
    }

    private func archiveTextPair(with peer: BrowserViewController) -> (ArchiveTextComparisonMember, ArchiveTextComparisonMember)? {
        guard comparisonWindow(with: peer) != nil, let left = currentArchive?.selectedTextForPaneComparison,
              let right = peer.currentArchive?.selectedTextForPaneComparison,
              left.archive != right.archive || !left.path.utf8.elementsEqual(right.path.utf8) else { return nil }
        return (left, right)
    }

    func canCompareArchiveListings(with peer: BrowserViewController) -> Bool {
        guard comparisonWindow(with: peer) != nil, let left = currentArchive?.folderForListingComparison,
              let right = peer.currentArchive?.folderForListingComparison else { return false }
        return left != right
    }

    func compareArchiveListings(with peer: BrowserViewController) -> Bool {
        guard canCompareArchiveListings(with: peer), let parent = comparisonWindow(with: peer),
              let left = currentArchive?.listingForPaneComparison, let right = peer.currentArchive?.listingForPaneComparison else { return false }
        ArchiveFolderListing.show(left, right, from: self, peerAccess: peer.folderAccess, relativeTo: parent)
        return true
    }

    private var residentComparisonFile: FileEntry? {
        guard let entry = selectedComparisonRow,
              let bytes = entry.byteCount, (0...Int64(TextDocumentValue.maximumBytes)).contains(bytes),
              entry.modifiedAt != nil, !entry.isDataless,
              let suffix = EditorOpeningSupport.key(forFilename: entry.name), EditorOpeningSupport.extensions.contains(suffix) else { return nil }
        return entry
    }

    private func archiveFilePair(with peer: BrowserViewController) -> ArchiveFilePair? {
        guard comparisonWindow(with: peer) != nil else { return nil }
        if let left = currentArchive?.selectedTextForPaneComparison, let right = peer.residentComparisonFile {
            return .init(member: left, file: right, archiveFirst: true)
        }
        if let left = residentComparisonFile, let right = peer.currentArchive?.selectedTextForPaneComparison {
            return .init(member: right, file: left, archiveFirst: false)
        }
        return nil
    }

    private var connectedTextSelection: ConnectedTextComparisonSelection? {
        if let drive = currentGoogleDriveTab?.selectedTextForPaneComparison {
            return .init(name: drive.item.name, provider: "Google Drive", folderName: drive.page.path.last.map(GoogleDriveFolderLocation.visibleName),
                isCurrent: drive.isCurrent, read: { try await drive.read() }, validate: { try await drive.validate() })
        }
        return currentWebDAVTab?.selectedTextForPaneComparison ?? currentDropboxTab?.selectedTextForPaneComparison
            ?? currentOneDriveTab?.selectedTextForPaneComparison ?? currentSeafileTab?.selectedTextForPaneComparison
            ?? currentS3BucketTab?.selectedTextForPaneComparison
    }

    private func connectedTextPair(with peer: BrowserViewController) -> ConnectedTextPair? {
        guard peer !== self, comparisonWindow(with: peer) != nil else { return nil }
        let first = connectedTextSelection, second = peer.connectedTextSelection
        if let first, let second {
            let bothDrive = isGoogleDriveLocation && peer.isGoogleDriveLocation
            if bothDrive && currentGoogleDriveTab?.selectedTextForPaneComparison?.item.id
                == peer.currentGoogleDriveTab?.selectedTextForPaneComparison?.item.id { return nil }
            return .cloud(first, second, title: bothDrive ? "Compare Google Drive Files" : "Compare Cloud Text Files")
        }
        if let first, let local = peer.residentComparisonFile { return .local(first, local, browser: peer, cloudFirst: true) }
        if let second, let local = residentComparisonFile { return .local(second, local, browser: self, cloudFirst: false) }
        return nil
    }

    private func textSelectionPair(with peer: BrowserViewController, matchingName: Bool) -> (FileEntry, FileEntry)? {
        guard comparisonWindow(with: peer) != nil else { return nil }
        let pair: (FileEntry, FileEntry)
        switch (selectedComparisonRow, peer.selectedComparisonRow, matchingName) {
        case (let left?, let right?, false): pair = (left, right)
        case (let left?, nil, true):
            guard let right = peer.matchingTextFile(named: left.name) else { return nil }
            pair = (left, right)
        case (nil, let right?, true):
            guard let left = matchingTextFile(named: right.name) else { return nil }
            pair = (left, right)
        default: return nil
        }
        return pair.0.url.standardizedFileURL != pair.1.url.standardizedFileURL ? pair : nil
    }

    func canCompareSelectedText(with peer: BrowserViewController, matchingName: Bool = false) -> Bool {
        (!matchingName && (archiveTextPair(with: peer) != nil || archiveFilePair(with: peer) != nil
            || connectedTextPair(with: peer) != nil))
            || textSelectionPair(with: peer, matchingName: matchingName) != nil
    }

    func compareSelectedText(with peer: BrowserViewController, matchingName: Bool = false) -> Bool {
        if !matchingName, let pair = connectedTextPair(with: peer), let parent = comparisonWindow(with: peer) {
            presentConnectedTextComparison(pair, relativeTo: parent)
            return true
        }
        if !matchingName, let (left, right) = archiveTextPair(with: peer), let parent = comparisonWindow(with: peer) {
            ArchiveTextReview.show(left, right, from: self, peerAccess: peer.folderAccess, relativeTo: parent)
            return true
        }
        if !matchingName, let pair = archiveFilePair(with: peer), let parent = comparisonWindow(with: peer) {
            ArchiveTextReview.show(pair.member, file: pair.file, archiveFirst: pair.archiveFirst,
                from: self, peerAccess: peer.folderAccess, relativeTo: parent)
            return true
        }
        guard let (left, right) = textSelectionPair(with: peer, matchingName: matchingName) else { return false }
        presentLocalTextComparison(left, right, peerAccess: peer.folderAccess)
        return true
    }

    private func presentConnectedTextComparison(_ pair: ConnectedTextPair, relativeTo parent: NSWindow) {
        guard let workspace, !workspace.isClosing else { return }
        let labels: EditorComparisonWindow.Labels, left: String, right: String
        let read: @MainActor () async throws -> TextComparisonDocuments
        let changed = "A file or selection changed. Select the files again to compare their current versions."
        switch pair {
        case .cloud(let first, let second, let title):
            (left, right) = (first.name, second.name)
            let source = first.provider == second.provider ? first.provider : "\(first.provider) and \(second.provider)"
            labels = .init(title: title, source: source,
                left: first.label, right: second.label, detail: "Select the files again if either version changes.", refresh: "Refresh")
            read = {
                @MainActor func requireCurrent() throws {
                    try Task.checkCancellation()
                    guard first.isCurrent(), second.isCurrent() else { throw EditorComparisonLoadFailure.unavailable(changed) }
                }
                try requireCurrent()
                let a = try await first.read()
                try requireCurrent()
                let b = try await second.read()
                try requireCurrent()
                try await first.validate()
                try requireCurrent()
                try await second.validate()
                try requireCurrent()
                return .init(left: a, right: b)
            }
        case .local(let cloud, let entry, let local, let cloudFirst):
            (left, right) = cloudFirst ? (cloud.name, entry.name) : (entry.name, cloud.name)
            let title = cloud.provider == "Google Drive" ? "Compare Drive and Local Text" : "Compare Cloud and Local Text"
            labels = .init(title: title, source: "\(cloud.provider) and this Mac",
                left: cloudFirst ? cloud.label : entry.name, right: cloudFirst ? entry.name : cloud.label,
                detail: "Select the files again if either version changes.", refresh: "Refresh")
            let access = local.folderAccess, fileSystem = local.fileSystem, visit = local.locationVisitID
            let tab = local.activeID
            var checked: LocalTextComparisonSelection?
            read = { [weak local] in
                @MainActor func requireCurrent() throws {
                    try Task.checkCancellation()
                    guard let local, !local.isBrowserSuspended, local.activeID == tab, local.locationVisitID == visit,
                          local.residentComparisonFile == entry, cloud.isCurrent() else { throw EditorComparisonLoadFailure.unavailable(changed) }
                }
                try requireCurrent()
                let lifetime = try await access.retainComparisonAccess(for: [entry.url])
                defer { withExtendedLifetime(lifetime) {} }
                let selection = try await fileSystem.observeSelectedTextComparison(entry, expecting: checked, retaining: lifetime)
                try requireCurrent()
                let remote = try await cloud.read()
                try requireCurrent()
                let localText = try await fileSystem.readSelectedTextComparison(entry, expecting: selection, retaining: lifetime)
                try requireCurrent()
                try await cloud.validate()
                _ = try await fileSystem.observeSelectedTextComparison(entry, expecting: selection, retaining: lifetime)
                try requireCurrent()
                checked = selection
                return cloudFirst ? .init(left: remote, right: localText) : .init(left: localText, right: remote)
            }
        }
        let leftLanguage = EditorOpeningSupport.syntax(forFilename: left)
        let rightLanguage = EditorOpeningSupport.syntax(forFilename: right)
        workspace.presentTextComparison(relativeTo: parent, settings: settings, labels: labels) {
            do {
                return .init(documents: try await read(), leftLanguage: leftLanguage, rightLanguage: rightLanguage)
            } catch let failure as GoogleDriveFailure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as DropboxFailure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as OneDriveFailure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as WebDAVFailure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as SeafileFailure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as S3Failure {
                throw EditorComparisonLoadFailure.unavailable(failure == .changed ? changed : failure.userMessage)
            } catch let failure as TextComparisonReadFailure {
                throw EditorComparisonLoadFailure.unavailable(failure.userMessage)
            } catch let failure as LocalStorageError {
                throw EditorComparisonLoadFailure.unavailable(failure.userMessage)
            } catch is TextDocumentFailure {
                throw EditorComparisonLoadFailure.unavailable("Choose UTF-8 text files with consistent line endings.")
            }
        }
    }

    private var comparisonFilePair: (FileEntry, FileEntry)? {
        guard isViewLoaded, hasFileCommandFocus, !isBrowserSuspended, !isOfflineCurrentFolder,
              !isArchiveLocation, !isRemoteLocation, !showsComputerVolumes, !isLoading,
              view.window?.attachedSheet == nil, selectedItemCount == 2 else { return nil }
        let files = orderedSelectedURLs(upTo: 2).compactMap(comparisonRow(at:))
        guard files.count == 2 else { return nil }
        return (files[0], files[1])
    }

    @objc func compareTextFiles(_ sender: Any?) {
        if isArchiveLocation {
            guard canCompareTextFiles else { return }
            if currentArchive?.canCompareSelectedText == true { currentArchive?.compareSelectedText(relativeTo: view.window) }
            else { workspace?.performDividerAction(.compareText) }
            return
        }
        guard let parent = view.window, let workspace, !workspace.isClosing else { return }
        let left: FileEntry, right: FileEntry, peerAccess: FolderAccessController
        if let pair = comparisonFilePair {
            (left, right) = pair
            peerAccess = folderAccess
        } else {
            guard let (source, sourceRow, peers) = acrossPaneTextSelection else {
                if hasFileCommandFocus { workspace.performDividerAction(.compareText) }
                return
            }
            guard let picked = LocalPaneDestination.choose(peers.map(\.destination), from: self, in: view,
                    title: "Compare Text with Other Pane", for: .comparison),
                  let peer = peers.first(where: { $0.destination == picked }),
                  let browser = picked.currentBrowser(from: self, for: .comparison),
                  let current = browser.textComparisonTarget(for: source.url), current == peer.file,
                  source.isCurrent, comparisonRow(at: source.url) == sourceRow, isActiveCommandPane,
                  view.window === parent, parent.attachedSheet == nil else { return }
            (left, right) = (sourceRow, current)
            peerAccess = browser.folderAccess
        }
        presentLocalTextComparison(left, right, peerAccess: peerAccess)
    }

    private func presentLocalTextComparison(_ left: FileEntry, _ right: FileEntry, peerAccess: FolderAccessController) {
        guard let parent = view.window, let workspace, !workspace.isClosing else { return }
        let names = [left.name, right.name]
        let languages = names.map { EditorOpeningSupport.syntax(forFilename: $0) }
        let titles = names[0] == names[1] ? [left.url.path, right.url.path] : names
        let labels = EditorComparisonWindow.Labels(title: "Compare Text Files",
            source: "Local files", left: titles[0], right: titles[1],
            detail: "Refresh rereads the selected files. Select both files again after replacing either one.", refresh: "Refresh")
        var selection: LocalTextComparisonPairSelection?
        workspace.presentTextComparison(relativeTo: parent, settings: settings, labels: labels) {
            [fileSystem, access = folderAccess] in
            let lifetime = try await access.retainComparisonAccess(for: [left.url], alongside: (peerAccess, right.url))
            do {
                let read = try await fileSystem.readListedTextComparison(left: left, right: right, refreshing: selection, retaining: lifetime)
                try Task.checkCancellation()
                selection = read.selection
                return .init(documents: read.documents, leftLanguage: languages[0], rightLanguage: languages[1])
            } catch TextComparisonReadFailure.changed {
                throw EditorComparisonLoadFailure.unavailable("A selected file changed. Select both files again if Refresh still fails.")
            } catch let failure as TextComparisonReadFailure {
                throw EditorComparisonLoadFailure.unavailable(failure.userMessage)
            } catch let failure as LocalStorageError {
                throw EditorComparisonLoadFailure.unavailable(failure.userMessage)
            }
        }
    }
}

@MainActor extension FolderAccessController {
    func retainComparisonAccess(for urls: [URL], alongside peer: (access: FolderAccessController, url: URL)? = nil) async throws -> FileAccessLifetimes {
        let requested = urls + (peer.map { [$0.url] } ?? [])
        let localURLs = peer?.access === self ? requested : urls
        let preparation = prepareAccess(to: localURLs)
        let other = peer.flatMap { $0.access === self ? nil : $0 }
        let otherPreparation = other.map { $0.access.prepareAccess(to: [$0.url]) }
        var leases = await retainAccess(for: localURLs).leases
        if let other, let otherPreparation {
            leases += await other.access.retainAccess(for: [other.url]).leases
            guard other.access.isCurrent(otherPreparation) else {
                throw EditorComparisonLoadFailure.unavailable("Folder access changed. Restore access in Traverse, then refresh.")
            }
        }
        try Task.checkCancellation()
        guard isCurrent(preparation) else {
            throw EditorComparisonLoadFailure.unavailable("Folder access changed. Restore access in Traverse, then refresh.")
        }
        let lifetime = FileAccessLifetimes(leases: leases)
        if TraverseAccessPolicy.requiresFolderSelection, !requested.allSatisfy(lifetime.covers) {
            throw EditorComparisonLoadFailure.unavailable("Choose access to the source folders in Traverse, then refresh.")
        }
        return lifetime
    }
}

@MainActor extension BrowserWorkspaceController {
    func presentTextComparison(relativeTo parent: NSWindow, settings: BrowserSettings, labels: EditorComparisonWindow.Labels,
                               files: EditorComparisonWindow.FileList? = nil, capture: @escaping EditorComparisonWindow.TextRead) {
        guard !isClosing else { return }
        if let previous = textComparisonWindow, previous.preparing {
            if parent.isVisible { previous.present() }
            return
        }
        textComparisonWindow?.window?.close()
        let pointSize = CGFloat(settings.editorPreferences.basePointSize) * settings.interfaceSize.scale
        let comparison = EditorComparisonWindow(relativeTo: parent, settings: settings, pointSize: pointSize,
                                                labels: labels, files: files, capture: capture)
        textComparisonWindow = comparison
        comparison.didClose = { [weak self, weak comparison] in
            if self?.textComparisonWindow === comparison { self?.textComparisonWindow = nil }
        }
        if parent.isVisible { comparison.present() }
        else { comparison.refresh() }
    }
}
