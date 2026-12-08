import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
#if DEBUG
@_spi(Qualification) import LocalStorage
#endif

@MainActor final class ApplicationSeafile {
    static let shared = ApplicationSeafile()
    static var available: Bool {
        (isDevelopment && !GeneratedArchiveDriveReview.requested) || PreviewCloudConnections.available || DirectCloudConnections.available
    }
    static var allowsStarChanges: Bool {
        (isDevelopment && !GeneratedArchiveDriveReview.requested) || PreviewCloudConnections.available || DirectCloudConnections.available
    }
    private static var isDevelopment: Bool { AppFeatureAvailability.policy.edition == .development }
    private static var allowsServerChanges: Bool { isDevelopment || PreviewCloudConnections.available || DirectCloudConnections.available }

    private let vault: SeafileSavedConnection? = {
        if ApplicationSeafile.isDevelopment { return .developmentLoginKeychain() }
        if DirectCloudConnections.available { return .directLoginKeychain() }
        guard let profile = PreviewCloudConnections.profile else { return nil }
        return .previewLoginKeychain(profile: profile.id, storage: profile.storage)
    }()
    private var connection: SeafileConnectionWindow?
    private var tabs: [UUID: SeafileTabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var shortcutObservation: Task<Void, Never>?
    private var openingShortcut: Task<Void, Never>?
    private var checkedShortcut = false
    private var isClosing: Bool { drains.isClosing }
    private(set) var savedShortcuts: [SeafileSavedConnection.SavedShortcut] = []
    var hasManagedSession: Bool {
        connection != nil || !tabs.isEmpty || drains.hasPendingDrains || shortcutObservation != nil || openingShortcut != nil
    }

    func loadSavedShortcutIfNeeded() {
        if !checkedShortcut { refreshSavedShortcut() }
    }

    private func refreshSavedShortcut() {
        guard Self.available, !isClosing, let vault else { return }
        checkedShortcut = true
        shortcutObservation?.cancel()
        shortcutObservation = Task { [weak self] in
            do {
                let shortcuts = try await vault.savedShortcuts()
                guard let self, !Task.isCancelled, !isClosing else { return }
                presentSavedShortcuts(shortcuts)
            } catch {
                // Keep the last checked shortcut when Keychain is unavailable.
            }
            if !Task.isCancelled { self?.shortcutObservation = nil }
        }
    }

    private func presentSavedShortcuts(_ shortcuts: [SeafileSavedConnection.SavedShortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    func manage(_ shortcut: SeafileSavedConnection.SavedShortcut, from browser: BrowserViewController) {
        guard let vault else { return }
        browser.manageSavedCloudConnection(named: shortcut.nickname ?? "Seafile", mark: .seafile,
            checking: { [weak self] in self?.isClosing == false && self?.savedShortcuts.contains(shortcut) == true },
            adding: { [weak self, weak browser] in if let browser { self?.show(from: browser) } },
            renaming: { [weak self] name in
                guard let self else { return }
                let updated = try await vault.rename(shortcut, to: name)
                presentSavedShortcuts(savedShortcuts.map { $0 == shortcut ? updated : $0 })
                for pane in ApplicationOperationCoordinator.shared.liveBrowsers where pane.isViewLoaded {
                    pane.updateSavedSeafileShortcut(updated, replacing: shortcut)
                }
                refreshSavedShortcut()
            }, forgetting: { [weak self] in
                guard let self else { return }
                try await vault.forget(matching: shortcut)
                presentSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id })
                for owner in Array(tabs.values) where owner.savedShortcut?.id == shortcut.id { disconnect(owner) }
                refreshSavedShortcut()
            })
    }

    func show(from browser: BrowserViewController, replacing: SeafileReconnectVisit? = nil,
              setup: NetworkConnectionSetup? = nil, choosingAnotherAccount: Bool = false) {
        guard setup?.isCurrent(in: browser) != false else { return }
        guard Self.available, !isClosing, openingShortcut == nil, !browser.isBrowserSuspended,
              replacing?.isCurrent(in: browser) != false, let vault else { return }
        if let connection {
            if setup == nil, connection.setup == nil, connection.replacing == replacing { connection.bind(to: browser) }
            present(connection)
            return
        }
        let controller = SeafileConnectionWindow(settings: browser.settings, vault: vault,
            allowingServerChanges: Self.allowsServerChanges, sessionWriteChoice: PreviewCloudConnections.available,
            replacing: replacing, setup: setup, choosingAnotherAccount: choosingAnotherAccount, usesConnectionCatalogue: true)
        connection = controller
        controller.bind(to: browser)
        controller.adopt = { [weak self] session, page, browser, shortcut in
            setup?.isCurrent(in: browser) != false
                && self?.install(session, page: page, in: browser, replacing: replacing, savedShortcut: shortcut) == true
        }
        controller.savedConnectionChanged = { [weak self] shortcut in
            guard let self else { return }
            if let shortcut { presentSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id } + [shortcut]) }
            refreshSavedShortcut()
        }
        controller.didClose = { [weak self, weak controller] drain in
            guard let self, let controller, connection === controller else { return }
            connection = nil
            if let drain { retain(drain) }
        }
        if let window = controller.window { ToolWindowChrome.position(window, relativeTo: browser.view.window) }
        present(controller)
        controller.checkSavedConnection()
    }

    private func present(_ controller: SeafileConnectionWindow) {
        controller.showWindow(nil)
        if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
    }

    @discardableResult func openSaved(_ shortcut: SeafileSavedConnection.SavedShortcut, from browser: BrowserViewController) -> Bool {
        guard savedShortcuts.contains(shortcut), !isClosing, openingShortcut == nil, connection == nil,
              browser.canConnectSeafile, browser.isActiveCommandPane,
              browser.canOpenBrowserTab || browser.savedSeafileTab(for: shortcut) != nil,
              let vault, let window = browser.viewIfLoaded?.window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        let tab = browser.activeID, visit = browser.locationVisitID
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop connecting to Seafile") { [weak self] _ in
            self?.openingShortcut?.cancel()
        }
        browser.showStatusContext("Seafile · Connecting…", action: stop)
        openingShortcut = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { openingShortcut = nil }
            guard let browser, let window else { return }
            @MainActor func isOriginalVisit() -> Bool {
                browser.activeID == tab && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                    && !browser.isBrowserSuspended && browser.isActiveCommandPane && window.isVisible
            }
            @MainActor func canFinish() -> Bool {
                !Task.isCancelled && !self.isClosing && isOriginalVisit() && window.isKeyWindow && window.attachedSheet == nil
            }
            var opened = false
            defer {
                if !opened, isOriginalVisit() {
                    if canFinish() {
                        let reconnect = browser.currentStatusAction(title: "Reconnect…", description: "Open Seafile sign-in") {
                            ApplicationSeafile.shared.show(from: $0)
                        }
                        browser.showStatusContext("Seafile · Saved sign-in unavailable", action: reconnect)
                    } else {
                        browser.refreshStatus()
                        browser.updateLocalStatusContext()
                    }
                }
            }
            do {
                await shortcutObservation?.value
                guard canFinish(), savedShortcuts.contains(shortcut) else { return }
                if let existing = browser.savedSeafileTab(for: shortcut) {
                    guard try await vault.matches(shortcut) else { throw SeafileFailure.savedConnectionMissing }
                    guard canFinish() else { return }
                    if browser.focusCloudStorageLocation(.seafile(existing.root)) { opened = true; return }
                }
                let session = SeafileSession(allowingServerChanges: Self.allowsServerChanges)
                do {
                    let page = try await session.connectSaved(from: vault, shortcut: shortcut)
                    if canFinish(), install(session, page: page, in: browser, savedShortcut: shortcut) {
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

    private func install(_ session: SeafileSession, page: SeafilePage, in browser: BrowserViewController,
                         replacing: SeafileReconnectVisit? = nil, catalog: Bool = true,
                         savedShortcut: SeafileSavedConnection.SavedShortcut? = nil, nickname: String? = nil) -> Bool {
        guard Self.available, !isClosing, !session.allowsServerChanges || Self.allowsServerChanges,
              page.folder.isRoot == catalog, page.folder.nameSearch == nil,
              tabs[page.folder.connectionID] == nil else { return false }
        let tab = SeafileTabController(session: session, page: page, savedShortcut: savedShortcut)
        guard browser.installSeafileTab(tab, replacing: replacing, nickname: nickname ?? page.savedNickname ?? savedShortcut?.nickname) else { return false }
        if let replacing, let old = tabs.removeValue(forKey: replacing.location.connectionID) { retain(old.disconnect()) }
        tabs[page.folder.connectionID] = tab
        return true
    }

    func installFolderTab(_ opened: SeafileFolderTab, from origin: SeafilePage, selected: SeafileItem?,
                          in browser: BrowserViewController) -> Bool {
        guard let tab = browser.currentSeafileTab, tab.page?.id == origin.id, tab.isConnected,
              tabs[origin.folder.connectionID] === tab else { return false }
        let bound = if let selected { opened.matches(selected, from: origin) } else { opened.matchesCurrentFolder(from: origin) }
        guard bound else { return false }
        let title = browser.tabs[browser.activeIndex].connectionName(for: .seafile(origin.folder))
        return install(opened.session, page: opened.page, in: browser, catalog: selected == nil && origin.folder.isRoot,
            savedShortcut: tab.savedShortcut, nickname: title)
    }

    func installFormerFolder(_ opened: SeafileFolderTab, from report: SeafileTrashReport, origin: SeafilePage,
                             selected: SeafileTrashReport.Item, in browser: BrowserViewController) -> Bool {
        guard let tab = browser.currentSeafileTab, tab.page?.id == origin.id, tab.isConnected,
              tabs[origin.folder.connectionID] === tab, opened.matchesFormerFolder(selected, from: report, in: origin) else { return false }
        return install(opened.session, page: opened.page, in: browser, catalog: false, savedShortcut: tab.savedShortcut)
    }

    func disconnect(_ tab: SeafileTabController) {
        guard tabs.removeValue(forKey: tab.root.connectionID) === tab else { return }
        retain(tab.disconnect())
    }

    private func retain(_ drain: Task<Void, Never>) {
        drains.retain(drain)
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: {
                connection?.window?.close()
                return [shortcutObservation, openingShortcut].compactMap { $0 }
            },
            disconnectTabs: {
                shortcutObservation = nil
                for tab in Array(tabs.values) { disconnect(tab) }
            }
        )
    }

    #if DEBUG
    func installGenerated(_ session: SeafileSession, page: SeafilePage, in browser: BrowserViewController,
                          replacing: SeafileReconnectVisit? = nil) -> Bool {
        browser.isControlledVerification && install(session, page: page, in: browser, replacing: replacing)
    }

    func verifySignInSurface(settings: BrowserSettings, capture: URL, replacing: SeafileReconnectVisit? = nil,
                             allowingServerChanges: Bool = true, sessionWriteChoice: Bool = false) async throws -> Bool {
        guard let vault else { return false }
        let controller = SeafileConnectionWindow(settings: settings, vault: vault,
            allowingServerChanges: allowingServerChanges, sessionWriteChoice: sessionWriteChoice, replacing: replacing)
        guard let window = controller.window else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        do {
            try Task.checkCancellation()
            guard controller.verifyControls() else { window.close(); await drain?.value; return false }
            try await UIVerification.snapshot(window, to: capture)
            guard controller.verifySavedControls() else { window.close(); await drain?.value; return false }
            try await UIVerification.snapshot(window, to: capture.deletingLastPathComponent()
                .appendingPathComponent(replacing == nil ? "seafile-saved-connection.png" : "seafile-saved-reconnect.png"))
        } catch {
            window.close()
            await drain?.value
            throw error
        }
        window.close()
        await drain?.value
        return true
    }

    func verifySetupPages(_ setup: NetworkConnectionSetup, settings: BrowserSettings, capture: URL) async throws {
        guard let vault else { throw UIVerification.Failure(message: "No generated Seafile connection store") }
        let controller = SeafileConnectionWindow(settings: settings, vault: vault, allowingServerChanges: true,
            sessionWriteChoice: true, setup: setup)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifySetupPages(capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }

    func verifyServerCheck(_ setup: NetworkConnectionSetup, in browser: BrowserViewController, capture: URL) async throws {
        guard let vault else { throw UIVerification.Failure(message: "No generated Seafile connection store") }
        let session = SeafileSession(generatedRequest: { request, limit in
            guard request.url?.absoluteString == "https://seafile.example.test/team/api2/server-info/",
                  request.httpMethod == "GET", request.httpBody == nil, limit == 16 << 10,
                  request.value(forHTTPHeaderField: "Authorization") == nil,
                  request.value(forHTTPHeaderField: "Cookie") == nil else { throw SeafileFailure.changed }
            return (200, Data(#"{"version":"13.0.25","features":[]}"#.utf8), [:])
        })
        let controller = SeafileConnectionWindow(settings: browser.settings, vault: vault, allowingServerChanges: true,
            sessionWriteChoice: true, setup: setup, session: session)
        controller.bind(to: browser)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifyServerCheck(capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }
    #endif
}

@MainActor private final class SeafileConnectionWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private enum SavedState { case unchecked, absent, available, unavailable }
    private enum Form { case credentials, verification, saved, ready }

    private let session: SeafileSession
    private let vault: SeafileSavedConnection
    private let sessionWriteChoice: Bool
    let replacing: SeafileReconnectVisit?
    let setup: NetworkConnectionSetup?
    private let address = NSTextField(string: "")
    private let username = NSTextField(string: "")
    private let password = NSSecureTextField(string: "")
    private let nicknameField = NSTextField(string: "")
    private let code = NSSecureTextField(string: "")
    private let codeLabel = NSTextField(labelWithString: "Verification Code")
    private let primary = NSButton(title: "Sign In", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let checkServer = NSButton(title: "Check Server", target: nil, action: nil)
    private let remember = NSButton(checkboxWithTitle: "Keep me signed in on this Mac", target: nil, action: nil)
    private let allowUploads = NSButton(checkboxWithTitle: "Allow new libraries, folders and files", target: nil, action: nil)
    private let allowLibraryRenames = NSButton(checkboxWithTitle: "Allow library renames for this session", target: nil, action: nil)
    private let alternate = NSButton(title: "Use Another Account…", target: nil, action: nil)
    private let forget = NSButton(title: "Forget Saved Sign-In…", target: nil, action: nil)
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let setupPages = NSSegmentedControl(labels: ["Basic", "Extra"], trackingMode: .selectOne, target: nil, action: nil)
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let indicator = NativeActivityIndicator()
    private var credentialFields: NSStackView?
    private var verificationFields: NSStackView?
    private var savedActions: NSStackView?
    private var extraFields: NSStackView?
    private weak var browser: BrowserViewController?
    private var pending: Task<Void, Never>?
    private var reportsServerCheck = false
    private var ready: SeafilePage?
    private var readyNickname: String?
    private var readyShortcut: SeafileSavedConnection.SavedShortcut?
    private var observedShortcut: SeafileSavedConnection.SavedShortcut?
    private let usesConnectionCatalogue: Bool
    private var needsVerification = false
    private var savedState = SavedState.unchecked
    private var useAnotherAccount = false
    private var rememberAfterVerification = false
    private var lastForm: Form?
    private var lastHeight: CGFloat?
    private var closed = false
    private var transferred = false
    var adopt: ((SeafileSession, SeafilePage, BrowserViewController, SeafileSavedConnection.SavedShortcut?) -> Bool)?
    var savedConnectionChanged: ((SeafileSavedConnection.SavedShortcut?) -> Void)?
    var didClose: ((Task<Void, Never>?) -> Void)?
    private var showsExtraPage: Bool { extraFields != nil && setupPages.selectedSegment == 1 }

    init(settings: BrowserSettings, vault: SeafileSavedConnection, allowingServerChanges: Bool, sessionWriteChoice: Bool,
         replacing: SeafileReconnectVisit? = nil,
         setup: NetworkConnectionSetup? = nil, session: SeafileSession? = nil, choosingAnotherAccount: Bool = false,
         usesConnectionCatalogue: Bool = false) {
        self.vault = vault
        self.session = session ?? SeafileSession(allowingServerChanges: allowingServerChanges)
        self.sessionWriteChoice = sessionWriteChoice
        self.replacing = replacing
        self.usesConnectionCatalogue = usesConnectionCatalogue
        self.setup = setup
        useAnotherAccount = choosingAnotherAccount
        let content = NSViewController()
        content.view = NSView()
        let window = ToolWindowChrome.makeWindow(title: replacing == nil ? "Connect to Seafile" : "Reconnect to Seafile",
            size: .init(width: 480, height: 360),
            minimumSize: .init(width: 430, height: 350), content: content)
        super.init(window: window)
        window.delegate = self
        setup?.installNavigation(in: window) { [weak self] in
            self.map { $0.pending == nil && !$0.closed } == true
        }
        let fields: [(NSTextField, String)] = [(address, "Server Address"), (username, "Account"),
            (password, "Password"), (code, "Verification Code")]
        address.placeholderString = "https://seafile.example.com"
        address.delegate = self
        if let replacing {
            address.stringValue = replacing.identity.serverAddress
            address.isEditable = false
            address.isSelectable = true
        }
        username.placeholderString = "Email or username"
        for (field, label) in fields {
            field.setAccessibilityLabel(label)
            field.target = self
            field.action = field === address || field === username ? #selector(advanceCredentials(_:)) : #selector(start)
        }
        for button in [primary, cancel, alternate, forget, checkServer] { button.bezelStyle = .rounded; button.target = self }
        primary.action = #selector(start)
        primary.keyEquivalent = "\r"
        cancel.action = #selector(stopOrClose)
        cancel.keyEquivalent = "\u{1b}"
        checkServer.action = #selector(probeServer)
        checkServer.setAccessibilityIdentifier("seafile-check-server")
        checkServer.toolTip = "Check the Seafile address without sending your sign-in details."
        alternate.action = #selector(toggleAlternate)
        forget.action = #selector(confirmForget)
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.setAccessibilityLabel("Connecting to Seafile")
        if sessionWriteChoice { allowUploads.title = "Allow new libraries, folders and files for this session" }
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        feedback.textColor = .secondaryLabelColor
        feedback.setAccessibilityLabel("Seafile connection status")
        let statusRow = stack([indicator, feedback], orientation: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = stack([checkServer, spacer, cancel, primary], orientation: .horizontal)
        var inputs: [NSView] = [NSTextField(labelWithString: "Server Address"), address,
            NSTextField(labelWithString: "Account"), username, NSTextField(labelWithString: "Password"), password]
        if setup == nil {
            if replacing == nil {
                nicknameField.placeholderString = "Optional connection name"
                nicknameField.setAccessibilityLabel("Connection nickname")
                nicknameField.setAccessibilityIdentifier("network-connection-nickname")
                nicknameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
                inputs.append(stack([NSTextField(labelWithString: "Name"), nicknameField], orientation: .horizontal))
            }
            inputs.append(remember)
        }
        let form = stack(inputs, orientation: .vertical, spacing: 6)
        form.alignment = .leading
        credentialFields = form
        let challenge = stack([codeLabel, code], orientation: .vertical, spacing: 6)
        challenge.alignment = .leading
        verificationFields = challenge
        let saved = stack([alternate, forget], orientation: .horizontal, spacing: 8)
        savedActions = saved
        var rows: [NSView] = [heading, form, challenge]
        if let setup {
            setupPages.selectedSegment = 0
            setupPages.target = self
            setupPages.action = #selector(selectSetupPage)
            setupPages.setAccessibilityLabel("Connection setup page")
            let extra = stack([setup.nicknameRow(rememberedWithConnection: true), remember], orientation: .vertical, spacing: 12)
            extra.alignment = .leading
            extraFields = extra
            rows = [heading, setupPages, form, challenge, extra]
        }
        let body = stack(rows + [allowUploads, allowLibraryRenames, saved, statusRow, actions], orientation: .vertical, spacing: 14)
        pin(body, inside: content.view, inset: 20)
        for child in [heading, form, challenge, statusRow, actions] {
            child.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        for input in [address, username, password] { input.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true }
        code.widthAnchor.constraint(equalTo: challenge.widthAnchor).isActive = true
        ToolWindowChrome.install(in: window, settings: settings)
        render()
    }

    required init?(coder: NSCoder) { nil }

    func bind(to browser: BrowserViewController) {
        if pending == nil { self.browser = browser }
    }

    func checkSavedConnection() {
        guard !closed, pending == nil, savedState == .unchecked else { return }
        let id = replacing?.savedShortcut?.id
        if usesConnectionCatalogue, id == nil {
            savedState = .absent
            render()
            return
        }
        let vault = vault
        pending = Task { [weak self] in
            defer {
                if let self {
                    pending = nil
                    render()
                    if !closed, form == .credentials, let window, window.isKeyWindow {
                        window.makeFirstResponder(window.initialFirstResponder)
                    }
                }
            }
            do {
                let shortcut = try await vault.savedShortcut(id: id)
                try Task.checkCancellation()
                guard let self, !closed else { return }
                observedShortcut = shortcut
                savedState = shortcut == nil ? .absent : .available
                feedback.stringValue = ""
            } catch {
                guard let self, !closed else { return }
                savedState = .unavailable
                feedback.stringValue = Task.isCancelled ? "Checking for saved sign-in stopped."
                    : "Keychain is unavailable. You can sign in for this session."
            }
        }
        feedback.stringValue = "Checking for a saved sign-in…"
        render()
    }

    @objc private func advanceCredentials(_ field: NSTextField) {
        guard !closed, pending == nil, form == .credentials, let window else { return }
        field.validateEditing()
        if field === address {
            guard (try? SeafileServer(address: address.stringValue)) != nil else {
                feedback.stringValue = SeafileFailure.invalidAddress.userMessage
                return
            }
            if !reportsServerCheck { feedback.stringValue = "" }
            window.makeFirstResponder(username)
        } else if field === username {
            guard !username.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                feedback.stringValue = "Enter your Seafile account."
                return
            }
            if !reportsServerCheck { feedback.stringValue = "" }
            window.makeFirstResponder(password)
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === address, reportsServerCheck, pending == nil else { return }
        reportsServerCheck = false
        feedback.stringValue = ""
    }

    @objc private func probeServer() {
        guard !closed, pending == nil, setup != nil, form == .credentials, !showsExtraPage,
              let window, window.attachedSheet == nil, let browser, window.isKeyWindow || browser.isControlledVerification
        else { return }
        guard setup?.isCurrent(in: browser) == true else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
        address.validateEditing()
        reportsServerCheck = true
        guard let server = try? SeafileServer(address: address.stringValue) else {
            feedback.stringValue = SeafileFailure.invalidAddress.userMessage
            window.makeFirstResponder(address)
            return
        }
        let session = session
        pending = Task { [weak self, weak browser] in
            let result: Result<String, Error>
            do { result = .success(try await session.checkServer(at: server)) }
            catch { result = .failure(error) }
            guard let self, !closed else { return }
            pending = nil
            if Task.isCancelled { feedback.stringValue = "Server check stopped." }
            else if let browser, setup?.isCurrent(in: browser) == true,
                    (try? SeafileServer(address: address.stringValue)) == server {
                feedback.stringValue = switch result {
                case .success(let version): "Seafile \(version) responded. Sign in to open your libraries."
                case .failure(let error): (error as? SeafileFailure ?? .unavailable).userMessage
                }
            } else { feedback.stringValue = NetworkConnectionSetup.expiredMessage }
            render()
        }
        feedback.stringValue = "Checking the Seafile server…"
        render()
    }

    @objc private func start() {
        guard !closed, pending == nil, let window, window.isKeyWindow, window.attachedSheet == nil,
              let browser, browser.isActiveCommandPane, !browser.isBrowserSuspended,
              let owner = browser.viewIfLoaded?.window else { return }
        guard setup?.isCurrent(in: browser) != false else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
        guard replacing?.isCurrent(in: browser) != false else {
            feedback.stringValue = "This tab changed. Open Reconnect from the original tab again."
            return
        }
        reportsServerCheck = false
        if let ready { open(ready, in: browser); return }
        let openingSaved = form == .saved
        let shortcut = openingSaved ? observedShortcut : nil
        if openingSaved, shortcut == nil { return }
        nicknameField.validateEditing()
        let nickname = openingSaved ? nil : setup?.enteredNickname ?? ConnectionNickname.normalized(nicknameField.stringValue)
        let shouldRemember: Bool
        let connectingMessage: String
        let request: @Sendable () async throws -> SeafilePage
        if needsVerification {
            code.validateEditing()
            let value = code.stringValue
            clear(code)
            shouldRemember = rememberAfterVerification
            connectingMessage = "Checking the code…"
            request = { [session] in try await session.verify(code: value) }
        } else if openingSaved {
            shouldRemember = false
            connectingMessage = "Opening the saved Seafile sign-in…"
            let optedIn = sessionWriteChoice && allowUploads.state == .on
            let renames = allowLibraryRenames.state == .on
            request = { [session, vault, replacing] in
                try await session.connectSaved(from: vault, allowingWritesForThisSession: optedIn,
                    allowingLibraryRenameForThisSession: renames, matching: replacing?.identity, shortcut: shortcut)
            }
        } else {
            address.validateEditing()
            username.validateEditing()
            password.validateEditing()
            guard let server = try? SeafileServer(address: address.stringValue) else {
                feedback.stringValue = SeafileFailure.invalidAddress.userMessage
                focusBasic(address, in: window)
                return
            }
            let account = username.stringValue, secret = password.stringValue
            guard !account.isEmpty, !secret.isEmpty else {
                feedback.stringValue = "Enter your Seafile account and password."
                focusBasic(account.isEmpty ? username : password, in: window)
                return
            }
            clear(password)
            let permitsUploads = session.allowsServerChanges && allowUploads.state == .on
            let renames = session.allowsServerChanges && allowLibraryRenames.state == .on
            shouldRemember = savedState == .absent && remember.state == .on
            rememberAfterVerification = shouldRemember
            if showsExtraPage { setupPages.selectedSegment = 0 }
            connectingMessage = "Contacting your Seafile server…"
            request = { [session, replacing] in
                try await session.connect(to: server, username: account, password: secret, allowingUploads: permitsUploads,
                    allowingNewItems: permitsUploads, allowingLibraryCreation: permitsUploads,
                    allowingLibraryRename: renames, matching: replacing?.identity)
            }
        }
        let tab = browser.activeID, visit = browser.locationVisitID
        pending = Task { [weak self, weak browser, weak owner, session, vault] in
            defer { self?.pending = nil; self?.render() }
            do {
                let page = try await request()
                guard let self, !closed else { return }
                if let setup, browser.map({ setup.isCurrent(in: $0) }) != true {
                    feedback.stringValue = NetworkConnectionSetup.expiredMessage
                    return
                }
                ready = page
                readyNickname = nickname
                readyShortcut = shortcut
                needsVerification = false
                if shouldRemember {
                    do {
                        let remembered = try await session.rememberConnection(in: vault, nickname: nickname,
                            addingConnection: usesConnectionCatalogue)
                        readyShortcut = remembered
                        savedConnectionChanged?(remembered)
                    }
                    catch {
                        guard !closed else { return }
                        feedback.stringValue = Task.isCancelled ? "Saving the sign-in stopped. You can open your libraries for this session."
                            : (error as? SeafileFailure ?? .savedConnectionUnavailable).userMessage + " You can open your libraries for this session."
                        return
                    }
                }
                guard !closed else { return }
                if !Task.isCancelled, let browser, let owner, browser.viewIfLoaded?.window === owner,
                   browser.activeID == tab, browser.locationVisitID == visit, browser.isActiveCommandPane,
                   !browser.isBrowserSuspended { open(page, in: browser) }
                else {
                    feedback.stringValue = replacing == nil ? "Your libraries are ready. Open them from the current pane."
                        : "This tab changed. Open Reconnect from the original tab again."
                }
            } catch {
                if Task.isCancelled { await session.disconnect() }
                guard let self, !closed else { return }
                let failure = error as? SeafileFailure ?? .unavailable
                if openingSaved, failure == .savedConnectionMissing {
                    // The slot could have been replaced. Recheck attributes
                    // before presenting a new saved connection or a Save choice.
                    do {
                        let current = try await vault.savedShortcut(id: shortcut?.id)
                        guard !closed, !Task.isCancelled else { return }
                        observedShortcut = current
                        savedState = observedShortcut == nil ? .absent : .available
                        savedConnectionChanged?(observedShortcut)
                    } catch { savedState = .unavailable }
                    resetWriteChoices()
                }
                if openingSaved, failure == .savedAccountChanged || failure == .reconnectAccountChanged {
                    useAnotherAccount = true
                    resetWriteChoices()
                }
                needsVerification = !Task.isCancelled && failure == .verificationRequired
                feedback.stringValue = Task.isCancelled ? "Sign-in stopped." : failure.userMessage
            }
        }
        feedback.stringValue = connectingMessage
        render()
    }

    @objc private func toggleAlternate() {
        guard !closed, pending == nil, ready == nil, savedState == .available, !needsVerification else { return }
        useAnotherAccount.toggle()
        reportsServerCheck = false
        clear(password)
        resetWriteChoices()
        feedback.stringValue = ""
        render()
    }

    private func resetWriteChoices() {
        allowUploads.state = .off
        allowLibraryRenames.state = .off
    }

    @objc private func confirmForget() {
        guard !closed, pending == nil, ready == nil, savedState == .available,
              let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Forget the saved Seafile sign-in?"
        alert.informativeText = "This removes the sign-in from this Mac. Seafile’s device access stays in your server account."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Forget Sign-In").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .alertSecondButtonReturn, let self, let window, window === self.window,
                  !closed, pending == nil, savedState == .available else { return }
            removeSavedConnection()
        }
    }

    private func removeSavedConnection() {
        guard let observedShortcut else { return }
        pending = Task { [weak self, vault] in
            defer { self?.pending = nil; self?.render() }
            do {
                try await vault.forget(matching: observedShortcut)
                guard let self else { return }
                savedConnectionChanged?(nil)
                guard !closed else { return }
                self.observedShortcut = nil
                savedState = .absent
                useAnotherAccount = false
                resetWriteChoices()
                feedback.stringValue = "Saved sign-in removed from this Mac."
            } catch {
                guard let self, !closed else { return }
                feedback.stringValue = Task.isCancelled ? "Removing the saved sign-in stopped."
                    : (error as? SeafileFailure ?? .savedConnectionUnavailable).userMessage
            }
        }
        feedback.stringValue = "Removing the saved sign-in…"
        render()
    }

    private func open(_ page: SeafilePage, in browser: BrowserViewController) {
        guard adopt?(session, page, browser, readyShortcut) == true else {
            feedback.stringValue = replacing == nil ? "Your libraries are ready. Open them when the browser can add a tab."
                : "This tab changed. Open Reconnect from the original tab again."
            return
        }
        if let readyNickname {
            if let setup { setup.nameInstalledConnection(in: browser, name: readyNickname) }
            else { browser.nameCurrentCloudConnection(readyNickname) }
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
            feedback.stringValue = reportsServerCheck ? "Stopping server check…" : "Stopping sign-in…"
        } else { window?.close() }
    }

    private var form: Form {
        if ready != nil { return .ready }
        if needsVerification { return .verification }
        return savedState == .available && !useAnotherAccount ? .saved : .credentials
    }

    private func render() {
        let form = form
        let idle = !closed && pending == nil
        if form != .credentials { setupPages.selectedSegment = 0 }
        let extra = showsExtraPage
        setupPages.isHidden = extraFields == nil || form != .credentials
        setupPages.isEnabled = idle && form == .credentials
        checkServer.isHidden = setup == nil || form != .credentials || extra
        checkServer.isEnabled = idle && !checkServer.isHidden
        extraFields?.isHidden = !extra
        setup?.showNickname(extra, editable: idle && extra)
        for input in [address, username, password] { input.isEnabled = idle && form == .credentials }
        credentialFields?.isHidden = form != .credentials || extra
        verificationFields?.isHidden = form != .verification
        code.isEnabled = idle && form == .verification
        remember.isHidden = savedState != .absent
        remember.isEnabled = idle && form == .credentials && savedState == .absent
        nicknameField.isEnabled = idle && form == .credentials
        let showsWriteChoice = session.allowsServerChanges
            && (form == .credentials && (extraFields == nil || extra) || form == .saved && sessionWriteChoice)
        allowUploads.isHidden = !showsWriteChoice
        allowUploads.isEnabled = idle && showsWriteChoice
        let showsRenameChoice = session.allowsServerChanges
            && (form == .credentials && (extraFields == nil || extra) || form == .saved)
        allowLibraryRenames.isHidden = !showsRenameChoice
        allowLibraryRenames.isEnabled = idle && showsRenameChoice
        savedActions?.isHidden = savedState != .available || form == .ready || form == .verification
        alternate.title = useAnotherAccount ? "Use Saved Sign-In" : replacing == nil ? "Use Another Account…" : "Enter Account Details…"
        alternate.isEnabled = idle
        forget.isEnabled = idle
        forget.isHidden = usesConnectionCatalogue
        heading.stringValue = switch form {
        case .credentials:
            if extra { "Choose a name, saved sign-in and file access for this connection." }
            else if replacing != nil { "Sign in with the account that originally opened this Seafile tab." }
            else if session.allowsServerChanges { "Sign in to your Seafile server to open your libraries in Traverse." }
            else { "Sign in to browse your Seafile libraries and save local copies." }
        case .verification: "Enter the verification code for your Seafile account."
        case .saved: replacing == nil ? "Open your libraries with the Seafile sign-in saved in Keychain."
            : "Reconnect this tab with the matching sign-in on this Mac."
        case .ready: replacing == nil ? "Your Seafile libraries are ready to open." : "Your Seafile libraries are ready to reopen in this tab."
        }
        primary.isEnabled = idle
        primary.title = switch form {
        case .credentials: "Sign In"
        case .verification: "Verify"
        case .saved: "Open Saved Connection"
        case .ready: "Open Libraries"
        }
        cancel.title = pending == nil ? "Cancel" : "Stop"
        indicator.show(pending != nil && !closed)
        let pageHeight: CGFloat = switch form {
        case .credentials:
            if extra { savedState == .available ? 300 : 273 }
            else if extraFields != nil { savedState == .available ? 390 : 354 }
            else { (savedState == .available ? 388 : 368) + (replacing == nil ? 28 : 0) }
        case .verification: 208
        case .saved: sessionWriteChoice ? 230 : 196
        case .ready: 175
        }
        if (form != lastForm || pageHeight != lastHeight), let window {
            lastForm = form
            lastHeight = pageHeight
            let target = window.frameRect(forContentRect: .init(origin: .zero,
                size: .init(width: window.contentLayoutRect.width, height: pageHeight))).size
            window.minSize = .init(width: 430, height: target.height)
            window.setFrame(.init(x: window.frame.minX, y: window.frame.maxY - target.height,
                width: window.frame.width, height: target.height), display: window.isVisible)
            window.initialFirstResponder = switch form {
            case .credentials: extra ? setupPages : (replacing == nil ? address : username)
            case .verification: code
            case .saved, .ready: primary
            }
            if window.isKeyWindow { window.makeFirstResponder(window.initialFirstResponder) }
        }
    }

    @objc private func selectSetupPage() {
        guard extraFields != nil, form == .credentials, !closed, pending == nil else { return }
        if showsExtraPage {
            for field in [address, username, password] { field.validateEditing() }
        } else { _ = setup?.enteredNickname }
        render()
    }

    private func focusBasic(_ field: NSTextField, in window: NSWindow) {
        if showsExtraPage {
            setupPages.selectedSegment = 0
            render()
        }
        window.makeFirstResponder(field)
    }

    private func clear(_ input: NSSecureTextField) {
        input.abortEditing()
        input.stringValue = ""
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        clear(password)
        clear(code)
        if transferred { didClose?(nil); return }
        let pending = pending
        pending?.cancel()
        didClose?(Task { [session] in
            await session.disconnect()
            await pending?.value
        })
    }

    #if DEBUG
    func verifyServerCheck(capture: URL) async throws {
        guard let window, let browser, let origin = browser.viewIfLoaded?.window, let setup else {
            throw UIVerification.Failure(message: "Missing generated Seafile setup")
        }
        if !origin.isVisible { origin.orderBack(nil) }
        try UIVerification.require(setup.isCurrent(in: browser), "The generated Seafile setup has no current origin")
        let tab = browser.activeID, tabs = browser.tabs.count
        savedState = .absent
        address.stringValue = "https://seafile.example.test/team/"
        username.stringValue = "generated"
        password.stringValue = "generated-password"
        remember.state = .on
        render()
        try UIVerification.require(!checkServer.isHidden && checkServer.isEnabled && primary.title == "Sign In",
            "Check Server did not appear on Basic")
        guard let action = checkServer.action, NSApp.sendAction(action, to: checkServer.target, from: checkServer) else {
            throw UIVerification.Failure(message: "Check Server did not dispatch")
        }
        await pending?.value
        try UIVerification.require(ready == nil && feedback.stringValue == "Seafile 13.0.25 responded. Sign in to open your libraries."
            && primary.title == "Sign In" && remember.state == .on && !password.stringValue.isEmpty
            && browser.activeID == tab && browser.tabs.count == tabs, "The server check altered the entered sign-in or opened a tab")
        try await UIVerification.snapshot(window, to: capture)
        address.stringValue = "https://other.example.test/"
        controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: address))
        try UIVerification.require(feedback.stringValue.isEmpty, "Editing the address retained an earlier server check")
        setupPages.selectedSegment = 1
        selectSetupPage()
        try UIVerification.require(checkServer.isHidden, "Check Server should stay with the address")
    }

    func verifySetupPages(capture: URL) async throws {
        guard let window, let extraFields, let setup else { throw UIVerification.Failure(message: "Missing Seafile setup pages") }
        savedState = .absent
        render()
        let nickname = UIVerification.viewTree(from: extraFields).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "network-connection-nickname" }
        try UIVerification.require(credentialFields?.isHidden == false && extraFields.isHidden && allowUploads.isHidden
            && allowLibraryRenames.isHidden && allowLibraryRenames.state == .off
            && allowUploads.state == .off && remember.state == .off, "Seafile Basic did not keep writes opt-in")
        address.stringValue = "https://seafile.example.test"
        setupPages.selectedSegment = 1
        selectSetupPage()
        nickname?.stringValue = "Generated Libraries"
        remember.state = .on
        allowUploads.state = .on
        allowLibraryRenames.state = .on
        try UIVerification.require(credentialFields?.isHidden == true && !extraFields.isHidden && allowUploads.isEnabled
            && allowLibraryRenames.isEnabled && remember.isEnabled && controlsFit(), "Seafile Extra did not show its connection settings")
        try await UIVerification.snapshot(window, to: capture)
        setupPages.selectedSegment = 0
        selectSetupPage()
        try UIVerification.require(address.stringValue == "https://seafile.example.test" && setup.enteredNickname == "Generated Libraries"
            && remember.state == .on && allowUploads.state == .on && allowLibraryRenames.state == .on,
            "Changing the page discarded Seafile settings")
        needsVerification = true
        render()
        try UIVerification.require(!code.isHiddenOrHasHiddenAncestor && setupPages.isHidden && extraFields.isHidden
            && primary.title == "Verify" && controlsFit(), "Seafile did not present its own verification step")
    }

    func verifyControls() -> Bool {
        savedState = .absent
        render()
        guard window?.initialFirstResponder === (replacing == nil ? address : username), address.isEnabled, password.isEnabled,
              address.isEditable == (replacing == nil), address.stringValue == (replacing?.identity.serverAddress ?? ""),
              primary.title == "Sign In", primary.keyEquivalent == "\r", cancel.keyEquivalent == "\u{1b}",
              address.action == #selector(advanceCredentials(_:)), username.action == #selector(advanceCredentials(_:)),
              password.action == #selector(start), code.action == #selector(start),
              verificationFields?.isHidden == true, password.stringValue.isEmpty, remember.state == .off,
              remember.isEnabled && !remember.isHidden, allowUploads.state == .off,
              allowUploads.isEnabled == session.allowsServerChanges, allowUploads.isHidden != session.allowsServerChanges,
              controlsFit() else { return false }
        needsVerification = true
        render()
        let challenged = !address.isEnabled && window?.initialFirstResponder === code && verificationFields?.isHidden == false
            && code.isEnabled && primary.title == "Verify" && controlsFit()
        needsVerification = false
        render()
        return challenged
    }

    func verifySavedControls() -> Bool {
        savedState = .available
        render()
        guard primary.title == "Open Saved Connection", window?.initialFirstResponder === primary,
              credentialFields?.isHidden == true, savedActions?.isHidden == false,
              allowUploads.isHidden == !sessionWriteChoice, allowUploads.state == .off, controlsFit() else { return false }
        if sessionWriteChoice { allowUploads.state = .on }
        allowLibraryRenames.state = .on
        toggleAlternate()
        let alternative = credentialFields?.isHidden == false && remember.isHidden && primary.title == "Sign In" && controlsFit()
        toggleAlternate()
        return alternative && allowUploads.state == .off && allowLibraryRenames.state == .off && controlsFit()
    }

    private func controlsFit() -> Bool {
        guard let content = window?.contentView else { return false }
        content.layoutSubtreeIfNeeded()
        let visible = [primary, cancel, address, username, password, code, allowUploads, allowLibraryRenames, remember, alternate, forget]
            .filter { !$0.isHiddenOrHasHiddenAncestor }
        return visible.allSatisfy { content.bounds.insetBy(dx: -1, dy: -1).contains($0.convert($0.bounds, to: content)) }
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canConnectSeafile: Bool { ApplicationSeafile.available && canOpenCloudFolder }

    @objc func connectSeafile(_ sender: Any?) {
        guard canConnectSeafile else { return }
        ApplicationSeafile.shared.show(from: self)
    }

    @objc func reconnectSeafile(_ sender: Any?) {
        guard canConnectSeafile, let visit = SeafileReconnectVisit(from: self) else { return }
        ApplicationSeafile.shared.show(from: self, replacing: visit)
    }
}
