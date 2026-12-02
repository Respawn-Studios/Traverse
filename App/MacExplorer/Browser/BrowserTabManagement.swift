import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

/// Closed-tab history is deliberately session-only. It holds current view
/// state, never grants access and never revives a prepared file operation.
struct ClosedBrowserTab {
    let id = UUID()
    let location: BrowserLocation
    let state: NavigationState
    let sort: DirectorySort
    let filter: String
    let presentationMode: DirectoryViewMode?
    let folderViewResolved: Bool
    let connectionBookmark: WorkspaceConnectionBookmark?
    let archiveState: ArchiveBrowseState?
    let syncedVisit: SavedSyncedCloudVisit?
    let syncedDriveState: BrowserTab.SyncedDriveState?

    init(_ tab: BrowserTab, syncedVisit: SavedSyncedCloudVisit? = nil) {
        location = tab.location; state = tab.state; sort = tab.sort; filter = tab.filter
        presentationMode = tab.presentationMode; folderViewResolved = tab.folderViewResolved
        connectionBookmark = tab.connectionBookmark
        archiveState = tab.archiveState
        self.syncedVisit = syncedVisit
        syncedDriveState = tab.syncedDriveState
    }

    func restored() -> BrowserTab {
        var tab = (try? connectionBookmark?.disconnectedTab()) ?? BrowserTab(location: location)
        tab.state = state; tab.sort = sort; tab.filter = filter
        tab.archiveState = archiveState
        if folderViewResolved { tab.resolveFolderView(mode: presentationMode) }
        tab.syncedDriveState = syncedDriveState
        if syncedVisit == nil { tab.showSavedDrivePlaceholder() }
        return tab
    }
}

@MainActor
extension BrowserViewController {
    var canOpenBrowserTab: Bool {
        !isBrowserSuspended && view.window?.attachedSheet == nil
    }

    private var canFinishTabManagement: Bool {
        canOpenBrowserTab && !hasExclusiveBrowserOperation && cutPreparationTask == nil
    }

    var canManageBrowserTabs: Bool {
        canFinishTabManagement && (hasFileCommandFocus || tabStrip.ownsManagementMenuContext)
    }

    func canDuplicateTab(id: UUID) -> Bool {
        guard let source = tabs.first(where: { $0.id == id }) else { return false }
        if !source.location.isRemote || source.connectionBookmark != nil { return true }
        return id == activeID && (currentGoogleDriveTab?.canOpenCurrentFolderInNewTab == true
            || currentOneDriveTab?.canOpenCurrentFolderInNewTab == true
            || currentDropboxTab?.canOpenCurrentFolderInNewTab == true
            || currentWebDAVTab?.canOpenCurrentFolderInNewTab == true
            || currentSeafileTab?.canOpenCurrentFolderInNewTab == true
            || currentS3BucketTab?.canOpenCurrentFolderInNewTab == true)
    }

    @discardableResult func openCurrentCloudFolderInNewTab() -> Bool {
        if let drive = currentGoogleDriveTab { return drive.openCurrentFolderInNewTab() }
        if let drive = currentOneDriveTab { return drive.openCurrentFolderInNewTab() }
        if let drive = currentDropboxTab { return drive.openCurrentFolderInNewTab() }
        if let drive = currentWebDAVTab { return drive.openCurrentFolderInNewTab() }
        if let drive = currentSeafileTab { return drive.openCurrentFolderInNewTab() }
        if let drive = currentS3BucketTab { return drive.openCurrentFolderInNewTab() }
        return false
    }

    func rememberClosedTab(_ tab: BrowserTab, syncedVisit: SavedSyncedCloudVisit?) {
        closedTabs.append(ClosedBrowserTab(tab, syncedVisit: syncedVisit))
        if closedTabs.count > 10 { closedTabs.removeFirst(closedTabs.count - 10) }
    }

    func duplicateTab(id: UUID) {
        guard canManageBrowserTabs, canDuplicateTab(id: id), let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        if tabs[index].location.isRemote, tabs[index].connectionBookmark == nil {
            openCurrentCloudFolderInNewTab()
            return
        }
        saveViewState()
        let source = tabs[index]
        let saved = savedSyncedCloudVisits[id].flatMap { source.location.directoryURL == $0.observation.url ? $0 : nil }
        let duplicate = ClosedBrowserTab(source, syncedVisit: saved).restored()
        if let saved {
            reopenSyncedCloudVisit(saved, in: duplicate.id, whileCurrent: { browser in
                browser.canFinishTabManagement && browser.tabs.contains { $0.id == id && $0.historyEntryID == source.historyEntryID }
                    && browser.savedSyncedCloudVisits[id]?.observation == saved.observation
            }) { browser, visit in
                guard let visit, let index = browser.tabs.firstIndex(where: { $0.id == id }) else { return }
                browser.insertRestoredTab(duplicate, at: index + 1, cloudVisit: visit)
            }
            return
        }
        insertRestoredTab(duplicate, at: index + 1)
    }

    @objc func duplicateCurrentTab(_ sender: Any?) { duplicateTab(id: activeID) }

    @objc func reopenClosedTab(_ sender: Any? = nil) {
        guard canManageBrowserTabs, let closed = closedTabs.last else { return }
        let tab = closed.restored()
        if let saved = closed.syncedVisit {
            reopenSyncedCloudVisit(saved, in: tab.id, whileCurrent: { browser in
                browser.canFinishTabManagement && browser.closedTabs.last?.id == closed.id
            }) { browser, visit in
                guard let visit else { return }
                browser.closedTabs.removeLast()
                browser.insertRestoredTab(tab, at: browser.activeIndex + 1, cloudVisit: visit)
            }
            return
        }
        closedTabs.removeLast()
        insertRestoredTab(tab, at: activeIndex + 1)
    }

    func insertRestoredTab(_ tab: BrowserTab, at index: Int, cloudVisit: BrowserCloudFolderVisit? = nil) {
        saveViewState()
        tabs.insert(tab, at: index)
        activeID = tab.id
        if let cloudVisit {
            clearCloudFolderVisit()
            installCloudFolderVisit(cloudVisit)
        }
        loadLocation(animatingTab: true)
        focusBrowserContent()
    }

    func tabAfterRemovingActiveTab(preferred: UUID, at index: Int) -> UUID {
        if tabs.contains(where: { $0.id == preferred }), savedSyncedCloudVisits[preferred] == nil { return preferred }
        if let tab = tabs.first(where: { savedSyncedCloudVisits[$0.id] == nil }) { return tab.id }
        let placeholder = BrowserTab(location: .computer)
        tabs.insert(placeholder, at: min(index, tabs.count))
        return placeholder.id
    }

    func moveTab(id: UUID, before beforeID: UUID?) {
        guard canManageBrowserTabs, id != beforeID,
              let sourceIndex = tabs.firstIndex(where: { $0.id == id }),
              beforeID == nil || tabs.contains(where: { $0.id == beforeID }) else { return }
        // Reordering does not change the active identity/visit, restart a
        // listing or invalidate the origin of any unrelated read.
        saveViewState()
        let tab = tabs.remove(at: sourceIndex)
        let destination = beforeID.flatMap { target in tabs.firstIndex { $0.id == target } } ?? tabs.count
        tabs.insert(tab, at: destination)
        tabStrip.update(tabs: tabs, activeID: activeID)
        recordBrowserSession()
    }

    @objc func moveCurrentTabLeft(_ sender: Any?) {
        guard activeIndex > 0 else { return }
        moveTab(id: activeID, before: tabs[activeIndex - 1].id)
    }

    @objc func moveCurrentTabRight(_ sender: Any?) {
        let index = activeIndex
        guard index + 1 < tabs.count else { return }
        moveTab(id: activeID, before: index + 2 < tabs.count ? tabs[index + 2].id : nil)
    }
}
