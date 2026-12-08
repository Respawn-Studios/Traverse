import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class ApplicationDropbox {
    static let shared = ApplicationDropbox()
    static var available: Bool { !configurations.isEmpty }
    static var availableModes: [DropboxAccess] { configurations.map(\.access) }

    private static var configurations: [(key: String, access: DropboxAccess)] {
        guard !GeneratedArchiveDriveReview.requested else { return [] }
        if PreviewCloudConnections.profile != nil {
            guard PreviewCloudConnections.hasNativeCallbacks(in: Bundle.main) else { return [] }
            return configuredModes(
                appFolder: Bundle.main.object(forInfoDictionaryKey: "TraverseDropboxPreviewAppFolderKey") as? String,
                personal: Bundle.main.object(forInfoDictionaryKey: "TraverseDropboxPreviewAppKey") as? String
            )
        }
        if DirectCloudConnections.available {
            guard DirectCloudConnections.hasNativeCallbacks(in: Bundle.main) else { return [] }
            return configuredModes(
                appFolder: nil,
                personal: Bundle.main.object(forInfoDictionaryKey: "TraverseDropboxAppKey") as? String
            )
        }
        guard AppFeatureAvailability.policy.edition == .development else { return [] }
        return configuredModes(appFolder: Bundle.main.object(forInfoDictionaryKey: "TraverseDropboxAppFolderPilot") as? String,
            personal: Bundle.main.object(forInfoDictionaryKey: "TraverseDropboxPersonalPilotAppKey") as? String)
    }

    private static func makeVault(for key: String, access: DropboxAccess) throws -> DropboxSavedConnection {
        if let profile = PreviewCloudConnections.profile {
            return try DropboxSavedConnection.previewLoginKeychain(for: key, access: access,
                profile: profile.id, storage: profile.storage)
        }
        if DirectCloudConnections.available {
            return try DropboxSavedConnection.directLoginKeychain(for: key, access: access)
        }
        return try DropboxSavedConnection.developmentLoginKeychain(for: key, access: access)
    }

    private static func configuredModes(appFolder: String?, personal: String?) -> [(key: String, access: DropboxAccess)] {
        guard appFolder != personal else { return [] }
        var result: [(key: String, access: DropboxAccess)] = []
        if let appFolder, DropboxConsent.validAppKey(appFolder) { result.append((appFolder, .appFolder)) }
        if let personal, DropboxConsent.validAppKey(personal) { result.append((personal, .personalDropbox)) }
        return result
    }

    private var windowController: DropboxConnectionWindow?
    private var tabs: [UUID: DropboxTabController] = [:]
    private var drains = CloudDrainCoordinator()
    private var shortcutObservation: Task<Void, Never>?
    private var openingShortcut: Task<Void, Never>?
    private var checkedShortcuts = false
    private(set) var savedShortcuts: [DropboxSavedConnection.SavedShortcut] = []
    var hasManagedSession: Bool {
        windowController != nil || shortcutObservation != nil || openingShortcut != nil || !tabs.isEmpty || drains.hasPendingDrains
    }

    func loadSavedShortcutsIfNeeded() {
        guard !checkedShortcuts else { return }
        refreshSavedShortcuts()
    }

    private func refreshSavedShortcuts() {
        checkedShortcuts = true
        let configurations = Self.configurations
        guard !configurations.isEmpty else { return }
        shortcutObservation?.cancel()
        shortcutObservation = Task { [weak self, previous = savedShortcuts] in
            var shortcuts: [DropboxSavedConnection.SavedShortcut] = []
            for (key, access) in configurations {
                guard !Task.isCancelled else { return }
                if let vault = try? Self.makeVault(for: key, access: access),
                   let current = try? await vault.savedShortcuts() { shortcuts += current }
                else { shortcuts += previous.filter { $0.access == access } }
            }
            guard let self, !Task.isCancelled else { return }
            shortcutObservation = nil
            presentSavedShortcuts(shortcuts)
        }
    }

    private func presentSavedShortcuts(_ shortcuts: [DropboxSavedConnection.SavedShortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    func manage(_ shortcut: DropboxSavedConnection.SavedShortcut, from browser: BrowserViewController) {
        let mode = shortcut.access
        guard let config = Self.configurations.first(where: { $0.access == mode }),
              let vault = try? Self.makeVault(for: config.key, access: mode) else { return }
        browser.manageSavedCloudConnection(named: shortcut.nickname ?? (mode == .appFolder ? "Dropbox App Folder" : "Personal Dropbox"), mark: .dropbox,
            checking: { [weak self] in self?.savedShortcuts.contains(shortcut) == true },
            adding: { [weak self, weak browser] in if let browser { self?.show(from: browser, access: mode) } },
            renaming: { [weak self] name in
                guard let self else { return }
                let updated = try await vault.rename(shortcut, to: name)
                presentSavedShortcuts(savedShortcuts.map { $0 == shortcut ? updated : $0 })
                for pane in ApplicationOperationCoordinator.shared.liveBrowsers where pane.isViewLoaded {
                    pane.updateSavedDropboxShortcut(updated, replacing: shortcut)
                }
                refreshSavedShortcuts()
            }, forgetting: { [weak self] in
                guard let self else { return }
                try await vault.forget(matching: shortcut)
                presentSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id })
                for owner in Array(tabs.values) where owner.savedShortcut?.id == shortcut.id { disconnect(owner) }
                refreshSavedShortcuts()
            })
    }

    func show(from browser: BrowserViewController, replacing: DropboxReconnectVisit? = nil,
              setup: NetworkConnectionSetup? = nil, access preferred: DropboxAccess? = nil, forThisSession: Bool = false) {
        guard openingShortcut == nil, setup?.isCurrent(in: browser) != false else { return }
        let mode = replacing?.identity.access ?? preferred
        guard preferred == nil || preferred == mode, !browser.isBrowserSuspended,
              replacing?.isCurrent(in: browser) != false,
              let (key, access) = Self.configurations.first(where: { mode == nil || $0.access == mode }) else { return }
        let controller: DropboxConnectionWindow
        if let windowController {
            controller = windowController
            guard setup == nil, controller.setup == nil, controller.replacing == replacing,
                  controller.access == access, controller.forThisSession == forThisSession else {
                controller.showWindow(nil)
                if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
                return
            }
        } else {
            guard let vault = try? Self.makeVault(for: key, access: access) else { return }
            controller = DropboxConnectionWindow(appKey: key, settings: browser.settings, vault: vault,
                replacing: replacing, setup: setup, access: access, forThisSession: forThisSession, usesConnectionCatalogue: true)
            windowController = controller
            controller.adopt = { [weak self] session, page, browser, shortcut in
                setup?.isCurrent(in: browser) != false
                    && self?.install(session, page: page, in: browser, replacing: replacing, savedShortcut: shortcut) == true
            }
            controller.savedSignInChanged = { [weak self] in self?.refreshSavedShortcuts() }
            controller.didClose = { [weak self, weak controller] drain in
                guard let self, windowController === controller else { return }
                windowController = nil
                if let drain { retainDrain(drain) }
            }
            if let window = controller.window { ToolWindowChrome.position(window, relativeTo: browser.view.window) }
        }
        controller.bind(to: browser)
        controller.showWindow(nil)
        if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
        controller.checkSavedSignIn()
    }

    @discardableResult func openSaved(_ shortcut: DropboxSavedConnection.SavedShortcut, from browser: BrowserViewController) -> Bool {
        guard savedShortcuts.contains(shortcut), openingShortcut == nil, windowController == nil, browser.canConnectDropbox,
              browser.isActiveCommandPane, browser.canOpenBrowserTab || browser.savedDropboxTab(for: shortcut) != nil,
              let key = Self.configurations.first(where: { $0.access == shortcut.access })?.key,
              let vault = try? Self.makeVault(for: key, access: shortcut.access),
              let window = browser.viewIfLoaded?.window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        let origin = browser.activeID, visit = browser.locationVisitID
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop the Dropbox connection") { [weak self] _ in
            self?.openingShortcut?.cancel()
        }
        browser.showStatusContext("Dropbox · Connecting…", action: stop)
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
                        let reconnect = browser.currentStatusAction(title: "Reconnect…", description: "Open Dropbox sign-in") {
                            ApplicationDropbox.shared.show(from: $0, access: shortcut.access)
                        }
                        browser.showStatusContext("Dropbox · Saved sign-in unavailable", action: reconnect)
                    }
                }
            }
            do {
                guard mayOpen() else { return }
                if let existing = browser.savedDropboxTab(for: shortcut) {
                    try await vault.requireCurrent(shortcut)
                    guard mayOpen() else { return }
                    if browser.focusCloudStorageLocation(.dropbox(existing.root)) { opened = true; return }
                }
                let session = DropboxSession()
                do {
                    let page = try await session.connectSaved(from: vault, shortcut: shortcut)
                    refreshSavedShortcuts()
                    if mayOpen(), install(session, page: page, in: browser) {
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
                if !Task.isCancelled { refreshSavedShortcuts() }
            }
        }
        return true
    }

    func switchAccount(from tab: DropboxTabController, in browser: BrowserViewController) {
        guard browser.canConnectDropbox, browser.currentDropboxTab === tab, tabs[tab.root.connectionID] === tab,
              tab.isConnected, !tab.isLoading, let window = browser.viewIfLoaded?.window, window.isKeyWindow,
              window.attachedSheet == nil else { return }
        show(from: browser, access: tab.reconnectIdentity.access)
    }

    private func install(_ session: DropboxSession, page: DropboxPage, in browser: BrowserViewController,
                         replacing: DropboxReconnectVisit? = nil,
                         savedShortcut: DropboxSavedConnection.SavedShortcut? = nil) -> Bool {
        guard page.folder.isRoot else { return false }
        return adopt(session, page: page, in: browser, replacing: replacing, savedShortcut: savedShortcut ?? page.savedShortcut)
    }

    func installFolderTab(_ opened: DropboxFolderTab, from origin: DropboxPage, selected: DropboxItem?,
                          in browser: BrowserViewController) -> Bool {
        guard let tab = browser.currentDropboxTab, tab.page?.id == origin.id, tab.isConnected,
              tabs[origin.folder.connectionID] === tab, opened.matches(selected, from: origin) else { return false }
        let title = browser.tabs[browser.activeIndex].connectionName(for: .dropbox(origin.folder))
        return adopt(opened.session, page: opened.page, in: browser, savedShortcut: tab.savedShortcut, connectionName: title)
    }

    private func adopt(_ session: DropboxSession, page: DropboxPage, in browser: BrowserViewController,
                       replacing: DropboxReconnectVisit? = nil,
                       savedShortcut: DropboxSavedConnection.SavedShortcut? = nil, connectionName: String? = nil) -> Bool {
        guard tabs[page.folder.connectionID] == nil else { return false }
        let tab = DropboxTabController(session: session, page: page, savedShortcut: savedShortcut)
        let title = connectionName ?? page.connectionNickname ?? (replacing == nil ? page.accountDisplayName : nil)
        guard browser.installDropboxTab(tab, replacing: replacing, nickname: title) else { return false }
        if let replacing, let old = tabs.removeValue(forKey: replacing.location.connectionID) {
            retainDrain(old.disconnect())
        }
        tabs[page.folder.connectionID] = tab
        return true
    }

    #if DEBUG
    static func verifiesConfiguredModes() -> Bool {
        let app = "generatedappkey", personal = "generatedpersonalkey"
        return configuredModes(appFolder: app, personal: personal).map(\.access) == [.appFolder, .personalDropbox]
            && configuredModes(appFolder: app, personal: app).isEmpty
            && configuredModes(appFolder: nil, personal: personal).map(\.access) == [.personalDropbox]
            && configuredModes(appFolder: app, personal: "invalid!").map(\.access) == [.appFolder]
    }

    func installGenerated(_ session: DropboxSession, page: DropboxPage, in browser: BrowserViewController,
                          replacing: DropboxReconnectVisit? = nil) -> Bool {
        guard browser.isControlledVerification else { return false }
        return install(session, page: page, in: browser, replacing: replacing)
    }

    func verifyConnectionSurface(settings: BrowserSettings, capture: URL, replacing: DropboxReconnectVisit? = nil,
                                 access: DropboxAccess = .appFolder) async throws -> Bool {
        let key = "generatedappkey"
        let vault = try Self.makeVault(for: key, access: access)
        let controller = DropboxConnectionWindow(appKey: key, settings: settings, vault: vault, replacing: replacing, access: access)
        guard let window = controller.window else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do {
            guard access == .personalDropbox ? controller.verifyPersonalControls() : controller.verifyControls()
            else { window.close(); await drain?.value; return false }
            try await UIVerification.snapshot(window, to: capture)
            guard controller.verifySavedControls() else { window.close(); await drain?.value; return false }
            try await UIVerification.snapshot(window,
                to: capture.deletingLastPathComponent()
                    .appendingPathComponent(replacing == nil ? "saved-connection.png" : "reconnect-saved-connection.png"))
            result = .success(())
        }
        catch { result = .failure(error) }
        window.close()
        await drain?.value
        try result.get()
        if replacing == nil {
            let temporary = DropboxConnectionWindow(appKey: key, settings: settings, vault: vault, access: access, forThisSession: true)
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

    func disconnect(_ tab: DropboxTabController) {
        guard tabs.removeValue(forKey: tab.root.connectionID) === tab else { return }
        retainDrain(tab.disconnect())
    }

    private func retainDrain(_ drain: Task<Void, Never>) {
        drains.retain(drain)
    }

    func closeAndDrain() async {
        windowController?.window?.close()
        await drains.drainAll(
            cancelActive: { [openingShortcut, shortcutObservation].compactMap { $0 } },
            disconnectTabs: { for tab in Array(tabs.values) { disconnect(tab) } }
        )
    }
}

@MainActor private final class DropboxConnectionWindow: NSWindowController, NSWindowDelegate {
    private enum SavedState { case unchecked, absent, available, unavailable }

    private let appKey: String
    fileprivate let access: DropboxAccess
    private let vault: DropboxSavedConnection
    let replacing: DropboxReconnectVisit?
    let setup: NetworkConnectionSetup?
    let forThisSession: Bool
    private let session = DropboxSession()
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "Continue in Browser", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let newItems = NSButton(checkboxWithTitle: "Allow file changes in the App Folder", target: nil, action: nil)
    private let personalFiles = NSButton(checkboxWithTitle: "Allow new files in Personal Dropbox", target: nil, action: nil)
    private let personalText = NSButton(checkboxWithTitle: "Allow text edits this session", target: nil, action: nil)
    private let remember = NSButton(checkboxWithTitle: "Keep me signed in on this Mac", target: nil, action: nil)
    private let nicknameField = NSTextField(string: "")
    private weak var nicknameRow: NSView?
    private let alternate = NSButton(title: "Use Another Account…", target: nil, action: nil)
    private let forget = NSButton(title: "Forget Saved Sign-In", target: nil, action: nil)
    private let indicator = NativeActivityIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let savedActions = NSStackView()
    private weak var browser: BrowserViewController?
    private let approval = NativeBrowserApproval()
    private var checkingSaved: Task<Void, Never>?
    private var savedState: SavedState = .unchecked
    private let usesConnectionCatalogue: Bool
    private var observedShortcut: DropboxSavedConnection.SavedShortcut?
    private var anotherAccount = false
    private var pending: Task<Void, Never>?
    private var ready: DropboxPage?
    private var readyShortcut: DropboxSavedConnection.SavedShortcut?
    private var closed = false
    private var transferred = false
    var adopt: ((DropboxSession, DropboxPage, BrowserViewController, DropboxSavedConnection.SavedShortcut?) -> Bool)?
    var savedSignInChanged: (() -> Void)?
    var didClose: ((Task<Void, Never>?) -> Void)?

    init(appKey: String, settings: BrowserSettings, vault: DropboxSavedConnection, replacing: DropboxReconnectVisit? = nil,
         setup: NetworkConnectionSetup? = nil, access: DropboxAccess = .appFolder, forThisSession: Bool = false,
         usesConnectionCatalogue: Bool = false) {
        self.appKey = appKey
        self.access = access
        self.vault = vault
        self.replacing = replacing
        self.setup = setup
        self.forThisSession = forThisSession
        self.usesConnectionCatalogue = usesConnectionCatalogue
        let controller = NSViewController()
        controller.view = NSView()
        let setupHeight: CGFloat = 34 + (access == .personalDropbox ? 52 : 0)
        let connection = access == .appFolder ? "Dropbox" : "Personal Dropbox"
        let title = if forThisSession { "Switch Dropbox Account" }
            else if replacing == nil { "Connect \(connection)" }
            else { "Reconnect to \(connection)" }
        let window = ToolWindowChrome.makeWindow(title: title,
            size: .init(width: 480, height: 210 + setupHeight),
            minimumSize: .init(width: 440, height: 197 + setupHeight), content: controller)
        super.init(window: window)
        window.delegate = self
        if forThisSession { savedState = .absent }
        if !forThisSession && replacing == nil {
            newItems.state = .on
            if access == .personalDropbox {
                personalFiles.state = .on
                personalText.state = .on
            }
            remember.state = .on
        }
        setup?.installNavigation(in: window) { [weak self] in
            self.map { $0.pending == nil && !$0.closed && $0.checkingSaved == nil } == true
        }
        primary.target = self
        primary.action = #selector(start)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        cancel.target = self
        cancel.action = #selector(stopOrClose)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        alternate.target = self
        alternate.action = #selector(toggleAlternate)
        forget.target = self
        forget.action = #selector(forgetSignIn)
        for control in [alternate, forget] { control.bezelStyle = .rounded }
        savedActions.orientation = .horizontal
        savedActions.spacing = 8
        savedActions.addArrangedSubview(alternate)
        savedActions.addArrangedSubview(forget)
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.heightAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.setAccessibilityLabel("Connecting to Dropbox")
        status.textColor = .secondaryLabelColor
        status.setAccessibilityLabel("Dropbox connection status")
        let feedback = stack([indicator, status], orientation: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = stack([spacer, cancel, primary], orientation: .horizontal)
        nicknameField.placeholderString = "Optional connection name"
        nicknameField.setAccessibilityLabel("Connection nickname")
        nicknameField.setAccessibilityIdentifier("network-connection-nickname")
        nicknameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        let name = setup?.nicknameRow(rememberedWithConnection: !forThisSession)
            ?? stack([NSTextField(labelWithString: "Name"), nicknameField], orientation: .horizontal)
        nicknameRow = name
        let body = stack([explanation, name, newItems, personalFiles, personalText, remember, savedActions, feedback, actions],
            orientation: .vertical, spacing: 10)
        pin(body, inside: controller.view, inset: 20)
        for element in [explanation, feedback, actions] { element.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        ToolWindowChrome.install(in: window, settings: settings)
        window.initialFirstResponder = primary
        update()
    }

    required init?(coder: NSCoder) { nil }

    func bind(to browser: BrowserViewController) { if pending == nil { self.browser = browser } }

    private var opensSavedSignIn: Bool { savedState == .available && !anotherAccount }

    func checkSavedSignIn() {
        guard !forThisSession, !closed, ready == nil, pending == nil, checkingSaved == nil, savedState == .unchecked else { return }
        let id = replacing?.savedShortcut?.id
        if usesConnectionCatalogue, id == nil {
            savedState = .absent
            update()
            return
        }
        checkingSaved = Task { [weak self, vault] in
            defer { self?.checkingSaved = nil; self?.update() }
            do {
                let saved = try await vault.savedShortcut(id: id)
                guard let self, !closed, !Task.isCancelled else { return }
                observedShortcut = saved
                savedState = saved == nil ? .absent : .available
                report("")
            } catch {
                guard let self, !closed, !Task.isCancelled else { return }
                savedState = .unavailable
                report(DropboxFailure.savedConnectionUnavailable.userMessage)
            }
        }
        report("Checking for a saved Dropbox sign-in…")
        update()
    }

    @objc private func start() {
        guard !closed, pending == nil, checkingSaved == nil, window?.isKeyWindow == true,
              let browser, browser.isActiveCommandPane, !browser.isBrowserSuspended,
              let origin = browser.viewIfLoaded?.window else { return }
        guard setup?.isCurrent(in: browser) != false else { report(NetworkConnectionSetup.expiredMessage); return }
        guard replacing?.isCurrent(in: browser) != false else {
            report("This tab changed. Open Reconnect from the original tab again.")
            return
        }
        if let ready { open(ready, in: browser); return }
        let tab = browser.activeID, visit = browser.locationVisitID
        let allowsNewItems = access == .appFolder && newItems.state == .on
        let allowsPersonalFolderCreation = access == .personalDropbox && newItems.state == .on
        let personalFileAccess: DropboxPersonalFileAccess = access == .personalDropbox && personalFiles.state == .on
            ? .personalFolders : .disabled
        let allowsPersonalTextUpdates = access == .personalDropbox && !personalText.isHidden && personalText.state == .on
        let usingSaved = opensSavedSignIn
        let savesSignIn = !forThisSession && !usingSaved && savedState == .absent && remember.state == .on
        nicknameField.validateEditing()
        let nickname = setup?.enteredNickname ?? ConnectionNickname.normalized(nicknameField.stringValue)
        let observed = observedShortcut
        let confirmAnotherAccount = forThisSession || anotherAccount
        pending = Task { [weak self, weak browser, weak origin, session, appKey, vault, replacing, access] in
            defer { self?.pending = nil; self?.update() }
            do {
                let result: DropboxPage
                if usingSaved {
                    guard let observed else { throw DropboxFailure.savedConnectionUnavailable }
                    result = try await session.connectSaved(from: vault, matching: replacing?.identity, shortcut: observed, nickname: nickname)
                } else {
                    let consent = try DropboxConsent(appKey: appKey, allowingNewItems: allowsNewItems,
                        rememberingSignIn: savesSignIn, access: access,
                        allowingPersonalFolderCreation: allowsPersonalFolderCreation,
                        personalFileAccess: personalFileAccess, allowingPersonalTextUpdates: allowsPersonalTextUpdates,
                        confirmingAccount: confirmAnotherAccount)
                    guard let callback = try await self?.authorize(consent) else { return }
                    try Task.checkCancellation()
                    self?.report(access == .personalDropbox ? "Opening your personal Dropbox…" : "Opening your Dropbox App Folder…")
                    result = try await session.connect(consent, callback: callback, matching: replacing?.identity, nickname: nickname)
                }
                guard let self, !closed else { return }
                if let setup, browser.map({ setup.isCurrent(in: $0) }) != true {
                    report(NetworkConnectionSetup.expiredMessage)
                    return
                }
                ready = result
                readyShortcut = result.savedShortcut
                if usingSaved { savedSignInChanged?() }
                if savesSignIn {
                    do {
                        report("Saving the Dropbox sign-in in Keychain…")
                        readyShortcut = try await session.rememberSignIn(in: vault, addingConnection: usesConnectionCatalogue)
                        savedSignInChanged?()
                    } catch {
                        if !closed { report("Dropbox is ready for this session. Check saved sign-in before relying on it.") }
                        return
                    }
                }
                if !Task.isCancelled, let browser, let origin, browser.viewIfLoaded?.window === origin,
                   browser.activeID == tab, browser.locationVisitID == visit, browser.isActiveCommandPane,
                   !browser.isBrowserSuspended {
                    open(result, in: browser)
                } else {
                    report(replacing == nil ? "Dropbox is connected. Open it from the current pane."
                        : "This tab changed. Open Reconnect from the original tab again.")
                }
            } catch {
                guard let self, !closed else { return }
                let failure = error as? DropboxFailure ?? .unavailable
                if usingSaved && failure == .savedConnectionMissing { savedState = .absent }
                if usingSaved && failure == .savedConnectionUnavailable {
                    observedShortcut = nil
                    savedState = .unavailable
                    savedSignInChanged?()
                }
                if usingSaved && (failure == .incompleteGrant || failure == .savedAccountChanged) {
                    anotherAccount = true
                    report("The saved sign-in couldn’t open Dropbox. Continue in your browser for this session.")
                } else if usingSaved && failure == .reconnectAccountChanged {
                    anotherAccount = true
                    report(failure.userMessage)
                } else {
                    report(Task.isCancelled ? "Dropbox sign-in was stopped." : failure.userMessage)
                }
            }
        }
        report(usingSaved ? "Opening your saved Dropbox sign-in…" : "Waiting for Dropbox approval in your browser…")
        update()
    }

    private func authorize(_ consent: DropboxConsent) async throws -> URL {
        guard let window, !closed else { throw CancellationError() }
        do { return try await approval.authorize(consent.authorizationURL, callbackScheme: consent.callbackScheme, in: window) }
        catch NativeBrowserApproval.Failure.denied { throw DropboxFailure.approvalDenied }
        catch NativeBrowserApproval.Failure.unavailable { throw DropboxFailure.approvalUnavailable }
    }

    private func open(_ page: DropboxPage, in browser: BrowserViewController) {
        guard adopt?(session, page, browser, readyShortcut) == true else {
            report(replacing == nil ? "Dropbox is ready. Open it when the browser can add a tab."
                : "This tab changed. Open Reconnect from the original tab again.")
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
        if let pending { pending.cancel(); report("Stopping…") }
        else { window?.close() }
    }

    @objc private func toggleAlternate() {
        guard !closed, pending == nil, ready == nil, savedState == .available else { return }
        anotherAccount.toggle()
        remember.state = .off
        report("")
        update()
        if window?.isKeyWindow == true { window?.makeFirstResponder(primary) }
    }

    @objc private func forgetSignIn() {
        guard !closed, pending == nil, ready == nil, savedState == .available, window?.isKeyWindow == true,
              let observedShortcut else { return }
        pending = Task { [weak self, vault] in
            defer { self?.pending = nil; self?.update() }
            do {
                try await vault.forget(matching: observedShortcut)
                guard let self else { return }
                savedSignInChanged?()
                guard !closed else { return }
                savedState = .absent
                self.observedShortcut = nil
                anotherAccount = false
                remember.state = .off
                report("Saved Dropbox sign-in removed from this Mac.")
            } catch {
                guard let self, !closed else { return }
                report(Task.isCancelled ? "Stopped checking the saved sign-in." : DropboxFailure.savedConnectionUnavailable.userMessage)
            }
        }
        report("Removing the saved sign-in from this Mac…")
        update()
    }

    private func update() {
        let isNew = ready == nil && !opensSavedSignIn
        explanation.stringValue = if replacing != nil {
            if ready != nil { "Dropbox is ready to reopen in this tab." }
            else if opensSavedSignIn { "Reconnect this tab with the matching sign-in on this Mac." }
            else { "Sign in with the account that originally opened this Dropbox tab." }
        } else if ready != nil { "Dropbox is ready to open in a Traverse tab." }
            else if forThisSession { "Approve another Dropbox account to open it in a new tab for this session." }
            else if opensSavedSignIn {
                access == .personalDropbox ? "Open your personal Dropbox with the sign-in saved in Keychain."
                    : "Open the Dropbox App Folder with the sign-in saved in Keychain."
            } else if access == .personalDropbox {
                "Browse and download from your personal Dropbox. Choose which changes to allow before you request write access in your browser."
            }
            else { "Approve in your browser to browse and download files in Traverse’s Dropbox App Folder." }
        primary.title = if ready != nil { "Open Dropbox" }
            else if opensSavedSignIn { "Open Saved Sign-In" }
            else { "Continue in Browser" }
        primary.isEnabled = pending == nil && checkingSaved == nil && !closed
        setup?.showNickname(ready == nil, editable: primary.isEnabled)
        nicknameRow?.isHidden = ready != nil
        nicknameField.isEnabled = primary.isEnabled
        if access == .personalDropbox {
            newItems.title = "Allow new top-level folders in Dropbox"
            newItems.toolTip = "Traverse uses the write grant to create empty folders at the top level of this Dropbox account."
        }
        newItems.isHidden = !isNew
        newItems.isEnabled = primary.isEnabled && !newItems.isHidden
        personalFiles.isHidden = !isNew || access != .personalDropbox
        personalFiles.isEnabled = primary.isEnabled && !personalFiles.isHidden
        personalFiles.toolTip = "Add an empty text file or one local file up to 4 MiB in an eligible personal folder."
        personalText.isHidden = personalFiles.isHidden
        personalText.isEnabled = primary.isEnabled && !personalText.isHidden
        personalText.toolTip = "Save changes from a local draft to an eligible text file in your Dropbox home or a checked unshared folder. Saved sign-in does not retain this permission."
        remember.isHidden = forThisSession || !isNew || savedState != .absent
        remember.isEnabled = primary.isEnabled && !remember.isHidden
        savedActions.isHidden = ready != nil || savedState != .available
        forget.isHidden = usesConnectionCatalogue
        alternate.title = anotherAccount ? "Use Saved Sign-In" : replacing == nil ? "Use Another Account…" : "Use Browser Sign-In…"
        alternate.isEnabled = primary.isEnabled && !savedActions.isHidden
        forget.isEnabled = alternate.isEnabled
        cancel.title = pending == nil ? "Cancel" : "Stop"
        indicator.show((pending != nil || checkingSaved != nil) && !closed)
    }

    private func report(_ text: String) { status.stringValue = text }

    func windowWillClose(_ notification: Notification) {
        closed = true
        approval.cancel()
        if transferred { didClose?(nil); return }
        let checking = checkingSaved
        checking?.cancel()
        let pending = pending
        pending?.cancel()
        didClose?(Task { [session] in
            await session.disconnect()
            await pending?.value
            await checking?.value
        })
    }

    #if DEBUG
    func verifyControls() -> Bool {
        savedState = .absent
        update()
        return window?.initialFirstResponder === primary && primary.title == "Continue in Browser"
            && window?.title == (replacing == nil ? "Connect Dropbox" : "Reconnect to Dropbox")
            && primary.keyEquivalent == "\r" && cancel.keyEquivalent == "\u{1b}" && !approval.isPending && pending == nil
            && newItems.state == .off && newItems.isEnabled && personalFiles.isHidden && personalText.isHidden
            && remember.state == .off && remember.isEnabled
    }

    func verifyPersonalControls() -> Bool {
        savedState = .absent
        update()
        return access == .personalDropbox && explanation.stringValue.contains("request write access")
            && primary.title == "Continue in Browser" && primary.isEnabled && window?.initialFirstResponder === primary
            && !newItems.isHidden && newItems.isEnabled && newItems.state == .off
            && !personalFiles.isHidden && personalFiles.isEnabled && personalFiles.state == .off
            && !personalText.isHidden && personalText.isEnabled && personalText.state == .off
            && newItems.title == "Allow new top-level folders in Dropbox" && remember.state == .off && remember.isEnabled
    }

    func verifySavedControls() -> Bool {
        savedState = .available
        update()
        guard primary.title == "Open Saved Sign-In", newItems.isHidden, personalText.isHidden, remember.isHidden,
              forget.isEnabled, alternate.isEnabled, !savedActions.isHidden else { return false }
        toggleAlternate()
        guard primary.title == "Continue in Browser", !newItems.isHidden, remember.isHidden else { return false }
        toggleAlternate()
        return primary.title == "Open Saved Sign-In" && !approval.isPending
    }

    func verifyTemporaryControls() -> Bool {
        checkSavedSignIn()
        return forThisSession && window?.title == "Switch Dropbox Account" && checkingSaved == nil
            && primary.isEnabled && primary.title == "Continue in Browser" && remember.isHidden && savedActions.isHidden
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canConnectDropbox: Bool { ApplicationDropbox.available && canOpenCloudFolder }

    @objc func connectDropbox(_ sender: Any?) {
        guard canConnectDropbox else { return }
        if ApplicationDropbox.availableModes.count > 1 { chooseNetworkConnection(filter: "Dropbox") }
        else { ApplicationDropbox.shared.show(from: self) }
    }

    @objc func reconnectDropbox(_ sender: Any?) {
        guard canConnectDropbox, let visit = DropboxReconnectVisit(from: self) else { return }
        ApplicationDropbox.shared.show(from: self, replacing: visit)
    }
}
