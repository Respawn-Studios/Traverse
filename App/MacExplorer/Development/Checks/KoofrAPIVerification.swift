#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage
import Synchronization

@MainActor enum KoofrAPIVerification {
    static func runColdActivity(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated Koofr Activity window")
        }
        let profile = root.appendingPathComponent("koofr-cold-activity-state", isDirectory: true)
        let absent = root.appendingPathComponent("koofr-fresh-absent-state", isDirectory: true)
        let wire = Wire(losesFirstCopyReply: true)
        let unrelatedWire = Wire(receivingAccount: true)
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)

        func connect(_ wire: Wire, receivingAccount: Bool = false, writing: Bool = false) throws -> KoofrRESTSession {
            try KoofrRESTSession(email: receivingAccount ? Wire.receivingEmail : Wire.email,
                appPassword: receivingAccount ? Wire.receivingPassword : Wire.password, permittingNewFiles: writing,
                generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        }
        let writer = try connect(wire, writing: true)
        let writable = try await writer.openRoot()
        try await AppStoragePreparation.owner(for: profile).prepare()
        let outcome = try await writer.createEmptyFile(named: "Blank.txt", in: writable, history: history) { true }
        let retained = try await writer.pendingFileCopies(in: writable, history: history)
        await writer.disconnect()
        try UIVerification.require(outcome == .needsReview && retained.map(\.name) == ["Blank.txt"],
            "The generated lost reply did not retain its Koofr record")

        var installed: [(id: UUID, owner: KoofrAPITabController)] = []
        func drainInstalledTabs() async {
            for (id, owner) in installed.reversed() {
                owner.retire()
                browser.closeTab(id: id)
                await owner.drain(refreshingSidebar: false)
            }
        }
        func expectActivity(_ owner: KoofrAPITabController, records: Bool, unavailable: Bool, _ description: String) async throws {
            try UIVerification.require(owner.isCheckingActivity, "The Koofr root did not schedule a private Activity check")
            let expectedAction = records ? "Koofr Activity…" : (unavailable ? "Check Again" : "Refresh")
            try await UIVerification.waitUntil(description) {
                browser.currentKoofrAPITab === owner && owner.page?.folderNames.isEmpty == true && !owner.isLoading
                    && !owner.isCheckingActivity && owner.hasFileCopyActivity == records && owner.activityUnavailable == unavailable
                    && !browser.statusContextButton.isHidden && browser.statusContextButton.title == expectedAction
                    && window.attachedSheet == nil
            }
        }
        func open(_ wire: Wire, profile: URL, receivingAccount: Bool = false, records: Bool, unavailable: Bool,
                  _ description: String) async throws -> (id: UUID, owner: KoofrAPITabController) {
            let session = try connect(wire, receivingAccount: receivingAccount)
            let page = try await session.openRoot()
            let requestCount = await wire.receipt.requests
            let owner = KoofrAPITabController(session: session, root: page)
            owner.copyHistoryDirectoryForVerification = profile
            guard browser.installKoofrAPITab(owner, nickname: nil) else {
                await session.disconnect()
                throw UIVerification.Failure(message: "Could not open the generated Koofr Activity tab")
            }
            let tab = (id: browser.activeID, owner: owner)
            installed.append(tab)
            try await expectActivity(owner, records: records, unavailable: unavailable, description)
            try UIVerification.require(await wire.receipt.requests == requestCount, "Passive Koofr Activity contacted the provider")
            return tab
        }

        do {
            let reopened = try await open(wire, profile: profile, records: true, unavailable: false,
                "Restore the receiving account’s local Activity after reconnect")
            let originalPage = reopened.owner.page?.id
            let other = try await open(unrelatedWire, profile: profile, receivingAccount: true, records: false, unavailable: false,
                "Keep the other account’s healthy root free of unrelated Activity")
            let requests = await wire.receipt.requests
            browser.selectTab(reopened.id)
            try await expectActivity(reopened.owner, records: true, unavailable: false, "Recheck Koofr Activity when returning to the same root")
            let returned = await wire.receipt
            try UIVerification.require(returned.requests == requests && reopened.owner.page?.id == originalPage,
                "Returning to the same root did not keep its listing and private-only Activity check")

            let broken = profile.appendingPathComponent("koofr-file-renames")
            try await Task.detached { try Data([0]).write(to: broken, options: .withoutOverwriting) }.value
            let unrelatedRequests = await unrelatedWire.receipt.requests
            browser.selectTab(other.id)
            try await expectActivity(other.owner, records: false, unavailable: true, "Offer a local retry when no healthy Koofr record is available")
            try UIVerification.require(await unrelatedWire.receipt.requests == unrelatedRequests,
                "A broken Koofr store started a remote request")
            _ = try await open(wire, profile: profile, records: true, unavailable: true,
                "Preserve the known copy in a fresh tab with an unavailable Rename store")

            _ = try await open(unrelatedWire, profile: absent, receivingAccount: true, records: false, unavailable: false,
                "Treat an absent fresh Koofr profile as empty")
            let rootNames = try await Task.detached { try FileManager.default.contentsOfDirectory(atPath: root.path) }.value
            let requestsAfterReview = await (wire.receipt, unrelatedWire.receipt)
            try UIVerification.require(!rootNames.contains(absent.lastPathComponent)
                && requestsAfterReview.0.copyPosts == 1 && requestsAfterReview.0.copyReadbacks == 0
                && requestsAfterReview.1.copyPosts == 0 && !requestsAfterReview.0.unexpected && !requestsAfterReview.1.unexpected,
                "Passive Koofr Activity created storage, replayed the write or inspected remote content")
            let evidence = ["coldActivity": true, "returnToRoot": true, "accountIsolation": true,
                            "partialActivity": true, "missingStateRemainedAbsent": true, "noPassiveProviderRequests": true]
            try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/koofr-cold-activity.json"),
                options: .withoutOverwriting)
        } catch {
            await drainInstalledTabs()
            throw error
        }
        await drainInstalledTabs()
    }

    static func runPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isVerificationSession, !browser.isControlledVerification, let window = browser.viewIfLoaded?.window,
              let workspace = browser.workspace else { throw UIVerification.Failure(message: "Missing the generated Koofr workspace") }
        let sender = Wire(copies: ["Upload.txt": Wire.upload], originalInFolder: true)
        let recipient = Wire(copies: ["Blank.txt": Data()], receivingAccount: true)
        let sourceSession = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password,
            generatedDownloadRequest: { try await sender.send($0, limit: $1) })
        let targetSession = try KoofrRESTSession(email: Wire.receivingEmail, appPassword: Wire.receivingPassword, permittingNewFiles: true,
            generatedDownloadRequest: { try await recipient.send($0, limit: $1) })
        let source = KoofrAPITabController(session: sourceSession, root: try await sourceSession.openRoot())
        let target = KoofrAPITabController(session: targetSession, root: try await targetSession.openRoot())
        let state = root.appendingPathComponent("koofr-pane-copy-history", isDirectory: true)
        source.copyHistoryDirectoryForVerification = state
        target.copyHistoryDirectoryForVerification = state
        let previous = NSWorkspace.shared.frontmostApplication
        defer { if NSApp.isActive { previous?.activate(options: []) } }
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await UIVerification.waitUntil("Focus the generated Koofr workspace") { window.isKeyWindow }
        try UIVerification.require(browser.installKoofrAPITab(source, nickname: "Sender"), "Open the generated sender")
        browser.focusBrowserContent()
        source.listing.selectSourceIndex(try requireRenameIndex(Wire.childName, in: source))
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the sender’s checked child folder") { source.page?.folderNames == [Wire.childName] }
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(root)), "Split the generated workspace")
        let peer = workspace.activeBrowser
        try await UIVerification.waitUntil("Open the receiving pane") { peer !== browser && !peer.isLoading && peer.orderingTask == nil }
        try UIVerification.require(peer.installKoofrAPITab(target, nickname: "Receiver"), "Open the generated receiving account")
        workspace.activate(browser, focus: false)
        browser.focusBrowserContent()
        source.listing.selectSourceIndex(try requireRenameIndex("Upload.txt", in: source))

        let action = #selector(BrowserViewController.copyKoofrToKoofrPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else {
            throw UIVerification.Failure(message: "Missing the Koofr pane Copy command")
        }
        func controls() -> [NSView] { window.attachedSheet?.contentView.map(UIVerification.viewTree(from:)) ?? [] }
        func button(_ title: String) -> NSButton? { controls().compactMap { $0 as? NSButton }.first { $0.title == title } }
        func showReview() async throws {
            window.makeKey()
            try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open the native Koofr Copy review")
            try await UIVerification.waitUntil("Show the Koofr Copy controls") { button("Create Copy") != nil }
            let labels = controls().compactMap { $0 as? NSTextField }.map(\.stringValue)
            try UIVerification.require(labels.contains { $0.contains(Wire.receivingEmail) }, "The Copy review hid the receiving account")
        }
        let before = await (sender.receipt, recipient.receipt)
        try await showReview()
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the Koofr Copy") { !source.isLoading }
        let cancelled = await (sender.receipt, recipient.receipt)
        try UIVerification.require(cancelled.0.requests == before.0.requests && cancelled.1.requests == before.1.requests,
            "Cancel reached a Koofr account")

        try await showReview()
        let oldTargetPage = target.page?.id
        target.refresh()
        try await UIVerification.waitUntil("Replace the receiving listing during review") {
            !target.isLoading && target.page.map { $0.id != oldTargetPage } == true
        }
        let refreshed = await recipient.receipt
        button("Create Copy")?.performClick(nil)
        try await UIVerification.waitUntil("Refuse the stale receiving page") { !source.isLoading && window.attachedSheet == nil }
        let stale = await (sender.receipt, recipient.receipt)
        try UIVerification.require(stale.0.requests == before.0.requests && stale.1.requests == refreshed.requests,
            "A retired receiving page submitted a Copy")

        try await showReview()
        button("Create Copy")?.performClick(nil)
        try await UIVerification.waitUntil("Read and display the verified file in the receiving account") {
            !source.isLoading && !target.isLoading && target.page?.showsName("Upload.txt") == true
        }
        let after = await (sender.receipt, recipient.receipt)
        try UIVerification.require(after.0.copyPosts == 0 && after.0.copyReadbacks == 2 && !after.0.unexpected
            && after.1.copyPosts == 1 && after.1.copyReadbacks == 1 && !after.1.unexpected
            && source.page?.showsName("Upload.txt") == true && target.page?.showsName("Blank.txt") == true
            && !target.hasFileCopyActivity && source.notice == "Copied “Upload.txt” in Koofr.",
            "The generated pane Copy failed to preserve the sender and verify one receiving copy")
        let result = ["namedReceivingAccount": true, "cancelledWithoutRequest": true, "staleVisitRefused": true, "verifiedCopy": true]
        try JSONSerialization.data(withJSONObject: result).write(to: root.appendingPathComponent("evidence/koofr-pane-copy.json"),
            options: .withoutOverwriting)
        await sourceSession.disconnect()
        await targetSession.disconnect()
    }

    static func runPaneMove(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.viewIfLoaded?.window, let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Missing the generated Koofr Move workspace")
        }
        let wire = Wire(copies: ["Upload.txt": Wire.upload, "Blank.txt": Data()], movesToFolder: true)
        func connect() throws -> KoofrRESTSession {
            try KoofrRESTSession(email: Wire.email, appPassword: Wire.password, permittingFileMove: true,
                generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        }
        let sourceSession = try connect(), targetSession = try connect()
        let source = KoofrAPITabController(session: sourceSession, root: try await sourceSession.openRoot())
        let target = KoofrAPITabController(session: targetSession, root: try await targetSession.openRoot())
        let state = root.appendingPathComponent("koofr-pane-move-history", isDirectory: true)
        source.copyHistoryDirectoryForVerification = state
        target.copyHistoryDirectoryForVerification = state
        try UIVerification.require(browser.installKoofrAPITab(source, nickname: "Source"), "Open the source Koofr folder")
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(root)), "Split the generated workspace")
        let peer = workspace.activeBrowser
        try await UIVerification.waitUntil("Open the receiving pane") { peer !== browser && !peer.isLoading && peer.orderingTask == nil }
        try UIVerification.require(peer.installKoofrAPITab(target, nickname: "Receiver"), "Open the receiving Koofr root")

        func selectSource() throws {
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            source.listing.selectSourceIndex(try requireRenameIndex("Upload.txt", in: source))
        }
        try selectSource()
        try UIVerification.require(!source.canMoveToKoofrPane, "The current folder was offered as its own destination")
        workspace.activate(peer, focus: false)
        target.listing.selectSourceIndex(try requireRenameIndex(Wire.childName, in: target))
        peer.openSelection(nil)
        try await UIVerification.waitUntil("Open the checked receiving Koofr folder") {
            !target.isLoading && target.page?.folderNames == [Wire.childName]
        }
        try selectSource()

        let action = #selector(BrowserViewController.moveKoofrToKoofrPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else {
            throw UIVerification.Failure(message: "Missing the Koofr pane Move command")
        }
        func controls() -> [NSView] { window.attachedSheet?.contentView.map(UIVerification.viewTree(from:)) ?? [] }
        func button(_ title: String) -> NSButton? { controls().compactMap { $0 as? NSButton }.first { $0.title == title } }
        func showReview() async throws {
            try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open the native Koofr Move review")
            try await UIVerification.waitUntil("Show the Koofr Move controls") { button("Move File")?.isEnabled == true }
            try UIVerification.require(controls().compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains(Wire.childName) },
                "The Move review hid its destination folder")
        }

        let before = await wire.receipt.requests
        try await showReview()
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the Koofr Move") { !source.isLoading && window.attachedSheet == nil }
        try UIVerification.require(await wire.receipt.requests == before, "Cancelling Move contacted Koofr")

        try await showReview()
        let oldTargetPage = target.page?.id
        target.refresh()
        try await UIVerification.waitUntil("Replace the receiving listing during review") {
            !target.isLoading && target.page.map { $0.id != oldTargetPage } == true
        }
        let afterRefresh = await wire.receipt.requests
        button("Move File")?.performClick(nil)
        try await UIVerification.waitUntil("Refuse the stale receiving page") { !source.isLoading && window.attachedSheet == nil }
        try UIVerification.require(await wire.receipt.requests == afterRefresh, "A retired destination triggered Koofr traffic")

        try await showReview()
        button("Move File")?.performClick(nil)
        try await UIVerification.waitUntil("Verify the move and refresh both panes") {
            !source.isLoading && !target.isLoading && source.page?.showsName("Upload.txt") == false
                && target.page?.showsName("Upload.txt") == true
        }
        let after = await wire.receipt
        try UIVerification.require(after.moves == 1 && after.renames == 0 && after.copyReadbacks == 2 && after.copyPosts == 0
            && !after.unexpected && source.page?.showsName("Blank.txt") == true && !source.hasFileCopyActivity && !target.hasFileCopyActivity
            && source.notice == "Moved “Upload.txt” to the other Koofr pane.", "Koofr did not settle one exact pane Move")
        let report = ["sameFolderWithheld": true, "cancelledWithoutRequest": true, "staleVisitRefused": true, "verifiedMove": true]
        try JSONSerialization.data(withJSONObject: report).write(to: root.appendingPathComponent("evidence/koofr-pane-move.json"),
            options: .withoutOverwriting)
        await sourceSession.disconnect()
        await targetSession.disconnect()
    }

    static func runFileRename(in browser: BrowserViewController, root: URL, insideFolder: Bool = false) async throws {
        guard browser.isVerificationSession, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated Koofr rename window")
        }
        let wire = Wire(copies: ["Upload.txt": Wire.upload, "Blank.txt": Data()], renamesInFolder: insideFolder)
        let session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password, permittingFileRename: true,
            permittingFileRenameInFolders: insideFolder,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        let page = try await session.openRoot()
        let owner = KoofrAPITabController(session: session, root: page, savedShortcut: nil)
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("state")
        try UIVerification.require(browser.installKoofrAPITab(owner, nickname: nil), "Open the generated Koofr root")
        let previous = browser.isControlledVerification ? nil : NSWorkspace.shared.frontmostApplication
        defer { if NSApp.isActive { previous?.activate(options: []) } }
        if !browser.isControlledVerification {
            window.center()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await UIVerification.waitUntil("Focus the generated Koofr rename window") { window.isKeyWindow }
        }
        if insideFolder {
            owner.listing.selectSourceIndex(try requireRenameIndex(Wire.childName, in: owner))
            browser.openSelection(nil)
            try await UIVerification.waitUntil("Open the checked Koofr rename folder") {
                !owner.isLoading && owner.page?.folderNames == [Wire.childName]
            }
        }
        browser.focusBrowserContent()
        let index = try requireRenameIndex("Upload.txt", in: owner)
        owner.listing.selectSourceIndex(index)

        let action = #selector(BrowserViewController.renameSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command) else {
            throw UIVerification.Failure(message: "The checked Koofr file didn’t offer Rename")
        }
        func sheetControls() -> [NSView] {
            window.attachedSheet?.contentView.map { UIVerification.viewTree(from: $0) } ?? []
        }
        func button(_ title: String) -> NSButton? {
            sheetControls().compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open the Koofr Rename sheet")
        try await UIVerification.waitUntil("Show the Koofr Rename sheet") { button("Cancel") != nil }
        if insideFolder {
            try UIVerification.require(sheetControls().compactMap { $0 as? NSTextField }
                .contains { $0.stringValue == "Choose an unused name in “\(Wire.childName)”." },
                "The Rename sheet did not show the checked folder")
        }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel Rename without touching Koofr") { !owner.isLoading && window.attachedSheet == nil }
        let cancelled = await wire.receipt
        try UIVerification.require(cancelled.renames == 0 && cancelled.copyReadbacks == 0, "Cancel accessed the checked file")

        if !browser.isControlledVerification { window.makeKey() }
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Reopen the Koofr Rename sheet")
        try await UIVerification.waitUntil("Show the Koofr filename field") { button("Rename") != nil }
        guard let field = sheetControls().compactMap({ $0 as? NSTextField }).first(where: \.isEditable),
              let confirm = button("Rename") else { throw UIVerification.Failure(message: "Missing the Koofr Rename controls") }
        func enter(_ name: String) {
            field.currentEditor()?.string = name
            field.stringValue = name
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        enter("blank.txt")
        try UIVerification.require(!confirm.isEnabled, "An occupied name appeared admissible in the Rename sheet")
        enter(Wire.renamedName)
        try UIVerification.require(confirm.isEnabled, "The unused Koofr name was refused")
        confirm.performClick(nil)
        try await UIVerification.waitUntil("Verify the new Koofr name and refresh the listing") {
            !owner.isLoading && owner.page?.items.contains { $0.name == Wire.renamedName } == true
        }
        let finished = await wire.receipt
        try UIVerification.require(finished.renames == 1 && finished.copyReadbacks == 2
            && !finished.unexpected && owner.page?.showsName("Upload.txt") == false && owner.page?.showsName("Blank.txt") == true
            && owner.page?.folderNames == (insideFolder ? [Wire.childName] : [])
            && owner.notice == "Renamed “\(Wire.renamedName)” in Koofr." && !owner.hasFileCopyActivity,
            "The generated rename didn’t settle one checked request")
        let record = ["cancelledWithoutRequest": true, "occupiedNameDisabled": true, "verifiedRename": true, "insideFolder": insideFolder]
        try JSONSerialization.data(withJSONObject: record).write(to: root.appendingPathComponent("evidence/koofr-file-rename.json"),
            options: .withoutOverwriting)
        await session.disconnect()
    }

    private static func requireRenameIndex(_ name: String, in owner: KoofrAPITabController) throws -> Int {
        guard let index = owner.page?.items.firstIndex(where: { $0.name == name }) else {
            throw UIVerification.Failure(message: "Missing the generated Koofr file to rename")
        }
        return index
    }

    static func runOriginalSave(in browser: BrowserViewController, root: URL, insideFolder: Bool = false) async throws {
        guard browser.isVerificationSession, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated Koofr browser window")
        }
        let independent = !insideFolder && ProcessInfo.processInfo.environment["MAC_EXPLORER_KOOFR_INDEPENDENT_DRAFTS_ONLY"] == "1"
        var files = ["Upload.txt": Wire.upload]
        if independent { files[Wire.secondDraftName] = Wire.secondDraftOriginal }
        let wire = Wire(copies: files, originalInFolder: insideFolder, independentOriginals: independent)
        let session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password, permittingOriginalTextSave: !insideFolder,
            permittingOriginalTextSaveInFolders: insideFolder,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        let page = try await session.openRoot()
        let owner = KoofrAPITabController(session: session, root: page, savedShortcut: nil)
        try UIVerification.require(browser.installKoofrAPITab(owner, nickname: nil), "Open the checked Koofr root")
        let previous = browser.isControlledVerification ? nil : NSWorkspace.shared.frontmostApplication
        defer {
            if NSApp.isActive { previous?.activate(options: []) }
        }
        if !browser.isControlledVerification {
            window.center()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await UIVerification.waitUntil("Focus the generated Koofr browser") { window.isKeyWindow }
        }
        let folderNames = insideFolder ? [Wire.childName] : []
        if insideFolder {
            try UIVerification.require(page.items.first?.name == Wire.childName && !page.canOfferOriginalTextSave,
                "Folder text consent also granted root edits")
            browser.focusBrowserContent()
            owner.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await UIVerification.waitUntil("Open the checked Koofr folder") { owner.page?.folderNames == folderNames }
        }
        if independent {
            try await verifyIndependentOriginalEditors(in: browser, owner: owner, window: window, root: root, wire: wire)
        } else {
            try await verifyOriginalEditor(in: browser, window: window, root: root, wire: wire,
                requiresKeyWindow: true, folderNames: folderNames)
        }
        await session.disconnect()
    }

    static func run(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated Koofr browser window")
        }
        let native = CloudConnectionChooser.Route.koofrAPI
        let dav = CloudConnectionChooser.Route.webDAV(.koofr)
        let catalog = NetworkConnectionWizard.available(in: browser)
        try UIVerification.require(ApplicationKoofrAPI.available && catalog.contains(.cloud(native))
            && catalog.contains(.cloud(dav)) && native.title != dav.title,
            "The catalog lost the separate native and DAV Koofr routes")

        let wire = Wire()
        let app = ApplicationKoofrAPI.shared
        let generatedSession = Mutex<KoofrRESTSession?>(nil)
        let originID = browser.activeID
        app.generatedVault = .init(backend: GeneratedCloudLoginKeychain())
        app.generatedSession = { email, password, allowNewFiles, allowNewFolders, allowNewFilesInFolders, allowFileCopiesInFolders, allowOriginalTextSave,
                                 allowFolderTextSave, allowFileRename, allowRenameInFolders, allowFileMove in
            guard email == Wire.email, password == Wire.password else { throw KoofrRESTFailure.invalidGrant }
            let session = try KoofrRESTSession(email: email, appPassword: password, permittingNewFiles: allowNewFiles,
                permittingNewFolders: allowNewFolders, permittingNewFilesInFolders: allowNewFilesInFolders,
                permittingFileCopiesInFolders: allowFileCopiesInFolders,
                permittingOriginalTextSave: allowOriginalTextSave, permittingOriginalTextSaveInFolders: allowFolderTextSave,
                permittingFileRename: allowFileRename, permittingFileRenameInFolders: allowRenameInFolders,
                permittingFileMove: allowFileMove,
                generatedDownloadRequest: { request, limit in
                try await wire.send(request, limit: limit)
            })
            generatedSession.withLock { $0 = session }
            return session
        }
        defer {
            app.resetGeneratedShortcuts()
            app.generatedVault = nil
            app.generatedSession = nil
        }

        func control<Control: NSView>(_ type: Control.Type, matching predicate: (Control) -> Bool) -> Control? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? Control }.first(where: predicate)
        }
        func button(_ title: String) -> NSButton? {
            control(NSButton.self) { $0.title == title }
        }
        func showSignIn() throws {
            try UIVerification.require(native.open(from: browser), "The generated Koofr connection form was refused")
        }

        var installedID: UUID?
        do {
            try showSignIn()
            try await UIVerification.waitUntil("Show the secure Koofr form") { button("Connect") != nil }
            let secure = control(NSSecureTextField.self) { $0.identifier?.rawValue == "koofr-api-password" }
            let remember = control(NSButton.self) { $0.identifier?.rawValue == "koofr-api-remember" }
            let rename = control(NSButton.self) { $0.identifier?.rawValue == "koofr-api-file-rename" }
            let move = control(NSButton.self) { $0.identifier?.rawValue == "koofr-api-file-move" }
            try UIVerification.require(secure != nil && button("Connect")?.isEnabled == false
                && remember?.state == .off && rename?.state == .off && move?.state == .off,
                "Koofr did not require a masked password or made optional access automatic")
            button("Cancel")?.performClick(nil)
            try await UIVerification.waitUntil("Cancel Koofr before making any requests") {
                window.attachedSheet == nil && !app.hasManagedSession
            }
            let before = await wire.receipt
            try UIVerification.require(before.requests == 0 && browser.activeID == originID, "Cancel opened or changed a Koofr tab")

            try showSignIn()
            try await UIVerification.waitUntil("Reopen the secure Koofr form") { button("Connect") != nil }
            guard let email = control(NSTextField.self, matching: { $0.identifier?.rawValue == "koofr-api-email" }),
                  let password = control(NSSecureTextField.self, matching: { $0.identifier?.rawValue == "koofr-api-password" }) else {
                throw UIVerification.Failure(message: "Missing the Koofr sign-in fields")
            }
            email.stringValue = Wire.email
            password.stringValue = Wire.password
            password.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: password))
            try UIVerification.require(button("Connect")?.isEnabled == true, "The generated Koofr sign-in was not ready")
            button("Connect")?.performClick(nil)
            try await UIVerification.waitUntil("Read the checked Koofr root") {
                browser.currentKoofrAPITab?.page?.items.first?.name == Wire.childName
            }
            guard let owner = browser.currentKoofrAPITab else {
                throw UIVerification.Failure(message: "Missing the checked Koofr tab")
            }
            installedID = browser.activeID
            browser.updateConnectionStatusIndicator()
            let expectedStorage = BrowserStorageUsage(used: 768 << 20, limit: 3072 << 20, title: "Approximate Koofr storage")
            try UIVerification.require(password.stringValue.isEmpty
                && browser.breadcrumbLocations == [.koofrAPI(owner.root)]
                && browser.cloudStorageLocationRows.contains(where: { $0.location == .koofrAPI(owner.root) })
                && browser.statusContext.stringValue.contains(Wire.email)
                && app.shortcuts(in: browser).isEmpty, "Koofr lost its root, checked account or transient secret boundary")
            try UIVerification.require(browser.statusStorage.usage == expectedStorage
                && browser.statusContextButton.title == "Refresh", "Koofr did not show the checked primary storage in its context")

            owner.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await UIVerification.waitUntil("Read the exact selected Koofr directory") {
                owner.page?.folderNames == [Wire.childName] && owner.page?.items.first?.name == "Notes.txt"
            }
            try UIVerification.require(browser.breadcrumbLocations.count == 2 && browser.activeFileView === owner.table,
                "The selected directory did not use the normal browser view and breadcrumbs")
            try UIVerification.require(browser.statusStorage.usage == expectedStorage, "Koofr lost primary storage in a child folder")
            browser.setRemoteLoadedQuery("Missing")
            try UIVerification.require(owner.table.numberOfRows == 0, "Koofr did not filter its loaded names")
            browser.setRemoteLoadedQuery("")
            owner.listing.selectSourceIndex(0)
            let denied = [
                #selector(BrowserViewController.openSelection(_:)), #selector(BrowserViewController.showQuickLook(_:)),
                #selector(BrowserViewController.createFolder(_:)), #selector(BrowserViewController.renameSelection(_:)),
                #selector(BrowserViewController.trashSelection(_:)),
                #selector(BrowserViewController.createTextFile(_:)), #selector(BrowserViewController.pasteFileURLs(_:))
            ]
            try UIVerification.require(denied.allSatisfy { !browser.commandEnabled($0) }
                && owner.listing.fileDragWriter?(owner.table.selectedRow) == nil
                && !owner.canReceiveLocalFile && owner.listing.targetedFileDrop == nil,
                "The Koofr read-only row advertised a write or had a drag destination before a local pane was opened")

            browser.goBack(nil)
            try await UIVerification.waitUntil("Recheck the Koofr root on Back") { owner.page?.folderNames.isEmpty == true }
            browser.goForward(nil)
            try await UIVerification.waitUntil("Recheck the Koofr folder on Forward") { owner.page?.folderNames == [Wire.childName] }
            let rechecked = await wire.receipt
            try UIVerification.require(rechecked.rootReads == 2 && rechecked.childReads == 2 && !rechecked.unexpected,
                "History failed to recheck the exact Koofr locations")

            try await verifyDownload(in: browser, owner: owner, window: window, root: root, wire: wire)
            try await verifyNestedDraft(in: browser, owner: owner, window: window, root: root, wire: wire)

            let previousPage = owner.page?.id
            await wire.omitStorageOnNextMountDetail()
            browser.refresh(nil)
            try await UIVerification.waitUntil("Hide Koofr storage when refresh does not report it") {
                !owner.isLoading && owner.page?.id != previousPage && owner.page?.items.first?.name == "Notes.txt"
                    && browser.statusStorage.usage == nil
            }

            let paused = Pause()
            await wire.pauseNextChild {
                await MainActor.run { paused.entered = true }
            }
            browser.refresh(nil)
            try await UIVerification.waitUntil("Reach the generated Koofr refresh") {
                paused.entered && owner.isLoading && browser.statusContextButton.title == "Stop"
            }
            browser.selectTab(originID)
            try await UIVerification.waitUntil("Drain Koofr when its tab loses the visit") {
                !owner.isLoading && browser.activeID == originID && browser.currentKoofrAPITab == nil
                    && browser.statusStorage.usage == nil
            }
            guard let installedID else { throw UIVerification.Failure(message: "Missing the installed Koofr tab ID") }
            browser.closeTab(id: installedID)
            await app.closeAndDrain()
            try UIVerification.require(!app.hasManagedSession
                && !browser.cloudStorageLocationRows.contains(where: { $0.location == .koofrAPI(owner.root) }),
                "Close did not retire the Koofr connection and its live shortcut")

            try await verifyRootCopies(in: browser, window: window, root: root, wire: wire) {
                generatedSession.withLock { $0 }
            }
            await app.closeAndDrain()
            try await verifySavedConnection(in: browser, window: window, root: root, wire: wire)
            await app.closeAndDrain()
            try await verifyFolderDownload(in: browser, window: window, root: root)
            try await verifyLargeDownload(in: browser, window: window, root: root)
        } catch {
            if let installedID { browser.closeTab(id: installedID) }
            await app.closeAndDrain()
            throw error
        }
    }

    private static func verifyLargeDownload(in browser: BrowserViewController, window: NSWindow, root: URL) async throws {
        let readback = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        let wire = Wire(largeDownloadReadback: readback)
        let session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        let owner = KoofrAPITabController(session: session, root: try await session.openRoot())
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("koofr-large-download-state", isDirectory: true)
        let output = root.appendingPathComponent("Generated Koofr Stream.txt")
        owner.downloadDestinationForVerification = { output }
        let journal = root.appendingPathComponent("koofr-large-download-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = previous }
        guard browser.installKoofrAPITab(owner, nickname: nil) else {
            throw UIVerification.Failure(message: "Open the Koofr streaming test tab")
        }
        let tab = browser.activeID
        defer { browser.closeTab(id: tab) }
        window.makeKey()
        browser.focusBrowserContent()
        try await UIVerification.waitUntil("Show the checked Koofr streaming test root") {
            !owner.isLoading && owner.page?.items.first?.name == Wire.childName
        }
        owner.listing.selectSourceIndex(0)
        owner.activateSelection()
        try await UIVerification.waitUntil("Open the checked Koofr streaming test folder") { owner.page?.folderNames == [Wire.childName] }
        owner.listing.selectSourceIndex(0)
        let action = #selector(BrowserViewController.downloadKoofrSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), !owner.canEditLocalCopy,
              NSApp.sendAction(action, to: browser, from: command) else {
            throw UIVerification.Failure(message: "The large Koofr file did not offer the native Download")
        }
        let count = Wire.largeDocument.count
        do {
            try await UIVerification.waitUntil("Show verified Koofr byte progress while the source is rechecked") {
                owner.transferProgress == .init(completed: count, total: count) && browser.statusContextButton.title == "Stop"
                    && owner.busyCaption == "Verifying the Koofr download…" && !browser.statusContextProgress.isHidden
            }
        } catch { await readback.release(); throw error }
        await readback.release()
        try await UIVerification.waitUntil("Publish the marked Koofr stream") {
            owner.notice == "Downloaded a checked copy from Koofr." && !owner.isLoading && owner.transferProgress == nil
        }
        let matched = try await Task.detached {
            try Data(contentsOf: output) == Wire.largeDocument
                && output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        }.value
        let receipt = await wire.receipt
        let records = try await engine.inspectExistingHistory().records.filter(\.canUndo)
        guard let record = records.first else { throw UIVerification.Failure(message: "Missing the streamed Koofr Undo record") }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: record.id)
        try UIVerification.require(matched && records.count == 1 && receipt.contentReads == 1 && receipt.fileInfoReads == 2
            && !receipt.unexpected && undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "The Koofr stream did not produce exactly one marked and undoable copy")
        try JSONSerialization.data(withJSONObject: ["verifiedBytes": count, "coldUndo": true, "byteProgress": true])
            .write(to: root.appendingPathComponent("evidence/koofr-large-download.json"), options: .withoutOverwriting)
    }

    private static func verifyFolderDownload(in browser: BrowserViewController, window: NSWindow, root: URL) async throws {
        guard let workspace = browser.workspace else { throw UIVerification.Failure(message: "Missing the Koofr workspace") }
        let wire = Wire(folderDownload: true)
        let session = try KoofrRESTSession(email: Wire.email, appPassword: Wire.password,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        let owner = KoofrAPITabController(session: session, root: try await session.openRoot())
        let directory = root.appendingPathComponent("Koofr Folder Receiver", isDirectory: true)
        let journal = root.appendingPathComponent("koofr-folder-download-history", isDirectory: true)
        try await Task.detached { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }.value
        let engine = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = previous }
        guard browser.installKoofrAPITab(owner, nickname: nil) else { throw UIVerification.Failure(message: "Install the Koofr folder source") }
        let tab = browser.activeID
        defer { browser.closeTab(id: tab) }
        try await UIVerification.waitUntil("Show the Koofr folder at the current mount") { owner.page?.items.first?.name == Wire.childName }
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(directory)), "Open a local Koofr receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = engine
        defer { peer.closeTab(id: peer.activeID); workspace.activate(browser, focus: false) }
        try await UIVerification.waitUntil("Show the checked local Koofr receiving directory") { !peer.isLoading && peer.location.directoryURL == directory }
        workspace.activate(browser, focus: false)
        window.makeKey()
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(0)
        let copy = #selector(BrowserViewController.copyToOtherPane(_:)), download = #selector(BrowserViewController.downloadKoofrFolderSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(copy, in: menu), let save = BrowserMenus.commandItem(download, in: menu) else {
            throw UIVerification.Failure(message: "Missing the native Koofr folder actions")
        }
        try UIVerification.require(command.title == "Copy Folder to Local Pane…" && browser.validateMenuItem(command)
            && browser.validateMenuItem(save) && owner.table.contextMenuProvider?()?.item(withTitle: "Download Folder from Koofr…") != nil,
            "The selected Koofr folder did not expose both local actions")
        func button(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(NSApp.sendAction(copy, to: browser, from: command), "Start the Koofr folder review")
        try await UIVerification.waitUntil("Show the native Koofr folder review") { button("Copy Folder") != nil }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Retire the cancelled Koofr review") { owner.canDownloadFolder && !owner.isLoading }
        let declined = await wire.receipt
        try UIVerification.require(declined.contentReads == 0, "Cancelling the Koofr folder review downloaded a body")
        try UIVerification.require(NSApp.sendAction(copy, to: browser, from: command), "Reopen the reviewed Koofr folder copy")
        try await UIVerification.waitUntil("Confirm the checked Koofr folder copy") { button("Copy Folder") != nil }
        let release = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        await wire.holdFirstFolderBody(until: release)
        button("Copy Folder")?.performClick(nil)
        do {
            try await UIVerification.waitUntil("Show checked Koofr folder progress and Stop") {
                owner.transferProgress == .init(completed: 0, total: 2) && browser.statusContextButton.title == "Stop"
                    && !browser.statusContextProgress.isHidden
            }
        } catch { await release.release(); throw error }
        await release.release()
        try await UIVerification.waitUntil("Finish the verified Koofr folder copy") {
            owner.notice == "Copied the folder to the local pane." && !owner.isLoading && owner.transferProgress == nil
        }
        let output = directory.appendingPathComponent(Wire.childName, isDirectory: true)
        let nested = output.appendingPathComponent("Nested", isDirectory: true)
        let first = output.appendingPathComponent("Notes.txt"), second = nested.appendingPathComponent("Second.bin")
        let verified = try await Task.detached {
            try Data(contentsOf: first) == Wire.document && Data(contentsOf: second) == Wire.folderMember
                && [output, first, nested, second].allSatisfy {
                    try $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
                }
        }.value
        let received = await wire.receipt
        let history = try await engine.inspectExistingHistory().records.filter(\.canUndo)
        try UIVerification.require(verified && received.contentReads == 2 && !received.unexpected && history.count == 1,
            "Koofr did not produce one complete marked and undoable folder")
        guard let record = history.first else { throw UIVerification.Failure(message: "Missing the Koofr folder history") }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: record.id)
        let after = await wire.receipt
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && after.requests == received.requests, "Cold Undo did not stay local to the Koofr folder output")
        try JSONSerialization.data(withJSONObject: ["verifiedFiles": received.contentReads, "coldUndo": true, "cancelledReview": true])
            .write(to: root.appendingPathComponent("evidence/koofr-folder-download.json"), options: .withoutOverwriting)
    }

    private static func verifyRootCopies(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire,
                                         currentSession: () -> KoofrRESTSession?) async throws {
        try UIVerification.require(CloudConnectionChooser.Route.koofrAPI.open(from: browser), "Open Koofr to enable new files")
        try await UIVerification.waitUntil("Show the Koofr write consent") { window.attachedSheet != nil }
        guard let content = window.attachedSheet?.contentView else { throw UIVerification.Failure(message: "Missing Koofr sign-in") }
        let views = UIVerification.viewTree(from: content)
        let fields = views.compactMap { $0 as? NSTextField }
        let controls = views.compactMap { $0 as? NSButton }
        guard let email = fields.first(where: { $0.identifier?.rawValue == "koofr-api-email" }),
              let password = fields.first(where: { $0.identifier?.rawValue == "koofr-api-password" }),
              let nickname = fields.first(where: { $0.identifier?.rawValue == "koofr-api-nickname" }),
              let approval = controls.first(where: { $0.identifier?.rawValue == "koofr-api-new-files" }),
              let nestedApproval = controls.first(where: { $0.identifier?.rawValue == "koofr-api-new-files-in-folders" }),
              let originalApproval = controls.first(where: { $0.identifier?.rawValue == "koofr-api-original-text-save" }),
              let folderSaveApproval = controls.first(where: { $0.identifier?.rawValue == "koofr-api-folder-original-text-save" }),
              let remember = controls.first(where: { $0.identifier?.rawValue == "koofr-api-remember" }),
              let connect = controls.first(where: { $0.title == "Connect" }) else {
            throw UIVerification.Failure(message: "Missing the Koofr write-consent fields")
        }
        try UIVerification.require(approval.state == .off && nestedApproval.state == .off && originalApproval.state == .off
            && folderSaveApproval.state == .off
            && remember.state == .off,
            "Koofr enabled creation or remembering without consent")
        approval.state = .on
        nestedApproval.state = .on
        originalApproval.state = .on
        remember.state = .on
        nickname.stringValue = "Generated Studio Koofr"
        email.stringValue = Wire.email
        password.stringValue = Wire.password
        password.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: password))
        connect.performClick(nil)
        try await UIVerification.waitUntil("Read the writable Koofr root") { browser.currentKoofrAPITab?.page?.canOfferFileCopies == true }
        guard let owner = browser.currentKoofrAPITab else { throw UIVerification.Failure(message: "Missing the writable Koofr tab") }
        let tab = browser.activeID
        let currentPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = currentPrompt; browser.closeTab(id: tab) }
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("koofr-copy-history", isDirectory: true)
        let create = #selector(BrowserViewController.createTextFile(_:)), upload = #selector(BrowserViewController.uploadKoofrFile(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let newFile = BrowserMenus.commandItem(create, in: menu), let uploadItem = BrowserMenus.commandItem(upload, in: menu) else {
            throw UIVerification.Failure(message: "Missing a Koofr file command")
        }
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(browser.validateMenuItem(newFile) && NSApp.sendAction(create, to: browser, from: newFile),
            "Start the Koofr new-file review")
        try await UIVerification.waitUntil("Cancel the Koofr file name") { !owner.isLoading }
        let before = await wire.receipt
        try UIVerification.require(before.copyPosts == 0, "A cancelled Koofr name sent data")

        browser.operationNamePrompt = { _, _ in "Blank.txt" }
        try UIVerification.require(NSApp.sendAction(create, to: browser, from: newFile), "Create the reviewed Koofr file")
        try await UIVerification.waitUntil("Verify the empty Koofr file in the listing") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Blank.txt" && $0.byteCount == 0 }) == true
        }
        let local = root.appendingPathComponent("Generated Koofr Upload.txt")
        try await Task.detached { try Wire.upload.write(to: local, options: .withoutOverwriting) }.value
        owner.uploadSourceForVerification = { local }
        browser.operationNamePrompt = { _, _ in "Upload.txt" }
        try UIVerification.require(browser.validateMenuItem(uploadItem) && NSApp.sendAction(upload, to: browser, from: uploadItem),
            "Upload the reviewed local file to Koofr")
        try await UIVerification.waitUntil("Verify the uploaded Koofr file in the listing") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Upload.txt" && $0.byteCount == Int64(Wire.upload.count) }) == true
        }
        let checked = await wire.receipt
        try UIVerification.require(checked.copyPosts == 2 && checked.copyReadbacks == 2 && !checked.unexpected,
            "Each Koofr result required one POST and independent readback")
        guard let session = currentSession() else { throw UIVerification.Failure(message: "Missing the generated writable Koofr session") }
        try await verifyEditorDraft(in: browser, owner: owner, window: window, root: root, wire: wire, session: session)
        let newFolder = #selector(BrowserViewController.createFolder(_:))
        guard let folderItem = BrowserMenus.commandItem(newFolder, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the Koofr New Folder command")
        }
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(owner.page?.canOfferFolderCreation == true && browser.validateMenuItem(folderItem)
            && NSApp.sendAction(newFolder, to: browser, from: folderItem), "Open the reviewed Koofr folder command")
        try await UIVerification.waitUntil("Cancel the Koofr folder name") { !owner.isLoading }
        let cancelledFolder = await wire.receipt
        try UIVerification.require(cancelledFolder.folderPosts == 0, "Cancel sent a Koofr folder request")
        browser.operationNamePrompt = { _, _ in Wire.newFolderName }
        try UIVerification.require(NSApp.sendAction(newFolder, to: browser, from: folderItem), "Create the reviewed Koofr folder")
        try await UIVerification.waitUntil("Show the checked empty Koofr folder") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == Wire.newFolderName && $0.isFolder }) == true
        }
        let checkedFolder = await wire.receipt
        try UIVerification.require(checkedFolder.folderPosts == 1 && checkedFolder.newFolderReads == 1,
            "The Koofr folder did not use one checked creation and an independent child listing")
        try await verifyIncomingLocalCopy(in: browser, owner: owner, window: window, root: root, input: local, wire: wire)
        guard let dropIndex = owner.page?.items.firstIndex(where: { $0.name == "Upload.txt" }) else {
            throw UIVerification.Failure(message: "Missing the selected Koofr file for pane Copy")
        }
        try await OperationAccessRecoveryVerification.verifySingleCloudFileDrop(in: browser, listing: owner.listing,
            source: owner.localFileDrag, root: root, provider: "Koofr", sourceIndex: dropIndex, name: "Upload.txt",
            bytes: Wire.upload, readCount: { await wire.receipt.copyReadbacks }, settled: { !owner.isLoading }, status: { owner.notice })
        try await verifyDuplicate(in: browser, owner: owner, window: window, wire: wire)
    }

    private static func verifyDuplicate(in browser: BrowserViewController, owner: KoofrAPITabController,
                                        window: NSWindow, wire: Wire) async throws {
        browser.workspace?.activate(browser, focus: false)
        window.makeKey()
        browser.focusBrowserContent()
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "Upload.txt" }) else {
            throw UIVerification.Failure(message: "Missing the original Koofr file for Duplicate")
        }
        owner.listing.selectSourceIndex(index)
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), item.title == "Duplicate…",
              owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil else {
            throw UIVerification.Failure(message: "Missing the Koofr Duplicate menu item")
        }
        let before = await wire.receipt
        for proposal in [nil, "Blank.txt"] as [String?] {
            browser.operationNamePrompt = { _, _ in proposal }
            try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Dispatch a reviewed Koofr Duplicate")
            try await UIVerification.waitUntil("Settle the cancelled or occupied Duplicate") { owner.canDuplicateFile }
            let settled = await wire.receipt
            try UIVerification.require(settled.copyPosts == before.copyPosts && settled.copyReadbacks == before.copyReadbacks,
                "Cancel or an occupied name reached a provider body")
        }
        browser.operationNamePrompt = { _, _ in Wire.duplicateName }
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Submit a checked Koofr Duplicate")
        try await UIVerification.waitUntil("Settle the Koofr Duplicate") { !owner.isLoading }
        let (after, dataMatches) = await (wire.receipt, wire.hasExactDuplicate)
        try UIVerification.require(owner.page?.items.contains { $0.name == Wire.duplicateName } == true
            && dataMatches && after.copyPosts == before.copyPosts + 1 && after.copyReadbacks == before.copyReadbacks + 3,
            "Koofr Duplicate did not retain the original and verify one new copy: \(owner.notice ?? "no result")")
    }

    private static func verifyIncomingLocalCopy(in browser: BrowserViewController, owner: KoofrAPITabController,
        window: NSWindow, root: URL, input: URL, wire: Wire) async throws {
        let original = await wire.receipt
        let board = NSPasteboard.withUniqueName()
        let oldBoard = browser.transferPasteboard
        let oldPrompt = browser.operationNamePrompt
        browser.transferPasteboard = board
        defer {
            browser.transferPasteboard = oldBoard
            browser.operationNamePrompt = oldPrompt
            board.releaseGlobally()
        }
        try UIVerification.require(BrowserClipboard.write(nil, urls: [input], to: board), "Write the generated Koofr clipboard")
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        let item = BrowserMenus.item("Paste", paste, target: browser)
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(paste, to: browser, from: item),
            "Open the native Koofr Paste review")
        try await UIVerification.waitUntil("Cancel the Koofr Paste") { !owner.isLoading }
        browser.operationNamePrompt = { _, _ in
            _ = BrowserClipboard.write(nil, urls: [input], to: board)
            return "Changed.txt"
        }
        try UIVerification.require(NSApp.sendAction(paste, to: browser, from: item), "Open a second generated Koofr Paste")
        try await UIVerification.waitUntil("Refuse the changed Koofr clipboard") {
            !owner.isLoading && owner.notice == BrowserLocalCopyOffer.changedMessage
        }
        let preflight = await wire.receipt
        try UIVerification.require(preflight.copyPosts == original.copyPosts, "Cancel or changed clipboard reached the Koofr writer")

        let move = FixtureDraggingInfo(board: board, source: nil, sequence: 950, allowed: .move)
        let copy = FixtureDraggingInfo(board: board, source: nil, sequence: 951, allowed: .copy)
        let listing = owner.listing, table = owner.table
        browser.operationNamePrompt = { _, _ in "Dropped.txt" }
        try UIVerification.require(listing.tableView(table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty
            && listing.tableView(table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
            && listing.tableView(table, acceptDrop: copy, row: -1, dropOperation: .on)
            && !listing.tableView(table, acceptDrop: copy, row: -1, dropOperation: .on),
            "A Koofr local drop offered Move or replay")
        try await UIVerification.waitUntil("Verify the Koofr drop") {
            !owner.isLoading && owner.page?.items.contains { $0.name == "Dropped.txt" } == true
        }

        guard let workspace = browser.workspace else { throw UIVerification.Failure(message: "Missing Koofr split workspace") }
        let directory = root.appendingPathComponent("Koofr Pane Source", isDirectory: true)
        let chosen = directory.appendingPathComponent("Pane.txt")
        let batch = Wire.groupNames.map { directory.appendingPathComponent($0) }
        try await Task.detached {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Wire.largeUpload.write(to: chosen, options: .withoutOverwriting)
            for file in batch { try Wire.upload.write(to: file, options: .withoutOverwriting) }
        }.value
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(directory)),
            "Open a local source pane beside Koofr")
        let source = workspace.activeBrowser
        source.permitsBackgroundVerification = true
        defer {
            source.closeTab(id: source.activeID)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("List the generated local pane files") {
            !source.isLoading && ([chosen] + batch).allSatisfy { source.rowsByURL[$0] != nil }
        }
        source.renderFilePresentation(selection: Set(batch))
        try UIVerification.require(!CloudLocalPaneUpload.available(from: source, in: window, itemCount: 2).isEmpty
            && CloudLocalPaneUpload.available(from: source, in: window, itemCount: CloudUploadGroupReport.maximumFiles + 1).isEmpty,
            "Admit the checked Koofr batch within its file limit")
        source.renderFilePresentation(selection: [chosen])
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: source)) else {
            throw UIVerification.Failure(message: "Missing the native Copy to Other Pane command")
        }
        let clipboardBefore = source.transferPasteboard.changeCount
        browser.operationNamePrompt = { title, suggestion in
            title == "Upload File to Koofr" && suggestion == "Pane.txt" ? suggestion : nil
        }
        let heldUpload = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        var acceptedUpload = false
        await wire.holdUploadReply(for: "Pane.txt", until: heldUpload) { acceptedUpload = true }
        try UIVerification.require(source.validateMenuItem(command) && NSApp.sendAction(action, to: source, from: command),
            "Send the checked local file to the Koofr pane")
        try await UIVerification.waitUntil("Hold the accepted Koofr upload at its reply") { acceptedUpload && owner.isLoading }
        workspace.activate(source, focus: false)
        await heldUpload.release()
        try await UIVerification.waitUntil("Finish verification without moving focus back to Koofr") { !owner.isLoading }
        try UIVerification.require(workspace.activeBrowser === source && owner.page?.items.contains {
            $0.name == "Pane.txt" && $0.byteCount == Int64(Wire.largeUpload.count)
        } == true
            && owner.notice == "Uploaded “Pane.txt” in Koofr." && !owner.hasFileCopyActivity,
            "Changing panes left an acknowledged Koofr upload uncertain or stole focus")
        let evidence: [String: Any] = ["acceptedWhileActive": acceptedUpload, "verifiedAfterPaneChange": true,
            "requiredReview": false, "verifiedBytes": Wire.largeUpload.count]
        try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/koofr-upload-settlement.json"),
            options: .withoutOverwriting)
        let checked = await wire.receipt
        let release = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        await wire.holdUploadReply(for: "BatchOne.txt", until: release)
        workspace.activate(source, focus: false)
        source.renderFilePresentation(selection: Set(batch))
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(source.validateMenuItem(command) && NSApp.sendAction(action, to: source, from: command),
            "Review the selected local batch")
        try await UIVerification.waitUntil("Cancel the selected Koofr batch") { workspace.activeBrowser === browser && !owner.isLoading }
        let cancelled = await wire.receipt
        try UIVerification.require(cancelled.copyPosts == checked.copyPosts, "Cancel started a Koofr batch upload")

        workspace.activate(source, focus: false)
        source.renderFilePresentation(selection: Set(batch))
        browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "Approved generated batch" : nil }
        try UIVerification.require(source.validateMenuItem(command) && NSApp.sendAction(action, to: source, from: command),
            "Submit the exact local batch to Koofr")
        try await UIVerification.waitUntil("Show the checked Koofr batch progress") {
            owner.transferProgress == .init(completed: 0, total: 2) && browser.statusContextButton.title == "Stop"
                && !browser.statusContextProgress.isHidden
        }
        await release.release()
        try await UIVerification.waitUntil("Verify both Koofr batch outputs") {
            !owner.isLoading && owner.transferProgress == nil && Wire.groupNames.allSatisfy { name in
                owner.page?.items.contains { $0.name == name } == true
            }
        }
        let (afterBatch, exactBatch) = await (wire.receipt, wire.hasExactBatch)
        let retained = await Task.detached {
            (try? Data(contentsOf: chosen)) == Wire.largeUpload
                && ([input] + batch).allSatisfy { (try? Data(contentsOf: $0)) == Wire.upload }
        }.value
        try UIVerification.require(checked.copyPosts == original.copyPosts + 2 && checked.copyReadbacks == original.copyReadbacks + 2
            && afterBatch.copyPosts == checked.copyPosts + 2 && afterBatch.copyReadbacks == checked.copyReadbacks + 2 && exactBatch
            && source.transferPasteboard.changeCount == clipboardBefore && retained,
            "The Koofr uploads did not verify their copies and preserve their sources and clipboard")
    }

    private static func verifySavedConnection(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire) async throws {
        let app = ApplicationKoofrAPI.shared
        guard let shortcut = app.shortcuts(in: browser).first else { throw UIVerification.Failure(message: "Missing saved Koofr connection") }
        browser.navigate(to: .computer)
        browser.updateSidebarVolumes()
        window.makeKey()
        browser.focusBrowserContent()
        let target = BrowserCloudConnectionTile.Target.savedKoofrAPI(shortcut)
        let network = browser.sidebarLayout.root(for: .servers) ?? browser.sidebarRoots.first { $0.title == "Network" }
        let row = network?.children?.first { $0.action == .openSavedKoofrAPI(shortcut) }
        try UIVerification.require(shortcut.nickname == "Generated Studio Koofr" && row?.title == shortcut.nickname
            && browser.volumeBrowser.connectedServers.onCloudMenu?(target)?.item(withTitle: "Manage Connection…") != nil,
            "Closing the original Koofr tab removed its named saved sidebar or This Mac entry")
        try UIVerification.require(browser.volumeBrowser.connectedServers.onOpenCloud?(target) == true,
            "This Mac refused the selected saved Koofr connection")
        try await UIVerification.waitUntil("Reopen Koofr directly with remembered creation consent") {
            browser.currentKoofrAPITab?.savedShortcut == shortcut && browser.currentKoofrAPITab?.page?.canOfferFileCopies == true
                && browser.currentKoofrAPITab?.page?.canOfferOriginalTextSave == true
        }
        try UIVerification.require(window.attachedSheet == nil && browser.statusContext.stringValue.contains(Wire.email),
            "Reconnecting showed a new sign-in form or lost the account identity")
        try await verifyNestedNewFile(in: browser, root: root, wire: wire)
        try await verifyOriginalEditor(in: browser, window: window, root: root, wire: wire)

        guard let manage = browser.savedKoofrAPIMenu(shortcut).item(withTitle: "Manage Connection…"), let action = manage.action else {
            throw UIVerification.Failure(message: "Missing the native Koofr management action")
        }
        func content() -> [NSView] { window.attachedSheet?.contentView.map { UIVerification.viewTree(from: $0) } ?? [] }
        func button(_ title: String) -> NSButton? { content().compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled } }
        window.makeKey()
        try UIVerification.require(NSApp.sendAction(action, to: manage.target, from: manage), "Open Koofr connection management")
        try await UIVerification.waitUntil("Choose Rename Connection") { button("Continue") != nil }
        button("Continue")?.performClick(nil)
        try await UIVerification.waitUntil("Open the Koofr rename form") { button("Rename") != nil }
        guard let field = content().compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else {
            throw UIVerification.Failure(message: "Missing Koofr connection name field")
        }
        field.stringValue = "Generated Renamed Koofr"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        button("Rename")?.performClick(nil)
        try await UIVerification.waitUntil("Update the saved Koofr name") {
            app.shortcuts(in: browser).first?.nickname == "Generated Renamed Koofr"
                && browser.currentKoofrAPITab?.savedShortcut?.nickname == "Generated Renamed Koofr"
        }
        guard let renamed = app.shortcuts(in: browser).first,
              let forgetMenu = browser.savedKoofrAPIMenu(renamed).item(withTitle: "Manage Connection…"),
              let forgetAction = forgetMenu.action else { throw UIVerification.Failure(message: "Missing renamed Koofr entry") }
        window.makeKey()
        try UIVerification.require(NSApp.sendAction(forgetAction, to: forgetMenu.target, from: forgetMenu), "Manage the renamed Koofr slot")
        try await UIVerification.waitUntil("Find the Koofr Forget operation") { button("Continue") != nil }
        guard let choices = content().compactMap({ $0 as? NSTableView }).first, choices.numberOfRows == 3 else {
            throw UIVerification.Failure(message: "Missing the three saved-connection actions")
        }
        choices.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        button("Continue")?.performClick(nil)
        try await UIVerification.waitUntil("Review forgetting just the saved local Koofr slot") { button("Forget Connection") != nil }
        button("Forget Connection")?.performClick(nil)
        try await UIVerification.waitUntil("Retire the selected saved Koofr slot and tab") {
            app.shortcuts(in: browser).isEmpty && browser.currentKoofrAPITab == nil && !app.hasManagedSession
        }
    }

    private static func verifyNestedNewFile(in browser: BrowserViewController, root: URL, wire: Wire) async throws {
        guard let owner = browser.currentKoofrAPITab,
              let index = owner.page?.items.firstIndex(where: { $0.name == Wire.childName }) else {
            throw UIVerification.Failure(message: "Missing the saved Koofr folder for New File")
        }
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("koofr-copy-history", isDirectory: true)
        owner.listing.selectSourceIndex(index)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the checked nested Koofr folder") {
            !owner.isLoading && owner.page?.folderNames == [Wire.childName]
        }
        let create = #selector(BrowserViewController.createTextFile(_:)), upload = #selector(BrowserViewController.uploadKoofrFile(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(create, in: menu), let uploadItem = BrowserMenus.commandItem(upload, in: menu),
              browser.validateMenuItem(item), browser.validateMenuItem(uploadItem), owner.canCreateEmptyFile, !owner.canCreateFolder,
              owner.canReceiveLocalPaneFiles(1), !owner.canReceiveLocalPaneFiles(2), uploadItem.title == "Upload File to Koofr…",
              let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "The restored nested permission did not admit one new Koofr file")
        }
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt; owner.uploadSourceForVerification = nil }
        browser.operationNamePrompt = { _, _ in Wire.nestedFileName }
        try UIVerification.require(NSApp.sendAction(create, to: browser, from: item), "Create the reviewed Koofr file inside the folder")
        try await UIVerification.waitUntil("Verify the new file inside the selected Koofr folder") {
            !owner.isLoading && owner.page?.items.contains { $0.name == Wire.nestedFileName && $0.byteCount == 0 } == true
        }
        let receipt = await wire.receipt
        try UIVerification.require(receipt.nestedPosts == 1 && receipt.nestedReadbacks == 1 && !receipt.unexpected,
            "The nested New File action did not independently verify one empty copy")

        let input = root.appendingPathComponent(Wire.nestedUploadName)
        try await Task.detached { try Wire.upload.write(to: input, options: .withoutOverwriting) }.value
        owner.uploadSourceForVerification = { input }
        browser.operationNamePrompt = nil
        try UIVerification.require(NSApp.sendAction(upload, to: browser, from: uploadItem), "Review one local file in the checked Koofr folder")
        try await UIVerification.waitUntil("Show the nested Koofr upload sheet") { window.attachedSheet != nil }
        guard let content = window.attachedSheet?.contentView else { throw UIVerification.Failure(message: "Missing nested upload review") }
        let views = UIVerification.viewTree(from: content)
        let fields = views.compactMap { $0 as? NSTextField }
        guard fields.contains(where: { $0.stringValue.contains(Wire.childName) }),
              fields.contains(where: { $0.stringValue == Wire.nestedUploadName }),
              let submit = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Upload Copy" }) else {
            throw UIVerification.Failure(message: "The upload did not identify its checked Koofr folder and name")
        }
        submit.performClick(nil)
        try await UIVerification.waitUntil("Verify the uploaded file inside the selected Koofr folder") {
            !owner.isLoading && owner.page?.items.contains { $0.name == Wire.nestedUploadName && $0.byteCount == Int64(Wire.upload.count) } == true
        }
        let afterUpload = await wire.receipt
        try UIVerification.require(afterUpload.copyPosts == receipt.copyPosts + 1 && afterUpload.copyReadbacks == receipt.copyReadbacks + 1
            && !afterUpload.unexpected, "The nested upload did not submit and verify exactly one checked copy")
        browser.goUp(nil)
        try await UIVerification.waitUntil("Return to Koofr’s primary storage") { !owner.isLoading && owner.page?.folderNames.isEmpty == true }
        try UIVerification.require(owner.page?.items.contains { [Wire.nestedFileName, Wire.nestedUploadName].contains($0.name) } == false,
            "A nested file leaked into the storage root")
    }

    private static func verifyEditorDraft(in browser: BrowserViewController, owner: KoofrAPITabController,
        window: NSWindow, root: URL, wire: Wire, session: KoofrRESTSession) async throws {
        let editors = ApplicationLocalTextEditors.shared
        let state = root.appendingPathComponent("state", isDirectory: true)
        let output = root.appendingPathComponent("Generated Local Koofr Draft.txt")
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("koofr-editor-history"),
            protecting: [state],
            activity: ApplicationFileActivity.beginOperation)
        var chooserCalls = 0
        editors.previewCopyDestinationForVerification = { _, _ in
            chooserCalls += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previous
        }
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let shown = owner.page, let index = shown.items.firstIndex(where: { $0.name == "Upload.txt" }),
              let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser))
        else { throw UIVerification.Failure(message: "Missing the Koofr root draft source or command") }
        owner.listing.selectSourceIndex(index)
        try UIVerification.require(browser.validateMenuItem(command) && command.title == "Edit a Local Copy…"
            && owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil
            && NSApp.sendAction(action, to: browser, from: command), "Open the checked Koofr draft")
        try await UIVerification.waitUntil("Settle local draft creation") { !owner.isLoading }
        let draftRead = await wire.receipt
        try UIVerification.require(chooserCalls == 1 && draftRead.copyReadbacks == 3
            && owner.notice?.contains("Saved a local copy.") == true,
            "The checked draft did not publish locally: \(owner.notice ?? "no notice"), chooser=\(chooserCalls), readbacks=\(draftRead.copyReadbacks)")
        try await UIVerification.waitUntil("Open the checked local Koofr draft") {
            editors.documentForVerification(at: output)?.window.surface.textView.isEditable == true && !owner.isLoading
        }
        guard let document = editors.documentForVerification(at: output), let editor = document.window.window,
              let view = editor.contentView, let publish = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Publish to Koofr…" }) else {
            throw UIVerification.Failure(message: "Missing the Koofr editor publication")
        }
        let original = try await session.readEditorDraft(id: shown.items[index].id, in: shown) {
            browser.currentKoofrAPITab === owner && owner.page?.id == shown.id
        }
        try UIVerification.require(document.window.onSaveConnectedOriginal != nil && original.contents.encoded == Wire.upload
            && publish.isEnabled && document.window.canPublishConnectedDraft?() == true,
            "The Koofr editor needs a checked original and separate copy action")
        let beforeWrite = await wire.receipt
        let text = document.window.surface.textView
        func replaceText(with contents: String) {
            text.insertText(contents, replacementRange: .init(location: 0, length: text.string.utf16.count))
        }
        func submit(_ capture: EditorComparisonCapture.Side) async throws -> String {
            guard let identity = capture.editor else { throw UIVerification.Failure(message: "Missing the Koofr editor binding") }
            let contents = try TextDocumentValue.editedForSave(capture.text, format: capture.format)
            // The named writer uses the generated editor buffer independently of native focus.
            return try await owner.publishNamedEditorCopy(contents, named: "Edited.txt", of: original, in: shown) {
                !document.isClosed && document.currentURL == output && document.window.editableBufferIdentity == identity
            }
        }
        replaceText(with: String(decoding: Wire.edited, as: UTF8.self))
        guard let stale = document.captureCurrentText() else { throw UIVerification.Failure(message: "Missing the initial Koofr editor buffer") }
        replaceText(with: "Changed after capturing the draft.\n")
        do {
            _ = try await submit(stale)
            throw UIVerification.Failure(message: "The superseded Koofr buffer was admitted")
        } catch KoofrRESTFailure.changed {}
        let afterStale = await wire.receipt
        try UIVerification.require(afterStale.copyPosts == beforeWrite.copyPosts
            && afterStale.copyReadbacks == beforeWrite.copyReadbacks, "A superseded editor capture reached Koofr")
        replaceText(with: String(decoding: Wire.edited, as: UTF8.self))
        guard let current = document.captureCurrentText() else { throw UIVerification.Failure(message: "Missing the current Koofr editor buffer") }
        let notice = try await submit(current)
        let afterWrite = await wire.receipt
        let contentIsChecked = await wire.editorCopyMatches
        let local = try await Task.detached { try Data(contentsOf: output) }.value
        try UIVerification.require(contentIsChecked && local == Wire.upload && document.isDirty && notice.contains("Published")
            && afterWrite.copyPosts == beforeWrite.copyPosts + 1 && afterWrite.copyReadbacks == beforeWrite.copyReadbacks + 2
            && !afterWrite.unexpected
            && owner.page?.items.contains(where: { $0.name == "Edited.txt" && $0.byteCount == Int64(Wire.edited.count) }) == true,
            "The draft copy did not preserve the original or verify the edited bytes")
        document.save()
        try await UIVerification.waitUntil("Save the Koofr draft locally") { !document.isDirty && !document.hasPendingSave }
        let saved = try await Task.detached { try Data(contentsOf: output) }.value
        let receipt = await wire.receipt
        try UIVerification.require(saved == Wire.edited && receipt.copyPosts == 3, "Ordinary editor Save sent Koofr data")
        editor.performClose(nil)
        try await UIVerification.waitUntil("Close the Koofr draft") { document.isClosed }
        let verification = ["nativeNameSheetExercised": false, "staleDraftRefused": true, "verifiedEditorCopy": true]
        try JSONSerialization.data(withJSONObject: verification).write(to: root.appendingPathComponent("evidence/koofr-editor-copy.json"),
            options: .withoutOverwriting)
    }

    private static func verifyOriginalEditor(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire,
                                             requiresKeyWindow: Bool = false, folderNames: [String] = []) async throws {
        guard let owner = browser.currentKoofrAPITab else { throw UIVerification.Failure(message: "Missing the renewed Koofr connection") }
        if folderNames.isEmpty, owner.page?.folderNames.isEmpty == false {
            browser.goUp(nil)
            try await UIVerification.waitUntil("Return to the Koofr root for original saves") { owner.page?.folderNames.isEmpty == true }
        }
        try UIVerification.require(owner.page?.folderNames == folderNames, "Show the exact original editor folder")
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("state", isDirectory: true)
        let output = root.appendingPathComponent("Checked Koofr Original Draft.txt")
        let document = try await openOriginalDraft(in: browser, owner: owner, window: window, output: output)
        guard let editor = document.window.window, let originalSave = document.window.onSaveConnectedOriginal else {
            throw UIVerification.Failure(message: "The checked Koofr draft did not offer Save Changes")
        }
        try UIVerification.require(document.window.canSaveConnectedOriginal?() == true,
            "The connection consent and checked revision did not reach the editor")
        let text = document.window.surface.textView
        text.insertText(String(decoding: Wire.edited, as: UTF8.self), replacementRange: .init(location: 0, length: text.string.utf16.count))
        let controlledParent: OriginalSaveSheetParent?
        if requiresKeyWindow && browser.isControlledVerification {
            controlledParent = OriginalSaveSheetParent(contentRect: .init(x: -12000, y: -12000, width: 640, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false)
            controlledParent?.isReleasedWhenClosed = false
        } else {
            controlledParent = nil
        }
        if requiresKeyWindow && controlledParent == nil {
            editor.makeKeyAndOrderFront(nil)
            try await UIVerification.waitUntil("Focus the generated Koofr editor before saving") { editor.isKeyWindow }
        } else {
            editor.makeKey()
        }
        let parent = controlledParent ?? editor
        var controlledSave: Task<Void, Never>?
        var controlledFailure: (any Error)?
        defer {
            controlledSave?.cancel()
            controlledParent?.close()
        }
        let submitting = { controlledSave != nil || document.hasPendingFileWork }
        let submit = {
            guard let controlledParent else { originalSave(); return }
            let captured = document.window.openBufferIdentity
            let text = document.window.surface.textView.string
            let format = document.window.surface.documentFormat
            controlledSave = Task { @MainActor in
                defer { controlledSave = nil }
                do {
                    let value = try TextDocumentValue.editedForSave(text, format: format)
                    _ = try await document.saveConnectedOriginalForVerification(value, in: controlledParent) {
                        document.window.openBufferIdentity == captured && !document.isClosed
                    }
                } catch { controlledFailure = error }
            }
        }
        let exercised = editor.isKeyWindow || controlledParent != nil
        if exercised {
            try await confirmOriginalEditorSave(submit, in: parent, submitting: submitting, wire: wire)
            try await UIVerification.waitUntil("Read back the saved Koofr text in the browser") {
                owner.page?.items.contains { $0.name == "Upload.txt" && $0.byteCount == Int64(Wire.edited.count) } == true
                    && !owner.isLoading && !submitting()
            }
            parent.makeKey()
            submit()
            try await UIVerification.waitUntil("Settle the unchanged Koofr save") { !submitting() || parent.attachedSheet != nil }
            let unchangedWrites = await wire.receipt.originalSaves
            try UIVerification.require(parent.attachedSheet == nil && unchangedWrites == 1,
                "An unchanged Koofr draft opened review or uploaded")
            try await verifyAnotherOriginalSave(submit, in: parent, document: document, owner: owner, submitting: submitting)
            let unchangedLocalDraft = try await Task.detached { try Data(contentsOf: output) }.value
            try UIVerification.require(unchangedLocalDraft == Wire.upload, "The original saves rewrote the independent local draft")
            if folderNames.isEmpty { owner.stop() } else { document.stop() }
            text.insertText("A local edit after Stop.\n", replacementRange: .init(location: 0, length: text.string.utf16.count))
            try await chooseOriginalEditorSave(submit, in: parent, buttonTitle: "Cancel")
            try await UIVerification.waitUntil("Cancel the newly required Koofr confirmation") {
                !submitting() && parent.attachedSheet == nil
            }
            let prior = owner.page?.id
            owner.refresh()
            try await UIVerification.waitUntil("Retire the checked Koofr save when its listing is replaced") {
                !owner.isLoading && owner.page?.id != prior && document.window.canSaveConnectedOriginal?() == false
            }
        }
        if let controlledFailure { throw controlledFailure }
        document.save()
        try await UIVerification.waitUntil("Keep the editor changes in the local draft") { !document.isDirty && !document.hasPendingSave }
        editor.performClose(nil)
        try await UIVerification.waitUntil("Close the local Koofr original draft") { document.isClosed }
        let receipt = await wire.receipt
        try UIVerification.require(receipt.originalSaves == (exercised ? 2 : 0) && !receipt.unexpected,
            "The two native Koofr saves did not use their respective checked revisions")
        let record = ["draftAdmission": true, "nativeConfirmationExercised": exercised, "verifiedOriginalSave": exercised,
                      "verifiedSecondOriginalSave": exercised, "rememberedConfirmation": exercised,
                      "unchangedPreservedConfirmation": exercised, "stopResetConfirmation": exercised, "insideFolder": !folderNames.isEmpty,
                      "controlledEditorParent": controlledParent != nil]
        try JSONSerialization.data(withJSONObject: record).write(to: root.appendingPathComponent("evidence/koofr-original-save.json"),
            options: .withoutOverwriting)
    }

    private static func verifyIndependentOriginalEditors(in browser: BrowserViewController, owner: KoofrAPITabController,
        window: NSWindow, root: URL, wire: Wire) async throws {
        try UIVerification.require(browser.isControlledVerification, "Independent editors require the controlled offscreen parent")
        owner.copyHistoryDirectoryForVerification = root.appendingPathComponent("state", isDirectory: true)
        let firstURL = root.appendingPathComponent("Generated First Koofr Draft.txt")
        let secondURL = root.appendingPathComponent("Generated Second Koofr Draft.txt")
        let first = try await openOriginalDraft(in: browser, owner: owner, window: window, output: firstURL)
        let second = try await openOriginalDraft(in: browser, owner: owner, window: window, output: secondURL,
            name: Wire.secondDraftName)
        let parent = OriginalSaveSheetParent(contentRect: .init(x: -12000, y: -12000, width: 640, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        func save(_ document: LocalTextDocumentController, bytes: Data, remembering: Bool) async throws {
            try UIVerification.require(document.window.canSaveConnectedOriginal?() == true,
                "The other Koofr draft retired this editor’s Save")
            let field = document.window.surface.textView
            field.insertText(String(decoding: bytes, as: UTF8.self), replacementRange: .init(location: 0, length: field.string.utf16.count))
            let captured = document.window.openBufferIdentity
            let contents = try TextDocumentValue.editedForSave(field.string, format: document.window.surface.documentFormat)
            var work: Task<String?, Error>?
            defer { work?.cancel() }
            try await chooseOriginalEditorSave({
                work = Task { @MainActor in
                    try await document.saveConnectedOriginalForVerification(contents, in: parent) {
                        document.window.openBufferIdentity == captured && !document.isClosed
                    }
                }
            }, in: parent, buttonTitle: "Save Changes", remembering: remembering)
            let outcome = try await work?.value
            try UIVerification.require(outcome?.contains(" in Koofr.") == true && !owner.isLoading,
                "The confirmed save did not verify the checked Koofr file")
        }
        try await save(first, bytes: Wire.edited, remembering: true)
        try await save(second, bytes: Wire.secondDraftEdited, remembering: false)
        try UIVerification.require(first.window.canSaveConnectedOriginal?() == true && second.window.canSaveConnectedOriginal?() == true,
            "An unrelated verified save retired a checked Koofr editor")
        let calls = await wire.receipt
        try UIVerification.require(calls.originalSaves == 2 && !calls.unexpected, "Koofr did not receive both exact checked writes")
        let local = try await Task.detached { (try Data(contentsOf: firstURL), try Data(contentsOf: secondURL)) }.value
        try UIVerification.require(local.0 == Wire.upload && local.1 == Wire.secondDraftOriginal,
            "A checked Koofr Save overwrote an independent local draft")
        let beforeRefresh = owner.page?.id
        owner.refresh()
        try await UIVerification.waitUntil("Retire both upload actions after a manual Refresh") {
            !owner.isLoading && owner.page?.id != beforeRefresh
                && first.window.canSaveConnectedOriginal?() == false && second.window.canSaveConnectedOriginal?() == false
        }
        for document in [first, second] {
            document.save()
            try await UIVerification.waitUntil("Keep the generated changes in the local draft") { !document.isDirty && !document.hasPendingSave }
            document.window.window?.performClose(nil)
            try await UIVerification.waitUntil("Close the generated draft") { document.isClosed }
        }
        try JSONSerialization.data(withJSONObject: ["verifiedIndependentSaves": calls.originalSaves,
            "separateConfirmations": true, "refreshRetiredBoth": true, "controlledEditorParent": true])
            .write(to: root.appendingPathComponent("evidence/koofr-independent-drafts.json"), options: .withoutOverwriting)
    }

    private static func openOriginalDraft(in browser: BrowserViewController, owner: KoofrAPITabController, window: NSWindow,
                                          output: URL, name: String = "Upload.txt") async throws -> LocalTextDocumentController {
        let editors = ApplicationLocalTextEditors.shared
        let directory = output.deletingLastPathComponent()
        let state = directory.appendingPathComponent("state", isDirectory: true)
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("koofr-original-editor-history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: directory, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = prior
        }
        window.makeKey()
        browser.focusBrowserContent()
        guard let i = owner.page?.items.firstIndex(where: { $0.name == name }) else {
            throw UIVerification.Failure(message: "Missing the chosen Koofr text file")
        }
        owner.listing.selectSourceIndex(i)
        owner.editLocalCopy()
        try await UIVerification.waitUntil("Open the local editor for the checked original") {
            editors.documentForVerification(at: output)?.window.surface.textView.isEditable == true && !owner.isLoading
        }
        guard let document = editors.documentForVerification(at: output) else {
            throw UIVerification.Failure(message: "The checked Koofr editor did not open")
        }
        return document
    }

    private static func confirmOriginalEditorSave(_ submit: () -> Void, in window: NSWindow,
                                                  submitting: () -> Bool, wire: Wire) async throws {
        try await chooseOriginalEditorSave(submit, in: window, buttonTitle: "Cancel", remembering: true)
        try await UIVerification.waitUntil("Cancel the Koofr original save") {
            window.attachedSheet == nil && !submitting()
        }
        try UIVerification.require(await wire.receipt.originalSaves == 0, "Cancelling the Koofr save sent a write")
        try await chooseOriginalEditorSave(submit, in: window, buttonTitle: "Save Changes", remembering: true)
    }

    private static func verifyAnotherOriginalSave(_ submit: () -> Void, in window: NSWindow,
        document: LocalTextDocumentController, owner: KoofrAPITabController, submitting: () -> Bool) async throws {
        try UIVerification.require(document.window.canSaveConnectedOriginal?() == true,
            "The verified original save did not renew the same editor draft")
        let text = document.window.surface.textView
        text.insertText(String(decoding: Wire.editedAgain, as: UTF8.self),
                        replacementRange: .init(location: 0, length: text.string.utf16.count))
        window.makeKey()
        submit()
        try await UIVerification.waitUntil("Read back the second Koofr save from the same editor") {
            window.attachedSheet != nil || (owner.page?.items.contains { $0.name == "Upload.txt" && $0.byteCount == Int64(Wire.editedAgain.count) } == true
                && !owner.isLoading && !submitting())
        }
        try UIVerification.require(window.attachedSheet == nil, "The verified Koofr draft repeated an opted-out confirmation")
    }

    private final class OriginalSaveSheetParent: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private static func chooseOriginalEditorSave(_ submit: () -> Void, in window: NSWindow, buttonTitle: String,
                                                  remembering: Bool = false) async throws {
        func button(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        window.makeKey()
        submit()
        try await UIVerification.waitUntil("Show the checked Koofr Save Changes sheet") { button(buttonTitle) != nil }
        guard let remember = button("Skip this confirmation for this draft"), remember.isEnabled, remember.state == .off else {
            throw UIVerification.Failure(message: "The Koofr confirmation choice was absent or preselected")
        }
        if remembering { remember.performClick(nil) }
        button(buttonTitle)?.performClick(nil)
    }

    private static func verifyNestedDraft(in browser: BrowserViewController, owner: KoofrAPITabController,
                                          window: NSWindow, root: URL, wire: Wire) async throws {
        let editors = ApplicationLocalTextEditors.shared
        let output = root.appendingPathComponent("Generated Nested Koofr Draft.txt")
        let state = root.appendingPathComponent("state", isDirectory: true)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(
            journalDirectory: state.appendingPathComponent("koofr-nested-draft-history", isDirectory: true),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        owner.copyHistoryDirectoryForVerification = state
        var chooserCalls = 0
        editors.previewCopyDestinationForVerification = { _, _ in
            chooserCalls += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            owner.copyHistoryDirectoryForVerification = nil
            browser.recoverableFileOperations = previous
        }
        window.makeKey()
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(0)
        let before = await wire.receipt
        let action = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), command.title == "Edit a Local Copy…",
              NSApp.sendAction(action, to: browser, from: command), owner.isLoading else {
            throw UIVerification.Failure(message: "The checked Koofr child file did not offer a local draft")
        }
        try await UIVerification.waitUntil("Settle nested Koofr draft creation") { !owner.isLoading }
        let draftRead = await wire.receipt
        try UIVerification.require(chooserCalls == 1 && draftRead.contentReads == before.contentReads + 1
            && owner.notice?.contains("Saved a local copy.") == true,
            "The nested draft did not publish locally: \(owner.notice ?? "no notice"), chooser=\(chooserCalls), reads=\(draftRead.contentReads)")
        try await UIVerification.waitUntil("Open the nested Koofr draft") {
            editors.documentForVerification(at: output)?.window.surface.textView.isEditable == true && !owner.isLoading
        }
        guard let document = editors.documentForVerification(at: output),
              let comparison = document.window.connectedOriginalComparison?.source() else {
            throw UIVerification.Failure(message: "The nested draft did not retain its Koofr original")
        }
        let compared = try await comparison.capture()
        let after = await wire.receipt
        let text = String(decoding: Wire.document, as: UTF8.self)
        try UIVerification.require(compared.left.text == text && compared.right.text == text
            && document.window.canPublishConnectedDraft?() != true && document.window.onSaveConnectedOriginal == nil
            && after.contentReads == before.contentReads + 2 && after.copyPosts == before.copyPosts
            && after.nestedPosts == before.nestedPosts && !after.unexpected,
            "The nested draft or its comparison used the wrong source or admitted a provider write")
        document.window.window?.performClose(nil)
        try await UIVerification.waitUntil("Close the nested Koofr draft") { document.isClosed }
    }

    private static func verifyDownload(in browser: BrowserViewController, owner: KoofrAPITabController,
                                       window: NSWindow, root: URL, wire: Wire) async throws {
        let journal = root.appendingPathComponent("koofr-download-journal", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = operations
        defer {
            owner.downloadDestinationForVerification = nil
            browser.recoverableFileOperations = previous
        }
        window.makeKey()
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(0)
        let command = #selector(BrowserViewController.downloadKoofrSelection(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item) else {
            throw UIVerification.Failure(message: "Missing the checked Koofr Download command")
        }
        let output = root.appendingPathComponent("Generated Koofr Download.txt")
        var chooserCalls = 0
        owner.downloadDestinationForVerification = { chooserCalls += 1; return nil }
        try UIVerification.require(NSApp.sendAction(command, to: browser, from: item) && owner.isLoading
            && owner.busyCaption == "Preparing a Koofr download…" && browser.statusContextButton.title == "Stop",
            "The File menu did not start the cancellable Koofr chooser")
        try await UIVerification.waitUntil("Cancel the Koofr destination picker") {
            chooserCalls == 1 && owner.canDownloadSelection
        }
        let cancelled = await wire.receipt
        try UIVerification.require(cancelled.contentReads == 0 && !FileManager.default.fileExists(atPath: output.path),
            "Cancel reached Koofr content or published a file")

        owner.downloadDestinationForVerification = { chooserCalls += 1; return output }
        guard let rowCommand = owner.table.contextMenuProvider?()?.item(withTitle: "Download from Koofr…"),
              let action = rowCommand.action, NSApp.sendAction(action, to: rowCommand.target, from: rowCommand) else {
            throw UIVerification.Failure(message: "The selected Koofr row did not run Download")
        }
        try await UIVerification.waitUntil("Publish the checksum-checked Koofr download") {
            chooserCalls == 2 && owner.notice == "Downloaded a checked copy from Koofr." && !owner.isLoading
        }
        let observed = try await Task.detached { try Data(contentsOf: output) }.value
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        let delivered = await wire.receipt
        let recovery = try await operations.inspectExistingHistory()
        try UIVerification.require(observed == Wire.document && marked && delivered.contentReads == 1
            && delivered.fileInfoReads == 2 && !delivered.unexpected
            && recovery.records.count == 1 && recovery.records.first?.canUndo == true,
            "The Koofr action did not make one checked, marked and undoable local copy")
    }

    @MainActor private final class Pause { var entered = false }

    private actor Wire {
        struct Receipt: Sendable {
            var requests = 0
            var rootReads = 0
            var childReads = 0
            var contentReads = 0
            var fileInfoReads = 0
            var copyPosts = 0
            var copyReadbacks = 0
            var nestedPosts = 0
            var nestedReadbacks = 0
            var folderPosts = 0
            var originalSaves = 0
            var renames = 0
            var moves = 0
            var newFolderReads = 0
            var unexpected = false
        }

        static let email = "generated@example.test"
        static let password = "generated-koofr-app-password"
        static let receivingEmail = "koofr-receiver@example.test"
        static let receivingPassword = "generated-koofr-receiving-password"
        static let childName = "Projects + 50%"
        static let childRoute = "path=%2FProjects%20%2B%2050%25"
        static let fileRoute = childRoute + "%2FNotes.txt"
        static let user = #"{"id":"generated-account","email":"\#(email)"}"#
        static let primary = #"{"id":"generated-own-mount","type":"device","origin":"generated-native","owner":{"id":"generated-account"},"isPrimary":true,"isShared":false,"online":true,"permissions":{"READ":true,"OWNER":true,"WRITE":true}}"#
        static let primaryWithStorage = String(primary.dropLast()) + #","spaceTotal":3072,"spaceUsed":768}"#
        static let other = #"{"id":"generated-external","type":"device","origin":"generated-external","isPrimary":false,"online":true}"#
        static let document = Data("Generated Koofr download.\n".utf8)
        static let largeDocument = Data(repeating: 0x57, count: KoofrRESTSession.maximumDownloadBytes + 51)
        private static let largeRow = copyRow("Notes.txt", bytes: largeDocument, folder: childName, modified: 1_701_000_000_001)
        static let folderMember = Data([0x00, 0x53, 0x4d, 0x42])
        static let upload = Data("Generated Koofr upload.\n".utf8)
        static let largeUpload = Data(repeating: 0x37, count: (5 << 20) + 19)
        static let edited = Data("Edited Koofr draft ✓.\n".utf8)
        static let editedAgain = Data("Second edit from the same Koofr draft.\n".utf8)
        static let secondDraftName = "Another.txt"
        static let secondDraftOriginal = Data("Another Koofr original.\n".utf8)
        static let secondDraftEdited = Data("Another checked Koofr draft edit.\n".utf8)
        static let checksum = Insecure.MD5.hash(data: document).map { String(format: "%02x", Int($0)) }.joined()
        static let file = #"{"name":"Notes.txt","type":"file","size":\#(document.count),"modified":1701000000001,"hash":"\#(checksum)"}"#
        private static let folderChildRoute = childRoute + "%2FNested"
        private static let folderMemberRoute = folderChildRoute + "%2FSecond.bin"
        private static let folderChild = #"{"name":"Nested","type":"dir","path":"/\#(childName)/Nested","modified":1701000000017}"#
        static let mountRoute = "/api/v2/mounts/generated-own-mount"
        static let newFolderName = "Generated Folder"
        static let newFolderRoute = "path=%2FGenerated%20Folder"
        static let newFolder = #"{"name":"\#(newFolderName)","type":"dir","path":"/\#(newFolderName)","modified":1701000000111}"#
        static let nestedFileName = "Nested.txt"
        static let nestedUploadName = "NestedUpload.txt"
        static let nestedFileRoute = childRoute + "%2F" + nestedFileName
        static let duplicateName = "Duplicate.txt"
        static let renamedName = "Renamed + Report.txt"
        static let groupNames = ["BatchOne.txt", "BatchTwo.txt"]
        static let copyNames = ["Blank.txt", "Upload.txt", "Edited.txt", "Dropped.txt", "Pane.txt", duplicateName] + groupNames

        private(set) var receipt = Receipt()
        private var pause: (@Sendable () async -> Void)?
        private var omitStorage = false
        private var copies: [String: Data]
        private var originalRevisions: [String: Int64] = [:]
        private let originalInFolder: Bool
        private let independentOriginals: Bool
        private let receivingAccount: Bool
        private let losesFirstCopyReply: Bool
        private let renamesInFolder: Bool
        private let movesToFolder: Bool
        private var heldUploadReply: (name: String, release: OperationAccessRecoveryVerification.GeneratedUploadRelease,
                                      accepted: (@MainActor @Sendable () -> Void)?)?
        private let folderDownload: Bool
        private let largeDownloadReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        private var folderBodyRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        private var mountRoute: String {
            receivingAccount ? "/api/v2/mounts/generated-receiving-mount" : Self.mountRoute
        }
        var editorCopyMatches: Bool {
            copies["Upload.txt"] == Self.upload && copies["Edited.txt"] == Self.edited
        }
        var hasExactDuplicate: Bool { copies["Upload.txt"] == Self.upload && copies[Self.duplicateName] == Self.upload }
        var hasExactBatch: Bool { Self.groupNames.allSatisfy { copies[$0] == Self.upload } }
        private var childFolder: String {
            let modified = (receipt.nestedPosts == 0 ? 1_701_000_000_000 : 1_701_000_000_112)
                + (originalInFolder ? receipt.originalSaves : 0)
                + (renamesInFolder ? receipt.renames : 0) + receipt.moves
            return #"{"name":"\#(Self.childName)","type":"dir","path":"/\#(Self.childName)","modified":\#(modified)}"#
        }

        init(copies: [String: Data] = [:], originalInFolder: Bool = false, independentOriginals: Bool = false, receivingAccount: Bool = false,
             losesFirstCopyReply: Bool = false, renamesInFolder: Bool = false, folderDownload: Bool = false, movesToFolder: Bool = false,
             largeDownloadReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease? = nil) {
            self.copies = copies
            self.originalInFolder = originalInFolder
            self.independentOriginals = independentOriginals
            self.receivingAccount = receivingAccount
            self.losesFirstCopyReply = losesFirstCopyReply
            self.renamesInFolder = renamesInFolder
            self.movesToFolder = movesToFolder
            self.folderDownload = folderDownload
            self.largeDownloadReadback = largeDownloadReadback
        }

        private func accountIdentity(_ fixture: String) -> String {
            guard receivingAccount else { return fixture }
            return fixture.replacingOccurrences(of: Self.email, with: Self.receivingEmail)
                .replacingOccurrences(of: "generated-account", with: "generated-receiving-account")
                .replacingOccurrences(of: "generated-own-mount", with: "generated-receiving-mount")
                .replacingOccurrences(of: "generated-native", with: "generated-receiving-native")
        }

        func pauseNextChild(_ onStart: @escaping @Sendable () async -> Void) { pause = onStart }
        func omitStorageOnNextMountDetail() { omitStorage = true }
        func holdUploadReply(for name: String, until release: OperationAccessRecoveryVerification.GeneratedUploadRelease,
                             accepted: (@MainActor @Sendable () -> Void)? = nil) { heldUploadReply = (name, release, accepted) }
        func holdFirstFolderBody(until release: OperationAccessRecoveryVerification.GeneratedUploadRelease) { folderBodyRelease = release }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, [String: String], Data) {
            receipt.requests += 1
            let login = receivingAccount ? (Self.receivingEmail, Self.receivingPassword) : (Self.email, Self.password)
            let header = "Basic " + Data((login.0 + ":" + login.1).utf8).base64EncodedString()
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.host == "app.koofr.net", parts.port == nil,
                  request.httpBodyStream == nil,
                  request.value(forHTTPHeaderField: "Authorization") == header,
                  limit <= (192 << 10) || (largeDownloadReadback != nil && limit == Self.largeDocument.count
                    && parts.path == "/content" + Self.mountRoute + "/files/get")
                    || (limit == Self.largeUpload.count && parts.path == "/content" + Self.mountRoute + "/files/get"
                        && parts.queryItems == [.init(name: "path", value: "/Pane.txt")]) else {
                receipt.unexpected = true
                throw KoofrRESTFailure.unexpectedReply
            }
            if request.httpMethod == "POST" {
                if parts.path == "/content/api/v2.1/mounts/generated-own-mount/files/put" {
                    return try editReply(request, address: parts)
                }
                if parts.path == mountRoute + "/files/folder" {
                    guard parts.percentEncodedQuery == "path=%2F", receipt.folderPosts == 0,
                          request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                          let body = request.httpBody,
                          try JSONDecoder().decode([String: String].self, from: body) == ["name": Self.newFolderName]
                    else { throw KoofrRESTFailure.unexpectedReply }
                    receipt.folderPosts += 1
                    return (201, [:], Data())
                }
                let reply = try copyReply(request, address: parts)
                if let held = heldUploadReply, parts.queryItems?.contains(.init(name: "filename", value: held.name)) == true {
                    heldUploadReply = nil
                    await held.accepted?()
                    try await held.release.waitForRelease()
                }
                return reply
            }
            if request.httpMethod == "PUT" { return try renameReply(request, address: parts) }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw KoofrRESTFailure.unexpectedReply }
            if let name = copies.keys.first(where: { name in
                let parent = copyFolder(name).map { "/" + $0 + "/" } ?? "/"
                return parts.queryItems == [URLQueryItem(name: "path", value: parent + name)]
            }),
               let bytes = copies[name] {
                if parts.path == mountRoute + "/files/info" { return (200, [:], Data(copyListingRow(name, bytes: bytes).utf8)) }
                if parts.path == "/content" + mountRoute + "/files/get", limit == bytes.count,
                   request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" {
                    receipt.copyReadbacks += 1
                    return (200, ["Content-Length": String(bytes.count)], bytes)
                }
            }
            let body: String
            switch (parts.path, parts.percentEncodedQuery) {
            case ("/api/v2/user", nil): body = accountIdentity(Self.user)
            case ("/api/v2/mounts", nil): body = accountIdentity(#"{"mounts":[\#(Self.other),\#(Self.primary)]}"#)
            case (mountRoute, nil):
                body = accountIdentity(omitStorage ? Self.primary : Self.primaryWithStorage)
                omitStorage = false
            case (Self.mountRoute + "/files/info", Self.childRoute): body = childFolder
            case (Self.mountRoute + "/files/info", Self.nestedFileRoute) where receipt.nestedPosts == 1:
                body = Self.copyRow(Self.nestedFileName, bytes: Data(), folder: Self.childName)
            case ("/content" + Self.mountRoute + "/files/get", Self.nestedFileRoute) where receipt.nestedPosts == 1:
                guard limit == 0, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KoofrRESTFailure.unexpectedReply }
                receipt.nestedReadbacks += 1
                return (200, ["Content-Length": "0"], Data())
            case (Self.mountRoute + "/files/info", Self.newFolderRoute) where receipt.folderPosts == 1:
                body = Self.newFolder
            case (Self.mountRoute + "/files/list", Self.newFolderRoute) where receipt.folderPosts == 1:
                receipt.newFolderReads += 1
                body = #"{"files":[]}"#
            case (Self.mountRoute + "/files/info", Self.fileRoute):
                receipt.fileInfoReads += 1
                if let largeDownloadReadback {
                    if receipt.fileInfoReads == 2 { try await largeDownloadReadback.waitForRelease() }
                    body = Self.largeRow
                } else {
                    body = folderDownload ? Self.copyRow("Notes.txt", bytes: Self.document, folder: Self.childName, modified: 1_701_000_000_001) : Self.file
                }
            case (Self.mountRoute + "/files/info", Self.folderChildRoute) where folderDownload:
                body = Self.folderChild
            case (Self.mountRoute + "/files/list", Self.folderChildRoute) where folderDownload:
                let member = Self.copyRow("Second.bin", bytes: Self.folderMember, folder: Self.childName + "/Nested")
                body = #"{"files":[\#(member)]}"#
            case (Self.mountRoute + "/files/info", Self.folderMemberRoute) where folderDownload:
                body = Self.copyRow("Second.bin", bytes: Self.folderMember, folder: Self.childName + "/Nested")
            case ("/content" + Self.mountRoute + "/files/get", Self.folderMemberRoute) where folderDownload:
                guard limit == Self.folderMember.count, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KoofrRESTFailure.unexpectedReply }
                if let folderBodyRelease {
                    self.folderBodyRelease = nil
                    try await folderBodyRelease.waitForRelease()
                }
                receipt.contentReads += 1
                return (200, ["Content-Length": String(Self.folderMember.count)], Self.folderMember)
            case ("/content" + Self.mountRoute + "/files/get", Self.fileRoute):
                let bytes = largeDownloadReadback == nil ? Self.document : Self.largeDocument
                guard limit == bytes.count, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Range") == nil else {
                    receipt.unexpected = true
                    throw KoofrRESTFailure.unexpectedReply
                }
                receipt.contentReads += 1
                return (200, ["Content-Length": String(bytes.count)], bytes)
            case (mountRoute + "/files/list", "path=%2F"):
                receipt.rootReads += 1
                let folders = receipt.folderPosts == 0 ? [childFolder] : [childFolder, Self.newFolder]
                let names = copies.keys.sorted().filter { copyFolder($0) == nil }
                let rows = folders + names.map { copyListingRow($0, bytes: copies[$0] ?? Data()) }
                body = #"{"files":[\#(rows.joined(separator: ","))]}"#
            case (Self.mountRoute + "/files/list", Self.childRoute):
                receipt.childReads += 1
                if let pause {
                    self.pause = nil
                    await pause()
                    try await Task.sleep(for: .seconds(10))
                }
                var rows = [largeDownloadReadback == nil ? Self.file : Self.largeRow]
                if folderDownload { rows.append(Self.folderChild) }
                rows += copies.keys.sorted().filter { copyFolder($0) != nil }.map { copyListingRow($0, bytes: copies[$0] ?? Data()) }
                if receipt.nestedPosts == 1 { rows.append(Self.copyRow(Self.nestedFileName, bytes: Data(), folder: Self.childName)) }
                body = #"{"files":[\#(rows.joined(separator: ","))]}"#
            default:
                receipt.unexpected = true
                throw KoofrRESTFailure.unexpectedReply
            }
            return (200, [:], Data(body.utf8))
        }

        private func copyListingRow(_ name: String, bytes: Data) -> String {
            let modified = 1_701_000_000_002 + originalRevisions[name, default: 0]
            return Self.copyRow(name, bytes: bytes, folder: copyFolder(name), modified: modified)
        }

        private func copyFolder(_ name: String) -> String? {
            renamesInFolder || name == Self.nestedUploadName || ((originalInFolder || receipt.moves > 0) && name == "Upload.txt")
                ? Self.childName : nil
        }

        private static func copyRow(_ name: String, bytes: Data, folder: String? = nil, modified: Int64 = 1_701_000_000_002) -> String {
            let checksum = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let parent = folder.map { "/" + $0 } ?? ""
            return #"{"name":"\#(name)","type":"file","path":"\#(parent)/\#(name)","size":\#(bytes.count),"modified":\#(modified),"hash":"\#(checksum)"}"#
        }

        private func editReply(_ request: URLRequest, address: URLComponents) throws -> (Int, [String: String], Data) {
            let second = independentOriginals && receipt.originalSaves == 1
            let name = second ? Self.secondDraftName : "Upload.txt"
            let previous = second ? Self.secondDraftOriginal : receipt.originalSaves == 0 ? Self.upload : Self.edited
            let edited = second ? Self.secondDraftEdited : receipt.originalSaves == 0 ? Self.edited : Self.editedAgain
            let modified = 1_701_000_000_002 + originalRevisions[name, default: 0]
            let hash = Insecure.MD5.hash(data: previous).map { String(format: "%02x", $0) }.joined()
            let parent = originalInFolder ? Self.childRoute : "path=%2F"
            let query = parent + "&filename=\(name)&autorename=false&overwrite=false&info=true&size=\(edited.count)"
                + "&overwriteIfSize=\(previous.count)&overwriteIfModified=\(modified)&overwriteIfHash=\(hash)"
            guard receipt.originalSaves < 2, address.percentEncodedQuery == query, request.httpBody == edited,
                  request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream", copies[name] == previous else {
                receipt.unexpected = true
                throw KoofrRESTFailure.unexpectedReply
            }
            receipt.originalSaves += 1
            originalRevisions[name, default: 0] += 1
            copies[name] = edited
            return (200, [:], Data(copyListingRow(name, bytes: edited).utf8))
        }

        private func renameReply(_ request: URLRequest, address: URLComponents) throws -> (Int, [String: String], Data) {
            let sourcePath = renamesInFolder ? Self.childRoute + "%2FUpload.txt" : "path=%2FUpload.txt"
            let name = movesToFolder ? "Upload.txt" : Self.renamedName
            let destination = (renamesInFolder || movesToFolder ? "/" + Self.childName + "/" : "/") + name
            guard address.path == "/api/v2.1/mounts/generated-own-mount/files/move",
                  address.percentEncodedQuery == sourcePath, receipt.renames == 0, receipt.moves == 0,
                  let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let source = copies["Upload.txt"], copies[Self.renamedName] == nil,
                  Set(fields.keys) == ["toMountId", "toPath", "ifSize", "ifModified", "ifHash"],
                  fields["toMountId"] as? String == "generated-own-mount",
                  fields["toPath"] as? String == destination,
                  fields["ifSize"] as? Int == source.count, fields["ifModified"] as? Int64 == 1_701_000_000_002,
                  fields["ifHash"] as? String == Insecure.MD5.hash(data: source).map({ String(format: "%02x", $0) }).joined()
            else { receipt.unexpected = true; throw KoofrRESTFailure.unexpectedReply }
            if movesToFolder {
                receipt.moves += 1
            } else {
                receipt.renames += 1
                copies["Upload.txt"] = nil
                copies[name] = source
            }
            return (200, [:], Data(#"{"name":"\#(name)"}"#.utf8))
        }

        private func copyReply(_ request: URLRequest, address: URLComponents) throws -> (Int, [String: String], Data) {
            let nested = address.percentEncodedQuery == Self.childRoute + "&filename=" + Self.nestedFileName + "&info=true&autorename=false"
            let nestedUpload = address.percentEncodedQuery == Self.childRoute + "&filename=" + Self.nestedUploadName
                + "&info=true&autorename=false&overwrite=false"
            guard address.path == "/content" + mountRoute + "/files/put",
                  let name = nested ? (receipt.nestedPosts == 0 ? Self.nestedFileName : nil) : nestedUpload ? Self.nestedUploadName : Self.copyNames.first(where: {
                      address.percentEncodedQuery == "path=%2F&filename=" + $0 + "&info=true&autorename=false"
                  }), copies[name] == nil, let mime = request.value(forHTTPHeaderField: "Content-Type"),
                  mime.hasPrefix("multipart/form-data; boundary=") else {
                receipt.unexpected = true
                throw KoofrRESTFailure.unexpectedReply
            }
            let expected = switch name {
            case "Upload.txt", "Dropped.txt", Self.duplicateName, "BatchOne.txt", "BatchTwo.txt", Self.nestedUploadName: Self.upload
            case "Pane.txt": Self.largeUpload
            case "Edited.txt": Self.edited
            default: Data()
            }
            let boundary = mime.dropFirst("multipart/form-data; boundary=".count)
            var form = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\n"
                + "Content-Type: application/octet-stream\r\n\r\n").utf8)
            form.append(expected)
            form.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            guard request.httpBody == form else { throw KoofrRESTFailure.unexpectedReply }
            if nested {
                receipt.nestedPosts += 1
                return (200, [:], Data(Self.copyRow(name, bytes: expected, folder: Self.childName).utf8))
            }
            copies[name] = expected
            receipt.copyPosts += 1
            if losesFirstCopyReply, receipt.copyPosts == 1 { throw KoofrRESTFailure.unavailable }
            return (200, [:], Data(Self.copyRow(name, bytes: expected, folder: nestedUpload ? Self.childName : nil).utf8))
        }
    }
}
#endif
