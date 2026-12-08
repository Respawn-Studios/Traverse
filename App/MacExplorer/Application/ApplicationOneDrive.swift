import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class ApplicationOneDrive {
    static let shared = ApplicationOneDrive()
    static var available: Bool { client != nil }

    private struct Client {
        enum Scope {
            case development
            case preview(UUID)
            case direct
        }
        let id: String
        let scope: Scope
        var registration: OneDriveConsent.Registration {
            switch scope {
            case .development: .development
            case .preview: .preview
            case .direct: .directPublic
            }
        }

        func makeVault() throws -> OneDriveSavedSignIn {
            switch scope {
            case .development: return try OneDriveSavedSignIn.developmentLoginKeychain(for: id)
            case .preview(let profile): return try OneDriveSavedSignIn.previewLoginKeychain(for: id, profile: profile)
            case .direct: return try OneDriveSavedSignIn.directLoginKeychain(for: id)
            }
        }
    }

    private static var client: Client? {
        guard !GeneratedArchiveDriveReview.requested, !GeneratedDriveImageReview.requested else { return nil }
        let bundle = Bundle.main
        if let profile = PreviewCloudConnections.profile {
            guard let value = bundle.object(forInfoDictionaryKey: "TraverseOneDrivePreviewClientID") as? String,
                  OneDriveConsent.validClientID(value), PreviewCloudConnections.hasNativeCallbacks(in: bundle) else { return nil }
            return .init(id: value, scope: .preview(profile.id))
        }
        if DirectCloudConnections.available {
            guard bundle.bundleIdentifier == DirectCloudConnections.shippingBundleIdentifier,
                  let value = bundle.object(forInfoDictionaryKey: "TraverseOneDriveClientID") as? String,
                  OneDriveConsent.validClientID(value), DirectCloudConnections.hasNativeCallbacks(in: bundle) else { return nil }
            return .init(id: value, scope: .direct)
        }
        guard AppFeatureAvailability.policy.edition == .development, bundle.bundleIdentifier == OneDriveConsent.bundleIdentifier,
              let value = bundle.object(forInfoDictionaryKey: "TraverseOneDrivePersonalPilotClientID") as? String,
              OneDriveConsent.validClientID(value) else { return nil }
        return .init(id: value, scope: .development)
    }

    private var connection: OneDriveConnectionWindow?
    private var tabs: [UUID: OneDriveTabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var shortcutObservation: Task<Void, Never>?
    private var openingShortcut: Task<Void, Never>?
    private var checkedShortcut = false
    private(set) var savedShortcuts: [OneDriveSavedSignIn.SavedShortcut] = []
    var hasManagedSession: Bool { connection != nil || openingShortcut != nil || !tabs.isEmpty || drains.hasPendingDrains }

    func loadSavedShortcutIfNeeded() {
        guard !checkedShortcut else { return }
        refreshSavedShortcut()
    }

    private func refreshSavedShortcut() {
        checkedShortcut = true
        guard let client = Self.client, let vault = try? client.makeVault() else { return }
        shortcutObservation?.cancel()
        shortcutObservation = Task { [weak self] in
            let shortcuts = try? await vault.savedShortcuts()
            guard let self, !Task.isCancelled else { return }
            shortcutObservation = nil
            if let shortcuts { presentSavedShortcuts(shortcuts) } else { checkedShortcut = false }
        }
    }

    private func presentSavedShortcuts(_ shortcuts: [OneDriveSavedSignIn.SavedShortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    func manage(_ shortcut: OneDriveSavedSignIn.SavedShortcut, from browser: BrowserViewController) {
        guard let client = Self.client, let vault = try? client.makeVault() else { return }
        browser.manageSavedCloudConnection(named: shortcut.nickname ?? "OneDrive", mark: .oneDrive,
            checking: { [weak self] in self?.savedShortcuts.contains(shortcut) == true },
            adding: { [weak self, weak browser] in if let browser { self?.show(from: browser) } },
            renaming: { [weak self] name in
                guard let self else { return }
                let updated = try await vault.rename(shortcut, to: name)
                presentSavedShortcuts(savedShortcuts.map { $0 == shortcut ? updated : $0 })
                for pane in ApplicationOperationCoordinator.shared.liveBrowsers where pane.isViewLoaded {
                    pane.updateSavedOneDriveName(updated.nickname, id: updated.id)
                }
                refreshSavedShortcut()
            }, forgetting: { [weak self] in
                guard let self else { return }
                try await vault.forget(matching: shortcut)
                presentSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id })
                for owner in Array(tabs.values) where owner.savedConnectionID == shortcut.id { disconnect(owner) }
                refreshSavedShortcut()
            })
    }

    func show(from browser: BrowserViewController, replacing: OneDriveReconnectVisit? = nil,
              setup: NetworkConnectionSetup? = nil, forThisSession: Bool = false) {
        guard setup?.isCurrent(in: browser) != false, openingShortcut == nil else { return }
        guard let client = Self.client, !browser.isBrowserSuspended, replacing?.isCurrent(in: browser) != false else { return }
        let controller: OneDriveConnectionWindow
        if let connection {
            controller = connection
            guard setup == nil, controller.setup == nil, controller.replacing == replacing, controller.forThisSession == forThisSession else {
                controller.showWindow(nil)
                if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
                return
            }
        } else {
            guard let vault = try? client.makeVault() else { return }
            controller = OneDriveConnectionWindow(clientID: client.id, settings: browser.settings, vault: vault,
                replacing: replacing, setup: setup, registration: client.registration, forThisSession: forThisSession, usesConnectionCatalogue: true)
            connection = controller
            controller.adopt = { [weak self] session, page, browser, saved in
                setup?.isCurrent(in: browser) != false
                    && self?.install(session, page: page, in: browser, replacing: replacing, savedConnectionID: saved) == true
            }
            controller.savedSignInChanged = { [weak self] in self?.refreshSavedShortcut() }
            controller.didClose = { [weak self, weak controller] drain in
                guard let self, connection === controller else { return }
                connection = nil
                if let drain { retainDrain(drain) }
            }
            if let window = controller.window { ToolWindowChrome.position(window, relativeTo: browser.view.window) }
        }
        controller.bind(to: browser)
        controller.showWindow(nil)
        if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
        controller.checkSavedSignIn()
    }

    @discardableResult func openSaved(_ shortcut: OneDriveSavedSignIn.SavedShortcut, from browser: BrowserViewController) -> Bool {
        guard savedShortcuts.contains(shortcut), openingShortcut == nil, connection == nil, browser.canConnectOneDrive,
              browser.isActiveCommandPane, browser.canOpenBrowserTab || browser.savedOneDriveTab(id: shortcut.id) != nil,
              let client = Self.client, let vault = try? client.makeVault(), let window = browser.viewIfLoaded?.window,
              window.isKeyWindow, window.attachedSheet == nil else { return false }
        let origin = browser.activeID, visit = browser.locationVisitID
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop the OneDrive connection") { [weak self] _ in
            self?.openingShortcut?.cancel()
        }
        browser.showStatusContext("OneDrive · Connecting…", action: stop)
        openingShortcut = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { openingShortcut = nil }
            guard let browser, let window else { return }
            @MainActor func inOrigin() -> Bool {
                browser.activeID == origin && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                    && window.isVisible && !browser.isBrowserSuspended && browser.isActiveCommandPane
            }
            @MainActor func mayOpen() -> Bool { !Task.isCancelled && inOrigin() && window.isKeyWindow && window.attachedSheet == nil }
            var opened = false
            defer {
                if !opened, inOrigin() {
                    if Task.isCancelled || !window.isKeyWindow || window.attachedSheet != nil {
                        browser.refreshStatus()
                        browser.updateLocalStatusContext()
                    } else {
                        let reconnect = browser.currentStatusAction(title: "Reconnect…", description: "Open OneDrive sign-in") {
                            ApplicationOneDrive.shared.show(from: $0)
                        }
                        browser.showStatusContext("OneDrive · Saved sign-in unavailable", action: reconnect)
                    }
                }
            }
            do {
                guard mayOpen() else { return }
                if let existing = browser.savedOneDriveTab(id: shortcut.id), try await existing.matchesSavedAccount(shortcut, in: vault) {
                    guard mayOpen() else { return }
                    if browser.focusCloudStorageLocation(.oneDrive(existing.root)) { opened = true; return }
                }
                let session = OneDriveSession()
                do {
                    let page = try await session.connectSaved(from: vault, shortcut: shortcut)
                    refreshSavedShortcut()
                    if mayOpen(), install(session, page: page, in: browser, savedConnectionID: shortcut.id) {
                        opened = true
                        browser.focusBrowserContent()
                        return
                    }
                } catch {
                    await session.disconnect()
                    throw error
                }
                await session.disconnect()
            } catch {
                if !Task.isCancelled { refreshSavedShortcut() }
            }
        }
        return true
    }

    func switchAccount(from tab: OneDriveTabController, in browser: BrowserViewController) {
        guard browser.canConnectOneDrive, browser.currentOneDriveTab === tab, tabs[tab.root.connectionID] === tab,
              tab.isConnected, !tab.isLoading, let window = browser.viewIfLoaded?.window, window.isKeyWindow,
              window.attachedSheet == nil else { return }
        show(from: browser)
    }

    private func install(_ session: OneDriveSession, page: OneDrivePage, in browser: BrowserViewController,
                         replacing: OneDriveReconnectVisit? = nil, savedConnectionID: UUID? = nil) -> Bool {
        guard page.folder.isRoot else { return false }
        return adopt(session, page: page, in: browser, replacing: replacing, savedConnectionID: savedConnectionID)
    }

    func installFolderTab(_ opened: OneDriveFolderTab, from origin: OneDrivePage, selected: OneDriveItem?,
                          in browser: BrowserViewController) -> Bool {
        guard let tab = browser.currentOneDriveTab, tab.page?.id == origin.id, tab.isConnected,
              tabs[origin.folder.connectionID] === tab, opened.matches(selected, from: origin) else { return false }
        let title = browser.tabs[browser.activeIndex].connectionName(for: .oneDrive(origin.folder))
        return adopt(opened.session, page: opened.page, in: browser, savedConnectionID: tab.savedConnectionID, connectionName: title)
    }

    private func adopt(_ session: OneDriveSession, page: OneDrivePage, in browser: BrowserViewController,
                       replacing: OneDriveReconnectVisit? = nil, savedConnectionID: UUID? = nil, connectionName: String? = nil) -> Bool {
        guard tabs[page.folder.connectionID] == nil else { return false }
        let owner = OneDriveTabController(session: session, page: page, savedConnectionID: savedConnectionID)
        let title = connectionName ?? page.connectionNickname ?? (replacing == nil ? page.accountDisplayName : nil)
        guard browser.installOneDriveTab(owner, replacing: replacing, nickname: title) else { return false }
        if let replacing, let old = tabs.removeValue(forKey: replacing.location.connectionID) {
            retainDrain(old.disconnect())
        }
        tabs[page.folder.connectionID] = owner
        return true
    }

    func disconnect(_ tab: OneDriveTabController) {
        guard tabs.removeValue(forKey: tab.root.connectionID) === tab else { return }
        retainDrain(tab.disconnect())
    }

    private func retainDrain(_ drain: Task<Void, Never>) {
        drains.retain(drain)
    }

    func closeAndDrain() async {
        connection?.window?.close()
        await drains.drainAll(
            cancelActive: { [openingShortcut, shortcutObservation].compactMap { $0 } },
            disconnectTabs: { for tab in Array(tabs.values) { disconnect(tab) } }
        )
    }

    #if DEBUG
    func installGenerated(_ session: OneDriveSession, page: OneDrivePage, in browser: BrowserViewController,
                          replacing: OneDriveReconnectVisit? = nil) -> Bool {
        guard browser.isControlledVerification else { return false }
        return install(session, page: page, in: browser, replacing: replacing)
    }

    func verifyConnectionSurface(settings: BrowserSettings, capture: URL, replacing: OneDriveReconnectVisit? = nil) async throws -> Bool {
        let clientID = "722790c5-cebe-4bd4-9dda-bf35a69c01d1"
        let vault = try OneDriveSavedSignIn.developmentLoginKeychain(for: clientID)
        let controller = OneDriveConnectionWindow(clientID: clientID, settings: settings, vault: vault, replacing: replacing)
        guard let window = controller.window, controller.verifyControls() else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do {
            window.appearance = NSAppearance(named: .aqua)
            guard controller.hasSignInArtwork(dark: false) else { window.close(); await drain?.value; return false }
            try await UIVerification.snapshot(window, to: capture)
            window.appearance = NSAppearance(named: .darkAqua)
            guard controller.hasSignInArtwork(dark: true) else { window.close(); await drain?.value; return false }
            let darkCapture = capture.deletingPathExtension().appendingPathExtension("dark.png")
            try await UIVerification.snapshot(window, to: darkCapture)
            guard controller.verifySavedControls() else { window.close(); await drain?.value; return false }
            let savedCapture = capture.deletingLastPathComponent()
                .appendingPathComponent(replacing == nil ? "onedrive-saved-sign-in.png" : "onedrive-reconnect-saved-sign-in.png")
            try await UIVerification.snapshot(window, to: savedCapture)
            result = .success(())
        } catch { result = .failure(error) }
        window.close()
        await drain?.value
        try result.get()
        if replacing == nil {
            let temporary = OneDriveConnectionWindow(clientID: clientID, settings: settings, vault: vault, forThisSession: true)
            var closing: Task<Void, Never>?
            temporary.didClose = { closing = $0 }
            let correct = temporary.verifyTemporaryControls()
            temporary.window?.close()
            await closing?.value
            return correct
        }
        return true
    }
    #endif
}

@MainActor private final class OneDriveConnectionWindow: NSWindowController, NSWindowDelegate {
    private enum SavedState { case unchecked, absent, available, unavailable }

    private let clientID: String
    private let registration: OneDriveConsent.Registration
    private let vault: OneDriveSavedSignIn
    let replacing: OneDriveReconnectVisit?
    let setup: NetworkConnectionSetup?
    let forThisSession: Bool
    private let session = OneDriveSession()
    private let approval = NativeBrowserApproval()
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let nickname = NSTextField(string: "")
    private var nicknameRow: NSView?
    private let primary = MicrosoftApprovalButton()
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let fileChanges = NSButton(checkboxWithTitle: "Allow file changes in OneDrive", target: nil, action: nil)
    private let keepSignedIn = NSButton(checkboxWithTitle: "Keep me signed in on this Mac", target: nil, action: nil)
    private let alternate = NSButton(title: "Use Another Account…", target: nil, action: nil)
    private let rename = NSButton(title: "Rename Connection…", target: nil, action: nil)
    private let forget = NSButton(title: "Forget Saved Sign-In", target: nil, action: nil)
    private let indicator = NativeActivityIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var feedback: NSStackView?
    private var formActions: NSStackView?
    private var consentChoices: NSStackView?
    private var savedActions: NSStackView?
    private weak var browser: BrowserViewController?
    private var pending: Task<Void, Never>?
    private var ready: OneDrivePage?
    private var readySavedConnectionID: UUID?
    private var savedState: SavedState = .unchecked
    private var observedShortcut: OneDriveSavedSignIn.SavedShortcut?
    private let usesConnectionCatalogue: Bool
    private var anotherAccount = false
    private var closed = false
    private var transferred = false
    var adopt: ((OneDriveSession, OneDrivePage, BrowserViewController, UUID?) -> Bool)?
    var didClose: ((Task<Void, Never>?) -> Void)?
    var savedSignInChanged: (() -> Void)?

    init(clientID: String, settings: BrowserSettings, vault: OneDriveSavedSignIn, replacing: OneDriveReconnectVisit? = nil,
         setup: NetworkConnectionSetup? = nil, registration: OneDriveConsent.Registration = .development, forThisSession: Bool = false,
         usesConnectionCatalogue: Bool = false) {
        self.clientID = clientID
        self.registration = registration
        self.vault = vault
        self.replacing = replacing
        self.setup = setup
        self.forThisSession = forThisSession
        self.usesConnectionCatalogue = usesConnectionCatalogue
        let controller = NSViewController()
        controller.view = NSView()
        let title = forThisSession ? "Switch OneDrive Account" : replacing == nil ? "Connect OneDrive" : "Reconnect to OneDrive"
        let window = ToolWindowChrome.makeWindow(title: title, size: .init(width: 476, height: 180),
            minimumSize: .init(width: 430, height: 146), content: controller)
        super.init(window: window)
        window.delegate = self
        setup?.installNavigation(in: window) { [weak self] in
            self.map { $0.pending == nil && !$0.closed } == true
        }
        fileChanges.toolTip = "Microsoft asks for read and write access. Traverse uses it to create folders, upload copies and rename files."
        fileChanges.setAccessibilityIdentifier("onedrive-allow-file-changes")
        keepSignedIn.toolTip = "Save this sign-in in the login Keychain so you can reconnect without another browser prompt."
        keepSignedIn.setAccessibilityIdentifier("onedrive-keep-signed-in")
        fileChanges.state = .on
        if !forThisSession {
            keepSignedIn.state = .on
        }
        primary.target = self
        primary.action = #selector(start)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        cancel.target = self
        cancel.action = #selector(stopOrClose)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        for button in [alternate, rename, forget] { button.target = self; button.bezelStyle = .rounded }
        alternate.action = #selector(useAnotherAccount)
        rename.action = #selector(renameSignIn)
        forget.action = #selector(forgetSignIn)
        let savedActions = stack([alternate, rename, forget], orientation: .vertical, spacing: 6)
        savedActions.alignment = .leading
        self.savedActions = savedActions
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.setAccessibilityLabel("Connecting to OneDrive")
        status.textColor = .secondaryLabelColor
        status.setAccessibilityLabel("OneDrive connection status")
        let feedback = stack([indicator, status], orientation: .horizontal)
        self.feedback = feedback
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = stack([spacer, cancel, primary], orientation: .horizontal)
        formActions = actions
        let choices = stack([fileChanges, keepSignedIn], orientation: .vertical, spacing: 8)
        choices.alignment = .leading
        consentChoices = choices
        nickname.placeholderString = "Optional connection name"
        nickname.setAccessibilityLabel("Connection nickname")
        nickname.setAccessibilityIdentifier("network-connection-nickname")
        nickname.toolTip = "Shown in Traverse and kept when you save this connection in Keychain."
        nickname.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
        let name = setup?.nicknameRow(rememberedWithConnection: true)
            ?? stack([NSTextField(labelWithString: "Name"), nickname], orientation: .horizontal)
        nicknameRow = name
        let body = stack([explanation, name, choices, savedActions, feedback, actions],
            orientation: .vertical, spacing: 12)
        controller.view.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 20),
        ])
        for child in [explanation, choices, feedback, actions] { child.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        ToolWindowChrome.install(in: window, settings: settings)
        window.initialFirstResponder = primary
        update()
    }

    required init?(coder: NSCoder) { nil }

    func bind(to browser: BrowserViewController) { if pending == nil { self.browser = browser } }

    private var usingSavedSignIn: Bool { !forThisSession && savedState == .available && !anotherAccount }

    func checkSavedSignIn() {
        guard !closed, !forThisSession, pending == nil, savedState == .unchecked else { return }
        let id = replacing?.savedConnectionID
        if usesConnectionCatalogue, id == nil {
            savedState = .absent
            update()
            return
        }
        pending = Task { [weak self, vault] in
            defer { self?.pending = nil; self?.update() }
            do {
                let shortcut = try await vault.savedShortcut(id: id)
                try Task.checkCancellation()
                guard let self, !closed else { return }
                observedShortcut = shortcut
                savedState = shortcut == nil ? .absent : .available
                status.stringValue = ""
            } catch {
                guard let self, !closed else { return }
                savedState = .unavailable
                status.stringValue = Task.isCancelled ? "" : "Keychain is unavailable. You can sign in for this session."
            }
        }
        status.stringValue = "Checking for a saved sign-in…"
        update()
    }

    @objc private func start() {
        guard !closed, pending == nil, let window, window.isKeyWindow,
              let browser, browser.isActiveCommandPane, !browser.isBrowserSuspended,
              let origin = browser.viewIfLoaded?.window else { return }
        guard setup?.isCurrent(in: browser) != false else { status.stringValue = NetworkConnectionSetup.expiredMessage; return }
        guard replacing?.isCurrent(in: browser) != false else {
            status.stringValue = "This tab changed. Open Reconnect from the original tab again."
            update()
            return
        }
        if let ready { open(ready, from: browser); return }
        let visit = browser.locationVisitID, tab = browser.activeID
        let allowsChanges = fileChanges.state == .on
        let opensSaved = usingSavedSignIn
        let shortcut = observedShortcut
        let remembers = !forThisSession && !opensSaved && savedState == .absent && keepSignedIn.state == .on
        nickname.validateEditing()
        let name = setup?.enteredNickname ?? ConnectionNickname.normalized(nickname.stringValue)
        pending = Task { [weak self, weak browser, weak origin, weak window, session, clientID, vault, replacing, registration] in
            defer { self?.pending = nil; self?.update() }
            do {
                let page: OneDrivePage
                if opensSaved {
                    guard let shortcut else { throw OneDriveFailure.savedSignInMissing }
                    page = try await session.connectSaved(from: vault, matching: replacing?.identity, shortcut: shortcut, nickname: name)
                } else {
                    let consent = try OneDriveConsent(clientID: clientID, registration: registration,
                        allowingChanges: allowsChanges, rememberingSignIn: remembers)
                    guard let approval = self?.approval, let window else { return }
                    let callback = try await approval.authorize(consent.authorizationURL, callbackScheme: consent.callbackScheme, in: window)
                    try Task.checkCancellation()
                    self?.status.stringValue = "Opening OneDrive…"
                    page = try await session.connect(consent, callback: callback, matching: replacing?.identity, nickname: name)
                }
                guard let self, !closed else { return }
                if let setup, browser.map({ setup.isCurrent(in: $0) }) != true {
                    status.stringValue = NetworkConnectionSetup.expiredMessage
                    return
                }
                ready = page
                readySavedConnectionID = opensSaved ? shortcut?.id : nil
                if opensSaved { savedSignInChanged?() }
                if remembers {
                    do {
                        status.stringValue = "Saving your sign-in in Keychain…"
                        readySavedConnectionID = try await session.rememberSignIn(in: vault, addingConnection: usesConnectionCatalogue).id
                        savedSignInChanged?()
                    } catch {
                        if !closed { status.stringValue = "OneDrive is ready for this session. The saved sign-in couldn’t be confirmed." }
                        return
                    }
                }
                if !Task.isCancelled, let browser, let origin, browser.viewIfLoaded?.window === origin,
                   browser.activeID == tab, browser.locationVisitID == visit, browser.isActiveCommandPane,
                   !browser.isBrowserSuspended {
                    open(page, from: browser)
                } else {
                    status.stringValue = replacing == nil ? "OneDrive is ready. Open it from the current pane."
                        : "This tab changed. Open Reconnect from the original tab again."
                }
            } catch {
                guard let self, !closed else { return }
                let failure = error as? OneDriveFailure ?? .unavailable
                if Task.isCancelled { status.stringValue = "OneDrive sign-in stopped." }
                else if opensSaved && failure == .savedSignInMissing {
                    observedShortcut = nil
                    savedState = .absent
                    status.stringValue = failure.userMessage
                } else if opensSaved && (failure == .incompleteGrant || failure == .savedAccountChanged) {
                    anotherAccount = true
                    status.stringValue = "The saved sign-in couldn’t open OneDrive. Sign in with Microsoft to continue."
                } else if opensSaved && failure == .reconnectAccountChanged {
                    anotherAccount = true
                    status.stringValue = "The saved sign-in belongs to a different account. Choose the original Microsoft account in the browser."
                } else if error as? NativeBrowserApproval.Failure == .denied { status.stringValue = OneDriveFailure.approvalDenied.userMessage }
                else if error as? NativeBrowserApproval.Failure == .unavailable { status.stringValue = OneDriveFailure.approvalUnavailable.userMessage }
                else { status.stringValue = failure.userMessage }
            }
        }
        status.stringValue = opensSaved ? "Opening your saved OneDrive sign-in…" : "Waiting for Microsoft approval…"
        update()
    }

    private func open(_ page: OneDrivePage, from browser: BrowserViewController) {
        guard adopt?(session, page, browser, readySavedConnectionID) == true else {
            status.stringValue = replacing == nil ? "OneDrive is ready. Open it when the browser can add a tab."
                : "This tab changed. Open Reconnect from the original tab again."
            return
        }
        transferred = true
        window?.close()
        if NSApp.isActive {
            browser.viewIfLoaded?.window?.makeKeyAndOrderFront(nil)
            browser.focusBrowserContent()
        }
    }

    @objc private func stopOrClose() {
        if let pending {
            pending.cancel()
            status.stringValue = "Stopping…"
        } else { window?.close() }
    }

    @objc private func useAnotherAccount() {
        guard !closed, pending == nil, ready == nil, savedState == .available else { return }
        anotherAccount.toggle()
        fileChanges.state = .on
        keepSignedIn.state = .on
        status.stringValue = ""
        update()
        if window?.isKeyWindow == true { window?.makeFirstResponder(primary) }
    }

    @objc private func renameSignIn() {
        guard !closed, pending == nil, ready == nil, savedState == .available,
              let window, window.isKeyWindow, window.attachedSheet == nil, let observedShortcut else { return }
        let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
            message: "This name appears in the sidebar, This Mac and newly opened OneDrive tabs.",
            initial: observedShortcut.nickname ?? "OneDrive", fieldLabel: "Connection name") {
                ConnectionNickname.normalized($0) == nil ? "Enter a connection name." : nil
            }
        pending = Task { [weak self, vault] in
            defer { self?.pending = nil; self?.update() }
            guard let name = await prompt.choose(in: window), let self, !closed, !Task.isCancelled else { return }
            do {
                try await vault.rename(observedShortcut, to: name)
                let renamed = try await vault.savedShortcut(id: observedShortcut.id)
                savedSignInChanged?()
                guard !closed else { return }
                self.observedShortcut = renamed
                savedState = renamed == nil ? .absent : .available
                status.stringValue = renamed?.nickname == ConnectionNickname.normalized(name) ? "Connection renamed." : "The saved connection changed."
            } catch {
                guard !closed else { return }
                status.stringValue = OneDriveFailure.savedSignInUnavailable.userMessage
            }
        }
        update()
    }

    @objc private func forgetSignIn() {
        guard !closed, pending == nil, ready == nil, savedState == .available,
              window?.isKeyWindow == true, let observedShortcut else { return }
        pending = Task { [weak self, vault] in
            defer { self?.pending = nil; self?.update() }
            do {
                try await vault.forget(matching: observedShortcut)
                guard let self, !closed else { return }
                self.observedShortcut = nil
                savedState = .absent
                anotherAccount = false
                keepSignedIn.state = .off
                status.stringValue = "Saved OneDrive sign-in removed from this Mac."
                savedSignInChanged?()
            } catch {
                guard let self, !closed else { return }
                status.stringValue = Task.isCancelled ? "Stopped removing the saved sign-in." : OneDriveFailure.savedSignInUnavailable.userMessage
            }
        }
        status.stringValue = "Removing the saved sign-in from this Mac…"
        update()
    }

    private func update() {
        let isNewSignIn = ready == nil && !usingSavedSignIn
        explanation.stringValue = if replacing != nil {
            if ready != nil { "Return to this OneDrive tab." }
            else if usingSavedSignIn { "Reconnect this tab with the matching sign-in on this Mac." }
            else { "Sign in with the Microsoft account that originally opened this OneDrive tab." }
        } else if ready != nil { "Open your OneDrive files in a Traverse tab." }
            else if forThisSession { "Choose a Microsoft account for this session. Your saved sign-in stays on this Mac." }
            else if usingSavedSignIn { "Open OneDrive with the sign-in saved on this Mac." }
            else { "Sign in with your personal or work/school Microsoft account to open OneDrive." }
        primary.title = ready != nil ? "Open OneDrive" : usingSavedSignIn ? "Open Saved Sign-In" : "Sign in with Microsoft"
        primary.usesSignInArtwork = isNewSignIn
        primary.isEnabled = pending == nil && !closed
        nicknameRow?.isHidden = ready != nil
        nickname.isEnabled = primary.isEnabled
        setup?.showNickname(ready == nil, editable: primary.isEnabled)
        fileChanges.isHidden = !isNewSignIn
        fileChanges.isEnabled = primary.isEnabled && isNewSignIn
        keepSignedIn.isHidden = !isNewSignIn || savedState != .absent
        keepSignedIn.isEnabled = primary.isEnabled && !keepSignedIn.isHidden
        consentChoices?.isHidden = !isNewSignIn
        savedActions?.isHidden = forThisSession || ready != nil || savedState != .available
        rename.isHidden = usesConnectionCatalogue
        forget.isHidden = usesConnectionCatalogue
        alternate.title = anotherAccount ? "Use Saved Sign-In" : replacing == nil ? "Use Another Account…" : "Use Browser Sign-In…"
        alternate.isEnabled = primary.isEnabled
        rename.isEnabled = primary.isEnabled && observedShortcut != nil
        forget.isEnabled = primary.isEnabled && observedShortcut != nil
        cancel.title = pending == nil ? "Cancel" : "Stop Sign-In"
        feedback?.isHidden = pending == nil && status.stringValue.isEmpty
        indicator.show(pending != nil && !closed)
        fitWindow()
    }

    private func fitWindow() {
        guard !closed, let window, let content = window.contentView, let formActions else { return }
        content.layoutSubtreeIfNeeded()
        let actions = content.convert(formActions.bounds, from: formActions)
        guard actions.height > 0 else { return }
        let actionBottom = content.isFlipped ? actions.maxY : content.bounds.maxY - actions.minY
        let height = max(112, ceil(actionBottom + 20))
        guard abs(height - content.bounds.height) > 1 else { return }
        let current = window.frame
        window.minSize = .init(width: 430, height: 146)
        window.setContentSize(.init(width: content.bounds.width, height: height))
        window.setFrameOrigin(.init(x: current.minX, y: current.maxY - window.frame.height))
        window.minSize = .init(width: 430, height: window.frame.height)
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        approval.cancel()
        if transferred { didClose?(nil); return }
        let pending = pending
        pending?.cancel()
        didClose?(Task { [session] in
            await session.disconnect()
            await pending?.value
        })
    }

    #if DEBUG
    func hasSignInArtwork(dark: Bool) -> Bool { primary.hasSignInArtwork(dark: dark) && actionButtonsFit() }

    func verifyControls() -> Bool {
        savedState = .absent
        update()
        return window?.initialFirstResponder === primary && primary.title == "Sign in with Microsoft"
            && window?.title == (replacing == nil ? "Connect OneDrive" : "Reconnect to OneDrive")
            && primary.keyEquivalent == "\r" && cancel.keyEquivalent == "\u{1b}" && fileChanges.state == .off
            && fileChanges.isEnabled && keepSignedIn.state == .off && keepSignedIn.isEnabled && !approval.isPending && pending == nil
            && actionButtonsFit()
    }

    func verifySavedControls() -> Bool {
        savedState = .available
        update()
        guard primary.title == "Open Saved Sign-In", primary.image == nil, fileChanges.isHidden, keepSignedIn.isHidden,
              savedActions?.isHidden == false else { return false }
        useAnotherAccount()
        let alternateWorks = primary.title == "Sign in with Microsoft" && keepSignedIn.isHidden && !fileChanges.isHidden
        useAnotherAccount()
        return alternateWorks && primary.title == "Open Saved Sign-In" && actionButtonsFit()
    }

    func verifyTemporaryControls() -> Bool {
        checkSavedSignIn()
        return forThisSession && !usingSavedSignIn && pending == nil && savedActions?.isHidden == true
            && keepSignedIn.isHidden && primary.title == "Sign in with Microsoft" && !nickname.isHidden
            && window?.title == "Switch OneDrive Account" && actionButtonsFit()
    }

    private func actionButtonsFit() -> Bool {
        guard let content = window?.contentView, let formActions else { return false }
        content.layoutSubtreeIfNeeded()
        let frame = content.convert(formActions.bounds, from: formActions)
        return frame.height > 10 && content.bounds.insetBy(dx: 10, dy: 10).contains(frame)
    }
    #endif
}

/// The published Microsoft lockup belongs to browser approval. Saved and
/// already authenticated actions use the ordinary native button.
@MainActor private final class MicrosoftApprovalButton: NSButton {
    private static let light = artwork("MicrosoftSignInLight")
    private static let dark = artwork("MicrosoftSignInDark")

    var usesSignInArtwork = false {
        didSet { updateArtwork() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateArtwork()
    }

    private static func artwork(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"), let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = false
        return image
    }

    private func updateArtwork() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        image = usesSignInArtwork ? (dark ? Self.dark : Self.light) : nil
        isBordered = image == nil
        imagePosition = image == nil ? .noImage : .imageOnly
        invalidateIntrinsicContentSize()
    }

    #if DEBUG
    func hasSignInArtwork(dark: Bool) -> Bool {
        image != nil && image === (dark ? Self.dark : Self.light) && image?.isTemplate == false
            && imagePosition == .imageOnly && !isBordered && title == "Sign in with Microsoft"
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canConnectOneDrive: Bool { ApplicationOneDrive.available && canOpenCloudFolder }

    @objc func connectOneDrive(_ sender: Any?) {
        guard canConnectOneDrive else { return }
        ApplicationOneDrive.shared.show(from: self)
    }

    @objc func reconnectOneDrive(_ sender: Any?) {
        guard canConnectOneDrive, let visit = OneDriveReconnectVisit(from: self) else { return }
        ApplicationOneDrive.shared.show(from: self, replacing: visit)
    }
}
