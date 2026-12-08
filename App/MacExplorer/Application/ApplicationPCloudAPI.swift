import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor final class ApplicationPCloudAPI {
    static let shared = ApplicationPCloudAPI()

    private static var registeredClientKey: String? {
        let infoKey: String
        if PreviewCloudConnections.profile != nil {
            infoKey = "TraversePCloudPreviewClientKey"
        } else if DirectCloudConnections.available {
            guard DirectCloudConnections.hasNativeCallbacks(in: Bundle.main) else { return nil }
            infoKey = "TraversePCloudClientKey"
        } else if AppFeatureAvailability.policy.edition == .development {
            infoKey = "TraversePCloudAPIClientKey"
        } else {
            return nil
        }
        guard let key = Bundle.main.object(forInfoDictionaryKey: infoKey) as? String,
              let scheme = PCloudRESTConsent.callbackScheme(for: key),
              let registrations = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]],
              registrations.contains(where: { ($0["CFBundleURLSchemes"] as? [String])?.contains(scheme) == true })
        else { return nil }
        return key
    }

    static var available: Bool { registeredClientKey != nil }

    typealias Shortcut = PCloudRESTSavedConnection.SavedShortcut

    private let vault: PCloudRESTSavedConnection? = {
        guard ApplicationPCloudAPI.available else { return nil }
        if let profile = PreviewCloudConnections.profile {
            return .previewLoginKeychain(profile: profile.id, storage: profile.storage)
        }
        if DirectCloudConnections.available {
            return .directLoginKeychain()
        }
        return .developmentLoginKeychain()
    }()
    private let approval = NativeBrowserApproval()
    private var connecting: Task<Void, Never>?
    private var openingShortcut: Shortcut?
    private var shortcutManagement: (id: UUID, shortcutID: UUID, task: Task<Void, Never>)?
    private var shortcutObservation: (id: UUID, task: Task<Void, Never>)?
    private var checkedShortcuts = false
    private var savedShortcuts: [Shortcut] = []
    private var connections: [UUID: PCloudAPITabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var closing: Bool { drains.isClosing }

    var hasManagedSession: Bool {
        connecting != nil || !connections.isEmpty || drains.hasPendingDrains || shortcutObservation != nil || shortcutManagement != nil
    }

    #if DEBUG
    var generatedVault: PCloudRESTSavedConnection?
    var generatedReconnectRequest: (@Sendable (URLRequest, Int) async throws -> (Int, Data))?
    #endif

    private func credentialStore(for browser: BrowserViewController) -> PCloudRESTSavedConnection? {
        if browser.isVerificationSession {
            #if DEBUG
            if browser.isControlledVerification { return generatedVault }
            #endif
            return nil
        }
        return vault
    }

    func shortcuts(in browser: BrowserViewController) -> [Shortcut] {
        credentialStore(for: browser) == nil ? [] : savedShortcuts
    }

    func loadSavedShortcutsIfNeeded() {
        guard !checkedShortcuts, let vault else { return }
        refreshSavedShortcuts(in: vault)
    }

    private func refreshSavedShortcuts(in vault: PCloudRESTSavedConnection) {
        guard !closing, !ApplicationFileActivity.gate.isClosed else { return }
        checkedShortcuts = true
        let prior = shortcutObservation?.task
        prior?.cancel()
        let id = UUID()
        let task = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            defer {
                if shortcutObservation?.id == id { shortcutObservation = nil }
            }
            guard !Task.isCancelled, !closing, !ApplicationFileActivity.gate.isClosed else { return }
            guard let result = try? await vault.savedShortcuts() else {
                if shortcutObservation?.id == id, !Task.isCancelled { checkedShortcuts = false }
                return
            }
            guard !Task.isCancelled, !closing, shortcutObservation?.id == id else { return }
            showSavedShortcuts(result)
        }
        shortcutObservation = (id, task)
    }

    private func showSavedShortcuts(_ shortcuts: [Shortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        for browser in ApplicationOperationCoordinator.shared.liveBrowsers where browser.isViewLoaded && !browser.isBrowserSuspended {
            browser.updateSidebarVolumes()
        }
    }

    func show(from browser: BrowserViewController, setup: NetworkConnectionSetup? = nil) {
        guard let key = Self.registeredClientKey else { return }
        show(from: browser, setup: setup, key: key, authorize: { [approval] consent, window in
            try await approval.authorize(consent.authorizationURL, callbackScheme: consent.callbackScheme, in: window)
        }, makeSession: { grant, writes, trash in
            try PCloudRESTSession(grant: grant, allowingFolderCreation: writes, allowingFileUpload: writes,
                                 allowingNestedLocalUploads: writes, allowingFileTrash: trash)
        })
    }

    private func show(from browser: BrowserViewController, setup: NetworkConnectionSetup?, key: String,
                      authorize: @escaping @MainActor (PCloudRESTConsent, NSWindow) async throws -> URL,
                      makeSession: @escaping @MainActor (PCloudRESTGrant, Bool, Bool) throws -> PCloudRESTSession) {
        guard (AppFeatureAvailability.policy.edition == .development || PreviewCloudConnections.available || DirectCloudConnections.available), !closing, connecting == nil,
              !ApplicationFileActivity.gate.isClosed, browser.canAddNetworkConnection,
              browser.canOpenBrowserTab, setup?.isCurrent(in: browser) != false,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let tab = browser.activeID, visit = browser.locationVisitID
        let vault = credentialStore(for: browser)
        connecting = Task { [weak self, weak browser, weak window] in
            defer { self?.connecting = nil }
            guard let self, let browser, let window else { return }
            @MainActor func ownsVisit() -> Bool {
                !closing && !ApplicationFileActivity.gate.isClosed && browser.canAddNetworkConnection && browser.canOpenBrowserTab
                    && browser.activeID == tab && browser.locationVisitID == visit && !browser.isBrowserSuspended
                    && window.attachedSheet == nil && browser.viewIfLoaded?.window === window
            }
            @MainActor func canFinish() -> Bool { !Task.isCancelled && ownsVisit() }
            let sheet = NSAlert()
            sheet.messageText = "Connect to pCloud"
            sheet.informativeText = "Sign in on pCloud’s website, then browse your files in Traverse."
            sheet.addButton(withTitle: "Connect")
            sheet.addButton(withTitle: "Cancel")
            let allowFolders = NSButton(checkboxWithTitle: "Allow creating folders and uploading copies", target: nil, action: nil)
            allowFolders.state = .on
            allowFolders.toolTip = "Create files and upload copies inside your own pCloud folders. New Folder is available in the root and folders directly inside it."
            let allowTrash = NSButton(checkboxWithTitle: "Allow moving files to pCloud Trash", target: nil, action: nil)
            allowTrash.state = .on
            allowTrash.toolTip = "Move private files you own to pCloud Trash after confirmation."
            let remember = NSButton(checkboxWithTitle: "Remember this pCloud sign-in on this Mac", target: nil, action: nil)
            remember.state = .on
            remember.toolTip = "Keep this sign-in and its permissions in Keychain."
            let nameField = NSTextField(string: "")
            nameField.placeholderString = "Connection name (optional)"
            nameField.setAccessibilityLabel("Connection name")
            nameField.identifier = .init("pcloud-api-nickname")
            let fields = NSStackView(views: [allowFolders, allowTrash])
            if vault != nil { fields.addArrangedSubview(remember) }
            if let setup { fields.addArrangedSubview(setup.nicknameRow(rememberedWithConnection: vault != nil)) }
            else if vault != nil { fields.addArrangedSubview(nameField) }
            fields.orientation = .vertical
            fields.alignment = .leading
            fields.spacing = 8
            let height: CGFloat = vault != nil ? 120 : setup == nil ? 50 : 87
            fields.frame = .init(x: 0, y: 0, width: InterfaceMetrics.points(340), height: InterfaceMetrics.points(height))
            if setup == nil, vault != nil { nameField.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true }
            sheet.accessoryView = fields
            guard await pCloudResponse(sheet, in: window) == .alertFirstButtonReturn, canFinish() else { return }
            nameField.validateEditing()
            let nickname = setup?.enteredNickname ?? ConnectionNickname.normalized(nameField.stringValue)
            let wantsRemember = remember.state == .on
            let allowsCreation = allowFolders.state == .on
            let allowsTrash = allowTrash.state == .on
            browser.showStatusContext("pCloud · Connecting…", action: browser.currentStatusAction(title: "Stop",
                description: "Stop connecting to pCloud") { [weak self] _ in self?.connecting?.cancel() })
            var installed = false
            var message: String?
            defer {
                if ownsVisit(), !installed {
                    browser.updateConnectionStatusIndicator()
                    if let message { browser.status.stringValue = message }
                }
            }
            var activeConsent: PCloudRESTConsent?
            var session: PCloudRESTSession?
            do {
                let consent = try PCloudRESTConsent(clientKey: key)
                activeConsent = consent
                let callback = try await authorize(consent, window)
                guard canFinish() else { await consent.cancel(); return }
                let grant = try await consent.accept(callback)
                guard canFinish() else { return }
                let authorized = try makeSession(grant, allowsCreation, allowsTrash)
                session = authorized
                let page = try await authorized.openRoot()
                var shortcut: Shortcut?, saveFailed = false
                if wantsRemember, let vault {
                    await shortcutObservation?.task.value
                    guard canFinish() else { await authorized.disconnect(); return }
                    do {
                        let saved = try await authorized.rememberConnection(in: vault, from: page, nickname: nickname,
                            retainingWriteAccess: allowsCreation, retainingFileTrash: allowsTrash)
                        shortcut = saved
                        showSavedShortcuts(savedShortcuts.filter { $0.id != saved.id } + [saved])
                    } catch { saveFailed = true }
                    refreshSavedShortcuts(in: vault)
                }
                guard canFinish(), install(authorized, page: page, shortcut: shortcut, nickname: nickname, in: browser) else {
                    await authorized.disconnect()
                    return
                }
                installed = true
                if saveFailed { browser.status.stringValue = "Connected for this session. The pCloud sign-in couldn’t be saved." }
            } catch {
                await activeConsent?.cancel()
                await session?.disconnect()
                guard canFinish() else { return }
                if (error as? NativeBrowserApproval.Failure) == .denied || (error as? PCloudRESTConsentFailure) == .denied {
                    message = "pCloud sign-in was cancelled."
                } else { message = (error as? PCloudRESTFailure)?.userMessage ?? "Traverse couldn’t confirm this pCloud sign-in." }
            }
        }
    }

    @discardableResult
    func openSaved(_ shortcut: Shortcut, from browser: BrowserViewController, openingInThisPane: Bool = false) -> Bool {
        guard !closing, connecting == nil, !ApplicationFileActivity.gate.isClosed,
              shortcutManagement?.shortcutID != shortcut.id, savedShortcuts.contains(shortcut),
              let vault = credentialStore(for: browser), browser.canAddNetworkConnection,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        if openingInThisPane {
            guard browser.canOpenSavedPCloudInThisPane(shortcut) else { return false }
        } else if let owner = browser.savedPCloudAPITab(for: shortcut), browser.focusCloudStorageLocation(.pCloudAPI(owner.root)) {
            return true
        }
        guard browser.canOpenBrowserTab else { return false }

        let guardVisit = BrowserVisitGuard(browser: browser, window: window)
        openingShortcut = shortcut
        browser.showStatusContext("pCloud · Connecting…", action: browser.currentStatusAction(title: "Stop",
            description: "Stop connecting to saved pCloud") { [weak self] _ in self?.connecting?.cancel() })
        connecting = Task { [weak self, weak browser] in
            guard let self else { return }
            defer { openingShortcut = nil; connecting = nil }
            guard let browser else { return }
            @MainActor func ownsVisit() -> Bool { guardVisit.ownsVisit }
            @MainActor func canFinish() -> Bool {
                guardVisit.canFinish(closing: closing, requiresOpenTab: true)
                    && savedShortcuts.contains(shortcut)
                    && (!openingInThisPane || browser.canOpenSavedPCloudInThisPane(shortcut))
            }
            var installed = false
            var message: String?
            defer {
                if ownsVisit(), !installed, !closing {
                    browser.refreshStatus()
                    browser.updateConnectionStatusIndicator()
                    if let message { browser.status.stringValue = message }
                }
            }
            await shortcutObservation?.task.value
            guard canFinish() else { return }
            do {
                let result = try await reconnect(shortcut, in: vault, from: browser)
                if canFinish(), install(result.session, page: result.page, shortcut: shortcut, nickname: shortcut.nickname, in: browser) {
                    installed = true
                    browser.focusBrowserContent()
                    return
                }
                await result.session.disconnect()
            } catch {
                guard canFinish() else { return }
                message = (error as? PCloudRESTFailure)?.userMessage
                    ?? "Couldn’t reopen this pCloud connection. Check its saved sign-in or add it again."
                refreshSavedShortcuts(in: vault)
            }
        }
        return true
    }

    private func reconnect(_ shortcut: Shortcut, in vault: PCloudRESTSavedConnection,
                           from browser: BrowserViewController) async throws -> PCloudRESTSavedConnection.Reconnected {
        #if DEBUG
        if browser.isVerificationSession {
            guard browser.isControlledVerification, let request = generatedReconnectRequest
            else { throw PCloudRESTFailure.unavailable }
            return try await vault.reconnect(shortcut, generatedRequest: request)
        }
        #endif
        return try await vault.reconnect(shortcut)
    }

    private func install(_ session: PCloudRESTSession, page: PCloudRESTFolderPage, shortcut: Shortcut?, nickname: String?,
                         in browser: BrowserViewController) -> Bool {
        guard !closing, connections[page.location.connectionID] == nil else { return false }
        let owner = PCloudAPITabController(session: session, root: page, savedShortcut: shortcut)
        guard browser.installPCloudAPITab(owner, nickname: nickname) else { return false }
        connections[page.location.connectionID] = owner
        return true
    }

    func manage(_ shortcut: Shortcut, from browser: BrowserViewController) {
        guard !closing, shortcutManagement == nil, savedShortcuts.contains(shortcut), let vault = credentialStore(for: browser),
              let window = browser.viewIfLoaded?.window else { return }
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let isCurrent: @MainActor () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return !Task.isCancelled && !closing && !ApplicationFileActivity.gate.isClosed && savedShortcuts.contains(shortcut)
                && browser.canAddNetworkConnection && browser.activeID == tab && browser.locationVisitID == visit
                && browser.viewIfLoaded?.window === window && window.isKeyWindow
        }
        guard let task = browser.manageSavedCloudConnection(named: shortcut.nickname ?? "pCloud API", mark: .webDAV(.pCloud),
            checking: isCurrent,
            adding: { [weak self, weak browser] in if let browser { self?.show(from: browser) } },
            renaming: { [weak self] name in
                guard let self else { return }
                await shortcutObservation?.task.value
                guard isCurrent() else { return }
                defer { refreshSavedShortcuts(in: vault) }
                let updated = try await vault.rename(shortcut, to: name)
                for owner in Array(connections.values) where owner.savedShortcut == shortcut { owner.renameSavedShortcut(updated) }
                showSavedShortcuts(savedShortcuts.map { $0 == shortcut ? updated : $0 })
            }, forgetting: { [weak self] in
                guard let self else { return }
                if openingShortcut?.id == shortcut.id {
                    let pending = connecting
                    pending?.cancel()
                    await pending?.value
                }
                await shortcutObservation?.task.value
                guard isCurrent() else { return }
                defer { refreshSavedShortcuts(in: vault) }
                try await vault.forget(matching: shortcut)
                showSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id })
                for owner in Array(connections.values) where owner.savedShortcut?.id == shortcut.id {
                    owner.closeSavedTab()
                    disconnect(owner)
                }
            }, didFinish: { [weak self] in
                guard let self, shortcutManagement?.id == id else { return }
                shortcutManagement = nil
            }) else { return }
        shortcutManagement = (id, shortcut.id, task)
    }

    func disconnect(_ owner: PCloudAPITabController) {
        let id = owner.root.connectionID
        guard connections[id] === owner else { return }
        connections[id] = nil
        drains.retain(Task { [weak self] in
            await owner.disconnect(refreshingCloudLocations: self?.closing == false)
        })
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: {
                approval.cancel()
                return [connecting, shortcutManagement?.task, shortcutObservation?.task].compactMap { $0 }
            },
            disconnectTabs: { Array(connections.values).forEach(disconnect) }
        )
    }

    #if DEBUG
    func showGenerated(from browser: BrowserViewController,
                       authorize: @escaping @MainActor (PCloudRESTConsent, NSWindow) async throws -> URL,
                       makeSession: @escaping @MainActor (PCloudRESTGrant, Bool, Bool) throws -> PCloudRESTSession) {
        guard browser.isControlledVerification else { return }
        show(from: browser, setup: nil, key: "GeneratedTraverse91", authorize: authorize, makeSession: makeSession)
    }

    func resetGeneratedShortcuts() {
        guard generatedVault != nil, !hasManagedSession else { return }
        showSavedShortcuts([])
        checkedShortcuts = false
    }
    #endif
}

@MainActor func pCloudResponse(_ alert: NSAlert, in window: NSWindow) async -> NSApplication.ModalResponse {
    guard !Task.isCancelled else { return .cancel }
    return await withTaskCancellationHandler {
        await alert.beginSheetModal(for: window)
    } onCancel: {
        Task { @MainActor [weak alert, weak window] in
            guard let alert, let window, window.attachedSheet === alert.window else { return }
            window.endSheet(alert.window, returnCode: .cancel)
        }
    }
}
