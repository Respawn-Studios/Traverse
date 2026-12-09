import AppKit
import ExplorerCore
import LocalStorage

/// The active native file surface owns selection and geometry. Commands and
/// operation admission consume this seam rather than a hidden table mirror.
@MainActor
extension BrowserViewController {
    private static let iconThumbnailReader = LocalFileSystem(maximumConcurrentReads: 2, activityGate: ApplicationFileActivity.gate)
    var usesFileIcons: Bool { presentedFileViewMode == .icons }
    var usesMillerColumns: Bool { presentedFileViewMode == .columns }
    var remoteTable: RemoteFileTableView? {
        if isGoogleDriveLocation { return currentGoogleDriveTab?.table }
        if isWebDAVLocation { return currentWebDAVTab?.table }
        if isDropboxLocation { return currentDropboxTab?.table }
        if isOneDriveLocation { return currentOneDriveTab?.table }
        if isSeafileLocation { return currentSeafileTab?.table }
        if isS3BucketLocation { return currentS3BucketTab?.table }
        if isKDriveAPILocation { return currentKDriveAPITab?.table }
        if isPCloudAPILocation { return currentPCloudAPITab?.table }
        if isKoofrAPILocation { return currentKoofrAPITab?.table }
        return isSMBLocation ? smbTabs[activeID]?.rows.table : isSFTPLocation ? sftpTabs[activeID]?.rows.table : nil
    }
    var remoteScroll: NSScrollView? {
        if isGoogleDriveLocation { return currentGoogleDriveTab?.scroll }
        if isWebDAVLocation { return currentWebDAVTab?.scroll }
        if isDropboxLocation { return currentDropboxTab?.scroll }
        if isOneDriveLocation { return currentOneDriveTab?.scroll }
        if isSeafileLocation { return currentSeafileTab?.scroll }
        if isS3BucketLocation { return currentS3BucketTab?.scroll }
        if isKDriveAPILocation { return currentKDriveAPITab?.scroll }
        if isPCloudAPILocation { return currentPCloudAPITab?.scroll }
        if isKoofrAPILocation { return currentKoofrAPITab?.scroll }
        return isSMBLocation ? smbTabs[activeID]?.rows.scroll : isSFTPLocation ? sftpTabs[activeID]?.rows.scroll : nil
    }
    var activeFileView: NSView {
        if isArchiveLocation { return (currentArchive?.table as NSView?) ?? archiveHost }
        if isRemoteLocation {
            if let remoteTable { return remoteTable }
            if isWebDAVLocation { return webDAVHost }
            if isDropboxLocation { return dropboxHost }
            if isOneDriveLocation { return oneDriveHost }
            if isSeafileLocation { return seafileHost }
            if isS3BucketLocation { return s3BucketHost }
            if isKDriveAPILocation { return kDriveAPIHost }
            if isPCloudAPILocation { return pCloudAPIHost }
            if isKoofrAPILocation { return koofrAPIHost }
            return isGoogleDriveLocation ? googleDriveHost : isSFTPLocation ? sftpHost : smbHost
        }
        if usesMillerColumns { return columnBrowser.activeTableView }
        return usesFileIcons ? iconBrowser.collectionView : table
    }
    var activeFileScrollView: NSScrollView { if isArchiveLocation { return currentArchive?.scroll ?? folderScroll }; if isRemoteLocation { return remoteScroll ?? folderScroll }; if usesMillerColumns { return columnBrowser.scrollView }; return usesFileIcons ? iconBrowser.scrollView : folderScroll }
    var visibleFileEntries: [FileEntry] {
        guard !isRemoteLocation, !isArchiveLocation else { return [] }
        guard !showsComputerVolumes else { return [] }
        if usesFileIcons { return iconBrowser.visibleEntries }
        if usesMillerColumns { return columnBrowser.visibleEntries }
        let range = table.rows(in: table.visibleRect)
        guard range.location != NSNotFound, range.length > 0 else { return [] }
        let lower = min(displayedEntries.count, max(0, range.location))
        let upper = min(displayedEntries.count, lower + range.length)
        return Array(displayedEntries[lower..<upper])
    }
    var activeFileScrollOffset: Double {
        let clip = activeFileScrollView.contentView
        return max(0, clip.bounds.origin.y + clip.contentInsets.top)
    }

    func configureMillerColumnsPresentation() {
        columnBrowser.gitBadgeForEntry = { [weak self] entry in self?.gitControls.badge(for: entry) }
        columnBrowser.childDirectoryLoader = { [weak self] folderURL in
            guard let self, !self.isBrowserSuspended else { return nil }
            let sort = self.tabs[self.activeIndex].sort
            let includeHidden = self.settings.showsHiddenFiles
            let fs = self.fileSystem
            let ordering = self.ordering
            let access = await self.accessLifetime(for: [folderURL])
            var collected: [FileEntry] = []
            do {
                for try await event in fs.entries(in: folderURL, showHidden: includeHidden, retaining: access) {
                    if Task.isCancelled { return nil }
                    if case .batch(let batch) = event {
                        collected.append(contentsOf: batch)
                        if collected.count >= 2_000 { break }
                    }
                }
                return try await ordering.order(collected, sort: sort, filter: "", availability: .all).entries
            } catch {
                return nil
            }
        }
        columnBrowser.onSelectionChange = { [weak self] in
            guard let self, self.usesMillerColumns, !self.showsComputerVolumes else { return }
            self.fileSelectionDidChange()
        }
        columnBrowser.onOpen = { [weak self] in self?.openSelection(nil) }
        columnBrowser.onNavigateToDirectory = { [weak self] url in self?.navigate(to: .directory(url)) }
        columnBrowser.onQuickLook = { [weak self] in self?.showQuickLook(nil) }
        columnBrowser.onProperties = { [weak self] in self?.showProperties(nil) }
        columnBrowser.onCopy = { [weak self] in self?.copyFileURLs(nil) }
        columnBrowser.onCut = { [weak self] in self?.cutFileURLs(nil) }
        columnBrowser.onPaste = { [weak self] in self?.pasteFileURLs(nil) }
        columnBrowser.onUndo = { [weak self] in self?.undoFileOperation(nil) }
        columnBrowser.commandValidation = { [weak self] action in
            guard let self, let action else { return false }
            let dummy = NSMenuItem(title: "", action: action, keyEquivalent: "")
            return self.validateMenuItem(dummy)
        }
        columnBrowser.onTrash = { [weak self] in self?.trashSelection(nil) }
        columnBrowser.onRename = { [weak self] in self?.renameSelection(nil) }
        columnBrowser.onContextMenu = { [weak self] in
            guard let self else { return nil }
            return BrowserMenus.fileContextMenu(target: self)
        }
    }

    func configureFileIconPresentation() {
        iconBrowser.openingAppearanceForEntry = { [weak self] entry in self?.fileOpeningAppearance(entry) ?? .ordinary }
        iconBrowser.gitBadgeForEntry = { [weak self] entry in self?.gitControls.badge(for: entry) }
        iconBrowser.thumbnails.load = { [weak self] entry, folder in
            guard let self, !self.isBrowserSuspended, !Task.isCancelled else { return nil }
            let visit = self.sessionID
            let initialCloudRoots = self.chosenCloudRoots
            guard !KnownCloudLocation.contains(folder, including: initialCloudRoots) else { return nil }
            let access = await self.accessLifetime(for: [entry.url])
            let cloudRoots = initialCloudRoots + self.chosenCloudRoots
            guard !self.isBrowserSuspended, !Task.isCancelled, self.sessionID == visit,
                  !KnownCloudLocation.contains(folder, including: cloudRoots),
                  !TraverseAccessPolicy.requiresFolderSelection || access.covers(entry.url) else { return nil }
            let image = try await Self.iconThumbnailReader.thumbnail(for: entry, in: folder, excludingCloudRoots: cloudRoots,
                retaining: access)
            guard !self.isBrowserSuspended, self.sessionID == visit,
                  !KnownCloudLocation.contains(folder, including: self.chosenCloudRoots) else { return nil }
            return image
        }
        iconBrowser.onAccessibleActivation = { [weak self] in self?.prepareAccessibleBrowsingInteraction() ?? false }
        let collection = iconBrowser.collectionView
        collection.onOpen = { [weak self] in self?.openSelection(nil) }
        collection.onBack = { [weak self] in self?.goBack(nil) }
        collection.onCopy = { [weak self] in self?.copyFileURLs(nil) }
        collection.onCut = { [weak self] in self?.cutFileURLs(nil) }
        collection.onPaste = { [weak self] in self?.pasteFileURLs(nil) }
        collection.nameClickRenameEnabled = { [weak self] in self?.settings.renamesSelectedNameOnClick == true }
        collection.onRename = { [weak self] in self?.renameSelection(nil) }
        collection.onTrash = { [weak self] in self?.trashSelection(nil) }
        collection.onPermanentDelete = { [weak self] in self?.deleteSelectionPermanently(nil) }
        collection.onQuickLook = { [weak self] in self?.showQuickLook(nil) }
        collection.onUndo = { [weak self] in self?.undoFileOperation(nil) }
        collection.quickLookController = quickLook
        collection.commandValidation = { [weak self] in self?.fileResponderCommandEnabled($0) ?? false }
        collection.behavior = settings.behavior
        collection.onContextMenu = { [weak self] _ in
            guard let self else { return nil }
            return BrowserMenus.fileContextMenu(target: self)
        }
        iconBrowser.onSelectionChange = { [weak self] in
            guard let self, self.usesFileIcons, !self.showsComputerVolumes else { return }
            self.fileSelectionDidChange()
        }
    }

    func fileSelectionDidChange() {
        folderSummary.cancel()
        guard !updatingSelection else { return }
        canvasTransition?.finish(); canvasTransition = nil
        inlineRename.selectionDidChange()
        selectionGroupDraft.selectionDidChange()
        restoringScroll = false
        metadataSearch.openContextWillChange()
        if metadataSearch.isShowingResults { metadataSearch.resultViewState.selection = selectedURLs }
        else { tabs[activeIndex].state.selection = selectedURLs }
        refreshStatus()
        recordBrowserSession()
        workspace?.selectionDidChange(in: self)
    }

    /// Refresh the checked row without leaving its folder or search, or
    /// revoking the inspector's selection. The normal ordering path reorders.
    func acceptAvailablePreviewEntry(_ entry: FileEntry, replacing expected: FileEntry) -> Bool {
        guard !isLoading, !isBrowserSuspended, !inlineRename.isEditing,
              entry.url == expected.url, entry.kind == .file, !entry.isDataless,
              let index = rawEntries.firstIndex(of: expected),
              let row = rowsByURL[entry.url], displayedEntries.indices.contains(row), displayedEntries[row] == expected else { return false }
        if metadataSearch.isShowingResults {
            guard metadataSearch.acceptAvailableCloudResult(entry, replacing: expected) else { return false }
        } else {
            guard location.directoryURL?.path == entry.url.deletingLastPathComponent().path else { return false }
        }
        if entry != expected {
            rawEntries[index] = entry
            displayedEntries[row] = entry
            requestOrdering()
        }
        return true
    }

    func updateFilePresentationVisibility() {
        defer { updateIconThumbnailScope() }
        archiveHost.isHidden = !isArchiveLocation
        googleDriveHost.isHidden = !isGoogleDriveLocation
        webDAVHost.isHidden = !isWebDAVLocation
        dropboxHost.isHidden = !isDropboxLocation
        kDriveAPIHost.isHidden = !isKDriveAPILocation
        pCloudAPIHost.isHidden = !isPCloudAPILocation
        koofrAPIHost.isHidden = !isKoofrAPILocation
        oneDriveHost.isHidden = !isOneDriveLocation
        seafileHost.isHidden = !isSeafileLocation
        s3BucketHost.isHidden = !isS3BucketLocation
        smbHost.isHidden = !isSMBLocation; sftpHost.isHidden = !isSFTPLocation
        if isRemoteLocation || isArchiveLocation { folderScroll.isHidden = true; tableHeaderLeadingFill.isHidden = true; table.marquee?.setVisible(false); iconBrowser.isHidden = true; columnBrowser.isHidden = true; volumeBrowser.isHidden = true; canvasTransition?.stageIncomingForeground(); return }
        let folder = !showsComputerVolumes
        folderScroll.isHidden = !folder || usesFileIcons || usesMillerColumns
        tableHeaderLeadingFill.isHidden = folderScroll.isHidden || table.headerView == nil
        table.marquee?.setVisible(!folderScroll.isHidden)
        iconBrowser.isHidden = !folder || !usesFileIcons
        columnBrowser.isHidden = !folder || !usesMillerColumns
        volumeBrowser.isHidden = folder
        canvasTransition?.stageIncomingForeground()
    }

    func renderFilePresentation(selection: Set<URL>, scrollOffset: Double? = nil) {
        guard !isArchiveLocation else { return }
        folderSummary.cancel()
        for column in table.tableColumns where ["searchParent", "searchReason"].contains(column.identifier.rawValue) {
            column.isHidden = !metadataSearch.isShowingResults
        }
        inlineRename.prepareForRender()
        defer { inlineRename.finishRender() }
        selectionGroupDraft.contextChanged()
        let previous = updatingSelection
        updatingSelection = true
        defer { updatingSelection = previous }
        if usesFileIcons {
            updateIconThumbnailScope()
            iconBrowser.showsFullPathsInTooltips = metadataSearch.isShowingResults
            iconBrowser.update(OrderedRows(entries: displayedEntries, rowsByURL: rowsByURL), selected: selection, cut: cutURLs,
                               showsExtensions: settings.showsFileExtensions)
        } else if usesMillerColumns {
            columnBrowser.update(rootDirectory: location.directoryURL, entries: displayedEntries, selected: selection, cut: cutURLs,
                                 showsExtensions: settings.showsFileExtensions, showsHidden: settings.showsHiddenFiles)
        } else {
            table.reloadData()
            table.selectRowIndexes(IndexSet(selection.compactMap { rowsByURL[$0] }), byExtendingSelection: false)
        }
        activeFileScrollView.layoutSubtreeIfNeeded()
        if let scrollOffset { restoreFileScrollOffset(scrollOffset) }
        gitControls.updateBadges()
    }

    func refreshFilePresentation(selection: Set<URL>, scrollOffset: Double? = nil) {
        guard !isArchiveLocation else { return }
        guard usesFileIcons else {
            if usesMillerColumns {
                columnBrowser.refreshBadgesAndAppearance(cut: cutURLs, showsExtensions: settings.showsFileExtensions)
                return
            }
            renderFilePresentation(selection: selection, scrollOffset: scrollOffset)
            return
        }
        let previous = updatingSelection
        updatingSelection = true
        defer { updatingSelection = previous }
        updateIconThumbnailScope()
        iconBrowser.showsFullPathsInTooltips = metadataSearch.isShowingResults
        iconBrowser.updateAppearance(selected: selection, cut: cutURLs,
                                     showsExtensions: settings.showsFileExtensions)
        if let scrollOffset { restoreFileScrollOffset(scrollOffset) }
    }

    private func updateIconThumbnailScope() {
        guard settings.showsFileThumbnails, !isBrowserSuspended, !isReadOnlyFileSession,
              !iconBrowser.isHidden, !metadataSearch.isShowingResults, case .directory(let folder) = location,
              !KnownCloudLocation.contains(folder, including: chosenCloudRoots) else {
            iconBrowser.updateThumbnailScope(nil)
            return
        }
        if isLoading && isBackgroundRefreshing { iconBrowser.thumbnails.pause(); return }
        let scope: FileIconThumbnails.Scope? = isLoading ? nil : .init(folder: folder, visit: sessionID)
        iconBrowser.updateThumbnailScope(scope, retainingImages: isBackgroundRefreshing)
    }

    func setFileSelection(_ urls: Set<URL>) {
        guard !isArchiveLocation, !isRemoteLocation else { return }
        if usesFileIcons { iconBrowser.setSelection(urls) }
        else if usesMillerColumns { columnBrowser.setSelection(urls) }
        else { table.selectRowIndexes(IndexSet(urls.compactMap { rowsByURL[$0] }), byExtendingSelection: false) }
    }

    func selectAllFiles() {
        if isArchiveLocation { currentArchive?.selectAll(); return }
        if usesMillerColumns {
            columnBrowser.selectAll()
            fileSelectionDidChange()
            return
        }
        setFileSelection(Set(displayedEntries.map(\.url)))
        if usesFileIcons { fileSelectionDidChange() }
    }

    func restoreFileScrollOffset(_ offset: Double) {
        let scroll = activeFileScrollView
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin = NSPoint(x: 0, y: max(0, offset) - clip.contentInsets.top)
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    func matchingListedURLs(for targets: [URL]) -> [URL] {
        guard !targets.isEmpty else { return [] }
        var matched: [URL] = []
        var seen: Set<URL> = []
        var normalizedPathLookup: [String: URL]?
        var canonicalPathLookup: [String: URL]?

        func trimTrailingSlash(_ path: String) -> String {
            path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }

        for target in targets {
            let found: URL?
            if let index = rowsByURL[target], displayedEntries.indices.contains(index) {
                found = displayedEntries[index].url
            } else {
                if normalizedPathLookup == nil {
                    var map: [String: URL] = [:]
                    map.reserveCapacity(displayedEntries.count)
                    for entry in displayedEntries {
                        let key = trimTrailingSlash(entry.url.standardizedFileURL.path)
                        if map[key] == nil { map[key] = entry.url }
                    }
                    normalizedPathLookup = map
                }
                let targetNormalized = trimTrailingSlash(target.standardizedFileURL.path)
                if let hit = normalizedPathLookup?[targetNormalized] {
                    found = hit
                } else {
                    if canonicalPathLookup == nil {
                        var map: [String: URL] = [:]
                        map.reserveCapacity(displayedEntries.count)
                        for entry in displayedEntries {
                            let resolved = trimTrailingSlash(entry.url.resolvingSymlinksInPath().standardizedFileURL.path)
                                .decomposedStringWithCanonicalMapping
                            if map[resolved] == nil { map[resolved] = entry.url }
                        }
                        canonicalPathLookup = map
                    }
                    let targetCanonical = trimTrailingSlash(target.resolvingSymlinksInPath().standardizedFileURL.path)
                        .decomposedStringWithCanonicalMapping
                    found = canonicalPathLookup?[targetCanonical]
                }
            }
            if let found, seen.insert(found).inserted {
                matched.append(found)
            }
        }
        return matched
    }

    func revealFile(_ url: URL) {
        if usesFileIcons { iconBrowser.reveal(url) }
        else if usesMillerColumns { columnBrowser.reveal(url) }
        else if let row = rowsByURL[url] {
            let rowRect = table.rect(ofRow: row)
            if !table.visibleRect.contains(rowRect) {
                let clip = activeFileScrollView.contentView
                let visibleHeight = clip.bounds.height
                let targetY = max(0, rowRect.midY - visibleHeight * 0.5)
                let proposed = NSPoint(x: clip.bounds.origin.x, y: targetY)
                clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: proposed, size: clip.bounds.size)).origin)
                activeFileScrollView.reflectScrolledClipView(clip)
            }
            table.scrollRowToVisible(row)
        }
    }

    func fileViewsForRenameMotion() -> [(URL, NSView)] {
        activeFileView.layoutSubtreeIfNeeded()
        if usesFileIcons {
            return iconBrowser.visibleItems.prefix(128).compactMap { item in item.entry.map { ($0.url, item.view) } }
        }
        let rows = table.rows(in: table.visibleRect)
        guard rows.location != NSNotFound, displayedEntries.indices.contains(rows.location) else { return [] }
        let end = min(displayedEntries.count, rows.location + min(rows.length, 128))
        return (rows.location..<end).compactMap { row in
            table.rowView(atRow: row, makeIfNecessary: true).map { (displayedEntries[row].url, $0) }
        }
    }

    /// Native picker geometry stays bound to the currently presented surface.
    /// This shallow layout step neither opens nor reads the selected object.
    func activeFileSelectionAnchor(for urls: [URL]) -> (view: NSView, rect: NSRect)? {
        guard !isArchiveLocation, !isRemoteLocation, !showsComputerVolumes, !urls.isEmpty else { return nil }
        if usesFileIcons {
            guard let rect = iconBrowser.selectionAnchor(for: urls) else { return nil }
            return (iconBrowser.collectionView, rect)
        }
        guard let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == BrowserColumn.name.rawValue }) else { return nil }
        let rows = urls.compactMap { rowsByURL[$0] }
        guard rows.count == urls.count else { return nil }
        if !rows.contains(where: { table.rect(ofRow: $0).intersects(table.visibleRect) }), let first = rows.first {
            table.scrollRowToVisible(first)
        }
        table.layoutSubtreeIfNeeded()
        guard let row = rows.first(where: { table.rect(ofRow: $0).intersects(table.visibleRect) }) else { return nil }
        let cellFrame = table.frameOfCell(atColumn: column, row: row)
        var rect = cellFrame
        if let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView,
           let field = cell.textField {
            let labelFrame = table.convert(field.bounds, from: field)
            let textWidth = ceil(field.attributedStringValue.size().width) + 4
            rect = NSRect(x: cellFrame.minX, y: cellFrame.minY,
                width: min(cellFrame.width, labelFrame.minX - cellFrame.minX + textWidth), height: cellFrame.height)
        }
        if !rect.intersects(table.visibleRect) { table.scrollToVisible(rect) }
        rect = rect.intersection(table.visibleRect)
        return rect.isEmpty ? nil : (table, rect)
    }
}
