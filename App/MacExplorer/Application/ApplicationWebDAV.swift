import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor final class ApplicationWebDAV {
    static let shared = ApplicationWebDAV()
    static var available: Bool {
        (allowsServerChanges && !GeneratedArchiveDriveReview.requested) || PreviewCloudConnections.available || DirectCloudConnections.available
    }
    private static var allowsServerChanges: Bool {
        AppFeatureAvailability.policy.edition == .development || PreviewCloudConnections.available || DirectCloudConnections.available
    }
    static func allowsOriginalSave(on provider: WebDAVProvider) -> Bool {
        switch provider {
        case .nextcloud: available
        case .ownCloudServer, .openCloud: available && allowsServerChanges
        default: false
        }
    }

    private enum ConnectionKey: Hashable {
        case new(WebDAVProvider)
        case manage(UUID)
        case reconnect(UUID)
    }
    private let savedConnections: WebDAVSavedConnections? = {
        if AppFeatureAvailability.policy.edition == .development { return .developmentLoginKeychain() }
        if DirectCloudConnections.available { return .directLoginKeychain() }
        guard let profile = PreviewCloudConnections.profile else { return nil }
        return .previewLoginKeychain(profile: profile.id, storage: profile.storage)
    }()
    private var connections: [ConnectionKey: WebDAVConnectionWindow] = [:]
    private var tabs: [UUID: WebDAVTabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var shortcutObservation: Task<Void, Never>?
    private var openingShortcut: Task<Void, Never>?
    private var checkedShortcuts = false
    private var isClosing: Bool { drains.isClosing }
    private(set) var savedShortcuts: [WebDAVSavedConnections.SavedShortcut] = []
    var hasManagedSession: Bool {
        !connections.isEmpty || !tabs.isEmpty || drains.hasPendingDrains || shortcutObservation != nil || openingShortcut != nil
    }

    private static let shortcutProviders: [WebDAVProvider] = [.nextcloud, .ownCloudServer, .ownCloudInfiniteScale, .openCloud, .standard, .synology]

    func loadSavedShortcutsIfNeeded() {
        if !checkedShortcuts { refreshSavedShortcuts() }
    }

    private func refreshSavedShortcuts() {
        checkedShortcuts = true
        guard Self.available, !isClosing, let savedConnections else { return }
        shortcutObservation?.cancel()
        shortcutObservation = Task { [weak self, previous = savedShortcuts] in
            var updated: [WebDAVSavedConnections.SavedShortcut] = []
            for provider in Self.shortcutProviders {
                guard !Task.isCancelled else { return }
                do {
                    updated += try await savedConnections.savedShortcuts(for: provider)
                } catch {
                    // An unavailable store is not confirmation that the owner removed a shortcut.
                    updated += previous.filter { $0.provider == provider }
                }
            }
            guard let self, !Task.isCancelled, !isClosing else { return }
            shortcutObservation = nil
            presentSavedShortcuts(updated)
        }
    }

    private func presentSavedShortcuts(_ shortcuts: [WebDAVSavedConnections.SavedShortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    private func savedConnectionChanged(_ shortcut: WebDAVSavedConnections.SavedShortcut?, for provider: WebDAVProvider, replacing id: UUID?) {
        guard Self.shortcutProviders.contains(provider), !isClosing else { return }
        let current = savedShortcuts.filter { $0.id != (id ?? shortcut?.id) } + [shortcut].compactMap { $0 }
        presentSavedShortcuts(Self.shortcutProviders.flatMap { provider in current.filter { $0.provider == provider } })
        if shortcut == nil, let id {
            for owner in Array(tabs.values) where owner.savedShortcut?.id == id {
                disconnect(owner, reason: "The saved connection was forgotten.")
            }
        }
        refreshSavedShortcuts()
    }

    func show(_ provider: WebDAVProvider, from browser: BrowserViewController, setup: NetworkConnectionSetup? = nil) {
        show(provider, from: browser, replacing: nil, setup: setup)
    }

    func manage(_ shortcut: WebDAVSavedConnections.SavedShortcut, from browser: BrowserViewController) {
        guard savedShortcuts.contains(shortcut) else { return }
        show(shortcut.provider, from: browser, replacing: nil, managing: shortcut)
    }

    func rename(_ shortcut: WebDAVSavedConnections.SavedShortcut, from browser: BrowserViewController) {
        guard !isClosing, savedShortcuts.contains(shortcut), let vault = savedConnections,
              let parent = browser.viewIfLoaded?.window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
        let visit = browser.locationVisitID
        Task { [weak self, weak browser, weak parent] in
            guard let self, let browser, let parent else { return }
            let prompt = NativeTextInputSheet(title: "Rename Connection", confirmTitle: "Rename",
                message: "This name appears in the sidebar, This Mac and tabs.", initial: shortcut.nickname ?? shortcut.provider.name,
                fieldLabel: "Connection name", validate: { ConnectionNickname.normalized($0) == nil ? "Enter a connection name." : nil })
            guard let name = await prompt.choose(in: parent) else { return }
            if prompt.isReturningKeyFocus { parent.makeKeyAndOrderFront(nil) }
            guard !isClosing, browser.isActiveCommandPane, browser.locationVisitID == visit,
                  browser.viewIfLoaded?.window === parent, parent.isKeyWindow, parent.attachedSheet == nil,
                  savedShortcuts.contains(shortcut) else { return }
            do {
                let renamed = try await vault.rename(shortcut, to: name)
                savedConnectionChanged(renamed, for: shortcut.provider, replacing: shortcut.id)
                for pane in ApplicationOperationCoordinator.shared.liveBrowsers where pane.isViewLoaded {
                    pane.updateSavedWebDAVShortcut(renamed, replacing: shortcut)
                }
            } catch {
                if browser.locationVisitID == visit { browser.showStatusContext("Couldn’t rename this connection") }
                refreshSavedShortcuts()
            }
        }
    }

    func reconnect(from browser: BrowserViewController) {
        guard let visit = WebDAVReconnectVisit(from: browser), visit.isCurrent(in: browser) else { return }
        show(visit.location.provider, from: browser, replacing: visit)
    }

    private func show(_ provider: WebDAVProvider, from browser: BrowserViewController, replacing visit: WebDAVReconnectVisit?,
                      setup: NetworkConnectionSetup? = nil, managing shortcut: WebDAVSavedConnections.SavedShortcut? = nil) {
        guard Self.available, !isClosing, openingShortcut == nil, !browser.isBrowserSuspended, let savedConnections,
              setup?.isCurrent(in: browser) != false else { return }
        let key = visit.map { ConnectionKey.reconnect($0.visit) } ?? shortcut.map { .manage($0.id) } ?? .new(provider)
        let controller: WebDAVConnectionWindow
        if let connection = connections[key] {
            controller = connection
            if setup != nil || controller.setup != nil {
                controller.showWindow(nil)
                if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
                return
            }
        } else {
            controller = WebDAVConnectionWindow(provider: provider, settings: browser.settings, vault: savedConnections,
                serverChanges: Self.allowsServerChanges ? .qualifiedWrites : .previewCheckedChanges, replacing: visit, setup: setup,
                checksOnlySelectedShortcut: true, selectedShortcut: shortcut ?? visit?.savedShortcut)
            connections[key] = controller
            controller.adopt = { [weak self] session, page, browser, shortcut in
                setup?.isCurrent(in: browser) != false
                    && self?.install(session, page: page, in: browser, replacing: visit, savedShortcut: shortcut) == true
            }
            controller.savedConnectionChanged = { [weak self] saved in
                self?.savedConnectionChanged(saved, for: provider, replacing: saved == nil ? shortcut?.id : nil)
            }
            controller.didClose = { [weak self, weak controller] drain in
                guard let self, let controller, connections[key] === controller else { return }
                connections.removeValue(forKey: key)
                if let drain { keepUntilDrained(drain) }
            }
            if let window = controller.window { ToolWindowChrome.position(window, relativeTo: browser.view.window) }
        }
        controller.bind(to: browser)
        controller.showWindow(nil)
        if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
        controller.checkSavedConnection()
    }

    @discardableResult func openSaved(_ shortcut: WebDAVSavedConnections.SavedShortcut, from browser: BrowserViewController) -> Bool {
        let provider = shortcut.provider
        guard savedShortcuts.contains(shortcut), !isClosing, openingShortcut == nil,
              connections[.new(provider)] == nil, browser.canConnectWebDAV, browser.isActiveCommandPane,
              browser.canOpenBrowserTab || browser.savedWebDAVTab(for: shortcut) != nil,
              let vault = savedConnections, let window = browser.viewIfLoaded?.window,
              window.isKeyWindow, window.attachedSheet == nil else { return false }
        let tab = browser.activeID, visit = browser.locationVisitID
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop connecting to \(provider.name)") { [weak self] _ in
            self?.openingShortcut?.cancel()
        }
        browser.showStatusContext(provider.name + " · Connecting…", action: stop)
        openingShortcut = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { openingShortcut = nil }
            guard let browser, let window else { return }
            @MainActor func inOrigin() -> Bool {
                browser.activeID == tab && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                    && window.isVisible && !browser.isBrowserSuspended && browser.isActiveCommandPane
            }
            @MainActor func mayOpen() -> Bool {
                !Task.isCancelled && !self.isClosing && inOrigin() && window.isKeyWindow && window.attachedSheet == nil
            }
            var opened = false
            defer {
                if !opened, inOrigin() {
                    if mayOpen() {
                        let reconnect = browser.currentStatusAction(title: "Reconnect…", description: "Open \(provider.name) sign-in") {
                            ApplicationWebDAV.shared.manage(shortcut, from: $0)
                        }
                        browser.showStatusContext(provider.name + " · Saved connection unavailable", action: reconnect)
                    } else {
                        browser.refreshStatus()
                        browser.updateLocalStatusContext()
                    }
                }
            }
            do {
                guard mayOpen() else { return }
                if let existing = browser.savedWebDAVTab(for: shortcut) {
                    guard try await vault.matches(shortcut) else { throw WebDAVFailure.savedConnectionMissing }
                    guard mayOpen() else { return }
                    if browser.focusCloudStorageLocation(.webDAV(existing.root)) { opened = true; return }
                }
                let session = WebDAVSession(serverChanges: Self.allowsServerChanges ? .qualifiedWrites : .previewCheckedChanges,
                    originalSaveProvider: Self.allowsOriginalSave(on: provider) ? provider : nil)
                do {
                    let page = try await session.connectSaved(provider, from: vault, shortcut: shortcut)
                    if mayOpen(), install(session, page: page, in: browser, savedShortcut: shortcut) {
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

    private func install(_ session: WebDAVSession, page: WebDAVFolderPage, in browser: BrowserViewController,
                         replacing visit: WebDAVReconnectVisit? = nil, initiallySelecting selection: UUID? = nil,
                         savedShortcut: WebDAVSavedConnections.SavedShortcut? = nil, nickname: String? = nil) -> Bool {
        guard Self.available, !isClosing, page.serverChanges != .qualifiedWrites || Self.allowsServerChanges,
              !page.canCreateStandardRootFile || Self.allowsServerChanges,
              tabs[page.folder.connectionID] == nil,
              visit.map({ $0.identity == page.reconnectIdentity }) != false else { return false }
        let tab = WebDAVTabController(session: session, page: page, initiallySelecting: selection, savedShortcut: savedShortcut)
        guard browser.installWebDAVTab(tab, replacing: visit, nickname: nickname) else { return false }
        tabs[page.folder.connectionID] = tab
        return true
    }

    func installProjectSpace(_ session: WebDAVSession, page: WebDAVFolderPage, in browser: BrowserViewController) -> Bool {
        page.isProjectSpace && page.serverChanges == .readOnly && install(session, page: page, in: browser)
    }

    func installIncomingShareTab(_ session: WebDAVSession, page: WebDAVFolderPage, from origin: WebDAVFolderPage,
        item: ClassicIncomingShares.Item, marking selection: UUID?, in browser: BrowserViewController) -> Bool {
        guard browser.currentWebDAVTab?.page?.id == origin.id,
              origin.permitsIncomingShareTab(page, for: item, selecting: selection) else { return false }
        return install(session, page: page, in: browser, initiallySelecting: selection)
    }

    func installFolderTab(_ session: WebDAVSession, page: WebDAVFolderPage, from origin: WebDAVFolderPage,
                          selected item: WebDAVItem?, marking selection: UUID?, in browser: BrowserViewController) -> Bool {
        guard let source = browser.currentWebDAVTab, source.page?.id == origin.id, source.isConnected,
              tabs[origin.folder.connectionID] === source else { return false }
        let bound = if let item { origin.permitsFolderTab(page, for: item, selecting: selection) }
            else { selection == nil && origin.permitsCurrentFolderTab(page) }
        guard bound else { return false }
        let title = browser.tabs[browser.activeIndex].connectionName(for: .webDAV(origin.folder))
        return install(session, page: page, in: browser, initiallySelecting: selection, savedShortcut: source.savedShortcut, nickname: title)
    }

    #if DEBUG
    func installGenerated(_ session: WebDAVSession, page: WebDAVFolderPage, in browser: BrowserViewController,
                          replacing visit: WebDAVReconnectVisit? = nil) -> Bool {
        guard browser.isControlledVerification else { return false }
        return install(session, page: page, in: browser, replacing: visit)
    }

    func verifyConnectionSurface(_ provider: WebDAVProvider, settings: BrowserSettings, capture: URL) async throws -> Bool {
        guard let savedConnections else { return false }
        let controller = WebDAVConnectionWindow(provider: provider, settings: settings, vault: savedConnections)
        guard let window = controller.window, controller.verifyControls() else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do {
            try await UIVerification.snapshot(window, to: capture)
            if provider == .nextcloud || provider == .openCloud {
                guard try await controller.verifyWaitingForApproval(captureTo: capture.deletingLastPathComponent()
                    .appendingPathComponent(provider.rawValue + "-waiting-for-approval.png")) else {
                    window.close(); await drain?.value; return false
                }
            }
            if provider.supportsSavedConnection {
                guard controller.verifySavedControls() else { window.close(); await drain?.value; return false }
                let savedCapture = capture.deletingLastPathComponent().appendingPathComponent("saved-connection.png")
                try await UIVerification.snapshot(window, to: savedCapture)
            }
            result = .success(())
        }
        catch { result = .failure(error) }
        window.close()
        await drain?.value
        try result.get()
        return true
    }

    func verifyReconnectSurface(_ visit: WebDAVReconnectVisit, settings: BrowserSettings, capture: URL) async throws -> Bool {
        guard let savedConnections else { return false }
        let controller = WebDAVConnectionWindow(provider: visit.location.provider, settings: settings, vault: savedConnections, replacing: visit)
        guard let window = controller.window else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Bool, Error>
        do {
            let valid = controller.verifyReconnectControls()
            if valid { try await UIVerification.snapshot(window, to: capture) }
            result = .success(valid)
        } catch { result = .failure(error) }
        window.close()
        await drain?.value
        return try result.get()
    }

    func verifySetupPages(_ setup: NetworkConnectionSetup, settings: BrowserSettings, capture: URL) async throws {
        guard let savedConnections else { throw UIVerification.Failure(message: "No generated WebDAV connection store") }
        let controller = WebDAVConnectionWindow(provider: .nextcloud, settings: settings, vault: savedConnections, setup: setup)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifySetupPages(capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }

    func verifyConnectionTest(_ setup: NetworkConnectionSetup, provider: WebDAVProvider = .standard,
                              in browser: BrowserViewController, capture: URL) async throws {
        guard let savedConnections else { throw UIVerification.Failure(message: "No generated WebDAV connection store") }
        let fixtureAddress = provider == .synology ? "https://nas.example.test:5006/fixture/" : "https://storage.example.test/fixture/"
        let generated = WebDAVSession(generatedRequest: { request, statuses, _ in
            guard request.url?.absoluteString == fixtureAddress, request.httpMethod == "PROPFIND",
                  request.value(forHTTPHeaderField: "Depth") == "0", statuses == [207]
            else { throw WebDAVFailure.changed }
            let xml = """
                <d:multistatus xmlns:d="DAV:"><d:response><d:href>/fixture/</d:href>
                <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
            return (207, Data(xml.utf8), nil, nil)
        })
        let controller = WebDAVConnectionWindow(provider: provider, settings: browser.settings, vault: savedConnections,
            setup: setup, session: generated)
        controller.bind(to: browser)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifyConnectionTest(address: fixtureAddress, capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }

    func verifyInstallationCheck(_ setup: NetworkConnectionSetup, provider: WebDAVProvider = .nextcloud,
                                 in browser: BrowserViewController, capture: URL) async throws {
        guard let savedConnections else { throw UIVerification.Failure(message: "No generated WebDAV connection store") }
        let generated = WebDAVSession(generatedRequest: { request, statuses, limit in
            let expected = provider == .openCloud ? "https://files.example.test/status.php"
                : "https://files.example.test/installation/status.php"
            guard request.url?.absoluteString == expected, request.httpMethod == "GET",
                  statuses == [200], limit == 16 << 10, request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == nil else { throw WebDAVFailure.changed }
            let json = switch provider {
            case .openCloud:
                #"{"installed":true,"maintenance":false,"needsDbUpgrade":false,"versionstring":"0.1.0","product":"OpenCloud","productname":"OpenCloud","productversion":"9.2.0"}"#
            case .ownCloudInfiniteScale:
                #"{"installed":true,"maintenance":false,"needsDbUpgrade":false,"versionstring":"10.11.0","product":"Infinite Scale","productname":"Infinite Scale","productversion":"8.2.2"}"#
            default:
                #"{"installed":true,"maintenance":false,"needsDbUpgrade":false,"versionstring":"\#(provider == .ownCloudServer ? "" : "35.0.2")"}"#
            }
            return (200, Data(json.utf8), nil, nil)
        })
        let controller = WebDAVConnectionWindow(provider: provider, settings: browser.settings, vault: savedConnections,
            setup: setup, session: generated)
        controller.bind(to: browser)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifyInstallationCheck(capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }
    #endif

    func disconnect(_ tab: WebDAVTabController, reason: String? = nil) {
        guard tabs.removeValue(forKey: tab.root.connectionID) === tab else { return }
        keepUntilDrained(tab.disconnect(reason: reason))
    }

    private func keepUntilDrained(_ drain: Task<Void, Never>) {
        drains.retain(drain)
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: {
                for connection in Array(connections.values) { connection.window?.close() }
                return [shortcutObservation, openingShortcut].compactMap { $0 }
            },
            disconnectTabs: {
                shortcutObservation = nil
                for tab in Array(tabs.values) { disconnect(tab) }
            }
        )
    }
}

@MainActor private final class WebDAVConnectionWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private enum SavedState { case unchecked, absent, available, unavailable }
    private enum Form: Equatable { case newConnection, savedConnection, ready }
    private enum ConnectionTest: Equatable { case access, installation }

    private let provider: WebDAVProvider
    let setup: NetworkConnectionSetup?
    private let replacing: WebDAVReconnectVisit?
    private let vault: WebDAVSavedConnections
    private let session: WebDAVSession
    private let offersStandardRootFolderOption: Bool
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let setupPages = NSSegmentedControl(labels: ["Basic", "Extra"], trackingMode: .selectOne, target: nil, action: nil)
    private let address = NSTextField(string: "")
    private let dataRegion = NSPopUpButton(frame: .zero, pullsDown: false)
    private let identityMethod = NSButton(title: "Use App Token…", target: nil, action: nil)
    private let username = NSTextField(string: "")
    private let password = NSSecureTextField(string: "")
    private let nicknameField = NSTextField(string: "")
    private var nicknameRow: NSStackView?
    private let remember = NSButton(checkboxWithTitle: "Keep me signed in on this Mac", target: nil, action: nil)
    private let readOnly = NSButton(checkboxWithTitle: "Browse without changing server files", target: nil, action: nil)
    private let alternate = NSButton(title: "Use Another Account…", target: nil, action: nil)
    private let forget = NSButton(title: "Forget Saved Connection", target: nil, action: nil)
    private let primary = NSButton(title: "Continue in Browser", target: nil, action: nil)
    private let testAccess = NSButton(title: "Test Connection", target: nil, action: nil)
    private let checkServer = NSButton(title: "Check Server", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let help = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let indicator = NativeActivityIndicator()
    private let fields = NSStackView()
    private let credentialFields = NSStackView()
    private var extraFields: NSStackView?
    private var savedActions: NSStackView?
    private var compatibilityHeader: NSView?
    private weak var browser: BrowserViewController?
    private var ready: WebDAVFolderPage?
    private var readyNickname: String?
    private var readyShortcut: WebDAVSavedConnections.SavedShortcut?
    private var pending: Task<Void, Never>?
    private var browserApproval: URL?
    private var savedState = SavedState.unchecked
    private var observedShortcut: WebDAVSavedConnections.SavedShortcut?
    private let checksOnlySelectedShortcut: Bool
    private let selectedShortcut: WebDAVSavedConnections.SavedShortcut?
    private var connectingAnotherAccount = false
    private var usingAppCredential = false
    private var showsAddressHint = false
    private var showsTestFeedback = false
    private var feedbackText = ""
    private var lastForm = Form.newConnection
    private var lastHeight: CGFloat?
    private var closed = false
    private var transferred = false
    var adopt: ((WebDAVSession, WebDAVFolderPage, BrowserViewController, WebDAVSavedConnections.SavedShortcut?) -> Bool)?
    var savedConnectionChanged: ((WebDAVSavedConnections.SavedShortcut?) -> Void)?
    var didClose: ((Task<Void, Never>?) -> Void)?

    private var offersBrowserSignIn: Bool { provider == .nextcloud || provider == .openCloud }
    private var offersReadOnly: Bool { provider == .nextcloud || provider == .ownCloudServer }
    private var usesBrowserSignIn: Bool { offersBrowserSignIn && !usingAppCredential }
    private var showsExtraPage: Bool { extraFields != nil && setupPages.selectedSegment == 1 }
    private var showsSetupChecks: Bool { setup != nil && replacing == nil && form == .newConnection && !showsExtraPage }
    private var offersConnectionTest: Bool { showsSetupChecks && !usesBrowserSignIn }
    private var offersServerCheck: Bool {
        showsSetupChecks && (provider.usesClassicFileAPIs || provider.usesPersonalSpace)
            && (provider != .nextcloud || usesBrowserSignIn)
    }
    private var newConnectionFirstResponder: NSTextField {
        (provider.usesNamedWebDAV && provider != .kDrive) || (replacing != nil && !usesBrowserSignIn) ? username : address
    }
    private var namedUsernamePrompt: String {
        switch provider {
        case .koofr: "Enter the email address for your Koofr account."
        case .pCloud: "Enter the email address for your pCloud account."
        case .kDrive: "Enter the email address for your Infomaniak account."
        case .fastmail: "Enter your full Fastmail sign-in address."
        default: "Enter your Storage Box username, such as u12345 or u12345-sub1."
        }
    }
    private var canReopenBrowserApproval: Bool {
        usesBrowserSignIn && !closed && ready == nil && pending?.isCancelled == false && browserApproval != nil
    }

    private static func newConnectionHeight(for provider: WebDAVProvider, usesAppCredential: Bool = false) -> CGFloat {
        switch provider {
        case .nextcloud: usesAppCredential ? 388 : 286
        case .openCloud: usesAppCredential ? 378 : 285
        case .ownCloudInfiniteScale: 340
        case .ownCloudServer: 355
        case .standard, .pydioCells, .synology: 340
        case .koofr, .hetznerStorageBox, .fastmail: 280
        case .pCloud: 318
        case .kDrive: 356
        }
    }

    init(provider: WebDAVProvider, settings: BrowserSettings, vault: WebDAVSavedConnections,
         serverChanges: WebDAVServerChanges = .qualifiedWrites, replacing: WebDAVReconnectVisit? = nil,
         setup: NetworkConnectionSetup? = nil, session: WebDAVSession? = nil,
         checksOnlySelectedShortcut: Bool = false, selectedShortcut: WebDAVSavedConnections.SavedShortcut? = nil) {
        self.provider = provider
        self.setup = setup
        self.vault = vault
        self.replacing = replacing
        offersStandardRootFolderOption = provider == .standard && serverChanges == .qualifiedWrites && replacing == nil
        self.checksOnlySelectedShortcut = checksOnlySelectedShortcut
        self.selectedShortcut = selectedShortcut
        self.session = session ?? WebDAVSession(serverChanges: serverChanges,
            originalSaveProvider: ApplicationWebDAV.allowsOriginalSave(on: provider) ? provider : nil)
        let controller = NSViewController()
        controller.view = NSView()
        let height = Self.newConnectionHeight(for: provider)
        let title = replacing == nil ? "Connect \(provider.name)" : "Reconnect to \(provider.name)"
        let window = ToolWindowChrome.makeWindow(title: title,
            size: .init(width: 520, height: height),
            minimumSize: .init(width: 460, height: height - 21), content: controller)
        super.init(window: window)
        window.delegate = self
        setup?.installNavigation(in: window) { [weak self] in self.map { $0.pending == nil && !$0.closed } == true }
        let pasted: String? = if provider == .standard, let address = setup?.serverAddress, case .webDAV(let text) = address { text } else { nil }
        address.stringValue = replacing?.identity.address ?? pasted ?? ""
        address.isEditable = replacing == nil
        let fieldLabel = NSTextField(labelWithString: provider == .kDrive ? "kDrive ID"
            : provider == .standard || provider == .synology ? "WebDAV Collection Address" : "Server Address")
        address.placeholderString = switch provider {
        case .standard: "https://cloud.example.com/files/"
        case .synology: "https://nas.example.com:5006/Shared%20Files/"
        case .kDrive: "Number after /drive/ in your kDrive link"
        case .pydioCells: "https://cells.example.com"
        case .nextcloud: "HTTPS server address or Nextcloud Files link"
        case .openCloud, .ownCloudInfiniteScale: "HTTPS server address or Space WebDAV link"
        default: "cloud.example.com"
        }
        address.setAccessibilityLabel(fieldLabel.stringValue)
        address.lineBreakMode = .byClipping
        address.target = self
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(start)
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.target = self
        cancel.action = #selector(stopOrClose)
        help.bezelStyle = .helpButton
        help.target = self
        help.action = #selector(openSignInHelp)
        help.toolTip = "Open \(provider.name) sign-in help in your browser."
        help.setAccessibilityLabel("\(provider.name) Sign-In Help")
        remember.toolTip = "Save this connection for this provider in your login Keychain."
        for (button, action) in [(alternate, #selector(showAlternateSignIn)), (forget, #selector(forgetSavedConnection))] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.setAccessibilityLabel("Connecting to \(provider.name)")
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.heightAnchor.constraint(equalToConstant: 16).isActive = true
        status.setAccessibilityLabel("\(provider.name) connection status")
        status.textColor = .secondaryLabelColor
        let feedback = stack([indicator, status], orientation: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        testAccess.bezelStyle = .rounded
        testAccess.target = self
        testAccess.action = #selector(testConnection)
        testAccess.setAccessibilityIdentifier("webdav-test-connection")
        checkServer.bezelStyle = .rounded
        checkServer.target = self
        checkServer.action = #selector(checkInstallationStatus)
        checkServer.setAccessibilityIdentifier("webdav-check-server")
        checkServer.toolTip = "Read the server’s public status. No sign-in information is needed."
        let buttons = stack([help, checkServer, testAccess, spacer, cancel, primary], orientation: .horizontal)
        for field in [address, username, password] { field.delegate = self }
        let showsAddress = !provider.usesNamedWebDAV || provider == .kDrive
        var fieldViews: [NSView] = showsAddress ? [fieldLabel, address] : []
        if provider == .pCloud {
            dataRegion.addItems(withTitles: PCloudWebDAVRegion.allCases.map(\.title))
            dataRegion.target = self
            dataRegion.action = #selector(clearTestFeedback)
            dataRegion.setAccessibilityLabel("pCloud Data Region")
            let regionRow = stack([NSTextField(labelWithString: "Data Region"), dataRegion], orientation: .horizontal)
            fieldViews.append(regionRow)
        }
        if offersBrowserSignIn {
            identityMethod.bezelStyle = .inline
            identityMethod.target = self
            identityMethod.action = #selector(changeIdentityMethod)
            fieldViews.append(identityMethod)
        }
        let usernameLabel = switch provider {
        case .koofr: "Koofr Email"
        case .hetznerStorageBox: "Storage Box Username"
        case .pCloud: "pCloud Email"
        case .kDrive: "Infomaniak Email"
        case .fastmail: "Fastmail Email"
        default: "Username"
        }
        username.placeholderString = switch provider {
        case .koofr, .pCloud, .kDrive, .fastmail: "name@example.com"
        case .hetznerStorageBox: "u12345 or u12345-sub1"
        default: "Account username"
        }
        username.setAccessibilityLabel(usernameLabel)
        username.target = self
        username.action = #selector(advanceCredentialInput(_:))
        let secretLabel = if provider == .pydioCells { "Personal Access Token" }
            else if provider == .fastmail { "Files (WebDAV) App Password" }
            else if provider == .standard { "Password or App Token" }
            else if provider == .hetznerStorageBox || provider == .pCloud || provider == .synology { "Password" }
            else { provider.usesPersonalSpace ? "App Token" : "App Password" }
        password.placeholderString = secretLabel
        password.setAccessibilityLabel(secretLabel)
        password.target = self
        password.action = #selector(start)
        credentialFields.orientation = .vertical
        credentialFields.alignment = .leading
        credentialFields.spacing = 10
        for item in [NSTextField(labelWithString: usernameLabel), username,
                     NSTextField(labelWithString: secretLabel), password] {
            credentialFields.addArrangedSubview(item)
        }
        for field in [username, password] {
            field.widthAnchor.constraint(equalTo: credentialFields.widthAnchor).isActive = true
        }
        fieldViews.append(credentialFields)
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 10
        for field in fieldViews { fields.addArrangedSubview(field) }
        let savedActions = stack([alternate, forget], orientation: .horizontal)
        self.savedActions = savedActions
        readOnly.setAccessibilityIdentifier("webdav-read-only")
        readOnly.state = replacing?.isReadOnly == true ? .on : .off
        if offersStandardRootFolderOption {
            readOnly.title = "Allow new files and folders here"
            readOnly.toolTip = "Traverse checks the connected collection before creating a folder or a file up to 4 MiB."
        }
        var rows: [NSView] = [explanation, fields]
        if let setup, provider.supportsSavedConnection {
            setupPages.selectedSegment = 0
            setupPages.target = self
            setupPages.action = #selector(selectSetupPage)
            setupPages.setAccessibilityLabel("Connection setup page")
            let extra = stack([setup.nicknameRow(rememberedWithConnection: true), remember, readOnly], orientation: .vertical, spacing: 12)
            extra.alignment = .leading
            extraFields = extra
            rows = [explanation, setupPages, fields, extra]
        } else {
            if setup == nil, replacing == nil, provider.supportsSavedConnection {
                nicknameField.placeholderString = "Optional connection name"
                nicknameField.setAccessibilityLabel("Connection nickname")
                nicknameField.setAccessibilityIdentifier("network-connection-nickname")
                nicknameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
                let name = stack([NSTextField(labelWithString: "Name"), nicknameField], orientation: .horizontal)
                nicknameRow = name
                fields.addArrangedSubview(name)
            }
            fields.addArrangedSubview(remember)
            fields.addArrangedSubview(readOnly)
            if let setup { rows.append(setup.nicknameRow()) }
        }
        if let header = BrowserProviderMark.compatibilityHeader(for: provider) {
            compatibilityHeader = header
            rows.insert(header, at: 0)
        }
        let body = stack(rows + [savedActions, feedback, buttons], orientation: .vertical, spacing: 10)
        pin(body, inside: controller.view, inset: 20)
        for element in [explanation, fields, feedback, buttons] {
            element.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        if showsAddress { address.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true }
        credentialFields.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        ToolWindowChrome.install(in: window, settings: settings)
        window.initialFirstResponder = newConnectionFirstResponder
        report(replacing == nil && !provider.usesStandardDAV ? "Use the server’s HTTPS address, including any installation path." : "",
            addressHint: true)
    }

    required init?(coder: NSCoder) { nil }

    private var signInHelp: URL? {
        let address: String? = switch provider {
        case .nextcloud: usingAppCredential
            ? "https://docs.nextcloud.com/server/stable/user_manual/en/files/access_webdav.html#third-party-webdav-clients" : nil
        case .ownCloudServer: "https://doc.owncloud.com/server/next/classic_ui/session_management.html#app-passwords"
        case .ownCloudInfiniteScale: "https://doc.owncloud.com/ocis/9.0/admin/deployment/services/s-list/auth-app.html"
        case .openCloud:
            usingAppCredential ? "https://docs.opencloud.eu/docs/next/user/admin/app-tokens/"
                : "https://docs.opencloud.eu/docs/admin/configuration/authentication-and-user-management/external-idp/"
        case .standard: nil
        case .pydioCells: "https://docs.pydio.com/latest/admin-guide/connect-your-users/additional-apis/personal-access-tokens/"
        case .koofr: "https://koofr.eu/help/koofr_with_webdav/how-do-i-connect-a-service-to-koofr-through-webdav/"
        case .hetznerStorageBox: "https://docs.hetzner.com/storage/storage-box/access/access-webdav/"
        case .pCloud: "https://help.pcloud.com/article/connect-to-pcloud-using-webdav-and-rsync"
        case .kDrive: "https://www.infomaniak.com/en/support/faq/2504/sync-kdrive-via-webdav-on-macos"
        case .fastmail: "https://www.fastmail.help/hc/en-us/articles/1500000277882-Remote-file-access-WebDAV"
        case .synology: "https://kb.synology.com/en-sg/DSM/tutorial/How_to_access_files_on_Synology_NAS_with_WebDAV"
        }
        return address.flatMap { URL(string: $0) }
    }

    @objc private func openSignInHelp() {
        guard !closed, form == .newConnection, pending == nil, window?.isKeyWindow == true, let signInHelp else { return }
        if !NSWorkspace.shared.open(signInHelp) { report("Couldn’t open the sign-in guide in your browser.") }
    }

    @objc private func advanceCredentialInput(_ field: NSTextField) {
        guard !closed, form == .newConnection, pending == nil, let window, window.isKeyWindow else { return }
        field.validateEditing()
        if field === address {
            let server = provider == .kDrive ? (try? WebDAVSession.kDriveServer(id: address.stringValue)) : (try? connectionServer())
            guard server != nil else {
                report(provider == .kDrive ? "Enter the numeric kDrive ID." : WebDAVFailure.invalidAddress.userMessage)
                return
            }
            window.makeFirstResponder(username)
        } else if field === username {
            if provider == .kDrive, (try? WebDAVSession.kDriveServer(id: address.stringValue)) == nil {
                report("Enter the numeric kDrive ID.")
                window.makeFirstResponder(address)
                return
            }
            if provider.usesNamedWebDAV, (try? namedServer()) == nil {
                report(namedUsernamePrompt)
                return
            }
            guard !username.stringValue.isEmpty else {
                report("Enter the username for this server.")
                return
            }
            window.makeFirstResponder(password)
        }
    }

    private func namedServer() throws -> WebDAVServer {
        let regions = PCloudWebDAVRegion.allCases
        let index = dataRegion.indexOfSelectedItem
        let selected = provider == .pCloud && regions.indices.contains(index) ? regions[index] : nil
        return try WebDAVSession.namedWebDAVServer(for: provider, username: username.stringValue, pCloudRegion: selected,
            kDriveID: provider == .kDrive ? address.stringValue : nil)
    }

    private func connectionServer() throws -> WebDAVServer {
        let imported: String?
        if provider == .nextcloud { imported = try WebDAVServer.nextcloudInstallationAddress(fromLink: address.stringValue) }
        else if provider.usesPersonalSpace { imported = try WebDAVServer.personalSpaceInstallationAddress(fromLink: address.stringValue) }
        else { imported = nil }
        if let imported {
            address.stringValue = imported
            return try WebDAVServer(address: imported)
        }
        let server = try WebDAVServer(address: address.stringValue)
        return try provider == .pydioCells ? server.pydioCellsCollection() : server
    }

    func bind(to browser: BrowserViewController) {
        if pending == nil { self.browser = browser }
    }

    func checkSavedConnection() {
        guard savedState == .unchecked, pending == nil, !closed else { return }
        if !provider.supportsSavedConnection || checksOnlySelectedShortcut && selectedShortcut == nil {
            savedState = .absent
            renderControls()
            return
        }
        pending = Task { [weak self, provider, vault, selectedShortcut] in
            defer { self?.pending = nil; self?.renderControls() }
            do {
                let saved: WebDAVSavedConnections.SavedShortcut? = if let selectedShortcut {
                    try await vault.matches(selectedShortcut) ? selectedShortcut : nil
                } else { try await vault.savedShortcut(for: provider) }
                try Task.checkCancellation()
                guard let self, !closed else { return }
                observedShortcut = saved
                savedState = saved == nil ? .absent : .available
                let hint = switch provider {
                case .nextcloud: "Paste your HTTPS server address or a link from the Nextcloud Files page."
                case .openCloud, .ownCloudInfiniteScale: "A Space WebDAV link can fill the server address. Sign-in opens your Personal space."
                default: "Use the server’s HTTPS address, including any installation path."
                }
                report(saved != nil || replacing != nil ? "" : hint, addressHint: true)
            } catch {
                guard let self, !closed else { return }
                savedState = .unavailable
                report(Task.isCancelled ? "Checking for a saved connection was stopped." : "Keychain is unavailable. You can connect for this session.")
            }
        }
        report("Checking for a saved connection…", working: true)
    }

    @objc private func start() { submit() }
    @objc private func testConnection() { submit(test: .access) }
    @objc private func checkInstallationStatus() { submit(test: .installation) }

    private func submit(test: ConnectionTest? = nil) {
        guard !closed, pending == nil, test != .access || offersConnectionTest, test != .installation || offersServerCheck,
              let window, window.attachedSheet == nil,
              let browser, !browser.isBrowserSuspended, window.isKeyWindow || test != nil && browser.isControlledVerification,
              let owner = browser.viewIfLoaded?.window else { return }
        guard setup?.isCurrent(in: browser) != false else { report(NetworkConnectionSetup.expiredMessage); return }
        guard replacing?.isCurrent(in: browser) != false else {
            report("Return to the original tab to reconnect.")
            return
        }
        if let ready {
            finishOpening(ready, in: browser)
            return
        }
        let openingSaved = form == .savedConnection
        let expected = replacing?.identity
        let newServer: WebDAVServer?
        if openingSaved { newServer = nil }
        else if let expected { newServer = expected.server }
        else if provider.usesNamedWebDAV {
            if provider == .kDrive {
                address.validateEditing()
                guard (try? WebDAVSession.kDriveServer(id: address.stringValue)) != nil else {
                    report("Enter the numeric kDrive ID.")
                    focusBasic(address, in: window)
                    return
                }
            }
            username.validateEditing()
            guard let checked = try? namedServer() else {
                report(namedUsernamePrompt)
                focusBasic(username, in: window)
                return
            }
            newServer = checked
        }
        else {
            address.validateEditing()
            guard let checked = try? connectionServer() else {
                report(WebDAVFailure.invalidAddress.userMessage)
                focusBasic(address, in: window)
                return
            }
            newServer = checked
        }
        let browserSignIn = usesBrowserSignIn
        if test == .installation, let newServer {
            if provider == .openCloud, browserSignIn, !newServer.isOrigin {
                report(WebDAVFailure.openCloudBrowserUnsupported.userMessage)
            } else {
                checkInstallation(at: newServer)
            }
            return
        }
        let signIn: (username: String, appCredential: String)?
        if newServer != nil, !browserSignIn {
            username.validateEditing()
            password.validateEditing()
            guard !username.stringValue.isEmpty, !password.stringValue.isEmpty else {
                let message = if provider == .pydioCells { "Enter your Pydio Cells username and personal access token." }
                    else if provider == .standard { "Enter the username and password or app token for this collection." }
                    else if provider == .koofr { "Enter a Koofr app password." }
                    else if provider == .hetznerStorageBox { "Enter the password for this Storage Box user." }
                    else if provider == .pCloud { "Enter the password for your pCloud account." }
                    else if provider == .synology { "Enter your NAS username and password." }
                    else if provider.usesPersonalSpace { "Enter your \(provider.name) username and app token." }
                    else { "Enter your \(provider.name) username and app password." }
                report(message)
                if showsExtraPage { focusBasic(username.stringValue.isEmpty ? username : password, in: window) }
                return
            }
            signIn = (username.stringValue, password.stringValue)
            if test == nil { clearPassword() }
        } else { signIn = nil }
        if test != nil {
            if test == .access, let newServer, let signIn {
                checkAccess(to: newServer, username: signIn.username, secret: signIn.appCredential)
            }
            return
        }
        let shouldRemember = !openingSaved && !remember.isHidden && remember.state == .on
        let observedShortcut = observedShortcut
        let readOnlySelection = replacing?.isReadOnly == true || (!openingSaved && offersReadOnly && readOnly.state == .on)
        let allowsRootFolder = !openingSaved && offersStandardRootFolderOption && readOnly.state == .on
        nicknameField.validateEditing()
        let nickname = openingSaved ? nil : setup?.enteredNickname ?? ConnectionNickname.normalized(nicknameField.stringValue)
        if showsExtraPage { setupPages.selectedSegment = 0 }
        let tab = browser.activeID, visit = browser.locationVisitID
        pending = Task { [weak self, weak owner, weak browser, session, provider, vault] in
            defer {
                self?.browserApproval = nil
                self?.pending = nil
                self?.renderControls()
            }
            do {
                try await session.setReadOnlyForNextConnection(readOnlySelection)
                let page: WebDAVFolderPage
                let shortcut: WebDAVSavedConnections.SavedShortcut?
                if let newServer {
                    shortcut = nil
                    if let signIn {
                        page = if provider.usesStandardDAV {
                            try await session.connectStandard(to: newServer, username: signIn.username, appCredential: signIn.appCredential,
                                observingAccount: shouldRemember, matching: expected, provider: provider,
                                allowingRootFolderCreation: allowsRootFolder, allowingRootFileCreation: allowsRootFolder)
                        } else if provider.usesPersonalSpace {
                            try await session.connectPersonalSpace(on: newServer, provider: provider,
                                username: signIn.username, appToken: signIn.appCredential, matching: expected)
                        } else if provider == .nextcloud {
                            try await session.connectNextcloud(to: newServer, username: signIn.username,
                                appPassword: signIn.appCredential, matching: expected)
                        } else {
                            try await session.connectOwnCloud(to: newServer, username: signIn.username,
                                appPassword: signIn.appCredential, matching: expected)
                        }
                    } else if provider == .openCloud {
                        page = try await session.connectOpenCloud(to: newServer, matching: expected,
                            approvalAccepted: { [weak self] in self?.browserApprovalAccepted() },
                            confirmingIdentityProvider: { [weak self] identity in
                                await self?.confirmOpenCloudIdentityProvider(identity) == true
                            }, openingApproval: { [weak self] approval in
                                self?.openBrowserApproval(approval, needsKeyWindow: true) == true
                            })
                    } else {
                        page = try await session.connect(to: newServer, matching: expected,
                            approvalAccepted: { [weak self] in self?.browserApprovalAccepted() }) { [weak self] approval in
                                self?.openBrowserApproval(approval, needsKeyWindow: false) == true
                            }
                    }
                } else {
                    guard let saved = observedShortcut else { throw WebDAVFailure.savedConnectionMissing }
                    page = try await session.connectSaved(provider, from: vault, matching: expected, shortcut: saved)
                    shortcut = saved
                }
                guard let self, !closed else { return }
                if let setup, browser.map({ setup.isCurrent(in: $0) }) != true {
                    report(NetworkConnectionSetup.expiredMessage)
                    return
                }
                browserApproval = nil
                ready = page
                readyNickname = nickname
                readyShortcut = shortcut
                renderControls()
                if shouldRemember {
                    do {
                        let remembered = try await session.rememberConnection(in: vault, nickname: nickname,
                            addingConnection: checksOnlySelectedShortcut)
                        readyShortcut = remembered
                        savedConnectionChanged?(remembered)
                    }
                    catch {
                        guard !closed else { return }
                        let reason = Task.isCancelled ? "Saving the connection stopped." : (error as? WebDAVFailure ?? .savedConnectionUnavailable).userMessage
                        report(reason + " You can open \(provider.name) for this session.")
                        return
                    }
                }
                guard !closed else { return }
                if Task.isCancelled {
                    report("\(provider.name) is connected. You can open it when you’re ready.")
                    return
                }
                if let browser, let owner, browser.viewIfLoaded?.window === owner, browser.activeID == tab,
                   browser.locationVisitID == visit, browser.isActiveCommandPane, !browser.isBrowserSuspended {
                    finishOpening(page, in: browser)
                } else {
                    report("\(provider.name) is connected. Open it from the current pane.")
                }
            } catch {
                guard let self, !closed else { return }
                let failure = error as? WebDAVFailure ?? .unavailable
                if openingSaved, failure == .savedConnectionMissing { self.observedShortcut = nil; savedState = .absent }
                if openingSaved, failure == .savedAccountChanged || failure == .reconnectAccountChanged { connectingAnotherAccount = true }
                if Task.isCancelled || error is CancellationError { report("Connection cancelled.") }
                else if provider == .pCloud, failure == .signInRequired || failure == .accessDenied {
                    report("Check your data region and sign-in. If pCloud sent a verification email, approve it and try again.")
                } else { report(failure.userMessage) }
            }
        }
        report(openingSaved ? "Opening the saved connection…"
            : (browserSignIn ? "Preparing browser sign-in…" : "Checking access to \(provider.name)…"), working: true)
    }

    private var setupIsCurrent: Bool {
        guard let setup else { return true }
        return browser.map { setup.isCurrent(in: $0) } == true
    }

    private func checkInstallation(at server: WebDAVServer) {
        pending = Task { [weak self, session, provider] in
            defer { self?.pending = nil; self?.renderControls() }
            do {
                let status = try await session.checkInstallation(at: server, provider: provider)
                guard let self, !closed else { return }
                guard setupIsCurrent else { report(NetworkConnectionSetup.expiredMessage); return }
                try Task.checkCancellation()
                let message = switch status.state {
                case .ready:
                    status.version.map { "Server reports version \($0). Sign in to check account access." }
                        ?? "The server replied without publishing a version. Sign in to check account access."
                case .notInstalled: "This server reports that setup is incomplete."
                case .maintenance: "This server is in maintenance mode."
                case .requiresUpgrade: "This server reports that its database needs an upgrade."
                }
                report(message, testResult: true)
            } catch {
                guard let self, !closed else { return }
                guard setupIsCurrent else { report(NetworkConnectionSetup.expiredMessage); return }
                let cancelled = Task.isCancelled || error is CancellationError
                let message = cancelled ? "Server check stopped." : (error as? WebDAVFailure ?? .unavailable).userMessage
                report(message, testResult: !cancelled)
            }
        }
        report("Checking \(provider.name)…", working: true)
    }

    private func checkAccess(to server: WebDAVServer, username: String, secret: String) {
        pending = Task { [weak self, session, provider] in
            defer { self?.pending = nil; self?.renderControls() }
            do {
                try await session.testConnection(to: server, provider: provider, username: username, secret: secret)
                guard let self, !closed else { return }
                guard setupIsCurrent else { report(NetworkConnectionSetup.expiredMessage); return }
                if Task.isCancelled { report("Connection test stopped.") }
                else { report("Connection verified. Choose Connect to open the folder.", testResult: true) }
            } catch {
                guard let self, !closed else { return }
                guard setupIsCurrent else { report(NetworkConnectionSetup.expiredMessage); return }
                let cancelled = Task.isCancelled || error is CancellationError
                let message = cancelled ? "Connection test stopped." : (error as? WebDAVFailure ?? .unavailable).userMessage
                report(message, testResult: !cancelled)
            }
        }
        report("Testing the \(provider.name) connection…", working: true)
    }

    func controlTextDidChange(_ notification: Notification) { clearTestFeedback() }

    @objc private func clearTestFeedback() {
        if showsTestFeedback { report("") }
    }

    private func openBrowserApproval(_ address: URL, needsKeyWindow: Bool) -> Bool {
        guard !closed, !Task.isCancelled, let window, window.isVisible, window.attachedSheet == nil,
              !needsKeyWindow || window.isKeyWindow,
              setupIsCurrent,
              replacing.map({ visit in browser.map { visit.isCurrent(in: $0) } == true }) != false else { return false }
        guard NSWorkspace.shared.open(address) else { return false }
        browserApproval = address
        report("Finish signing in to \(provider.name) in your browser.", working: true)
        return true
    }

    @objc private func reopenBrowserApproval() {
        guard canReopenBrowserApproval, let browserApproval, let window, window.isVisible, window.isKeyWindow,
              window.attachedSheet == nil, setupIsCurrent,
              replacing.map({ visit in browser.map { visit.isCurrent(in: $0) } == true }) != false else { return }
        if NSWorkspace.shared.open(browserApproval) {
            report("Finish signing in to \(provider.name) in your browser.", working: true)
        } else { report("The browser couldn’t be opened. Try again or stop this connection.", working: true) }
    }

    private func browserApprovalAccepted() {
        browserApproval = nil
        guard !closed, pending?.isCancelled == false else { return }
        report("Checking your \(provider.name) connection…", working: true)
    }

    private func confirmOpenCloudIdentityProvider(_ identity: String) async -> Bool {
        guard provider == .openCloud, !closed, !Task.isCancelled,
              let window, window.isKeyWindow, window.attachedSheet == nil, setupIsCurrent,
              replacing.map({ visit in browser.map { visit.isCurrent(in: $0) } == true }) != false else { return false }
        let alert = NSAlert()
        alert.messageText = "Continue to the sign-in provider?"
        alert.informativeText = "This OpenCloud server uses \(identity) for sign-in. Continue in your browser to approve access for this session."
        alert.addButton(withTitle: "Continue in Browser")
        alert.addButton(withTitle: "Cancel")
        let sheet = alert.window
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === sheet { window.endSheet(sheet, returnCode: .cancel) }
            }
        }
        return !closed && !Task.isCancelled && setupIsCurrent && response == .alertFirstButtonReturn
    }

    @objc private func changeIdentityMethod() {
        guard offersBrowserSignIn, form == .newConnection, !closed, pending == nil else { return }
        usingAppCredential.toggle()
        clearPassword()
        remember.state = .off
        report(replacing == nil ? "Use your \(provider.name) server’s HTTPS address." : "", addressHint: true)
        window?.initialFirstResponder = newConnectionFirstResponder
        if window?.isVisible == true { window?.makeFirstResponder(newConnectionFirstResponder) }
    }

    private func finishOpening(_ page: WebDAVFolderPage, in browser: BrowserViewController) {
        guard adopt?(session, page, browser, readyShortcut) == true else {
            report(replacing == nil ? "\(provider.name) is connected. Open it when the browser is ready."
                : "Return to the original tab to reopen this connection.")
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
            browserApproval = nil
            pending.cancel()
            report("Stopping…", working: true)
        } else { window?.close() }
    }

    @objc private func showAlternateSignIn() {
        guard pending == nil, !closed, ready == nil, savedState == .available else { return }
        connectingAnotherAccount.toggle()
        clearPassword()
        report("")
    }

    @objc private func forgetSavedConnection() {
        guard pending == nil, !closed, replacing == nil, savedState == .available,
              window?.isKeyWindow == true, let observedShortcut else { return }
        pending = Task { [weak self, provider, vault] in
            defer { self?.pending = nil; self?.renderControls() }
            do {
                try await vault.forget(provider, matching: observedShortcut)
                guard let self else { return }
                savedConnectionChanged?(nil)
                guard !closed else { return }
                self.observedShortcut = nil
                savedState = .absent
                connectingAnotherAccount = false
                report("The saved connection was removed from this Mac.")
            } catch {
                guard let self, !closed else { return }
                report(Task.isCancelled ? "Forgetting the saved connection was stopped."
                    : (error as? WebDAVFailure ?? .savedConnectionUnavailable).userMessage)
            }
        }
        report("Removing the saved connection…", working: true)
    }

    private func report(_ text: String, working: Bool = false, addressHint: Bool = false, testResult: Bool = false) {
        feedbackText = text
        showsAddressHint = addressHint
        showsTestFeedback = testResult
        indicator.show(working)
        renderControls()
    }

    private var form: Form {
        if ready != nil { return .ready }
        return savedState == .available && !connectingAnotherAccount ? .savedConnection : .newConnection
    }

    @objc private func selectSetupPage() {
        guard extraFields != nil, form == .newConnection, !closed, pending == nil else { return }
        if showsExtraPage {
            address.validateEditing()
            username.validateEditing()
            password.validateEditing()
        } else { _ = setup?.enteredNickname }
        renderControls()
    }

    private func focusBasic(_ field: NSTextField, in window: NSWindow) {
        if showsExtraPage {
            setupPages.selectedSegment = 0
            renderControls()
        }
        window.makeFirstResponder(field)
    }

    private func renderControls() {
        let form = form
        if form != .newConnection { setupPages.selectedSegment = 0 }
        let extra = showsExtraPage
        status.stringValue = extra && showsAddressHint ? "" : feedbackText
        fields.isHidden = form != .newConnection || extra
        compatibilityHeader?.isHidden = form != .newConnection || extra
        setupPages.isHidden = extraFields == nil || form != .newConnection
        extraFields?.isHidden = !extra
        savedActions?.isHidden = ready != nil || savedState != .available
        forget.isHidden = replacing != nil
        help.isHidden = form != .newConnection || signInHelp == nil
        alternate.title = if connectingAnotherAccount { "Use Saved Connection" }
            else if replacing != nil { "Sign In Again…" }
            else { "Use Another Account…" }
        let browserSignIn = usesBrowserSignIn
        remember.isHidden = !provider.supportsSavedConnection || savedState == .unavailable
            || savedState == .available && !(checksOnlySelectedShortcut && replacing == nil && connectingAnotherAccount)
            || provider == .openCloud && browserSignIn
        credentialFields.isHidden = browserSignIn
        identityMethod.title = if !browserSignIn { "Use Browser Sign-In" }
            else { provider == .nextcloud ? "Use App Password…" : "Use App Token…" }
        address.action = browserSignIn ? #selector(start) : #selector(advanceCredentialInput(_:))
        explanation.stringValue = switch form {
        case .ready:
            if provider == .standard && ready?.canCreateFolder == true { "New Folder is available at the connected root." }
            else if ready?.serverChanges == .readOnly { "\(provider.name) is ready to browse with read-only access." }
            else { "\(provider.name) is ready to open in a Traverse tab." }
        case .savedConnection:
            if let replacing { "Reopen \(replacing.identity.address) with the matching connection saved in Keychain." }
            else { "Open your \(provider.name) files with the connection saved in Keychain." }
        case .newConnection:
            if extra {
                remember.isHidden ? "Choose a name for this connection in Traverse."
                    : "Choose a name for this connection and whether to save its sign-in in Keychain."
            } else if replacing != nil { "Sign in to this server again to reopen your account in the same tab." }
            else {
                switch provider {
                case .nextcloud:
                    browserSignIn ? "Sign in to your Nextcloud server in your browser and approve Traverse."
                        : "Create an app password under Personal Settings → Security on your Nextcloud server."
                case .ownCloudServer: "Use an app password from ownCloud Server’s Personal → Security settings."
                case .ownCloudInfiniteScale: "Use an app token issued by your ownCloud Infinite Scale server."
                case .openCloud:
                    browserSignIn ? "Sign in with your browser for read-only access to your Personal space."
                        : "Use an app token from your OpenCloud account settings to create folders at the top of your Personal space."
                case .standard: "Browse an HTTPS WebDAV collection. If the server identifies your account, you can keep the connection on this Mac."
                case .pydioCells: "Enter the Cells server address or paste a workspace link such as /dav/personal-files/. Use a personal access token for this session."
                case .koofr: "Open your Koofr files with an app password from your Koofr account settings."
                case .hetznerStorageBox: "Open your Storage Box files. WebDAV must be enabled for this user."
                case .pCloud: "Choose your pCloud data region. This connection opens read-only for this session."
                case .kDrive: "Browse a kDrive that supports WebDAV. Enter its ID, your Infomaniak email and an app password. This session is read-only."
                case .fastmail: "Enter your full Fastmail sign-in address and an app password with Files access. This session is read-only."
                case .synology: "Enable HTTPS in Synology’s WebDAV Server package, then enter its address, HTTPS port and your NAS account. This connection is read-only."
                }
            }
        }
        let idle = !closed && pending == nil
        let offerReopen = canReopenBrowserApproval
        if offerReopen { primary.title = "Open Browser Again" }
        else {
            primary.title = switch form {
            case .ready: "Open \(provider.name)"
            case .savedConnection: "Open Saved Connection"
            case .newConnection: browserSignIn ? "Continue in Browser" : "Connect"
            }
        }
        primary.action = offerReopen ? #selector(reopenBrowserApproval) : #selector(start)
        primary.keyEquivalent = offerReopen ? "" : "\r"
        cancel.title = pending == nil ? "Cancel" : "Stop"
        primary.isEnabled = idle || offerReopen
        testAccess.isHidden = !offersConnectionTest
        testAccess.isEnabled = idle && offersConnectionTest
        testAccess.toolTip = "Check access to the selected folder without opening a tab or saving the sign-in."
        checkServer.isHidden = !offersServerCheck
        checkServer.isEnabled = idle && offersServerCheck
        let newConnectionEnabled = idle && form == .newConnection
        setup?.showNickname(form == .newConnection, editable: newConnectionEnabled)
        setupPages.isEnabled = newConnectionEnabled
        address.isEnabled = newConnectionEnabled
        dataRegion.isEnabled = newConnectionEnabled && provider == .pCloud
        identityMethod.isEnabled = newConnectionEnabled
        username.isEnabled = newConnectionEnabled && !browserSignIn
        password.isEnabled = username.isEnabled
        alternate.isEnabled = idle
        forget.isEnabled = idle
        help.isEnabled = idle && !help.isHidden
        remember.isEnabled = newConnectionEnabled && !remember.isHidden
        nicknameField.isEnabled = newConnectionEnabled
        readOnly.isHidden = form != .newConnection || !(offersReadOnly || offersStandardRootFolderOption)
        readOnly.isEnabled = newConnectionEnabled && !readOnly.isHidden && replacing?.isReadOnly != true
        let pageHeight: CGFloat = switch form {
        case .newConnection: Self.newConnectionHeight(for: provider, usesAppCredential: usingAppCredential)
        case .savedConnection: 195
        case .ready: 175
        }
        let height: CGFloat
        if extra { height = readOnly.isHidden ? 251 : 278 }
        else {
            let options: CGFloat = if form != .newConnection { 0 }
                else if setup != nil { 34 }
                else { (readOnly.isHidden ? 0 : 27) + (nicknameRow == nil ? 0 : 31) }
            let brandHeight = compatibilityHeader.flatMap { $0.isHidden ? nil : $0.fittingSize.height + 10 } ?? 0
            height = pageHeight + options + brandHeight
        }
        if form != lastForm || height != lastHeight {
            lastForm = form
            lastHeight = height
            if let window {
                window.minSize = .init(width: 460, height: height - 21)
                let target = window.frameRect(forContentRect: .init(origin: .zero,
                    size: .init(width: window.contentLayoutRect.width, height: height))).size
                window.setFrame(.init(x: window.frame.minX, y: window.frame.maxY - target.height,
                    width: window.frame.width, height: target.height), display: window.isVisible)
                window.initialFirstResponder = if extra { setupPages }
                    else if form == .newConnection && replacing == nil { newConnectionFirstResponder }
                    else { username.isEnabled ? username : primary }
                if window.isKeyWindow { window.makeFirstResponder(window.initialFirstResponder) }
            }
        }
    }

    private func clearPassword() {
        password.abortEditing()
        password.stringValue = ""
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        browserApproval = nil
        indicator.show(false)
        clearPassword()
        if transferred {
            didClose?(nil)
        } else {
            let pending = pending
            pending?.cancel()
            let drain = Task { [session] in
                await session.disconnect()
                await pending?.value
            }
            didClose?(drain)
        }
    }

    #if DEBUG
    func verifyConnectionTest(address fixtureAddress: String, capture: URL) async throws {
        guard let window, let browser, let origin = browser.viewIfLoaded?.window, let setup else {
            throw UIVerification.Failure(message: "Missing generated WebDAV setup")
        }
        if !origin.isVisible { origin.orderBack(nil) }
        try UIVerification.require(setup.isCurrent(in: browser), "The generated setup has no current origin")
        let visit = browser.activeID, tabs = browser.tabs.count
        savedState = .absent
        let initialAddress = provider == .synology ? "" : fixtureAddress
        try UIVerification.require(address.stringValue == initialAddress && ready == nil && pending == nil
            && username.stringValue.isEmpty && password.stringValue.isEmpty && remember.state == .off,
            "Pasting a WebDAV collection did not prefill only the address")
        address.stringValue = fixtureAddress
        username.stringValue = "generated"
        password.stringValue = "disposable-key"
        remember.state = .on
        renderControls()
        try UIVerification.require(!testAccess.isHidden && testAccess.isEnabled && primary.title == "Connect", "Test Connection did not appear on Basic")
        guard let action = testAccess.action, NSApp.sendAction(action, to: testAccess.target, from: testAccess) else {
            throw UIVerification.Failure(message: "Test Connection did not dispatch")
        }
        await pending?.value
        try UIVerification.require(ready == nil && status.stringValue == "Connection verified. Choose Connect to open the folder."
            && primary.title == "Connect" && remember.state == .on && !password.stringValue.isEmpty
            && browser.activeID == visit && browser.tabs.count == tabs,
            "Testing did not leave the form ready for a separate Connect")
        try await UIVerification.snapshot(window, to: capture)
        address.stringValue = "https://other.example.test/"
        controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: address))
        try UIVerification.require(status.stringValue.isEmpty, "Editing the endpoint retained the earlier test result")
    }

    func verifyInstallationCheck(capture: URL) async throws {
        guard let window, let browser, let origin = browser.viewIfLoaded?.window, let setup else {
            throw UIVerification.Failure(message: "Missing generated WebDAV setup")
        }
        if !origin.isVisible { origin.orderBack(nil) }
        try UIVerification.require(setup.isCurrent(in: browser), "The server setup has no current origin")
        let visit = browser.activeID, tabs = browser.tabs.count
        savedState = .absent
        let checkedAddress = provider == .openCloud ? "https://files.example.test/" : "https://files.example.test/installation"
        let needsCredential = !usesBrowserSignIn
        address.stringValue = switch provider {
        case .nextcloud: checkedAddress + "/apps/files?dir=/Generated"
        case .openCloud: checkedAddress + "remote.php/dav/spaces/1584716d-8409-4dd8-9abf-d9b27e73f546/Generated"
        case .ownCloudInfiniteScale: checkedAddress + "/dav/spaces/1584716d-8409-4dd8-9abf-d9b27e73f546/Generated"
        default: checkedAddress
        }
        if needsCredential {
            username.stringValue = "generated"
            password.stringValue = "checked-only-by-authenticated-test"
        }
        renderControls()
        try UIVerification.require(checkServer.title == "Check Server" && checkServer.isEnabled && !checkServer.isHidden
            && primary.title == (needsCredential ? "Connect" : "Continue in Browser") && credentialFields.isHidden != needsCredential
            && testAccess.isHidden != needsCredential && (!needsCredential || testAccess.title == "Test Connection" && testAccess.isEnabled),
            "Basic did not offer the public server check separately from sign-in")
        guard let action = checkServer.action, NSApp.sendAction(action, to: checkServer.target, from: checkServer) else {
            throw UIVerification.Failure(message: "Check Server did not dispatch")
        }
        await pending?.value
        let expectedStatus = switch provider {
        case .ownCloudServer: "The server replied without publishing a version. Sign in to check account access."
        case .openCloud: "Server reports version 9.2.0. Sign in to check account access."
        case .ownCloudInfiniteScale: "Server reports version 8.2.2. Sign in to check account access."
        default: "Server reports version 35.0.2. Sign in to check account access."
        }
        try UIVerification.require(ready == nil && browserApproval == nil && address.stringValue == checkedAddress
            && status.stringValue == expectedStatus && password.stringValue.isEmpty != needsCredential
            && browser.activeID == visit && browser.tabs.count == tabs,
            "The public status check opened sign-in or installed an account")
        try await UIVerification.snapshot(window, to: capture)
        address.stringValue = "https://other.example.test/"
        controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: address))
        try UIVerification.require(status.stringValue.isEmpty, "Editing the server retained the earlier result")
    }

    func verifySetupPages(capture: URL) async throws {
        guard let window, let extraFields, let setup else { throw UIVerification.Failure(message: "Missing WebDAV setup pages") }
        savedState = .absent
        renderControls()
        let nickname = UIVerification.viewTree(from: extraFields).compactMap { $0 as? NSTextField }
            .first { $0.accessibilityIdentifier() == "network-connection-nickname" }
        try UIVerification.require(setupPages.selectedSegment == 0 && !fields.isHidden && extraFields.isHidden
            && remember.state == .off && primary.title == "Continue in Browser", "Basic did not start on connection details")
        address.stringValue = "https://files.example.test"
        setupPages.selectedSegment = 1
        selectSetupPage()
        window.contentView?.layoutSubtreeIfNeeded()
        try UIVerification.require(fields.isHidden && !extraFields.isHidden && remember.isEnabled && nickname?.isEnabled == true
            && readOnly.isEnabled && !readOnly.isHidden && readOnly.state == .off
            && status.stringValue.isEmpty && window.contentLayoutRect.width >= 460 && window.contentLayoutRect.height <= 300,
            "Extra did not expose the name and saved sign-in choice")
        nickname?.stringValue = "Generated Files"
        remember.state = .on
        readOnly.state = .on
        try await UIVerification.snapshot(window, to: capture)
        setupPages.selectedSegment = 0
        selectSetupPage()
        try UIVerification.require(!fields.isHidden && extraFields.isHidden && address.stringValue == "https://files.example.test"
            && setup.enteredNickname == "Generated Files" && remember.state == .on && readOnly.state == .on,
            "Switching pages discarded entered settings")
        savedState = .available
        renderControls()
        try UIVerification.require(setupPages.isHidden && fields.isHidden && extraFields.isHidden
            && primary.title == "Open Saved Connection", "Saved sign-in incorrectly kept the new connection pages")
    }

    func verifyWaitingForApproval(captureTo url: URL) async throws -> Bool {
        guard usesBrowserSignIn, pending == nil, let window else { return false }
        let generated = Task<Void, Never> {}
        let approvalAddress = URL(string: "https://cloud.example.test/approve/generated")
        pending = generated
        browserApproval = approvalAddress
        report("Finish signing in to \(provider.name) in your browser.", working: true)
        defer { browserApproval = nil; pending = nil; generated.cancel(); report("") }
        guard primary.isEnabled && primary.title == "Open Browser Again" && primary.keyEquivalent.isEmpty,
              primary.action == #selector(reopenBrowserApproval), !address.isEnabled, !remember.isEnabled,
              cancel.title == "Stop" else { return false }
        try await UIVerification.snapshot(window, to: url)
        browserApprovalAccepted()
        guard browserApproval == nil && !primary.isEnabled && primary.action == #selector(start) && cancel.title == "Stop" else {
            return false
        }
        browserApproval = approvalAddress
        renderControls()
        stopOrClose()
        return generated.isCancelled && browserApproval == nil && !primary.isEnabled && primary.action == #selector(start)
    }

    func verifyReconnectControls() -> Bool {
        guard let replacing, window?.title == "Reconnect to \(provider.name)" else { return false }
        savedState = .absent
        renderControls()
        return !fields.isHidden && address.isEnabled && !address.isEditable && address.stringValue == replacing.identity.address && forget.isHidden
            && primary.title == (usesBrowserSignIn ? "Continue in Browser" : "Connect")
            && credentialFields.isHidden == usesBrowserSignIn
    }

    func verifyControls() -> Bool {
        guard let window, let view = window.contentView else { return false }
        if provider.usesNamedWebDAV {
            checkSavedConnection()
            view.layoutSubtreeIfNeeded()
            let regionAvailable = dataRegion.isDescendant(of: view) && dataRegion.isEnabled
                && dataRegion.itemTitles == ["United States", "Europe"]
            let showsDriveID = provider == .kDrive
            return savedState == .absent && pending == nil && window.initialFirstResponder === (showsDriveID ? address : username)
                && address.isDescendant(of: view) == showsDriveID && username.isDescendant(of: view) && password.isDescendant(of: view)
                && (!showsDriveID || address.accessibilityLabel() == "kDrive ID" && address.isEnabled && address.frame.width >= 200)
                && username.isEnabled && password.isEnabled && !credentialFields.isHidden && username.frame.width >= 200
                && password.cell is NSSecureTextFieldCell && password.stringValue.isEmpty && remember.isHidden && savedActions?.isHidden == true
                && primary.title == "Connect" && primary.keyEquivalent == "\r" && cancel.keyEquivalent == "\u{1b}"
                && help.isEnabled && !help.isHidden && regionAvailable == (provider == .pCloud)
        }
        savedState = .absent
        renderControls()
        view.layoutSubtreeIfNeeded()
        let approval = usesBrowserSignIn
        let helpVisible = provider != .nextcloud && provider != .standard
        let canRemember = provider.supportsSavedConnection && provider != .openCloud
        guard window.initialFirstResponder === address, pending == nil, !window.isVisible,
              primary.keyEquivalent == "\r", cancel.keyEquivalent == "\u{1b}",
              primary.title == (approval ? "Continue in Browser" : "Connect"),
              credentialFields.isHidden == approval, help.isHidden != helpVisible, help.isEnabled == helpVisible,
              approval || address.action == #selector(advanceCredentialInput(_:)) && username.action == address.action,
              address.frame.width >= 200, password.stringValue.isEmpty, remember.state == .off,
              remember.isEnabled == canRemember else { return false }
        if provider.usesPersonalSpace {
            let base = provider == .openCloud ? "https://cloud.example.com" : "https://cloud.example.com:8443/office"
            let server = provider == .openCloud ? base + "/" : base
            let route = provider == .openCloud ? "/remote.php/dav/spaces/" : "/dav/spaces/"
            address.stringValue = base + route + "storage-users-1%241584716d-8409-4dd8-9abf-d9b27e73f546/Checked.txt"
            guard let parsed = try? connectionServer(), parsed.displayName == "cloud.example.com", address.stringValue == server else { return false }
            address.stringValue = ""
        }
        guard offersBrowserSignIn else { return true }
        let manualTitle = provider == .nextcloud ? "Use App Password…" : "Use App Token…"
        guard identityMethod.isDescendant(of: view), identityMethod.title == manualTitle else { return false }
        if provider == .nextcloud {
            address.stringValue = "https://cloud.example.com/installation/index.php/apps/files/?dir=%2Fgenerated"
            let parsed = try? connectionServer()
            guard parsed?.displayName == "cloud.example.com",
                  address.stringValue == "https://cloud.example.com/installation" else { return false }
        }
        address.stringValue = "https://cloud.example.com"
        changeIdentityMethod()
        let token = primary.title == "Connect" && !credentialFields.isHidden && remember.isEnabled
            && address.stringValue == "https://cloud.example.com" && password.stringValue.isEmpty
            && help.isEnabled && password.cell is NSSecureTextFieldCell
        password.stringValue = "generated-credential"
        remember.state = .on
        changeIdentityMethod()
        address.stringValue = ""
        return token && primary.title == "Continue in Browser" && credentialFields.isHidden
            && remember.isEnabled == canRemember && remember.state == .off && password.stringValue.isEmpty
    }

    func verifySavedControls() -> Bool {
        savedState = .available
        report("")
        guard primary.title == "Open Saved Connection", fields.isHidden,
              help.isHidden, savedActions?.isHidden == false, window?.initialFirstResponder === primary,
              forget.isEnabled, pending == nil else { return false }
        showAlternateSignIn()
        guard form == .newConnection, !fields.isHidden, remember.isHidden,
              alternate.title == "Use Saved Connection" else { return false }
        showAlternateSignIn()
        return form == .savedConnection && fields.isHidden
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canConnectWebDAV: Bool { ApplicationWebDAV.available && canOpenCloudFolder }

    @objc func connectNextcloud(_ sender: Any?) { connectWebDAV(.nextcloud) }
    @objc func connectOwnCloudServer(_ sender: Any?) { connectWebDAV(.ownCloudServer) }
    @objc func connectOwnCloudInfiniteScale(_ sender: Any?) { connectWebDAV(.ownCloudInfiniteScale) }
    @objc func connectOpenCloud(_ sender: Any?) { connectWebDAV(.openCloud) }
    @objc func connectPydioCells(_ sender: Any?) { connectWebDAV(.pydioCells) }
    @objc func connectKoofr(_ sender: Any?) { connectWebDAV(.koofr) }
    @objc func connectHetznerStorageBox(_ sender: Any?) { connectWebDAV(.hetznerStorageBox) }
    @objc func connectPCloud(_ sender: Any?) { connectWebDAV(.pCloud) }
    @objc func connectKDrive(_ sender: Any?) { connectWebDAV(.kDrive) }
    @objc func connectFastmailFiles(_ sender: Any?) { connectWebDAV(.fastmail) }
    @objc func connectStandardWebDAV(_ sender: Any?) { connectWebDAV(.standard) }

    func connectWebDAV(_ provider: WebDAVProvider) {
        guard canConnectWebDAV else { return }
        ApplicationWebDAV.shared.show(provider, from: self)
    }
}
