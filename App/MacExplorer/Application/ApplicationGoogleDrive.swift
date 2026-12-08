import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
import UniformTypeIdentifiers

/// A configured account client belongs to the application build. The
/// Desktop and installed-client test configurations have separate callbacks.
private struct GoogleDriveAppClient: Sendable {
    enum Method: Sendable {
        case desktop(GoogleDriveDesktopPicker.ClientSecret)
        case installed
    }
    enum VaultScope: Sendable {
        case development
        case preview(UUID)
        case direct
    }
    let id: String
    let method: Method
    let scope: VaultScope
    var secret: GoogleDriveDesktopPicker.ClientSecret? {
        if case .desktop(let secret) = method { return secret }
        return nil
    }

    func makeVault() throws -> GoogleDriveAccountVault {
        switch scope {
        case .development:
            return try GoogleDriveAccountVault.developmentLoginKeychain(clientID: id)
        case .preview(let profile):
            return try GoogleDriveAccountVault.previewLoginKeychain(clientID: id, profile: profile)
        case .direct:
            return try GoogleDriveAccountVault.directLoginKeychain(clientID: id)
        }
    }

    static func configuredPreview(in bundle: Bundle, profile: UUID) -> Self? {
        guard bundle.bundleIdentifier == DevelopmentReviewProfile.identifier,
              let id = bundle.object(forInfoDictionaryKey: "TraverseGoogleDrivePreviewClientID") as? String,
              PreviewCloudConnections.hasNativeCallbacks(in: bundle) else { return nil }
        return .init(id: id, method: .installed, scope: .preview(profile))
    }

    static func configuredDirect(in bundle: Bundle) -> Self? {
        guard bundle.bundleIdentifier == DirectCloudConnections.shippingBundleIdentifier,
              let id = bundle.object(forInfoDictionaryKey: "TraverseGoogleDriveClientID") as? String,
              DirectCloudConnections.hasNativeCallbacks(in: bundle) else { return nil }
        return .init(id: id, method: .installed, scope: .direct)
    }

    static func configuredAccount(in bundle: Bundle) -> Self? {
        if let configured = bundle.object(forInfoDictionaryKey: "TraverseGoogleDriveInstalledClientPilotID") {
            guard bundle.object(forInfoDictionaryKey: "TraverseGoogleDriveAccountPilot") == nil,
                  let id = configured as? String,
                  let scheme = GoogleDriveAccountConsent.installedCallbackScheme(for: id),
                  let urlTypes = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]],
                  urlTypes.flatMap({ $0["CFBundleURLSchemes"] as? [String] ?? [] }).filter({ $0 == scheme }).count == 1
            else { return nil }
            return .init(id: id, method: .installed, scope: .development)
        }
        guard let setting = bundle.object(forInfoDictionaryKey: "TraverseGoogleDriveAccountPilot") as? [String: String],
              Set(setting.keys) == ["ClientID", "ClientSecret"],
              let id = setting["ClientID"], GoogleDriveDesktopPicker.validClientID(id),
              let value = setting["ClientSecret"], let secret = GoogleDriveDesktopPicker.ClientSecret(value) else { return nil }
        return .init(id: id, method: .desktop(secret), scope: .development)
    }
}

@MainActor final class ApplicationGoogleDrive {
    static let shared = ApplicationGoogleDrive()
    static var available: Bool { AppFeatureAvailability.policy.edition == .development || accountClient != nil }
    private static var accountClient: GoogleDriveAppClient? {
        guard !GeneratedArchiveDriveReview.requested, !GeneratedDriveImageReview.requested else { return nil }
        if let profile = PreviewCloudConnections.profile {
            return GoogleDriveAppClient.configuredPreview(in: .main, profile: profile.id)
        }
        if DirectCloudConnections.available {
            return GoogleDriveAppClient.configuredDirect(in: .main)
        }
        guard AppFeatureAvailability.policy.edition == .development else { return nil }
        return GoogleDriveAppClient.configuredAccount(in: .main)
    }
    static var offersAccountConnection: Bool { accountClient != nil }
    static var connectMenuTitle: String { accountClient == nil ? "Google Drive…" : "Connect Google Drive…" }
    static var allowsGoogleDocInsertion: Bool {
        allowsGoogleDocEdit("TraverseGoogleDocsInsertionPilot")
    }
    static var allowsGoogleDocReplacement: Bool {
        allowsGoogleDocEdit("TraverseGoogleDocsReplacementPilot")
    }
    private static func allowsGoogleDocEdit(_ key: String) -> Bool {
        AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested
            && Bundle.main.object(forInfoDictionaryKey: key) as? Bool == true
    }

    private var current: GoogleDriveWindowController?
    private var otherAccounts: [GoogleDriveWindowController] = []
    private var dismissals: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var shortcutObservation: Task<Void, Never>?
    private var checkedShortcut = false
    private(set) var savedShortcuts: [GoogleDriveAccountVault.SavedShortcut] = []
    private var changingSavedConnections: Set<UUID> = []
    private enum ConnectionChoice: Sendable {
        case saved(GoogleDriveAccountVault.SavedShortcut), add
    }
    var isClosing: Bool { !dismissals.isEmpty }
    var hasManagedSession: Bool { current != nil || !otherAccounts.isEmpty || isClosing }

    private var sessions: [GoogleDriveWindowController] { (current.map { [$0] } ?? []) + otherAccounts }

    func loadSavedShortcutIfNeeded() {
        guard !checkedShortcut else { return }
        refreshSavedShortcut()
    }

    fileprivate func refreshSavedShortcut() {
        checkedShortcut = true
        guard let client = Self.accountClient, let vault = try? client.makeVault() else { return }
        shortcutObservation?.cancel()
        shortcutObservation = Task { [weak self] in
            let shortcuts = try? await vault.savedShortcuts()
            guard let self, !Task.isCancelled else { return }
            shortcutObservation = nil
            guard let shortcuts else {
                checkedShortcut = false
                return
            }
            guard savedShortcuts != shortcuts else { return }
            savedShortcuts = shortcuts
            BrowserVisitGuard.refreshLiveBrowserSidebars()
        }
    }

    func show(from browser: BrowserViewController, visible: Bool = true, setup: NetworkConnectionSetup? = nil) {
        guard Self.available, !isClosing, setup?.isCurrent(in: browser) != false else { return }
        let parent = browser.viewIfLoaded?.window
        let controller: GoogleDriveWindowController
        if let client = Self.accountClient {
            controller = register(GoogleDriveWindowController(settings: browser.settings, accountClient: client, setup: setup),
                near: parent, primary: current == nil)
        } else {
            guard let picker = sessionWindow(settings: browser.settings, near: parent, setup: setup) else { return }
            controller = picker
        }
        controller.useBrowserForLocalCopies(browser)
        if visible {
            controller.showWindow(nil)
            if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
        }
    }

    func disconnect(tab: GoogleDriveBrowserTabController) {
        owner(of: tab)?.disconnectFromBrowserTab(tab)
    }

    private func owner(of tab: GoogleDriveBrowserTabController) -> GoogleDriveWindowController? {
        sessions.first { $0.owns(tab) }
    }

    func switchAccount(from tab: GoogleDriveBrowserTabController, in browser: BrowserViewController) {
        guard browser.canOpenGoogleDrive, browser.currentGoogleDriveTab === tab,
              owner(of: tab)?.allowsAccountSwitch == true else { return }
        chooseSavedAccount(excluding: tab.savedConnectionID, from: browser)
    }

    func canSwitchAccount(from tab: GoogleDriveBrowserTabController) -> Bool {
        Self.offersAccountConnection && owner(of: tab)?.allowsAccountSwitch == true
    }

    func usesSavedSignIn(_ tab: GoogleDriveBrowserTabController) -> Bool {
        tab.savedConnectionID != nil
    }

    func canManage(_ shortcut: GoogleDriveAccountVault.SavedShortcut) -> Bool {
        !isClosing && !changingSavedConnections.contains(shortcut.id) && savedShortcuts.contains(shortcut)
    }

    @discardableResult func openSaved(_ shortcut: GoogleDriveAccountVault.SavedShortcut, from browser: BrowserViewController,
                                     replacing visit: GoogleDriveReconnectVisit? = nil) -> Bool {
        guard canManage(shortcut), browser.canOpenGoogleDrive, browser.canOpenBrowserTab, visit?.isCurrent(in: browser) != false,
              let client = Self.accountClient, let vault = try? client.makeVault(),
              let parent = browser.viewIfLoaded?.window, parent.isKeyWindow, parent.attachedSheet == nil else { return false }
        if sessions.contains(where: { $0.openingSavedConnectionID == shortcut.id }) { return true }
        let controller = sessions.first { $0.savedConnectionID == shortcut.id && $0.window?.isVisible == false }
            ?? register(GoogleDriveWindowController(settings: browser.settings, accountClient: client), near: parent, primary: current == nil)
        return controller.openSaved(shortcut, using: client, vault: vault, from: browser, in: parent, replacing: visit)
    }

    func reconnect(from browser: BrowserViewController) {
        guard let visit = GoogleDriveReconnectVisit(from: browser) else { show(from: browser); return }
        if let saved = savedShortcuts.first(where: { $0.id == visit.savedConnectionID }),
           openSaved(saved, from: browser, replacing: visit) { return }
        showReconnect(from: browser, replacing: visit)
    }

    fileprivate func showReconnect(from browser: BrowserViewController,
                                   saved shortcut: GoogleDriveAccountVault.SavedShortcut? = nil,
                                   replacing visit: GoogleDriveReconnectVisit?) {
        guard !isClosing, let client = Self.accountClient,
              shortcut.map(canManage) != false, visit?.isCurrent(in: browser) != false,
              let parent = browser.viewIfLoaded?.window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
        let controller = register(GoogleDriveWindowController(settings: browser.settings,
            accountClient: client, reauthorizing: shortcut), near: parent, primary: current == nil)
        controller.useBrowserForLocalCopies(browser, reconnecting: visit)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    func chooseSavedAccount(excluding id: UUID?, from browser: BrowserViewController) {
        guard Self.offersAccountConnection, !isClosing,
              let parent = browser.viewIfLoaded?.window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
        let alternatives = savedShortcuts.filter { $0.id != id && canManage($0) }
        guard !alternatives.isEmpty else { show(from: browser); return }
        let visit = browser.locationVisitID
        Task { [weak self, weak browser, weak parent] in
            guard let self, let browser, let parent,
                  browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            let rows = alternatives.map {
                NativeChoiceSheet<ConnectionChoice>.Row(title: $0.nickname ?? "Google Drive",
                    detail: "Saved Google Drive connection", value: .saved($0), icon: BrowserProviderMark.googleDrive.image(maximumSize: 20))
            } + [.init(title: "Add Google Account…", detail: "Sign in to a different Google account", value: .add,
                       icon: BrowserProviderMark.googleDrive.image(maximumSize: 20))]
            let sheet = NativeChoiceSheet(title: "Switch Google Account", heading: "Choose the Google Drive connection to open.",
                confirm: "Continue", rows: rows)
            guard let selected = await sheet.choose(in: parent) else { return }
            if sheet.isReturningKeyFocus { parent.makeKeyAndOrderFront(nil) }
            guard browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            switch selected {
            case .saved(let shortcut): openSaved(shortcut, from: browser)
            case .add: show(from: browser)
            }
        }
    }

    func renameSaved(_ shortcut: GoogleDriveAccountVault.SavedShortcut, from browser: BrowserViewController) {
        guard canManage(shortcut), let vault = try? Self.accountClient?.makeVault(),
              let parent = browser.viewIfLoaded?.window,
              browser.isCurrentGoogleDriveManagementVisit(browser.locationVisitID, in: parent) else { return }
        let visit = browser.locationVisitID
        Task { [weak self, weak browser, weak parent] in
            guard let self, let browser, let parent, canManage(shortcut),
                  browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
                message: "This name appears in the sidebar, This Mac and tabs.",
                initial: shortcut.nickname ?? "Google Drive", fieldLabel: "Connection name", validate: { name in
                    ConnectionNickname.normalized(name) == nil ? "Enter a connection name." : nil
                })
            guard let name = await prompt.choose(in: parent) else { return }
            if prompt.isReturningKeyFocus { parent.makeKeyAndOrderFront(nil) }
            guard canManage(shortcut),
                  browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            changingSavedConnections.insert(shortcut.id)
            defer { changingSavedConnections.remove(shortcut.id) }
            do {
                let renamed = try await vault.rename(shortcut, to: name)
                refreshSavedShortcut()
                for owner in ApplicationOperationCoordinator.shared.liveBrowsers where owner.isViewLoaded {
                    owner.updateSavedGoogleDriveName(renamed.nickname, id: renamed.id)
                }
            } catch {
                refreshSavedShortcut()
                if browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) {
                    browser.showStatusContext("Google Drive · Couldn’t rename this connection")
                }
            }
        }
    }

    func forgetSaved(_ shortcut: GoogleDriveAccountVault.SavedShortcut, from browser: BrowserViewController) {
        guard canManage(shortcut), let vault = try? Self.accountClient?.makeVault(),
              let parent = browser.viewIfLoaded?.window,
              browser.isCurrentGoogleDriveManagementVisit(browser.locationVisitID, in: parent) else { return }
        let visit = browser.locationVisitID
        Task { [weak self, weak browser, weak parent] in
            guard let self, let browser, let parent, canManage(shortcut),
                  browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            let alert = NSAlert()
            alert.messageText = "Forget \(shortcut.nickname ?? "Google Drive")?"
            alert.informativeText = "Traverse will disconnect this account and remove its saved sign-in from this Mac. Your Drive files stay in Google Drive."
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Forget Connection").hasDestructiveAction = true
            guard await Self.presentSheet(alert, in: parent) == .alertSecondButtonReturn, canManage(shortcut),
                  browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) else { return }
            changingSavedConnections.insert(shortcut.id)
            defer { changingSavedConnections.remove(shortcut.id) }
            do {
                try await vault.forgetAccount(matching: shortcut)
                let affected = sessions.filter { $0.savedConnectionID == shortcut.id || $0.openingSavedConnectionID == shortcut.id }
                for controller in affected { controller.window?.close() }
                let drains = affected.compactMap { dismissals[ObjectIdentifier($0)] }
                for drain in drains { await drain.value }
                for owner in ApplicationOperationCoordinator.shared.liveBrowsers where owner.isViewLoaded {
                    owner.clearForgottenGoogleDriveTabs(id: shortcut.id)
                }
                refreshSavedShortcut()
                if browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) {
                    browser.showStatusContext("Google Drive · Connection forgotten")
                }
            } catch {
                refreshSavedShortcut()
                if browser.isCurrentGoogleDriveManagementVisit(visit, in: parent) {
                    browser.showStatusContext("Google Drive · Couldn’t forget this connection")
                }
            }
        }
    }

    func installRelatedDriveTab(_ root: GoogleDriveFolderLocation, relatedTo source: GoogleDriveBrowserTabController,
                               in browser: BrowserViewController) -> Bool {
        owner(of: source)?.installRelatedDriveTab(root, relatedTo: source, from: browser, in: browser) == true
    }

    func installDriveFolderTab(_ page: GoogleDriveFolderPage, relatedTo source: GoogleDriveBrowserTabController,
                               from origin: BrowserViewController, in browser: BrowserViewController,
                               revealing itemID: String? = nil, nickname: String? = nil) -> Bool {
        guard let root = page.browserPath.last else { return false }
        #if DEBUG
        if origin.isControlledVerification, browser.isControlledVerification {
            return browser.installGoogleDriveTab(.init(root: root, session: source.session, initialPage: page, revealing: itemID),
                nickname: nickname)
        }
        #endif
        return owner(of: source)?.installRelatedDriveTab(root, relatedTo: source, from: origin, in: browser,
            initialPage: page, revealing: itemID, nickname: nickname) == true
    }

    func publishDraft(_ contents: TextDocumentValue, from editor: NSWindow, source: URL,
                      settings: BrowserSettings, origin: BrowserViewController?,
                      driveOrigin: GoogleDriveDraftOrigin?, suggestedExtension: String?,
                      whileCurrent draftIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard draftIsCurrent() else { return nil }
        guard editor.isVisible, editor.isKeyWindow, let state = AppStorageLocations.stateDirectory else {
            throw GoogleDriveFailure.receiptUnavailable
        }
        let controller = (driveOrigin?.tab ?? origin?.currentGoogleDriveTab).flatMap(owner)
            ?? (driveOrigin == nil ? sessionWindow(settings: settings, near: editor) : nil)
        guard let controller else {
            if driveOrigin != nil { return "This draft’s Google Drive connection is closed. Your local draft is still here." }
            throw GoogleDriveFailure.receiptUnavailable
        }
        let suffix = source.pathExtension.isEmpty ? suggestedExtension ?? "" : source.pathExtension
        let suggestion = source.deletingPathExtension().lastPathComponent + " copy" + (suffix.isEmpty ? "" : "." + suffix)
        return try await controller.publishDraft(contents, in: editor, suggestedName: suggestion,
            history: GoogleDriveCopyHistory(stateDirectory: state), currentTab: origin?.currentGoogleDriveTab,
            origin: driveOrigin, whileCurrent: draftIsCurrent)
    }

    func reviewCopies(from editor: NSWindow, settings: BrowserSettings, origin: BrowserViewController?,
                      driveOrigin: GoogleDriveDraftOrigin?) async throws -> String? {
        guard editor.isVisible, editor.isKeyWindow, let state = AppStorageLocations.stateDirectory else {
            throw GoogleDriveFailure.receiptUnavailable
        }
        let controller = (driveOrigin?.tab ?? origin?.currentGoogleDriveTab).flatMap(owner)
            ?? (driveOrigin == nil ? sessionWindow(settings: settings, near: editor) : nil)
        guard let controller else {
            return "Connect Google Drive, then open the intended folder and choose Review Drive Activity."
        }
        return try await controller.reviewCopies(in: editor, history: GoogleDriveCopyHistory(stateDirectory: state),
            currentTab: origin?.currentGoogleDriveTab, origin: driveOrigin)
    }

    private func sessionWindow(settings: BrowserSettings, near owner: NSWindow?,
                               setup: NetworkConnectionSetup? = nil) -> GoogleDriveWindowController? {
        guard Self.available, !isClosing else { return nil }
        if Self.accountClient != nil {
            let accounts = sessions.filter { $0.allowsAccountSwitch }
            return accounts.count == 1 ? accounts.first : nil
        }
        if let current { return current }
        let controller = GoogleDriveWindowController(settings: settings, accountClient: Self.accountClient, setup: setup)
        return register(controller, near: owner, primary: true)
    }

    @discardableResult private func register(_ controller: GoogleDriveWindowController, near owner: NSWindow?, primary: Bool)
        -> GoogleDriveWindowController {
        if primary { current = controller }
        else { otherAccounts.append(controller) }
        controller.didClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if current === controller { current = nil }
            else { otherAccounts.removeAll { $0 === controller } }
            let id = ObjectIdentifier(controller)
            dismissals[id] = Task {
                await controller.closeAndDrain()
                self.dismissals[id] = nil
            }
        }
        if let window = controller.window { ToolWindowChrome.position(window, relativeTo: owner) }
        return controller
    }

    func closeAndDrain() async {
        let observation = shortcutObservation
        observation?.cancel()
        for controller in sessions { controller.window?.close() }
        let tasks = Array(dismissals.values)
        await observation?.value
        for task in tasks { await task.value }
    }

    static func download(_ item: GoogleDriveSelectedItem, in page: GoogleDriveFolderPage?,
                         using session: GoogleDriveSession, from browser: BrowserViewController, in parent: NSWindow,
                         toPane pane: LocalPaneDestination? = nil, dropped: ArchiveExtractionDestination? = nil,
                         dropTask: Task<Void, Never>? = nil, workspaceExport: GoogleDriveWorkspaceExport? = nil,
                         isCurrent: @escaping @MainActor () -> Bool,
                         status: @escaping @MainActor (String, Bool, BrowserViewController.StatusContextProgress?) -> Void) async throws -> String? {
        let generatedPane = pane != nil && browser.isControlledVerification
        guard let engine = browser.recoverableFileOperations, parent.attachedSheet == nil,
              parent.isKeyWindow || generatedPane, dropped == nil || (pane != nil && dropTask != nil),
              workspaceExport == nil || (pane == nil && dropped == nil) else {
            throw FileOperationFailure.unavailable
        }
        let initialRoots = browser.chosenCloudRoots
        @MainActor func requireCurrentSelection() throws {
            try Task.checkCancellation()
            guard parent.isVisible || generatedPane, !browser.isBrowserSuspended, browser.recoverableFileOperations === engine,
                  isCurrent() else { throw GoogleDriveFailure.changed }
            if let pane, pane.currentBrowser(from: browser)?.recoverableFileOperations !== engine {
                throw FileOperationFailure.destinationChanged
            }
        }
        try requireCurrentSelection()
        let output: URL, access: any Sendable, observed: FileOperationSelection?
        if let pane {
            guard GoogleDriveCopyHistory.validName(item.name), let receiver = pane.currentBrowser(from: browser) else {
                throw FileOperationFailure.invalidRequest
            }
            output = pane.directory.appendingPathComponent(item.name)
            if let dropped {
                guard dropped.matchesObservedDirectory, dropped.directory == pane.directory else {
                    throw FileOperationFailure.destinationChanged
                }
                access = dropped.access
                observed = dropped.observation
            } else {
                access = await receiver.accessLifetime(for: [pane.directory])
                try requireCurrentSelection()
                observed = try await engine.observeLocalTextCopyDestination(pane.directory,
                    chosenCloudRoots: Array(Set(initialRoots + browser.chosenCloudRoots)))
            }
        } else {
            guard let chosen = await chooseDownloadDestination(item, from: browser, in: parent, initialRoots: initialRoots,
                workspaceExport: workspaceExport) else { return nil }
            try requireCurrentSelection()
            let directory = chosen.deletingLastPathComponent()
            guard !KnownCloudLocation.contains(directory, including: initialRoots + browser.chosenCloudRoots) else {
                throw FileOperationFailure.cloudTextDestinationUnsupported
            }
            access = try await FolderAccessLease.acquireWithoutMaterializing(directory)
            output = chosen
            observed = nil
        }
        try requireCurrentSelection()
        let directory = output.deletingLastPathComponent()
        let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
        guard !KnownCloudLocation.contains(directory, including: roots) else { throw FileOperationFailure.cloudTextDestinationUnsupported }
        let coordinator = browser.operationCoordinator, owner = UUID()
        let result: RecoverableOperationResult
        do {
            let operation: UUID?
            if let dropTask {
                guard browser.startOperationPresentation("Preparing the Google Drive download…"),
                      let id = browser.operationPresentationID else { throw FileOperationFailure.unavailable }
                operation = id
                browser.operationTask = dropTask
            } else {
                guard coordinator.begin(owner: owner) else { throw FileOperationFailure.unavailable }
                operation = nil
            }
            var completed: FileOperationResult?
            defer {
                if operation != nil { browser.finishOperationPresentation(result: completed) }
                else { coordinator.finish(owner: owner) }
            }
            @MainActor func report(_ phase: String, _ message: String, progress: BrowserViewController.StatusContextProgress? = nil) {
                guard !Task.isCancelled else { return }
                if let operation, browser.operationPresentationID == operation, !browser.operationStopRequested {
                    let fraction = progress.flatMap { $0.total > 0 ? Double($0.completed) / Double($0.total) : nil }
                    browser.operationPresentation = .init(phaseTitle: phase, percentage: fraction, summary: message,
                        destinationPath: output.path, currentItem: output.lastPathComponent)
                    browser.updateOperationProgressControls()
                }
                status(message, true, operation == nil ? progress : nil)
            }
            try await coordinator.prepareOperationState(for: engine)
            try requireCurrentSelection()
            let currentRoots = Array(Set(roots + browser.chosenCloudRoots))
            report(workspaceExport == nil ? "Download" : "Export", workspaceExport.map {
                "Exporting and checking the \($0.displayName) copy from Google Drive…"
            } ?? "Downloading and checking the selected file from Google Drive…")
            let plan = if let workspaceExport {
                try await session.prepareWorkspaceExport(workspaceExport, id: item.id, in: page, to: output, using: engine,
                    chosenCloudRoots: currentRoots, retaining: access)
            } else {
                try await session.prepareDownload(id: item.id, in: page, to: output, using: engine,
                    chosenCloudRoots: currentRoots, retaining: access, observing: observed,
                    stagingIn: AppStorageLocations.stateDirectory, receivedBytes: { @MainActor bytes, total in
                        guard !Task.isCancelled, isCurrent() else { return }
                        let received = FileSizeText.unsigned(UInt64(bytes))
                        let size = FileSizeText.unsigned(UInt64(total))
                        report("Download", "Downloading from Google Drive · \(received) of \(size)",
                            progress: .init(completed: bytes, total: total))
                    })
            }
            do {
                try requireCurrentSelection()
                guard !KnownCloudLocation.contains(directory, including: browser.chosenCloudRoots) else {
                    throw FileOperationFailure.cloudTextDestinationUnsupported
                }
                report("Save", workspaceExport.map { "Saving the checked \($0.displayName) copy…" }
                    ?? "Saving the checked Google Drive download…")
                result = await engine.performReceivedFile(plan)
                completed = result.result
            } catch {
                await engine.discardUnusedReceivedFile(plan)
                throw error
            }
        }
        coordinator.reloadLocalDirectories(affectedBy: result.result, excluding: nil)
        coordinator.refreshRecoveryHistory(for: engine, including: browser)
        let verb = workspaceExport.map { "Saved a \($0.displayName) copy to" } ?? "Downloaded to"
        return CloudDownloadPresentation.status(for: result, completed:
            "\(verb) \(GoogleDriveFolderLocation.visibleName(directory.lastPathComponent)).")
    }

    private static func chooseDownloadDestination(_ item: GoogleDriveSelectedItem, from browser: BrowserViewController,
                                                   in parent: NSWindow, initialRoots: [URL],
                                                   workspaceExport: GoogleDriveWorkspaceExport?) async -> URL? {
        let picker = NSSavePanel()
        picker.title = workspaceExport.map { "Export Google Drive \($0.displayName) Copy" } ?? "Download from Google Drive"
        picker.prompt = workspaceExport == nil ? "Download" : "Export"
        picker.message = "Choose a local folder and an unused filename."
        picker.canCreateDirectories = false
        picker.isExtensionHidden = false
        picker.nameFieldStringValue = GoogleDriveCopyHistory.validName(item.name) ? item.name : "Google Drive File"
        if let workspaceExport {
            guard let type = UTType(filenameExtension: workspaceExport.filenameExtension) else { return nil }
            picker.allowedContentTypes = [type]
            picker.allowsOtherFileTypes = false
            let name = picker.nameFieldStringValue
            picker.nameFieldStringValue = addingExtension(workspaceExport.filenameExtension,
                to: name.utf8.count <= 245 ? name : "Google Drive Document")
        }
        if let directory = browser.location.directoryURL, !KnownCloudLocation.contains(directory, including: initialRoots) {
            picker.directoryURL = directory
        }
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                picker.beginSheetModal(for: parent) { continuation.resume(returning: $0) }
            }
        } onCancel: { Task { @MainActor in picker.cancel(nil) } }
        guard response == .OK, let chosen = picker.url, chosen.isFileURL else { return nil }
        return chosen
    }

    static func makeTextSnapshot(_ result: GoogleDriveTextSnapshot, settings: BrowserSettings,
                                 onSwitchToEditMode: (() -> Void)? = nil) -> NativeTextSnapshotController {
        let title = GoogleDriveFolderLocation.visibleName(result.item.name)
        let representation = result.item.textRepresentation
        let filename = representation.flatMap(\.exportFilenameExtension).map { addingExtension($0, to: title) } ?? title
        let drive = result.sharedDriveName.map(GoogleDriveFolderLocation.visibleName) ?? "Google Drive"
        let status = switch representation {
        case .googleDocsMarkdown: "Markdown snapshot · Google Docs"
        case .googleSheetsCSV: "Read-only CSV snapshot · First sheet"
        case .googleSlidesText: "Read-only text snapshot · Google Slides"
        default: "Read-only snapshot · \(drive)"
        }
        let snapshot = NativeTextSnapshotController(contents: result.contents, filename: filename,
            title: title, location: .remoteSnapshot(server: drive, path: title, captured: Date()),
            status: status, settings: settings, onSwitchToEditMode: onSwitchToEditMode)
        if representation == .googleSheetsCSV { snapshot.window.showInitialReadOnlyPreview() }
        return snapshot
    }

    static func showComparison(of snapshot: NativeTextSnapshotController, baseline: TextDocumentValue,
                               latest: GoogleDriveTextSnapshot, in parent: NSWindow, settings: BrowserSettings,
                               reusing comparison: EditorComparisonWindow?) -> (window: EditorComparisonWindow, opened: Bool) {
        let language = snapshot.window.surface.textView.indentationLanguage
        let capture = EditorComparisonCapture(
            left: .init(text: baseline.text, format: baseline.format, language: language),
            right: .init(text: latest.contents.text, format: latest.contents.format, language: language))
        let labels = EditorComparisonWindow.Labels(title: "Google Drive Changes",
            source: GoogleDriveFolderLocation.visibleName(latest.item.name), left: "Open Snapshot", right: "Checked Drive Version",
            detail: "Both versions are read only. Reopen Compare with Latest to check Drive again.", refresh: nil)
        let review = comparison ?? EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: snapshot.window.surface.textView.font?.pointSize ?? 13, labels: labels) {
                throw EditorComparisonLoadFailure.unavailable("Choose Compare with Latest again from Google Drive.")
            }
        return (review, review.present(capture, labels: labels))
    }

    static func editLocalCopy(_ result: GoogleDriveTextSnapshot, from browser: BrowserViewController, in window: NSWindow,
                              origin: GoogleDriveDraftOrigin? = nil,
                              whileCurrent: @escaping @MainActor () -> Bool) async throws -> String? {
        guard result.item.canEditLocalCopy else { throw GoogleDriveFailure.unsupportedItem }
        let name = localCopyName(result.item)
        let isSheet = result.item.textRepresentation == .googleSheetsCSV
        let message = isSheet ? "Choose a local folder and an unused name for the first sheet’s CSV copy." : nil
        return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: result.contents, suggestedName: name,
            from: browser, in: window, driveOrigin: isSheet ? nil : origin, copyMessage: message, whileCurrent: whileCurrent)
    }

    static func editHistoricalLocalCopy(_ saved: GoogleDriveHistoricalText, of item: GoogleDriveSelectedItem,
                                        from browser: BrowserViewController, in window: NSWindow,
                                        origin: GoogleDriveDraftOrigin?,
                                        whileCurrent: @escaping @MainActor () -> Bool) async throws -> String? {
        guard saved.version.canViewText, saved.version.isRetained, !saved.version.isCurrent,
              saved.fileName.utf8.elementsEqual(item.name.utf8) else { throw GoogleDriveFailure.changed }
        let base = localCopyName(item) as NSString
        let suffix = base.pathExtension.isEmpty ? "txt" : base.pathExtension
        let name = base.deletingPathExtension + " Earlier Version." + suffix
        let message = "Choose a local folder and an unused name for the selected earlier version."
        return try await ApplicationLocalTextEditors.shared.editLocalCopy(of: saved.contents, suggestedName: name,
            from: browser, in: window, driveOrigin: origin, copyMessage: message, whileCurrent: whileCurrent)
    }

    private static func localCopyName(_ item: GoogleDriveSelectedItem) -> String {
        let safe = GoogleDriveFolderLocation.visibleName(item.name).replacingOccurrences(of: "/", with: "–")
            .replacingOccurrences(of: ":", with: "–").trimmingCharacters(in: .whitespaces)
        let name = safe.isEmpty || safe == "." || safe == ".." || safe.utf8.count > 220 ? "Google Drive Document" : safe
        if let type = item.textRepresentation?.exportFilenameExtension { return addingExtension(type, to: name) }
        return name
    }

    private static func addingExtension(_ value: String, to name: String) -> String {
        (name as NSString).pathExtension.lowercased() == value ? name : name + "." + value
    }

    static func present(_ snapshot: GoogleDriveImageSnapshot, asWorkspacePDF: Bool, in window: NativeRasterSnapshotWindow) {
        let preview = snapshot.preview
        let dimensions = "\(preview.width.formatted()) × \(preview.height.formatted()) pixels"
        let description: String? = snapshot.pdf != nil ? nil : preview.pdfPageCount.map { "Page 1 of \($0.formatted())" } ?? dimensions
        let details = [asWorkspacePDF ? "Google Drive PDF export" : "Read-only Google Drive preview",
                       description, preview.showsFirstFrame ? "First frame" : nil,
                       preview.isDownsampled ? "Reduced preview" : nil].compactMap { $0 }.joined(separator: " · ")
        window.present(preview.image, title: GoogleDriveFolderLocation.visibleName(snapshot.item.name), caption: details, pdf: snapshot.pdf)
    }

    static func presentSheet(_ alert: NSAlert, in owner: NSWindow) async -> NSApplication.ModalResponse {
        guard owner.isVisible, owner.attachedSheet == nil, !Task.isCancelled else { return .cancel }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: owner) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if owner.attachedSheet === alert.window { owner.endSheet(alert.window, returnCode: .cancel) }
            }
        }
    }

    #if DEBUG
    func verifyInitialInterface(from browser: BrowserViewController) async -> Bool {
        guard current == nil, !isClosing else { return false }
        show(from: browser, visible: false)
        let checksPassed = current?.verifyInitialControls() == true && current?.verifyFolderPresentation() == true
        await closeAndDrain()
        guard let secret = GoogleDriveDesktopPicker.ClientSecret("generated-desktop-client") else { return false }
        let methods: [GoogleDriveAppClient.Method] = [.desktop(secret), .installed]
        for method in methods {
            let account = GoogleDriveWindowController(settings: browser.settings,
                accountClient: .init(id: "001-generated.apps.googleusercontent.com", method: method, scope: .development))
            account.useBrowserForLocalCopies(browser)
            let passed = account.verifyAccountControls()
            await account.closeAndDrain()
            account.window?.close()
            if !passed { return false }
        }
        return checksPassed && !hasManagedSession
    }

    func withGeneratedAccountTab(_ root: GoogleDriveFolderLocation, session: GoogleDriveSession,
                                  in browser: BrowserViewController, checking: @MainActor () async throws -> Void) async throws {
        guard browser.isControlledVerification, current == nil, !isClosing else { throw GoogleDriveFailure.changed }
        let initialTabs = Set(browser.tabs.map(\.id))
        let original = browser.activeID
        let controller = GoogleDriveWindowController(settings: browser.settings, accountClient: nil, session: session)
        current = controller
        let result: Result<Void, Error>
        do {
            guard controller.installDriveTab(root, in: browser) else { throw GoogleDriveFailure.changed }
            try await checking()
            result = .success(())
        } catch { result = .failure(error) }
        await controller.closeAndDrain()
        controller.window?.close()
        current = nil
        for id in browser.googleDriveTabs.keys.filter({ !initialTabs.contains($0) }) { browser.closeTab(id: id) }
        browser.selectTab(original)
        try result.get()
    }
    #endif
}

@MainActor private final class GoogleDriveWindowController: NSWindowController,
    NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let session: GoogleDriveSession
    private let localFiles = LocalFileSystem(activityGate: ApplicationFileActivity.gate)
    private let settings: BrowserSettings
    private let accountClient: GoogleDriveAppClient?
    private let accountVault: GoogleDriveAccountVault?
    private let reauthorizing: GoogleDriveAccountVault.SavedShortcut?
    private let nativeApproval = NativeBrowserApproval()
    private let signInButton = NSButton(title: "Open My Drive", target: nil, action: nil)
    private let accountCloseButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let keepSignedIn = NSButton(checkboxWithTitle: "Keep me signed in on this Mac", target: nil, action: nil)
    private let accountNickname = NSTextField(string: "")
    private let clientField = NSTextField(string: "")
    private let chooseButton = NSButton(title: "Choose File…", target: nil, action: nil)
    private let chooseFolderButton = NSButton(title: "Choose Folder…", target: nil, action: nil)
    private let folderBar = NSStackView()
    private let folderPath = NSTextField(labelWithString: "")
    private let chosenFilesButton = NSButton(title: "Chosen Files", target: nil, action: nil)
    private let browseTabButton = NSButton(title: "Browse in a Traverse Tab", target: nil, action: nil)
    private let parentButton = NSButton(title: "Up", target: nil, action: nil)
    private let newFolderButton = NSButton(title: "New Folder…", target: nil, action: nil)
    private let uploadButton = NSButton(title: "Upload File…", target: nil, action: nil)
    private let refreshFolderButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let previousPageButton = NSButton(title: "Previous Page", target: nil, action: nil)
    private let nextPageButton = NSButton(title: "Next Page", target: nil, action: nil)
    private let openButton = NSButton(title: "Open Snapshot", target: nil, action: nil)
    private let workspacePDFButton = NSButton(title: "Preview PDF", target: nil, action: nil)
    private let downloadButton = NSButton(title: "Download…", target: nil, action: nil)
    private let editButton = NSButton(title: "Edit a Local Copy…", target: nil, action: nil)
    private let compareButton = NSButton(title: "Compare with Latest…", target: nil, action: nil)
    private let browserButton = NSButton(title: "Open in Browser", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let reviewButton = NSButton(title: "Review…", target: nil, action: nil)
    private let privacyButton = NSButton(title: "Privacy…", target: nil, action: nil)
    private let disconnectButton = NSButton(title: "Disconnect", target: nil, action: nil)
    private let activity = NativeActivityIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let table = NSTableView()
    private var items: [GoogleDriveSelectedItem] = []
    private var folderPage: GoogleDriveFolderPage?
    private var documents: [String: NativeTextSnapshotController] = [:]
    private var comparison: EditorComparisonWindow?
    private var imageSnapshot: NativeRasterSnapshotWindow?
    private weak var copyBrowser: BrowserViewController?
    private var reconnectVisit: GoogleDriveReconnectVisit?
    private var request: Task<Void, Never>?
    private var editorRequest: Task<String?, Error>?
    private var teardown: Task<Void, Never>?
    private struct BrowserApproval {
        let address: URL
        let visit: UUID
    }
    private var browserApproval: BrowserApproval?
    private var activityVisit: UUID?
    private var connected = false
    private let browserTabs = NSHashTable<GoogleDriveBrowserTabController>.weakObjects()
    private var closed = false
    private(set) var setup: NetworkConnectionSetup?
    private weak var setupNavigation: NSTitlebarAccessoryViewController?
    private weak var nicknameRow: NSView?
    var didClose: (() -> Void)?
    private(set) var savedConnectionID: UUID?
    private(set) var openingSavedConnectionID: UUID?
    var allowsAccountSwitch: Bool { accountClient != nil && connected && !closed && teardown == nil }
    func owns(_ tab: GoogleDriveBrowserTabController) -> Bool { browserTabs.contains(tab) }

    init(settings: BrowserSettings, accountClient: GoogleDriveAppClient?, session: GoogleDriveSession = .init(),
         setup: NetworkConnectionSetup? = nil, reauthorizing: GoogleDriveAccountVault.SavedShortcut? = nil) {
        self.settings = settings
        self.accountClient = accountClient
        self.session = session
        self.setup = setup
        self.reauthorizing = reauthorizing
        accountVault = accountClient.flatMap { try? $0.makeVault() }
        let size = NSSize(width: 670, height: 390)
        let content = NSViewController()
        content.view = NSView()
        let nameHeight: CGFloat = accountClient == nil ? 0 : 34
        let title = accountClient == nil ? "Google Drive" : "Connect Google Drive"
        let window = ToolWindowChrome.makeWindow(title: title,
            size: accountClient == nil ? size : .init(width: 520, height: 238 + nameHeight),
            minimumSize: accountClient == nil ? .init(width: 610, height: 340) : .init(width: 490, height: 224 + nameHeight), content: content)
        super.init(window: window)
        window.delegate = self
        setupNavigation = setup?.installNavigation(in: window) { [weak self] in
            self.map { $0.request == nil && $0.editorRequest == nil && $0.teardown == nil && !$0.closed } == true
        }
        window.isRestorable = false
        if accountClient == nil { installControls(in: content.view) }
        else { installAccountControls(in: content.view) }
        ToolWindowChrome.install(in: window, settings: settings)
        window.initialFirstResponder = accountClient == nil ? clientField : signInButton
        report(accountClient == nil ? "Choose a file or folder in your browser." : "Google opens in your browser if you need to sign in.")
    }

    required init?(coder: NSCoder) { nil }

    private func installAccountControls(in content: NSView) {
        for (button, selector) in [(signInButton, #selector(connectAccount)), (accountCloseButton, #selector(closeAccountWindow)),
                                   (stopButton, #selector(stopRequest)), (disconnectButton, #selector(disconnect))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = selector
        }
        signInButton.keyEquivalent = "\r"
        signInButton.image = BrowserProviderMark.googleDrive.image(maximumSize: 16)
        signInButton.imagePosition = .imageLeading
        keepSignedIn.state = accountVault == nil ? .off : .on
        keepSignedIn.target = self
        keepSignedIn.action = #selector(changePersistence)
        keepSignedIn.toolTip = "Stores this sign-in in the Mac’s Keychain for future Traverse sessions."
        stopButton.title = "Stop Sign-In"
        let explanation = NSTextField(wrappingLabelWithString:
            "Browse your Google Drive in a Traverse tab. Review and approve Drive access in your browser.")
        explanation.textColor = .labelColor
        status.textColor = .secondaryLabelColor
        status.setAccessibilityLabel("Google Drive sign-in status")
        activity.style = .spinning
        activity.controlSize = .small
        activity.isDisplayedWhenStopped = false
        activity.setAccessibilityLabel("Connecting to Google Drive")
        activity.widthAnchor.constraint(equalToConstant: 16).isActive = true
        activity.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let feedback = stack([activity, status], orientation: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = stack([spacer, disconnectButton, accountCloseButton, stopButton, signInButton],
            orientation: .horizontal)
        let separator = NSBox()
        separator.boxType = .separator
        accountNickname.placeholderString = "Optional connection name"
        accountNickname.setAccessibilityLabel("Connection nickname")
        accountNickname.setAccessibilityIdentifier("network-connection-nickname")
        accountNickname.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
        let nickname = setup?.nicknameRow(rememberedWithConnection: accountVault != nil)
            ?? stack([NSTextField(labelWithString: "Name"), accountNickname], orientation: .horizontal)
        nicknameRow = nickname
        let body = stack([explanation, nickname, keepSignedIn, feedback, separator, buttons], orientation: .vertical, spacing: 12)
        pin(body, inside: content, inset: 20)
        for view in [explanation, feedback, separator, buttons] {
            view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
    }

    @objc private func changePersistence() { renderControls() }

    @objc private func closeAccountWindow() {
        if connected { window?.orderOut(nil) }
        else { window?.close() }
    }

    private func installControls(in content: NSView) {
        let title = NSTextField(labelWithString: "Google Desktop OAuth Client ID")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        clientField.placeholderString = "Desktop app client ID"
        clientField.setAccessibilityLabel(title.stringValue)
        clientField.delegate = self
        clientField.lineBreakMode = .byClipping
        clientField.cell?.sendsActionOnEndEditing = false
        clientField.target = self
        clientField.action = #selector(chooseFile)
        clientField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        chooseButton.setAccessibilityLabel("Choose File in Browser")
        chooseFolderButton.setAccessibilityLabel("Choose Folder in Browser")
        chooseButton.toolTip = "Share one Google Drive file with Traverse in your browser."
        chooseFolderButton.toolTip = "Choose a Google Drive folder to browse items shared with Traverse."
        let chooser = NSStackView(views: [clientField, chooseButton, chooseFolderButton])
        chooser.spacing = 8
        installFolderBar()

        let nameColumn = NSTableColumn(identifier: .init("name"))
        nameColumn.title = "Name"
        nameColumn.width = 380
        nameColumn.resizingMask = .autoresizingMask
        let formatColumn = NSTableColumn(identifier: .init("format"))
        formatColumn.title = "Snapshot"
        formatColumn.width = 138
        table.addTableColumn(nameColumn)
        table.addTableColumn(formatColumn)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("Files selected in Google Drive")
        InterfaceMetrics.setRowHeight(table, base: 24)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(activateSelectedFile)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        chooseButton.action = #selector(chooseFile)
        chooseFolderButton.action = #selector(chooseFolder)
        openButton.action = #selector(openSelectedItem)
        openButton.keyEquivalent = "\r"
        workspacePDFButton.action = #selector(previewWorkspacePDF)
        workspacePDFButton.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: "Preview PDF")
        workspacePDFButton.imagePosition = .imageOnly
        workspacePDFButton.toolTip = "Preview the first page of Google’s PDF export."
        workspacePDFButton.setAccessibilityLabel("Preview Google Workspace PDF")
        downloadButton.action = #selector(downloadSelectedFile)
        downloadButton.toolTip = "Save one checked file to an unused name on this Mac."
        downloadButton.setAccessibilityLabel("Download Selected File")
        editButton.action = #selector(editLocalCopy)
        editButton.toolTip = "Save the checked text in a local folder and open it in the editor."
        compareButton.action = #selector(compareWithLatest)
        compareButton.toolTip = "Read the selected file again and compare it with the open snapshot."
        browserButton.action = #selector(openInBrowser)
        stopButton.action = #selector(stopRequest)
        reviewButton.action = #selector(reviewPublications)
        reviewButton.toolTip = "Review a Google Drive folder or copy whose outcome needs verification."
        reviewButton.setAccessibilityLabel("Review Google Drive Publications")
        privacyButton.action = #selector(showConnectionPrivacy)
        privacyButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Google Drive Privacy")
        privacyButton.imagePosition = .imageOnly
        privacyButton.toolTip = "Google Drive Privacy and Permissions"
        privacyButton.setAccessibilityLabel("Google Drive Privacy and Permissions")
        disconnectButton.action = #selector(disconnect)
        for button in [chooseButton, chooseFolderButton, openButton, workspacePDFButton, downloadButton, editButton, compareButton, browserButton,
                       stopButton, reviewButton, privacyButton, disconnectButton] {
            button.target = self
            button.bezelStyle = .rounded
        }
        let actions = NSStackView(views: [openButton, workspacePDFButton, downloadButton, editButton, compareButton, browserButton])
        actions.spacing = 8
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2
        status.setAccessibilityLabel("Google Drive status")
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        activity.style = .spinning
        activity.controlSize = .small
        activity.isDisplayedWhenStopped = false
        activity.setAccessibilityElement(false)
        activity.translatesAutoresizingMaskIntoConstraints = false
        let activitySlot = NSView()
        activitySlot.addSubview(activity)
        NSLayoutConstraint.activate([
            activitySlot.widthAnchor.constraint(equalToConstant: 18),
            activitySlot.heightAnchor.constraint(equalToConstant: 18),
            activity.widthAnchor.constraint(equalToConstant: 16),
            activity.heightAnchor.constraint(equalToConstant: 16),
            activity.centerXAnchor.constraint(equalTo: activitySlot.centerXAnchor),
            activity.centerYAnchor.constraint(equalTo: activitySlot.centerYAnchor),
        ])
        let footer = NSStackView(views: [activitySlot, status, stopButton, reviewButton, disconnectButton, privacyButton])
        footer.alignment = .centerY
        footer.spacing = 8

        let stack = NSStackView(views: [title, chooser, folderBar, scroll, actions, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = .init(top: 16, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            chooser.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            folderBar.widthAnchor.constraint(equalTo: chooser.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: chooser.widthAnchor),
            actions.widthAnchor.constraint(lessThanOrEqualTo: chooser.widthAnchor),
            footer.widthAnchor.constraint(equalTo: chooser.widthAnchor),
        ])
    }

    private func installFolderBar() {
        let buttons: [(NSButton, String?, Selector)] = [
            (chosenFilesButton, nil, #selector(returnToChosenFiles)),
            (browseTabButton, "macwindow.badge.plus", #selector(browseInTab)),
            (parentButton, "arrow.up", #selector(openParentFolder)),
            (newFolderButton, "folder.badge.plus", #selector(createFolder)),
            (uploadButton, "square.and.arrow.up", #selector(uploadFile)),
            (refreshFolderButton, "arrow.clockwise", #selector(refreshFolder)),
            (previousPageButton, "chevron.left", #selector(previousFolderPage)),
            (nextPageButton, "chevron.right", #selector(nextFolderPage)),
        ]
        for (button, symbol, action) in buttons {
            let label = button.title
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
                button.image = image
                button.imagePosition = .imageOnly
            }
            button.setAccessibilityLabel(label)
            button.toolTip = label
        }
        folderPath.lineBreakMode = .byTruncatingHead
        folderPath.setAccessibilityLabel("Google Drive folder")
        folderPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        folderPath.setContentHuggingPriority(.defaultLow, for: .horizontal)
        folderBar.orientation = .horizontal
        folderBar.alignment = .centerY
        folderBar.spacing = 8
        for view in [chosenFilesButton, browseTabButton, parentButton, folderPath, newFolderButton, uploadButton,
                     refreshFolderButton, previousPageButton, nextPageButton] as [NSView] {
            folderBar.addArrangedSubview(view)
        }
    }

    private var selected: GoogleDriveSelectedItem? {
        items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
    }
    private var clientID: String { clientField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    func useBrowserForLocalCopies(_ browser: BrowserViewController, reconnecting visit: GoogleDriveReconnectVisit? = nil) {
        guard setup?.isCurrent(in: browser) != false else { return }
        if accountClient != nil, request != nil { return }
        copyBrowser = browser
        reconnectVisit = visit
        if accountClient != nil, setup == nil {
            window?.title = reconnectVisit != nil || reauthorizing != nil ? "Reconnect Google Drive" : "Connect Google Drive"
        }
        if let reauthorizing {
            let title = reauthorizing.nickname ?? "Google Drive"
            report("Sign in again to reconnect \(title).")
        } else {
            renderControls()
        }
    }

    private func renderControls() {
        let busy = request != nil || editorRequest != nil || teardown != nil || closed
        if accountClient != nil {
            let matchesTab = !connected || reconnectVisit.map { folderPage?.reconnectIdentity == $0.identity } != false
            let canReopen = currentBrowserApproval != nil
            signInButton.isEnabled = canReopen || !busy && matchesTab && copyBrowser?.isBrowserSuspended == false
            signInButton.title = if canReopen { "Open Browser Again" }
                else if reconnectVisit != nil || reauthorizing != nil { "Reconnect Google Drive" }
                else { connected ? "Open My Drive" : "Connect Google Drive" }
            if setup != nil {
                signInButton.toolTip = signInButton.title
            }
            signInButton.action = canReopen ? #selector(reopenAccountBrowser) : #selector(connectAccount)
            signInButton.keyEquivalent = signInButton.isEnabled && !canReopen ? "\r" : ""
            stopButton.isHidden = request == nil || teardown != nil
            stopButton.isEnabled = request?.isCancelled == false && teardown == nil && !closed
            stopButton.keyEquivalent = stopButton.isEnabled ? "\u{1b}" : ""
            accountCloseButton.title = connected ? "Close" : "Cancel"
            accountCloseButton.isHidden = !stopButton.isHidden
            accountCloseButton.isEnabled = !busy
            accountCloseButton.keyEquivalent = accountCloseButton.isEnabled ? "\u{1b}" : ""
            disconnectButton.isHidden = !connected
            disconnectButton.isEnabled = connected && !busy
            keepSignedIn.isHidden = connected || accountVault == nil || reauthorizing != nil
            keepSignedIn.isEnabled = !busy
            setup?.showNickname(true, editable: !busy && !connected)
            if setup == nil {
                nicknameRow?.isHidden = connected || reconnectVisit != nil || reauthorizing != nil
                accountNickname.isEnabled = !busy
            }
            return
        }
        clientField.isEnabled = !busy && !connected
        chooseButton.isEnabled = !busy && GoogleDriveDesktopPicker.validClientID(clientID)
        chooseFolderButton.isEnabled = chooseButton.isEnabled
        folderBar.isHidden = folderPage == nil
        chosenFilesButton.isEnabled = !busy && folderPage != nil
        browseTabButton.isEnabled = !busy && folderPage != nil && copyBrowser?.isBrowserSuspended == false
        parentButton.isEnabled = !busy && folderPage?.canGoUp == true
        newFolderButton.isEnabled = !busy && folderPage?.canAddChildren == true
        uploadButton.isEnabled = newFolderButton.isEnabled
        refreshFolderButton.isEnabled = !busy && folderPage != nil
        previousPageButton.isEnabled = !busy && folderPage?.canGoToPreviousPage == true
        nextPageButton.isEnabled = !busy && folderPage?.hasNextPage == true
        openButton.title = if selected?.isFolder == true { "Open Folder" }
            else if selected?.canViewText == true { "Open Snapshot" }
            else if selected?.canPreviewImage == true { "Preview" }
            else if selected?.canPreviewWorkspacePDF == true { "Preview PDF" }
            else { "Open Snapshot" }
        openButton.isEnabled = !busy && (selected?.canViewText == true || selected?.canPreviewImage == true
            || selected?.canPreviewWorkspacePDF == true
            || (selected?.isFolder == true && folderPage?.canOpenChild == true))
        workspacePDFButton.isHidden = !(selected?.canViewText == true && selected?.canPreviewWorkspacePDF == true)
        workspacePDFButton.isEnabled = !busy && !workspacePDFButton.isHidden
        downloadButton.isEnabled = !busy && selected?.canDownloadFile == true && copyBrowser?.isBrowserSuspended == false
        let draftAction = selected?.localDraftActionTitle
        editButton.title = draftAction ?? "Edit a Local Copy…"
        editButton.isEnabled = !busy && draftAction != nil && copyBrowser?.isBrowserSuspended == false
        compareButton.isEnabled = !busy && selected.flatMap { documents[$0.id]?.capturedContents } != nil
        browserButton.isEnabled = !busy && selected != nil
        stopButton.isEnabled = (request?.isCancelled == false || editorRequest?.isCancelled == false) && teardown == nil && !closed
        reviewButton.isEnabled = !busy
        privacyButton.isEnabled = !busy
        disconnectButton.isEnabled = !closed && teardown == nil && (request != nil || editorRequest != nil || connected)
    }

    @objc private func editLocalCopy() {
        guard editButton.isEnabled, let selected, let parent = window, parent.isKeyWindow,
              let browser = copyBrowser else { return }
        begin("Reading the selected file for a local copy…", checking: true) { [self] in
            let result = try await session.readTextSnapshot(id: selected.id, in: folderPage)
            try Task.checkCancellation()
            guard !closed, teardown == nil else { return }
            guard self.selected?.id == selected.id, parent.isKeyWindow else {
                report("Selection or focus changed. Choose the local copy action again.")
                return
            }
            report("Choose where to save your local copy.")
            let message = try await ApplicationGoogleDrive.editLocalCopy(result, from: browser, in: parent) { [weak self] in
                    guard let self else { return false }
                    return !closed && teardown == nil && copyBrowser === browser && self.selected?.id == selected.id
                }
            if !closed, teardown == nil { report(message ?? "Local copy cancelled.") }
        }
    }

    @objc private func downloadSelectedFile() {
        guard downloadButton.isEnabled, let item = selected, let parent = window, parent.isKeyWindow,
              parent.attachedSheet == nil, let browser = copyBrowser else { return }
        let page = folderPage
        begin("Choosing where to download…") { [self] in
            let message = try await ApplicationGoogleDrive.download(item, in: page, using: session, from: browser, in: parent,
                isCurrent: { [self] in
                    !closed && teardown == nil && copyBrowser === browser && selected?.id == item.id && folderPage?.id == page?.id
                }, status: { [self] message, checking, _ in report(message, checking: checking) })
            if !closed, teardown == nil { report(message ?? listingMessage) }
        }
    }

    private func report(_ message: String, checking: Bool = false) {
        activityVisit = checking ? (activityVisit ?? UUID()) : nil
        activity.show(checking, delayingFor: activityVisit)
        status.stringValue = message
        renderControls()
    }

    @objc private func chooseFile() {
        chooseInBrowser(.file)
    }

    @objc private func chooseFolder() {
        chooseInBrowser(.folder)
    }

    @objc private func connectAccount() { startAccountSignIn() }

    private var currentBrowserApproval: BrowserApproval? {
        guard !connected, !closed, teardown == nil, request?.isCancelled == false, let browserApproval,
              let browser = copyBrowser, !browser.isBrowserSuspended, browser.locationVisitID == browserApproval.visit,
              reconnectVisit?.isCurrent(in: browser) != false else { return nil }
        return browserApproval
    }

    @objc private func reopenAccountBrowser() {
        guard let window, window.isVisible, window.isKeyWindow, window.attachedSheet == nil,
              let approval = currentBrowserApproval else { return }
        let opened = NSWorkspace.shared.open(approval.address)
        report(opened ? "Finish signing in to Google in your browser." : "The browser couldn’t be opened. Try again or stop sign-in.",
            checking: true)
    }

    private func startAccountSignIn() {
        guard request == nil, editorRequest == nil, teardown == nil, !closed, signInButton.isEnabled,
              let client = accountClient, let window, window.isKeyWindow, window.attachedSheet == nil,
              let browser = copyBrowser, !browser.isBrowserSuspended else { return }
        guard setup?.isCurrent(in: browser) != false else { report(NetworkConnectionSetup.expiredMessage); return }
        let vault = keepSignedIn.state == .on || reauthorizing != nil ? accountVault : nil
        let mode: GoogleDriveAccountConsent.Mode = vault == nil ? .sessionOnly : .rememberable
        let reconnect = reconnectVisit
        guard reconnect?.isCurrent(in: browser) != false else {
            report("This tab changed. Open Reconnect from the original tab again.")
            return
        }
        let visit = browser.locationVisitID
        accountNickname.validateEditing()
        let nickname = reauthorizing?.nickname ?? setup?.enteredNickname ?? ConnectionNickname.normalized(accountNickname.stringValue)
        begin(connected ? "Opening My Drive…" : "Opening your browser…", checking: true) { [self, weak window, weak browser] in
            guard let window, let browser else { return }
            @MainActor func requireCurrentWindow() throws {
                try Task.checkCancellation()
                guard !closed, teardown == nil, window.isVisible, copyBrowser === browser, reconnect == reconnectVisit,
                      !browser.isBrowserSuspended, browser.locationVisitID == visit, reconnect?.isCurrent(in: browser) != false,
                      setup?.isCurrent(in: browser) != false else { throw GoogleDriveFailure.changed }
            }
            var saveWasRefused = false
            if !connected {
                try requireCurrentWindow()
                report("Continue signing in to Google in your browser.", checking: true)
                let consent: GoogleDriveAccountConsent
                let response: GoogleDriveAccountConsent.Callback
                switch client.method {
                case .installed:
                    consent = try .installedClient(clientID: client.id, mode: mode)
                    guard let scheme = consent.installedCallbackScheme else { throw GoogleDriveFailure.invalidConfiguration }
                    do {
                        let returned = try await nativeApproval.authorize(consent.authorizationURL, callbackScheme: scheme, in: window)
                        response = try consent.parseCallback(returned)
                    } catch NativeBrowserApproval.Failure.denied {
                        throw GoogleDriveFailure.selectionCancelled
                    }
                case .desktop:
                    (consent, response) = try await GoogleDriveAccountConsent.connect(clientID: client.id, mode: mode) { [weak self, weak owner = window] url in
                        guard let self, let owner, owner.isVisible, !closed, teardown == nil, !Task.isCancelled,
                              copyBrowser === browser, reconnectVisit == reconnect, browser.locationVisitID == visit,
                              reconnect?.isCurrent(in: browser) != false, setup?.isCurrent(in: browser) != false,
                              NSWorkspace.shared.open(url) else { return false }
                        browserApproval = .init(address: url, visit: visit)
                        renderControls()
                        return true
                    }
                }
                browserApproval = nil
                try requireCurrentWindow()
                report("Checking My Drive…", checking: true)
                let identity: GoogleDriveReconnectIdentity?
                if let reauthorizing {
                    guard let vault, ApplicationGoogleDrive.shared.canManage(reauthorizing) else {
                        throw GoogleDriveFailure.accountCredentialUnavailable
                    }
                    identity = try await session.savedAccountIdentity(reauthorizing, clientID: client.id, in: vault)
                    guard reconnect?.identity == nil || reconnect?.identity == identity else { throw GoogleDriveFailure.accountChanged }
                } else { identity = reconnect?.identity }
                try requireCurrentWindow()
                let page = try await session.connectAccount(consent, callback: response, clientSecret: client.secret,
                    matching: identity, nickname: nickname)
                do {
                    try requireCurrentWindow()
                    if let vault {
                        do {
                            let shortcut = try await session.rememberAccount(in: vault, defaultNickname: page.accountDisplayName,
                                updating: reauthorizing)
                            savedConnectionID = shortcut.id
                            ApplicationGoogleDrive.shared.refreshSavedShortcut()
                        } catch {
                            guard reauthorizing == nil else { throw error }
                            saveWasRefused = true
                        }
                    }
                    try requireCurrentWindow()
                    folderPage = page
                    connected = true
                } catch {
                    await session.disconnect()
                    throw error
                }
            }
            try requireCurrentWindow()
            if let page = folderPage, try await openNativeFolder(page, from: browser, matching: visit) {
                if saveWasRefused {
                    browser.status.stringValue = "Google Drive opened for this session. Traverse couldn’t save this sign-in."
                }
                return
            }
            let account = folderPage?.accountDisplayName.map { "Connected to Google Drive as \($0)." } ?? "Connected to Google Drive."
            report(account + " Open My Drive when the browser is ready.")
        }
    }

    func openSaved(_ shortcut: GoogleDriveAccountVault.SavedShortcut, using client: GoogleDriveAppClient,
                   vault: GoogleDriveAccountVault, from browser: BrowserViewController, in parent: NSWindow,
                   replacing reconnect: GoogleDriveReconnectVisit?) -> Bool {
        guard !closed, setup == nil, request == nil, editorRequest == nil, teardown == nil,
              window?.isVisible == false, !connected || savedConnectionID == shortcut.id else { return false }
        copyBrowser = browser
        reconnectVisit = reconnect
        openingSavedConnectionID = shortcut.id
        let tab = browser.activeID
        let visit = browser.locationVisitID
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop the Google Drive connection") { [weak self] _ in
            guard self?.openingSavedConnectionID == shortcut.id else { return }
            self?.request?.cancel()
        }
        browser.showStatusContext("Google Drive · Connecting…", action: stop)
        begin("Checking your saved sign-in…") { [self, weak browser, weak parent] in
            defer {
                openingSavedConnectionID = nil
                if !connected && !closed { window?.close() }
            }
            guard let browser, let parent else { return }
            defer {
                if Task.isCancelled, browser.activeID == tab, browser.locationVisitID == visit,
                   browser.viewIfLoaded?.window === parent, !browser.isBrowserSuspended {
                    browser.showStatusContext("Google Drive · Connection stopped")
                }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closed && teardown == nil && window?.isVisible == false && copyBrowser === browser
                    && browser.isCurrentGoogleDriveManagementVisit(visit, in: parent)
                    && reconnect?.isCurrent(in: browser) != false
            }
            do {
                guard isCurrent(), ApplicationGoogleDrive.shared.canManage(shortcut) else { return }
                guard let fresh = try await vault.savedShortcut(id: shortcut.id), fresh.nickname == shortcut.nickname else {
                    throw GoogleDriveFailure.accountCredentialUnavailable
                }
                guard isCurrent(), ApplicationGoogleDrive.shared.canManage(shortcut) else { return }
                if connected {
                    if reconnect == nil, let identity = folderPage?.reconnectIdentity,
                       browser.focusConnectedGoogleDrive(matching: identity) { return }
                } else {
                    guard let page = try await session.resumeAccount(clientID: client.id, clientSecret: client.secret,
                        from: vault, matching: reconnect?.identity, shortcut: fresh) else { throw GoogleDriveFailure.accountNeedsSignIn }
                    guard !closed, teardown == nil else { return }
                    folderPage = page
                    connected = true
                    savedConnectionID = fresh.id
                    ApplicationGoogleDrive.shared.refreshSavedShortcut()
                }
                guard isCurrent(), let page = folderPage else { return }
                if try await !openNativeFolder(page, from: browser, matching: visit, quietly: true, named: fresh.nickname), isCurrent() {
                    browser.showStatusContext("Google Drive · Couldn’t open this tab")
                }
            } catch {
                guard isCurrent() else { return }
                ApplicationGoogleDrive.shared.refreshSavedShortcut()
                let action = browser.currentStatusAction(title: "Reconnect…", description: "Sign in again to this Google Drive account") {
                    ApplicationGoogleDrive.shared.showReconnect(from: $0, saved: shortcut, replacing: reconnect)
                }
                browser.showStatusContext("Google Drive · Saved sign-in unavailable", action: action)
            }
        }
        return true
    }

    private func chooseInBrowser(_ selection: GoogleDriveDesktopPicker.Selection) {
        guard !closed, request == nil, editorRequest == nil, teardown == nil,
              let owner = window, owner.isVisible, owner.attachedSheet == nil,
              GoogleDriveDesktopPicker.validClientID(clientID) else { return }
        begin("Preparing Google Drive sign-in…") { [self] in
            let launchBrowser = copyBrowser
            let (picker, callback, secret) = try await chooseDriveItem(selection, in: owner)
            report("Checking what you shared with Traverse…", checking: true)
            switch selection {
            case .folder:
                let page = try await session.selectFolder(picker, callback: callback, clientSecret: secret)
                guard !closed, teardown == nil else { return }
                showFolder(page)
                if let launchBrowser, copyBrowser === launchBrowser, launchBrowser.view.window != nil,
                   try await openNativeFolder(page, from: launchBrowser) { return }
            case .file:
                let loaded = try await session.addSelectedFile(picker, callback: callback, clientSecret: secret)
                guard !closed, teardown == nil else { return }
                showChosenFiles(loaded, selecting: callback.selectedID)
            }
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(table)
        }
    }

    private func showChosenFiles(_ files: [GoogleDriveSelectedItem], selecting id: String? = nil) {
        connected = true
        folderPage = nil
        setRows(files, selecting: id)
        table.setAccessibilityLabel("Files chosen in Google Drive")
        report(listingMessage)
    }

    private func showFolder(_ page: GoogleDriveFolderPage, selecting id: String? = nil) {
        connected = true
        folderPage = page
        folderPath.stringValue = page.path.map(Self.visibleName).joined(separator: " › ")
        folderPath.toolTip = folderPath.stringValue
        table.setAccessibilityLabel("Items shared with Traverse in the chosen Google Drive folder")
        setRows(page.items, selecting: id)
        report(listingMessage)
    }

    @objc private func browseInTab() {
        guard browseTabButton.isEnabled, let page = folderPage, let browser = copyBrowser,
              let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        begin("Opening the Google Drive folder in Traverse…") { [self] in
            if try await !openNativeFolder(page, from: browser) { report(listingMessage) }
        }
    }

    private func openNativeFolder(_ page: GoogleDriveFolderPage, from browser: BrowserViewController,
                                  matching visit: UUID? = nil, quietly: Bool = false, named savedName: String? = nil) async throws -> Bool {
        guard !closed, teardown == nil, setup?.isCurrent(in: browser) != false,
              let window, let browserWindow = browser.view.window else { return false }
        func currentPresentation() -> Bool {
            if !quietly { return window.isVisible }
            return !window.isVisible && browser.isActiveCommandPane && browserWindow.isKeyWindow && browserWindow.attachedSheet == nil
        }
        guard currentPresentation() else { return false }
        if let visit, browser.locationVisitID != visit { return false }
        let reconnect = page.showsAccountDrive ? reconnectVisit : nil
        if let reconnect, page.reconnectIdentity != reconnect.identity { throw GoogleDriveFailure.accountChanged }
        let root = try await session.beginBrowser(from: page)
        guard !Task.isCancelled, !closed, teardown == nil, currentPresentation(), folderPage?.id == page.id,
              copyBrowser === browser, browser.view.window === browserWindow,
              setup?.isCurrent(in: browser) != false,
              visit == nil || browser.locationVisitID == visit else {
            await session.closeBrowser(root.browserID)
            return false
        }
        if let reconnect {
            guard reconnectVisit == reconnect, reconnect.isCurrent(in: browser) else {
                await session.closeBrowser(root.browserID)
                return false
            }
        }
        let nickname = savedName ?? page.accountNickname ?? setup?.enteredNickname ?? page.accountDisplayName
        guard installDriveTab(root, in: browser, replacing: reconnect, identity: page.reconnectIdentity, nickname: nickname) else {
            await session.closeBrowser(root.browserID)
            return false
        }
        reconnectVisit = nil
        if setup != nil {
            nicknameRow?.isHidden = true
            if let setupNavigation, let index = window.titlebarAccessoryViewControllers.firstIndex(of: setupNavigation) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            setup = nil
            window.title = accountClient == nil ? "Google Drive" : "Connect Google Drive"
        }
        window.orderOut(nil)
        if NSApp.isActive {
            browserWindow.makeKeyAndOrderFront(nil)
            browser.focusBrowserContent()
        }
        return true
    }

    func installRelatedDriveTab(_ root: GoogleDriveFolderLocation, relatedTo source: GoogleDriveBrowserTabController,
                                from origin: BrowserViewController, in browser: BrowserViewController,
                                initialPage: GoogleDriveFolderPage? = nil, revealing itemID: String? = nil, nickname: String? = nil) -> Bool {
        guard !closed, teardown == nil, source.session === session, source.isConnected,
              browserTabs.contains(source), origin.currentGoogleDriveTab === source,
              let window = origin.viewIfLoaded?.window, browser.viewIfLoaded?.window === window else { return false }
        return installDriveTab(root, in: browser, initialPage: initialPage, nickname: nickname, revealing: itemID)
    }

    fileprivate func installDriveTab(_ root: GoogleDriveFolderLocation, in browser: BrowserViewController,
                                     initialPage: GoogleDriveFolderPage? = nil, replacing disconnected: GoogleDriveReconnectVisit? = nil,
                                     identity: GoogleDriveReconnectIdentity? = nil, nickname: String? = nil,
                                     revealing itemID: String? = nil) -> Bool {
        let tab = GoogleDriveBrowserTabController(root: root, session: session, initialPage: initialPage,
            reconnectIdentity: identity, savedConnectionID: savedConnectionID, revealing: itemID)
        browserTabs.add(tab)
        guard browser.installGoogleDriveTab(tab, replacing: disconnected, nickname: nickname) else {
            browserTabs.remove(tab)
            return false
        }
        return true
    }

    private var listingMessage: String {
        if let page = folderPage {
            let count = items.isEmpty ? "No shared items on this page" : "\(items.count) shared with Traverse"
            return "Page \(page.number) · \(count)" + (page.isIncomplete ? " · Partial listing" : "")
        }
        return items.isEmpty ? "Choose a file or folder in your browser." : "\(items.count) chosen from Google Drive."
    }

    private func setRows(_ rows: [GoogleDriveSelectedItem], selecting id: String?) {
        items = rows
        table.reloadData()
        if let id, let index = rows.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        } else { table.deselectAll(nil) }
    }

    private func navigateFolder(_ destination: GoogleDriveFolderPage.Destination, retainingSelection: Bool = false) {
        guard request == nil, editorRequest == nil, teardown == nil, !closed, let folderPage else { return }
        let selection = retainingSelection ? selected?.id : nil
        begin("Checking the Google Drive folder…", checking: true) { [self] in
            let page = try await session.navigate(from: folderPage, to: destination)
            guard !closed, teardown == nil else { return }
            showFolder(page, selecting: selection)
        }
    }

    @objc private func returnToChosenFiles() {
        guard chosenFilesButton.isEnabled, let folderPage else { return }
        begin("Opening chosen files…") { [self] in
            let files = try await session.returnToChosenFiles(from: folderPage)
            guard !closed, teardown == nil else { return }
            showChosenFiles(files)
        }
    }

    @objc private func openParentFolder() { navigateFolder(.parent) }
    @objc private func refreshFolder() { navigateFolder(.firstPage, retainingSelection: true) }
    @objc private func previousFolderPage() { navigateFolder(.previousPage) }
    @objc private func nextFolderPage() { navigateFolder(.nextPage) }

    @objc private func createFolder() {
        guard newFolderButton.isEnabled, let target = currentPublicationTarget() else { return }
        begin("Choosing a Google Drive folder name…") { [self] in
            guard let result = try await GoogleDriveNewItems.create(.folder, to: target) else { report(listingMessage); return }
            await finishFolderPublication(result, from: target.page)
        }
    }

    @objc private func uploadFile() {
        guard uploadButton.isEnabled, let target = currentPublicationTarget() else { return }
        begin("Choosing a local file to upload…") { [self] in
            guard case .file(let result)? = try await GoogleDriveNewItems.upload(to: target, localFiles: localFiles,
                    cloudRoots: { self.copyBrowser?.chosenCloudRoots ?? [] }) else { report(listingMessage); return }
            await finishFolderPublication(result, from: target.page)
        }
    }

    private func currentPublicationTarget() -> GoogleDriveNewItems.Target? {
        guard let page = folderPage, let parent = window, parent.isKeyWindow, parent.attachedSheet == nil else { return nil }
        return .init(page: page, session: session, parent: parent, isCurrent: { [weak self] in
            guard let self else { return false }
            return !closed && teardown == nil && folderPage?.id == page.id
        }, report: { [weak self] message, _ in self?.report(message, checking: true) })
    }

    private func finishFolderPublication(_ result: GoogleDriveCopyOutcome, from page: GoogleDriveFolderPage) async {
        guard !closed, teardown == nil else { return }
        var message = GoogleDriveNewItems.message(for: result)
        if case .created(let id, _, _) = result, !Task.isCancelled,
           let refreshed = try? await session.navigate(from: page, to: .currentPage), !closed, teardown == nil {
            let visible = refreshed.items.contains { $0.id == id }
            showFolder(refreshed, selecting: visible ? id : selected?.id)
            if !visible { message += " The item is outside the current page or filter." }
        }
        if !closed, teardown == nil { report(message) }
    }

    @objc private func reviewPublications() {
        guard reviewButton.isEnabled, let parent = window, parent.isKeyWindow, parent.attachedSheet == nil,
              let state = AppStorageLocations.stateDirectory else { return }
        begin("Checking recorded Google Drive publications…") { [self] in
            let message = try await verifyRecordedPublication(in: parent, history: GoogleDriveCopyHistory(stateDirectory: state))
            if !closed, teardown == nil { report(message ?? listingMessage) }
        }
    }

    @objc private func showConnectionPrivacy() {
        guard privacyButton.isEnabled, let parent = window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Google Drive Privacy and Permissions"
        alert.informativeText = "Choose which items to share with Traverse in your browser. File requests go directly from this Mac to Google. Traverse holds access for this session and Disconnect ends it.\n\n"
            + "Review can verify or forget local records for the selected Drive folder. Manage Google Access opens Google’s controls for revoking Traverse."
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Manage Google Access…")
        alert.beginSheetModal(for: parent) { [weak self] response in
            guard response == .alertSecondButtonReturn, let self, !closed, teardown == nil,
                  let url = URL(string: "https://myaccount.google.com/connections") else { return }
            _ = NSWorkspace.shared.open(url)
        }
    }

    @objc private func openSelectedItem() {
        guard openButton.isEnabled, let selected else { return }
        if selected.isFolder { navigateFolder(.child(selected.id)) }
        else if selected.canViewText { openSnapshot() }
        else { openImageSnapshot(selected, asWorkspacePDF: selected.canPreviewWorkspacePDF) }
    }

    @objc private func previewWorkspacePDF() {
        guard workspacePDFButton.isEnabled, let selected else { return }
        openImageSnapshot(selected, asWorkspacePDF: true)
    }

    private func openImageSnapshot(_ selected: GoogleDriveSelectedItem, asWorkspacePDF: Bool) {
        guard let parent = window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
        let page = folderPage
        begin("Preparing the Google Drive preview…", checking: true) { [self] in
            let snapshot = try await session.readImageSnapshot(id: selected.id, in: page, asWorkspacePDF: asWorkspacePDF)
            try Task.checkCancellation()
            guard !closed, teardown == nil else { return }
            guard parent.isKeyWindow, parent.attachedSheet == nil, self.selected?.id == selected.id,
                  folderPage?.id == page?.id else {
                report("Selection or focus changed. Choose Preview again.")
                return
            }
            let window = imageSnapshot ?? NativeRasterSnapshotWindow(settings: settings, relativeTo: parent)
            imageSnapshot = window
            window.onClose = { [weak self, weak window] in
                if self?.imageSnapshot === window { self?.imageSnapshot = nil }
            }
            ApplicationGoogleDrive.present(snapshot, asWorkspacePDF: asWorkspacePDF, in: window)
            report("Opened a read-only preview.")
        }
    }

    @objc private func openSnapshot() {
        guard !closed, request == nil, editorRequest == nil, teardown == nil, let selected, selected.canViewText else { return }
        if let existing = documents[selected.id] { existing.show(); return }
        guard documents.count < 3 else { report("Close another snapshot to open this file."); return }
        begin("Reading the selected file…", checking: true) { [self] in
            let result = try await session.readTextSnapshot(id: selected.id, in: folderPage)
            try Task.checkCancellation()
            guard !closed, teardown == nil else { return }
            guard self.selected?.id == selected.id else {
                report("Selection changed. Open the new selection to read it.")
                return
            }
            let snapshot = ApplicationGoogleDrive.makeTextSnapshot(result, settings: settings)
            snapshot.didClose = { [weak self] _ in
                self?.documents.removeValue(forKey: selected.id)
                self?.renderControls()
            }
            documents[selected.id] = snapshot
            snapshot.show()
            report("Opened a read-only snapshot.")
        }
    }

    @objc private func activateSelectedFile() {
        if openButton.isEnabled { openSelectedItem() }
        else { openInBrowser() }
    }

    @objc private func openInBrowser() {
        guard browserButton.isEnabled, let selected, window?.isKeyWindow == true else { return }
        begin("Checking the Google viewer link…", checking: true) { [self] in
            let link = try await session.selectedBrowserLink(id: selected.id, in: folderPage)
            try Task.checkCancellation()
            guard !closed, teardown == nil else { return }
            guard window?.isKeyWindow == true, window?.attachedSheet == nil, self.selected?.id == selected.id else {
                report("Selection or focus changed. Choose Open in Browser again.")
                return
            }
            report(NSWorkspace.shared.open(link) ? "Opened the selected file in your browser."
                                                  : "Your browser could not be opened.")
        }
    }

    @objc private func compareWithLatest() {
        guard compareButton.isEnabled, let selected, let snapshot = documents[selected.id],
              window?.isKeyWindow == true else { return }
        begin("Checking the selected file for changes…", checking: true) { [self] in
            let latest = try await session.readTextSnapshot(id: selected.id, in: folderPage)
            try Task.checkCancellation()
            guard !closed, teardown == nil else { return }
            guard let parent = window, parent.isKeyWindow, parent.attachedSheet == nil, self.selected?.id == selected.id,
                  documents[selected.id] === snapshot, let baseline = snapshot.capturedContents else {
                report("Selection or focus changed. Choose Compare with Latest again.")
                return
            }
            guard baseline.encoded != latest.contents.encoded else {
                report("The selected file still matches the open snapshot.")
                return
            }
            let (review, opened) = ApplicationGoogleDrive.showComparison(of: snapshot, baseline: baseline, latest: latest,
                in: parent, settings: settings, reusing: comparison)
            comparison = review
            review.didClose = { [weak self, weak review] in
                if self?.comparison === review { self?.comparison = nil }
            }
            report(opened ? "Opened the comparison." : "The comparison is busy. Try again when it’s ready.")
        }
    }

    private func begin(_ message: String, checking: Bool = false,
                       operation: @escaping @MainActor () async throws -> Void) {
        request = Task { [self] in
            defer {
                browserApproval = nil
                request = nil
                activityVisit = nil
                activity.show(false)
                renderControls()
            }
            do { try await operation() }
            catch {
                guard !closed, teardown == nil else { return }
                report(Task.isCancelled ? "Stopped." : (error as? GoogleDriveFailure)?.userMessage
                    ?? (error as? FileOperationFailure)?.userMessage
                    ?? GoogleDriveFailure.serviceUnavailable.userMessage)
            }
        }
        report(message, checking: checking)
    }

    func publishDraft(_ contents: TextDocumentValue, in owner: NSWindow, suggestedName: String,
                      history: GoogleDriveCopyHistory, currentTab: GoogleDriveBrowserTabController?,
                      origin: GoogleDriveDraftOrigin?,
                      whileCurrent draftIsCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        try await editorAction { [self] in
            let editorIsCurrent: @MainActor @Sendable () -> Bool = {
                draftIsCurrent() && owner.isVisible && owner.isKeyWindow && owner.attachedSheet == nil
                    && !self.closed && self.teardown == nil
            }
            guard editorIsCurrent() else { return nil }
            if let origin {
                guard let tab = origin.tab, browserTabs.contains(tab), tab.isConnected else {
                    return "This draft’s Google Drive connection is closed. Your local draft is still here."
                }
                if case .sharedDrive(let folder) = origin.destination {
                    guard let target = tab.draftDestination(in: owner, matching: folder, isConnected: editorIsCurrent) else { return "Open this draft’s original Shared Drive folder in Traverse to publish a copy there." }
                    return try await publishNativeDraft(contents, suggestedName: suggestedName, to: target, using: tab, history: history)
                }
                guard case .myDrive(let destination) = origin.destination else { throw GoogleDriveFailure.changed }
                let targetIsCurrent: @MainActor @Sendable () -> Bool = {
                    editorIsCurrent() && self.browserTabs.contains(tab) && tab.isConnected
                }
                @MainActor func requireCurrent() throws {
                    try Task.checkCancellation()
                    guard targetIsCurrent() else { throw GoogleDriveFailure.changed }
                }
                try requireCurrent()
                let target = try await tab.session.observePublicationDestination(destination)
                try requireCurrent()
                let folderName = target.folderPath.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
                guard let name = await GoogleDriveNewItems.chooseDraftName(suggestedName, in: owner, folderName: folderName) else { return nil }
                try requireCurrent()
                let result = try await tab.session.publishNewTextCopy(contents, named: name, in: target, history: history,
                    confirming: targetIsCurrent)
                tab.presentEditorPublication(result, in: origin.folder)
                return GoogleDriveNewItems.message(for: result)
            }
            if let nativeTab = currentTab, browserTabs.contains(nativeTab), nativeTab.isConnected {
                guard let target = nativeTab.draftDestination(in: owner, isConnected: editorIsCurrent) else { throw GoogleDriveFailure.unsupportedItem }
                return try await publishNativeDraft(contents, suggestedName: suggestedName, to: target, using: nativeTab, history: history)
            }
            guard let destination = try await chooseDriveFolder(in: owner), editorIsCurrent() else { return nil }
            let folderName = Self.visibleName(destination.name)
            let detail = "The new file uses the sharing settings of \(folderName). Drive can contain more than one file with the same name."
            guard let name = await EditorCopyNameChooser.choose(in: owner, title: "Publish a new Google Drive copy", detail: detail,
                name: suggestedName, label: "Google Drive copy name", action: "Publish Copy"),
                editorIsCurrent() else { return nil }
            try Task.checkCancellation()
            let result = try await session.publishNewTextCopy(contents, named: name, in: destination, history: history,
                confirming: editorIsCurrent)
            return GoogleDriveNewItems.message(for: result)
        }
    }

    private func publishNativeDraft(_ contents: TextDocumentValue, suggestedName: String, to target: GoogleDriveNewItems.Target,
                                    using tab: GoogleDriveBrowserTabController, history: GoogleDriveCopyHistory) async throws -> String? {
        if target.page.isSharedDriveBrowser, contents.encoded.count > GoogleDriveSession.maximumTextBytes {
            return "This Shared Drive draft is over 64 KiB. Save it locally and use Upload File."
        }
        guard let result = try await GoogleDriveNewItems.publishDraft(contents, suggestedName: suggestedName, to: target,
            history: history) else { return nil }
        if let folder = target.page.browserPath.last { tab.presentEditorPublication(result, in: folder) }
        return GoogleDriveNewItems.message(for: result)
    }

    private enum NativeCopyReview {
        case draft(GoogleDrivePublicationFolder), currentPage(GoogleDriveFolderPage)
    }

    func reviewCopies(in owner: NSWindow, history: GoogleDriveCopyHistory, currentTab: GoogleDriveBrowserTabController?,
                      origin: GoogleDriveDraftOrigin?) async throws -> String? {
        try await editorAction { [self] in
            if let origin {
                guard let tab = origin.tab, browserTabs.contains(tab), tab.isConnected else {
                    return "The original Google Drive connection is closed. Open the intended folder to review its activity."
                }
                switch origin.destination {
                case .myDrive(let folder):
                    return try await reviewNativeCopies(in: owner, history: history, tab: tab, scope: .draft(folder))
                case .sharedDrive(let folder):
                    guard let page = tab.copyReviewPage, page.browserPath.last == folder else {
                        return "Open this draft’s original Shared Drive folder in Traverse to review its activity."
                    }
                    return try await reviewNativeCopies(in: owner, history: history, tab: tab, scope: .currentPage(page))
                }
            }
            if let currentTab, browserTabs.contains(currentTab), let page = currentTab.copyReviewPage {
                return try await reviewNativeCopies(in: owner, history: history, tab: currentTab, scope: .currentPage(page))
            }
            if accountClient != nil { return "Open the intended Google Drive folder in Traverse to review its activity." }
            return try await verifyRecordedPublication(in: owner, history: history)
        }
    }

    private func reviewNativeCopies(in owner: NSWindow, history: GoogleDriveCopyHistory,
                                    tab: GoogleDriveBrowserTabController, scope: NativeCopyReview) async throws -> String? {
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard owner.isVisible, owner.isKeyWindow, owner.attachedSheet == nil, !closed, teardown == nil,
                  browserTabs.contains(tab), tab.isConnected else { throw GoogleDriveFailure.changed }
            if case .currentPage(let page) = scope, tab.copyReviewPage?.id != page.id { throw GoogleDriveFailure.changed }
        }
        try requireCurrent()
        let records = switch scope {
        case .draft(let folder): try await session.copyReviews(in: folder, history: history)
        case .currentPage(let page): try await session.copyReviews(in: page, history: history)
        }
        try requireCurrent()
        guard !records.isEmpty else { return "No Google Drive publications in this folder need review." }
        guard let choice = await GoogleDriveNewItems.chooseReview(records, in: owner, canForget: false) else { return nil }
        try requireCurrent()
        let outcome: GoogleDriveCopyOutcome
        let folder: GoogleDriveFolderLocation
        switch scope {
        case .draft(let bound):
            folder = bound.location
            outcome = try await session.verifyCopy(choice.record, in: bound, history: history)
        case .currentPage(let page):
            guard let location = page.browserPath.last, let verified = try await session.verifyCopy(choice.record, in: page, history: history) else {
                throw GoogleDriveFailure.changed
            }
            folder = location
            outcome = verified
        }
        tab.presentEditorPublication(outcome, in: folder, reviewedOnlyRecord: records.count == 1)
        return GoogleDriveNewItems.message(for: outcome)
    }

    private func verifyRecordedPublication(in owner: NSWindow, history: GoogleDriveCopyHistory) async throws -> String? {
        let scope: GoogleDrivePickerCopyScope
        if let page = folderPage { scope = .currentPage(page) }
        else if let destination = try await chooseDriveFolder(in: owner, verificationOnly: true) { scope = .selectedFolder(destination) }
        else { return nil }
        func requireCurrent() throws {
            try Task.checkCancellation()
            guard owner.isVisible, owner.isKeyWindow, owner.attachedSheet == nil, !closed, teardown == nil else {
                throw GoogleDriveFailure.changed
            }
            if case .currentPage(let page) = scope, folderPage?.id != page.id { throw GoogleDriveFailure.changed }
        }
        try requireCurrent()
        let records = try await session.pickerCopyReviews(in: scope, history: history)
        try requireCurrent()
        if records.isEmpty { return "No local Drive activity for this account and folder needs review." }
        guard let choice = await GoogleDriveNewItems.chooseReview(records, in: owner, canForget: true,
                currentFolderIDs: Set(records.map(\.id))) else { return nil }
        try requireCurrent()
        if choice.forget {
            guard await GoogleDriveNewItems.confirmForgetting(choice.record, in: owner) else { return nil }
            try requireCurrent()
            try await session.forgetPickerCopyReview(choice.record, in: scope, history: history)
            return "Forgot the local verification record."
        }
        switch scope {
        case .currentPage(let page):
            guard let result = try await session.verifyCopy(choice.record, in: page, history: history) else { throw GoogleDriveFailure.changed }
            return GoogleDriveNewItems.message(for: result)
        case .selectedFolder(let destination):
            let result = try await session.verifyCopy(choice.record, in: destination, history: history)
            return GoogleDriveNewItems.message(for: result)
        }
    }

    private func editorAction(_ operation: @escaping @MainActor () async throws -> String?) async throws -> String? {
        guard request == nil, editorRequest == nil, teardown == nil, !closed else { throw GoogleDriveFailure.serviceUnavailable }
        let task = Task { try await operation() }
        editorRequest = task
        report("Google Drive is open in the editor.")
        defer {
            editorRequest = nil
            if teardown == nil && !closed { report(listingMessage) }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func chooseDriveFolder(in owner: NSWindow, verificationOnly: Bool = false) async throws -> GoogleDriveCopyDestination? {
        guard accountClient == nil else { throw GoogleDriveFailure.changed }
        guard owner.isVisible, owner.attachedSheet == nil, !closed, teardown == nil else { return nil }
        if !GoogleDriveDesktopPicker.validClientID(clientID) {
            guard let id = await EditorCopyNameChooser.choose(in: owner, title: "Connect to Google Drive",
                detail: "Enter the registered Google Desktop app client ID to choose a folder in your browser.",
                name: "", label: "Google Desktop app client ID", action: "Choose Folder in Browser…"),
                owner.isVisible, !closed, teardown == nil else { return nil }
            let candidate = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard GoogleDriveDesktopPicker.validClientID(candidate) else { throw GoogleDriveFailure.invalidConfiguration }
            clientField.stringValue = candidate
        }
        let (picker, response, secret) = try await chooseDriveItem(.folder, in: owner)
        let destination = try await session.selectCopyDestination(picker, callback: response, clientSecret: secret,
            verificationOnly: verificationOnly)
        connected = true
        return destination
    }

    private func chooseDriveItem(_ selection: GoogleDriveDesktopPicker.Selection, in owner: NSWindow) async throws
        -> (GoogleDriveDesktopPicker, GoogleDriveDesktopPicker.Callback, GoogleDriveDesktopPicker.ClientSecret?) {
        let client = clientID
        guard GoogleDriveDesktopPicker.validClientID(client) else { throw GoogleDriveFailure.invalidConfiguration }
        let secret = try await Self.chooseDriveTestSecret(in: owner)
        try Task.checkCancellation()
        guard owner.isVisible, !closed, teardown == nil else { throw GoogleDriveFailure.selectionCancelled }
        let kind = selection == .folder ? "folder" : "file"
        report("Finish choosing one \(kind) in your browser.")
        let (picker, response) = try await GoogleDriveDesktopPicker.choose(clientID: client, selection: selection) {
            [weak self, weak owner] url in
            guard let self, let owner, !closed, !Task.isCancelled, teardown == nil, owner.isVisible else { return false }
            return NSWorkspace.shared.open(url)
        }
        try Task.checkCancellation()
        guard owner.isVisible, !closed, teardown == nil else { throw GoogleDriveFailure.selectionCancelled }
        return (picker, response, secret)
    }

    private static func chooseDriveTestSecret(in owner: NSWindow) async throws -> GoogleDriveDesktopPicker.ClientSecret? {
        let alert = NSAlert()
        alert.messageText = "Google Drive Test Credentials"
        alert.informativeText = "If your Desktop OAuth client requires a client secret, enter it for this sign-in. Traverse does not save it."
        let field = NSSecureTextField(frame: .init(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Desktop client secret"
        field.setAccessibilityLabel("Desktop client secret")
        alert.accessoryView = field
        alert.addButton(withTitle: "Continue in Browser")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        defer {
            field.abortEditing()
            field.stringValue = ""
        }
        let response = await ApplicationGoogleDrive.presentSheet(alert, in: owner)
        try Task.checkCancellation()
        guard response == .alertFirstButtonReturn else { throw GoogleDriveFailure.selectionCancelled }
        field.validateEditing()
        let entered = field.stringValue
        guard !entered.isEmpty else { return nil }
        guard let secret = GoogleDriveDesktopPicker.ClientSecret(entered) else { throw GoogleDriveFailure.invalidDesktopClientSecret }
        return secret
    }

    @objc private func stopRequest() {
        browserApproval = nil
        request?.cancel()
        editorRequest?.cancel()
        report("Stopping…", checking: activityVisit != nil)
    }

    @objc private func disconnect() { _ = endSession() }

    func disconnectFromBrowserTab(_ tab: GoogleDriveBrowserTabController) {
        guard browserTabs.contains(tab), tab.isConnected else { return }
        _ = endSession()
    }

    private func endSession() -> Task<Void, Never> {
        if let teardown { return teardown }
        browserApproval = nil
        let running = request
        let editor = editorRequest
        running?.cancel()
        nativeApproval.cancel()
        editor?.cancel()
        let browserDrains = browserTabs.allObjects.map { $0.connectionDidClose() }
        browserTabs.removeAllObjects()
        let closing = Task { [self] in
            await session.disconnect()
            await running?.value
            _ = await editor?.result
            for drain in browserDrains { await drain.value }
            await comparison?.closeAndDrain()
            await imageSnapshot?.closeAndDrain()
            for document in Array(documents.values) { await document.closeAndDrain() }
            items.removeAll()
            folderPage = nil
            connected = false
            savedConnectionID = nil
            clientField.stringValue = ""
            table.reloadData()
            table.setAccessibilityLabel("Files chosen in Google Drive")
            teardown = nil
            report(accountClient == nil ? "Disconnected. Choose a file or folder to start a new session." : "Disconnected from Google Drive.")
        }
        teardown = closing
        report("Disconnecting…")
        return closing
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        browserApproval = nil
        request?.cancel()
        nativeApproval.cancel()
        editorRequest?.cancel()
        didClose?()
    }

    func closeAndDrain() async { await endSession().value }
    func controlTextDidChange(_ notification: Notification) { renderControls() }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableViewSelectionDidChange(_ notification: Notification) { renderControls() }

    #if DEBUG
    func verifyAccountControls() -> Bool {
        guard accountClient != nil, let view = window?.contentView, window?.isVisible == false else { return false }
        view.layoutSubtreeIfNeeded()
        guard signInButton.isEnabled, signInButton.isDescendant(of: view), signInButton.title == "Connect Google Drive",
              signInButton.keyEquivalent == "\r", accountCloseButton.keyEquivalent == "\u{1b}",
              keepSignedIn.isDescendant(of: view), keepSignedIn.state == .on,
              accountNickname.isDescendant(of: view), accountNickname.isEnabled,
              !clientField.isDescendant(of: view), !chooseFolderButton.isDescendant(of: view),
              disconnectButton.isHidden,
              activity.isDescendant(of: view), activity.style == .spinning,
              !activity.showsActivityForVerification, stopButton.isHidden else { return false }
        keepSignedIn.state = .off
        renderControls()
        guard signInButton.title == "Connect Google Drive", !keepSignedIn.isHidden, keepSignedIn.isEnabled else { return false }
        keepSignedIn.state = .on
        renderControls()
        let generatedAttempt = Task<Void, Never> {}
        request = generatedAttempt
        defer {
            generatedAttempt.cancel()
            browserApproval = nil
            request = nil
            report("Sign-in stopped.")
        }
        report("Continue signing in to Google in your browser.", checking: true)
        guard !signInButton.isEnabled && !stopButton.isHidden && stopButton.isEnabled
            && stopButton.keyEquivalent == "\u{1b}" && accountCloseButton.isHidden
            && !keepSignedIn.isEnabled && activityVisit != nil,
            let address = URL(string: "https://accounts.example.test/approve/generated"), let browser = copyBrowser else { return false }
        browserApproval = .init(address: address, visit: UUID())
        renderControls()
        guard !signInButton.isEnabled && currentBrowserApproval == nil else { return false }
        browserApproval = .init(address: address, visit: browser.locationVisitID)
        renderControls()
        guard signInButton.isEnabled && signInButton.title == "Open Browser Again" && signInButton.keyEquivalent.isEmpty
            && signInButton.action == #selector(reopenAccountBrowser) && currentBrowserApproval?.address == address
            && !keepSignedIn.isEnabled else { return false }
        browserApproval = nil
        report("Checking My Drive…", checking: true)
        guard !signInButton.isEnabled && signInButton.action == #selector(connectAccount) else { return false }
        browserApproval = .init(address: address, visit: browser.locationVisitID)
        stopRequest()
        return generatedAttempt.isCancelled && browserApproval == nil && currentBrowserApproval == nil && !signInButton.isEnabled
    }

    func verifyInitialControls() -> Bool {
        window?.contentView?.layoutSubtreeIfNeeded()
        guard window?.isVisible == false, table.numberOfRows == 0, clientField.isEnabled,
              !chooseButton.isEnabled, !chooseFolderButton.isEnabled, folderBar.isHidden,
              !stopButton.isEnabled, !openButton.isEnabled,
              !downloadButton.isEnabled, !editButton.isEnabled, !compareButton.isEnabled, !browserButton.isEnabled, !disconnectButton.isEnabled,
              !activity.showsActivityForVerification,
              privacyButton.isEnabled, privacyButton.accessibilityLabel() == "Google Drive Privacy and Permissions" else {
            return false
        }
        clientField.stringValue = "000-generated.apps.googleusercontent.com"
        renderControls()
        return chooseButton.isEnabled && chooseFolderButton.isEnabled && request == nil && documents.isEmpty && !openButton.isEnabled
    }

    func verifyFolderPresentation() -> Bool {
        guard let window, let content = window.contentView else { return false }
        let presentation = InterfacePresentation.shared
        let previousSettings = presentation.settings
        let originalSize = settings.interfaceSize
        presentation.bind(settings)
        defer {
            settings.interfaceSize = originalSize
            if let previousSettings { presentation.bind(previousSettings) }
        }
        showFolder(.generatedForPresentation())
        for percent in [100, 150] {
            settings.interfaceSize = .init(percent)
            content.layoutSubtreeIfNeeded()
            guard !folderBar.isHidden, folderBar.bounds.width > 0,
                  nextPageButton.frame.maxX <= folderBar.bounds.maxX + 1,
                  downloadButton.superview.map({ downloadButton.frame.maxX <= $0.bounds.maxX + 1 }) == true,
                  folderPath.frame.width > 70,
                  chosenFilesButton.isEnabled, parentButton.isEnabled, newFolderButton.isEnabled, uploadButton.isEnabled,
                  previousPageButton.isEnabled, nextPageButton.isEnabled,
                  status.stringValue == "Page 2 · 4 shared with Traverse · Partial listing" else { return false }
        }
        table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        renderControls()
        guard openButton.isEnabled, openButton.title == "Open Folder", !editButton.isEnabled, !downloadButton.isEnabled else { return false }
        table.selectRowIndexes(.init(integer: 1), byExtendingSelection: false)
        renderControls()
        guard openButton.isEnabled, openButton.title == "Open Snapshot", workspacePDFButton.isEnabled,
              !workspacePDFButton.isHidden, !downloadButton.isEnabled else { return false }
        table.selectRowIndexes(.init(integer: 2), byExtendingSelection: false)
        renderControls()
        guard openButton.isEnabled, openButton.title == "Preview", !editButton.isEnabled, downloadButton.isEnabled,
              workspacePDFButton.isHidden else { return false }
        table.selectRowIndexes(.init(integer: 3), byExtendingSelection: false)
        renderControls()
        return openButton.isEnabled && openButton.title == "Open Snapshot"
            && editButton.isEnabled && editButton.title == "Edit First Sheet as CSV…"
            && !downloadButton.isEnabled && !workspacePDFButton.isHidden && workspacePDFButton.isEnabled
            && request == nil && editorRequest == nil
    }
    #endif

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        let value: String
        if tableColumn?.identifier.rawValue == "name" { value = Self.visibleName(item.name) }
        else {
            switch item.textRepresentation {
            case .originalText: value = "Text"
            case .googleDocsMarkdown: value = "Markdown"
            case .googleSheetsCSV: value = "First Sheet"
            case .googleSlidesText: value = "Slide Text"
            case nil: value = if item.isFolder { "Folder" }
                else if item.canPreviewImage { "Preview" }
                else if item.canPreviewWorkspacePDF { "PDF Preview" }
                else { "Browser" }
            }
        }
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    private static func visibleName(_ name: String) -> String {
        GoogleDriveFolderLocation.visibleName(name)
    }

}

extension BrowserViewController {
    var canOpenGoogleDrive: Bool {
        ApplicationGoogleDrive.available && !ApplicationGoogleDrive.shared.isClosing && canOpenCloudFolder
    }

    func reconnectGoogleDrive() {
        guard canOpenGoogleDrive, isGoogleDriveLocation, currentGoogleDriveTab?.isConnected != true else { return }
        ApplicationGoogleDrive.shared.reconnect(from: self)
    }

    @objc func openGoogleDrive(_ sender: Any?) {
        guard canOpenGoogleDrive else { return }
        if ApplicationGoogleDrive.offersAccountConnection {
            ApplicationGoogleDrive.shared.show(from: self)
            return
        }
        if let tab = currentGoogleDriveTab, tab.isConnected {
            tab.showFolderActions(at: connectionIndicator)
            return
        }
        if focusConnectedGoogleDrive() { return }
        ApplicationGoogleDrive.shared.show(from: self)
    }
}
