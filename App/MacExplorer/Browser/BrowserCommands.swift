import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
@_spi(ApplicationOwnership) import CloudStorage
import GitStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import SwiftUI

extension BrowserViewController {
    @objc func newTab(_ sender: Any?) {
        guard canOpenBrowserTab else { return }
        if settings.newTabDestination == .currentFolder, openCurrentCloudFolderInNewTab() { return }
        if settings.newTabDestination == .currentFolder, let saved = savedSyncedCloudVisits[activeID],
           saved.observation.url == location.directoryURL {
            let tab = BrowserTab(location: location), source = activeID
            reopenSyncedCloudVisit(saved, in: tab.id, whileCurrent: { browser in
                browser.canOpenBrowserTab && browser.savedSyncedCloudVisits[source]?.observation == saved.observation
            }) { browser, visit in
                guard let visit else { return }
                browser.insertRestoredTab(tab, at: browser.tabs.count, cloudVisit: visit)
            }
            return
        }
        _ = openNewTab(at: settings.newTabDestination.location(current: location, home: BrowsingHome.url))
    }

    @discardableResult
    func openNewTab(at destination: BrowserLocation, chosenCloudFolder: CloudFolderObservation? = nil,
                    iCloudTextFolder: BrowserICloudTextFolder? = nil, cloudDriveName: String? = nil) -> Bool {
        guard canOpenBrowserTab, chosenCloudFolder.map({ $0.url == destination.directoryURL }) != false,
              iCloudTextFolder.map({ $0.folder.url == chosenCloudFolder?.url }) != false else { return false }
        saveViewState()
        var tab = BrowserTab(location: destination)
        if chosenCloudFolder != nil { tab.nameCurrentChosenCloudFolder(cloudDriveName) }
        tabs.append(tab)
        activeID = tab.id
        if let chosenCloudFolder {
            clearCloudFolderVisit()
            installCloudFolderVisit(.init(tab: tab.id, url: chosenCloudFolder.url,
                observation: chosenCloudFolder, iCloudTextFolder: iCloudTextFolder))
        }
        loadLocation(animatingTab: true)
        if isActiveCommandPane { focusBrowserContent() }
        return true
    }

    @objc func closeTab(_ sender: Any?) {
        guard let keyWindow = NSApplication.shared.keyWindow else { return }
        if keyWindow !== view.window {
            keyWindow.performClose(sender)
            return
        }
        closeTab(id: activeID)
    }

    func closeTab(id: UUID) {
        ApplicationDiagnostics.shared.event(.closeTab, .requested)
        guard !isBrowserSuspended, !hasExclusiveBrowserOperation, cutPreparationTask == nil, view.window?.attachedSheet == nil else { return }
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs.count == 1 {
            if let workspace, workspace.browsers.count > 1 { _ = workspace.closeLastTab(in: self) }
            else { view.window?.performClose(nil) }
            return
        }
        let adjacent = tabs[index < tabs.count - 1 ? index + 1 : index - 1].id
        if activeID == id, restoreSyncedCloudTab(adjacent, completion: { [weak self] visit in
            guard let self, self.activeID == id, !self.isBrowserSuspended, !self.hasExclusiveBrowserOperation,
                  self.cutPreparationTask == nil, self.view.window?.attachedSheet == nil else { return }
            self.removeTab(id, adjacent: adjacent, checkedVisit: visit)
        }) { return }
        removeTab(id, adjacent: adjacent)
    }

    private func removeTab(_ id: UUID, adjacent: UUID, checkedVisit: BrowserCloudFolderVisit? = nil) {
        guard let index = tabs.firstIndex(where: { $0.id == id }), tabs.count > 1 else { return }
        let savedCloudVisit = savedSyncedCloudVisits.removeValue(forKey: id)
        saveViewState()
        smbTabs.removeValue(forKey: id)?.close()
        sftpTabs.removeValue(forKey: id)?.close()
        let removedDrive = googleDriveTabs.removeValue(forKey: id)
        removedDrive?.retire()
        if let nextcloud = webDAVTabs.removeValue(forKey: id) { ApplicationWebDAV.shared.disconnect(nextcloud) }
        if let dropbox = dropboxTabs.removeValue(forKey: id) { ApplicationDropbox.shared.disconnect(dropbox) }
        if let kDrive = kDriveAPITabs.removeValue(forKey: id) { ApplicationKDriveAPI.shared.disconnect(kDrive) }
        if let pCloud = pCloudAPITabs.removeValue(forKey: id) { ApplicationPCloudAPI.shared.disconnect(pCloud) }
        if let koofr = koofrAPITabs.removeValue(forKey: id) { ApplicationKoofrAPI.shared.disconnect(koofr) }
        if let oneDrive = oneDriveTabs.removeValue(forKey: id) { ApplicationOneDrive.shared.disconnect(oneDrive) }
        if let seafile = seafileTabs.removeValue(forKey: id) { ApplicationSeafile.shared.disconnect(seafile) }
        if let bucket = s3BucketTabs.removeValue(forKey: id) { ApplicationS3Bucket.shared.disconnect(bucket) }
        retireArchiveTab(id)
        sftpClosedUploadNotices.removeValue(forKey: id)
        smbClosedUploadNotices.removeValue(forKey: id)
        rememberClosedTab(tabs[index], syncedVisit: savedCloudVisit)
        tabs.remove(at: index)
        if activeID == id {
            clearCloudFolderVisit()
            if let checkedVisit, checkedVisit.tab == adjacent, tabs.contains(where: { $0.id == adjacent }) {
                activeID = adjacent
                installCloudFolderVisit(checkedVisit)
            } else {
                activeID = tabAfterRemovingActiveTab(preferred: adjacent, at: index)
            }
            loadLocation(animatingTab: true)
            if isActiveCommandPane { focusBrowserContent() }
        } else {
            tabStrip.update(tabs: tabs, activeID: activeID)
            recordBrowserSession()
        }
        if removedDrive != nil { refreshGoogleDriveLocations() }
    }

    func selectTab(_ id: UUID) {
        guard !isBrowserSuspended, tabs.contains(where: { $0.id == id }) else { return }
        if id == activeID { cancelCloudFolderNavigation(); return }
        ApplicationDiagnostics.shared.event(.switchTab, .requested)
        if !restoreSyncedCloudTab(id) { activateTab(id) }
    }

    func activateTab(_ id: UUID, chosenCloudVisit: BrowserCloudFolderVisit? = nil) {
        guard !isBrowserSuspended, id != activeID,
              let tab = tabs.first(where: { $0.id == id }),
              chosenCloudVisit.map({ $0.tab == id && $0.url == tab.location.directoryURL }) != false else { return }
        saveViewState()
        clearCloudFolderVisit()
        activeID = id
        if let chosenCloudVisit { installCloudFolderVisit(chosenCloudVisit) }
        loadLocation(animatingTab: true)
        if isActiveCommandPane { focusBrowserContent() }
    }

    @objc func goBack(_ sender: Any?) {
        goInHistory(backward: true)
    }

    @objc func goForward(_ sender: Any?) {
        goInHistory(backward: false)
    }

    private func goInHistory(backward: Bool) {
        guard !isBrowserSuspended else { return }
        let tab = tabs[activeIndex], origin = tab.historyEntryID
        guard backward ? tab.canGoBack : tab.canGoForward else { return }
        func step(_ value: inout BrowserTab) {
            if backward { value.goBack() }
            else { value.goForward() }
        }
        var target = tab
        step(&target)
        let apply: @MainActor (BrowserCloudFolderVisit?) -> Void = { [weak self] cloudVisit in
            guard let self, !self.isBrowserSuspended, self.activeID == tab.id,
                  self.tabs[self.activeIndex].historyEntryID == origin else { return }
            self.saveViewState()
            step(&self.tabs[self.activeIndex])
            if let cloudVisit { self.installCloudFolderVisit(cloudVisit) }
            else {
                self.savedSyncedCloudVisits.removeValue(forKey: self.activeID)
                self.clearCloudFolderVisit()
                self.tabs[self.activeIndex].showSavedDrivePlaceholder()
            }
            self.recordsNextExplicitVisit = self.location.directoryURL != nil
            self.loadLocation(directoryDirection: backward ? -1 : 1)
        }
        if !restoreCloudHistory(target, apply: { apply($0) }) { apply(nil) }
    }

    @objc func goUp(_ sender: Any?) {
        if case .archive(let value) = location, value.folderPath.isEmpty, !isBrowserSuspended {
            saveViewState()
            let parent = BrowserLocation.directory(value.source.deletingLastPathComponent())
            var prior = tabs[activeIndex]
            while prior.canGoBack {
                prior.goBack()
                if prior.location == parent {
                    tabs[activeIndex] = prior; loadLocation(directoryDirection: -1); return
                }
            }
        }
        if case .sftp(let value) = location {
            if let parent = sftpTabs[activeID]?.parent(of: value) { navigate(to: .sftp(parent)) }; return
        }
        if case .smb(let value) = location {
            if let parent = smbTabs[activeID]?.parent(of: value) { navigate(to: .smb(parent)) }
            return
        }
        if isGoogleDriveLocation {
            if let parent = currentGoogleDriveTab?.page?.browserPath.dropLast().last { navigate(to: .googleDrive(parent)) }
            return
        }
        if isWebDAVLocation {
            if let parent = currentWebDAVTab?.page?.path.dropLast().last { navigate(to: .webDAV(parent)) }
            return
        }
        if isDropboxLocation {
            if let parent = currentDropboxTab?.page?.path.dropLast().last { navigate(to: .dropbox(parent)) }
            return
        }
        if isOneDriveLocation {
            if let parent = currentOneDriveTab?.page?.path.dropLast().last { navigate(to: .oneDrive(parent)) }
            return
        }
        if isSeafileLocation {
            if let parent = currentSeafileTab?.page?.path.dropLast().last { navigate(to: .seafile(parent)) }
            return
        }
        if isS3BucketLocation {
            if let parent = currentS3BucketTab?.page?.path.dropLast().last { navigate(to: .s3Bucket(parent)) }
            return
        }
        if case .kDriveAPI(let location) = location {
            if let parent = location.parent { navigate(to: .kDriveAPI(parent)) }
            return
        }
        if case .pCloudAPI(let location) = location {
            if let parent = location.parent { navigate(to: .pCloudAPI(parent)) }
            return
        }
        if case .koofrAPI(let location) = location {
            if let parent = location.parent { navigate(to: .koofrAPI(parent)) }
            return
        }
        guard !isBrowserSuspended, !isAtSyncedDriveRoot, let parent = location.parent else { return }
        if case .directory(let url) = parent, openChosenCloudNeighbor(url) { return }
        saveViewState()
        tabs[activeIndex].goUp()
        recordsNextExplicitVisit = location.directoryURL != nil
        loadLocation(directoryDirection: -1)
    }

    @objc func goComputer(_ sender: Any?) { navigate(to: .computer) }
    @objc func goHome(_ sender: Any?) {
        guard let home = BrowsingHome.url else {
            status.stringValue = "Home could not be located. Choose your Home folder or enter an absolute path."; return
        }
        navigate(to: .directory(home))
    }

    @objc func refresh(_ sender: Any?) {
        if isArchiveLocation { currentArchive?.refresh(); return }
        if isWebDAVLocation { currentWebDAVTab?.refresh(); return }
        if isDropboxLocation { currentDropboxTab?.refresh(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.refresh(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.refresh(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.refresh(); return }
        if isOneDriveLocation { currentOneDriveTab?.refresh(); return }
        if isSeafileLocation { currentSeafileTab?.refresh(); return }
        if isS3BucketLocation { currentS3BucketTab?.refresh(); return }
        if case .smb(let value) = location { loadSMBLocation(value, refresh: true); return }
        if case .sftp(let value) = location { loadSFTPLocation(value, refresh: true); return }
        saveViewState()
        let keepsFolderRows = location.directoryURL != nil && !metadataSearch.isShowingResults && !displayedEntries.isEmpty
        loadLocation(preservingVisibleRows: keepsFolderRows, recheckingPreview: true)
        gitControls.update(refreshingCheckout: true)
    }

    @objc func chooseFolder(_ sender: Any?) {
        presentFolderChooser(remember: true)
    }

    @objc func openSelection(_ sender: Any?) {
        guard !isBrowserSuspended, !isOfflineCurrentFolder, !isMetadataAccessQualification else { return }
        if isArchiveLocation { currentArchive?.openSelection(); return }
        if isSMBLocation { smbTabs[activeID]?.rows.openSelectedFolder(); return }
        if isSFTPLocation { sftpTabs[activeID]?.rows.openSelectedItem(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.activateSelection(); return }
        if isWebDAVLocation { currentWebDAVTab?.activateSelection(); return }
        if isDropboxLocation { currentDropboxTab?.activateSelection(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.activateSelection(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.activateSelection(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.activateSelection(); return }
        if isOneDriveLocation { currentOneDriveTab?.activateSelection(); return }
        if isSeafileLocation { currentSeafileTab?.activateSelection(); return }
        if isS3BucketLocation { currentS3BucketTab?.activateSelection(); return }
        if showsComputerVolumes { volumeBrowser.openSelection(); return }
        guard !isLoading, !isBackgroundRefreshing, selectedItemCount == 1, let url = orderedSelectedURLs.first,
              let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return }
        let entry = displayedEntries[row]
        if metadataSearch.showsChosenCloudResults { metadataSearch.openSelection(entry); return }
        // Open can reveal the existing online-only controls using the listed
        // selection. The checked Preview owner still admits any provider call.
        if entry.isDataless, localOpenTarget(for: entry) == .traverse, case .onlinePreview? = cloudAvailabilityPresentation {
            showDownloadOptions(sender)
            return
        }
        if metadataSearch.isShowingResults { metadataSearch.openSelection(entry); return }
        switch entry.kind {
        case .directory:
            if !openChosenCloudNeighbor(entry.url, fromSelectedRow: entry) { navigate(to: .directory(entry.url)) }
        case .symbolicLink:
            let linkURL = entry.url
            let linkName = entry.name
            let visit = sessionID
            let tab = activeID
            Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) { () -> (resolved: URL, isDirectory: Bool, exists: Bool) in
                    let resolved = linkURL.resolvingSymlinksInPath()
                    if let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                       values.isDirectory == true && values.isPackage != true {
                        return (resolved, true, true)
                    }
                    return (resolved, false, FileManager.default.fileExists(atPath: resolved.path))
                }.value
                guard let self, !self.isBrowserSuspended, self.sessionID == visit, self.activeID == tab else { return }
                if outcome.isDirectory {
                    self.navigate(to: .directory(outcome.resolved))
                } else if outcome.exists {
                    if !self.handoffToDefaultApplication(outcome.resolved) {
                        self.status.stringValue = "No application could open this link’s target."
                    }
                } else {
                    self.status.stringValue = "The target of “\(linkName)” could not be found."
                }
            }
        case .file, .package, .other:
            openVerifiedLocalFile(entry)
        }
    }

    /// Called only after the local listing or guarded search-result observation
    /// has admitted this entry. ZIP-compatible documents keep their own Open.
    func openVerifiedLocalFile(_ entry: FileEntry, intent: BrowserLocalFileOpenIntent = .ordinary,
                               matching selection: LocalTextOpenSelection? = nil, retaining access: FileAccessLifetimes? = nil) {
        if intent == .systemDefault {
            if !handoffToDefaultApplication(entry.url) { status.stringValue = "No application could open this item." }
            return
        }
        if openUsingLocalPreference(entry, matching: selection, retaining: access) { return }
        let archive = entry.kind == .file && !entry.isDataless ? FileOpeningAppearance.archiveKind(name: entry.name,
            zipAvailable: ArchiveBrowseActivation.available, tarAvailable: TARBrowseFeature.available,
            xzAvailable: CompressedTARFeature.xzAvailable) : nil
        if settings.opensArchivesInTraverse, let archive {
            let tar = archive == .tar
            operationCoordinator.drives.acknowledgeNavigation(to: entry.url)
            if InlineArchiveFeature.available, let value = try? ArchiveLocation(source: entry.url, format: tar ? .tar : .zip) {
                navigate(to: .archive(value))
                // This call follows an admitted, deliberate local Open. The
                // resulting intent belongs only to this presentation, not history.
                currentArchive?.prepareForExplicitUserOpen(value)
            } else if tar { ApplicationTARBrowser.shared.show(entry.url, from: self) }
            else { ApplicationZIPBrowser.shared.show(entry.url, from: self) }
            return
        }
        if !handoffToDefaultApplication(entry.url) { status.stringValue = "No application could open this item." }
    }

    /// The generated native loop observes the actual external-open boundary;
    /// it must never launch another application from a verification session.
    func handoffToDefaultApplication(_ url: URL) -> Bool {
        #if DEBUG
        if isVerificationSession { return defaultOpenForVerification?(url) ?? false }
        #endif
        return OpenWithPreferences.shared.openFile(url)
    }

    @objc func copyPath(_ sender: Any?) {
        if isGoogleDriveLocation { currentGoogleDriveTab?.copyDriveLink(); return }
        if isArchiveLocation { copyObservedArchiveMetadata(name: false); return }
        if isRemoteLocation { copyObservedRemoteMetadata(name: false); return }
        let selected = orderedSelectedURLs
        let urls = selected.isEmpty ? location.directoryURL.map { [$0] } ?? [] : selected
        guard !urls.isEmpty else { return }
        clearCutSelection()
        _ = clipboardWriter(urls.map(\.path).joined(separator: "\n"), [])
    }

    @objc func copyFileURLs(_ sender: Any?) {
        if isArchiveLocation { captureArchiveClipboard(.copy); return }
        if isRemoteLocation { copyRemoteSelection(); return }
        let diagnostic = ApplicationDiagnostics.shared.workflow(.browse, context: .init(.clipboardPublish))
        let urls = orderedSelectedURLs
        guard !urls.isEmpty else {
            diagnostic.event(.blocked, context: .init(.clipboardPublish, flags: [.selectionUnavailable]), count: 0)
            return
        }
        clearCutSelection()
        let revision = clipboardRevision
        let requiresFinder = ordinaryOperationRequiresFinder(urls)
        let publication = clipboardWriter(nil, urls)
        let changedDuringPublication = clipboardRevision != revision
        showTransferFeedback(.copy, urls: urls, publication: publication, revision: revision, requiresFinder: requiresFinder)
        let accepted = clipboardRevision == revision && transferFeedback?.intent == .copy && transferFeedback?.urls == urls
        diagnostic.event(accepted ? .completed : .blocked,
            context: .init(.clipboardPublish, flags: accepted ? [] : [changedDuringPublication ? .contextChanged : .clipboardPublicationFailed]),
            count: UInt64(urls.count))
    }

    @objc func focusLocation(_ sender: Any?) {
        if isRemoteLocation { focusRemoteAddress(); return }
        guard !isBrowserSuspended, isActiveCommandPane, let window = view.window,
              window.isVisible, window.attachedSheet == nil else { return }
        folderFilter.dismiss()
        if case .archive(let value) = location {
            currentArchive?.cancelAddressNavigation(); addressCompletion.cancel()
            pathField.stringValue = value.editablePath
            pathField.toolTip = "Type a folder within this archive, or its full displayed path. ../ goes to its parent. Return opens; Escape cancels."
            addressEditingContext = .init(pane: paneID, tab: activeID, visit: sessionID, window: ObjectIdentifier(window))
        }
        else {
            pathField.stringValue = location.directoryURL?.path ?? "This Mac"
            pathField.toolTip = "Enter a local folder path. Return opens; Escape cancels."
            addressEditingContext = nil
        }
        pathControl.isHidden = true
        pathField.isHidden = false
        (pathField.superview as? AddressSurfaceView)?.setEditing(true)
        focusLocationField()
    }

    func focusLocationField() {
        view.window?.makeFirstResponder(pathField)
        pathField.selectText(nil)
        if let editor = pathField.currentEditor() as? NSTextView {
            // Keep Select All for replacement while showing the useful tail of
            // a long local, server or virtual archive address.
            editor.scrollRangeToVisible(.init(location: editor.string.utf16.count, length: 0))
        }
    }

    @objc func toggleLocationEditing(_ sender: Any?) {
        if pathField.isHidden { focusLocation(sender) }
        else { cancelLocationEditing() }
    }

    func cancelLocationEditing(restoringFocus: Bool = true) {
        addressEditingContext = nil
        currentArchive?.cancelAddressNavigation()
        addressCompletion.cancel()
        pathField.abortEditing()
        pathField.stringValue = isRemoteLocation ? remoteAddressText ?? "" : location.directoryURL?.path ?? "This Mac"
        if case .archive(let value) = location { pathField.stringValue = value.editablePath }
        pathField.isHidden = true
        pathControl.isHidden = false
        (pathField.superview as? AddressSurfaceView)?.setEditing(false)
        if restoringFocus && isActiveCommandPane { focusBrowserContent() }
        consumePendingDirectoryRefresh()
    }

    @objc func locationEntered(_ sender: Any?) {
        let text = pathField.stringValue
        if isRemoteLocation { enterRemoteAddress(text, usingEditor: true); return }
        if case .archive(let archive) = location {
            do {
                if let target = try archive.resolvingAddress(text) {
                    enterArchiveAddress(target, text: text); return
                }
            } catch { status.stringValue = "Enter a folder in this archive. ../ cannot go above its root; use Up to leave the archive."; return }
        }
        if (text == "~" || text.hasPrefix("~/")) && BrowsingHome.url == nil {
            status.stringValue = "Home could not be located. Choose your Home folder or enter an absolute path."; return
        }
        if text.caseInsensitiveCompare("This Mac") == .orderedSame {
            navigate(to: .computer)
        } else if let url = try? DirectoryPathInput.resolve(text, home: BrowsingHome.url) {
            navigate(to: .directory(url))
        } else {
            status.stringValue = "Choose a folder-name suggestion with Tab or a click, then Return; or enter a path beginning with / or ~."
            return
        }
        focusBrowserContent()
    }

    private func enterArchiveAddress(_ target: ArchiveLocation, text: String) {
        guard !isBrowserSuspended, isActiveCommandPane, let window = view.window, window.isVisible,
              window.attachedSheet == nil, let owner = currentArchive,
              let editor = pathField.currentEditor(), !pathField.isHidden,
              addressEditingContext == .init(pane: paneID, tab: activeID, visit: sessionID, window: ObjectIdentifier(window)) else {
            status.stringValue = "The source tab changed. Open its address again before navigating."; return
        }
        let context = addressEditingContext
        let accepted = owner.openFolderAddress(target) { [weak self, weak owner, weak editor] state in
            guard let self, let owner, let editor, self.currentArchive === owner, self.isActiveCommandPane,
                  !self.isBrowserSuspended, self.view.window === window, window.attachedSheet == nil,
                  self.addressEditingContext == context, self.pathField.currentEditor() === editor,
                  editor.string.utf8.elementsEqual(text.utf8) else { return }
            guard let state else { self.status.stringValue = "That folder was not found. Check the archive path and try again."; return }
            self.cancelLocationEditing()
            self.navigateArchive(to: target, state: state)
            self.focusBrowserContent()
        }
        if !accepted { status.stringValue = "Finish the current archive task, or Prepare the archive, before opening a folder path." }
    }

    @objc func pathClicked(_ sender: Any?) {
        pathControl.activateClickedPathItem()
    }

    @objc func chooseDirectFilter(_ sender: Any?) { folderFilter.selectScope(0) }
    @objc func chooseFolderSearch(_ sender: Any?) {
        if let drive = currentGoogleDriveTab { drive.findNames() }
        else { folderFilter.selectScope(1) }
    }
    @objc func chooseThisMacSearch(_ sender: Any?) { folderFilter.selectScope(2) }
    @objc func showMetadataSearch(_ sender: Any?) { metadataSearch.show() }
    @objc func splitPaneRight(_ sender: Any?) { _ = workspace?.splitActive(at: .trailing) }
    @objc func splitPaneBelow(_ sender: Any?) { _ = workspace?.splitActive(at: .bottom) }
    @objc func closePane(_ sender: Any?) { _ = workspace?.closeActivePane() }
    @objc func focusOtherPane(_ sender: Any?) { workspace?.focusOtherPane() }
    @objc func swapPaneSides(_ sender: Any?) { workspace?.performDividerAction(.swap) }
    @objc func balancePaneSizes(_ sender: Any?) { workspace?.performDividerAction(.balance) }
    @objc func enlargePane(_ sender: Any?) { if isActiveCommandPane { workspace?.resizeActivePane(growing: true) } }
    @objc func shrinkPane(_ sender: Any?) { if isActiveCommandPane { workspace?.resizeActivePane(growing: false) } }
    @objc func rotatePaneSplit(_ sender: Any?) { workspace?.performDividerAction(.rotate) }
    @objc func toggleLinkedPaneNavigation(_ sender: Any?) { workspace?.performDividerAction(.link) }
    @objc func selectMatchingPaneItem(_ sender: Any?) {
        guard isActiveCommandPane, hasFileCommandFocus else { return }
        workspace?.performDividerAction(.selectMatch)
    }
    @objc func comparePaneGitCheckouts(_ sender: Any?) { workspace?.performDividerAction(.compareGit) }
    @objc func toggleInlinePreview(_ sender: Any?) { workspace?.togglePreview(sender) }
    private enum CloudAvailabilityPresentation {
        case onlinePreview, onlineReport, availabilityReport, currentFolderReport
        case chosenFolderItemReport(FileEntry, CloudFolderObservation)

        var menuTitle: String {
            switch self {
            case .onlinePreview: "Show Download Options"
            case .onlineReport: "Show Download Options…"
            case .availabilityReport, .chosenFolderItemReport: "Cloud Availability…"
            case .currentFolderReport: "Cloud Folder Availability…"
            }
        }
    }

    @objc func showDownloadOptions(_ sender: Any?) {
        switch cloudAvailabilityPresentation {
        case .onlinePreview: workspace?.setPreviewEnabled(true)
        case .onlineReport, .availabilityReport: showProperties(sender)
        case .currentFolderReport:
            guard let folder = location.directoryURL else { return }
            showLocalProperties(for: [folder], checkingFolderAvailability: true)
        case .chosenFolderItemReport(let entry, let folder):
            propertiesController.show(urls: [entry.url], relativeTo: view.window, cloudFile: .init(entry: entry, folder: folder))
        case nil: break
        }
    }

    var cloudAvailabilityMenuTitle: String {
        cloudAvailabilityPresentation?.menuTitle ?? "Cloud Availability…"
    }

    var cloudAvailabilityFooterAction: StatusContextAction? {
        guard let presentation = availableCloudAction else { return nil }
        let count = selectedItemCount, selection = orderedSelectedURLs(upTo: count)
        let title: String
        switch presentation {
        case .onlinePreview, .onlineReport: title = "Download Options…"
        default: title = "Availability…"
        }
        let menuTitle = presentation.menuTitle
        return currentStatusAction(title: title, description: menuTitle) { browser in
            guard browser.selectedItemCount == count, browser.orderedSelectedURLs(upTo: count) == selection,
                  browser.cloudAvailabilityPresentation?.menuTitle == menuTitle else { return }
            browser.showDownloadOptions(nil)
        }
    }

    private var cloudAvailabilityPresentation: CloudAvailabilityPresentation? {
        canOpenLocalFileSelection ? availableCloudAction : nil
    }

    private var availableCloudAction: CloudAvailabilityPresentation? {
        guard isActiveCommandPane, let workspace, !workspace.isClosing, !isBrowserSuspended, !isLoading,
              !isBackgroundRefreshing, !isOfflineCurrentFolder, !isMetadataAccessQualification,
              !isRemoteLocation, !isArchiveLocation, !showsComputerVolumes,
              !metadataSearch.showsChosenCloudResults else { return nil }
        if selectedItemCount > 0 { return selectedCloudAvailabilityPresentation }
        guard !metadataSearch.isShowingResults, let folder = location.directoryURL else { return nil }
        let fromPicker = cloudAvailabilityFolder?.tab == activeID && cloudAvailabilityFolder?.url == folder
        return fromPicker || KnownCloudLocation.contains(folder) || accessDiagnostic?.kind == .onlineOnly ? .currentFolderReport : nil
    }

    func updateCloudAvailabilityShortcut() {
        let button = cloudAvailabilityShortcut
        guard let title = availableCloudAction?.menuTitle else {
            if isActiveCommandPane, viewIfLoaded?.window?.firstResponder === button { focusBrowserContent() }
            button.isHidden = true
            return
        }
        if button.toolTip != title {
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        button.isHidden = false
    }

    private var selectedCloudAvailabilityPresentation: CloudAvailabilityPresentation? {
        let count = selectedItemCount
        guard (1...FilePropertiesReader.maximumInspectedItems).contains(count) else { return nil }
        let urls = orderedSelectedURLs(upTo: count)
        guard urls.count == count, count == 1 || LocalPaneFileSelection.commonParent(of: urls) != nil else { return nil }
        var hasOnlineItem = false, includesFolder = false
        for url in urls {
            guard let row = rowsByURL[url], displayedEntries.indices.contains(row) else { return nil }
            let entry = displayedEntries[row]
            guard entry.url == url, entry.kind == .file || entry.kind == .directory else { return nil }
            includesFolder = includesFolder || entry.kind == .directory
            hasOnlineItem = hasOnlineItem || entry.isDataless
        }
        if hasOnlineItem && !includesFolder && count <= FilePropertiesReport.maximumCloudRequestItems {
            return count == 1 ? .onlinePreview : .onlineReport
        }
        if hasOnlineItem || urls.allSatisfy(KnownCloudLocation.contains) { return .availabilityReport }
        guard count == 1, let url = urls.first, let row = rowsByURL[url],
              let folder = chosenCloudFolder(containing: url)?.observation else { return nil }
        let entry = displayedEntries[row]
        guard entry.kind == .file, entry.hasListedFileIdentity, !AutomaticMetadataPolicy.excludes(entry.url) else { return nil }
        return .chosenFolderItemReport(entry, folder)
    }
    var canToggleSidebar: Bool {
        if let workspace { return workspace.canToggleSidebar }
        guard standaloneSidebarSplit != nil, !isBrowserSuspended, let window = viewIfLoaded?.window else { return false }
        return window.attachedSheet == nil
    }

    @objc func toggleSidebar(_ sender: Any?) {
        if let workspace { workspace.toggleSidebar(); return }
        guard canToggleSidebar, let split = standaloneSidebarSplit else { return }
        split.setCollapsed(!split.isSidebarCollapsed, animated: true)
    }

    @objc func focusFilter(_ sender: Any?) {
        if inlinePreviewOwnsFocus { workspace?.preview.findInFocusedSource(); return }
        if location.isLiveCloudStorageRoute, !canFilterRemoteLoadedNames { return }
        guard folderFilter.displaysSearch || (!showsComputerVolumes && !metadataSearch.isShowingResults) else { return }
        folderFilter.focus()
    }

    @objc func toggleHidden(_ sender: Any?) { settings.showsHiddenFiles.toggle() }
    @objc func toggleCommandRow(_ sender: Any?) { settings.showsCommandRow.toggle() }

    @objc func changeSort(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        saveViewState()
        guard BrowserColumn.allCases.indices.contains(item.tag) else { return }
        tabs[activeIndex].sort.field = BrowserColumn.allCases[item.tag].sortField
        markFolderViewOverride()
        syncSortIndicators()
        requestOrdering()
    }

    @objc func toggleAscending(_ sender: Any?) {
        saveViewState()
        tabs[activeIndex].sort.ascending.toggle()
        markFolderViewOverride()
        syncSortIndicators()
        requestOrdering()
    }

    @objc func showSettings(_ sender: Any?) {
        if let workspace { workspace.showWorkspaceSettings(); return }
        if let settingsWindow {
            if !settingsWindow.isVisible { ToolWindowChrome.position(settingsWindow, relativeTo: view.window) }
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = BrowserSettingsWindow.make(makeSettingsView())
        window.title = "Traverse Settings"
        window.isReleasedWhenClosed = false
        settingsWindow = window
        ToolWindowChrome.position(window, relativeTo: view.window)
        window.makeKeyAndOrderFront(nil)
    }

    func makeSettingsView(initialPage: BrowserSettingsView.Page = .general) -> BrowserSettingsView {
        BrowserSettingsView(
            settings: settings,
            initialPage: initialPage,
            namesOwner: privateNames,
            onReviewRecovery: { [weak self] in self?.showOperationRecovery(nil) },
            onCompactJournal: { [weak self] in self?.compactOperationJournal() },
            copyPreviewAvailability: recoverableFileOperations?.copyPreviewAvailability ?? .qualificationPending,
            onPrepareHistory: { [weak self] in self?.prepareOperationHistoryForReview() },
            onCopyPreviewChange: { [weak self] in self?.changeCopyPreview($0) },
            onManageLaunchProfiles: { [weak self] in self?.workspace?.showLaunchProfiles() },
            onShowSetup: { [weak self] in if let self { TraverseSetupController.shared.show(from: self) } },
            folderAccess: folderAccess, accessDrives: volumes,
            onShowConnections: { [weak self] in self?.showSMBConnections(nil) },
            onAccessChanged: { [weak self] in await self?.refreshRememberedFolderReferences() })
    }

    func handleExplorerShortcut(_ event: NSEvent) -> Bool { routeBrowserShortcut(event) }

    var orderedSelectedURLs: [URL] {
        if isArchiveLocation || isRemoteLocation { return [] }
        if showsComputerVolumes { return volumeBrowser.selectedURLs }
        if usesFileIcons { return iconBrowser.orderedSelectedURLs }
        if usesMillerColumns { return columnBrowser.orderedSelectedURLs }
        return table.selectedRowIndexes.compactMap { displayedEntries.indices.contains($0) ? displayedEntries[$0].url : nil }
    }

    func orderedSelectedURLs(upTo limit: Int) -> [URL] {
        guard !isArchiveLocation, !isRemoteLocation else { return [] }
        guard limit > 0 else { return [] }
        if showsComputerVolumes { return Array(volumeBrowser.selectedURLs.prefix(limit)) }
        if usesFileIcons { return iconBrowser.orderedSelectedURLs(upTo: limit) }
        if usesMillerColumns { return columnBrowser.orderedSelectedURLs(upTo: limit) }
        return table.selectedRowIndexes.prefix(limit).compactMap {
            displayedEntries.indices.contains($0) ? displayedEntries[$0].url : nil
        }
    }

    var selectedItemCount: Int {
        if isRemoteLocation || isArchiveLocation { return 0 }
        if showsComputerVolumes { return volumeBrowser.selectedCount }
        if usesMillerColumns { return columnBrowser.selectedCount }
        return usesFileIcons ? iconBrowser.selectedCount : table.numberOfSelectedRows
    }

    func focusBrowserContent() {
        if showsComputerVolumes { volumeBrowser.focus() }
        else { view.window?.makeFirstResponder(folderRecoveryControls.first ?? activeFileView) }
    }

    private var folderRecoveryControls: [NSView] { overlayActions.arrangedSubviews.filter(\.acceptsFirstResponder) }

    @objc func openSmartStorageCleanup(_ sender: Any?) {
        let scope = location.directoryURL ?? FileManager.default.homeDirectoryForCurrentUser
        let controller = SmartCleanupWindowController(scopeURL: scope, settings: settings)
        if let parent = viewIfLoaded?.window, let window = controller.window {
            ToolWindowChrome.position(window, relativeTo: parent)
        }
        if let win = controller.window {
            nonisolated(unsafe) var closeToken: NSObjectProtocol?
            closeToken = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self, weak controller] _ in
                if let token = closeToken {
                    NotificationCenter.default.removeObserver(token)
                    closeToken = nil
                }
                Task { @MainActor [weak self, weak controller] in
                    if let self, let controller, self.smartCleanupWindow === controller {
                        self.smartCleanupWindow = nil
                    }
                }
            }
        }
        smartCleanupWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    @objc func findInFolderContents(_ sender: Any?) {
        guard let directory = location.directoryURL, directory.isFileURL else { return }
        let controller = ContentSearchWindowController(rootURL: directory, settings: settings) { [weak self] url, line in
            guard let self else { return }
            let parent = url.deletingLastPathComponent()
            if self.location.directoryURL?.standardizedFileURL != parent.standardizedFileURL {
                self.navigate(to: .directory(parent))
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                if let row = self.rowsByURL[url.standardizedFileURL] {
                    self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    self.table.scrollRowToVisible(row)
                }
                _ = OpenWithPreferences.shared.openFile(url)
                self.status.stringValue = "Opened \(url.lastPathComponent) (match at line \(line))."
            }
        }
        if let parent = viewIfLoaded?.window, let window = controller.window {
            ToolWindowChrome.position(window, relativeTo: parent)
        }
        if let win = controller.window {
            nonisolated(unsafe) var closeToken: NSObjectProtocol?
            closeToken = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self, weak controller] _ in
                if let token = closeToken {
                    NotificationCenter.default.removeObserver(token)
                    closeToken = nil
                }
                Task { @MainActor [weak self, weak controller] in
                    if let self, let controller, self.contentSearchWindow === controller {
                        self.contentSearchWindow = nil
                    }
                }
            }
        }
        contentSearchWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func cycleBrowserFocus(backward: Bool, startingAt: NSView? = nil) {
        synchronizeTransferClipboard()
        let recovery = showsComputerVolumes ? [] : folderRecoveryControls
        let content: [NSView] = recovery.isEmpty ? [showsComputerVolumes ? volumeBrowser.collectionView : activeFileView] : recovery
        let owner = workspace?.operationBrowser ?? self
        let indicator: NSView = settings.operationIndicatorPosition == .statusBar
            ? (workspace?.operationButton ?? footerOperationButton) : owner.navigationOperationButton
        let progress: [NSView] = owner.displayedOperationPresentation == nil || indicator.isHidden ? [] : [indicator]
        let clipboard: [NSView] = transferFeedback != nil && !clipboardStatus.isHiddenOrHasHiddenAncestor
            && clipboardStatus.window === view.window ? [clipboardStatus] : []
        let sidebar: NSView
        if let workspace, workspace.isSidebarCollapsed { sidebar = workspace.sidebarRestoreButton }
        else { sidebar = outline }
        let address: NSView = pathField.isHidden ? pathControl : pathField
        let filter = folderFilter.displaysSearch || (!showsComputerVolumes && !metadataSearch.isShowingResults) ? [folderFilter.focusTarget] : []
        let preview = workspace?.preview
        let previewControls = preview?.keyboardFocusTargets ?? []
        let repositoryControls: [NSView] = gitFooterButton.acceptsFirstResponder ? [gitFooterButton] : []
        let statusActions: [NSView] = [cloudAvailabilityShortcut, incompleteListingAction, statusContextButton].filter(\.acceptsFirstResponder)
        let tabControls: [NSView] = !tabStrip.isHiddenOrHasHiddenAncestor && tabStrip.addButton.acceptsFirstResponder ? [tabStrip.addButton] : []
        let controls = ([sidebar] + tabControls + [address] + filter + content + previewControls + repositoryControls + statusActions + clipboard + progress)
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.window === view.window }
        guard !controls.isEmpty else { return }
        let responder: NSResponder? = startingAt ?? view.window?.firstResponder
        let exact = controls.firstIndex { control in
            responder === control || (responder is NSTextView && (control as? NSControl)?.currentEditor() === responder)
        }
        let current = exact ?? (preview?.ownsKeyboardFocus(responder) == true
            ? controls.firstIndex { $0 === previewControls.first } : nil)
        let step = backward ? controls.count - 1 : 1
        let next = current.map { ($0 + step) % controls.count } ?? (backward ? controls.count - 1 : 0)
        guard let window = view.window else { return }
        for offset in 0..<controls.count {
            let control = controls[(next + offset * step) % controls.count]
            guard window.makeFirstResponder(control) else { continue }
            if previewControls.contains(where: { $0 === control }), preview?.ownsKeyboardFocus(window.firstResponder) != true { continue }
            return
        }
    }

    func cycleTab(backward: Bool) {
        let offset = backward ? tabs.count - 1 : 1
        selectTab(tabs[(activeIndex + offset) % tabs.count].id)
    }
}

extension BrowserViewController: NSMenuItemValidation, NSToolbarItemValidation {
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { commandEnabled(item.action) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(undoFileOperation(_:)) { item.title = fileUndoCommandTitle }
        if item.action == #selector(focusFilter(_:)) {
            item.title = workspace?.preview.canFindFocusedSource == true ? "Find in Preview"
                : location.isLiveCloudStorageRoute ? "Filter Loaded Names" : "Focus Filter or Search"
        }
        if inlinePreviewOwnsFocus, let command = BrowserCommand.command(for: item),
           item.action == command.selector, !canPerformFromInlinePreview(command) { return false }
        if item.action == #selector(compareGitRevisions(_:)) || item.action == #selector(reviewStagedChanges(_:))
            || item.action == #selector(compareGitWorkingFolder(_:)) || item.action == #selector(browseGitWorktrees(_:))
            || item.action == #selector(showGitFolderHistory(_:)) {
            item.isHidden = !gitControls.isAvailable
        }
        if item.action == #selector(showGitFileHistory(_:)) { item.isHidden = !canShowGitFileHistory }
        if item.action == #selector(compareSelectedGitFileRevisions(_:)) || item.action == #selector(compareSelectedGitWorkingFile(_:)) {
            item.isHidden = !canShowGitFileHistory
        }
        if item.action == BrowserCommand.stageGitFile.selector || item.action == BrowserCommand.unstageGitFile.selector {
            item.isHidden = !canShowGitFileHistory
        }
        if item.action == #selector(copyToOtherPane(_:)) {
            item.title = copyToOtherPaneTitle
            // Clear a preceding remote version explanation when this menu is
            // reused locally or with an eligible/connection-specific action.
            item.toolTip = nil
            if isSFTPLocation, let owner = sftpTabs[activeID], owner.session.latest.failure == nil,
               owner.session.latest.directoryRejection == nil {
                item.toolTip = RemoteDownloadPublicationFeature.versionHoldExplanation(featureAvailable: SFTPDownloadFeature.available)
            } else if isSMBLocation, let owner = smbTabs[activeID], owner.session.latest.failure == nil,
                      owner.session.latest.directoryRejection == nil {
                item.toolTip = RemoteDownloadPublicationFeature.versionHoldExplanation(featureAvailable: SMBDownloadFeature.available)
            }
        }
        if item.action == #selector(deleteRemoteFilePermanently(_:)) { item.isHidden = !isRemoteLocation }
        if item.action == #selector(trashSelection(_:)) {
            item.title = trashCommandTitle
        }
        if item.action == #selector(restoreGoogleDriveSelection(_:)) {
            item.title = currentGoogleDriveTab?.restoreSelectionMenuTitle ?? "Restore in Google Drive…"
        }
        if item.action == #selector(moveToOtherPane(_:)) {
            item.title = moveToOtherPaneTitle
        }
        if item.action == #selector(createFolder(_:)) {
            let named = item.representedObject as? String == "named-local-folder"
            let needsName = isRemoteLocation || isArchiveLocation || isS3BucketLocation || isKoofrAPILocation
            item.title = named || needsName ? "New Folder…" : "New Folder"
            item.isHidden = named && needsName
        }
        if item.action == #selector(copyPath(_:)) {
            item.title = isArchiveLocation ? "Copy Path in Archive" : "Copy Path"
        }
        if item.action == #selector(editTextInTraverse(_:)) {
            let offersCopy = inlinePreviewOwnsFocus ? workspace?.preview.canEditLocalCopy(from: self) == true
                : isWebDAVLocation || isDropboxLocation || isOneDriveLocation || isSeafileLocation
                    || isS3BucketLocation || isKDriveAPILocation || isPCloudAPILocation || isKoofrAPILocation || selectedCloudTextForPreview != nil
            item.title = offersCopy ? "Edit a Local Copy…" : "Edit in Traverse"
        }
        if item.action == #selector(renameSelection(_:)) {
            item.toolTip = sftpTabs[activeID].flatMap { sftpFileActions.renameExplanation(from: $0) }
            if let itemToRename = iCloudRenameItemSelection {
                item.toolTip = itemToRename.row.kind == .directory
                    ? "Rename this iCloud folder when it’s empty and available on this Mac." : "Rename this file in iCloud Drive."
            }
            else if ordinaryRenameRequiresFinder { item.toolTip = FileOperationFailure.cloudRenameUnsupported.userMessage }
        }
        if item.action == #selector(changeWebDAVFavorite(_:)), let owner = currentWebDAVTab {
            item.title = owner.favoriteActionTitle
        }
        if item.action == #selector(toggleSelectedFolderPin(_:)) {
            item.title = selectedFolderURL.map { isPinned($0) ? "Unpin Folder" : "Pin Folder" } ?? "Pin Folder"
        }
        switch item.action {
        case #selector(toggleHidden(_:)): item.state = settings.showsHiddenFiles ? .on : .off
        case #selector(toggleCommandRow(_:)): item.state = settings.showsCommandRow ? .on : .off
        case #selector(toggleInlinePreview(_:)): item.state = workspace?.preview.isEnabled == true ? .on : .off
        case #selector(toggleEmptyNetworkStorage(_:)): item.state = settings.showsEmptyNetworkStorage ? .on : .off
        case #selector(toggleSidebar(_:)):
            let collapsed = workspace?.isSidebarCollapsed ?? standaloneSidebarSplit?.isSidebarCollapsed ?? false
            item.title = collapsed ? "Show Sidebar" : "Hide Sidebar"
        case #selector(toggleLinkedPaneNavigation(_:)):
            item.state = workspace?.folderNavigation.isLinked(workspace?.layout.parent(of: paneID)?.id) == true ? .on : .off
        case #selector(comparePaneGitCheckouts(_:)): item.isHidden = workspace?.canPerformDividerAction(.compareGit) != true
        case #selector(togglePathBar(_:)): item.state = settings.showsPathBar ? .on : .off
        case #selector(toggleAscending(_:)): item.state = tabs[activeIndex].sort.ascending ? .on : .off
        case #selector(changeViewMode(_:)): item.state = item.tag == BrowserViewMode.allCases.firstIndex(of: effectiveViewMode) ? .on : .off
        case #selector(toggleCompactRows(_:)): item.state = settings.rowDensity == .compact ? .on : .off
        case #selector(toggleExtensions(_:)): item.state = settings.showsFileExtensions ? .on : .off
        case #selector(toggleFoldersFirst(_:)): item.state = tabs[activeIndex].sort.foldersFirst ? .on : .off
        case #selector(compareTextFiles(_:)): item.title = textComparisonTitle
        case #selector(extractArchiveDirect(_:)):
            item.title = isArchiveLocation ? ArchiveActionNames.quickMemberExtraction : ArchiveActionNames.extractionTitle(for: selectedArchiveURL)
        case #selector(saveFolderView(_:)):
            let saved = folderViewPath.flatMap { folderViews.library.record(for: $0) }
            item.title = saved == nil ? "Save View for This Folder" : "Update Saved View for This Folder"
            item.state = saved?.choice == folderViewChoice ? .on : .off
        case #selector(toggleColumn(_:)):
            guard let column = BrowserColumn.toggled(by: item.tag) else { return false }
            item.state = isColumnVisible(column) ? .on : .off
            if column == .name { return false }
        case #selector(changeSort(_:)):
            let fields = BrowserColumn.allCases.map(\.sortField)
            item.state = fields.indices.contains(item.tag) && fields[item.tag] == tabs[activeIndex].sort.field ? .on : .off
        default: break
        }
        return commandEnabled(item.action)
    }

    func commandEnabled(_ action: Selector?, synchronizingClipboard: Bool = true) -> Bool {
        if action == #selector(focusFilter(_:)), inlinePreviewOwnsFocus { return canPerformFromInlinePreview(.filter) }
        if action == #selector(focusFilter(_:)), location.isLiveCloudStorageRoute { return canFilterRemoteLoadedNames }
        if action == #selector(openCloudFolder(_:)) { return canOpenCloudFolder }
        if action == #selector(openGoogleDrive(_:)) { return canOpenGoogleDrive }
        if action == #selector(connectNextcloud(_:)) || action == #selector(connectOwnCloudServer(_:))
            || action == #selector(connectOwnCloudInfiniteScale(_:)) || action == #selector(connectOpenCloud(_:))
            || action == #selector(connectPydioCells(_:))
            || action == #selector(connectKoofr(_:)) || action == #selector(connectHetznerStorageBox(_:)) || action == #selector(connectPCloud(_:))
            || action == #selector(connectKDrive(_:))
            || action == #selector(connectFastmailFiles(_:))
            || action == #selector(connectStandardWebDAV(_:)) { return canConnectWebDAV }
        if action == #selector(connectDropbox(_:)) { return canConnectDropbox }
        if action == #selector(connectOneDrive(_:)) { return canConnectOneDrive }
        if action == #selector(connectSeafile(_:)) { return canConnectSeafile }
        if action == #selector(connectS3Bucket(_:)) { return canConnectS3Bucket }
        if action == #selector(uploadSeafileFile(_:)) { return currentSeafileTab?.canUploadFile == true }
        if action == #selector(createSeafileLibrary(_:)) { return currentSeafileTab?.canCreateLibrary == true }
        if action == #selector(renameSeafileLibrary(_:)) { return currentSeafileTab?.canRenameLibrary == true }
        if action == #selector(uploadSeafileFolder(_:)) { return currentSeafileTab?.canCreateFolder == true }
        if action == #selector(reviewSeafileUploads(_:)) { return currentSeafileTab?.canReviewUploads == true }
        if action == #selector(openCloudConnectionChooser(_:)) { return canOpenCloudConnectionChooser }
        if action == #selector(addNetworkConnection(_:)) { return canAddNetworkConnection }
        if action == #selector(openSharedDriveItems(_:)) || action == #selector(openGoogleSharedDrives(_:))
            || action == #selector(openGoogleStarred(_:)) || action == #selector(openGoogleRecent(_:))
            || action == #selector(openGoogleDriveTrash(_:)) {
            return currentGoogleDriveTab?.canBrowseDriveCollections == true
        }
        if action == #selector(showGoogleSharedDriveTrash(_:)) { return currentGoogleDriveTab?.canReviewSharedDriveTrash == true }
        if action == #selector(showDriveVersions(_:)) { return currentGoogleDriveTab?.canBrowseVersions == true }
        if action == #selector(showDriveComments(_:)) { return currentGoogleDriveTab?.canReadComments == true }
        if action == #selector(copyEarlierDriveVersion(_:)) { return currentGoogleDriveTab?.canCopyEarlierVersion == true }
        if action == #selector(showWebDAVVersionHistory(_:)) { return currentWebDAVTab?.canBrowseWebDAVVersions == true }
        if action == #selector(labelEarlierNextcloudVersion(_:)) { return currentWebDAVTab?.canLabelEarlierVersion == true }
        if action == #selector(reviewNextcloudVersionLabels(_:)) { return currentWebDAVTab?.canReviewVersionLabels == true }
        if action == #selector(copyEarlierVersionOnServer(_:)) { return currentWebDAVTab?.canCopyEarlierVersionOnServer == true }
        if action == #selector(downloadWebDAVFolderSelection(_:)) { return currentWebDAVTab?.canDownloadFolder == true }
        if action == #selector(restoreGoogleDriveSelection(_:)) { return currentGoogleDriveTab?.canRestoreSelectedItem == true }
        if action == #selector(downloadDriveSelection(_:)) { return currentGoogleDriveTab?.canDownloadSelection == true }
        if action == #selector(downloadDriveFolderSelection(_:)) { return currentGoogleDriveTab?.canDownloadFolder == true }
        if action == #selector(uploadDriveFiles(_:)) { return currentGoogleDriveTab?.canUploadFiles == true }
        if action == #selector(uploadDriveFolder(_:)) { return currentGoogleDriveTab?.canUploadLocalFolder == true }
        if action == #selector(reviewDriveActivity(_:)) { return currentGoogleDriveTab?.canReviewDriveActivity == true }
        if action == #selector(openDriveFolderInNewTab(_:)) { return currentGoogleDriveTab?.canOpenFolderInNewTab == true }
        if action == #selector(showDriveFileShortcutTarget(_:)) { return currentGoogleDriveTab?.canShowFileShortcutTarget == true }
        if action == #selector(copyDriveItemToOtherPane(_:)) { return currentGoogleDriveTab?.canCopyToOtherDrivePane == true }
        if action == #selector(reviewICloudFolderCopies(_:)) { return canRunICloudFolderAction(.copyActivity) }
        if action == #selector(reviewICloudFolderRenames(_:)) { return canRunICloudFolderAction(.renameActivity) }
        if action == #selector(uploadLocalFileToICloud(_:)) { return canRunICloudFolderAction(.copyFiles) }
        if action == #selector(reviewICloudFolderMoves(_:)) || action == #selector(uploadLocalFolderToICloud(_:)) {
            return canRunICloudFolderAction(.developmentOnly)
        }
        if isGoogleDriveLocation {
            if action == #selector(openSelection(_:)) { return currentGoogleDriveTab?.canOpenSelection == true }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(showProperties(_:)) { return currentGoogleDriveTab?.canShowProperties == true }
            if action == #selector(copyPath(_:)) { return currentGoogleDriveTab?.canCopyDriveLink == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(renameSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentGoogleDriveTab?.canRenameSelectedItem == true
            }
            if action == #selector(trashSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentGoogleDriveTab?.canMoveSelectedItemToTrash == true
            }
            if action == #selector(moveToOtherPane(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentGoogleDriveTab?.canMoveToOtherDrivePane == true
            }
            if action == #selector(goUp(_:)) { return currentGoogleDriveTab?.page?.canGoUp == true }
            if action == #selector(createFolder(_:)) { return currentGoogleDriveTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) { return canCreateTextFile }
            if action == #selector(pasteFileURLs(_:)) { return currentGoogleDriveTab?.canPasteLocalFiles == true }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentGoogleDriveTab?.table.numberOfRows ?? 0) > 0 }
            if action == #selector(focusFilter(_:)) { return currentGoogleDriveTab?.canFilterPage == true }
            if smbRejectsLocalAction(action) { return false }
        }
        if isWebDAVLocation {
            if action == #selector(openSelection(_:)) { return currentWebDAVTab?.canOpenSelection == true }
            if action == #selector(showProperties(_:)) { return currentWebDAVTab?.canShowProperties == true }
            if action == #selector(downloadWebDAVSelection(_:)) { return currentWebDAVTab?.canDownload == true }
            if action == #selector(createFolder(_:)) { return currentWebDAVTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) { return currentWebDAVTab?.canCreateEmptyTextFile == true }
            if action == #selector(renameSelection(_:)) { return currentWebDAVTab?.canRenameSelection == true }
            if action == #selector(moveToOtherPane(_:)) { return currentWebDAVTab?.canMoveToWebDAVPane == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(pasteFileURLs(_:)) { return currentWebDAVTab?.canPasteLocalFile == true }
            if action == #selector(goUp(_:)) { return (currentWebDAVTab?.page?.path.count ?? 0) > 1 }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentWebDAVTab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if case .kDriveAPI(let location) = location {
            if action == #selector(openSelection(_:)) { return currentKDriveAPITab?.canOpenSelection == true }
            if action == #selector(openKDriveFolderInNewTab(_:)) { return currentKDriveAPITab?.canOpenFolderInNewTab == true }
            if action == #selector(editTextInTraverse(_:)) { return currentKDriveAPITab?.canEditLocalCopy == true }
            if action == #selector(createTextFile(_:)) { return canCreateTextFile }
            if action == #selector(pasteFileURLs(_:)) { return currentKDriveAPITab?.canPasteLocalFile == true }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(moveToOtherPane(_:)) { return currentKDriveAPITab?.canMoveToKDrivePane == true }
            if action == #selector(uploadKDriveFile(_:)) { return currentKDriveAPITab?.canCreateFiles == true }
            if action == #selector(downloadKDriveFolder(_:)) { return currentKDriveAPITab?.canDownloadFolder == true }
            if action == #selector(showKDriveVersionHistory(_:)) { return currentKDriveAPITab?.canShowVersionHistory == true }
            if action == #selector(restoreEarlierKDriveVersion(_:)) { return currentKDriveAPITab?.canRestoreEarlierVersion == true }
            if action == #selector(createFolder(_:)) { return currentKDriveAPITab?.canCreateFolder == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(reviewKDriveFileCopies(_:)) { return currentKDriveAPITab?.canReviewFileCopies == true }
            if action == #selector(reviewKDriveTrash(_:)) { return currentKDriveAPITab?.canReviewTrash == true }
            if action == #selector(reviewKDriveTrashActivity(_:)) { return currentKDriveAPITab?.canReviewTrashActivity == true }
            if action == #selector(trashSelection(_:)) { return currentKDriveAPITab?.canMoveSelectedFileToTrash == true }
            if action == #selector(renameSelection(_:)) { return currentKDriveAPITab?.canRenameSelectedItem == true }
            if action == #selector(showProperties(_:)) { return currentKDriveAPITab?.canShowProperties == true }
            if action == #selector(reviewKDriveRenames(_:)) { return currentKDriveAPITab?.canReviewRenames == true }
            if action == #selector(goUp(_:)) { return location.parent != nil }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentKDriveAPITab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if case .pCloudAPI(let location) = location {
            if action == #selector(openSelection(_:)) { return currentPCloudAPITab?.canOpenSelection == true }
            if action == #selector(trashSelection(_:)) { return currentPCloudAPITab?.canMoveSelectedFileToTrash == true }
            if action == #selector(createFolder(_:)) { return currentPCloudAPITab?.canCreateFolder == true }
            if action == #selector(renameSelection(_:)) { return currentPCloudAPITab?.canRenameFolder == true }
            if action == #selector(createTextFile(_:)) { return currentPCloudAPITab?.canUploadFile == true }
            if action == #selector(editTextInTraverse(_:)) { return currentPCloudAPITab?.canEditLocalCopy == true }
            if action == #selector(showProperties(_:)) { return currentPCloudAPITab?.canShowFileProperties == true }
            if action == #selector(downloadPCloudSelection(_:)) { return currentPCloudAPITab?.canDownloadSelection == true }
            if action == #selector(downloadPCloudFolder(_:)) { return currentPCloudAPITab?.canDownloadFolder == true }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(uploadPCloudFile(_:)) { return currentPCloudAPITab?.canUploadFile == true }
            if action == #selector(uploadPCloudFolder(_:)) { return currentPCloudAPITab?.canUploadLocalFolder == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(pasteFileURLs(_:)) { return currentPCloudAPITab?.canPasteLocalFile == true }
            if action == #selector(showPCloudRevisionHistory(_:)) { return currentPCloudAPITab?.canShowFileProperties == true }
            if action == #selector(reviewPCloudTrash(_:)) { return currentPCloudAPITab?.canReviewTrash == true }
            if action == #selector(copyPCloudToPCloudPane(_:)) { return currentPCloudAPITab?.canCopyToPCloudPane == true }
            if action == #selector(copyPCloudToNextcloudPane(_:)) { return currentPCloudAPITab?.canCopyToNextcloudPane == true }
            if action == #selector(goUp(_:)) { return location.parent != nil }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentPCloudAPITab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(downloadKoofrSelection(_:)) { return currentKoofrAPITab?.canDownloadSelection == true }
        if action == #selector(downloadKoofrFolderSelection(_:)) { return currentKoofrAPITab?.canDownloadFolder == true }
        if action == #selector(copyKoofrToKoofrPane(_:)) { return currentKoofrAPITab?.canCopyToKoofrPane == true }
        if action == #selector(moveKoofrToKoofrPane(_:)) { return currentKoofrAPITab?.canMoveToKoofrPane == true }
        if action == #selector(uploadKoofrFile(_:)) { return currentKoofrAPITab?.canCreateFiles == true }
        if action == #selector(reviewKoofrFileCopies(_:)) { return currentKoofrAPITab?.canReviewFileCopies == true }
        if case .koofrAPI(let location) = location {
            if action == #selector(openSelection(_:)) { return currentKoofrAPITab?.canOpenSelection == true }
            if action == #selector(renameSelection(_:)) { return currentKoofrAPITab?.canRenameFile == true }
            if action == #selector(showProperties(_:)) { return currentKoofrAPITab?.canShowProperties == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(pasteFileURLs(_:)) { return currentKoofrAPITab?.canPasteLocalFile == true }
            if action == #selector(createFolder(_:)) { return currentKoofrAPITab?.canCreateFolder == true }
            if action == #selector(goUp(_:)) { return location.parent != nil && currentKoofrAPITab?.isConnected == true }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentKoofrAPITab?.table.numberOfRows ?? 0) > 0 }
            if action == #selector(createTextFile(_:)) { return canCreateTextFile }
            if action == #selector(editTextInTraverse(_:)) { return canEditTextInTraverse }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(showDownloadOptions(_:)) { return false }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(downloadWebDAVSelection(_:)) { return false }
        if action == #selector(downloadNextcloudTrashCopy(_:)) { return currentWebDAVTab?.canDownloadNextcloudTrashCopy == true }
        if action == #selector(copyFromTrashToFormerFolder(_:)) { return currentWebDAVTab?.canCopyFromTrashToFormerFolder == true }
        if action == #selector(restoreOwnCloudSelection(_:)) { return currentWebDAVTab?.canRestoreOwnCloudSelection == true }
        if action == #selector(restoreOwnCloudSelectionWithDifferentName(_:)) {
            return currentWebDAVTab?.canRestoreOwnCloudSelectionWithDifferentName == true
        }
        if action == #selector(reviewOwnCloudRestores(_:)) { return currentWebDAVTab?.canReviewOwnCloudRestores == true }
        if action == #selector(openWebDAVFolderInNewTab(_:)) { return currentWebDAVTab?.canOpenFolderInNewTab == true }
        if action == #selector(openSelectionInNextcloud(_:)) || action == #selector(copyNextcloudLink(_:)) {
            return currentWebDAVTab?.canOpenInNextcloud == true
        }
        if action == #selector(openNextcloudFolderInBrowser(_:)) || action == #selector(copyNextcloudFolderLink(_:)) {
            return currentWebDAVTab?.canOpenFolderInNextcloud == true
        }
        if action == #selector(openNextcloudTrashInBrowser(_:)) {
            return currentWebDAVTab?.canOpenNextcloudTrashInBrowser == true
        }
        if action == #selector(openSelectedPersonalSpaceLink(_:)) || action == #selector(copySelectedPersonalSpaceLink(_:)) {
            return currentWebDAVTab?.canOpenSelectedPersonalSpaceLink == true
        }
        if action == #selector(openCurrentPersonalSpaceLink(_:)) {
            return currentWebDAVTab?.canOpenCurrentPersonalSpaceLink == true
        }
        if action == #selector(showNextcloudSharing(_:)) { return currentWebDAVTab?.canInspectNextcloudSharing == true }
        if action == #selector(showNextcloudComments(_:)) { return currentWebDAVTab?.canReadNextcloudComments == true }
        if action == #selector(showNextcloudItemActivity(_:)) { return currentWebDAVTab?.canReadNextcloudItemActivity == true }
        if action == #selector(postNextcloudComment(_:)) { return currentWebDAVTab?.canPostNextcloudComment == true }
        if action == #selector(restoreEarlierNextcloudVersion(_:)) { return currentWebDAVTab?.canRestoreEarlierNextcloudVersion == true }
        if action == #selector(copyExistingPublicLink(_:)) { return currentWebDAVTab?.canCopyExistingPublicLink == true }
        if action == #selector(showOpenCloudSharing(_:)) { return currentWebDAVTab?.canInspectOpenCloudSharing == true }
        if action == #selector(browseClassicIncomingShares(_:)) { return currentWebDAVTab?.canBrowseIncomingShares == true }
        if action == #selector(browseOpenCloudIncomingShares(_:)) { return currentWebDAVTab?.canBrowseOpenCloudIncomingShares == true }
        if action == #selector(uploadWebDAVFileCopy(_:)) { return currentWebDAVTab?.canUploadLocalFile == true }
        if action == #selector(uploadWebDAVFolder(_:)) { return currentWebDAVTab?.canUploadLocalFolder == true }
        if action == #selector(reviewNextcloudCopies(_:)) { return currentWebDAVTab?.canReviewCopies == true }
        if action == #selector(reviewNextcloudRenames(_:)) { return currentWebDAVTab?.canReviewRenames == true }
        if action == #selector(openWebDAVFavorites(_:)) { return currentWebDAVTab?.canOpenFavorites == true }
        if action == #selector(browseWebDAVProjectSpaces(_:)) { return currentWebDAVTab?.canBrowseProjectSpaces == true }
        if action == #selector(findNamesInNextcloud(_:)) || action == #selector(showRecentlyModifiedInNextcloud(_:)) {
            return currentWebDAVTab?.canSearchNextcloudNames == true
        }
        if action == #selector(findNamesInWebDAVAccount(_:)) { return currentWebDAVTab?.canSearchAccountNames == true }
        if action == #selector(browseNextcloudTags(_:)) { return currentWebDAVTab?.canBrowseNextcloudTags == true }
        if action == #selector(openWebDAVTrash(_:)) { return currentWebDAVTab?.canOpenTrash == true }
        if action == #selector(changeWebDAVFavorite(_:)) { return currentWebDAVTab?.canChangeFavorite == true }
        if action == #selector(editSelectedNextcloudTags(_:)) { return currentWebDAVTab?.canEditNextcloudTags == true }
        if action == #selector(showDropboxVersionHistory(_:)) { return currentDropboxTab?.canBrowseVersions == true }
        if action == #selector(compareDropboxChecksum(_:)) { return currentDropboxTab?.canCompareChecksum == true }
        if action == #selector(openDropboxFolderInNewTab(_:)) { return currentDropboxTab?.canOpenFolderInNewTab == true }
        if action == #selector(copyEarlierDropboxVersion(_:)) { return currentDropboxTab?.canCopyEarlierVersion == true }
        if action == #selector(restoreEarlierDropboxVersion(_:)) { return currentDropboxTab?.canRestoreEarlierVersion == true }
        if action == #selector(findNamesInDropbox(_:)) { return currentDropboxTab?.canFindNames == true }
        if action == #selector(showDropboxDeletedEntries(_:)) { return currentDropboxTab?.canReviewDeletedEntries == true }
        if action == #selector(findNamesInOneDrive(_:)) || action == #selector(openSpecialFolderInOneDrive(_:)) {
            return currentOneDriveTab?.canFindNames == true
        }
        if action == #selector(findNamesInSeafile(_:)) { return currentSeafileTab?.canFindNames == true }
        if action == #selector(browseSeafileStarredItems(_:)) { return currentSeafileTab?.canBrowseLibraryCollections == true }
        if action == #selector(changeSelectedSeafileStar(_:)) { return currentSeafileTab?.canChangeSelectedStar == true }
        if action == #selector(findNamesInS3(_:)) { return currentS3BucketTab?.canFindNames == true }
        if action == #selector(showDeletedS3Objects(_:)) { return currentS3BucketTab?.canReviewDeletedObjects == true }
        if action == #selector(checkS3BucketVersioning(_:)) { return currentS3BucketTab?.canCheckBucketVersioning == true }
        if action == #selector(checkS3BucketPublicAccess(_:)) || action == #selector(checkS3BucketEncryption(_:))
            || action == #selector(checkS3BucketLifecycle(_:)) || action == #selector(checkS3BucketObjectLock(_:)) {
            return currentS3BucketTab?.canShowBucketSettings == true
        }
        if action == #selector(checkScalewayBucketVersioning(_:)) { return currentS3BucketTab?.canCheckScalewayVersioning == true }
        if action == #selector(checkWasabiBucketCompliance(_:)) { return currentS3BucketTab?.canCheckWasabiCompliance == true }
        if action == #selector(checkBackblazeBucketLifecycle(_:)) { return currentS3BucketTab?.canCheckBackblazeLifecycle == true }
        if action == #selector(copyS3FolderAddress(_:)) { return currentS3BucketTab?.canCopyFolderAddress == true }
        if action == #selector(copyS3ObjectAddress(_:)) { return currentS3BucketTab?.canCopyObjectAddress == true }
        if action == #selector(showSeafileLibraryTrash(_:)) { return currentSeafileTab?.canReviewTrash == true }
        if action == #selector(showSeafileLibraryHistory(_:)) { return currentSeafileTab?.canReviewLibraryHistory == true }
        if action == #selector(openSelectionInSeafile(_:)) || action == #selector(copySelectedSeafileLink(_:)) {
            return currentSeafileTab?.canOpenBrowserLink == true
        }
        if action == #selector(showOneDriveVersionHistory(_:)) { return currentOneDriveTab?.canBrowseVersions == true }
        if action == #selector(showOneDriveSharing(_:)) { return currentOneDriveTab?.canCheckSharing == true }
        if action == #selector(compareOneDriveChecksum(_:)) { return currentOneDriveTab?.canCompareChecksum == true }
        if action == #selector(openOneDriveInBrowser(_:)) { return currentOneDriveTab?.canOpenInBrowser == true }
        if action == #selector(openOneDriveFolderInNewTab(_:)) { return currentOneDriveTab?.canOpenFolderInNewTab == true }
        if action == #selector(copyEarlierOneDriveVersion(_:)) { return currentOneDriveTab?.canCopyEarlierVersion == true }
        if action == #selector(copyEarlierOneDriveVersionToPane(_:)) { return currentOneDriveTab?.canCopyEarlierVersionToOneDrivePane == true }
        if action == #selector(restoreEarlierOneDriveVersion(_:)) { return currentOneDriveTab?.canRestoreEarlierVersion == true }
        if action == #selector(showSeafileVersionHistory(_:)) { return currentSeafileTab?.canBrowseVersions == true }
        if action == #selector(copyEarlierSeafileVersion(_:)) { return currentSeafileTab?.canCopyEarlierVersion == true }
        if action == #selector(copyEarlierSeafileVersionToPane(_:)) { return currentSeafileTab?.canCopyEarlierVersionToSeafilePane == true }
        if isDropboxLocation {
            if action == #selector(openSelection(_:)) { return currentDropboxTab?.canOpenSelection == true }
            if action == #selector(moveToOtherPane(_:)) { return currentDropboxTab?.canMoveToDropboxPane == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(trashSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentDropboxTab?.canMoveSelectedFileToTrash == true
            }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(renameSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentDropboxTab?.canRenameSelectedItem == true
            }
            if action == #selector(showProperties(_:)) { return currentDropboxTab?.canShowProperties == true }
            if action == #selector(downloadDropboxSelection(_:)) { return currentDropboxTab?.canDownload == true }
            if action == #selector(downloadDropboxFolderSelection(_:)) { return currentDropboxTab?.canDownloadFolder == true }
            if action == #selector(pasteFileURLs(_:)) { return currentDropboxTab?.canPasteLocalFile == true }
            if action == #selector(createFolder(_:)) { return currentDropboxTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) || action == #selector(uploadDropboxFile(_:)) {
                return currentDropboxTab?.canAddFiles == true
            }
            if action == #selector(uploadDropboxFolder(_:)) { return currentDropboxTab?.canUploadLocalFolder == true }
            if action == #selector(goUp(_:)) { return (currentDropboxTab?.page?.path.count ?? 0) > 1 }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentDropboxTab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(downloadDropboxSelection(_:)) || action == #selector(downloadDropboxFolderSelection(_:))
            || action == #selector(uploadDropboxFile(_:)) || action == #selector(uploadDropboxFolder(_:)) { return false }
        if isOneDriveLocation {
            if action == #selector(openSelection(_:)) { return currentOneDriveTab?.canOpenSelection == true }
            if action == #selector(moveToOtherPane(_:)) { return currentOneDriveTab?.canMoveToOneDrivePane == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(trashSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentOneDriveTab?.canMoveSelectedItemToTrash == true
            }
            if action == #selector(renameSelection(_:)) {
                return !(view.window?.firstResponder is NSTextView) && currentOneDriveTab?.canRenameSelectedItem == true
            }
            if action == #selector(showProperties(_:)) { return currentOneDriveTab?.canShowProperties == true }
            if action == #selector(downloadOneDriveSelection(_:)) { return currentOneDriveTab?.canDownload == true }
            if action == #selector(downloadOneDriveFolderSelection(_:)) { return currentOneDriveTab?.canDownloadFolder == true }
            if action == #selector(uploadOneDriveFile(_:)) { return currentOneDriveTab?.canUploadLocalFile == true }
            if action == #selector(uploadOneDriveFolder(_:)) { return currentOneDriveTab?.canUploadLocalFolder == true }
            if action == #selector(pasteFileURLs(_:)) { return currentOneDriveTab?.canPasteLocalFile == true }
            if action == #selector(createFolder(_:)) { return currentOneDriveTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) { return currentOneDriveTab?.canCreateTextFile == true }
            if action == #selector(goUp(_:)) { return (currentOneDriveTab?.page?.path.count ?? 0) > 1 }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentOneDriveTab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(downloadOneDriveSelection(_:)) || action == #selector(downloadOneDriveFolderSelection(_:))
            || action == #selector(uploadOneDriveFile(_:)) || action == #selector(uploadOneDriveFolder(_:)) { return false }
        if action == #selector(downloadSeafileSelection(_:)) { return currentSeafileTab?.canDownload == true }
        if action == #selector(downloadSeafileFolderSelection(_:)) { return currentSeafileTab?.canDownloadFolder == true }
        if action == #selector(openSeafileFolderInNewTab(_:)) { return currentSeafileTab?.canOpenFolderInNewTab == true }
        if isSeafileLocation {
            if action == #selector(createFolder(_:)) { return currentSeafileTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) { return currentSeafileTab?.canCreateTextFile == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(pasteFileURLs(_:)) { return currentSeafileTab?.canPasteLocalFile == true }
            if action == #selector(openSelection(_:)) { return currentSeafileTab?.canOpenSelection == true }
            if action == #selector(showProperties(_:)) { return currentSeafileTab?.canShowProperties == true }
            if action == #selector(goUp(_:)) { return (currentSeafileTab?.page?.path.count ?? 0) > 1 }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentSeafileTab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(downloadS3Selection(_:)) { return currentS3BucketTab?.canDownload == true }
        if action == #selector(downloadS3FolderSelection(_:)) { return currentS3BucketTab?.canDownloadFolder == true }
        if action == #selector(checkS3ArchiveAvailability(_:)) { return currentS3BucketTab?.canCheckArchiveAvailability == true }
        if action == #selector(downloadS3RestoredArchive(_:)) { return currentS3BucketTab?.canDownloadRestoredArchive == true }
        if action == #selector(requestS3ArchiveRestore(_:)) { return currentS3BucketTab?.canRequestArchiveRestore == true }
        if action == #selector(reviewS3ArchiveRestores(_:)) { return currentS3BucketTab?.canReviewArchiveRestores == true }
        if action == #selector(reviewAWSOriginalSaves(_:)) { return currentS3BucketTab?.canReviewAWSOriginalSaves == true }
        if action == #selector(reviewR2OriginalSaves(_:)) { return currentS3BucketTab?.canReviewR2OriginalSaves == true }
        if action == #selector(reviewS3EarlierVersionActivity(_:)) { return currentS3BucketTab?.canReviewEarlierVersionActivity == true }
        if action == #selector(openS3FolderInNewTab(_:)) { return currentS3BucketTab?.canOpenFolderInNewTab == true }
        if action == #selector(showS3VersionHistory(_:)) { return currentS3BucketTab?.canBrowseVersions == true }
        if action == #selector(showS3ObjectTags(_:)) || action == #selector(showS3ObjectLockStatus(_:)) {
            return currentS3BucketTab?.canInspectObjectVersionMetadata == true
        }
        if action == #selector(copyEarlierS3Version(_:)) { return currentS3BucketTab?.canCopyEarlierVersion == true }
        if action == #selector(uploadS3File(_:)) { return currentS3BucketTab?.canChooseUploadFile == true }
        if action == #selector(uploadS3Folder(_:)) { return currentS3BucketTab?.canUploadLocalFolder == true }
        if action == #selector(reviewS3Uploads(_:)) { return currentS3BucketTab?.canReviewUploads == true }
        if isS3BucketLocation {
            if action == #selector(pasteFileURLs(_:)) { return currentS3BucketTab?.canPasteLocalFiles == true }
            if action == #selector(createFolder(_:)) { return currentS3BucketTab?.canCreateFolder == true }
            if action == #selector(createTextFile(_:)) { return currentS3BucketTab?.canCreateTextFile == true }
            if action == #selector(openSelection(_:)) { return currentS3BucketTab?.canOpenSelection == true }
            if action == #selector(duplicateSelection(_:)) { return canDuplicateSelection }
            if action == #selector(showProperties(_:)) { return currentS3BucketTab?.canShowProperties == true }
            if action == #selector(goUp(_:)) { return (currentS3BucketTab?.page?.path.count ?? 0) > 1 }
            if action == #selector(copyToOtherPane(_:)) { return canCopyToOtherPane }
            if action == #selector(selectAllBrowserFiles(_:)) { return (currentS3BucketTab?.table.numberOfRows ?? 0) > 0 }
            if smbRejectsLocalAction(action) { return false }
        }
        if action == #selector(openTerminalHere(_:)) { return openAndShare.canOpenTerminal }
        if action == #selector(openSelectedFolderInTerminal(_:)) {
            return openAndShare.canOpenTerminal && selectedFolderURL != nil
        }
        if action == #selector(compareSelectedFiles(_:)) { return openAndShare.canCompare }
        if action == #selector(compareFolders(_:)) { return canCompareFolders }
        if action == #selector(compareTextFiles(_:)) { return canCompareTextFiles }
        if action == #selector(showGitFileHistory(_:)) { return canShowGitFileHistory }
        if action == #selector(compareSelectedGitFileRevisions(_:)) || action == #selector(compareSelectedGitWorkingFile(_:)) {
            return canCompareSelectedGitFile
        }
        if action == BrowserCommand.stageGitFile.selector || action == BrowserCommand.unstageGitFile.selector {
            return canEditSelectedGitIndex
        }
        if action == #selector(browseGitWorktrees(_:)) { return canBrowseGitWorktrees }
        if action == #selector(showGitMenu(_:)) || action == #selector(compareGitRevisions(_:))
            || action == #selector(reviewStagedChanges(_:)) || action == #selector(compareGitWorkingFolder(_:))
            || action == #selector(showGitFolderHistory(_:)) {
            return gitControls.isAvailable && isActiveCommandPane && view.window?.attachedSheet == nil
        }
        if action == #selector(selectByName(_:)) { return nameSelection.canPresent }
        if action == #selector(showKeyboardContextMenu(_:)) {
            return !isBrowserSuspended && keyboardContextTarget != nil && view.window?.attachedSheet == nil
        }
        if action == #selector(pasteFileURLs(_:)), hasScopedItemPasteboardType { return canPasteScopedItem }
        if [#selector(pasteWithOptions(_:)), #selector(moveCopiedFiles(_:)), #selector(pasteIntoSelection(_:))].contains(where: { $0 == action }),
           hasScopedItemPasteboardType { return false }
        if action == #selector(cutFileURLs(_:)), isRemoteLocation { return canCutRemoteSelection }
        if action == #selector(copyFileURLs(_:)), isRemoteLocation { return canCopyRemoteSelection }
        if action == #selector(uploadFileToSMB(_:)) {
            return smbTabs[activeID].map { smbUpload.canRequest(from: $0) } ?? false
        }
        if action == #selector(showSMBUploadOutcomes(_:)) {
            return !isBrowserSuspended && (smbTabs[activeID]?.uploads != nil || smbClosedUploadNotices[activeID] != nil)
        }
        if action == #selector(openSelectedFileInDefaultApp(_:)) { return canOpenSelectedFileInDefaultApp }
        if action == #selector(viewTextInTraverse(_:)) { return ApplicationRemoteTextViews.shared.canOpen(from: self) }
        if action == #selector(reconnectFromConnectionStatus(_:)) {
            guard !isBrowserSuspended, isSFTPLocation || isSMBLocation, view.window?.attachedSheet == nil else { return false }
            if let bookmark = tabs[activeIndex].connectionBookmark, savedServerLocations.connectingPhase(for: bookmark) != nil { return false }
            if let owner = sftpTabs[activeID] { return !owner.isClosing && owner.session.latest.failure != nil }
            if let owner = smbTabs[activeID] { return !owner.isClosing && owner.session.latest.failure != nil && owner.session.latest.failure != .stopped }
            return true
        }
        if action == #selector(showCurrentConnectionProperties(_:)) { return isRemoteLocation && hasLiveRemoteNavigation && !isBrowserSuspended }
        if let enabled = archiveCommandEnabled(action) { return enabled }
        if isRemoteLocation {
            if [#selector(focusLocation(_:)), #selector(toggleLocationEditing(_:)), #selector(focusFilter(_:)), #selector(selectAllBrowserFiles(_:))].contains(where: { $0 == action }) {
                return hasLiveRemoteNavigation && !isBrowserSuspended
            }
            if action == #selector(showProperties(_:)) { return observedRemoteItem != nil }
            if action == #selector(copyNames(_:)) { return observedRemoteItem?.copyName != nil }
            if action == #selector(copyPath(_:)) { return observedRemoteItem?.copyPath != nil }
        }
        if action == #selector(copyNames(_:)) || action == #selector(copyRelativePaths(_:)) { return canCopyFilenameMetadata }
        if action == #selector(findCommand(_:)) { return !isBrowserSuspended && view.window?.attachedSheet == nil }
        if action == #selector(showBundledNotices(_:)) { return !isBrowserSuspended }
        if action == #selector(showSMBConnections(_:)) { return SMBConnectionFeature.ordinaryEnabled && !isBrowserSuspended && !operationCoordinator.drives.isBusy }
        if action == #selector(showSMBConnectionActivity(_:)) {
            return SMBConnectionFeature.ordinaryEnabled && !isBrowserSuspended && !operationCoordinator.drives.isBusy
        }
        if action == #selector(showSFTPConnectionActivity(_:)) {
            return SFTPConnectionFeature.ordinaryEnabled && !isBrowserSuspended && !operationCoordinator.drives.isBusy
        }
        if action == #selector(disconnectCurrentConnection(_:)) {
            return !isBrowserSuspended && view.window?.attachedSheet == nil
                && (isSFTPLocation && sftpTabs[activeID]?.isClosing == false
                    || isSMBLocation && smbTabs[activeID]?.isClosing == false)
        }
        if action == #selector(disconnectSMBConnection(_:)) { return isSMBLocation && smbTabs[activeID]?.isClosing == false }
        if action == #selector(disconnectSFTPConnection(_:)) { return isSFTPLocation && sftpTabs[activeID]?.isClosing == false }
        if isSFTPLocation {
            if action == #selector(openSelection(_:)) { return sftpTabs[activeID]?.rows.canOpenSelectedItem == true }
            if let owner = sftpTabs[activeID] {
                if action == #selector(pasteFileURLs(_:)) { return sftpDropUpload.canPasteClipboard(to: owner) }
                if action == #selector(createTextFile(_:)) { return sftpNewFile.canRequest(from: owner) }
                if action == #selector(createFolder(_:)) { return sftpFileActions.canRequest(.newFolder, from: owner) }
                if action == #selector(renameSelection(_:)) { return sftpFileActions.canRename(from: owner) }
                if action == #selector(copyServerSelection(_:)) || action == #selector(duplicateSelection(_:)) { return sftpFileActions.canCopy(from: owner) }
                if action == #selector(moveServerSelection(_:)) { return sftpFileActions.canMove(from: owner) }
                if action == #selector(deleteRemoteFilePermanently(_:)) { return sftpFileActions.canDelete(from: owner) }
            }
            if action == #selector(goUp(_:)), case .sftp(let value) = location { return sftpTabs[activeID]?.parent(of: value) != nil }
            if smbRejectsLocalAction(action) { return false }
        }
        if isSMBLocation {
            if action == #selector(openSelection(_:)) { return smbTabs[activeID]?.rows.canOpenSelectedFolder == true }
            if let owner = smbTabs[activeID] {
                if action == #selector(copyServerSelection(_:)) || action == #selector(duplicateSelection(_:)) {
                    return smbFileActions.canCopy(from: owner)
                }
                if action == #selector(moveServerSelection(_:)) {
                    return SMBRemoteActionFeature.movesAvailable && smbFileActions.canRequest(from: owner)
                }
                if action == #selector(renameSelection(_:)) || action == #selector(deleteRemoteFilePermanently(_:)) {
                    return smbFileActions.canRequest(from: owner)
                }
                if action == #selector(createTextFile(_:)) { return smbNewItems.canRequest(.textFile, from: owner) }
                if action == #selector(createFolder(_:)) { return smbNewItems.canRequest(.folder, from: owner) }
            }
            if action == #selector(pasteFileURLs(_:)), let owner = smbTabs[activeID] {
                return smbUpload.canPasteClipboard(to: owner)
            }
            if action == #selector(goUp(_:)), case .smb(let value) = location { return smbTabs[activeID]?.parent(of: value) != nil }
            if smbRejectsLocalAction(action) { return false }
        }
        if synchronizingClipboard { synchronizeTransferClipboard() }
        if ApplicationFileActivity.gate.isClosed {
            return [#selector(showDriveControls(_:)), #selector(showSettings(_:)), #selector(copyPath(_:)),
                    #selector(dismissAppClipboard(_:))].contains(where: { $0 == action })
        }
        switch action {
        case #selector(showDriveManagement(_:)): return DriveManagementFeature.ordinaryEnabled && !isReadOnlyFileSession
        case #selector(showDriveBenchmark(_:)): return DriveBenchmarkFeature.available && !isReadOnlyFileSession
        case #selector(deleteRemoteFilePermanently(_:)), #selector(moveServerSelection(_:)), #selector(copyServerSelection(_:)): return false
        case #selector(duplicateSelection(_:)): return canDuplicateSelection
        case #selector(copyToOtherPane(_:)): return canCopyToOtherPane
        case #selector(moveToOtherPane(_:)):
            return chosenICloudTextFolder == nil ? canTransferToOtherPane : !iCloudMovePeers.isEmpty
        case #selector(uploadToSFTPPane(_:)): return sftpPaneUpload.canRequest
        case #selector(browseZIP(_:)): return selectedArchiveURL != nil && !(view.window?.firstResponder is NSTextView)
        case #selector(extractArchive(_:)): return canExtractArchive && !(view.window?.firstResponder is NSTextView)
        case #selector(extractArchiveDirect(_:)): return canExtractArchiveDirect && !(view.window?.firstResponder is NSTextView)
        case #selector(createZIP(_:)): return canCreateZIP && !(view.window?.firstResponder is NSTextView)
        case #selector(compressSelection(_:)): return canCompressSelection && !(view.window?.firstResponder is NSTextView)
        case #selector(batchRenameSelection(_:)): return canBatchRename && !(view.window?.firstResponder is NSTextView)
        case #selector(showLaunchProfiles(_:)): return workspace != nil && !isReadOnlyFileSession
        case #selector(switchLaunchProfile(_:)): return workspace?.canOpenLaunchProfile == true && !isReadOnlyFileSession
        case #selector(showFolderViews(_:)): return !isReadOnlyFileSession
        case #selector(saveFolderView(_:)): return folderViewPath != nil && !isBrowserSuspended && !isReadOnlyFileSession && !folderViews.isBusy && !folderViews.isUnavailable
        case #selector(applySavedFolderView(_:)), #selector(forgetFolderView(_:)):
            return folderViewPath.flatMap { folderViews.library.record(for: $0) } != nil && !isBrowserSuspended && !isReadOnlyFileSession && !folderViews.isBusy && !folderViews.isUnavailable
        case #selector(editPrivateNames(_:)): return selectedItemCount == 1 && !showsComputerVolumes && !isBrowserSuspended && !isReadOnlyFileSession
        case #selector(showPrivateNames(_:)): return !isReadOnlyFileSession
        case #selector(splitPaneRight(_:)): return workspace?.canSplitActive(at: .trailing) == true
        case #selector(splitPaneBelow(_:)): return workspace?.canSplitActive(at: .bottom) == true
        case #selector(closePane(_:)): return workspace.map { $0.canChangePaneLayout && $0.browsers.count > 1 } ?? false
        case #selector(focusOtherPane(_:)): return hasFileCommandFocus && (workspace.map { $0.browsers.count > 1 } ?? false)
        case #selector(swapPaneSides(_:)): return workspace?.canPerformDividerAction(.swap) == true
        case #selector(balancePaneSizes(_:)): return workspace?.canPerformDividerAction(.balance) == true
        case #selector(enlargePane(_:)): return isActiveCommandPane && workspace?.canResizeActivePane(growing: true) == true
        case #selector(shrinkPane(_:)): return isActiveCommandPane && workspace?.canResizeActivePane(growing: false) == true
        case #selector(rotatePaneSplit(_:)): return workspace?.canPerformDividerAction(.rotate) == true
        case #selector(selectMatchingPaneItem(_:)):
            return isActiveCommandPane && hasFileCommandFocus && workspace?.canPerformDividerAction(.selectMatch) == true
        case #selector(toggleLinkedPaneNavigation(_:)): return workspace?.canPerformDividerAction(.link) == true
        case #selector(comparePaneGitCheckouts(_:)): return workspace?.canPerformDividerAction(.compareGit) == true
        case #selector(nextBrowserControl(_:)), #selector(previousBrowserControl(_:)): return hasFileCommandFocus && !isBrowserSuspended
        case #selector(pinCurrentFolder(_:)): return canPinCurrentFolder
        case #selector(toggleSelectedFolderPin(_:)): return selectedFolderURL != nil && pinsController.canEdit
        case #selector(removeSelectedPin(_:)), #selector(renameSelectedPin(_:)): return canManageSelectedPin
        case #selector(moveSelectedPinUp(_:)): return canMoveSelectedPinUp
        case #selector(moveSelectedPinDown(_:)): return canMoveSelectedPinDown
        case #selector(toggleInlinePreview(_:)): return workspace != nil && !isBrowserSuspended
        case #selector(showDownloadOptions(_:)): return cloudAvailabilityPresentation != nil
        case #selector(toggleSidebar(_:)): return canToggleSidebar
        case #selector(toggleEmptyNetworkStorage(_:)): return showsComputerVolumes && !isBrowserSuspended
        case #selector(chooseDirectFilter(_:)): return !isBrowserSuspended && !showsComputerVolumes
        case #selector(chooseFolderSearch(_:)):
            return !isReadOnlyFileSession && !isBrowserSuspended
                && (currentGoogleDriveTab?.canSearchNames ?? metadataSearch.canSearchFolder)
        case #selector(chooseThisMacSearch(_:)): return !isReadOnlyFileSession && !isBrowserSuspended
        case #selector(showMetadataSearch(_:)): return !isReadOnlyFileSession && !isBrowserSuspended
        case #selector(goBack(_:)): return tabs[activeIndex].canGoBack
        case #selector(newTab(_:)): return canOpenBrowserTab
        case #selector(duplicateCurrentTab(_:)): return canManageBrowserTabs && canDuplicateTab(id: activeID)
        case #selector(nextBrowserTab(_:)), #selector(previousBrowserTab(_:)): return canManageBrowserTabs && tabs.count > 1
        case #selector(reopenClosedTab(_:)): return canManageBrowserTabs && !closedTabs.isEmpty
        case #selector(moveCurrentTabLeft(_:)): return canManageBrowserTabs && activeIndex > 0
        case #selector(moveCurrentTabRight(_:)): return canManageBrowserTabs && activeIndex + 1 < tabs.count
        case #selector(goForward(_:)): return tabs[activeIndex].canGoForward
        case #selector(goUp(_:)): return location.parent != nil && !isAtSyncedDriveRoot && !(view.window?.firstResponder is NSTextView)
        case #selector(copyPath(_:)): return selectedItemCount > 0 || location.directoryURL != nil
        case #selector(copyFileURLs(_:)): return selectedItemCount > 0
        case #selector(pasteWithOptions(_:)):
            return canTransferIntoCurrentLocalFolder && recoverableFileOperations != nil
                && !(view.window?.firstResponder is NSTextView)
                && transferPasteboard.availableType(from: [.fileURL]) != nil
        case #selector(openSelection(_:)):
            return (showsComputerVolumes || !isLoading && !isBackgroundRefreshing)
                && selectedItemCount == 1 && !(view.window?.firstResponder is NSTextView)
        case #selector(showQuickLook(_:)): return canQuickLook
        case #selector(openWithSelection(_:)): return canOpenWithSelection
        case #selector(editTextInTraverse(_:)): return canEditTextInTraverse
        case #selector(shareSelection(_:)): return canShareSelection
        case #selector(sendViaAirDrop(_:)): return canSendViaAirDrop
        case #selector(newFolderWithSelection(_:)): return canStartSelectionGroup
        case #selector(createTextFile(_:)): return canCreateTextFile
        case #selector(createBlankDiskImage(_:)): return canCreateBlankDiskImage
        case #selector(createDiskImageWithSelectedFiles(_:)): return canCreateDiskImageWithSelectedFiles
        case #selector(copyPartitionToImage(_:)): return canCopyPartitionToImage
        case #selector(rebuildGUIDTableInNewImage(_:)): return canRebuildGUIDTableInNewImage
        case #selector(rebuildFATMirrorInNewImage(_:)): return canRebuildFATMirrorInImage
        case #selector(rebuildFAT32BootInNewImage(_:)): return canRebuildFAT32BootInImage
        case #selector(rebuildFAT32InformationInNewImage(_:)): return canRebuildFAT32InformationInImage
        case #selector(rebuildExFATBootInNewImage(_:)): return canRebuildExFATBootInImage
        case #selector(renameVolumeInNewImage(_:)): return canRenameVolumeInImage
        case #selector(rebuildAPFSHeaderInNewImage(_:)): return canRebuildAPFSHeaderInImage
        case #selector(rebuildHFSHeaderInNewImage(_:)): return canRebuildHFSHeaderInImage
        case #selector(rebuildExt4SuperblockInNewImage(_:)): return canRebuildExt4SuperblockInImage
        case #selector(growGUIDImageToNewFile(_:)): return canGrowGUIDImageToNewFile
        case #selector(shrinkGUIDImageToNewFile(_:)): return canShrinkGUIDImageToNewFile
        case #selector(shrinkFATVolumeToNewFile(_:)): return canShrinkFATVolumeToNewFile
        case #selector(shrinkExFATVolumeToNewFile(_:)): return canShrinkExFATVolumeToNewFile
        case #selector(growExFATVolumeToNewFile(_:)): return canGrowExFATVolumeToNewFile
        case #selector(resizeExt4VolumeToNewFile(_:)): return canResizeExt4VolumeToNewFile
        case #selector(growExt4PartitionToNewFile(_:)): return canGrowExt4PartitionToNewFile
        case #selector(shrinkExt4PartitionToNewFile(_:)): return canShrinkExt4PartitionToNewFile
        case #selector(growExFATPartitionToNewFile(_:)): return canGrowExFATPartitionToNewFile
        case #selector(shrinkExFATPartitionToNewFile(_:)): return canShrinkExFATPartitionToNewFile
        case #selector(growFATPartitionToNewFile(_:)): return canGrowFATPartitionToNewFile
        case #selector(shrinkFATPartitionToNewFile(_:)): return canShrinkFATPartitionToNewFile
        case #selector(growFATVolumeToNewFile(_:)): return canGrowFATVolumeToNewFile
        case #selector(changeGUIDImageSectorSize(_:)): return canChangeGUIDImageSectorSize
        case #selector(convertMBRImageToGUID(_:)): return canConvertMBRImageToGUID
        case #selector(convertGUIDImageToMBR(_:)): return canConvertGUIDImageToMBR
        case #selector(convertFixedVHDImage(_:)): return canConvertFixedVHDImage
        case #selector(convertVHDXToRawImage(_:)): return canConvertVHDXToRawImage
        case #selector(convertQCOW2Image(_:)): return canConvertQCOW2Image
        case #selector(convertRawImageToVHDX(_:)): return canConvertRawImageToVHDX
        case #selector(convertReadOnlyDMG(_:)): return canConvertReadOnlyDMG
        case #selector(wrapVolumeInGUIDImage(_:)): return canWrapVolumeInGUIDImage
        case #selector(renamePartitionInNewImage(_:)): return canRenamePartitionInImage
        case #selector(movePartitionInNewImage(_:)): return canMovePartitionInImage
        case #selector(addPartitionToImage(_:)): return canAddPartitionToImage
        case #selector(formatPartitionInNewImage(_:)): return canFormatPartitionInImage
        case #selector(formatVolumeInNewImage(_:)): return canFormatVolumeInImage
        case #selector(removePartitionInNewImage(_:)): return canRemovePartitionInImage
        case #selector(createFolder(_:)):
            if chosenICloudTextFolder != nil { return canRunICloudFolderAction(.createItem) }
            return canModifyCurrentFolder && location.directoryURL.map { !ordinaryOperationRequiresFinder([$0]) } == true
        case #selector(renameSelection(_:)):
            return !(view.window?.firstResponder is NSTextView) && (iCloudRenameItemSelection != nil || canRenameLocalSelection)
        case #selector(cutFileURLs(_:)):
            return canPrepareTransferClipboard && selectedItemCount > 0 && !(view.window?.firstResponder is NSTextView)
                && !ordinaryOperationRequiresFinder(selectedURLs)
        case #selector(trashSelection(_:)):
            return !isArchiveLocation && canTrashCurrentSelection && !(view.window?.firstResponder is NSTextView)
        case #selector(deleteSelectionPermanently(_:)):
            return !isArchiveLocation && canModifyCurrentFolder && !orderedSelectedURLs.isEmpty
                && !ordinaryOperationRequiresFinder(orderedSelectedURLs)
                && !(view.window?.firstResponder is NSTextView)
        case #selector(pasteFileURLs(_:)):
            if chosenICloudTextFolder != nil { return canPasteLocalCopiesIntoICloud }
            return canTransferIntoCurrentLocalFolder && transferPasteboard.availableType(from: [.fileURL]) != nil
        case #selector(moveCopiedFiles(_:)):
            return canTransferIntoCurrentLocalFolder && !(view.window?.firstResponder is NSTextView)
                && transferPasteboard.availableType(from: [.fileURL]) != nil
        case #selector(undoFileOperation(_:)): return canUndoFileOperation
        case #selector(showOperationRecovery(_:)): return !isReadOnlyFileSession && recoverableFileOperations != nil
        case #selector(reviewSelectedRecoveryFolder(_:)): return canReviewSelectedRecoveryFolder
        case #selector(showOwnedTrash(_:)): return canShowOwnedTrash
        case #selector(showFileOperationDetails(_:)): return (workspace?.operationBrowser ?? self).displayedOperationPresentation != nil
        case #selector(showTransferQueue(_:)): return operationCoordinator.transfers.canInspect
        case #selector(showLastOperationResult(_:)): return canInspectLastOperationResult
        case #selector(continueRemainingTransfer(_:)): return canContinueRemainingTransfer
        case #selector(cancelFileOperation(_:)):
            if let active = operationCoordinator.transfers.state.active { return !active.stopRequested }
            let owner = workspace?.operationBrowser ?? self
            return owner.operationTask != nil && !owner.operationStopRequested
        case #selector(pasteIntoSelection(_:)):
            return canAdmitTransfer && selectedFolderURL.map { !ordinaryOperationRequiresFinder([$0]) } == true
                && transferPasteboard.availableType(from: [.fileURL]) != nil
        case #selector(openSelectionInNewTab(_:)): return canOpenSelectionInNewTab
        case #selector(openContainingFolder(_:)):
            return canOpenContainingFolder
        case #selector(showProperties(_:)), #selector(revealInFinder(_:)):
            return selectedItemCount > 0 || location.directoryURL != nil
        case #selector(focusFilter(_:)): return folderFilter.displaysSearch || (!showsComputerVolumes && !metadataSearch.isShowingResults)
        case #selector(changeSort(_:)), #selector(toggleAscending(_:)): return !showsComputerVolumes
        default: return true
        }
    }
}

extension BrowserViewController: NSTextFieldDelegate, NSSearchFieldDelegate {
    @objc func clearEmptyFolderFilter(_ sender: NSSearchField) {
        if isRemoteLocation {
            guard folderFilter.permitsEmptyFilterAction(sender) else { return }; setRemoteLoadedQuery(""); return
        }
        if isArchiveLocation {
            guard folderFilter.permitsEmptyFilterAction(sender) else { return }
            currentArchive?.setQuery(""); filterField.stringValue = ""; return
        }
        guard folderFilter.permitsEmptyFilterAction(sender), !tabs[activeIndex].filter.isEmpty else { return }
        saveViewState()
        tabs[activeIndex].filter = ""
        folderFilter.synchronize()
        recordBrowserSession()
        requestOrdering()
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        if !isRemoteLocation, notification.object as? NSTextField === pathField, let editor = pathField.currentEditor() as? NSTextView {
            addressCompletion.beganEditing(editor)
        }
        if notification.object as? NSSearchField === folderFilter.displayedField { folderFilter.beganEditing(notification) }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === pathField {
            if isArchiveLocation { currentArchive?.cancelAddressNavigation() }
            else if !isRemoteLocation { addressCompletion.changed() }
            return
        }
        if isRemoteLocation, notification.object as? NSSearchField === filterField {
            guard folderFilter.permitsTextChange(notification) else { return }
            setRemoteLoadedQuery(filterField.stringValue); return
        }
        if isArchiveLocation, notification.object as? NSSearchField === filterField {
            guard folderFilter.permitsTextChange(notification) else { return }
            currentArchive?.setQuery(filterField.stringValue); return
        }
        if folderFilter.displaysSearch, notification.object as? NSSearchField === folderFilter.displayedField {
            folderFilter.synchronize()
            if metadataSearch.queryField.stringValue.isEmpty { consumePendingDirectoryRefresh() }
            return // Draft text only; never auto-submit a broader search.
        }
        guard !metadataSearch.isShowingResults, notification.object as? NSSearchField === filterField,
              folderFilter.permitsTextChange(notification) else { return }
        guard tabs[activeIndex].filter != filterField.stringValue else { folderFilter.synchronize(); return }
        saveViewState()
        tabs[activeIndex].filter = filterField.stringValue
        folderFilter.synchronize()
        recordBrowserSession()
        requestOrdering()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSTextField === pathField {
            addressCompletion.endedEditing()
            let movement = notification.userInfo?["NSTextMovement"] as? Int
            if !pathField.isHidden, movement != NSTextMovement.return.rawValue {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.pathField.isHidden,
                          let window = self.view.window, window.isKeyWindow else { return }
                    if window.firstResponder !== self.pathField
                        && window.firstResponder !== self.pathField.currentEditor() {
                        self.cancelLocationEditing(restoringFocus: false)
                    }
                }
            }
        }
        if notification.object as? NSSearchField === folderFilter.displayedField { folderFilter.endedEditing(notification) }
        recordBrowserSession()
        consumePendingDirectoryRefresh()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === pathField && addressCompletion.handle(commandSelector, editor: textView) { return true }
        if (control === filterField && (commandSelector == #selector(NSResponder.moveDown(_:))
            || commandSelector == #selector(NSResponder.insertNewline(_:))))
            || (control === metadataSearch.queryField && commandSelector == #selector(NSResponder.moveDown(_:))) {
            folderFilter.dismiss()
            focusBrowserContent()
            if activeFileView === table, table.numberOfRows > 0, table.selectedRowIndexes.isEmpty {
                table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                table.scrollRowToVisible(0)
            } else if usesFileIcons, let first = displayedEntries.first, iconBrowser.selectedURLs.isEmpty {
                iconBrowser.setSelection([first.url])
                iconBrowser.reveal(first.url)
                fileSelectionDidChange()
            } else if usesMillerColumns, let first = displayedEntries.first, columnBrowser.selectedURLs.isEmpty {
                columnBrowser.setSelection([first.url])
                columnBrowser.reveal(first.url)
                fileSelectionDidChange()
            } else if let remoteTable = activeFileView as? RemoteFileTableView,
                      remoteTable.numberOfRows > 0, remoteTable.selectedRowIndexes.isEmpty {
                remoteTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                remoteTable.scrollRowToVisible(0)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if control === pathField {
                cancelLocationEditing()
                return true
            } else if control === filterField {
                filterField.stringValue = ""
                if isRemoteLocation {
                    setRemoteLoadedQuery("")
                    folderFilter.dismiss()
                    focusBrowserContent()
                    return true
                }
                if isArchiveLocation {
                    currentArchive?.setQuery("")
                    folderFilter.dismiss()
                    focusBrowserContent()
                    return true
                }
                tabs[activeIndex].filter = ""
                folderFilter.synchronize()
                folderFilter.dismiss()
                recordBrowserSession()
                requestOrdering()
            } else if control === metadataSearch.queryField {
                metadataSearch.cancel()
                folderFilter.dismiss()
            }
            focusBrowserContent()
            return true
        }
        return false
    }
}
