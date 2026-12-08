import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class ApplicationKDriveAPI {
    static let shared = ApplicationKDriveAPI()
    static var available: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }

    typealias Shortcut = KDriveSavedConnection.SavedShortcut
    private let vault: KDriveSavedConnection? = {
        if AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested {
            return .developmentLoginKeychain()
        }
        if DirectCloudConnections.available {
            return .directLoginKeychain()
        }
        guard let profile = PreviewCloudConnections.profile else { return nil }
        return .previewLoginKeychain(profile: profile.id, storage: profile.storage)
    }()
    private var connections: [UUID: KDriveAPITabController] = [:]
    private let drains = CloudDrainCoordinator()
    private var connecting: Task<Void, Never>?
    private var openingShortcut: Shortcut?
    private var shortcutManagement: (id: UUID, shortcutID: UUID, task: Task<Void, Never>)?
    private var shortcutObservation: Task<Void, Never>?
    private var checkedShortcuts = false
    private var closing: Bool { drains.isClosing }
    private(set) var savedShortcuts: [Shortcut] = []

    var hasManagedSession: Bool {
        connecting != nil || !connections.isEmpty || drains.hasPendingDrains || shortcutObservation != nil || shortcutManagement != nil
    }

    #if DEBUG
    var generatedVault: KDriveSavedConnection?
    var generatedSession: (() -> KDriveRESTSession)?
    #endif

    private func credentialStore(for browser: BrowserViewController) -> KDriveSavedConnection? {
        #if DEBUG
        if browser.isControlledVerification { return generatedVault }
        #endif
        return vault
    }

    func loadSavedShortcutsIfNeeded() {
        guard !checkedShortcuts, let vault else { return }
        refreshSavedShortcuts(in: vault)
    }

    private func refreshSavedShortcuts(in vault: KDriveSavedConnection) {
        guard Self.available, !closing, !ApplicationFileActivity.gate.isClosed else { return }
        checkedShortcuts = true
        let prior = shortcutObservation
        prior?.cancel()
        shortcutObservation = Task { [weak self] in
            await prior?.value
            guard !Task.isCancelled, let self else { return }
            defer { if !Task.isCancelled { shortcutObservation = nil } }
            guard !closing, !ApplicationFileActivity.gate.isClosed else { checkedShortcuts = false; return }
            guard let shortcuts = try? await vault.savedShortcuts(), !Task.isCancelled, !closing else { return }
            showSavedShortcuts(shortcuts)
        }
    }

    private func showSavedShortcuts(_ shortcuts: [Shortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    func show(from browser: BrowserViewController, setup: NetworkConnectionSetup? = nil) {
        show(from: browser, setup: setup, session: KDriveRESTSession())
    }

    private func show(from browser: BrowserViewController, setup: NetworkConnectionSetup?, session: KDriveRESTSession) {
        guard Self.available, !closing, connecting == nil, browser.canAddNetworkConnection,
              browser.canOpenBrowserTab, setup?.isCurrent(in: browser) != false, let window = browser.viewIfLoaded?.window,
              window.attachedSheet == nil else { return }
        let guardVisit = BrowserVisitGuard(browser: browser, window: window)
        let vault = credentialStore(for: browser)
        connecting = Task { [weak self, weak browser, weak window] in
            defer { self?.connecting = nil }
            guard let self, let browser, let window else { return }
            @MainActor func isCurrent() -> Bool {
                guardVisit.canFinish(closing: closing, checkingGate: false)
            }
            let sheet = KDriveAPISignInSheet(setup: setup, canRemember: vault != nil)
            guard let credentials = await sheet.choose(in: window), isCurrent() else { return }
            browser.status.stringValue = "Connecting to kDrive…"
            do {
                let page = try await session.connect(token: credentials.token, driveID: credentials.driveID,
                                                     permittingOriginalTextSave: credentials.permitsTextSave,
                                                     permittingFileCopies: credentials.permitsFileCopies,
                                                     permittingFileRenames: credentials.permitsFileRenames,
                                                     permittingEmptyFolderRenames: credentials.permitsFileRenames,
                                                     permittingFileTrash: credentials.permitsFileTrash,
                                                     permittingFileMoves: credentials.permitsFileMoves)
                guard isCurrent() else { await session.disconnect(); return }
                let nickname = setup?.enteredNickname ?? credentials.nickname
                var shortcut: Shortcut?, rememberFailed = false
                if credentials.remember, let vault {
                    await shortcutObservation?.value
                    guard isCurrent() else { await session.disconnect(); return }
                    do {
                        shortcut = try await session.rememberConnection(in: vault, from: page, nickname: nickname,
                            permittingFileCopies: credentials.rememberFileCopies, permittingFileRenames: credentials.rememberFileRenames,
                            permittingEmptyFolderRenames: credentials.rememberFileRenames)
                        if let shortcut { showSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id } + [shortcut]) }
                    } catch { rememberFailed = true }
                    refreshSavedShortcuts(in: vault)
                }
                guard isCurrent(), install(session, page: page, shortcut: shortcut, nickname: nickname, in: browser) else {
                    await session.disconnect()
                    return
                }
                if rememberFailed { browser.status.stringValue = "Connected for this session. The sign-in couldn’t be saved." }
            } catch {
                await session.disconnect()
                guard isCurrent() else { return }
                browser.status.stringValue = (error as? KDriveRESTFailure)?.userMessage ?? "Could not connect to kDrive."
            }
        }
    }

    @discardableResult func openSaved(_ shortcut: Shortcut, from browser: BrowserViewController) -> Bool {
        guard Self.available, !closing, connecting == nil, shortcutManagement?.shortcutID != shortcut.id,
              savedShortcuts.contains(shortcut),
              let vault = credentialStore(for: browser), browser.canAddNetworkConnection,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        if let owner = browser.savedKDriveAPITab(for: shortcut), browser.focusCloudStorageLocation(.kDriveAPI(owner.root)) { return true }
        guard browser.canOpenBrowserTab else { return false }
        let guardVisit = BrowserVisitGuard(browser: browser, window: window)
        openingShortcut = shortcut
        browser.showStatusContext("kDrive · Connecting…", action: browser.currentStatusAction(title: "Stop",
            description: "Stop connecting to kDrive") { [weak self] _ in self?.connecting?.cancel() })
        connecting = Task { [weak self, weak browser] in
            guard let self else { return }
            defer { openingShortcut = nil; connecting = nil }
            guard let browser else { return }
            @MainActor func ownsVisit() -> Bool { guardVisit.ownsVisit }
            @MainActor func canFinish() -> Bool {
                guardVisit.canFinish(closing: closing, checkingGate: false, requiresNoSheet: false) && savedShortcuts.contains(shortcut)
            }
            var opened = false
            defer { if !opened, ownsVisit(), !closing { browser.refreshStatus(); browser.updateConnectionStatusIndicator() } }
            await shortcutObservation?.value
            guard canFinish() else { return }
            #if DEBUG
            let session = (browser.isControlledVerification ? generatedSession?() : nil) ?? KDriveRESTSession()
            guard !browser.isControlledVerification || generatedSession != nil else { return }
            #else
            let session = KDriveRESTSession()
            #endif
            do {
                let page = try await session.connectSaved(shortcut, from: vault)
                if canFinish(), install(session, page: page, shortcut: shortcut, nickname: shortcut.nickname, in: browser) {
                    opened = true
                    browser.focusBrowserContent()
                    return
                }
                await session.disconnect()
            } catch {
                await session.disconnect()
                guard canFinish() else { return }
                browser.updateConnectionStatusIndicator()
                browser.status.stringValue = (error as? KDriveRESTFailure)?.userMessage
                    ?? "Couldn’t reopen this kDrive connection. Check its saved sign-in or add a connection."
                refreshSavedShortcuts(in: vault)
                opened = true  // Keep the checked failure in the footer.
            }
        }
        return true
    }

    func installFolderTab(_ opened: KDriveRESTFolderTab, from origin: KDriveRESTPage, selecting id: Int64,
                          in browser: BrowserViewController) -> Bool {
        guard let owner = browser.currentKDriveAPITab, connections[origin.connectionID] === owner,
              owner.isConnected, owner.page?.id == origin.id, opened.matches(folder: id, from: origin),
              !ApplicationFileActivity.gate.isClosed else { return false }
        let shortcut = owner.savedShortcut
        if let shortcut, shortcutManagement?.shortcutID == shortcut.id || !savedShortcuts.contains(shortcut) { return false }
        return install(opened.session, page: opened.page, shortcut: shortcut, nickname: nil, in: browser)
    }

    private func install(_ session: KDriveRESTSession, page: KDriveRESTPage, shortcut: Shortcut?, nickname: String?,
                         in browser: BrowserViewController) -> Bool {
        guard !closing, connections[page.connectionID] == nil else { return false }
        let owner = KDriveAPITabController(session: session, root: page, savedShortcut: shortcut)
        guard browser.installKDriveAPITab(owner, nickname: nickname) else { return false }
        connections[page.connectionID] = owner
        return true
    }

    func manage(_ shortcut: Shortcut, from browser: BrowserViewController) {
        guard shortcutManagement == nil, let vault = credentialStore(for: browser),
              let window = browser.viewIfLoaded?.window else { return }
        let id = UUID(), tab = browser.activeID, visit = browser.locationVisitID
        let isCurrent: @MainActor () -> Bool = { [weak self, weak browser, weak window] in
            guard let self, let browser, let window else { return false }
            return !Task.isCancelled && !closing && savedShortcuts.contains(shortcut)
                && browser.canAddNetworkConnection && browser.activeID == tab && browser.locationVisitID == visit
                && browser.viewIfLoaded?.window === window && window.isKeyWindow
        }
        guard let task = browser.manageSavedCloudConnection(named: shortcut.nickname ?? "kDrive API", mark: .webDAV(.kDrive),
            checking: isCurrent,
            adding: { [weak self, weak browser] in if let browser { self?.show(from: browser) } },
            renaming: { [weak self] name in
                guard let self else { return }
                await shortcutObservation?.value
                guard isCurrent() else { return }
                let updated = try await vault.rename(shortcut, to: name)
                showSavedShortcuts(savedShortcuts.map { $0 == shortcut ? updated : $0 })
                for owner in Array(connections.values) where owner.savedShortcut == shortcut { owner.renameSavedShortcut(updated) }
                refreshSavedShortcuts(in: vault)
            }, forgetting: { [weak self] in
                guard let self else { return }
                if openingShortcut?.id == shortcut.id {
                    let opening = connecting
                    opening?.cancel()
                    await opening?.value
                }
                await shortcutObservation?.value
                guard isCurrent() else { return }
                try await vault.forget(matching: shortcut)
                showSavedShortcuts(savedShortcuts.filter { $0.id != shortcut.id })
                for owner in Array(connections.values) where owner.savedShortcut?.id == shortcut.id {
                    owner.closeSavedTab()
                    disconnect(owner)
                }
                refreshSavedShortcuts(in: vault)
            }, didFinish: { [weak self] in
                guard let self, shortcutManagement?.id == id else { return }
                shortcutManagement = nil
            }) else { return }
        shortcutManagement = (id, shortcut.id, task)
    }

    func disconnect(_ tab: KDriveAPITabController) {
        let id = tab.root.connectionID
        guard connections[id] === tab else { return }
        connections[id] = nil
        drains.retain(Task { [weak self] in
            await tab.disconnect(refreshingCloudLocations: self?.closing == false)
        })
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: { [shortcutManagement?.task, connecting, shortcutObservation].compactMap { $0 } },
            disconnectTabs: {
                shortcutObservation = nil
                Array(connections.values).forEach(disconnect)
            }
        )
    }

    #if DEBUG
    func showGenerated(from browser: BrowserViewController, session: KDriveRESTSession) {
        guard browser.isControlledVerification else { return }
        show(from: browser, setup: nil, session: session)
    }

    func resetGeneratedShortcuts() {
        guard generatedVault != nil, !hasManagedSession else { return }
        showSavedShortcuts([])
    }
    #endif
}

@MainActor private final class KDriveAPISignInSheet: NSObject, NSTextFieldDelegate {
    struct Credentials {
        let driveID: Int64
        let token: String
        let permitsTextSave: Bool
        let permitsFileCopies: Bool
        let permitsFileRenames: Bool
        let permitsFileTrash: Bool
        let permitsFileMoves: Bool
        let remember: Bool
        let rememberFileCopies: Bool
        let rememberFileRenames: Bool
        let nickname: String?
    }

    private let alert = NSAlert()
    private let drive = NSTextField(string: "")
    private let token = NSSecureTextField(string: "")
    private let allowTextSave = NSButton(checkboxWithTitle: "Allow checked text edits in this session", target: nil, action: nil)
    private let allowFileCopies = NSButton(checkboxWithTitle: "Allow new files and folders in this session", target: nil, action: nil)
    private let allowFileRenames = NSButton(checkboxWithTitle: "Allow renaming files and empty folders", target: nil, action: nil)
    private let allowFileTrash = NSButton(checkboxWithTitle: "Allow moving files to Trash in this session", target: nil, action: nil)
    private let allowFileMoves = NSButton(checkboxWithTitle: "Allow moving files between kDrive panes", target: nil, action: nil)
    private let remember = NSButton(checkboxWithTitle: "Remember this kDrive on this Mac", target: nil, action: nil)
    private let rememberFileCopies = NSButton(checkboxWithTitle: "Remember creation access for this connection", target: nil, action: nil)
    private let rememberFileRenames = NSButton(checkboxWithTitle: "Remember rename access for this connection", target: nil, action: nil)
    private let nickname = NSTextField(string: "")

    init(setup: NetworkConnectionSetup?, canRemember: Bool) {
        super.init()
        alert.messageText = "Connect kDrive API"
        alert.informativeText = "Enter the Drive ID and an Infomaniak API token with the drive and user_info scopes."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        drive.placeholderString = "Number in your kDrive link"
        drive.setAccessibilityLabel("Drive ID")
        drive.identifier = .init("kdrive-api-drive-id")
        token.setAccessibilityLabel("API token")
        token.identifier = .init("kdrive-api-token")
        allowTextSave.identifier = .init("kdrive-api-allow-text-edits")
        allowTextSave.state = .off
        allowTextSave.toolTip = "Save explicitly reviewed changes to a checked kDrive text revision. Traverse keeps a local backup."
        allowFileCopies.identifier = .init("kdrive-api-allow-new-files")
        allowFileCopies.state = .off
        allowFileCopies.toolTip = "Create folders or publish separate files in private kDrive folders."
        allowFileRenames.identifier = .init("kdrive-api-allow-file-renames")
        allowFileRenames.state = .off
        allowFileRenames.toolTip = "Rename checked files and eligible empty folders within the same private kDrive folder."
        allowFileTrash.identifier = .init("kdrive-api-allow-file-trash")
        allowFileTrash.state = .off
        allowFileTrash.toolTip = "Move a checked private file to kDrive Trash. This permission stays with the current connection."
        allowFileMoves.identifier = .init("kdrive-api-allow-file-moves")
        allowFileMoves.state = .off
        allowFileMoves.toolTip = "Move a checked file between private folders on the same kDrive account during this connection."
        remember.state = .off
        remember.toolTip = "Save the checked connection in the login Keychain."
        rememberFileCopies.toolTip = "Allow separate new files and folders when you reopen this connection."
        for option in [allowFileCopies, allowFileRenames, remember] {
            option.target = self
            option.action = #selector(permissionsChanged)
        }
        nickname.placeholderString = "Connection name (optional)"
        nickname.setAccessibilityLabel("Connection name")
        nickname.identifier = .init("kdrive-api-nickname")
        drive.delegate = self
        token.delegate = self
        let fields = NSStackView(views: [NSTextField(labelWithString: "Drive ID"), drive,
            NSTextField(labelWithString: "API token"), token, allowTextSave, allowFileCopies, allowFileRenames, allowFileMoves, allowFileTrash])
        if canRemember {
            fields.addArrangedSubview(remember)
            fields.addArrangedSubview(rememberFileCopies)
            fields.addArrangedSubview(rememberFileRenames)
        }
        if let setup { fields.addArrangedSubview(setup.nicknameRow()) }
        else if canRemember { fields.addArrangedSubview(nickname) }
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 6
        let height: CGFloat = canRemember ? 325 : setup == nil ? 226 : 258
        fields.frame = .init(x: 0, y: 0, width: 340, height: height)
        drive.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        token.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        if canRemember && setup == nil { nickname.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true }
        alert.accessoryView = fields
        alert.window.initialFirstResponder = drive
        permissionsChanged()
        update()
    }

    private var driveID: Int64? {
        let input = drive.stringValue.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty, input.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int64(input), id > 0 else { return nil }
        return id
    }

    func choose(in parent: NSWindow) async -> Credentials? {
        guard !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            let response = await alert.beginSheetModal(for: parent)
            defer { token.stringValue = "" }
            guard response == .alertFirstButtonReturn, !Task.isCancelled, let driveID else { return nil }
            let secret = token.stringValue
            guard !secret.isEmpty else { return nil }
            return .init(driveID: driveID, token: secret, permitsTextSave: allowTextSave.state == .on,
                permitsFileCopies: allowFileCopies.state == .on, permitsFileRenames: allowFileRenames.state == .on,
                permitsFileTrash: allowFileTrash.state == .on, permitsFileMoves: allowFileMoves.state == .on,
                remember: remember.state == .on,
                rememberFileCopies: rememberFileCopies.isEnabled && rememberFileCopies.state == .on,
                rememberFileRenames: rememberFileRenames.isEnabled && rememberFileRenames.state == .on,
                nickname: ConnectionNickname.normalized(nickname.stringValue))
        } onCancel: {
            Task { @MainActor [weak self, weak parent] in
                guard let self, let parent, alert.window.sheetParent === parent else { return }
                parent.endSheet(alert.window, returnCode: .cancel)
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) { update() }

    @objc private func permissionsChanged() {
        rememberFileCopies.isEnabled = allowFileCopies.state == .on && remember.state == .on
        rememberFileRenames.isEnabled = allowFileRenames.state == .on && remember.state == .on
        if !rememberFileCopies.isEnabled { rememberFileCopies.state = .off }
        if !rememberFileRenames.isEnabled { rememberFileRenames.state = .off }
    }

    private func update() {
        alert.buttons.first?.isEnabled = driveID != nil && !token.stringValue.isEmpty
    }
}
