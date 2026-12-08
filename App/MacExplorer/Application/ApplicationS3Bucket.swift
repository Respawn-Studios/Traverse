import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor final class ApplicationS3Bucket {
    static let shared = ApplicationS3Bucket()
    static var available: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }
    static var allowsScalewayProjects: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }

    static var allowsAWSVersionPromotion: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }

    static var allowsAWSOriginalTextSave: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }

    private static var allowsServerChanges: Bool {
        supportsNewObjects(in: AppFeatureAvailability.policy.edition, localPreview: PreviewCloudConnections.available)
    }

    static func supportsNewObjects(in edition: ProductCapabilities.Edition, localPreview: Bool) -> Bool {
        edition == .development || edition == .directPublic || (edition == .preview && localPreview)
    }

    private enum ConnectionKey: Hashable { case new, reconnect(UUID) }
    private let vaults: [S3SavedConnection.Provider: S3SavedConnection] = {
        let providers = S3SavedConnection.Provider.allCases
        if AppFeatureAvailability.policy.edition == .development {
            return Dictionary(uniqueKeysWithValues: providers.map { ($0, .developmentLoginKeychain(for: $0)) })
        }
        if DirectCloudConnections.available {
            return Dictionary(uniqueKeysWithValues: providers.map { ($0, .directLoginKeychain(for: $0)) })
        }
        guard let profile = PreviewCloudConnections.profile else { return [:] }
        return Dictionary(uniqueKeysWithValues: providers.map {
            ($0, .previewLoginKeychain(profile: profile.id, storage: profile.storage, for: $0))
        })
    }()
    private var connections: [ConnectionKey: S3BucketConnectionWindow] = [:]
    private var tabs: [UUID: S3BucketTabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var shortcutRead: Task<Void, Never>?
    private var openingSaved: Task<Void, Never>?
    private var checkedShortcuts = false
    private var isClosing: Bool { drains.isClosing }
    private var shortcuts: [S3SavedConnection.Provider: [S3SavedConnection.SavedShortcut]] = [:]
    var savedShortcuts: [S3SavedConnection.SavedShortcut] {
        S3SavedConnection.Provider.allCases.flatMap { shortcuts[$0] ?? [] }
    }
    var hasManagedSession: Bool { !connections.isEmpty || !tabs.isEmpty || drains.hasPendingDrains || shortcutRead != nil || openingSaved != nil }

    func loadSavedShortcutsIfNeeded() {
        if !checkedShortcuts { refreshSavedShortcuts() }
    }

    private func refreshSavedShortcuts() {
        guard Self.available, !isClosing, !vaults.isEmpty else { return }
        checkedShortcuts = true
        shortcutRead?.cancel()
        shortcutRead = Task { [weak self, vaults] in
            for (provider, vault) in vaults {
                guard !Task.isCancelled else { return }
                do {
                    let saved = try await vault.savedShortcuts()
                    if !Task.isCancelled, self?.isClosing == false { self?.presentShortcuts(saved, for: provider) }
                } catch {
                    // An unavailable store leaves the last checked shortcut visible.
                }
            }
            if !Task.isCancelled { self?.shortcutRead = nil }
        }
    }

    private func presentShortcuts(_ saved: [S3SavedConnection.SavedShortcut], for provider: S3SavedConnection.Provider) {
        guard saved.allSatisfy({ $0.provider == provider }), shortcuts[provider, default: []] != saved else { return }
        shortcuts[provider] = saved
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    func manage(_ shortcut: S3SavedConnection.SavedShortcut, from browser: BrowserViewController) {
        let provider = shortcut.provider
        guard let vault = vaults[provider] else { return }
        browser.manageSavedCloudConnection(named: shortcut.nickname ?? provider.service.name, mark: .objectStorage(provider.service),
            checking: { [weak self] in self?.isClosing == false && self?.savedShortcuts.contains(shortcut) == true },
            adding: { [weak self, weak browser] in
                if let browser { self?.show(from: browser, initialService: provider.service) }
            }, renaming: { [weak self] name in
                guard let self else { return }
                let updated = try await vault.rename(shortcut, to: name)
                let saved = (shortcuts[provider] ?? []).map { $0 == shortcut ? updated : $0 }
                presentShortcuts(saved, for: provider)
                for pane in ApplicationOperationCoordinator.shared.liveBrowsers where pane.isViewLoaded {
                    pane.updateSavedS3Shortcut(updated, replacing: shortcut)
                }
                refreshSavedShortcuts()
            }, forgetting: { [weak self] in
                guard let self else { return }
                try await vault.forget(matching: shortcut)
                presentShortcuts((shortcuts[provider] ?? []).filter { $0.id != shortcut.id }, for: provider)
                for owner in Array(tabs.values) where owner.savedShortcut?.id == shortcut.id { disconnect(owner) }
                refreshSavedShortcuts()
            })
    }

    @discardableResult func openSaved(_ shortcut: S3SavedConnection.SavedShortcut, from browser: BrowserViewController) -> Bool {
        let provider = shortcut.provider
        guard savedShortcuts.contains(shortcut), !browser.isVerificationSession, Self.available, !isClosing,
              openingSaved == nil, connections.isEmpty, let vault = vaults[provider], browser.canConnectS3Bucket, browser.isActiveCommandPane,
              browser.canOpenBrowserTab || browser.savedS3Tab(for: shortcut) != nil,
              let window = browser.viewIfLoaded?.window, window.isKeyWindow, window.attachedSheet == nil else { return false }
        let tab = browser.activeID, visit = browser.locationVisitID
        let service = provider.service
        let stop = browser.currentStatusAction(title: "Stop", description: "Stop opening \(service.name)") { [weak self] _ in
            self?.openingSaved?.cancel()
        }
        browser.showStatusContext("\(service.name) · Connecting…", action: stop)
        openingSaved = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { openingSaved = nil }
            guard let browser, let window else { return }
            @MainActor func sameVisit() -> Bool {
                browser.activeID == tab && browser.locationVisitID == visit && browser.viewIfLoaded?.window === window
                    && window.isVisible && !browser.isBrowserSuspended && browser.isActiveCommandPane
            }
            @MainActor func canOpen() -> Bool {
                !Task.isCancelled && !isClosing && sameVisit() && window.isKeyWindow
                    && window.attachedSheet == nil && savedShortcuts.contains(shortcut)
            }
            var opened = false
            defer {
                if !opened, sameVisit() {
                    if canOpen() {
                        let connect = browser.currentStatusAction(title: "Connect…", description: "Open \(service.name) connection setup") {
                            ApplicationS3Bucket.shared.show(from: $0, initialService: service)
                        }
                        browser.showStatusContext("\(service.name) · Saved connection unavailable", action: connect)
                    } else {
                        browser.refreshStatus()
                        browser.updateLocalStatusContext()
                    }
                }
            }
            do {
                await shortcutRead?.value
                guard canOpen() else { return }
                if let existing = browser.savedS3Tab(for: shortcut) {
                    guard try await vault.matches(shortcut) else { throw S3Failure.savedConnectionMissing }
                    guard canOpen() else { return }
                    if browser.focusCloudStorageLocation(.s3Bucket(existing.root)) { opened = true; return }
                }
                let session = S3BucketSession(allowingServerChanges: Self.allowsServerChanges,
                    allowingCloudflareNewFiles: Self.allowsServerChanges,
                    allowingArchiveRestores: Self.allowsServerChanges,
                    allowingR2OriginalTextSave: Self.allowsServerChanges,
                    allowingScalewaySingleFileCreation: Self.allowsScalewayProjects)
                do {
                    let page = try await session.connectSaved(shortcut, from: vault, allowingScalewayProject: Self.allowsScalewayProjects)
                    if canOpen(), install(session, page: page, in: browser, shortcut: shortcut) {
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

    func show(from browser: BrowserViewController, setup: NetworkConnectionSetup? = nil,
              initialService: S3ObjectStorageService? = nil) {
        show(from: browser, replacing: nil, setup: setup, initialService: initialService)
    }

    func reconnect(from browser: BrowserViewController) {
        guard let visit = S3ReconnectVisit(from: browser), visit.isCurrent(in: browser) else { return }
        show(from: browser, replacing: visit)
    }

    private func show(from browser: BrowserViewController, replacing visit: S3ReconnectVisit?, setup: NetworkConnectionSetup? = nil,
                      initialService: S3ObjectStorageService? = nil) {
        guard Self.available, !isClosing, openingSaved == nil,
              !browser.isBrowserSuspended, setup?.isCurrent(in: browser) != false else { return }
        let key = visit.map { ConnectionKey.reconnect($0.visit) } ?? .new
        let controller: S3BucketConnectionWindow
        if let current = connections[key] {
            controller = current
            if setup != nil || controller.setup != nil {
                controller.showWindow(nil)
                if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
                return
            }
        } else {
            controller = S3BucketConnectionWindow(settings: browser.settings, allowingServerChanges: Self.allowsServerChanges,
                allowingCloudflareNewFiles: Self.allowsServerChanges,
                allowingArchiveRestores: Self.allowsServerChanges,
                allowingR2OriginalTextSave: Self.allowsServerChanges,
                allowingScalewayProjects: Self.allowsScalewayProjects,
                allowingAWSVersionPromotion: Self.allowsAWSVersionPromotion,
                allowingAWSOriginalTextSave: Self.allowsAWSOriginalTextSave, replacing: visit,
                setup: setup, initialService: initialService, vaults: browser.isVerificationSession ? [:] : vaults)
            connections[key] = controller
            controller.adopt = { [weak self] session, page, browser, shortcut, nickname in
                guard setup?.isCurrent(in: browser) != false, page.folder.isRoot,
                      self?.install(session, page: page, in: browser, replacing: visit, shortcut: shortcut, nickname: nickname) == true else { return false }
                return true
            }
            controller.savedConnectionChanged = { [weak self] shortcut in
                guard let self else { return }
                let provider = shortcut.provider
                presentShortcuts((shortcuts[provider] ?? []) + [shortcut], for: provider)
            }
            controller.didClose = { [weak self, weak controller] drain in
                guard let self, let controller, connections[key] === controller else { return }
                connections.removeValue(forKey: key)
                if let drain { retain(drain, refreshingShortcut: controller.mayHaveChangedSavedShortcut) }
                else if controller.mayHaveChangedSavedShortcut { refreshSavedShortcuts() }
            }
            if let window = controller.window { ToolWindowChrome.position(window, relativeTo: browser.view.window) }
        }
        controller.bind(to: browser)
        controller.showWindow(nil)
        if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
    }

    private func install(_ session: S3BucketSession, page: S3BucketPage, in browser: BrowserViewController,
                         replacing visit: S3ReconnectVisit? = nil, initiallySelecting selection: UUID? = nil,
                         shortcut: S3SavedConnection.SavedShortcut? = nil, nickname: String? = nil) -> Bool {
        guard Self.available, !isClosing, !session.allowsServerChanges || Self.allowsServerChanges,
              tabs[page.folder.connectionID] == nil,
              page.reconnectIdentity.scalewayProjectID == nil
                || Self.allowsScalewayProjects && (shortcut == nil || shortcut?.provider == .scaleway),
              !page.permitsAWSOriginalTextSave || Self.allowsAWSOriginalTextSave && shortcut == nil && visit == nil,
              !page.permitsAWSVersionPromotion || Self.allowsAWSVersionPromotion && shortcut == nil && visit == nil,
              visit.map({ $0.accepts(page.reconnectIdentity) }) != false else { return false }
        let tab = S3BucketTabController(session: session, page: page, initiallySelecting: selection, savedShortcut: shortcut)
        tabs[page.folder.connectionID] = tab
        guard browser.installS3BucketTab(tab, replacing: visit, nickname: nickname ?? shortcut?.nickname) else {
            tabs.removeValue(forKey: page.folder.connectionID)
            return false
        }
        if let visit, let old = tabs.removeValue(forKey: visit.location.connectionID) { retain(old.disconnect()) }
        return true
    }

    func installFolderTab(_ session: S3BucketSession, page: S3BucketPage, from origin: S3BucketPage,
                          selected item: S3BucketItem?, marking selection: UUID?, in browser: BrowserViewController) -> Bool {
        guard let tab = browser.currentS3BucketTab, tab.page?.id == origin.id, tab.isConnected,
              tabs[origin.folder.connectionID] === tab,
              origin.permitsFolderTab(page, for: item, selecting: selection) else { return false }
        let title = browser.tabs[browser.activeIndex].connectionName(for: .s3Bucket(origin.folder))
        return install(session, page: page, in: browser, initiallySelecting: selection, shortcut: tab.savedShortcut, nickname: title)
    }

    func disconnect(_ tab: S3BucketTabController) {
        guard tabs.removeValue(forKey: tab.root.connectionID) === tab else { return }
        retain(tab.disconnect())
    }

    private func retain(_ drain: Task<Void, Never>, refreshingShortcut: Bool = false) {
        if refreshingShortcut {
            drains.retain(drain) { [weak self] in self?.refreshSavedShortcuts() }
        } else {
            drains.retain(drain)
        }
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: {
                for connection in Array(connections.values) { connection.window?.close() }
                return [shortcutRead, openingSaved].compactMap { $0 }
            },
            disconnectTabs: {
                shortcutRead = nil
                for tab in Array(tabs.values) { disconnect(tab) }
            }
        )
    }

    #if DEBUG
    func installGenerated(_ session: S3BucketSession, page: S3BucketPage, in browser: BrowserViewController,
                          replacing visit: S3ReconnectVisit? = nil, shortcut: S3SavedConnection.SavedShortcut? = nil) -> Bool {
        browser.isControlledVerification && page.folder.isRoot
            && install(session, page: page, in: browser, replacing: visit, shortcut: shortcut)
    }

    func verifyConnectionSurface(settings: BrowserSettings, capture: URL, allowingServerChanges: Bool = true,
                                 allowingCloudflareNewFiles: Bool = false) async throws -> Bool {
        let controller = S3BucketConnectionWindow(settings: settings, allowingServerChanges: allowingServerChanges,
            allowingCloudflareNewFiles: allowingCloudflareNewFiles)
        guard let window = controller.window else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Bool, Error>
        do {
            let checked = controller.verifyControls()
            if checked {
                try await UIVerification.snapshot(window, to: capture)
                if allowingServerChanges {
                    controller.showUploadFormForVerification()
                    let uploadCapture = capture.deletingLastPathComponent()
                        .appendingPathComponent(capture.deletingPathExtension().lastPathComponent + "-upload.png")
                    try await UIVerification.snapshot(window, to: uploadCapture)
                }
                controller.showProviderForVerification(.cloudflare)
                let providerCapture = capture.deletingLastPathComponent()
                    .appendingPathComponent(capture.deletingPathExtension().lastPathComponent + "-r2.png")
                try await UIVerification.snapshot(window, to: providerCapture)
                controller.showProviderForVerification(.digitalOcean)
                let spacesCapture = capture.deletingLastPathComponent()
                    .appendingPathComponent(capture.deletingPathExtension().lastPathComponent + "-spaces.png")
                try await UIVerification.snapshot(window, to: spacesCapture)
            }
            result = .success(checked)
        } catch { result = .failure(error) }
        window.close()
        await drain?.value
        return try result.get()
    }

    func verifyReconnectSurface(_ visit: S3ReconnectVisit, settings: BrowserSettings, capture: URL) async throws -> Bool {
        let controller = S3BucketConnectionWindow(settings: settings,
            allowingCloudflareNewFiles: visit.identity.target.allowsCloudflareNewFiles,
            allowingScalewayProjects: Self.allowsScalewayProjects, replacing: visit)
        guard let window = controller.window else { return false }
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Bool, Error>
        do {
            let checked = controller.verifyReconnectControls()
            if checked { try await UIVerification.snapshot(window, to: capture) }
            result = .success(checked)
        } catch { result = .failure(error) }
        window.close()
        await drain?.value
        return try result.get()
    }

    func verifySetupPages(_ setup: NetworkConnectionSetup, in browser: BrowserViewController, capture: URL) async throws {
        let generated = S3BucketSession(allowingArchiveRestores: true, generatedRequest: { request, limit in
            let fields = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            guard request.url?.host == "s3.us-east-1.amazonaws.com", request.url?.path == "/generated-bucket",
                  request.httpMethod == "GET", request.httpBody == nil, limit == 32 << 10,
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == "123456789012",
                  fields.contains(.init(name: "max-keys", value: "1")), fields.contains(.init(name: "prefix", value: "Archive/"))
            else { throw S3Failure.unexpectedReply }
            let body = """
                <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                <Name>generated-bucket</Name><EncodingType>url</EncodingType><Delimiter>%2F</Delimiter>
                <Prefix>Archive%2F</Prefix><IsTruncated>false</IsTruncated></ListBucketResult>
                """
            return (200, Data(body.utf8), [:])
        })
        let controller = S3BucketConnectionWindow(settings: browser.settings, setup: setup, initialService: .amazon, session: generated)
        controller.bind(to: browser)
        var drain: Task<Void, Never>?
        controller.didClose = { drain = $0 }
        let result: Result<Void, Error>
        do { try await controller.verifySetupPages(capture: capture); result = .success(()) }
        catch { result = .failure(error) }
        controller.window?.close()
        await drain?.value
        try result.get()
    }
    #endif
}

@MainActor private final class S3BucketConnectionWindow: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private enum SetupPage: Int { case basic, advanced, extra }

    private let session: S3BucketSession
    private let allowsScalewayProjects: Bool
    private let replacing: S3ReconnectVisit?
    private let vaults: [S3SavedConnection.Provider: S3SavedConnection]
    private var readyShortcut: S3SavedConnection.SavedShortcut?
    private var readyNickname: String?
    private(set) var mayHaveChangedSavedShortcut = false
    let setup: NetworkConnectionSetup?
    private let services = NSPopUpButton()
    private let setupPages = NSSegmentedControl(labels: ["Basic", "Advanced", "Extra"], trackingMode: .selectOne, target: nil, action: nil)
    private var setupPage: SetupPage { SetupPage(rawValue: setupPages.selectedSegment) ?? .basic }
    private var nicknameRow: NSView?
    private let nickname = NSTextField(string: "")
    private let remember = NSButton(checkboxWithTitle: "Save this connection in Keychain", target: nil, action: nil)
    private let endpoint = NSTextField(string: "")
    private let bucket = NSTextField(string: "")
    private let bucketEntry = NSStackView()
    private let findBucketsButton = NSButton(title: "Find Buckets…", target: nil, action: nil)
    private let prefix = NSTextField(string: "")
    private let region = NSTextField(string: "us-east-1")
    private let accessKey = NSSecureTextField(string: "")
    private let secretKey = NSSecureTextField(string: "")
    private let token = NSSecureTextField(string: "")
    private let allowUploads = NSButton(checkboxWithTitle: "Allow new AWS S3 objects", target: nil, action: nil)
    private let allowArchiveRestores = NSButton(checkboxWithTitle: "Allow reviewed AWS S3 archive restores", target: nil, action: nil)
    private let allowVersionPromotion = NSButton(checkboxWithTitle: "Allow making earlier S3 text versions current", target: nil, action: nil)
    private let allowAWSOriginalSave = NSButton(checkboxWithTitle: "Allow saving new versions of existing S3 text files", target: nil, action: nil)
    private let allowR2OriginalSave = NSButton(checkboxWithTitle: "Allow edits to existing R2 text files", target: nil, action: nil)
    private let scalewayProject = NSTextField(string: "")
    private let allowScalewayUploads = NSButton(checkboxWithTitle: "Allow creating new objects", target: nil, action: nil)
    private let bucketOwner = NSTextField(string: "")
    private let form = NSGridView()
    private let primary = NSButton(title: "Connect", target: nil, action: nil)
    private let testAccess = NSButton(title: "Test Connection", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let indicator = NativeActivityIndicator()
    private weak var statusRow: NSStackView?
    private weak var actionRow: NSStackView?
    private weak var browser: BrowserViewController?
    private var pending: Task<Void, Never>?
    private var ready: S3BucketPage?
    private var showsTestFeedback = false
    private var closed = false
    private var transferred = false
    var adopt: ((S3BucketSession, S3BucketPage, BrowserViewController, S3SavedConnection.SavedShortcut?, String?) -> Bool)?
    var savedConnectionChanged: ((S3SavedConnection.SavedShortcut) -> Void)?
    var didClose: ((Task<Void, Never>?) -> Void)?

    private var fields: [NSTextField] { [endpoint, bucket, prefix, region, accessKey, secretKey, token] }
    private var service: S3ObjectStorageService {
        S3ObjectStorageService.allCases.indices.contains(services.indexOfSelectedItem)
            ? S3ObjectStorageService.allCases[services.indexOfSelectedItem] : .compatible
    }
    private var ownerRow: NSGridRow { form.row(at: form.numberOfRows - 1) }
    private var offersAWSUploads: Bool { service == .amazon && session.allowsServerChanges }
    private var offersArchiveRestores: Bool { offersAWSUploads && session.allowsArchiveRestores && allowUploads.state == .on }
    private var offersVersionPromotion: Bool { offersAWSUploads && session.allowsAWSVersionPromotion && replacing == nil }
    private var offersUploads: Bool { offersAWSUploads || service == .cloudflare && session.allowsCloudflareNewFiles }
    private var savedProvider: S3SavedConnection.Provider? { S3SavedConnection.Provider(service) }
    private var vault: S3SavedConnection? { savedProvider.flatMap { vaults[$0] } }
    private var offersScalewayProject: Bool { service == .scaleway && allowsScalewayProjects }
    private var scalewayProjectText: String { scalewayProject.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasScalewayProject: Bool { offersScalewayProject && !scalewayProjectText.isEmpty }
    private var offersExtraOptions: Bool { service == .amazon || offersUploads || offersR2OriginalSave || offersScalewayProject || vault != nil }
    private var permitsRemembering: Bool {
        guard let savedProvider, vault != nil, token.stringValue.isEmpty,
              allowVersionPromotion.state == .off, allowAWSOriginalSave.state == .off else { return false }
        if savedProvider != .amazon { return allowR2OriginalSave.state == .off }
        let owner = bucketOwner.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return owner.utf8.count == 12 && owner.utf8.allSatisfy { (48...57).contains($0) }
    }
    private var offersAWSOriginalSave: Bool {
        offersAWSUploads && session.allowsAWSOriginalTextSave && replacing == nil
    }
    private var offersR2OriginalSave: Bool { service == .cloudflare && session.allowsR2OriginalTextSave }
    private var offersSessionToken: Bool { ![.digitalOcean, .hetzner, .scaleway].contains(service) }
    private var offersConnectionTest: Bool {
        setup != nil && replacing == nil && ready == nil && setupPage == .basic && !hasScalewayProject
    }

    init(settings: BrowserSettings, allowingServerChanges: Bool = true, allowingCloudflareNewFiles: Bool = false,
         allowingArchiveRestores: Bool = false, allowingR2OriginalTextSave: Bool = false, allowingScalewayProjects: Bool = false,
         allowingAWSVersionPromotion: Bool = false, allowingAWSOriginalTextSave: Bool = false,
         replacing: S3ReconnectVisit? = nil, setup: NetworkConnectionSetup? = nil, initialService: S3ObjectStorageService? = nil,
         session: S3BucketSession? = nil, vaults: [S3SavedConnection.Provider: S3SavedConnection] = [:]) {
        self.session = session ?? S3BucketSession(allowingServerChanges: allowingServerChanges, allowingCloudflareNewFiles: allowingCloudflareNewFiles,
            allowingArchiveRestores: allowingArchiveRestores, allowingR2OriginalTextSave: allowingR2OriginalTextSave,
            allowingScalewaySingleFileCreation: allowingScalewayProjects, allowingAWSVersionPromotion: allowingAWSVersionPromotion,
            allowingAWSOriginalTextSave: allowingAWSOriginalTextSave)
        self.allowsScalewayProjects = allowingScalewayProjects
        self.replacing = replacing
        self.setup = setup
        self.vaults = replacing == nil ? vaults : [:]
        let content = NSViewController()
        content.view = NSView()
        let title = replacing.map { "Reconnect to \($0.identity.target.service.name)" } ?? "Connect S3 Storage"
        let window = ToolWindowChrome.makeWindow(title: title, size: .init(width: 540, height: 410),
            minimumSize: .init(width: 520, height: 160), content: content)
        super.init(window: window)
        window.delegate = self
        setup?.installNavigation(in: window) { [weak self] in self.map { $0.pending == nil && !$0.closed } == true }
        services.addItems(withTitles: S3ObjectStorageService.allCases.map(\.name))
        for (item, service) in zip(services.itemArray, S3ObjectStorageService.allCases) {
            item.image = BrowserProviderMark.objectStorage(service).image(maximumSize: 18)
        }
        services.setAccessibilityLabel("Storage service")
        services.target = self
        services.action = #selector(changeService)
        form.addRow(with: [NSTextField(labelWithString: "Storage Service"), services])
        form.row(at: 0).isHidden = initialService != nil
        bucket.placeholderString = "Bucket name or s3:// address"
        bucketEntry.orientation = .horizontal
        bucketEntry.alignment = .centerY
        bucketEntry.spacing = 6
        findBucketsButton.bezelStyle = .rounded
        findBucketsButton.toolTip = "Find Amazon S3 buckets in the signing region using the keys you entered."
        findBucketsButton.target = self
        findBucketsButton.action = #selector(findBuckets)
        findBucketsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        bucketEntry.addArrangedSubview(bucket)
        bucketEntry.addArrangedSubview(findBucketsButton)
        prefix.placeholderString = "Optional"
        token.placeholderString = "Optional"
        let labels = ["Endpoint", "Bucket", "Folder Prefix", "Signing Region", "Access Key ID", "Secret Access Key", "Session Token"]
        for (label, field) in zip(labels, fields) {
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
            form.addRow(with: [NSTextField(labelWithString: label), field === bucket ? bucketEntry : field])
        }
        form.addRow(with: [NSTextField(labelWithString: "Project ID"), scalewayProject])
        form.addRow(with: [NSTextField(labelWithString: "Bucket Owner"), bucketOwner])
        form.rowSpacing = 6
        form.columnSpacing = 9
        form.column(at: 0).xPlacement = .trailing
        form.column(at: 0).width = 132
        form.column(at: 1).xPlacement = .fill
        form.setContentHuggingPriority(.required, for: .vertical)
        form.setContentCompressionResistancePriority(.required, for: .vertical)
        for index in 0..<form.numberOfRows { form.row(at: index).height = 26 }
        allowUploads.state = .off
        allowUploads.target = self
        allowUploads.action = #selector(uploadAccessChanged(_:))
        allowUploads.toolTip = "Allow new objects in this prefix while connected. Existing objects are protected from replacement."
        allowArchiveRestores.state = .off
        allowArchiveRestores.toolTip = "Each restore requires confirmation. AWS may charge for the request, retrieval and temporary storage."
        allowVersionPromotion.state = .off
        allowVersionPromotion.target = self
        allowVersionPromotion.action = #selector(uploadAccessChanged(_:))
        allowVersionPromotion.toolTip = "Applies to this session. Each version change needs a separate review and keeps a private backup on this Mac."
        allowR2OriginalSave.state = .off
        allowAWSOriginalSave.state = .off
        allowAWSOriginalSave.target = self
        allowAWSOriginalSave.action = #selector(uploadAccessChanged(_:))
        allowAWSOriginalSave.toolTip = "Save one checked version in a private, versioned S3 bucket. Traverse verifies the previous version and the saved copy."
        allowR2OriginalSave.target = self
        allowR2OriginalSave.action = #selector(uploadAccessChanged(_:))
        allowR2OriginalSave.toolTip = "Traverse checks the original before each save and keeps a private backup on this Mac. Permission applies to this connection."
        allowScalewayUploads.state = .off
        allowScalewayUploads.toolTip = "Upload one file up to 16 MiB, or up to eight files of 4 MiB each, under new names."
        scalewayProject.placeholderString = "Optional Scaleway project UUID"
        scalewayProject.setAccessibilityLabel("Scaleway Project ID")
        scalewayProject.setAccessibilityIdentifier("s3-scaleway-project")
        scalewayProject.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        bucketOwner.placeholderString = "Optional 12-digit AWS account ID"
        bucketOwner.setAccessibilityLabel("AWS bucket owner account ID")
        bucketOwner.toolTip = "Check the expected AWS bucket owner. Uploads require this ID."
        bucketOwner.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true
        for field in fields + [scalewayProject, bucketOwner] {
            field.delegate = self
            field.target = self
            field.action = #selector(advanceFromField(_:))
        }
        for button in [primary, testAccess, cancel] { button.bezelStyle = .rounded; button.target = self }
        primary.action = #selector(start)
        testAccess.action = #selector(testConnection)
        testAccess.setAccessibilityIdentifier("s3-test-connection")
        testAccess.toolTip = "Check the bucket and folder prefix before opening a tab."
        primary.keyEquivalent = "\r"
        cancel.action = #selector(stopOrClose)
        cancel.keyEquivalent = "\u{1b}"
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isDisplayedWhenStopped = false
        indicator.widthAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.heightAnchor.constraint(equalToConstant: 16).isActive = true
        indicator.setAccessibilityLabel("Connecting to S3 Storage")
        feedback.textColor = .secondaryLabelColor
        feedback.setAccessibilityLabel("S3 connection status")
        let status = stack([indicator, feedback], orientation: .horizontal)
        statusRow = status
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = stack([testAccess, spacer, cancel, primary], orientation: .horizontal)
        actionRow = actions
        setupPages.setAccessibilityLabel("Connection setup page")
        setupPages.target = self
        setupPages.action = #selector(changeSetupPage)
        setupPages.selectedSegment = SetupPage.basic.rawValue
        let pageControl: [NSView] = setup == nil ? [] : [setupPages]
        nickname.placeholderString = "Optional connection name"
        nickname.setAccessibilityLabel("Connection nickname")
        nickname.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
        let nameRow = setup?.nicknameRow(rememberedWithConnection: true)
            ?? stack([NSTextField(labelWithString: "Name"), nickname], orientation: .horizontal)
        nicknameRow = nameRow
        remember.state = .off
        let body = stack([descriptionLabel] + pageControl
            + [form, allowUploads, allowArchiveRestores, allowVersionPromotion, allowAWSOriginalSave, allowR2OriginalSave,
               allowScalewayUploads, nameRow, remember, status, actions],
                         orientation: .vertical, spacing: 11)
        content.view.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.view.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: content.view.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: content.view.topAnchor, constant: 20)
        ])
        for element in [descriptionLabel, form, status, actions] { element.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        ToolWindowChrome.install(in: window, settings: settings)
        window.initialFirstResponder = endpoint
        if let selected = replacing?.identity.target.service ?? initialService,
           let index = S3ObjectStorageService.allCases.firstIndex(of: selected) {
            services.selectItem(at: index)
        }
        changeService()
        if let target = replacing?.identity.target {
            endpoint.stringValue = target.address
            bucket.stringValue = target.bucket
            region.stringValue = target.region
            prefix.stringValue = target.firstPrefix
            bucketOwner.stringValue = target.expectedBucketOwner ?? ""
            let project = replacing?.identity.scalewayProjectID
            scalewayProject.stringValue = project?.uuidString.lowercased() ?? ""
            allowUploads.state = replacing?.identity.permitsNewObjects == true ? .on : .off
            for field in [endpoint, bucket, prefix, region, scalewayProject, bucketOwner] { field.isEditable = false }
            descriptionLabel.stringValue = project == nil ? "Enter the same access key ID to reopen this bucket and prefix."
                : "Enter the same access key ID to reopen this project and prefix for browsing and Upload Activity."
            window.initialFirstResponder = accessKey
            update()
        }
    }

    required init?(coder: NSCoder) { nil }

    func bind(to browser: BrowserViewController) { if pending == nil { self.browser = browser } }

    @objc private func advanceFromField(_ field: NSTextField) {
        guard pending == nil, !closed, let window else { return }
        let inputs = (fields + [scalewayProject, bucketOwner]).filter { $0.isEnabled && $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        guard let index = inputs.firstIndex(where: { $0 === field }) else { return }
        field.validateEditing()
        if field === bucket, !applyBucketAddress() { return }
        if index + 1 < inputs.count { window.makeFirstResponder(inputs[index + 1]) }
        else { start() }
    }

    @objc private func start() { submit(testing: false) }
    @objc private func testConnection() { submit(testing: true) }

    private func submit(testing: Bool) {
        guard !closed, pending == nil, !testing || offersConnectionTest, let window, window.attachedSheet == nil,
              let browser, browser.isActiveCommandPane, !browser.isBrowserSuspended,
              window.isKeyWindow || testing && browser.isControlledVerification,
              let owner = browser.viewIfLoaded?.window else { return }
        guard setup?.isCurrent(in: browser) != false else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
        guard replacing?.isCurrent(in: browser) != false else {
            feedback.stringValue = "This tab changed. Open Reconnect again from the bucket you want to reopen."
            update()
            return
        }
        if let ready { open(ready, in: browser); return }
        clearTestFeedback()
        fields.forEach { $0.validateEditing() }
        bucketOwner.validateEditing()
        scalewayProject.validateEditing()
        let project = hasScalewayProject ? UUID(uuidString: scalewayProjectText) : nil
        if hasScalewayProject && project == nil {
            if setup != nil { setupPages.selectedSegment = SetupPage.extra.rawValue }
            feedback.stringValue = "Enter the Project ID shown in your Scaleway project settings."
            update()
            window.makeFirstResponder(scalewayProject)
            return
        }
        guard !testing || project == nil, applyBucketAddress() else { return }
        let target: S3BucketTarget, access: S3AccessKey
        let permitsUploads = replacing?.identity.permitsNewObjects ?? (offersUploads && allowUploads.state == .on)
        do {
            let ownerText = bucketOwner.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = service == .amazon && (!ownerText.isEmpty || permitsUploads) ? ownerText : nil
            target = try replacing?.identity.target ?? .init(endpoint: endpoint.stringValue, bucket: bucket.stringValue, prefix: prefix.stringValue,
                region: region.stringValue, expectedBucketOwner: owner, service: service,
                allowingCloudflareNewFiles: service == .cloudflare && permitsUploads)
            access = try .init(id: accessKey.stringValue, secret: secretKey.stringValue, sessionToken: token.stringValue)
        } catch {
            let error = error as? S3Failure ?? .invalidEndpoint
            feedback.stringValue = error.userMessage
            let field = switch error {
            case .invalidBucket: bucket
            case .invalidPrefix: prefix
            case .invalidRegion: region
            case .invalidBucketOwner: bucketOwner
            case .invalidCredentials, .reconnectKeyChanged: accessKey.stringValue.isEmpty ? accessKey : secretKey
            default: endpoint.isHidden ? bucket : endpoint
            }
            if setup != nil {
                if field === prefix || field === token { setupPages.selectedSegment = SetupPage.advanced.rawValue }
                else if field === bucketOwner { setupPages.selectedSegment = SetupPage.extra.rawValue }
                else { setupPages.selectedSegment = SetupPage.basic.rawValue }
            }
            update()
            window.makeFirstResponder(field)
            return
        }
        if testing {
            checkAccess(to: target, using: access)
            return
        }
        let savedVault = permitsRemembering && remember.state == .on ? vault : nil
        nickname.validateEditing()
        let connectionName = setup?.enteredNickname ?? ConnectionNickname.normalized(nickname.stringValue)
        clearKeys()
        let tab = browser.activeID, visit = browser.locationVisitID, expected = replacing?.identity
        let permitsRestore = offersArchiveRestores && allowArchiveRestores.state == .on
        let permitsOriginalR2Text = offersR2OriginalSave && allowR2OriginalSave.state == .on
        let permitsPromotion = offersVersionPromotion && permitsUploads && allowVersionPromotion.state == .on
        let permitsOriginalAWSText = offersAWSOriginalSave && permitsUploads && allowAWSOriginalSave.state == .on
        let permitsScalewayUpload = project != nil && replacing == nil && allowScalewayUploads.state == .on
        pending = Task { [weak self, weak browser, weak owner, session] in
            defer { self?.pending = nil; self?.update() }
            do {
                let page: S3BucketPage
                if let project {
                    page = try await session.connectScaleway(to: target, using: access, projectID: project,
                        permittingFileCreation: permitsScalewayUpload, matching: expected)
                } else {
                    page = try await session.connect(to: target, using: access, matching: expected,
                        permittingNewObjects: permitsUploads, permittingArchiveRestoreRequests: permitsRestore,
                        permittingR2OriginalTextSave: permitsOriginalR2Text, permittingAWSVersionPromotion: permitsPromotion,
                        permittingAWSOriginalTextSave: permitsOriginalAWSText)
                }
                guard let self, !closed else { return }
                if let setup, browser.map({ setup.isCurrent(in: $0) }) != true {
                    feedback.stringValue = NetworkConnectionSetup.expiredMessage
                    return
                }
                ready = page
                readyNickname = connectionName
                if let savedVault {
                    mayHaveChangedSavedShortcut = true
                    do {
                        let shortcut = try await session.rememberConnection(page, in: savedVault, nickname: connectionName)
                        guard !closed else { return }
                        readyShortcut = shortcut
                        savedConnectionChanged?(shortcut)
                    } catch {
                        guard !closed else { return }
                        feedback.stringValue = Task.isCancelled ? "Stopped saving the connection. The bucket is ready."
                            : (error as? S3Failure ?? .savedConnectionUnavailable).userMessage + " You can still open the bucket."
                        return
                    }
                }
                if !Task.isCancelled, let browser, let owner, browser.viewIfLoaded?.window === owner,
                   browser.activeID == tab, browser.locationVisitID == visit, browser.isActiveCommandPane, !browser.isBrowserSuspended {
                    open(page, in: browser)
                } else { feedback.stringValue = "The bucket is ready. Open it from your current pane." }
            } catch {
                guard let self, !closed else { return }
                if Task.isCancelled { feedback.stringValue = "Connection stopped." }
                else if project != nil, error as? S3Failure == .uploadUnavailable {
                    feedback.stringValue = permitsScalewayUpload
                        ? "Choose a bucket listed in this project with versioning enabled, or connect for browsing and Activity."
                        : "Choose a bucket listed in this Scaleway project."
                } else {
                    feedback.stringValue = (error as? S3EarlierTextPromotionFailure)?.userMessage
                        ?? (error as? R2OriginalTextSaveFailure)?.userMessage ?? (error as? S3Failure ?? .unavailable).userMessage
                }
            }
        }
        feedback.stringValue = "Checking the bucket…"
        update()
    }

    private func checkAccess(to target: S3BucketTarget, using access: S3AccessKey) {
        pending = Task { [weak self, weak browser, session] in
            defer { self?.pending = nil; self?.update() }
            do {
                try await session.testConnection(to: target, using: access)
                guard let self, !closed else { return }
                guard let browser, setup?.isCurrent(in: browser) == true else {
                    feedback.stringValue = NetworkConnectionSetup.expiredMessage
                    return
                }
                if Task.isCancelled { feedback.stringValue = "Connection test stopped." }
                else {
                    showsTestFeedback = true
                    feedback.stringValue = "Bucket access verified. Choose Connect to open it."
                }
            } catch {
                guard let self, !closed else { return }
                guard let browser, setup?.isCurrent(in: browser) == true else {
                    feedback.stringValue = NetworkConnectionSetup.expiredMessage
                    return
                }
                let cancelled = Task.isCancelled || error is CancellationError
                showsTestFeedback = !cancelled
                feedback.stringValue = cancelled ? "Connection test stopped." : (error as? S3Failure ?? .unavailable).userMessage
            }
        }
        feedback.stringValue = "Testing bucket access…"
        update()
    }

    func controlTextDidChange(_ notification: Notification) {
        clearTestFeedback()
        guard let field = notification.object as? NSTextField else { return }
        if field === scalewayProject {
            allowScalewayUploads.state = .off
            feedback.stringValue = ""
        }
        if field === bucketOwner || field === token || field === scalewayProject { update() }
    }

    private func clearTestFeedback() {
        guard showsTestFeedback else { return }
        showsTestFeedback = false
        feedback.stringValue = ""
        update()
    }

    @objc private func findBuckets() {
        guard service == .amazon, !closed, pending == nil, replacing == nil, ready == nil,
              let window, window.isKeyWindow, window.attachedSheet == nil, let browser,
              browser.isActiveCommandPane, !browser.isBrowserSuspended else { return }
        guard setup?.isCurrent(in: browser) != false else {
            feedback.stringValue = NetworkConnectionSetup.expiredMessage
            update()
            return
        }
        clearTestFeedback()
        [region, accessKey, secretKey, token].forEach { $0.validateEditing() }
        guard let access = try? S3AccessKey(id: accessKey.stringValue, secret: secretKey.stringValue, sessionToken: token.stringValue) else {
            feedback.stringValue = S3Failure.invalidCredentials.userMessage
            update()
            window.makeFirstResponder(accessKey.stringValue.isEmpty ? accessKey : secretKey)
            return
        }
        let region = region.stringValue, tab = browser.activeID, visit = browser.locationVisitID
        pending = Task { [weak self, weak browser, weak window, session] in
            defer { self?.pending = nil; self?.update() }
            @MainActor func isCurrent() -> Bool {
                guard let self, !closed, let window, self.window === window, window.isVisible,
                      let browser, self.browser === browser, browser.isActiveCommandPane, !browser.isBrowserSuspended,
                      browser.activeID == tab, browser.locationVisitID == visit else { return false }
                return setup?.isCurrent(in: browser) != false
            }
            do {
                let catalog = try await session.discoverAmazonBuckets(region: region, using: access)
                try Task.checkCancellation()
                guard let self, !closed, let window else { return }
                guard isCurrent() else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
                guard window.isKeyWindow, window.attachedSheet == nil else {
                    feedback.stringValue = "Choose Find Buckets again to review the result here."
                    return
                }
                guard !catalog.names.isEmpty else {
                    feedback.stringValue = "AWS returned no eligible buckets on this page. Enter the bucket name to continue."
                    return
                }
                let chosen = await chooseBucket(from: catalog, in: window)
                try Task.checkCancellation()
                guard isCurrent() else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
                if let chosen { bucket.stringValue = chosen }
                feedback.stringValue = ""
            } catch {
                guard let self, !closed else { return }
                guard isCurrent() else { feedback.stringValue = NetworkConnectionSetup.expiredMessage; return }
                let failure = error as? S3Failure ?? .unavailable
                feedback.stringValue = Task.isCancelled ? "Bucket search stopped."
                    : failure == .accessDenied ? "This key couldn’t list buckets. Enter the bucket name to continue."
                    : failure.userMessage
            }
        }
        feedback.stringValue = "Looking for buckets in this region…"
        update()
    }

    private func chooseBucket(from catalog: S3BucketCatalog, in window: NSWindow) async -> String? {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 330, height: 28))
        picker.addItems(withTitles: catalog.names)
        picker.setAccessibilityLabel("Amazon S3 bucket")
        let review = NSAlert()
        review.messageText = "Choose an Amazon S3 Bucket"
        review.informativeText = catalog.isPartial ? "Showing one page of eligible buckets. Enter a bucket name directly if it is missing."
            : "Choose a bucket to fill the connection form."
        review.accessoryView = picker
        review.addButton(withTitle: "Use Bucket")
        review.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let answer = await withTaskCancellationHandler {
            await review.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === review.window { window.endSheet(review.window, returnCode: .cancel) }
            }
        }
        guard answer == .alertFirstButtonReturn, catalog.names.indices.contains(picker.indexOfSelectedItem) else { return nil }
        return catalog.names[picker.indexOfSelectedItem]
    }

    private func applyBucketAddress() -> Bool {
        guard replacing == nil else { return true }
        do {
            guard let address = try S3BucketTarget.bucketAddress(bucket.stringValue) else { return true }
            let entered = prefix.stringValue
            let current = entered.hasSuffix("/") ? String(entered.dropLast()) : entered
            guard entered.isEmpty || current.utf8.elementsEqual(address.prefix.utf8) else {
                feedback.stringValue = "Clear Folder Prefix to use the prefix from this S3 address."
                update()
                window?.makeFirstResponder(prefix)
                return false
            }
            bucket.stringValue = address.bucket
            prefix.stringValue = address.prefix
            feedback.stringValue = ""
            update()
            return true
        } catch {
            feedback.stringValue = S3Failure.invalidBucketAddress.userMessage
            update()
            window?.makeFirstResponder(bucket)
            return false
        }
    }

    private func open(_ page: S3BucketPage, in browser: BrowserViewController) {
        guard adopt?(session, page, browser, readyShortcut, readyNickname) == true else {
            feedback.stringValue = "The bucket is ready. Open it when the browser can add a tab."
            update()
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
            feedback.stringValue = "Stopping…"
            update()
        }
        else { window?.close() }
    }

    @objc private func uploadAccessChanged(_ sender: NSButton? = nil) {
        clearTestFeedback()
        if !offersArchiveRestores { allowArchiveRestores.state = .off }
        if !offersVersionPromotion || allowUploads.state == .off { allowVersionPromotion.state = .off }
        if !offersAWSOriginalSave || allowUploads.state == .off { allowAWSOriginalSave.state = .off }
        if sender === allowAWSOriginalSave, allowAWSOriginalSave.state == .on { allowVersionPromotion.state = .off }
        if sender === allowVersionPromotion, allowVersionPromotion.state == .on { allowAWSOriginalSave.state = .off }
        update()
    }

    @objc private func changeSetupPage() {
        guard setup != nil, pending == nil, !closed else { return }
        update()
    }

    #if DEBUG
    func verifySetupPages(capture: URL) async throws {
        guard let window, let browser, let origin = browser.viewIfLoaded?.window, let setup else {
            throw UIVerification.Failure(message: "Missing generated S3 setup")
        }
        if !origin.isVisible { origin.orderBack(nil) }
        try UIVerification.require(setup.isCurrent(in: browser), "The generated S3 setup has no current origin")
        let initialTab = browser.activeID, tabs = browser.tabs.count
        func visible(_ field: NSTextField) -> Bool { form.cell(for: field === bucket ? bucketEntry : field)?.row?.isHidden == false }
        try UIVerification.require(service == .amazon && setupPage == .basic && setupPages.segmentCount == 3
            && form.row(at: 0).isHidden && visible(bucket) && visible(accessKey) && !visible(prefix) && allowUploads.isHidden
            && !findBucketsButton.isHidden && findBucketsButton.isEnabled && !testAccess.isHidden && testAccess.isEnabled,
            "Amazon S3 setup did not start with the selected provider and basic fields")
        bucket.stringValue = "generated-bucket"
        setupPages.selectedSegment = SetupPage.advanced.rawValue
        changeSetupPage()
        try UIVerification.require(visible(prefix) && visible(token) && !visible(bucket) && allowUploads.isHidden && testAccess.isHidden,
            "S3 Advanced did not isolate the optional prefix and token")
        prefix.stringValue = "Archive"
        setupPages.selectedSegment = SetupPage.extra.rawValue
        changeSetupPage()
        try UIVerification.require(!visible(prefix) && !allowUploads.isHidden && allowUploads.state == .off && visible(bucketOwner)
            && allowArchiveRestores.isHidden,
            "S3 Extra did not offer an independent bucket-owner check")
        allowUploads.state = .on
        uploadAccessChanged()
        try UIVerification.require(visible(bucketOwner) && !allowArchiveRestores.isHidden && allowArchiveRestores.state == .off,
            "AWS Extra did not require a bucket owner and separate archive consent")
        allowArchiveRestores.state = .on
        allowUploads.state = .off
        uploadAccessChanged()
        try UIVerification.require(allowArchiveRestores.isHidden && allowArchiveRestores.state == .off,
            "Revoking write consent retained archive consent")
        bucketOwner.stringValue = "123456789012"
        setupPages.selectedSegment = SetupPage.basic.rawValue
        changeSetupPage()
        try UIVerification.require(bucket.stringValue == "generated-bucket", "S3 page navigation lost the draft")
        accessKey.stringValue = "generated-key"
        secretKey.stringValue = "generated-secret"
        guard let action = testAccess.action, NSApp.sendAction(action, to: testAccess.target, from: testAccess) else {
            throw UIVerification.Failure(message: "S3 Test Connection did not dispatch")
        }
        await pending?.value
        try UIVerification.require(feedback.stringValue == "Bucket access verified. Choose Connect to open it."
            && primary.title == "Connect" && ready == nil && !secretKey.stringValue.isEmpty
            && browser.activeID == initialTab && browser.tabs.count == tabs, "Testing opened an S3 tab or left the wrong result")
        try await UIVerification.snapshot(window, to: capture)
        bucket.stringValue = "other-bucket"
        controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: bucket))
        try UIVerification.require(feedback.stringValue.isEmpty, "Editing the bucket retained a stale test result")
    }
    #endif

    @objc private func changeService() {
        guard pending == nil, ready == nil else { return }
        clearKeys()
        remember.state = .off
        endpoint.stringValue = ""
        bucketOwner.stringValue = ""
        scalewayProject.stringValue = ""
        allowScalewayUploads.state = .off
        allowUploads.state = .off
        allowArchiveRestores.state = .off
        allowVersionPromotion.state = .off
        allowAWSOriginalSave.state = .off
        allowR2OriginalSave.state = .off
        showsTestFeedback = false
        feedback.stringValue = ""
        let selected = service
        allowUploads.title = selected == .cloudflare ? "Allow new files in this R2 prefix" : "Allow new AWS S3 objects"
        remember.toolTip = switch selected {
        case .amazon: "Reopen this bucket and prefix from Locations or This Mac. Enter the AWS owner account ID and use a key without a session token."
        case .cloudflare: "Reopen this bucket and prefix from Locations or This Mac. Use a bucket-scoped key without a session token."
        case .scaleway: "Reopen this bucket and prefix from Locations or This Mac. If you enter a project, Traverse checks it again when reopening."
        default: "Reopen this bucket and prefix from Locations or This Mac using the saved key."
        }
        endpoint.placeholderString = selected == .cloudflare ? "https://<account-id>.r2.cloudflarestorage.com" : "https://storage.example.com"
        region.placeholderString = switch selected {
        case .backblaze: "For example, us-west-004"
        case .digitalOcean: "For example, nyc3"
        case .hetzner: "fsn1, nbg1, or hel1"
        case .scaleway: "For example, fr-par or it-mil"
        default: nil
        }
        region.stringValue = region.placeholderString == nil ? "us-east-1" : ""
        descriptionLabel.stringValue = switch selected {
        case .compatible: "Browse one bucket or prefix over HTTPS. Keys are kept for this session."
        case .amazon: session.allowsServerChanges
            ? "Use your bucket’s AWS region and access keys. Choose read-only access to save the connection."
            : "Browse your Amazon S3 bucket with its region and access keys."
        case .cloudflare: session.allowsCloudflareNewFiles
            ? "Use your Cloudflare S3 endpoint and R2 access keys. Allow new files and single-file uploads up to 16 MiB."
            : "Use the S3 endpoint and R2 access keys from your Cloudflare dashboard. Opens read-only."
        case .backblaze: "Use your bucket’s region, application key ID and application key. Opens read-only."
        case .wasabi: "Use your bucket’s region and Wasabi access keys. Opens read-only."
        case .digitalOcean: "Use your Space’s region and a Spaces access key. Opens read-only."
        case .hetzner: "Enter your bucket’s Hetzner location and S3 access keys. Opens read-only."
        case .scaleway: offersScalewayProject
            ? "Enter the bucket’s region and API access keys. Add a Project ID for checked browsing, Version History and Upload Activity. You can allow uploads for this connection."
            : "Enter your bucket’s Scaleway region and API access keys. Opens read-only."
        }
        if setup != nil {
            setupPages.segmentCount = offersExtraOptions ? 3 : 2
            setupPages.setLabel("Basic", forSegment: 0)
            setupPages.setLabel("Advanced", forSegment: 1)
            if offersExtraOptions { setupPages.setLabel("Extra", forSegment: 2) }
            setupPages.selectedSegment = SetupPage.basic.rawValue
        }
        window?.initialFirstResponder = selected.usesCustomEndpoint ? endpoint : bucket
        update()
    }

    private func update() {
        let idle = pending == nil && !closed
        let canEdit = idle && ready == nil
        for input in fields { input.isEnabled = canEdit }
        let canChangeTarget = canEdit && replacing == nil
        services.isEnabled = canChangeTarget
        let basic = setup == nil || setupPage == .basic
        let advanced = setup == nil || setupPage == .advanced
        let extra = setup == nil || setupPage == .extra
        setupPages.isEnabled = canEdit
        nicknameRow?.isHidden = !(offersExtraOptions ? extra : advanced) || (setup == nil && vault == nil)
        nickname.isEnabled = canEdit
        for field in [bucketEntry, accessKey, secretKey] { form.cell(for: field)?.row?.isHidden = !basic }
        findBucketsButton.isHidden = service != .amazon || replacing != nil
        findBucketsButton.isEnabled = canChangeTarget
        form.cell(for: endpoint)?.row?.isHidden = !basic || !service.usesCustomEndpoint
        form.cell(for: region)?.row?.isHidden = !basic || service == .cloudflare
        form.cell(for: prefix)?.row?.isHidden = !advanced
        form.cell(for: token)?.row?.isHidden = !advanced || !offersSessionToken
        allowUploads.isHidden = !extra || !offersUploads
        allowUploads.isEnabled = offersUploads && canChangeTarget
        allowArchiveRestores.isHidden = !extra || !offersArchiveRestores
        allowArchiveRestores.isEnabled = canEdit && offersArchiveRestores
        allowVersionPromotion.isHidden = !extra || !offersVersionPromotion
        allowVersionPromotion.isEnabled = canEdit && offersVersionPromotion && allowUploads.state == .on
        allowAWSOriginalSave.isHidden = !extra || !offersAWSOriginalSave
        allowAWSOriginalSave.isEnabled = canEdit && offersAWSOriginalSave && allowUploads.state == .on
        allowR2OriginalSave.isHidden = !extra || !offersR2OriginalSave
        allowR2OriginalSave.isEnabled = canEdit && offersR2OriginalSave
        form.cell(for: scalewayProject)?.row?.isHidden = !extra || !offersScalewayProject
        scalewayProject.isEnabled = canEdit && offersScalewayProject
        allowScalewayUploads.isHidden = !extra || !offersScalewayProject || replacing != nil
        allowScalewayUploads.isEnabled = canChangeTarget && offersScalewayProject && UUID(uuidString: scalewayProjectText) != nil
        ownerRow.isHidden = !extra || service != .amazon
        bucketOwner.isEnabled = canEdit && !ownerRow.isHidden
        bucketOwner.placeholderString = allowUploads.state == .on ? "12-digit AWS account ID" : "Optional 12-digit AWS account ID"
        remember.isHidden = !extra || vault == nil || ready != nil
        let canRemember = permitsRemembering
        remember.isEnabled = canChangeTarget && !remember.isHidden && canRemember
        if !canRemember { remember.state = .off }
        primary.isEnabled = idle
        testAccess.isHidden = !offersConnectionTest
        testAccess.isEnabled = canEdit && offersConnectionTest
        primary.title = ready == nil ? (replacing == nil ? "Connect" : "Reconnect") : "Open Bucket"
        cancel.title = pending == nil ? "Cancel" : "Stop"
        statusRow?.isHidden = pending == nil && feedback.stringValue.isEmpty
        indicator.show(pending != nil && !closed)
        fitToVisibleForm()
    }

    private func fitToVisibleForm() {
        guard !closed, let window, let content = window.contentView, let actionRow else { return }
        content.layoutSubtreeIfNeeded()
        let actions = actionRow.convert(actionRow.bounds, to: content)
        guard actions.height > 0 else { return }
        let bottom = content.isFlipped ? actions.maxY : content.bounds.maxY - actions.minY
        let height = max(126, ceil(bottom + 20))
        guard abs(content.bounds.height - height) > 1 else { return }
        let frame = window.frame
        window.minSize = .init(width: 520, height: 160)
        window.setContentSize(.init(width: content.bounds.width, height: height))
        window.setFrameOrigin(.init(x: frame.minX, y: frame.maxY - window.frame.height))
        window.minSize = .init(width: 520, height: window.frame.height)
    }

    private func clearKeys() {
        for input in [accessKey, secretKey, token] { input.abortEditing(); input.stringValue = "" }
    }

    func windowWillClose(_ notification: Notification) {
        closed = true
        clearKeys()
        if transferred {
            didClose?(nil)
            return
        }
        let pending = pending
        pending?.cancel()
        didClose?(Task { [session] in
            await session.disconnect()
            await pending?.value
        })
    }

    #if DEBUG
    func verifyReconnectControls() -> Bool {
        guard let target = replacing?.identity.target, let window else { return false }
        window.contentView?.layoutSubtreeIfNeeded()
        return service == target.service && !services.isEnabled && !allowUploads.isEnabled && primary.title == "Reconnect"
            && !bucket.isEditable && bucket.stringValue == target.bucket && !prefix.isEditable && prefix.stringValue == target.firstPrefix
            && region.stringValue == target.region && !region.isEditable && endpoint.stringValue == target.address && !endpoint.isEditable
            && window.initialFirstResponder === accessKey
            && [accessKey, secretKey, token].allSatisfy { $0.stringValue.isEmpty && $0.isEnabled && $0.cell is NSSecureTextFieldCell }
    }

    func showProviderForVerification(_ service: S3ObjectStorageService) {
        if let index = S3ObjectStorageService.allCases.firstIndex(of: service) { services.selectItem(at: index) }
        changeService()
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    func showUploadFormForVerification() {
        showProviderForVerification(.amazon)
        allowUploads.state = .on
        update()
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    func verifyControls() -> Bool {
        guard let window, let content = window.contentView, window.initialFirstResponder === endpoint else { return false }
        guard allowUploads.isHidden, allowUploads.state == .off, ownerRow.isHidden, !bucketOwner.isEnabled else { return false }
        let frame = window.frame
        secretKey.stringValue = "generated-old-key"
        showProviderForVerification(.cloudflare)
        let r2 = endpoint.placeholderString?.contains(".r2.cloudflarestorage.com") == true && region.isHidden
            && !endpoint.isHidden && endpoint.frame.width >= 300 && secretKey.stringValue.isEmpty && ownerRow.isHidden
            && allowUploads.isHidden == !session.allowsCloudflareNewFiles && allowUploads.state == .off
        if session.allowsCloudflareNewFiles {
            allowUploads.state = .on
            update()
        }
        let r2HidesAWSOwner = ownerRow.isHidden && !bucketOwner.isEnabled
        showProviderForVerification(.backblaze)
        let b2 = endpoint.isHidden && !region.isHidden && region.stringValue.isEmpty && allowUploads.isHidden && allowUploads.state == .off
        showProviderForVerification(.digitalOcean)
        let spaces = endpoint.isHidden && !region.isHidden && region.stringValue.isEmpty
            && region.placeholderString == "For example, nyc3" && token.isHidden && allowUploads.isHidden
            && window.initialFirstResponder === bucket && window.frame.height < frame.height - 34
            && abs(window.frame.maxY - frame.maxY) < 1 && statusRow?.isHidden == true
        let compactHeight = window.frame.height
        feedback.stringValue = "Enter both keys from the cloud provider. Verify these keys belong to the displayed storage service and region."
        update()
        let fitsFeedback = statusRow?.isHidden == false && window.frame.height > compactHeight + 18
            && content.bounds.insetBy(dx: -1, dy: -1).contains(feedback.convert(feedback.bounds, to: content))
        let europeanProfiles = [S3ObjectStorageService.hetzner, .scaleway].allSatisfy { service in
            secretKey.stringValue = "generated-hidden-key"
            showProviderForVerification(service)
            return endpoint.isHidden && !region.isHidden && region.stringValue.isEmpty && region.placeholderString != nil
                && token.isHidden && allowUploads.isHidden && secretKey.stringValue.isEmpty
        }
        showUploadFormForVerification()
        bucket.stringValue = "s3://fixture-bucket/Reviewed%20Reports/"
        prefix.stringValue = "Existing"
        let preservedScope = !applyBucketAddress() && prefix.stringValue == "Existing"
            && bucket.stringValue.hasPrefix("s3://")
        prefix.stringValue = ""
        let fillsScope = applyBucketAddress() && bucket.stringValue == "fixture-bucket"
            && prefix.stringValue == "Reviewed Reports" && region.stringValue == "us-east-1"
        bucket.stringValue = ""
        prefix.stringValue = ""
        let visible: [NSView] = [services, bucket, prefix, region, accessKey, secretKey, token, bucketOwner, primary]
            + (session.allowsServerChanges ? [allowUploads] : [])
        let ownerControlWorks = !ownerRow.isHidden && bucketOwner.isEnabled && bucketOwner.frame.height >= 22
        let writeControlsMatch = if session.allowsServerChanges {
            !allowUploads.isHidden && ownerControlWorks
        } else {
            allowUploads.isHidden && ownerControlWorks
        }
        let valid = primary.keyEquivalent == "\r" && cancel.keyEquivalent == "\u{1b}" && region.stringValue == "us-east-1"
            && r2 && r2HidesAWSOwner && b2 && spaces && europeanProfiles && fitsFeedback && preservedScope && fillsScope
            && endpoint.isHidden && writeControlsMatch
            && (fields + [bucketOwner]).allSatisfy { $0.action == #selector(advanceFromField(_:)) }
            && bucketOwner.stringValue.isEmpty && bucket.frame.height >= 22
            && [accessKey, secretKey, token].allSatisfy { $0.stringValue.isEmpty && $0.cell is NSSecureTextFieldCell }
            && visible.allSatisfy { content.bounds.insetBy(dx: -1, dy: -1).contains($0.convert($0.bounds, to: content)) }
        showProviderForVerification(.compatible)
        return valid
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canConnectS3Bucket: Bool { ApplicationS3Bucket.available && canOpenCloudFolder }

    @objc func connectS3Bucket(_ sender: Any?) {
        guard canConnectS3Bucket else { return }
        ApplicationS3Bucket.shared.show(from: self)
    }
}
