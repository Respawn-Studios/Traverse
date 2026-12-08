import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// The explicit Cloud Folder chooser retains this native destination while
/// the selected visit stays in its checked folder tree.
struct BrowserICloudTextFolder {
    let id = UUID()
    let folder: ICloudTextCopyFolder
    let access: FileAccessLifetimes
}

struct BrowserCloudFolderVisit {
    let tab: UUID
    let url: URL
    let observation: CloudFolderObservation?
    let iCloudTextFolder: BrowserICloudTextFolder?
}

struct BrowserICloudFolderActivity: Equatable {
    enum SavedReview: Int, CaseIterable {
        case copies, renames, moves
        var caption: String {
            switch self {
            case .copies: "Copies need review"
            case .renames: "Renames need review"
            case .moves: "Moves need review"
            }
        }
        var title: String {
            switch self {
            case .copies: "Review iCloud Copies…"
            case .renames: "Review iCloud Renames…"
            case .moves: "Review iCloud Moves…"
            }
        }
    }

    struct SavedReviews: Equatable {
        let kinds: Set<SavedReview>
        let hasUnavailableStore: Bool

        var message: String {
            if kinds.isEmpty { return "Local activity could not be read" }
            let caption = kinds.count == 1 ? (kinds.first?.caption ?? "Activity needs review") : "Activity needs review"
            return hasUnavailableStore ? caption + " · Some records could not be read" : caption
        }
    }

    enum GroupEnd: Equatable {
        case completed, stopped, blocked, needsReview

        var caption: String {
            switch self {
            case .completed: "macOS manages sync"
            case .stopped: "Stopped"
            case .blocked: "Copy interrupted"
            case .needsReview: "Review copy records"
            }
        }
    }

    enum Phase: Equatable {
        case checkingSource, preparing, creating, checkingCopies, checkingSync, stopping, createdLocally, needsReview
        case checkingRename, renaming, checkingRenameRecords, renameNeedsReview
        case checkingMove, moving, checkingMoveRecords, moveNeedsReview
        case savedReview(SavedReviews)
        case localRecordReview(SavedReview, String)
        case syncStatus(String)
        case stagingFile(completed: Int, total: Int)
        case copyingGroup(completed: Int, total: Int)
        case groupFinished(completed: Int, total: Int, outcome: GroupEnd)
        case folderCopyFinished(completed: Int, total: Int, outcome: GroupEnd, savedProgress: Bool = false)

        var message: String {
            switch self {
            case .checkingSource: "Checking the local selection…"
            case .preparing: "Preparing the new item…"
            case .creating: "Creating the item on this Mac…"
            case .checkingCopies: "Checking copy records…"
            case .checkingSync: "Checking sync status…"
            case .checkingRename: "Checking selected iCloud file…"
            case .renaming: "Renaming on this Mac…"
            case .checkingRenameRecords: "Checking rename records…"
            case .renameNeedsReview: "Rename needs review"
            case .checkingMove: "Checking both iCloud folders…"
            case .moving: "Moving on this Mac…"
            case .checkingMoveRecords: "Checking move records…"
            case .moveNeedsReview: "Move needs review"
            case .stopping: "Stopping · Waiting for macOS…"
            case .createdLocally: "Created on this Mac · macOS manages sync"
            case .needsReview: "Copy needs review"
            case .savedReview(let saved): saved.message
            case .localRecordReview(_, let message), .syncStatus(let message): message
            case .stagingFile(let completed, let total):
                completed == total ? "Checking the new copy on this Mac…"
                    : "Preparing the copy · \(FileSizeText.string(Int64(completed))) of \(FileSizeText.string(Int64(total)))"
            case .copyingGroup(let completed, let total): "Creating copy \(completed + 1) of \(total)…"
            case .groupFinished(let completed, let total, let outcome):
                "\(completed) of \(total) created on this Mac · \(outcome.caption)"
            case .folderCopyFinished(let completed, let total, let outcome, _):
                "Folder created · \(completed) of \(total) files copied · \(outcome.caption)"
            }
        }

        var canStop: Bool {
            switch self {
            case .checkingSource, .preparing, .creating, .checkingCopies, .checkingSync, .stagingFile, .copyingGroup,
                 .checkingRename, .renaming, .checkingRenameRecords, .checkingMove, .moving, .checkingMoveRecords: true
            default: false
            }
        }

        var isSettled: Bool {
            switch self {
            case .createdLocally, .needsReview, .savedReview, .syncStatus, .groupFinished, .folderCopyFinished,
                 .renameNeedsReview, .moveNeedsReview, .localRecordReview: true
            default: false
            }
        }

        var needsCopyReview: Bool {
            switch self {
            case .needsReview, .localRecordReview(.copies, _), .groupFinished(_, _, .needsReview): true
            case .folderCopyFinished(_, _, let outcome, let savedProgress): outcome == .needsReview || savedProgress
            default: false
            }
        }

        var savedReview: SavedReviews? {
            guard case .savedReview(let review) = self else { return nil }
            return review
        }

        var reviews: Set<SavedReview> {
            if needsCopyReview { return [.copies] }
            switch self {
            case .renameNeedsReview: return [.renames]
            case .moveNeedsReview: return [.moves]
            case .savedReview(let saved): return saved.kinds
            case .localRecordReview(let kind, _): return [kind]
            default: return []
            }
        }

        var progress: BrowserViewController.StatusContextProgress? {
            switch self {
            case .copyingGroup(let completed, let total), .stagingFile(let completed, let total):
                .init(completed: completed, total: total)
            default: nil
            }
        }
    }

    let command: UUID
    let folder: UUID
    let visit: UUID
    var phase: Phase
    var publication: ICloudTextCopyPublication? = nil
}

/// Presentation metadata only. Saved roots have no expandable children: merely
/// displaying the group must never enumerate protected or unavailable folders.
@MainActor
final class RememberedFolderSidebar {
    private var identities: [ObjectIdentifier: UUID] = [:]

    func group(for references: [FolderAccessRestoreResult]) -> SidebarNode {
        identities = [:]
        let children = references.map { reference -> SidebarNode in
            let savedDrive = reference.syncedDrive
            let name = savedDrive?.displayName ?? reference.url.map { $0.path == "/" ? "/" : $0.lastPathComponent }
                ?? "Unavailable saved folder"
            let title: String
            let icon: String
            let detail: String?
            let cloud = reference.url.map(KnownCloudLocation.contains) == true
            switch reference.state {
            case .resolvedUnverified:
                title = name
                icon = savedDrive?.drive.icon ?? (cloud ? "icloud" : "folder.badge.person.crop")
                detail = cloud ? "Cloud folder" : nil
            case .needsRenewal:
                title = reference.url == nil && savedDrive == nil ? "Choose folder again…" : name + " · choose again"
                icon = "folder.badge.questionmark"
                detail = "Folder access needs renewal · Select to choose again"
            case .unavailable:
                title = reference.url == nil && savedDrive == nil ? "Folder needs access" : name + " · unavailable"
                icon = "folder.badge.minus"
                detail = "Folder access unavailable · Select to choose again"
            }
            let node = SidebarNode(title, icon: icon, children: [], detail: detail)
            identities[ObjectIdentifier(node)] = reference.id
            return node
        }
        if children.isEmpty { return SidebarNode("Remembered Folders", group: true, children: []) }
        return SidebarNode("Remembered Folders", group: true, children: children)
    }

    func referenceID(for node: SidebarNode) -> UUID? { identities[ObjectIdentifier(node)] }
}

struct FileAccessLifetimes: Sendable {
    let leases: [FolderAccessLease]

    func leaseCovering(_ url: URL) -> FolderAccessLease? {
        let components = url.standardizedFileURL.pathComponents
        return leases.first { components.starts(with: $0.url.standardizedFileURL.pathComponents) }
    }

    func covers(_ url: URL) -> Bool { leaseCovering(url) != nil }
}

@MainActor extension FolderAccessController {
    func retainAccess(for urls: [URL]) async -> FileAccessLifetimes {
        var leases: [FolderAccessLease] = []
        for url in urls {
            guard !Task.isCancelled else { break }
            if !FileAccessLifetimes(leases: leases).covers(url), let lease = await acquireAccess(to: url) {
                leases.append(lease)
            }
        }
        return .init(leases: leases)
    }
}

@MainActor
extension BrowserViewController {
    /// A denied operation offers access selection, never an automatic retry.
    /// The chooser supplies real authority; Full Disk Access is not inferred.
    func requestOperationFolderAccess(initialDirectory: URL?) {
        guard !isBrowserSuspended, !isReadOnlyFileSession, canRunExclusiveFileCommand,
              operationTask == nil, operationPreparationTask == nil,
              operationCoordinator.activeOwner == nil, operationCoordinator.preparationOwner == nil,
              operationCoordinator.copyPreviewOwner == nil,
              let window = view.window, window.attachedSheet == nil else { return }
        #if DEBUG
        if isVerificationSession, let request = operationFolderAccessRequestForVerification {
            request(initialDirectory); return
        }
        #endif
        Task { [weak self, weak window] in
            guard let self, let window, !self.isBrowserSuspended else { return }
            guard let choice = await self.folderAccess.chooseFolder(in: window,
                initialDirectory: initialDirectory ?? self.location.directoryURL,
                remember: true, purpose: .fileOperation) else {
                if !self.isBrowserSuspended { self.status.stringValue = "Folder access unchanged. No operation was retried." }
                return
            }
            guard !self.isBrowserSuspended, self.view.window === window else { return }
            if case .failed = choice.remembering {
                self.status.stringValue = "Folder selected for this session, but it could not be remembered. Try the operation again when ready."
            } else {
                self.status.stringValue = "Folder access selected. Try the operation again when ready; another source or destination may also need access."
            }
            await self.refreshRememberedFolderReferences()
            withExtendedLifetime(choice) {}
        }
    }

    var isVerificationSession: Bool { ProcessInfo.processInfo.arguments.contains("--verify-ui") }

    var isMetadataAccessQualification: Bool {
        #if DEBUG
        isVerificationSession && ProcessInfo.processInfo.arguments.contains("--qualify-permission-retry")
        #else
        false
        #endif
    }

    var isReadOnlyFileSession: Bool {
        #if TRAVERSE_SFTP_EDITOR_QA
        if GeneratedSandboxReview.retainedEditorReadOnlyAdmitted { return true }
        if GeneratedSandboxReview.containerReviewRequested {
            return !(GeneratedSandboxReview.localFileReviewAdmitted
                || GeneratedSandboxReview.nativeTARCreateAdmitted
                || GeneratedSandboxReview.publicQuarantineDownloadAdmitted
                || GeneratedSandboxReview.smbPublicQuarantineDownloadAdmitted
                || GeneratedSandboxReview.zipOneFileExtractionAdmitted
                || GeneratedSandboxReview.archiveInternalAdmitted
                || GeneratedSandboxReview.publicationOnlyReviewAdmitted)
        }
        #endif
        #if DEBUG
        return isMetadataAccessQualification || ProcessInfo.processInfo.arguments.contains("--appearance-prototype")
        #else
        return false
        #endif
    }

    var developmentStateDirectory: URL? {
        #if TRAVERSE_SFTP_EDITOR_QA
        // Read-only SMB/metadata visits keep browser persistence transient.
        // The SMB editor supplies its history root only at the engine seam;
        // received-file visits need the ordinary private Download journal.
        if GeneratedSandboxReview.containerReviewRequested
            && !GeneratedSandboxReview.localFileReviewAdmitted
            && !GeneratedSandboxReview.nativeTARCreateAdmitted
            && !GeneratedSandboxReview.publicQuarantineDownloadAdmitted
            && !GeneratedSandboxReview.smbPublicQuarantineDownloadAdmitted
            && !GeneratedSandboxReview.zipOneFileExtractionAdmitted
            && !GeneratedSandboxReview.publicationOnlyReviewAdmitted {
            return nil
        }
        #endif
        return AppStorageLocations.stateDirectory
    }

    func accessLifetime(for urls: [URL]) async -> FileAccessLifetimes {
        await folderAccess.retainAccess(for: urls)
    }

    func presentFolderChooser(remember: Bool, replacingReference: UUID? = nil,
                              purpose: FolderAccessController.Purpose = .browsing, networkSetup: NetworkConnectionSetup? = nil,
                              syncedDrive: MacSyncedCloudDrive? = nil) {
        guard let window = view.window else { return }
        let driveSelection = syncedDrive.flatMap { drive in BrowsingHome.url.map { (drive: drive, home: $0) } }
        if syncedDrive != nil, driveSelection == nil {
            status.stringValue = "The account’s Home folder is unavailable. Use Open Cloud Folder to choose a location."
            return
        }
        let directory = location.directoryURL
        let start = purpose == .cloudBrowsing && directory.map(KnownCloudLocation.contains) != true
            ? BrowsingHome.cloudStorageURL : directory
        let initial = driveSelection.map { $0.drive.pickerDirectory(in: $0.home) }
            ?? replacingReference.flatMap { id in rememberedFolders.first(where: { $0.id == id })?.url } ?? start
        let originTab = activeID, originLocation = location, originVisit = sessionID
        Task { [weak self, weak window] in
            guard let self, let window else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.isBrowserSuspended && self.viewIfLoaded?.window === window
                    && self.activeID == originTab && self.location == originLocation
                    && (purpose != .cloudBrowsing || (self.isActiveCommandPane && self.sessionID == originVisit))
            }
            guard isCurrent(), purpose != .cloudBrowsing || self.canOpenCloudFolder,
                  networkSetup?.isCurrent(in: self) != false else { return }
            let usesTraversePicker = purpose == .cloudBrowsing && replacingReference == nil && TraverseAccessPolicy.current == .localUser
            let choice: FolderAccessChoice?
            if usesTraversePicker {
                choice = await self.chooseCloudFolderInTraverse(in: window, initial: initial, remember: remember,
                    drive: driveSelection, setup: networkSetup, isCurrent: isCurrent)
            } else {
                choice = await self.folderAccess.chooseFolder(in: window, initialDirectory: initial,
                    remember: remember, replacingReference: replacingReference, purpose: purpose, networkSetup: networkSetup,
                    syncedDrive: driveSelection)
            }
            guard isCurrent() else { return }
            guard let choice else {
                networkSetup?.returnFromFolderPicker(in: self, fromTraverse: usesTraversePicker)
                return
            }
            if case .failed(let diagnostic) = choice.remembering {
                let alert = NSAlert()
                alert.messageText = "Folder reference could not be remembered"
                alert.informativeText = diagnostic.message
                _ = await alert.beginSheetModal(for: window)
            }
            guard isCurrent() else { return }
            let url = choice.selection.url
            let isCloudChoice = purpose == .cloudBrowsing
            let folder: CloudFolderObservation? = if isCloudChoice && (syncedDrive != nil || !KnownCloudLocation.contains(url)) {
                try? await self.fileSystem.observeChosenCloudFolder(url, retaining: choice.lease)
            } else { nil }
            guard isCurrent() else { return }
            if syncedDrive != nil, folder == nil {
                self.status.stringValue = "The drive couldn’t be checked. Make sure it’s available in Finder, then choose it again."
                if case .saved = choice.remembering { await self.refreshRememberedFolderReferences() }
                return
            }
            let iCloudTextFolder: BrowserICloudTextFolder?
            if isCloudChoice, syncedDrive == nil || syncedDrive == .iCloud, ApplicationLocalTextEditors.iCloudFolderCommandsAvailable,
               let engine = self.recoverableFileOperations,
               let target = try? await engine.observeICloudTextCopyFolder(url, retaining: choice.lease) {
                iCloudTextFolder = .init(folder: target, access: .init(leases: [choice.lease]))
            } else { iCloudTextFolder = nil }
            guard isCurrent() else { return }
            var driveShortcutFailed = false
            if let driveSelection, let folder {
                let checked: Void? = try? await self.fileSystem.revalidateChosenCloudFolder(folder, retaining: choice.lease)
                guard isCurrent() else { return }
                guard checked != nil, self.registerSyncedCloudDrive(driveSelection.drive, in: driveSelection.home,
                    choice: choice, folder: folder, writableICloudFolder: iCloudTextFolder) else {
                    self.status.stringValue = "Folder access changed. Choose the drive again."
                    return
                }
                if case .saved = choice.remembering {
                    do {
                        let root = try await self.fileSystem.rememberChosenCloudRoot(folder, retaining: choice.lease)
                        guard isCurrent() else { return }
                        let shortcut = SyncedDriveShortcut(drive: driveSelection.drive,
                            name: choice.cloudFolderNickname ?? driveSelection.drive.name, root: root)
                        try await self.folderAccess.rememberSyncedDrive(shortcut, choice: choice)
                        guard isCurrent() else { return }
                        if let installed = self.syncedCloudLocations[url], installed.selection.id == choice.selection.id,
                           case .selected(_, let observed, _) = installed.binding, observed == folder {
                            self.syncedCloudLocations[url]?.savedWorkspaceReference = SyncedDriveShortcut.workspaceReference(choice.selection.id, root: root)
                        }
                    } catch { driveShortcutFailed = true }
                    guard isCurrent() else { return }
                    let stillCurrent: Void? = try? await self.fileSystem.revalidateChosenCloudFolder(folder, retaining: choice.lease)
                    guard isCurrent() else { return }
                    guard stillCurrent != nil else {
                        self.status.stringValue = "The drive changed before it could be opened. Choose it again."
                        return
                    }
                }
            }
            self.navigate(to: .directory(url), fromCloudChooser: isCloudChoice, cloudFolderObservation: folder,
                          iCloudTextFolder: iCloudTextFolder, cloudFolderNickname: choice.cloudFolderNickname ?? syncedDrive?.name)
            self.focusBrowserContent()
            if case .saved = choice.remembering { await self.refreshRememberedFolderReferences() }
            if driveShortcutFailed, self.activeID == originTab, self.location.directoryURL == url {
                self.status.stringValue = "The folder was remembered. The drive shortcut is available for this session only."
            }
        }
    }

    private func chooseCloudFolderInTraverse(in window: NSWindow, initial: URL?, remember: Bool,
        drive: (drive: MacSyncedCloudDrive, home: URL)?, setup: NetworkConnectionSetup?,
        isCurrent: @MainActor () -> Bool) async -> FolderAccessChoice? {
        let roots = [BrowsingHome.cloudStorageURL, BrowsingHome.url.map { MacSyncedCloudDrive.iCloud.pickerDirectory(in: $0) }]
            .compactMap { $0 }
        let model = AnalysisFolderPickerModel(initialDirectory: initial, volumes: volumes, access: folderAccess,
            showsHidden: settings.showsHiddenFiles, purpose: .cloud(roots: roots))
        let style: AnalysisFolderPickerStyle = settings.analysisFolderPicker == .columns ? .columns : .explorer
        let picker = AnalysisFolderPickerController(model: model, settings: settings, style: style,
            title: drive.map { "Open " + $0.drive.name } ?? "Open Cloud Folder",
            cloudSelection: .init(allowsFolder: { url in drive.map { $0.drive.acceptsRoot(url, in: $0.home) } ?? true },
                chooseWithSystem: { [folderAccess] owner, directory, remembers in
                    await folderAccess.chooseFolder(in: owner, initialDirectory: directory, remember: remembers,
                        purpose: .cloudBrowsing, syncedDrive: drive)
                }, nicknameRow: setup?.nicknameRow(rememberedWithConnection: drive != nil)), rememberChoice: remember)
        picker.window?.appearance = window.effectiveAppearance
        guard let url = await picker.choose(in: window), isCurrent(), !Task.isCancelled else { return nil }
        guard TraverseAccessPolicy.current == .localUser,
              drive.map({ $0.drive.acceptsRoot(url, in: $0.home) }) != false else { return nil }
        let nickname = setup?.enteredNickname
        var choice = picker.systemCloudChoice
        if choice == nil { choice = await folderAccess.acceptChosenFolder(url, remember: picker.remembersFolder) }
        choice?.cloudFolderNickname = nickname
        return choice
    }

    func refreshRememberedFolderReferences() async {
        rememberedFolders = await folderAccess.resolveRememberedFolders()
        rebuildSidebar()
    }

    func openRememberedFolderReference(_ id: UUID) {
        guard let reference = rememberedFolders.first(where: { $0.id == id }) else { return }
        switch reference.state {
        case .resolvedUnverified:
            guard let url = reference.url else { return }
            if folderAccess.savedSyncedDriveReferences.contains(where: { $0.id == id }) {
                _ = focusCloudStorageLocation(.directory(url))
                return
            }
            navigate(to: .directory(url))
            focusBrowserContent()
        case .needsRenewal, .unavailable:
            guard let window = view.window else { return }
            let alert = NSAlert()
            alert.messageText = "Saved folder reference needs attention"
            alert.informativeText = "Choose a folder to replace this saved access reference, or forget the reference. The folder you explicitly choose may have a different location. macOS privacy controls still apply."
            alert.addButton(withTitle: "Choose Folder…")
            alert.addButton(withTitle: "Forget Reference")
            alert.addButton(withTitle: "Cancel")
            Task { [weak self] in
                let response = await alert.beginSheetModal(for: window)
                guard let self else { return }
                if response == .alertFirstButtonReturn { self.presentFolderChooser(remember: true, replacingReference: id) }
                if response == .alertSecondButtonReturn { await self.forgetRememberedFolderReference(id) }
            }
        }
    }

    func forgetRememberedFolderReference(_ id: UUID) async {
        if let diagnostic = await folderAccess.forget(id: id) { status.stringValue = diagnostic.message }
        await refreshRememberedFolderReferences()
    }

    @objc func rememberFolder(_ sender: Any?) { presentFolderChooser(remember: true) }

    var canCheckCloudFolder: Bool {
        guard let window = viewIfLoaded?.window else { return false }
        return !isBrowserSuspended && !isReadOnlyFileSession
            && workspace?.isClosing != true && window.attachedSheet == nil && !ApplicationFileActivity.gate.isClosed
    }

    var canOpenCloudFolder: Bool { isActiveCommandPane && canCheckCloudFolder }

    @objc func openCloudFolder(_ sender: Any?) {
        guard canOpenCloudFolder else { return }
        presentFolderChooser(remember: false, purpose: .cloudBrowsing)
    }

    func openSyncedCloudDrive(_ drive: MacSyncedCloudDrive, setup: NetworkConnectionSetup? = nil) {
        guard canOpenCloudFolder, setup?.isCurrent(in: self) != false else { return }
        if setup == nil || drive == .iCloud, focusOnlySyncedCloudDrive(drive) { return }
        if drive == .iCloud, let home = BrowsingHome.url, openSystemICloudDrive(in: home, setup: setup, onUnavailable: { [weak self] in
            self?.presentFolderChooser(remember: false, purpose: .cloudBrowsing, networkSetup: setup, syncedDrive: drive)
        }) { return }
        presentFolderChooser(remember: false, purpose: .cloudBrowsing, networkSetup: setup, syncedDrive: drive)
    }

    @objc func manageFolderAccess(_ sender: Any?) {
        guard let window = view.window else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.refreshRememberedFolderReferences()
            let references = self.rememberedFolders
            let alert = NSAlert()
            alert.messageText = "Remembered folders"
            alert.informativeText = "These are saved folder references. macOS privacy controls and filesystem permissions still apply. Forgetting a reference does not revoke a macOS permission."
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Remember Another Folder…")
            let forget = alert.addButton(withTitle: "Forget Selected Reference")
            let renew = alert.addButton(withTitle: "Choose Folder for Selected Reference…")
            let chooser = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 440, height: 28))
            for item in references {
                let suffix: String
                switch item.state {
                case .resolvedUnverified: suffix = ""
                case .needsRenewal: suffix = " (choose again to renew)"
                case .unavailable: suffix = " (unavailable)"
                }
                chooser.addItem(withTitle: (item.url?.path ?? "Unavailable saved reference") + suffix)
            }
            if references.isEmpty { chooser.addItem(withTitle: "No remembered folders") }
            forget.isEnabled = !references.isEmpty
            renew.isEnabled = !references.isEmpty
            alert.accessoryView = chooser
            let response = await alert.beginSheetModal(for: window)
            if response == .alertSecondButtonReturn { self.presentFolderChooser(remember: true) }
            if references.indices.contains(chooser.indexOfSelectedItem) {
                let id = references[chooser.indexOfSelectedItem].id
                if response == .alertThirdButtonReturn { await self.forgetRememberedFolderReference(id) }
                if response.rawValue == NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + 3 {
                    self.presentFolderChooser(remember: true, replacingReference: id)
                }
            }
        }
    }

    func openDeniedFolderSettings() {
        guard !isBrowserSuspended, location.directoryURL != nil, loadError != nil, displayedEntries.isEmpty,
              let action = accessDiagnostic?.settingsAction(requiresFolderSelection: TraverseAccessPolicy.requiresFolderSelection)
        else { return }
        switch action {
        case .privacySettings: openPrivacySettings(nil)
        case .fullDiskAccess:
            overlayDetail.stringValue = folderAccess.openFullDiskAccessSettings()
                ? "Review Traverse in System Settings, then return and choose Retry. macOS may ask you to reopen Traverse."
                : "Open System Settings → Privacy & Security → Full Disk Access. Then return and choose Retry."
        }
    }

    @objc func openPrivacySettings(_ sender: Any?) {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Review folder access"
        alert.informativeText = FolderAccessController.privacySettingsInstructions
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { _ = self.folderAccess.openPrivacySettings() }
        }
    }

    @objc func showProperties(_ sender: Any?) {
        if isArchiveLocation { showObservedArchiveProperties(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.showProperties(); return }
        if isWebDAVLocation { currentWebDAVTab?.showProperties(); return }
        if isDropboxLocation { currentDropboxTab?.showProperties(); return }
        if isOneDriveLocation { currentOneDriveTab?.showProperties(); return }
        if isSeafileLocation { currentSeafileTab?.showProperties(); return }
        if isS3BucketLocation { currentS3BucketTab?.showProperties(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.showFileProperties(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.showProperties(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.showProperties(); return }
        if isRemoteLocation { showObservedRemoteProperties(); return }
        let urls = orderedSelectedURLs.isEmpty ? location.directoryURL.map { [$0] } ?? [] : orderedSelectedURLs
        showLocalProperties(for: urls)
    }

    func showLocalProperties(for urls: [URL], checkingFolderAvailability: Bool = false) {
        guard !urls.isEmpty else { return }
        let diskImage: FilePropertiesModel.DiskImageSource?
        if case .directory = location, !checkingFolderAvailability, !metadataSearch.isShowingResults,
           urls == orderedSelectedURLs, urls.count == 1, let url = urls.first, let index = rowsByURL[url],
           displayedEntries.indices.contains(index), FilePropertiesModel.DiskImageSource.supports(displayedEntries[index]),
           !KnownCloudLocation.contains(url, including: chosenCloudRoots) {
            diskImage = .init(entry: displayedEntries[index], excludedCloudRoots: chosenCloudRoots)
        } else { diskImage = nil }
        ApplicationStorageAnalysis.shared.configurePicker(from: self)
        propertiesController.show(urls: urls, relativeTo: view.window, checkingFolderAvailability: checkingFolderAvailability,
                                  diskImage: diskImage, onCloudAvailabilityChanged: cloudAvailabilityRefresh())
    }

    func chosenCloudFolder(containing file: URL) -> (url: URL, observation: CloudFolderObservation?)? {
        guard !metadataSearch.isShowingResults, let chosen = cloudAvailabilityFolder, chosen.tab == activeID,
              chosen.url == location.directoryURL, !KnownCloudLocation.contains(chosen.url),
              chosen.url.path.utf8.elementsEqual(file.deletingLastPathComponent().path.utf8) else { return nil }
        return (chosen.url, chosen.observation)
    }

    var chosenICloudTextFolder: BrowserICloudTextFolder? {
        guard ApplicationLocalTextEditors.iCloudFolderCommandsAvailable, !isBrowserSuspended, !isReadOnlyFileSession,
              let chosen = cloudAvailabilityFolder, chosen.tab == activeID,
              chosen.url == location.directoryURL, metadataSearch.view.isHidden, !metadataSearch.isShowingResults else { return nil }
        return chosen.iCloudTextFolder
    }

    func listedICloudCopyChild(at url: URL, in choice: BrowserICloudTextFolder) -> FileEntry? {
        guard chosenICloudTextFolder?.id == choice.id,
              url.deletingLastPathComponent().path.utf8.elementsEqual(choice.folder.url.path.utf8),
              let index = rowsByURL[url], displayedEntries.indices.contains(index) else { return nil }
        let entry = displayedEntries[index]
        guard entry.url.path.utf8.elementsEqual(url.path.utf8), entry.hasListedDirectoryIdentity, !entry.isDataless
        else { return nil }
        return entry
    }

    var currentICloudFolderActivity: BrowserICloudFolderActivity? {
        guard let activity = iCloudFolderActivity, activity.visit == locationVisitID,
              activity.folder == chosenICloudTextFolder?.id else { return nil }
        return activity
    }

    func updateICloudStagedBytes(_ written: Int, of total: Int, command: UUID) {
        guard written > 0, written <= total, var activity = currentICloudFolderActivity,
              activity.command == command else { return }
        switch activity.phase {
        case .creating: break
        case .stagingFile(let previous, let expected) where expected == total && written > previous: break
        default: return
        }
        activity.phase = .stagingFile(completed: written, total: total)
        iCloudFolderActivity = activity
        updateLocalStatusContext()
    }

    /// A split of the visible folder starts a separate visit to that same
    /// checked location. Both panes keep the original chooser access.
    func inheritChosenCloudFolderForSplit(from browser: BrowserViewController) {
        guard let choice = browser.cloudAvailabilityFolder, choice.tab == browser.activeID,
              choice.url == browser.location.directoryURL, choice.url == location.directoryURL,
              browser.metadataSearch.view.isHidden, !browser.metadataSearch.isShowingResults else { return }
        let iCloudFolder = browser.recoverableFileOperations === recoverableFileOperations
            ? browser.chosenICloudTextFolder.map { BrowserICloudTextFolder(folder: $0.folder, access: $0.access) }
            : nil
        installCloudFolderVisit(.init(tab: activeID, url: choice.url, observation: choice.observation, iCloudTextFolder: iCloudFolder))
    }

    func installCloudFolderVisit(_ visit: BrowserCloudFolderVisit, syncedDrive: BrowserSyncedCloudLocation? = nil) {
        cloudAvailabilityFolder = visit
        cloudFolderHistory[tabs[activeIndex].historyEntryID] = visit
        if let observation = visit.observation,
           let drive = syncedDrive ?? syncedCloudConnection(at: observation.rootURL) {
            savedSyncedCloudVisits[visit.tab] = .init(observation: observation, iCloudFolder: visit.iCloudTextFolder?.folder)
            tabs[activeIndex].syncedDriveState = .browsing(drive.workspaceReference, provider: drive.drive)
            if observation.url == observation.rootURL { tabs[activeIndex].nameCurrentChosenCloudFolder(drive.name) }
        }
    }

    func clearCloudFolderVisit() {
        cloudAvailabilityFolder = nil
        cloudFolderHistory.removeAll()
    }

    /// This reads only Traverse's local custody after the chosen visit is
    /// installed. It never makes an iCloud sync or verification request.
    func restoreICloudFolderReview() {
        let previous = currentICloudFolderActivity
        let priorReview = previous?.phase.savedReview
        guard let choice = chosenICloudTextFolder, let engine = recoverableFileOperations,
              previous == nil || priorReview != nil else { return }
        let visit = locationVisitID, id = UUID(), prior = iCloudReviewObservation?.task
        prior?.cancel()
        let task = Task { [weak self] in
            defer { if self?.iCloudReviewObservation?.id == id { self?.iCloudReviewObservation = nil } }
            await prior?.value
            guard !Task.isCancelled else { return }
            let copyRecords = try? await engine.pendingICloudTextCopies(in: choice.folder, includingSubfolders: true)
            guard !Task.isCancelled else { return }
            let progress: Bool? = if ApplicationLocalTextEditors.iCloudCopiesAvailable {
                (try? await engine.pendingICloudFolderCopyProgress(in: choice.folder)).map { !$0.isEmpty }
            } else { false }
            guard !Task.isCancelled else { return }
            let renames = try? await engine.hasICloudRenameReview(in: choice.folder)
            guard !Task.isCancelled else { return }
            let moves: Bool? = if ApplicationLocalTextEditors.iCloudCopiesAvailable {
                try? await engine.hasICloudMoveReview(in: choice.folder)
            } else { false }
            guard let self, !Task.isCancelled, !isBrowserSuspended, iCloudReviewObservation?.id == id,
                  chosenICloudTextFolder?.id == choice.id, locationVisitID == visit,
                  recoverableFileOperations === engine, currentICloudFolderActivity == previous else { return }
            var kinds: Set<BrowserICloudFolderActivity.SavedReview> = []
            let hasCopyReview = copyRecords?.contains { $0.state == .needsVerification } == true || progress == true
            let copyStoreUnavailable = copyRecords == nil || progress == nil
            if hasCopyReview || (copyStoreUnavailable && priorReview?.kinds.contains(.copies) == true) {
                kinds.insert(.copies)
            }
            if renames ?? (priorReview?.kinds.contains(.renames) == true) { kinds.insert(.renames) }
            if moves ?? (priorReview?.kinds.contains(.moves) == true) { kinds.insert(.moves) }
            let unavailable = copyStoreUnavailable || renames == nil || moves == nil
            let next = kinds.isEmpty && !unavailable ? nil
                : BrowserICloudFolderActivity.SavedReviews(kinds: kinds, hasUnavailableStore: unavailable)
            guard next != priorReview else { return }
            iCloudFolderActivity = next.map { review in
                .init(command: id, folder: choice.id, visit: visit, phase: .savedReview(review))
            }
            updateLocalStatusContext()
        }
        iCloudReviewObservation = (id, task)
    }

    func iCloudFooterAction(for activity: BrowserICloudFolderActivity) -> StatusContextAction? {
        if activity.phase.canStop {
            return currentStatusAction(title: "Stop", description: "Stop the current iCloud activity") { browser in
                ApplicationLocalTextEditors.shared.stopICloudFolderCommand(from: browser, activity: activity)
            }
        }
        let kinds = activity.phase.reviews
        if !kinds.isEmpty {
            return currentStatusAction(title: "Review…", description: "Review iCloud activity on this Mac") { browser in
                guard browser.currentICloudFolderActivity == activity else { return }
                if kinds.count == 1, let kind = kinds.first { browser.openICloudReview(kind); return }
                let menu = NSMenu()
                menu.autoenablesItems = false
                for kind in BrowserICloudFolderActivity.SavedReview.allCases where kinds.contains(kind) {
                    let item = NSMenuItem(title: kind.title, action: #selector(BrowserViewController.openICloudSavedReview(_:)), keyEquivalent: "")
                    item.target = browser
                    item.representedObject = activity
                    item.tag = kind.rawValue
                    menu.addItem(item)
                }
                let button = browser.statusContextButton
                menu.popUp(positioning: nil, at: .init(x: button.bounds.minX, y: button.bounds.maxY), in: button)
            }
        }
        if activity.phase.savedReview?.hasUnavailableStore == true {
            return currentStatusAction(title: "Check Again", description: "Read the local iCloud activity again") { browser in
                guard browser.currentICloudFolderActivity == activity else { return }
                browser.restoreICloudFolderReview()
            }
        }
        if case .folderCopyFinished = activity.phase, let publication = activity.publication, publication.isFolder {
            guard let row = rowsByURL[publication.destination], displayedEntries.indices.contains(row),
                  publication.matchesListedItem(displayedEntries[row]) else { return nil }
            return currentStatusAction(title: "Open Folder", description: "Open the new iCloud folder") { browser in
                guard browser.currentICloudFolderActivity == activity, let row = browser.rowsByURL[publication.destination],
                      browser.displayedEntries.indices.contains(row) else { return }
                let listed = browser.displayedEntries[row]
                guard publication.matchesListedItem(listed) else { return }
                browser.focusBrowserContent()
                _ = browser.openChosenCloudNeighbor(listed.url, fromSelectedRow: listed)
            }
        }
        if activity.phase.isSettled, activity.publication != nil {
            return currentStatusAction(title: "Check Sync", description: "Check sync status for the new iCloud copy") { browser in
                guard let folder = browser.chosenICloudTextFolder, browser.currentICloudFolderActivity == activity else { return }
                ApplicationLocalTextEditors.shared.checkICloudFolderCopySync(activity, in: folder, from: browser)
            }
        }
        return nil
    }

    @objc private func openICloudSavedReview(_ item: NSMenuItem) {
        guard isActiveCommandPane, let activity = item.representedObject as? BrowserICloudFolderActivity,
              currentICloudFolderActivity == activity, let kind = BrowserICloudFolderActivity.SavedReview(rawValue: item.tag),
              activity.phase.reviews.contains(kind) else { return }
        openICloudReview(kind)
    }

    private func openICloudReview(_ kind: BrowserICloudFolderActivity.SavedReview) {
        switch kind {
        case .copies: reviewICloudFolderCopies(nil)
        case .renames: reviewICloudFolderRenames(nil)
        case .moves: reviewICloudFolderMoves(nil)
        }
    }

    func canRunICloudFolderAction(_ action: ApplicationLocalTextEditors.ICloudFolderAction) -> Bool {
        guard let folder = chosenICloudTextFolder else { return false }
        return ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(folder, from: self, action: action)
    }

    @objc func reviewICloudFolderCopies(_ sender: Any?) {
        guard let folder = chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.reviewICloudCopies(in: folder, from: self)
    }

    @objc func reviewICloudFolderRenames(_ sender: Any?) {
        guard let folder = chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.reviewICloudRenames(in: folder, from: self)
    }

    @objc func reviewICloudFolderMoves(_ sender: Any?) {
        guard let folder = chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.reviewICloudMoves(in: folder, from: self)
    }

    var iCloudRenameSelection: (folder: BrowserICloudTextFolder, row: FileEntry)? {
        guard let selected = iCloudRenameItemSelection, selected.row.kind == .file else { return nil }
        return selected
    }

    var iCloudRenameItemSelection: (folder: BrowserICloudTextFolder, row: FileEntry)? {
        guard let folder = chosenICloudTextFolder, canModifyCurrentFolder, orderedSelectedURLs.count == 1,
              let url = orderedSelectedURLs.first, let index = rowsByURL[url], displayedEntries.indices.contains(index) else { return nil }
        let row = displayedEntries[index]
        guard row.hasListedFileIdentity || row.hasListedDirectoryIdentity, !row.isDataless,
              ApplicationLocalTextEditors.shared.canRunICloudFolderCommand(folder, from: self,
                action: row.kind == .file ? .renameFile : .developmentOnly) else { return nil }
        return (folder, row)
    }

    @objc func uploadLocalFileToICloud(_ sender: Any?) {
        guard let folder = chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.uploadLocalFileToICloud(folder, from: self)
    }

    @objc func uploadLocalFolderToICloud(_ sender: Any?) {
        guard canRunICloudFolderAction(.developmentOnly), let folder = chosenICloudTextFolder else { return }
        ApplicationLocalTextEditors.shared.copyLocalFolderToICloud(folder, from: self)
    }

    var canPasteLocalCopiesIntoICloud: Bool { canRunICloudFolderAction(.copyFiles) && canPasteLocalCopies }

    func pasteLocalCopiesIntoICloud(_ folder: BrowserICloudTextFolder) {
        guard canPasteLocalCopiesIntoICloud else { return }
        guard let offer = captureLocalCopyOffer(upTo: ICloudLocalCopySource.maximumGroupCount) else {
            status.stringValue = "Put up to four different local files on the clipboard."
            return
        }
        ApplicationLocalTextEditors.shared.uploadLocalFileToICloud(folder, from: self, offer: offer)
    }

    var chosenCloudRoots: [URL] {
        let panes = workspace.map { Array($0.browsers.values) } ?? [self]
        return panes.compactMap { pane in
            guard let choice = pane.cloudAvailabilityFolder, choice.tab == pane.activeID,
                  choice.url == pane.location.directoryURL else { return nil }
            return choice.iCloudTextFolder?.folder.rootURL ?? choice.observation?.rootURL ?? choice.url
        }
    }

    func cancelCloudFolderNavigation() {
        cloudFolderNavigation?.task.cancel()
        cloudFolderNavigation = nil
    }

    /// A direct folder action opens a checked neighbor inside this chooser visit.
    /// Address entry and unrelated navigation start an ordinary visit.
    func openChosenCloudNeighbor(_ url: URL, fromSelectedRow entry: FileEntry? = nil, inNewTab: Bool = false) -> Bool {
        openChosenCloudDirectory(url, fromSelectedRow: entry, inNewTab: inNewTab)
    }

    func openSyncedDriveBreadcrumb(_ url: URL, inNewTab: Bool = false) -> Bool {
        guard let drive = currentSyncedDrive, drive.folder.url == url || drive.folder.isAncestor(url) else { return false }
        if !inNewTab, drive.folder.url == url { return true }
        _ = openChosenCloudDirectory(url, fromSelectedRow: nil, fromBreadcrumb: drive.connection, inNewTab: inNewTab)
        return true
    }

    private func openChosenCloudDirectory(_ url: URL, fromSelectedRow entry: FileEntry?,
                                           fromBreadcrumb drive: BrowserSyncedCloudLocation? = nil, inNewTab: Bool = false) -> Bool {
        guard !isBrowserSuspended, !metadataSearch.isShowingResults, isActiveCommandPane,
              !inNewTab || canOpenBrowserTab,
              let choice = cloudAvailabilityFolder, choice.tab == activeID, choice.url == location.directoryURL,
              let window = viewIfLoaded?.window, window.attachedSheet == nil,
              !inNewTab || window.isKeyWindow || isControlledVerification else { return false }
        let folder = choice.observation.flatMap { drive != nil || $0.isAdjacent(url) ? $0 : nil }
        let iCloud = choice.iCloudTextFolder.flatMap { drive != nil || $0.folder.isAdjacent(url) ? $0 : nil }
        guard folder != nil || iCloud != nil else { return false }
        let connection = drive ?? currentSyncedDrive?.connection
        if entry?.isDataless == true {
            status.stringValue = "This folder is online only. Open Cloud Folder Availability before trying again."
            return true
        }
        if let entry, !entry.hasListedDirectoryIdentity {
            status.stringValue = "Refresh this folder and select the child folder again."
            return true
        }
        cancelCloudFolderNavigation()
        let request = UUID(), visit = sessionID
        let task = Task { [weak self, weak window] in
            guard let self, let window else { return }
            defer { if self.cloudFolderNavigation?.id == request { self.cloudFolderNavigation = nil } }
            @MainActor func isCurrent() -> Bool {
                guard !Task.isCancelled, !self.isBrowserSuspended, self.isActiveCommandPane,
                      self.cloudFolderNavigation?.id == request, self.activeID == choice.tab,
                      self.sessionID == visit, self.cloudAvailabilityFolder?.observation == choice.observation,
                      self.cloudAvailabilityFolder?.iCloudTextFolder?.id == choice.iCloudTextFolder?.id,
                      self.viewIfLoaded?.window === window, window.attachedSheet == nil,
                      !self.metadataSearch.isShowingResults,
                      !inNewTab || self.canOpenBrowserTab && (window.isKeyWindow || self.isControlledVerification) else { return false }
                if let connection, self.currentSyncedDrive?.connection.matches(connection) != true { return false }
                if let entry {
                    guard self.orderedSelectedURLs == [entry.url], let row = self.rowsByURL[entry.url],
                          self.displayedEntries.indices.contains(row), self.displayedEntries[row] == entry else { return false }
                }
                return true
            }
            do {
                let observation: CloudFolderObservation?
                if let folder {
                    let access = await self.accessLifetime(for: [folder.rootURL, folder.url, url])
                    guard isCurrent() else { return }
                    if drive == nil {
                        observation = try await self.fileSystem.observeChosenCloudNeighbor(url, from: folder, matching: entry, retaining: access)
                    } else if url == folder.url {
                        try await self.fileSystem.revalidateChosenCloudFolder(folder, retaining: access)
                        observation = folder
                    } else {
                        observation = try await self.fileSystem.observeChosenCloudAncestor(url, from: folder, retaining: access)
                    }
                } else { observation = nil }
                guard isCurrent() else { return }
                let qualifiedICloud: BrowserICloudTextFolder?
                if let iCloud, let engine = self.recoverableFileOperations {
                    let related: ICloudTextCopyFolder?
                    if drive == nil {
                        related = try await engine.observeNeighboringICloudTextCopyFolder(url, from: iCloud.folder,
                                                                                       matching: entry, retaining: iCloud.access)
                    } else if url == iCloud.folder.url {
                        let checked: Void? = try? await engine.revalidateICloudTextCopyFolder(iCloud.folder, retaining: iCloud.access)
                        related = checked == nil ? nil : iCloud.folder
                    } else {
                        related = try? await engine.observeAncestorICloudTextCopyFolder(url, from: iCloud.folder, retaining: iCloud.access)
                    }
                    guard isCurrent(), self.recoverableFileOperations === engine else { return }
                    qualifiedICloud = related.map { .init(folder: $0, access: iCloud.access) }
                } else { qualifiedICloud = nil }
                let nickname = observation.flatMap { $0.rootURL == url ? self.currentSyncedDrive?.connection.name : nil }
                if inNewTab {
                    self.openNewTab(at: .directory(url), chosenCloudFolder: observation, iCloudTextFolder: qualifiedICloud,
                                    cloudDriveName: nickname)
                } else {
                    self.navigate(to: .directory(url), fromCloudChooser: true, continuingCloudVisit: true,
                                  cloudFolderObservation: observation, iCloudTextFolder: qualifiedICloud, cloudFolderNickname: nickname)
                }
            } catch {
                if isCurrent() { self.status.stringValue = "This folder could not be checked. Refresh and select it again, or use Open Cloud Folder." }
            }
        }
        cloudFolderNavigation = (request, task)
        return true
    }

    /// Reuse only a previously checked history entry from this same chooser
    /// visit. Both folder identities are checked again before the transition.
    func restoreCloudHistory(_ target: BrowserTab, apply: @escaping @MainActor (BrowserCloudFolderVisit) -> Void) -> Bool {
        guard isActiveCommandPane, let current = cloudAvailabilityFolder, current.tab == activeID,
              current.url == location.directoryURL, let saved = cloudFolderHistory[target.historyEntryID],
              saved.tab == activeID, saved.url == target.location.directoryURL,
              let window = viewIfLoaded?.window, window.attachedSheet == nil else { return false }
        cancelCloudFolderNavigation()
        let request = UUID(), visit = sessionID, engine = recoverableFileOperations
        let task = Task { [weak self, weak window] in
            guard let self, let window else { return }
            defer { if self.cloudFolderNavigation?.id == request { self.cloudFolderNavigation = nil } }
            @MainActor func requireCurrent() throws {
                try Task.checkCancellation()
                guard !self.isBrowserSuspended, self.isActiveCommandPane, self.cloudFolderNavigation?.id == request,
                      self.activeID == current.tab, self.sessionID == visit,
                      self.viewIfLoaded?.window === window, window.attachedSheet == nil,
                      self.cloudAvailabilityFolder?.observation == current.observation,
                      self.cloudAvailabilityFolder?.iCloudTextFolder?.id == current.iCloudTextFolder?.id,
                      self.recoverableFileOperations === engine else { throw CancellationError() }
            }
            do {
                var observation: CloudFolderObservation?
                if let origin = current.observation, let destination = saved.observation {
                    let access = await self.accessLifetime(for: [origin.rootURL, origin.url, destination.url])
                    try requireCurrent()
                    try await self.fileSystem.revalidateChosenCloudFolder(origin, retaining: access)
                    try requireCurrent()
                    try await self.fileSystem.revalidateChosenCloudFolder(destination, retaining: access)
                    try requireCurrent()
                    observation = destination
                }
                var iCloud: BrowserICloudTextFolder?
                if let engine, let origin = current.iCloudTextFolder, let destination = saved.iCloudTextFolder {
                    do {
                        try await engine.revalidateICloudTextCopyFolder(origin.folder, retaining: origin.access)
                        try requireCurrent()
                        try await engine.revalidateICloudTextCopyFolder(destination.folder, retaining: destination.access)
                        try requireCurrent()
                        iCloud = .init(folder: destination.folder, access: destination.access)
                    } catch { try requireCurrent() }
                }
                guard observation != nil || iCloud != nil else { throw LocalStorageError.unavailable }
                apply(.init(tab: saved.tab, url: saved.url, observation: observation, iCloudTextFolder: iCloud))
            } catch {
                if (try? requireCurrent()) != nil {
                    self.status.stringValue = "The cloud folder could not be checked. Choose Cloud Folder again to reopen it."
                }
            }
        }
        cloudFolderNavigation = (request, task)
        return true
    }
}
