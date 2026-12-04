import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

struct BrowserSyncedCloudLocation {
    enum Binding: Equatable {
        case selected(UUID, CloudFolderObservation, admitsICloudActions: Bool)
        case systemICloud(CloudFolderObservation)
        case remembered(CloudFolderObservation.RememberedRoot)
    }
    let drive: MacSyncedCloudDrive
    let selection: FolderAccessSelection
    var name: String
    let binding: Binding
    var savedWorkspaceReference: WorkspaceSyncedDriveReference? = nil

    var workspaceReference: WorkspaceSyncedDriveReference? {
        if case .remembered(let root) = binding { return SyncedDriveShortcut.workspaceReference(selection.id, root: root) }
        return savedWorkspaceReference
    }

    var allowsICloudFolderCommands: Bool {
        switch binding {
        case .selected(_, _, let admits): return admits
        case .systemICloud: return false
        case .remembered: return drive == .iCloud
        }
    }

    var usesSystemICloudLocation: Bool {
        if case .systemICloud = binding { return true }
        return false
    }

    func matches(_ other: Self) -> Bool {
        selection.id == other.selection.id && selection.url == other.selection.url && binding == other.binding
            && drive == other.drive && name == other.name && savedWorkspaceReference == other.savedWorkspaceReference
    }
}

/// Session history retains identity observations. Access is acquired again
/// from the current connection before opening an inactive or closed tab.
struct SavedSyncedCloudVisit {
    let observation: CloudFolderObservation
    let iCloudFolder: ICloudTextCopyFolder?
}

extension BrowserLocation {
    var isLiveCloudStorageRoute: Bool {
        switch self {
        case .webDAV, .dropbox, .oneDrive, .seafile, .s3Bucket, .kDriveAPI, .pCloudAPI, .koofrAPI: true
        default: false
        }
    }

    func sharesCloudConnection(with visit: Self) -> Bool {
        switch (self, visit) {
        case (.webDAV(let root), .webDAV(let folder)):
            root.provider == folder.provider && root.connectionID == folder.connectionID
        case (.dropbox(let root), .dropbox(let folder)): root.connectionID == folder.connectionID
        case (.oneDrive(let root), .oneDrive(let folder)): root.connectionID == folder.connectionID
        case (.seafile(let root), .seafile(let folder)): root.connectionID == folder.connectionID
        case (.s3Bucket(let root), .s3Bucket(let folder)): root.connectionID == folder.connectionID
        case (.kDriveAPI(let root), .kDriveAPI(let folder)): root.connectionID == folder.connectionID
        case (.pCloudAPI(let root), .pCloudAPI(let folder)): root.connectionID == folder.connectionID
        case (.koofrAPI(let root), .koofrAPI(let folder)): root.connectionID == folder.connectionID
        default: false
        }
    }
}

@MainActor extension BrowserViewController {
    private var cloudStoragePanes: [BrowserViewController] {
        workspace.map { workspace in workspace.layout.paneIDs.compactMap { workspace.browsers[$0] } } ?? [self]
    }

    private var availableSyncedDrives: [BrowserSyncedCloudLocation] {
        var roots = Set<URL>()
        let selected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.syncedCloudLocations.values.filter {
                let accessible = $0.usesSystemICloudLocation ? TraverseAccessPolicy.current == .localUser
                    : pane.folderAccess.hasGrantedSelection($0.selection)
                return accessible && roots.insert($0.selection.url).inserted
            }
        }
        let remembered = folderAccess.savedSyncedDriveReferences.compactMap { reference -> BrowserSyncedCloudLocation? in
            guard case .resolvedUnverified = reference.state, let url = reference.url, let shortcut = reference.syncedDrive,
                  roots.insert(url).inserted else { return nil }
            let selection = FolderAccessSelection(id: reference.id, url: url)
            guard folderAccess.hasGrantedSelection(selection) else { return nil }
            return .init(drive: shortcut.drive, selection: selection, name: shortcut.displayName, binding: .remembered(shortcut.root))
        }
        return (selected + remembered).sorted {
            if $0.name == $1.name { return $0.selection.url.path < $1.selection.url.path }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func registerSyncedCloudDrive(_ drive: MacSyncedCloudDrive, in home: URL, choice: FolderAccessChoice, folder: CloudFolderObservation,
                                  writableICloudFolder: BrowserICloudTextFolder?) -> Bool {
        let root = choice.selection.url
        guard drive.acceptsRoot(root, in: home), root == folder.url, root == folder.rootURL,
              folderAccess.hasGrantedSelection(choice.selection) else { return false }
        for pane in cloudStoragePanes { pane.syncedCloudLocations.removeValue(forKey: root) }
        syncedCloudLocations[root] = BrowserSyncedCloudLocation(drive: drive, selection: choice.selection,
            name: choice.cloudFolderNickname ?? drive.name,
            binding: .selected(UUID(), folder, admitsICloudActions: drive == .iCloud && writableICloudFolder != nil))
        refreshCloudStorageLocations()
        return true
    }

    func focusOnlySyncedCloudDrive(_ drive: MacSyncedCloudDrive) -> Bool {
        let matches = availableSyncedDrives.filter { $0.drive == drive }
        guard matches.count == 1, let location = matches.first else { return false }
        return focusCloudStorageLocation(.directory(location.selection.url))
    }

    /// Check the Mac's usual iCloud Drive location only after an explicit
    /// Open Drive. This visit uses ordinary macOS access and creates no grant.
    @discardableResult func openSystemICloudDrive(in home: URL, setup: NetworkConnectionSetup? = nil,
        onUnavailable: @escaping @MainActor () -> Void) -> Bool {
        guard TraverseAccessPolicy.current == .localUser, canOpenCloudFolder, setup?.isCurrent(in: self) != false,
              let window = viewIfLoaded?.window, window.isKeyWindow || isControlledVerification else { return false }
        let drive = MacSyncedCloudDrive.iCloud, root = drive.pickerDirectory(in: home)
        guard drive.acceptsRoot(root, in: home) else { return false }
        let request = UUID(), tab = activeID, visit = sessionID
        cancelCloudFolderNavigation()
        let task = Task { [weak self, weak window] in
            guard let self, let window else { return }
            defer { if self.cloudFolderNavigation?.id == request { self.cloudFolderNavigation = nil } }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.canOpenCloudFolder && self.cloudFolderNavigation?.id == request
                    && self.activeID == tab && self.sessionID == visit && self.viewIfLoaded?.window === window
                    && (window.isKeyWindow || self.isControlledVerification) && setup?.isCurrent(in: self) != false
            }
            guard isCurrent() else { return }
            do {
                let access = await self.accessLifetime(for: [root])
                guard isCurrent() else { return }
                let observation = try await self.fileSystem.observeChosenCloudFolder(root, retaining: access)
                guard isCurrent(), observation.rootURL == root, observation.url == root else { return }
                if self.focusOnlySyncedCloudDrive(drive) { return }
                self.syncedCloudLocations[root] = .init(drive: drive, selection: .init(id: UUID(), url: root),
                    name: drive.name, binding: .systemICloud(observation))
                self.navigate(to: .directory(root), fromCloudChooser: true, cloudFolderObservation: observation,
                    cloudFolderNickname: drive.name)
                self.refreshCloudStorageLocations()
                self.focusBrowserContent()
            } catch {
                if isCurrent() { onUnavailable() }
            }
        }
        cloudFolderNavigation = (request, task)
        return true
    }

    func isSyncedCloudLocation(_ url: URL) -> Bool {
        syncedCloudConnection(at: url) != nil
    }

    func syncedCloudConnection(at url: URL) -> BrowserSyncedCloudLocation? {
        availableSyncedDrives.first { $0.selection.url == url }
    }

    var currentSyncedDrive: (connection: BrowserSyncedCloudLocation, folder: CloudFolderObservation)? {
        guard let visit = cloudAvailabilityFolder, visit.tab == activeID, visit.url == location.directoryURL,
              let folder = visit.observation else { return nil }
        let registered = syncedCloudConnection(at: folder.rootURL)
        if case .browsing(let reference?, _) = tabs[activeIndex].syncedDriveState, registered?.workspaceReference != reference {
            guard let saved = syncedDriveForWorkspace(reference), saved.selection.url == folder.rootURL else { return nil }
            return (saved, folder)
        }
        guard let connection = registered else { return nil }
        return (connection, folder)
    }

    var isAtSyncedDriveRoot: Bool {
        guard let currentSyncedDrive else { return false }
        return currentSyncedDrive.folder.url == currentSyncedDrive.folder.rootURL
    }

    func updateSyncedDriveBreadcrumbs() -> Bool {
        guard let drive = currentSyncedDrive else { return false }
        var url = drive.folder.rootURL
        breadcrumbLocations = []
        let relative = drive.folder.url.pathComponents.dropFirst(url.pathComponents.count)
        let items = ([drive.connection.name] + relative).enumerated().map { index, title in
            let item = NSPathControlItem()
            item.title = title
            if index == 0 { item.image = BrowserProviderMark.synced(drive.connection.drive).image(maximumSize: 15) }
            else { url.appendPathComponent(title, isDirectory: true) }
            breadcrumbLocations.append(.directory(url))
            return item
        }
        pathControl.setBreadcrumbs(items: items, locations: breadcrumbLocations)
        pathControl.placeholderString = nil
        pathControl.toolTip = items.map(\.title).joined(separator: " › ")
        return true
    }

    private enum SyncedDriveDestination { case currentTab, newTab, finder }

    private func openSyncedCloudLocation(_ connection: BrowserSyncedCloudLocation, destination: SyncedDriveDestination = .currentTab,
                                         restoring reference: WorkspaceSyncedDriveReference? = nil) -> Bool {
        guard canCheckCloudFolder, reference != nil || isActiveCommandPane,
              destination != .newTab || canOpenBrowserTab, let window = viewIfLoaded?.window,
              destination != .finder || window.isKeyWindow || isControlledVerification else { return false }
        let root = connection.selection.url, request = UUID(), tab = activeID, visit = sessionID
        cancelCloudFolderNavigation()
        let task = Task { [weak self, weak window] in
            guard let self, let window else { return }
            defer {
                if self.cloudFolderNavigation?.id == request {
                    self.cloudFolderNavigation = nil
                    if reference != nil { self.updateLocalStatusContext() }
                }
            }
            @MainActor func isCurrent() -> Bool {
                guard !Task.isCancelled, self.canCheckCloudFolder, self.cloudFolderNavigation?.id == request,
                      self.viewIfLoaded?.window === window, self.activeID == tab, self.sessionID == visit else { return false }
                if let reference {
                    return self.location == .computer && self.tabs[self.activeIndex].syncedDriveState == .restoring(reference)
                        && self.syncedDriveForWorkspace(reference)?.matches(connection) == true
                }
                return self.isActiveCommandPane && (destination != .newTab || self.canOpenBrowserTab)
                    && (destination != .finder || window.isKeyWindow || self.isControlledVerification)
                    && self.availableSyncedDrives.contains { $0.matches(connection) }
            }
            do {
                let access = await self.accessLifetime(for: [root])
                guard isCurrent() else { return }
                let observation: CloudFolderObservation
                switch connection.binding {
                case .selected(_, let selected, _), .systemICloud(let selected):
                    try await self.fileSystem.revalidateChosenCloudFolder(selected, retaining: access)
                    observation = selected
                case .remembered(let remembered):
                    observation = try await self.fileSystem.observeRememberedCloudRoot(root, matching: remembered, retaining: access)
                }
                guard isCurrent() else { return }
                if destination == .finder {
                    self.revealInFinder(urls: [observation.rootURL])
                    return
                }
                var iCloud: BrowserICloudTextFolder?
                if reference == nil, connection.allowsICloudFolderCommands, ApplicationLocalTextEditors.iCloudFolderCommandsAvailable,
                   let engine = self.recoverableFileOperations {
                    if let target = try? await engine.observeICloudTextCopyFolder(root, retaining: access),
                       engine === self.recoverableFileOperations {
                        iCloud = .init(folder: target, access: access)
                    }
                    guard isCurrent() else { return }
                    try await self.fileSystem.revalidateChosenCloudFolder(observation, retaining: access)
                }
                guard isCurrent() else { return }
                if let reference {
                    guard self.tabs[self.activeIndex].replaceSavedDrivePlaceholder(at: root, matching: reference,
                                                                                   provider: connection.drive) else { return }
                    self.installCloudFolderVisit(.init(tab: tab, url: root, observation: observation, iCloudTextFolder: nil), syncedDrive: connection)
                    self.loadLocation()
                } else if destination == .newTab {
                    self.openNewTab(at: .directory(root), chosenCloudFolder: observation,
                        iCloudTextFolder: iCloud, cloudDriveName: connection.name)
                } else {
                    self.navigate(to: .directory(root), fromCloudChooser: true, cloudFolderObservation: observation,
                                  iCloudTextFolder: iCloud, cloudFolderNickname: connection.name)
                    self.focusBrowserContent()
                }
            } catch {
                guard isCurrent() else { return }
                if connection.usesSystemICloudLocation {
                    for pane in self.cloudStoragePanes where pane.syncedCloudLocations[root]?.matches(connection) == true {
                        pane.syncedCloudLocations.removeValue(forKey: root)
                    }
                    self.refreshCloudStorageLocations()
                    self.status.stringValue = "iCloud Drive changed or is unavailable. Open it again to check its current location."
                } else {
                    self.status.stringValue = "The drive changed or is unavailable. Use Add Network Connection to choose it again."
                }
            }
        }
        cloudFolderNavigation = (request, task)
        return true
    }

    func restoreWorkspaceSyncedDriveIfNeeded() {
        guard case .restoring(let reference) = tabs[activeIndex].syncedDriveState else { return }
        if let connection = syncedDriveForWorkspace(reference) {
            _ = openSyncedCloudLocation(connection, restoring: reference)
        }
        updateLocalStatusContext()
    }

    private func savedDriveRecord(_ reference: WorkspaceSyncedDriveReference) -> (FolderAccessRestoreResult, SyncedDriveShortcut)? {
        guard let saved = folderAccess.savedSyncedDriveReferences.first(where: { $0.id == reference.bookmarkID }),
              let shortcut = saved.syncedDrive,
              SyncedDriveShortcut.workspaceReference(saved.id, root: shortcut.root) == reference else { return nil }
        return (saved, shortcut)
    }

    func savedDriveStatus(_ reference: WorkspaceSyncedDriveReference) -> (message: String, action: StatusContextAction?) {
        if cloudFolderNavigation != nil { return ("Checking saved drive…", nil) }
        let name = savedDriveRecord(reference)?.1.displayName
        let message = name.map { "Saved drive unavailable · " + $0 } ?? "Saved drive unavailable"
        guard canOpenCloudFolder else { return (message, nil) }
        let action = currentStatusAction(title: "Try Again", description: "Check the access and location of the saved cloud drive") {
            $0.retryWorkspaceSyncedDrive(reference)
        }
        return (message, action)
    }

    func retryWorkspaceSyncedDrive(_ reference: WorkspaceSyncedDriveReference) {
        guard canOpenCloudFolder, location == .computer, cloudFolderNavigation == nil,
              tabs[activeIndex].syncedDriveState == .restoring(reference), let window = viewIfLoaded?.window else { return }
        let request = UUID(), tab = activeID, visit = sessionID
        let task = Task { [weak self, weak window] in
            guard let self else { return }
            defer {
                if self.cloudFolderNavigation?.id == request {
                    self.cloudFolderNavigation = nil
                    self.updateLocalStatusContext()
                }
            }
            await self.refreshRememberedFolderReferences()
            guard let window, !Task.isCancelled, self.canOpenCloudFolder, self.cloudFolderNavigation?.id == request,
                  self.viewIfLoaded?.window === window, self.activeID == tab, self.sessionID == visit,
                  self.tabs[self.activeIndex].syncedDriveState == .restoring(reference) else { return }
            self.cloudFolderNavigation = nil
            self.restoreWorkspaceSyncedDriveIfNeeded()
        }
        cloudFolderNavigation = (request, task)
        updateLocalStatusContext()
    }

    private func syncedDriveForWorkspace(_ reference: WorkspaceSyncedDriveReference) -> BrowserSyncedCloudLocation? {
        guard let (saved, shortcut) = savedDriveRecord(reference), case .resolvedUnverified = saved.state,
              let url = saved.url else { return nil }
        let selection = FolderAccessSelection(id: saved.id, url: url)
        guard folderAccess.hasGrantedSelection(selection) else { return nil }
        return .init(drive: shortcut.drive, selection: selection, name: shortcut.displayName, binding: .remembered(shortcut.root))
    }

    /// Retain only explicit named-drive visits while the user is in another tab.
    /// Reactivation checks the recorded folder and the drive that owns it.
    func restoreSyncedCloudTab(_ id: UUID, completion: (@MainActor (BrowserCloudFolderVisit?) -> Void)? = nil) -> Bool {
        guard let saved = savedSyncedCloudVisits[id],
              let target = tabs.first(where: { $0.id == id }), target.location.directoryURL == saved.observation.url else { return false }
        reopenSyncedCloudVisit(saved, in: id, whileCurrent: { browser in
            browser.tabs.contains { $0.id == id && $0.historyEntryID == target.historyEntryID }
                && browser.savedSyncedCloudVisits[id]?.observation == saved.observation
        }) { browser, visit in
            if let completion { completion(visit) }
            else if let visit { browser.activateTab(id, chosenCloudVisit: visit) }
        }
        return true
    }

    func reopenSyncedCloudVisit(_ saved: SavedSyncedCloudVisit, in tab: UUID, allowingInactivePane: Bool = false,
                               whileCurrent: @escaping @MainActor (BrowserViewController) -> Bool,
                               then: @escaping @MainActor (BrowserViewController, BrowserCloudFolderVisit?) -> Void) {
        let observation = saved.observation
        cancelCloudFolderNavigation()
        guard canCheckCloudFolder, allowingInactivePane || isActiveCommandPane, let window = viewIfLoaded?.window,
              let connection = syncedCloudConnection(at: observation.rootURL) else {
            if whileCurrent(self) { then(self, nil) }
            status.stringValue = "The drive is unavailable. Use Add Network Connection to choose it again."
            return
        }
        let request = UUID(), origin = activeID, generation = sessionID
        let task = Task { [weak self, weak window] in
            guard let self, let window else { return }
            defer { if self.cloudFolderNavigation?.id == request { self.cloudFolderNavigation = nil } }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.canCheckCloudFolder && (allowingInactivePane || self.isActiveCommandPane)
                    && self.cloudFolderNavigation?.id == request
                    && self.viewIfLoaded?.window === window && self.activeID == origin && self.sessionID == generation
                    && whileCurrent(self)
                    && self.availableSyncedDrives.contains { $0.matches(connection) }
            }
            do {
                let access = await self.accessLifetime(for: [observation.rootURL, observation.url])
                guard isCurrent() else { return }
                var iCloud: BrowserICloudTextFolder?
                if let iCloudFolder = saved.iCloudFolder, connection.allowsICloudFolderCommands,
                   ApplicationLocalTextEditors.iCloudFolderCommandsAvailable, let engine = self.recoverableFileOperations {
                    let checked: Void? = try? await engine.revalidateICloudTextCopyFolder(iCloudFolder, retaining: access)
                    if checked != nil, engine === self.recoverableFileOperations {
                        iCloud = .init(folder: iCloudFolder, access: access)
                    }
                    guard isCurrent() else { return }
                }
                try await self.fileSystem.revalidateChosenCloudFolder(observation, retaining: access)
                guard isCurrent() else { return }
                then(self, .init(tab: tab, url: observation.url, observation: observation, iCloudTextFolder: iCloud))
            } catch {
                if isCurrent() {
                    then(self, nil)
                    self.status.stringValue = "The drive changed or is unavailable. Use Add Network Connection to choose it again."
                }
            }
        }
        cloudFolderNavigation = (request, task)
    }

    private func activeCloudStorageRoot(for tab: BrowserTab) -> BrowserLocation? {
        if let owner = webDAVTabs[tab.id], owner.isConnected { return .webDAV(owner.root) }
        if let owner = dropboxTabs[tab.id], owner.isConnected { return .dropbox(owner.root) }
        if let owner = oneDriveTabs[tab.id], owner.isConnected { return .oneDrive(owner.root) }
        if let owner = seafileTabs[tab.id], owner.isConnected { return .seafile(owner.root) }
        if let owner = s3BucketTabs[tab.id], owner.isConnected { return .s3Bucket(owner.root) }
        if let owner = kDriveAPITabs[tab.id], owner.isConnected { return .kDriveAPI(owner.root) }
        if let owner = pCloudAPITabs[tab.id], owner.isConnected { return .pCloudAPI(owner.root) }
        if let owner = koofrAPITabs[tab.id], owner.isConnected { return .koofrAPI(owner.root) }
        return nil
    }

    func cloudConnectionDetails(for tab: BrowserTab) -> [String] {
        let root: BrowserLocation
        let account: String?
        let server: String?
        if case .googleDrive(let folder) = tab.location, let owner = googleDriveTabs[tab.id], owner.isConnected,
           owner.root.browserID == folder.browserID {
            root = .googleDrive(owner.root)
            account = owner.page?.accountDisplayName
            server = nil
        } else if let current = activeCloudStorageRoot(for: tab), current.sharesCloudConnection(with: tab.location) {
            root = current
            account = oneDriveTabs[tab.id]?.page?.accountDisplayName ?? dropboxTabs[tab.id]?.page?.accountDisplayName
                ?? seafileTabs[tab.id]?.reconnectIdentity.accountLabel ?? kDriveAPITabs[tab.id]?.accountLabel
                ?? koofrAPITabs[tab.id]?.page?.accountDisplayName
            server = webDAVTabs[tab.id]?.serverName ?? seafileTabs[tab.id]?.serverName ?? s3BucketTabs[tab.id]?.serverName
        } else { return [] }
        var context: [String] = []
        if let name = tab.connectionName(for: root), name != tab.displayName, name != account { context.append(name) }
        if let account, account != tab.displayName { context.append("Connected as \(account)") }
        if let server, server != tab.displayName { context.append(server) }
        return context
    }

    func savedOneDriveTab(id: UUID) -> OneDriveTabController? {
        let connected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { pane.oneDriveTabs[$0.id] }.filter { $0.isConnected && $0.savedConnectionID == id }
        }
        return connected.first { $0.root.isRoot } ?? connected.first
    }

    func savedDropboxTab(for shortcut: DropboxSavedConnection.SavedShortcut) -> DropboxTabController? {
        let connected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { pane.dropboxTabs[$0.id] }.filter { $0.isConnected && $0.savedShortcut == shortcut }
        }
        return connected.first { $0.root.isRoot } ?? connected.first
    }

    func savedWebDAVTab(for shortcut: WebDAVSavedConnections.SavedShortcut) -> WebDAVTabController? {
        let connected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { pane.webDAVTabs[$0.id] }.filter { $0.isConnected && $0.savedShortcut == shortcut }
        }
        return connected.first { $0.root.isRoot } ?? connected.first
    }

    func savedSeafileTab(for shortcut: SeafileSavedConnection.SavedShortcut) -> SeafileTabController? {
        let connected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { pane.seafileTabs[$0.id] }.filter { $0.isConnected && $0.savedShortcut == shortcut }
        }
        return connected.first { $0.root.isRoot } ?? connected.first
    }

    func savedS3Tab(for shortcut: S3SavedConnection.SavedShortcut) -> S3BucketTabController? {
        let connected = cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { pane.s3BucketTabs[$0.id] }.filter { $0.isConnected && $0.savedShortcut == shortcut }
        }
        return connected.first { $0.root.isRoot } ?? connected.first
    }

    func savedKDriveAPITab(for shortcut: KDriveSavedConnection.SavedShortcut) -> KDriveAPITabController? {
        cloudStoragePanes.lazy.filter { !$0.isBrowserSuspended }.compactMap { pane in
            pane.tabs.lazy.compactMap { pane.kDriveAPITabs[$0.id] }.first { $0.isConnected && $0.savedShortcut == shortcut }
        }.first
    }

    func savedPCloudAPITab(for shortcut: PCloudRESTSavedConnection.SavedShortcut) -> PCloudAPITabController? {
        cloudStoragePanes.lazy.filter { !$0.isBrowserSuspended }.compactMap { pane in
            pane.tabs.lazy.compactMap { pane.pCloudAPITabs[$0.id] }.first { $0.isConnected && $0.savedShortcut == shortcut }
        }.first
    }

    func savedKoofrAPITab(for shortcut: KoofrRESTSavedConnection.SavedShortcut) -> KoofrAPITabController? {
        cloudStoragePanes.lazy.filter { !$0.isBrowserSuspended }.compactMap { pane in
            pane.tabs.lazy.compactMap { pane.koofrAPITabs[$0.id] }.first { $0.isConnected && $0.savedShortcut == shortcut }
        }.first
    }

    var cloudStorageLocationRows: [SidebarNode] { cloudStorageLocationRows(hidingSavedOneDrive: []) }

    func cloudStorageLocationRows(hidingSavedOneDrive: Set<UUID>,
                                  hidingSavedDropbox: [DropboxSavedConnection.SavedShortcut] = [],
                                  hidingSavedWebDAV: [WebDAVSavedConnections.SavedShortcut] = [],
                                  hidingSavedSeafile: [SeafileSavedConnection.SavedShortcut] = [],
                                  hidingSavedS3: [S3SavedConnection.SavedShortcut] = [],
                                  hidingSavedKDrive: [KDriveSavedConnection.SavedShortcut] = [],
                                  hidingSavedPCloud: [PCloudRESTSavedConnection.SavedShortcut] = [],
                                  hidingSavedKoofr: [KoofrRESTSavedConnection.SavedShortcut] = []) -> [SidebarNode] {
        let synced = availableSyncedDrives.map { drive in
            SidebarNode(drive.name, location: .directory(drive.selection.url),
                        icon: drive.drive.icon, children: [], detail: "Synced on this Mac", syncedDrive: drive.drive)
        }
        return synced + cloudStoragePanes.filter { !$0.isBrowserSuspended }.flatMap { pane in
            pane.tabs.compactMap { tab in
                guard let root = pane.activeCloudStorageRoot(for: tab) else { return nil }
                let oneDrive = pane.oneDriveTabs[tab.id]
                if let id = oneDrive?.savedConnectionID, hidingSavedOneDrive.contains(id) { return nil }
                let dropbox = pane.dropboxTabs[tab.id]
                if let shortcut = dropbox?.savedShortcut, hidingSavedDropbox.contains(shortcut) { return nil }
                if let shortcut = pane.webDAVTabs[tab.id]?.savedShortcut, hidingSavedWebDAV.contains(shortcut) { return nil }
                let seafile = pane.seafileTabs[tab.id]
                if let shortcut = seafile?.savedShortcut, hidingSavedSeafile.contains(shortcut) { return nil }
                if let shortcut = pane.s3BucketTabs[tab.id]?.savedShortcut, hidingSavedS3.contains(shortcut) { return nil }
                let kDrive = pane.kDriveAPITabs[tab.id]
                if let shortcut = kDrive?.savedShortcut, hidingSavedKDrive.contains(shortcut) { return nil }
                if let shortcut = pane.pCloudAPITabs[tab.id]?.savedShortcut, hidingSavedPCloud.contains(shortcut) { return nil }
                let koofr = pane.koofrAPITabs[tab.id]
                if let shortcut = koofr?.savedShortcut, hidingSavedKoofr.contains(shortcut) { return nil }
                let account = oneDrive?.page?.accountDisplayName ?? dropbox?.page?.accountDisplayName
                    ?? seafile?.reconnectIdentity.accountLabel ?? kDrive?.accountLabel
                let name = tab.connectionName(for: root) ?? account ?? root.displayName
                let server = pane.webDAVTabs[tab.id]?.serverName ?? pane.seafileTabs[tab.id]?.serverName ?? pane.s3BucketTabs[tab.id]?.serverName
                let folder = root.sharesCloudConnection(with: tab.location) && tab.location != root ? tab.location.displayName : nil
                let location = [server, folder].compactMap { $0 }.joined(separator: " · ")
                let detail = if oneDrive != nil { ["OneDrive", folder].compactMap { $0 }.joined(separator: " · ") }
                    else if let dropbox { ["Dropbox", dropbox.reconnectIdentity.access == .appFolder ? "App Folder" : "Personal", folder]
                        .compactMap { $0 }.joined(separator: " · ") }
                    else if case .kDriveAPI = root { ["kDrive API", folder].compactMap { $0 }.joined(separator: " · ") }
                    else if case .pCloudAPI = root { ["pCloud API", folder].compactMap { $0 }.joined(separator: " · ") }
                    else if koofr != nil { ["Koofr API", folder].compactMap { $0 }.joined(separator: " · ") }
                    else { location.isEmpty ? "Switch to its tab" : location }
                return SidebarNode(name, location: root, icon: "cloud", children: [], detail: detail)
            }
        }
    }

    func refreshCloudStorageLocations() {
        for pane in cloudStoragePanes where pane.isViewLoaded && !pane.isBrowserSuspended { pane.updateSidebarVolumes() }
    }

    func nameCurrentCloudConnection(_ name: String) {
        tabs[activeIndex].nameCurrentConnection(name)
        updateNavigation()
        refreshCloudStorageLocations()
    }

    func savedCloudConnectionMenu<Shortcut>(_ shortcut: Shortcut, title: String, open: Selector,
                                             manage: Selector, enabled: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (label, action) in [(title, open), ("Manage Connection…", manage)] {
            let item = BrowserMenus.item(label, action, target: self)
            item.representedObject = shortcut
            item.isEnabled = enabled
            menu.addItem(item)
        }
        return menu
    }

    @discardableResult
    func manageSavedCloudConnection(named name: String, mark: BrowserProviderMark,
        checking isCurrent: @escaping @MainActor () -> Bool, adding add: @escaping @MainActor () -> Void,
        renaming rename: @escaping @MainActor (String) async throws -> Void,
        forgetting forget: @escaping @MainActor () async throws -> Void,
        didFinish: @escaping @MainActor () -> Void = {}) -> Task<Void, Never>? {
        enum Action: Sendable { case add, rename, forget }
        guard let window = viewIfLoaded?.window, window.isKeyWindow || isControlledVerification,
              window.attachedSheet == nil, isActiveCommandPane else { return nil }
        let visit = locationVisitID
        return Task { [weak self, weak window] in
            defer { didFinish() }
            guard let self, let window else { return }
            @MainActor func canManage() -> Bool {
                !Task.isCancelled && !isBrowserSuspended && isActiveCommandPane && locationVisitID == visit
                    && (window.isKeyWindow || isControlledVerification) && window.attachedSheet == nil
                    && viewIfLoaded?.window === window && isCurrent()
            }
            guard canManage() else { return }
            let icon = mark.image(maximumSize: 24)
            let sheet = NativeChoiceSheet<Action>(title: "Manage Connection", heading: name, confirm: "Continue", rows: [
                .init(title: "Rename Connection…", detail: "", value: .rename, icon: icon),
                .init(title: "Add Another Connection…", detail: "", value: .add, icon: icon),
                .init(title: "Forget Connection…", detail: "", value: .forget, icon: icon),
            ])
            guard let action = await sheet.choose(in: window, allowingControlledVerification: isControlledVerification) else { return }
            if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard canManage() else { return }
            do {
                switch action {
                case .add: add()
                case .rename:
                    let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
                        message: "This name appears in the sidebar, This Mac and tabs.", initial: name, fieldLabel: "Connection name",
                        validate: { ConnectionNickname.normalized($0) == nil ? "Enter a connection name." : nil })
                    guard let updated = await prompt.choose(in: window) else { return }
                    if prompt.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
                    if canManage() { try await rename(updated) }
                case .forget:
                    let alert = NSAlert()
                    alert.messageText = "Forget \(name)?"
                    alert.informativeText = "Traverse will disconnect this connection and remove its saved sign-in from this Mac."
                    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                    alert.addButton(withTitle: "Forget Connection").hasDestructiveAction = true
                    let response: NSApplication.ModalResponse = await withTaskCancellationHandler {
                        guard !Task.isCancelled else { return .cancel }
                        return await alert.beginSheetModal(for: window)
                    } onCancel: {
                        Task { @MainActor [weak window, weak alert] in
                            guard let window, let alert, let sheet = window.attachedSheet, sheet === alert.window else { return }
                            window.endSheet(sheet, returnCode: .cancel)
                        }
                    }
                    guard response == .alertSecondButtonReturn, canManage() else { return }
                    try await forget()
                }
            } catch {
                if canManage() { showStatusContext("Couldn’t update this connection") }
            }
        }
    }

    func cloudConnectionMenu(_ root: BrowserLocation) -> NSMenu? {
        if let url = root.directoryURL { return syncedCloudLocationMenu(url) }
        guard showsComputerVolumes, !isBrowserSuspended, liveTab(connectedTo: root) != nil else { return nil }
        let menu = NSMenu()
        let item = BrowserMenus.item("Rename Connection…", #selector(nameOpenCloudConnection(_:)), target: self)
        item.representedObject = CloudConnectionNameTarget(root: root)
        menu.addItem(item)
        return menu
    }

    func syncedCloudLocationMenu(_ url: URL) -> NSMenu? {
        guard !isBrowserSuspended, let connection = syncedCloudConnection(at: url) else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = BrowserMenus.item("Open Drive", #selector(openSyncedDriveFromMenu(_:)), target: self)
        open.representedObject = url
        open.isEnabled = canOpenCloudFolder
        menu.addItem(open)
        let newTab = BrowserMenus.item("Open Drive in New Tab", #selector(openSyncedDriveInNewTab(_:)), target: self)
        newTab.representedObject = url
        newTab.isEnabled = canOpenCloudFolder && canOpenBrowserTab
        menu.addItem(newTab)
        let finder = BrowserMenus.item("Show Drive in Finder", #selector(revealSyncedDriveFromMenu(_:)), target: self)
        finder.representedObject = url
        finder.isEnabled = canOpenCloudFolder
        menu.addItem(finder)
        menu.addItem(.separator())
        if !connection.usesSystemICloudLocation {
            let rename = BrowserMenus.item("Rename Connection…", #selector(renameSyncedDriveShortcut(_:)), target: self)
            rename.representedObject = SyncedDriveNameTarget(connection: connection)
            rename.isEnabled = isActiveCommandPane && viewIfLoaded?.window?.attachedSheet == nil
            menu.addItem(rename)
        }
        let remove = BrowserMenus.item("Remove from Locations", #selector(removeSyncedDriveFromLocations(_:)), target: self)
        remove.representedObject = url
        remove.isEnabled = isActiveCommandPane && viewIfLoaded?.window?.attachedSheet == nil
        menu.addItem(remove)
        return menu
    }

    @objc private func openSyncedDriveFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        _ = focusCloudStorageLocation(.directory(url))
    }

    @objc private func openSyncedDriveInNewTab(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let connection = availableSyncedDrives.first(where: { $0.selection.url == url }) else { return }
        _ = openSyncedCloudLocation(connection, destination: .newTab)
    }

    @objc private func revealSyncedDriveFromMenu(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let connection = availableSyncedDrives.first(where: { $0.selection.url == url }) else { return }
        _ = openSyncedCloudLocation(connection, destination: .finder)
    }

    @objc private func renameSyncedDriveShortcut(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? SyncedDriveNameTarget,
              let window = viewIfLoaded?.window else { return }
        let connection = target.connection, root = connection.selection.url, visit = locationVisitID, controller = folderAccess
        Task { [weak self, weak window] in
            guard let self, let window else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.isBrowserSuspended && self.isActiveCommandPane && self.locationVisitID == visit
                    && self.viewIfLoaded?.window === window && window.attachedSheet == nil
                    && (window.isKeyWindow || self.isControlledVerification) && self.folderAccess === controller
                    && self.syncedCloudConnection(at: root)?.matches(connection) == true
            }
            guard isCurrent() else { return }
            let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
                message: "This name appears in Traverse. The drive and its files keep their names.",
                initial: connection.name, fieldLabel: "Drive shortcut name", hint: "Leave blank to use the provider name.",
                validate: Self.validateCloudDisplayName)
            guard let input = await prompt.choose(in: window) else { return }
            if prompt.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            let name = ConnectionNickname.normalized(input) ?? connection.drive.name
            guard isCurrent(), name != connection.name else { return }
            do {
                guard let lease = await controller.acquireAccess(to: root), isCurrent() else { return }
                switch connection.binding {
                case .selected(_, let selected, _):
                    try await self.fileSystem.revalidateChosenCloudFolder(selected, retaining: lease)
                case .remembered(let saved):
                    _ = try await self.fileSystem.observeRememberedCloudRoot(root, matching: saved, retaining: lease)
                case .systemICloud: return
                }
                guard isCurrent() else { return }
                if let reference = connection.workspaceReference {
                    guard let (_, saved) = self.savedDriveRecord(reference), saved.drive == connection.drive,
                          saved.displayName == connection.name else { return }
                    try await controller.renameSyncedDriveShortcut(connection.selection, expecting: saved, to: name, retaining: lease)
                }
                // The saved write, when present, is already committed. Update
                // only panes that are still showing this exact drive binding.
                guard self.folderAccess === controller else { return }
                for pane in self.cloudStoragePanes where !pane.isBrowserSuspended && pane.folderAccess === controller {
                    if pane.syncedCloudLocations[root]?.matches(connection) == true {
                        pane.syncedCloudLocations[root]?.name = name
                    }
                }
                let updated = controller.savedSyncedDriveReferences.first {
                    $0.id == connection.selection.id && $0.url == root
                        && $0.syncedDrive?.displayName == name
                        && connection.workspaceReference != nil
                }
                for pane in self.cloudStoragePanes where pane.isViewLoaded && !pane.isBrowserSuspended && pane.folderAccess === controller {
                    for index in pane.tabs.indices where pane.tabs[index].location.directoryURL == root {
                        let tab = pane.tabs[index]
                        guard case .browsing(let reference, _) = tab.syncedDriveState,
                              reference == connection.workspaceReference,
                              let saved = pane.savedSyncedCloudVisits[tab.id], saved.observation.url == root else { continue }
                        if reference == nil {
                            guard case .selected(_, let observation, _) = connection.binding, observation == saved.observation else { continue }
                        }
                        pane.tabs[index].nameCurrentChosenCloudFolder(name)
                    }
                    pane.tabStrip.update(tabs: pane.tabs, activeID: pane.activeID)
                    if let current = pane.currentSyncedDrive, current.connection.selection.id == connection.selection.id,
                       current.folder.rootURL == root {
                        if pane.isActiveCommandPane {
                            pane.viewIfLoaded?.window?.title = "\(pane.tabs[pane.activeIndex].displayName) — Traverse"
                        }
                        pane.updateBreadcrumbs()
                        pane.updateLocalStatusContext()
                    }
                    if let updated, let index = pane.rememberedFolders.firstIndex(where: { $0.id == updated.id }) {
                        pane.rememberedFolders[index] = updated
                        pane.rebuildSidebar()
                    } else { pane.updateSidebarVolumes() }
                }
            } catch {
                if isCurrent() { self.status.stringValue = "The drive shortcut couldn’t be renamed. Check the drive and try again." }
            }
        }
    }

    @objc private func removeSyncedDriveFromLocations(_ sender: NSMenuItem) {
        guard !isBrowserSuspended, isActiveCommandPane, viewIfLoaded?.window?.attachedSheet == nil,
              let url = sender.representedObject as? URL else { return }
        guard let saved = folderAccess.savedSyncedDriveReferences.first(where: { $0.url == url }) else {
            removeSyncedDriveFromSession(url)
            return
        }
        let controller = folderAccess
        Task { [weak self] in
            do {
                try await controller.removeSyncedDriveShortcut(saved.id)
                guard let self, self.folderAccess === controller else { return }
                self.removeSyncedDriveFromSession(url)
                if !self.isBrowserSuspended { await self.refreshRememberedFolderReferences() }
            } catch {
                guard let self, self.folderAccess === controller, !self.isBrowserSuspended else { return }
                self.status.stringValue = "The drive shortcut couldn’t be removed. Try again."
            }
        }
    }

    private func removeSyncedDriveFromSession(_ url: URL) {
        for pane in cloudStoragePanes {
            pane.syncedCloudLocations.removeValue(forKey: url)
        }
        refreshCloudStorageLocations()
    }

    @objc private func nameOpenCloudConnection(_ sender: NSMenuItem) {
        guard showsComputerVolumes, !isBrowserSuspended, let target = sender.representedObject as? CloudConnectionNameTarget,
              let window = viewIfLoaded?.window, window.attachedSheet == nil, window.isKeyWindow || isControlledVerification,
              let (owner, tabID) = liveTab(connectedTo: target.root), let tab = owner.tabs.first(where: { $0.id == tabID }) else { return }
        let visit = locationVisitID, expectedName = tab.connectionName(for: target.root)
        Task { [weak self, weak window, weak owner] in
            guard let self, let window, let owner, self.isCurrentCloudNameOrigin(visit, window: window) else { return }
            let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
                message: "Choose a display name for this open connection. Your saved sign-in keeps its own name.",
                initial: expectedName ?? "", fieldLabel: "Connection display name", hint: "Leave blank to use the default name.",
                validate: Self.validateCloudDisplayName)
            guard let name = await prompt.choose(in: window) else { return }
            if prompt.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
            guard self.isCurrentCloudNameOrigin(visit, window: window), let (currentOwner, currentTab) = liveTab(connectedTo: target.root),
                  currentOwner === owner, currentTab == tabID, let index = owner.tabs.firstIndex(where: { $0.id == tabID }),
                  owner.tabs[index].connectionName(for: target.root) == expectedName else { return }
            owner.tabs[index].setConnectionDisplayName(name, for: target.root)
            owner.tabStrip.update(tabs: owner.tabs, activeID: owner.activeID)
            if owner.activeID == tabID, owner.isActiveCommandPane {
                owner.viewIfLoaded?.window?.title = "\(owner.tabs[index].displayName) — Traverse"
            }
            refreshCloudStorageLocations()
        }
    }

    private static func validateCloudDisplayName(_ name: String) -> String? {
        if name.unicodeScalars.prefix(97).count > 96 { return "Enter up to 96 characters." }
        if name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) { return "Enter one line." }
        return nil
    }

    private func isCurrentCloudNameOrigin(_ visit: UUID, window: NSWindow) -> Bool {
        !Task.isCancelled && showsComputerVolumes && !isBrowserSuspended && locationVisitID == visit
            && viewIfLoaded?.window === window && window.attachedSheet == nil && (window.isKeyWindow || isControlledVerification)
    }

    private func liveTab(connectedTo root: BrowserLocation) -> (BrowserViewController, UUID)? {
        for pane in cloudStoragePanes where !pane.isBrowserSuspended {
            for tab in pane.tabs {
                if case .googleDrive(let drive) = root {
                    if let connection = pane.googleDriveTabs[tab.id], connection.isConnected, connection.root == drive { return (pane, tab.id) }
                } else if pane.activeCloudStorageRoot(for: tab) == root { return (pane, tab.id) }
            }
        }
        return nil
    }

    @discardableResult
    func focusCloudStorageLocation(_ root: BrowserLocation) -> Bool {
        guard !isBrowserSuspended else { return false }
        if let url = root.directoryURL, let connection = availableSyncedDrives.first(where: { $0.selection.url == url }) {
            return openSyncedCloudLocation(connection)
        }
        guard root.isLiveCloudStorageRoute else { return false }
        for pane in cloudStoragePanes where !pane.isBrowserSuspended {
            guard let tab = pane.tabs.first(where: { pane.activeCloudStorageRoot(for: $0) == root }) else { continue }
            workspace?.activate(pane, focus: false)
            pane.selectTab(tab.id)
            if !root.sharesCloudConnection(with: pane.location) { pane.navigate(to: root) }
            pane.focusBrowserContent()
            return true
        }
        return false
    }
}

@MainActor private final class CloudConnectionNameTarget: NSObject {
    let root: BrowserLocation
    init(root: BrowserLocation) { self.root = root }
}

@MainActor private final class SyncedDriveNameTarget: NSObject {
    let connection: BrowserSyncedCloudLocation
    init(connection: BrowserSyncedCloudLocation) { self.connection = connection }
}
