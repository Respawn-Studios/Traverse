import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor final class ApplicationKoofrAPI {
    static let shared = ApplicationKoofrAPI()
    static var available: Bool {
        (AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested)
            || PreviewCloudConnections.available || DirectCloudConnections.available
    }

    typealias Shortcut = KoofrRESTSavedConnection.SavedShortcut
    private let defaultVault: KoofrRESTSavedConnection? = {
        if AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested {
            return .developmentLoginKeychain()
        }
        if DirectCloudConnections.available {
            return .directLoginKeychain()
        }
        guard let profile = PreviewCloudConnections.profile else { return nil }
        return .previewLoginKeychain(profile: profile.id, storage: profile.storage)
    }()
    private var savedShortcuts: [Shortcut] = []
    private var checkedShortcuts = false
    private var savedObservation: Task<Void, Never>?
    private var shortcutManagement: (id: UUID, shortcut: UUID, task: Task<Void, Never>)?
    private var connecting: Task<Void, Never>?
    private var openingShortcut: Shortcut?
    private var connections: [UUID: KoofrAPITabController] = [:]
    private let drains = CloudDrainCoordinator()

    private var closing: Bool { drains.isClosing }
    var hasManagedSession: Bool {
        connecting != nil || !connections.isEmpty || drains.hasPendingDrains || shortcutManagement != nil || savedObservation != nil
    }

    #if DEBUG
    var generatedSession: (@MainActor @Sendable (String, String, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool) throws -> KoofrRESTSession)?
    var generatedVault: KoofrRESTSavedConnection?

    func resetGeneratedShortcuts() {
        guard generatedVault != nil, !hasManagedSession else { return }
        showSavedShortcuts([])
        checkedShortcuts = false
    }
    #endif

    private func credentialStore(for browser: BrowserViewController) -> KoofrRESTSavedConnection? {
        if browser.isVerificationSession {
            #if DEBUG
            if browser.isControlledVerification { return generatedVault }
            #endif
            return nil
        }
        return defaultVault
    }

    func shortcuts(in browser: BrowserViewController) -> [Shortcut] {
        credentialStore(for: browser) == nil ? [] : savedShortcuts
    }

    func loadSavedShortcutsIfNeeded() {
        guard let defaultVault else { return }
        observeSavedShortcuts(in: defaultVault)
    }

    private func observeSavedShortcuts(in vault: KoofrRESTSavedConnection) {
        guard !closing, !ApplicationFileActivity.gate.isClosed, !checkedShortcuts, savedObservation == nil else { return }
        checkedShortcuts = true
        savedObservation = Task { [weak self] in
            guard let self else { return }
            defer { savedObservation = nil }
            do {
                let shortcuts = try await vault.savedShortcuts()
                guard !Task.isCancelled, !closing, !ApplicationFileActivity.gate.isClosed else { return }
                showSavedShortcuts(shortcuts)
            } catch { checkedShortcuts = false }
        }
    }

    private func showSavedShortcuts(_ shortcuts: [Shortcut]) {
        guard savedShortcuts != shortcuts else { return }
        savedShortcuts = shortcuts
        BrowserVisitGuard.refreshLiveBrowserSidebars()
    }

    @discardableResult
    func show(from browser: BrowserViewController, setup: NetworkConnectionSetup? = nil) -> Bool {
        guard Self.available, !closing, connecting == nil, !ApplicationFileActivity.gate.isClosed,
              browser.canAddNetworkConnection, browser.canOpenBrowserTab, setup?.isCurrent(in: browser) != false,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        let makeSession: @MainActor @Sendable (String, String, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool) throws -> KoofrRESTSession
        if browser.isVerificationSession {
            #if DEBUG
            guard browser.isControlledVerification, let generatedSession else { return false }
            makeSession = generatedSession
            #else
            return false
            #endif
        } else {
            makeSession = { email, password, allowNewFiles, allowNewFolders, allowEmptyFilesInFolders, allowFileCopiesInFolders, allowOriginalTextSave,
                            allowFolderTextSave, allowFileRename, allowRenameInFolders, allowFileMove in
                try KoofrRESTSession(email: email, appPassword: password, permittingNewFiles: allowNewFiles,
                    permittingNewFolders: allowNewFolders, permittingNewFilesInFolders: allowEmptyFilesInFolders,
                    permittingFileCopiesInFolders: allowFileCopiesInFolders,
                    permittingOriginalTextSave: allowOriginalTextSave, permittingOriginalTextSaveInFolders: allowFolderTextSave,
                    permittingFileRename: allowFileRename, permittingFileRenameInFolders: allowRenameInFolders,
                    permittingFileMove: allowFileMove)
            }
        }
        let guardVisit = BrowserVisitGuard(browser: browser, window: window)
        let vault = credentialStore(for: browser)
        connecting = Task { [weak self, weak browser, weak window] in
            defer { self?.connecting = nil }
            guard let self, let browser, let window else { return }
            @MainActor func ownsVisit() -> Bool { guardVisit.ownsVisit }
            @MainActor func canFinish() -> Bool {
                guardVisit.canFinish(closing: closing, requiresOpenTab: true)
            }
            guard canFinish() else { return }
            let sheet = KoofrAPISignInSheet(setup: setup, canRemember: vault != nil)
            guard let input = await sheet.choose(in: window), canFinish() else { return }
            browser.status.stringValue = "Checking your primary Koofr storage…"
            browser.showStatusContext("Koofr API · Connecting", action: browser.currentStatusAction(title: "Stop",
                description: "Stop connecting to Koofr") { [weak self] _ in self?.connecting?.cancel() })
            var installed = false
            var failure: String?
            defer {
                if !installed, ownsVisit(), !ApplicationFileActivity.gate.isClosed {
                    browser.refreshStatus()
                    browser.updateConnectionStatusIndicator()
                    if let failure {
                        browser.status.stringValue = failure
                        browser.status.toolTip = failure
                    }
                }
            }
            var uninstalled: KoofrRESTSession?
            do {
                let session = try makeSession(input.email, input.password, input.allowsNewFiles, input.allowsNewFiles,
                    false, input.allowsFileCopiesInFolders, input.allowsOriginalTextSave, input.allowsFolderTextSave,
                    input.allowsFileRename, input.allowsFileRename, input.allowsFileMove)
                uninstalled = session
                let root = try await session.openRoot()
                guard canFinish() else { await session.disconnect(); return }
                var shortcut: Shortcut?
                var saveFailed = false
                if input.remembersSignIn, let vault {
                    await savedObservation?.value
                    guard canFinish() else { await session.disconnect(); return }
                    do {
                        let saved = try await session.rememberConnection(in: vault, from: root, nickname: input.nickname)
                        shortcut = saved
                        showSavedShortcuts(savedShortcuts.filter { $0.id != saved.id } + [saved])
                    } catch { saveFailed = true }
                }
                let owner = KoofrAPITabController(session: session, root: root, savedShortcut: shortcut)
                guard canFinish(), browser.installKoofrAPITab(owner, nickname: input.nickname) else {
                    await session.disconnect()
                    return
                }
                connections[owner.root.connectionID] = owner
                installed = true
                browser.focusBrowserContent()
                if saveFailed { browser.status.stringValue = "Connected for this session. The Koofr sign-in couldn’t be saved." }
            } catch {
                await uninstalled?.disconnect()
                if canFinish() {
                    failure = (error as? KoofrRESTFailure)?.userMessage ?? "Could not connect to Koofr."
                }
            }
        }
        return true
    }

    @discardableResult
    func openSaved(_ shortcut: Shortcut, from browser: BrowserViewController) -> Bool {
        guard Self.available, !closing, connecting == nil, !ApplicationFileActivity.gate.isClosed,
              savedShortcuts.contains(shortcut), shortcutManagement?.shortcut != shortcut.id,
              let vault = credentialStore(for: browser), browser.canAddNetworkConnection,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { return false }
        if let owner = browser.savedKoofrAPITab(for: shortcut), browser.focusCloudStorageLocation(.koofrAPI(owner.root)) { return true }
        guard browser.canOpenBrowserTab else { return false }
        let tab = browser.activeID, visit = browser.locationVisitID
        openingShortcut = shortcut
        browser.showStatusContext("Koofr API · Connecting", action: browser.currentStatusAction(title: "Stop",
            description: "Stop connecting to Koofr") { [weak self] _ in self?.connecting?.cancel() })
        connecting = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { openingShortcut = nil; connecting = nil }
            guard let browser, let window else { return }
            @MainActor func ownsVisit() -> Bool {
                !browser.isBrowserSuspended && browser.activeID == tab && browser.locationVisitID == visit
                    && browser.viewIfLoaded?.window === window
            }
            @MainActor func canFinish() -> Bool {
                !Task.isCancelled && !closing && !ApplicationFileActivity.gate.isClosed && ownsVisit()
                    && browser.canAddNetworkConnection && browser.canOpenBrowserTab && savedShortcuts.contains(shortcut)
                    && window.attachedSheet == nil && (window.isKeyWindow || browser.isControlledVerification)
            }
            var installed = false
            var failure: String?
            defer {
                if !installed, ownsVisit(), !closing, !ApplicationFileActivity.gate.isClosed {
                    browser.refreshStatus()
                    browser.updateConnectionStatusIndicator()
                    if let failure { browser.status.stringValue = failure }
                }
            }
            await savedObservation?.value
            guard canFinish() else { return }
            do {
                let reopened: KoofrRESTSavedConnection.Reconnected
                if browser.isVerificationSession {
                    #if DEBUG
                    guard let generatedSession else { return }
                    reopened = try await vault.reconnect(shortcut, opening: generatedSession)
                    #else
                    return
                    #endif
                } else { reopened = try await vault.reconnect(shortcut) }
                let owner = KoofrAPITabController(session: reopened.session, root: reopened.page, savedShortcut: shortcut)
                guard canFinish(), browser.installKoofrAPITab(owner, nickname: shortcut.nickname) else {
                    await reopened.session.disconnect()
                    return
                }
                connections[owner.root.connectionID] = owner
                installed = true
                browser.focusBrowserContent()
            } catch {
                guard canFinish() else { return }
                failure = (error as? KoofrRESTFailure)?.userMessage
                    ?? "Couldn’t reopen this Koofr connection. Check its saved sign-in or add it again."
                checkedShortcuts = false
                observeSavedShortcuts(in: vault)
            }
        }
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
                && browser.viewIfLoaded?.window === window && (window.isKeyWindow || browser.isControlledVerification)
        }
        guard let task = browser.manageSavedCloudConnection(named: shortcut.nickname ?? "Koofr API", mark: .webDAV(.koofr),
            checking: isCurrent,
            adding: { [weak self, weak browser] in if let browser { _ = self?.show(from: browser) } },
            renaming: { [weak self] name in
                guard let self else { return }
                await savedObservation?.value
                guard isCurrent() else { return }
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
                await savedObservation?.value
                guard isCurrent() else { return }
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

    func disconnect(_ owner: KoofrAPITabController) {
        let id = owner.root.connectionID
        guard connections[id] === owner else { return }
        connections[id] = nil
        owner.retire()
        drains.retain(Task { [weak self] in
            await owner.drain(refreshingSidebar: self?.closing == false)
        })
    }

    func closeAndDrain() async {
        await drains.drainAll(
            cancelActive: { [connecting, shortcutManagement?.task, savedObservation].compactMap { $0 } },
            disconnectTabs: { Array(connections.values).forEach(disconnect) }
        )
    }
}

@MainActor private final class KoofrAPISignInSheet: NSObject, NSTextFieldDelegate {
    struct Input {
        let email: String
        let password: String
        let nickname: String?
        let allowsNewFiles: Bool
        let allowsFileCopiesInFolders: Bool
        let allowsOriginalTextSave: Bool
        let allowsFolderTextSave: Bool
        let allowsFileRename: Bool
        let allowsFileMove: Bool
        let remembersSignIn: Bool
    }

    private let setup: NetworkConnectionSetup?
    private let alert = NSAlert()
    private let email = NSTextField(string: "")
    private let password = NSSecureTextField(string: "")
    private let allowNewFiles = NSButton(checkboxWithTitle: "Allow creating files and folders at the storage root", target: nil, action: nil)
    private let allowFileCopiesInFolders = NSButton(checkboxWithTitle: "Allow new files inside writable folders", target: nil, action: nil)
    private let allowOriginalTextSave = NSButton(checkboxWithTitle: "Allow saving changes to text files at the storage root", target: nil, action: nil)
    private let allowFolderTextSave = NSButton(checkboxWithTitle: "Allow saving text changes inside folders", target: nil, action: nil)
    private let allowFileRename = NSButton(checkboxWithTitle: "Allow renaming files in primary storage", target: nil, action: nil)
    private let allowFileMove = NSButton(checkboxWithTitle: "Allow moving files within primary storage", target: nil, action: nil)
    private let remember = NSButton(checkboxWithTitle: "Remember this Koofr sign-in on this Mac", target: nil, action: nil)
    private let nickname = NSTextField(string: "")

    init(setup: NetworkConnectionSetup?, canRemember: Bool) {
        self.setup = setup
        super.init()
        alert.messageText = "Connect Koofr API"
        alert.informativeText = "Browse your primary Koofr storage and download files to this Mac. "
            + "Use a Koofr app password from Preferences → Password."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        email.placeholderString = "name@example.com"
        email.identifier = .init("koofr-api-email")
        email.setAccessibilityLabel("Koofr email")
        password.identifier = .init("koofr-api-password")
        password.setAccessibilityLabel("Koofr app password")
        email.delegate = self
        password.delegate = self
        let fields = NSStackView(views: [NSTextField(labelWithString: "Koofr email"), email,
            NSTextField(labelWithString: "App password"), password, allowNewFiles, allowFileCopiesInFolders,
            allowOriginalTextSave, allowFolderTextSave, allowFileRename, allowFileMove])
        allowNewFiles.identifier = .init("koofr-api-new-files")
        allowNewFiles.toolTip = "Create a file or folder, or upload a file under an unused name."
        allowFileCopiesInFolders.state = .off
        allowFileCopiesInFolders.identifier = .init("koofr-api-new-files-in-folders")
        allowFileCopiesInFolders.toolTip = "Create an empty file, upload one file, or save a new copy under an unused name."
        allowOriginalTextSave.state = .off
        allowOriginalTextSave.identifier = .init("koofr-api-original-text-save")
        allowOriginalTextSave.toolTip = "Allow Save Changes to Koofr for a checked text file. Each save checks the opened version."
        allowFolderTextSave.state = .off
        allowFolderTextSave.identifier = .init("koofr-api-folder-original-text-save")
        allowFolderTextSave.toolTip = "Update checked text files inside folders in your primary Koofr storage."
        allowFileRename.state = .off
        allowFileRename.identifier = .init("koofr-api-file-rename")
        allowFileRename.toolTip = "Rename checked files up to 4 MiB at the storage root and inside folders."
        allowFileMove.state = .off
        allowFileMove.identifier = .init("koofr-api-file-move")
        allowFileMove.toolTip = "Move a checked file up to 4 MiB between folders in this Koofr account."
        remember.state = .off
        remember.identifier = .init("koofr-api-remember")
        remember.toolTip = "Keep the app password and your file access choices in Keychain."
        if canRemember { fields.addArrangedSubview(remember) }
        if let setup { fields.addArrangedSubview(setup.nicknameRow(rememberedWithConnection: canRemember)) }
        else {
            nickname.placeholderString = "Connection name (optional)"
            nickname.identifier = .init("koofr-api-nickname")
            nickname.setAccessibilityLabel("Connection name")
            fields.addArrangedSubview(nickname)
        }
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 6
        fields.frame = .init(x: 0, y: 0, width: InterfaceMetrics.points(340),
                             height: InterfaceMetrics.points(canRemember ? 305 : 279))
        email.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        password.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
        if setup == nil { nickname.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true }
        alert.accessoryView = fields
        alert.window.initialFirstResponder = email
        update()
    }

    func choose(in parent: NSWindow) async -> Input? {
        guard !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            let response = await alert.beginSheetModal(for: parent)
            defer { password.stringValue = "" }
            guard response == .alertFirstButtonReturn, !Task.isCancelled else { return nil }
            email.validateEditing()
            password.validateEditing()
            nickname.validateEditing()
            let address = email.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty, !password.stringValue.isEmpty else { return nil }
            return .init(email: address, password: password.stringValue,
                nickname: setup?.enteredNickname ?? ConnectionNickname.normalized(nickname.stringValue),
                allowsNewFiles: allowNewFiles.state == .on, allowsFileCopiesInFolders: allowFileCopiesInFolders.state == .on,
                allowsOriginalTextSave: allowOriginalTextSave.state == .on,
                allowsFolderTextSave: allowFolderTextSave.state == .on,
                allowsFileRename: allowFileRename.state == .on,
                allowsFileMove: allowFileMove.state == .on,
                remembersSignIn: remember.state == .on)
        } onCancel: {
            Task { @MainActor [weak self, weak parent] in
                guard let self, let parent, alert.window.sheetParent === parent else { return }
                parent.endSheet(alert.window, returnCode: .cancel)
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) { update() }

    private func update() {
        alert.buttons.first?.isEnabled = email.stringValue.contains("@") && !password.stringValue.isEmpty
    }
}

extension KoofrRESTFailure {
    var userMessage: String {
        switch self {
        case .invalidGrant: "Enter your Koofr email and an app password."
        case .accessDenied: "Koofr declined access. Check your email and app password."
        case .changed: "Traverse couldn’t confirm the primary Koofr storage or folder. Refresh or reconnect."
        case .closed: "The Koofr API connection is closed."
        case .busy: "Wait for the current Koofr request to finish."
        case .unavailable: "Koofr couldn’t be reached. Try again."
        case .responseLimit: "This Koofr folder exceeds Traverse’s browsing limit."
        case .unexpectedReply: "Traverse couldn’t verify this response from Koofr."
        case .folderDownloadUnavailable: "Choose a smaller Koofr folder with supported names. This command accepts up to 16 files, eight subfolders, four levels and 4 MiB."
        case .downloadStagingUnavailable: "Traverse couldn’t prepare private storage for the Koofr download."
        }
    }
}
