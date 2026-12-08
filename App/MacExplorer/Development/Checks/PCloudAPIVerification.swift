#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

@MainActor enum PCloudAPIVerification {
    static func runColdActivity(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated pCloud Activity window")
        }
        let wire = Wire(losesFirstUploadReply: true)
        let region = try PCloudRESTRegion(locationID: 2, hostname: "eapi.pcloud.com")
        let state = root.appendingPathComponent("pcloud-cold-activity-state", isDirectory: true)
        let history = PCloudRESTFileUploadHistory(stateDirectory: state)
        let name = Wire.coldUploadName
        let file = root.appendingPathComponent(name)
        try await Task.detached { try Wire.upload.write(to: file, options: .withoutOverwriting) }.value
        try await AppStoragePreparation.owner(for: state).prepare()

        func connect(writing: Bool) throws -> PCloudRESTSession {
            try PCloudRESTSession(region: region, oauthUserID: 47, accessToken: Wire.token, allowingFileUpload: writing,
                allowingNestedLocalUploads: writing,
                generatedRequest: { try await wire.receive($0, limit: $1) })
        }
        let writer = try connect(writing: true)
        let original = try await recordNestedUpload(writer, from: browser, window: window, file: file, history: history)

        let cold = try connect(writing: false)
        let page = try await cold.openRoot()
        let baseline = await (wire.transportRequests, wire.mutationAttempts, wire.uploadPosts, wire.uploadReadbacks)
        try UIVerification.require(baseline.1 == 1 && baseline.2 == 1 && baseline.3 == 0
            && !page.items.contains { $0.name == name }, "The one unacknowledged file did not stay in the nested pCloud folder")
        let tab = PCloudAPITabController(session: cold, root: page, savedShortcut: nil)
        tab.historyForVerification = .init(stateDirectory: state)
        tab.uploadHistoryForVerification = history
        tab.renameHistoryForVerification = .init(stateDirectory: state)
        let localID = browser.activeID
        guard browser.installPCloudAPITab(tab, nickname: nil) else {
            await cold.disconnect()
            throw UIVerification.Failure(message: "Could not reconnect the generated pCloud account")
        }
        let remoteID = browser.activeID

        func expectPassiveActivity(_ message: String) async throws {
            try UIVerification.require(tab.isCheckingActivity, "The pCloud visit did not schedule a private Activity check")
            try await UIVerification.waitUntil(message) {
                browser.currentPCloudAPITab === tab && tab.page?.id == page.id && !tab.isLoading && !tab.isCheckingActivity
                    && tab.activityAvailable && !tab.activityUnavailable && browser.statusContextButton.title == "Activity…"
                    && !browser.statusContextButton.isHidden && window.attachedSheet == nil
            }
            try UIVerification.require(await wire.transportRequests == baseline.0, "Passive pCloud Activity contacted the provider")
        }
        func controls() -> [NSView] { window.attachedSheet?.contentView.map(UIVerification.viewTree(from:)) ?? [] }
        func checkButton() -> NSButton? { controls().compactMap { $0 as? NSButton }.first { $0.title == "Check Result" } }
        func drain() async {
            await tab.disconnect(refreshingCloudLocations: false)
            browser.closeTab(id: remoteID)
        }

        do {
            try await expectPassiveActivity("Restore pCloud Activity on the fresh connection")
            browser.selectTab(localID)
            try await UIVerification.waitUntil("Hide pCloud Activity in the local tab") {
                browser.currentPCloudAPITab == nil
                    && (browser.statusContextButton.isHidden || browser.statusContextButton.title != "Activity…")
            }
            browser.selectTab(remoteID)
            try await expectPassiveActivity("Restore pCloud Activity when returning to the same listing")

            tab.reviewActivity()
            try await UIVerification.waitUntil("Show the recorded pCloud upload in the native Activity sheet") { checkButton() != nil }
            guard let check = checkButton(), let rows = controls().compactMap({ $0 as? NSPopUpButton }).first else {
                throw UIVerification.Failure(message: "Missing the native pCloud Activity controls")
            }
            try UIVerification.require(rows.itemTitles == ["File Upload · \(name) · Work › Nested"] && check.isEnabled,
                "pCloud Activity did not offer the exact retained upload")
            try UIVerification.require(await wire.transportRequests == baseline.0, "Opening pCloud Activity performed a remote check")
            check.performClick(nil)
            try await UIVerification.waitUntil("Report matching current bytes while leaving the pCloud upload unconfirmed") {
                window.attachedSheet == nil && !tab.isLoading && !tab.isCheckingActivity && tab.activityAvailable
                    && tab.notice == "The current file “\(name)” matches the upload bytes. The upload is still unconfirmed."
            }
            let retained = try await cold.fileUploadActivity(in: page, history: history)
            let final = await (wire.transportRequests, wire.mutationAttempts, wire.uploadPostAttempts, wire.uploadReadbacks)
            try UIVerification.require(final.0 > baseline.0 && final.1 == 1 && final.2 == 1 && final.3 == 1
                && retained.entries.map(\.id) == [original.id] && browser.statusContextButton.title == "Activity…",
                "Checking pCloud did not independently read one file and preserve the unresolved record without replay")
            let evidence = ["coldActivity": true, "returnToVisit": true, "noPassiveProviderRequests": true,
                            "checkedCurrentBytes": true, "requestStillUnconfirmed": true, "retainedRecord": true,
                            "uploadsSubmitted": final.2, "bodyReadbacks": final.3, "nestedNativeUpload": true] as [String: Any]
            try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/pcloud-cold-activity.json"),
                options: .withoutOverwriting)
        } catch {
            await drain()
            throw error
        }
        await drain()
    }

    private static func recordNestedUpload(_ session: PCloudRESTSession, from browser: BrowserViewController, window: NSWindow,
                                           file: URL, history: PCloudRESTFileUploadHistory) async throws -> PCloudRESTFileUploadReview {
        let tab = PCloudAPITabController(session: session, root: try await session.openRoot(), savedShortcut: nil)
        tab.uploadHistoryForVerification = history
        tab.uploadSourceForVerification = { file }
        try UIVerification.require(browser.installPCloudAPITab(tab, nickname: nil), "Open the owned pCloud upload connection")
        let active = browser.activeID
        defer {
            tab.uploadSourceForVerification = nil
            browser.closeTab(id: active)
        }
        browser.focusBrowserContent()
        for folder in ["Work", "Nested"] {
            guard let index = tab.page?.items.firstIndex(where: { $0.name == folder && $0.folderID != nil }) else {
                throw UIVerification.Failure(message: "Missing the checked folder for the generated upload")
            }
            tab.listing.selectSourceIndex(index)
            browser.openSelection(nil)
            try await UIVerification.waitUntil("Open the exact pCloud upload folder") {
                tab.page?.location.name == folder && !tab.isLoading
            }
        }
        let upload = #selector(BrowserViewController.uploadPCloudFile(_:))
        let action = BrowserMenus.item("Upload Files to pCloud…", upload, target: browser)
        try UIVerification.require(tab.canUploadFile && tab.page?.canUploadLocalFiles == true
            && tab.page?.canOfferFolderCreation == false && tab.page?.canOfferFileUpload == false
            && browser.validateMenuItem(action) && NSApp.sendAction(upload, to: browser, from: action),
            "Nested local Upload was unavailable or granted another write action")
        try await answerNameReview(in: window, button: "Upload Copy", name: file.lastPathComponent)
        try await UIVerification.waitUntil("Keep the unanswered nested upload in Activity") {
            !tab.isLoading && tab.activityAvailable && window.attachedSheet == nil
        }
        guard let page = tab.page,
              let record = try await session.fileUploadActivity(in: page, history: history).entries.first,
              record.name == file.lastPathComponent else {
            throw UIVerification.Failure(message: "The accepted generated upload did not retain its unconfirmed record")
        }
        await tab.disconnect(refreshingCloudLocations: false)
        return record
    }

    static func runGroupUpload(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isVerificationSession, !browser.isControlledVerification, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated pCloud upload window")
        }
        let release = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        let wire = Wire(groupRelease: release)
        let region = try PCloudRESTRegion(locationID: 2, hostname: "eapi.pcloud.com")
        let session = try PCloudRESTSession(region: region, oauthUserID: 47, accessToken: Wire.token, allowingFileUpload: true,
            generatedRequest: { try await wire.receive($0, limit: $1) })
        let tab = PCloudAPITabController(session: session, root: try await session.openRoot(), savedShortcut: nil)
        let state = root.appendingPathComponent("pcloud-group-state", isDirectory: true)
        try await AppStoragePreparation.owner(for: state).prepare()
        tab.uploadHistoryForVerification = .init(stateDirectory: state)
        let files = Wire.groupFiles.map { root.appendingPathComponent($0.name) }
        try await Task.detached {
            for (file, item) in zip(files, Wire.groupFiles) { try item.bytes.write(to: file, options: .withoutOverwriting) }
        }.value
        let priorApplication = NSWorkspace.shared.frontmostApplication
        defer { if NSApp.isActive { priorApplication?.activate(options: []) } }
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await UIVerification.waitUntil("Focus the generated pCloud upload window") { window.isKeyWindow }
        try UIVerification.require(browser.installPCloudAPITab(tab, nickname: "Generated pCloud"), "Open the checked pCloud root")
        browser.focusBrowserContent()
        let previousBoard = browser.transferPasteboard, board = NSPasteboard.withUniqueName()
        browser.transferPasteboard = board
        defer { browser.transferPasteboard = previousBoard; board.releaseGlobally() }
        try UIVerification.require(BrowserClipboard.write(nil, urls: files, to: board), "Copy the generated upload group")

        func controls() -> [NSView] { window.attachedSheet?.contentView.map(UIVerification.viewTree(from:)) ?? [] }
        func button(_ title: String) -> NSButton? { controls().compactMap { $0 as? NSButton }.first { $0.title == title } }
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        let command = BrowserMenus.item("Paste", paste, target: browser)
        try UIVerification.require(browser.validateMenuItem(command) && NSApp.sendAction(paste, to: browser, from: command),
            "A generated multi-file Paste was refused")
        try await UIVerification.waitUntil("Show one native review for both pCloud uploads") { button("Cancel") != nil }
        let names = controls().compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")
        try UIVerification.require(Wire.groupFiles.allSatisfy { names.contains($0.name) }, "The review omitted an upload")
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the group review") { window.attachedSheet == nil && tab.canUploadFile }
        try UIVerification.require(await wire.uploadPostAttempts == 0, "Cancelling the group wrote to pCloud")

        let drop = FixtureDraggingInfo(board: board, source: nil, sequence: 942, allowed: .copy)
        try UIVerification.require(tab.listing.tableView(tab.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
            && tab.listing.tableView(tab.table, acceptDrop: drop, row: -1, dropOperation: .on), "The pCloud pane refused the generated group drop")
        try await UIVerification.waitUntil("Show the group drag review") { button("Upload")?.isEnabled == true }
        button("Upload")?.performClick(nil)
        try await UIVerification.waitUntil("Show upload progress and let the first file wait") {
            tab.isLoading && tab.transferProgress == .init(completed: 0, total: Wire.groupFiles.count)
        }
        await release.release()
        try await UIVerification.waitUntil("List both separately verified uploads") {
            !tab.isLoading && tab.transferProgress == nil && tab.notice == "Verified 2 of 2 uploads."
                && Wire.groupFiles.allSatisfy { file in tab.page?.items.contains { $0.name == file.name } == true }
        }
        let result = await (wire.uploadPostAttempts, wire.uploadPosts, wire.uploadReadbacks)
        let sourcesIntact = try await Task.detached {
            try zip(files, Wire.groupFiles).allSatisfy { try Data(contentsOf: $0.0) == $0.1.bytes }
        }.value
        try UIVerification.require(result == (2, 2, 2) && sourcesIntact && !tab.activityAvailable,
            "The group did not keep both originals and verify each file exactly once")
        let receipt = ["oneReview": true, "cancelledWithoutWrite": true, "groupDrop": true, "progress": true, "checkedFiles": 2] as [String: Any]
        try JSONSerialization.data(withJSONObject: receipt).write(to: root.appendingPathComponent("evidence/pcloud-group-upload.json"),
            options: .withoutOverwriting)
        await session.disconnect()
    }

    static func run(in browser: BrowserViewController, root: URL) async throws {
        let app = ApplicationPCloudAPI.shared
        app.generatedVault = .init(backend: GeneratedCloudLoginKeychain())
        func clearGeneratedConnection() async {
            await app.closeAndDrain()
            app.resetGeneratedShortcuts()
            app.generatedReconnectRequest = nil
            app.generatedVault = nil
        }
        do { try await checkJourney(in: browser, root: root, app: app) }
        catch { await clearGeneratedConnection(); throw error }
        await clearGeneratedConnection()
        try UIVerification.require(!app.hasManagedSession, "Closing pCloud left work to drain")
        try await runFolderUpload(in: browser, root: root)
    }

    private static func runFolderUpload(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.viewIfLoaded?.window else {
            throw UIVerification.Failure(message: "Missing the generated pCloud folder upload window")
        }
        let folderName = "Generated Folder Upload"
        let wire = Wire(groupFolderName: folderName)
        let region = try PCloudRESTRegion(locationID: 2, hostname: "eapi.pcloud.com")
        let session = try PCloudRESTSession(region: region, oauthUserID: 47, accessToken: Wire.token,
            allowingFolderCreation: true, allowingFileUpload: true, allowingNestedLocalUploads: true,
            generatedRequest: { try await wire.receive($0, limit: $1) })
        let local = root.appendingPathComponent(folderName, isDirectory: true)
        let state = root.appendingPathComponent("pcloud-folder-upload-state", isDirectory: true)
        try await Task.detached {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            for file in Wire.groupFiles { try file.bytes.write(to: local.appendingPathComponent(file.name), options: .withoutOverwriting) }
        }.value
        try await AppStoragePreparation.owner(for: state).prepare()
        let tab = PCloudAPITabController(session: session, root: try await session.openRoot(), savedShortcut: nil)
        tab.historyForVerification = .init(stateDirectory: state)
        tab.uploadHistoryForVerification = .init(stateDirectory: state)
        tab.uploadFolderForVerification = { local }
        try UIVerification.require(browser.installPCloudAPITab(tab, nickname: "Generated pCloud"), "Open the checked pCloud upload target")
        let id = browser.activeID
        defer { browser.closeTab(id: id) }
        browser.focusBrowserContent()
        func controls() -> [NSView] { window.attachedSheet?.contentView.map(UIVerification.viewTree(from:)) ?? [] }
        func button(_ title: String) -> NSButton? { controls().compactMap { $0 as? NSButton }.first { $0.title == title } }

        let priorBoard = browser.transferPasteboard, board = NSPasteboard.withUniqueName()
        browser.transferPasteboard = board
        defer { browser.transferPasteboard = priorBoard; board.releaseGlobally() }
        try UIVerification.require(BrowserClipboard.write(nil, urls: [local], to: board), "Copy the generated folder")
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        let pasteItem = BrowserMenus.item("Paste", paste, target: browser)
        try UIVerification.require(browser.validateMenuItem(pasteItem) && NSApp.sendAction(paste, to: browser, from: pasteItem),
            "The pCloud pane refused a copied local folder")
        try await UIVerification.waitUntil("Review a pasted local folder before creating it in pCloud") { button("Upload Folder") != nil }
        let review = controls().compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")
        try UIVerification.require(Wire.groupFiles.allSatisfy { review.contains($0.name) }, "The folder review omitted a local file")
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the pCloud folder review without creating anything") {
            window.attachedSheet == nil && tab.canUploadLocalFolder
        }
        try UIVerification.require(await wire.mutationAttempts == 0, "Cancelling the folder review mutated pCloud")

        let drop = FixtureDraggingInfo(board: board, source: nil, sequence: 947, allowed: .copy)
        try UIVerification.require(tab.listing.tableView(tab.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
            && tab.listing.tableView(tab.table, acceptDrop: drop, row: -1, dropOperation: .on), "The pCloud pane refused a single folder drop")
        try await UIVerification.waitUntil("Review a dropped local folder") { button("Upload Folder") != nil }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the generated pCloud folder drop") { window.attachedSheet == nil && tab.canUploadLocalFolder }
        try UIVerification.require(await wire.mutationAttempts == 0, "Cancelling the folder drop mutated pCloud")

        let action = #selector(BrowserViewController.uploadPCloudFolder(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "The native File menu omitted Upload Folder to pCloud")
        }
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The pCloud folder command could not open the review")
        try await answerNameReview(in: window, button: "Upload Folder", name: folderName)
        try await UIVerification.waitUntil("Settle the pCloud folder upload") { tab.canUploadLocalFolder && tab.notice != nil }
        let totals = await (wire.mutationAttempts, wire.uploadPosts, wire.uploadReadbacks)
        let originals = try await Task.detached {
            try Wire.groupFiles.allSatisfy { try Data(contentsOf: local.appendingPathComponent($0.name)) == $0.bytes }
        }.value
        try UIVerification.require(totals == (3, 2, 2) && originals && !tab.activityAvailable
            && tab.notice == "Uploaded “\(folderName)” to pCloud."
            && tab.page?.items.contains { $0.name == folderName && $0.folderID == 80 } == true,
            "The pCloud folder upload did not settle as verified (mutations \(totals.0), uploads \(totals.1), readbacks \(totals.2))")
        let evidence = ["fileMenu": true, "pasteReviewed": true, "injectedDropReviewed": true, "cancelledWithoutWrite": true,
                        "checkedFolders": 1, "checkedFiles": 2, "originalsPreserved": true] as [String: Any]
        try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/pcloud-folder-upload.json"),
            options: .withoutOverwriting)
        await tab.disconnect(refreshingCloudLocations: false)
    }

    private static func checkJourney(in browser: BrowserViewController, root: URL, app: ApplicationPCloudAPI) async throws {
        guard let window = browser.viewIfLoaded?.window else { throw UIVerification.Failure(message: "Missing pCloud browser window") }
        let wire = Wire(downloadReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease(),
                        revisionReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease(),
                        uploadReadbackRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease())
        app.generatedReconnectRequest = { request, limit in try await wire.receive(request, limit: limit) }
        let nickname = "Generated saved pCloud"
        var approvals = 0
        func signIn() {
            app.showGenerated(from: browser, authorize: { expected, _ in
                approvals += 1
                return try generatedReply(to: expected, user: 47, token: Wire.token)
            }, makeSession: { grant, flags, trash in
                try PCloudRESTSession(grant: grant, allowingFolderCreation: flags, allowingFileUpload: flags,
                    allowingFileTrash: trash, generatedRequest: { request, limit in
                    try await wire.receive(request, limit: limit)
                })
            })
        }
        func button(_ name: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == name }
        }
        signIn()
        try await UIVerification.waitUntil("Present the pCloud connection review") { button("Cancel") != nil }
        let writes = "Allow creating folders and uploading copies"
        let moveToTrash = "Allow moving files to pCloud Trash"
        try UIVerification.require(button(writes)?.state == .off, "pCloud write access was preselected")
        try UIVerification.require(button(moveToTrash)?.state == .off, "pCloud Trash access was preselected")
        try UIVerification.require(button("Remember this pCloud sign-in on this Mac")?.state == .off,
            "Remembering pCloud was preselected or unavailable in the generated form")
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the initial pCloud connection") { !app.hasManagedSession && window.attachedSheet == nil }
        let readsOnCancel = await wire.requests
        try UIVerification.require(approvals == 0 && readsOnCancel == 0 && app.shortcuts(in: browser).isEmpty,
            "Cancelling pCloud opened consent, used provider data, or saved a credential")
        signIn()
        try await UIVerification.waitUntil("Present the pCloud connection review again") { button("Connect") != nil }
        guard let review = window.attachedSheet?.contentView,
              let nameField = UIVerification.viewTree(from: review).compactMap({ $0 as? NSTextField })
                .first(where: { $0.identifier?.rawValue == "pcloud-api-nickname" }),
              let remember = button("Remember this pCloud sign-in on this Mac"), remember.state == .off else {
            throw UIVerification.Failure(message: "Missing optional pCloud saved name and sign-in controls")
        }
        nameField.stringValue = nickname
        remember.performClick(nil)
        button(writes)?.performClick(nil)
        button(moveToTrash)?.performClick(nil)
        button("Connect")?.performClick(nil)
        try await UIVerification.waitUntil("Open the checked native pCloud root") { browser.currentPCloudAPITab?.page?.location.isRoot == true }
        guard let tab = browser.currentPCloudAPITab, let shortcut = app.shortcuts(in: browser).first else {
            throw UIVerification.Failure(message: "Missing pCloud session owner or saved connection")
        }
        try UIVerification.require(shortcut.nickname == nickname && tab.savedShortcut == shortcut
            && app.shortcuts(in: browser) == [shortcut], "pCloud did not keep the named slot with the live tab")
        let tabID = browser.activeID
        defer { if browser.tabs.contains(where: { $0.id == tabID }) { browser.closeTab(id: tabID) } }
        tab.historyForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        try UIVerification.require(approvals == 1 && browser.breadcrumbLocations == [.pCloudAPI(tab.root)]
            && browser.cloudStorageLocationRows.contains(where: { $0.location == .pCloudAPI(tab.root) }),
            "The signed consent route didn’t load the same pCloud root in the browser and sidebar")
        try UIVerification.require(browser.statusContext.stringValue.contains("generated@pcloud.example")
            && browser.statusStorage.usage?.used == 8192 && browser.statusStorage.usage?.limit == 32768,
            "The footer did not show the account and reported storage from the checked pCloud session")
        try await verifyFolderNavigation(in: browser, tab: tab)
        try await verifyFolderCreation(in: browser, tab: tab, window: window, wire: wire)
        try await verifyFolderRename(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyFileActions(in: browser, tab: tab, window: window, root: root, shortcut: shortcut, wire: wire)
        let trashHistory = PCloudRESTFileTrashHistory(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        try await verifyFileTrash(in: browser, tab: tab, window: window, history: trashHistory, wire: wire)

        let firstConnection = tab.root.connectionID
        browser.closeTab(id: tabID)
        await app.closeAndDrain()
        try UIVerification.require(!app.hasManagedSession && app.shortcuts(in: browser) == [shortcut],
            "Closing the pCloud tab did not drain its session or retain the saved shortcut")
        try await verifySavedReconnect(in: browser, window: window, shortcut: shortcut, wire: wire, firstConnection: firstConnection)
        guard let reopened = browser.currentPCloudAPITab, let page = reopened.page else {
            throw UIVerification.Failure(message: "Missing reconnected pCloud listing for Trash Activity")
        }
        reopened.trashHistoryForVerification = trashHistory
        let beforeActivity = await wire.transportRequests
        reopened.checkLocalActivity()
        try await UIVerification.waitUntil("Restore pCloud Trash Activity after reconnect") {
            reopened.activityAvailable && !reopened.isCheckingActivity && window.attachedSheet == nil
        }
        let retained = try await reopened.session.pendingFileTrash(in: page, history: trashHistory)
        try UIVerification.require(retained.count == 1 && retained.first?.name == "Generated Large.bin"
            && !page.items.contains(where: { $0.id == "f52" || $0.id == "f54" }), "The reopened pCloud page lost the retained Trash record")
        let afterActivity = await wire.transportRequests
        try UIVerification.require(afterActivity == beforeActivity, "Passive pCloud Trash Activity contacted the provider")
        reopened.reviewActivity()
        try await UIVerification.waitUntil("Open the native pCloud Trash Activity review") { button("Check Result") != nil }
        guard let view = window.attachedSheet?.contentView,
              let choices = UIVerification.viewTree(from: view).compactMap({ $0 as? NSPopUpButton }).first,
              choices.item(withTitle: "Move to Trash · Generated Large.bin") != nil else {
            throw UIVerification.Failure(message: "The native pCloud Activity omitted the retained Trash request")
        }
        choices.selectItem(withTitle: "Move to Trash · Generated Large.bin")
        button("Check Result")?.performClick(nil)
        try await UIVerification.waitUntil("Verify the recorded pCloud file in Trash after reconnect") {
            reopened.notice == "pCloud shows “Generated Large.bin” in Trash." && !reopened.isLoading
        }
        let submitted = await wire.trashSubmissions
        try UIVerification.require(submitted == [52, 54], "pCloud Activity resubmitted a Trash operation")
        try UIVerification.require(approvals == 1, "Opening the saved pCloud session requested consent again")
        browser.closeTab(id: browser.activeID)
    }

    private static func verifyFileTrash(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                        history: PCloudRESTFileTrashHistory, wire: Wire) async throws {
        tab.trashHistoryForVerification = history
        window.makeKey()
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.trashSelection(_:))
        guard let commandItem = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)),
              commandItem.title == "Move to pCloud Trash…" else {
            throw UIVerification.Failure(message: "Missing the native File menu’s pCloud Trash command")
        }
        func button(_ name: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == name }
        }
        func submit(_ id: String, confirming: Bool) async throws {
            guard let index = tab.page?.items.firstIndex(where: { $0.id == id }) else {
                throw UIVerification.Failure(message: "Missing the generated pCloud file to move to Trash")
            }
            tab.listing.selectSourceIndex(index)
            try UIVerification.require(browser.validateMenuItem(commandItem) && NSApp.sendAction(command, to: browser, from: commandItem),
                "The native File menu declined the checked pCloud file")
            try await UIVerification.waitUntil("Show the pCloud Trash confirmation") { button("Move to Trash") != nil }
            button(confirming ? "Move to Trash" : "Cancel")?.performClick(nil)
        }
        let bodyReads = await (wire.contentReads, wire.largeContentReads)
        try await submit("f52", confirming: false)
        try await UIVerification.waitUntil("Settle the cancelled pCloud Trash confirmation") { tab.canMoveSelectedFileToTrash }
        let cancelled = await wire.trashSubmissions
        try UIVerification.require(cancelled.isEmpty, "Cancel submitted the pCloud Trash request")
        try await submit("f52", confirming: true)
        try await UIVerification.waitUntil("Verify the pCloud Trash move and refresh the listing") {
            tab.notice == "Moved “Generated Note.txt” to pCloud Trash." && tab.page?.items.contains(where: { $0.id == "f52" }) == false
        }
        try await submit("f54", confirming: true)
        try await UIVerification.waitUntil("Keep the uncertain pCloud move in Activity") {
            tab.notice?.contains("move to Trash is unconfirmed") == true && tab.activityAvailable
        }
        let completed = await (wire.trashSubmissions, wire.contentReads, wire.largeContentReads)
        try UIVerification.require(completed.0 == [52, 54] && completed.1 == bodyReads.0 && completed.2 == bodyReads.1,
            "pCloud Trash read file content or submitted an unexpected write")
    }

    private static func verifyFolderNavigation(in browser: BrowserViewController, tab: PCloudAPITabController) async throws {
        tab.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the named pCloud folder") { tab.page?.location.name == "Work" }
        tab.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the checked nested pCloud folder") { tab.page?.location.name == "Nested" }
        try UIVerification.require(!browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
            && browser.breadcrumbLocations.count == 3, "The nested folder acquired create authority or lost the path")
        browser.goBack(nil)
        try await UIVerification.waitUntil("Reopen the checked pCloud parent") { tab.page?.location.name == "Work" }
        browser.goUp(nil)
        try await UIVerification.waitUntil("Return to the checked pCloud root") { tab.page?.location.isRoot == true }
    }

    private static func verifyFolderCreation(in browser: BrowserViewController, tab: PCloudAPITabController,
                                             window: NSWindow, wire: Wire) async throws {
        window.makeKey()
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.createFolder(_:))
        func button(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        func submitName(_ name: String?, confirming: Bool) async throws {
            guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
                throw UIVerification.Failure(message: "Missing the native pCloud New Folder command")
            }
            try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
                "The File menu declined the checked pCloud folder action")
            try await UIVerification.waitUntil("Show the pCloud New Folder sheet") { button("Create Folder") != nil }
            if let name, let view = window.attachedSheet?.contentView,
               let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField }).first(where: \.isEditable) {
                field.stringValue = name
                field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            }
            let action = button(confirming ? "Create Folder" : "Cancel")
            try UIVerification.require(action?.isEnabled == true, "The generated pCloud folder response was disabled")
            action?.performClick(nil)
            try await UIVerification.waitUntil("Settle the pCloud folder request") {
                window.attachedSheet == nil && !tab.isLoading && tab.canCreateFolder
            }
        }

        try await submitName(nil, confirming: false)
        let cancelled = await wire.submissions
        try UIVerification.require(cancelled.isEmpty, "Cancelling the folder sheet submitted a pCloud write")
        try await submitName("Generated Folder", confirming: true)
        try UIVerification.require(tab.page?.items.contains(where: { $0.name == "Generated Folder" }) == true
            && tab.notice?.hasPrefix("Created") == true, "The verified folder did not appear in the pCloud browser")
        try await submitName("Unconfirmed Folder", confirming: true)
        try UIVerification.require(tab.activityAvailable && tab.notice?.contains("unconfirmed") == true,
            "The lost folder reply did not leave pCloud Activity")
        try UIVerification.require(browser.statusContextButton.title == "Activity…", "The pCloud footer didn’t expose the retained request")
        tab.reviewActivity()
        try await UIVerification.waitUntil("Show the retained pCloud Activity") { button("Check Name") != nil }
        button("Check Name")?.performClick(nil)
        try await UIVerification.waitUntil("Check the existing pCloud folder name without resubmitting") {
            tab.notice == "A folder with that name is visible now." && !tab.isLoading
        }
        let submitted = await wire.submissions
        try UIVerification.require(submitted == ["Generated Folder", "Unconfirmed Folder"], "pCloud Activity repeated a submitted write")
    }

    private static func verifyFileActions(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                          root: URL, shortcut: ApplicationPCloudAPI.Shortcut, wire: Wire) async throws {
        try await verifyFolderDownload(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyDownload(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyUpload(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyRevisionHistory(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyNewFile(in: browser, tab: tab, window: window, wire: wire)
        try await verifyEditorCopy(in: browser, tab: tab, window: window, root: root, wire: wire)
        try await verifyRevisionCopy(in: browser, tab: tab, window: window, wire: wire)
        try await verifyDuplicate(in: browser, tab: tab, window: window, wire: wire)
        try await verifyPaneCopy(in: browser, source: tab, window: window, root: root, shortcut: shortcut, wire: wire)
        try await verifyTrash(in: browser, tab: tab, window: window, wire: wire)
        guard let dropIndex = tab.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing the selected pCloud file for pane Copy")
        }
        try await OperationAccessRecoveryVerification.verifySingleCloudFileDrop(in: browser, listing: tab.listing,
            source: tab.localFileDrag, root: root, provider: "pCloud", sourceIndex: dropIndex, name: "Generated Note.txt",
            bytes: Wire.download, readCount: { await wire.contentReads }, settled: { !tab.isLoading }, status: { tab.notice })
    }

    private static func verifySavedReconnect(in browser: BrowserViewController, window: NSWindow,
                                             shortcut: ApplicationPCloudAPI.Shortcut, wire: Wire,
                                             firstConnection: UUID) async throws {
        browser.navigate(to: .computer)
        browser.updateSidebarVolumes()
        window.makeKey()
        browser.focusBrowserContent()
        guard let network = browser.sidebarLayout.root(for: .servers) ?? browser.sidebarRoots.first(where: { $0.title == "Network" }),
              let saved = network.children?.first(where: { $0.action == .openSavedPCloudAPI(shortcut) }) else {
            throw UIVerification.Failure(message: "The saved pCloud connection was missing from the Sidebar")
        }
        let target = BrowserCloudConnectionTile.Target.savedPCloudAPI(shortcut)
        try UIVerification.require(saved.title == shortcut.nickname && browser.outlineView(browser.outline, shouldSelectItem: saved)
            && browser.volumeBrowser.connectedServers.onCloudMenu?(target)?.item(withTitle: "Manage Connection…") != nil,
            "The named pCloud entry did not reach the Sidebar and This Mac")
        let beforeReconnect = await wire.accountReads
        try UIVerification.require(browser.volumeBrowser.connectedServers.onOpenCloud?(target) == true,
            "This Mac did not open the selected pCloud shortcut")
        try await UIVerification.waitUntil("Open the saved pCloud root on a fresh connection") {
            browser.currentPCloudAPITab?.savedShortcut == shortcut && browser.currentPCloudAPITab?.page?.location.isRoot == true
        }
        let afterReconnect = await wire.accountReads
        try UIVerification.require(browser.currentPCloudAPITab?.root.connectionID != firstConnection
            && browser.currentPCloudAPITab?.page?.canOfferFolderCreation == true
            && browser.currentPCloudAPITab?.page?.canOfferFileUpload == true
            && browser.currentPCloudAPITab?.page?.canOfferFileTrash == true
            && afterReconnect == beforeReconnect + 1
            && browser.statusStorage.usage?.used == 8192 && browser.statusStorage.usage?.limit == 32768
            && window.attachedSheet == nil,
            "The saved pCloud session failed to reverify the account and restore the explicit creation choice")
    }

    private static func generatedReply(to consent: PCloudRESTConsent, user: UInt64, token: String) throws -> URL {
        let request = URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false)
        guard request?.host == "my.pcloud.com", let state = request?.queryItems?.first(where: { $0.name == "state" })?.value
        else { throw PCloudRESTConsentFailure.invalidReply }
        var reply = URLComponents()
        reply.scheme = consent.callbackScheme
        reply.host = "oauth2redirect"
        reply.percentEncodedFragment = "state=\(state)&locationid=2&hostname=eapi.pcloud.com&uid=\(user)&access_token=\(token)&token_type=bearer"
        guard let url = reply.url else { throw PCloudRESTConsentFailure.invalidReply }
        return url
    }

    private static func verifyRevisionHistory(in browser: BrowserViewController, tab: PCloudAPITabController,
                                              window: NSWindow, root: URL, wire: Wire) async throws {
        guard let index = tab.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing pCloud version history fixture")
        }
        let command = #selector(BrowserViewController.showPCloudRevisionHistory(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing pCloud Version History command")
        }
        tab.listing.selectSourceIndex(index)
        let bytesBefore = await wire.contentReads
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The native version history menu refused the selected file")
        try await UIVerification.waitUntil("Show pCloud version metadata in a native sheet") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet else { throw UIVerification.Failure(message: "The history sheet was never presented") }
        window.endSheet(sheet, returnCode: .cancel)
        try await UIVerification.waitUntil("Dismiss pCloud version metadata") { tab.canShowFileProperties }
        let readings = await (wire.revisionReads, wire.contentReads, wire.uploadPosts)
        try UIVerification.require(readings.0 == 1 && readings.1 == bytesBefore && readings.2 == 1,
            "Version history fetched file content or submitted a mutation")

        try UIVerification.require(NSApp.sendAction(command, to: browser, from: item),
            "Reopen pCloud Version History for its read-only action")
        try await UIVerification.waitUntil("Show the pCloud read-only version action") { window.attachedSheet != nil }
        guard let content = window.attachedSheet?.contentView,
              let open = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: {
                  $0.title == "Open Read-Only Version" && $0.isEnabled
              }) else { throw UIVerification.Failure(message: "Missing pCloud Open Read-Only Version") }
        open.performClick(nil)
        try await UIVerification.waitUntil("Open the exact checked pCloud revision") { tab.revisionSnapshotForVerification != nil }
        guard let snapshot = tab.revisionSnapshotForVerification else {
            throw UIVerification.Failure(message: "The pCloud revision snapshot was never installed")
        }
        let contentResults = await (wire.revisionReads, wire.revisionContentReads, wire.contentReads, wire.uploadPosts)
        try UIVerification.require(snapshot.capturedContents?.encoded == Wire.revision
            && !snapshot.window.surface.textView.isEditable && contentResults.0 == 4 && contentResults.1 == 1
            && contentResults.2 == bytesBefore && contentResults.3 == 1,
            "The snapshot must show only the verified older bytes and grant no editing or upload")
        await snapshot.closeAndDrain()
        try await verifyRevisionDownload(in: browser, tab: tab, window: window, root: root, command: item, wire: wire)
        try await verifyRevisionComparison(in: browser, tab: tab, window: window, root: root, command: item, wire: wire)
    }

    private static func verifyRevisionComparison(in browser: BrowserViewController, tab: PCloudAPITabController,
        window: NSWindow, root: URL, command: NSMenuItem, wire: Wire) async throws {
        guard let index = tab.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing the pCloud comparison source")
        }
        window.makeKey()
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(index)
        let before = await (wire.revisionContentReads, wire.contentReads, wire.mutationAttempts)
        let action = #selector(BrowserViewController.showPCloudRevisionHistory(_:))
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open pCloud Version History to compare")
        func compareButton() -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }
                .first { $0.title == "Compare to Current" && $0.isEnabled }
        }
        try await UIVerification.waitUntil("Show the checked pCloud comparison command") { compareButton() != nil }
        let sheetCounts = await (wire.revisionContentReads, wire.contentReads, wire.mutationAttempts)
        try UIVerification.require(sheetCounts == before, "The pCloud history sheet read a body before Compare")
        compareButton()?.performClick(nil)
        try await UIVerification.waitUntil("Show both checked pCloud versions") { tab.revisionComparisonForVerification != nil }
        let comparison = tab.revisionComparisonForVerification
        let after = await (wire.revisionContentReads, wire.contentReads, wire.mutationAttempts)
        try UIVerification.require(comparison?.before.encoded == Wire.revision && comparison?.current.encoded == Wire.download
            && comparison?.sourceEditors.before == nil && comparison?.sourceEditors.current == nil
            && comparison?.changes.isEmpty == false && after == (before.0 + 1, before.1 + 1, before.2),
            "The pCloud comparison did not deliver two exact read-only snapshots")
        try JSONSerialization.data(withJSONObject: ["earlierReads": after.0 - before.0, "currentReads": after.1 - before.1,
            "writes": after.2 - before.2, "hasChanges": true])
            .write(to: root.appendingPathComponent("evidence/pcloud-version-comparison.json"), options: .withoutOverwriting)
    }

    private static func verifyRevisionDownload(in browser: BrowserViewController, tab: PCloudAPITabController,
        window: NSWindow, root: URL, command: NSMenuItem, wire: Wire) async throws {
        let output = root.appendingPathComponent("Earlier pCloud Version.txt")
        let journal = root.appendingPathComponent("pcloud-version-history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = operations
        defer {
            browser.recoverableFileOperations = previous
            tab.downloadDestinationForVerification = nil
        }
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.showPCloudRevisionHistory(_:))
        for cancel in [true, false] {
            tab.downloadDestinationForVerification = { cancel ? nil : output }
            try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open pCloud Version History to download")
            try await UIVerification.waitUntil("Show the pCloud version Download action") { window.attachedSheet != nil }
            guard let content = window.attachedSheet?.contentView,
                  let download = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: {
                      $0.title == "Download Version…" && $0.isEnabled
                  }) else { throw UIVerification.Failure(message: "Missing pCloud Download Version") }
            download.performClick(nil)
            try await UIVerification.waitUntil("Settle the reviewed earlier download") { tab.canShowFileProperties }
            let counts = await (wire.revisionContentReads, wire.uploadPosts)
            try UIVerification.require(counts.0 == (cancel ? 1 : 2) && counts.1 == 1,
                "Cancelling or downloading the earlier version used unexpected provider operations")
        }
        let bytes = try await Task.detached { try Data(contentsOf: output) }.value
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        try UIVerification.require(bytes == Wire.revision && marked && tab.notice == "Downloaded a checked earlier version from pCloud.",
            "The earlier version did not produce the checked marked local copy")
        try await verifyStagedRevisionDownload(in: browser, tab: tab, window: window, root: root, command: command, wire: wire)
    }

    private static func verifyStagedRevisionDownload(in browser: BrowserViewController, tab: PCloudAPITabController,
        window: NSWindow, root: URL, command: NSMenuItem, wire: Wire) async throws {
        let output = root.appendingPathComponent("Large Earlier pCloud Version.bin")
        tab.downloadStagingForVerification = root.appendingPathComponent("pcloud-download-state", isDirectory: true)
        tab.downloadDestinationForVerification = { output }
        defer { tab.downloadStagingForVerification = nil }

        func choose() async throws {
            window.makeKey()
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.showPCloudRevisionHistory(_:))
            try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open the larger pCloud version")
            try await UIVerification.waitUntil("Show the larger pCloud version in the history sheet") { window.attachedSheet != nil }
            guard let content = window.attachedSheet?.contentView else {
                throw UIVerification.Failure(message: "Missing the pCloud version sheet")
            }
            let views = UIVerification.viewTree(from: content)
            let buttons = views.compactMap { $0 as? NSButton }
            guard let table = views.compactMap({ $0 as? NSTableView }).first(where: { $0.numberOfRows == 2 }),
                  let download = buttons.first(where: { $0.title == "Download Version…" }),
                  let readOnly = buttons.first(where: { $0.title == "Open Read-Only Version" }) else {
                throw UIVerification.Failure(message: "Missing the two generated pCloud versions")
            }
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            let copy = buttons.first { $0.title == "Copy Version in pCloud…" }
            try UIVerification.require(download.isEnabled && !readOnly.isEnabled && copy?.isEnabled != true,
                "The larger pCloud version must offer local Download with the existing preview and provider Copy limits")
            download.performClick(nil)
        }

        do {
            try await choose()
            try await UIVerification.waitUntil("Show the earlier version byte progress and Stop") {
                tab.isLoading && tab.transferProgress == .init(completed: Wire.largeRevision.count, total: Wire.largeRevision.count)
                    && browser.statusContextButton.title == "Stop" && browser.status.stringValue.contains(" of ")
            }
            try await wire.waitForEarlierReadback()
            browser.statusContextButton.performClick(nil)
            try await UIVerification.waitUntil("Drain the stopped earlier version download") { tab.canShowFileProperties && !tab.isLoading }
            await wire.revisionReadback?.release()
            let lateErrors = await wire.cancelledRevisionReadbacks
            try UIVerification.require(!FileManager.default.fileExists(atPath: output.path) && tab.transferProgress == nil
                && tab.notice == nil && lateErrors == 1, "Stopping the earlier version left an output, progress or provider error")
            try await choose()
            try await UIVerification.waitUntil("Publish the exact checked larger version") {
                tab.notice == "Downloaded a checked earlier version from pCloud." && !tab.isLoading && tab.canShowFileProperties
            }
            let counts = await (wire.largeRevisionContentReads, wire.uploadPosts)
            let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
            let bytes = try await Task.detached { try Data(contentsOf: output) }.value
            try UIVerification.require(bytes == Wire.largeRevision && marked && counts == (2, 1),
                "The pCloud version path failed checked local delivery or contacted a writer")
        } catch {
            await wire.revisionReadback?.release()
            throw error
        }
    }

    private static func verifyRevisionCopy(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                           wire: Wire) async throws {
        guard let original = tab.page?.items.first(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing pCloud version copy source")
        }
        let originalReads = await wire.revisionContentReads
        let previousUploads = await wire.uploadPosts
        func button(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first { $0.title == title && $0.isEnabled }
        }
        window.makeKey()
        browser.focusBrowserContent()
        for confirm in [false, true] {
            guard let index = tab.page?.items.firstIndex(where: { $0.id == original.id }) else {
                throw UIVerification.Failure(message: "Missing current pCloud version source")
            }
            tab.listing.selectSourceIndex(index)
            tab.showRevisionHistory()
            try await UIVerification.waitUntil("Choose the earlier pCloud version copy") { button("Copy Version in pCloud…") != nil }
            button("Copy Version in pCloud…")?.performClick(nil)
            try await UIVerification.waitUntil("Review a separate pCloud version copy") { button("Copy Version") != nil }
            button(confirm ? "Copy Version" : "Cancel")?.performClick(nil)
            try await UIVerification.waitUntil("Finish the earlier pCloud version copy") {
                window.attachedSheet == nil && tab.canShowFileProperties
            }
            let counts = await (wire.revisionContentReads, wire.uploadPosts, wire.revisionCopyReadbacks)
            try UIVerification.require(counts.0 == originalReads + (confirm ? 1 : 0)
                && counts.1 == previousUploads + (confirm ? 1 : 0) && counts.2 == (confirm ? 1 : 0),
                "The pCloud version copy had unexpected reads or uploads (confirm=\(confirm), counts=\(counts), status=\(tab.notice ?? "none"))")
        }
        try UIVerification.require(tab.notice == "Copied “\(Wire.revisionCopyName)” in pCloud."
            && tab.page?.items.contains(where: { $0.id == "f99" && $0.name == Wire.revisionCopyName }) == true
            && tab.page?.items.contains(where: { $0.id == original.id && $0.contentHash == original.contentHash
                && $0.name == original.name && $0.modified == original.modified }) == true,
            "A copied pCloud version was not independently visible alongside the original")
    }

    private static func verifyDuplicate(in browser: BrowserViewController, tab: PCloudAPITabController,
                                        window: NSWindow, wire: Wire) async throws {
        guard let index = tab.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing the pCloud duplicate source")
        }
        tab.listing.selectSourceIndex(index)
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else {
            throw UIVerification.Failure(message: "Missing the pCloud Duplicate action")
        }
        let initial = await (wire.contentReads, wire.uploadPosts)
        for title in ["Cancel", "Create Copy"] {
            try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Dispatch Duplicate for the selected pCloud file")
            func response() -> NSButton? {
                guard let view = window.attachedSheet?.contentView else { return nil }
                return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
            }
            try await UIVerification.waitUntil("Show the pCloud duplicate name review") { response()?.isEnabled == true }
            response()?.performClick(nil)
            try await UIVerification.waitUntil("Settle the pCloud duplicate review") { window.attachedSheet == nil && tab.canDuplicateFile }
            if title == "Cancel" {
                let (reads, copies) = await (wire.contentReads, wire.duplicates)
                try UIVerification.require(reads == initial.0 && copies == 0, "Cancel read a source body or submitted a copy")
            }
        }
        let (reads, uploads, copies, verified) = await (wire.contentReads, wire.uploadPosts, wire.duplicates, wire.duplicateReadbacks)
        try UIVerification.require(reads == initial.0 + 1 && uploads == initial.1 && copies == 1 && verified == 1
            && tab.notice == "Copied “\(Wire.duplicateName)” in pCloud."
            && tab.page?.items.contains(where: { $0.id == "f100" && $0.name == Wire.duplicateName }) == true
            && tab.page?.items.contains(where: { $0.id == "f52" && $0.contentHash == 3861 }) == true,
            "Duplicate did not verify an independent copy and preserve the original")
    }

    private static func verifyFolderRename(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                           root: URL, wire: Wire) async throws {
        tab.renameHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.renameSelection(_:))
        guard let index = tab.page?.items.firstIndex(where: { $0.id == "d70" }),
              let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the generated pCloud folder or Rename command")
        }
        tab.listing.selectSourceIndex(index)
        try UIVerification.require(browser.validateMenuItem(command)
            && tab.table.contextMenuProvider?()?.item(withTitle: "Rename…") != nil,
            "The checked pCloud folder did not offer Rename")
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Open the pCloud Rename sheet")
        try await answerNameReview(in: window, button: "Cancel", name: Wire.renamedFolderName)
        try await UIVerification.waitUntil("Cancel the pCloud Rename sheet") { tab.canRenameFolder }
        try UIVerification.require(await wire.renamePosts == 0, "Cancel submitted a folder rename")
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: command), "Reopen the pCloud Rename sheet")
        try await answerNameReview(in: window, button: "Rename Folder", name: Wire.renamedFolderName)
        try await UIVerification.waitUntil("Read and select the same renamed pCloud folder") {
            !tab.isLoading && hasRevealed(tab, fileID: "d70", name: Wire.renamedFolderName)
                && tab.notice?.hasPrefix("Renamed") == true
        }
        try UIVerification.require(await wire.renamePosts == 1, "The native pCloud Rename did not make exactly one request")
    }

    private static func verifyPaneCopy(in browser: BrowserViewController, source: PCloudAPITabController, window: NSWindow,
        root: URL, shortcut: ApplicationPCloudAPI.Shortcut, wire: Wire) async throws {
        guard let workspace = browser.workspace, workspace.splitActive(at: .trailing, showing: .directory(root)) else {
            throw UIVerification.Failure(message: "Couldn’t open the receiving pCloud pane")
        }
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        defer {
            peer.closeTab(id: localTab)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("List the second pane before opening its connection") {
            peer.isActiveCommandPane && !peer.isLoading && peer.orderingTask == nil
        }
        let sourceReads = try await verifySameAccountPaneCopy(in: browser, peer: peer, source: source, window: window,
                                                             root: root, shortcut: shortcut, wire: wire)
        workspace.activate(peer, focus: false)
        try await UIVerification.waitUntil("Return the receiving pane to its local tab") {
            peer.isActiveCommandPane && peer.activeID == localTab && !peer.isLoading && peer.orderingTask == nil
        }
        try await verifyOtherAccountPaneCopy(in: browser, peer: peer, source: source, window: window, root: root,
                                           wire: wire, sourceReads: sourceReads)
    }

    private static func verifySameAccountPaneCopy(in browser: BrowserViewController, peer: BrowserViewController,
                                                  source: PCloudAPITabController, window: NSWindow, root: URL,
                                                  shortcut: ApplicationPCloudAPI.Shortcut, wire: Wire) async throws -> Int {
        let savedMenu = peer.savedPCloudAPIMenu(shortcut)
        guard let open = savedMenu.item(withTitle: "Open in This Pane"), let openAction = open.action else {
            throw UIVerification.Failure(message: "Missing the existing account’s Open in This Pane command")
        }
        let readsBeforeOpening = await wire.accountReads
        let visitBeforeOpening = peer.locationVisitID
        try UIVerification.require(NSApp.sendAction(openAction, to: open.target, from: open)
            && peer.statusContext.stringValue.contains("Connecting"), "The saved pCloud pane action did not start a connection")
        do {
            try await UIVerification.waitUntil("Open the same saved account without a sign-in sheet") { peer.currentPCloudAPITab?.page != nil }
        } catch {
            let reads = await wire.accountReads - readsBeforeOpening
            throw UIVerification.Failure(message: "The second pCloud pane did not connect (account checks: \(reads), visit changed: \(peer.locationVisitID != visitBeforeOpening), cloud tab: \(peer.currentPCloudAPITab != nil), status: \(peer.status.stringValue))")
        }
        guard let receiver = peer.currentPCloudAPITab else { throw UIVerification.Failure(message: "Missing the verified pCloud receiver") }
        let receivingTab = peer.activeID
        defer { peer.closeTab(id: receivingTab) }
        try UIVerification.require(receiver !== source && receiver.savedShortcut == shortcut && window.attachedSheet == nil,
            "The second pane didn’t get an independent session for the same saved account")
        receiver.uploadHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        receiver.listing.selectSourceIndex(0)
        peer.openSelection(nil)
        try await UIVerification.waitUntil("Open the owned receiving folder") { receiver.page?.location.name == "Work" }
        browser.workspace?.activate(browser, focus: false)
        guard let index = source.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing the source file for the receiving pane")
        }
        source.listing.selectSourceIndex(index)
        let action = #selector(BrowserViewController.copyPCloudToPCloudPane(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item), source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil else {
            throw UIVerification.Failure(message: "The owned pCloud file didn’t expose the pane Copy action")
        }
        let before = await wire.contentReads
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Open the native pane Copy review")
        try await answerNameReview(in: window, button: "Cancel", name: Wire.paneCopyName)
        try await UIVerification.waitUntil("Cancel the pCloud pane Copy") { source.canCopyToPCloudPane }
        let afterCancel = await (wire.paneCopies, wire.contentReads)
        try UIVerification.require(afterCancel.0 == 0 && afterCancel.1 == before, "Cancel started reading or copying a file")
        try UIVerification.require(NSApp.sendAction(action, to: browser, from: item), "Reopen the native pane Copy review")
        try await answerNameReview(in: window, button: "Create Copy", name: Wire.paneCopyName)
        try await UIVerification.waitUntil("Verify and list the copy in the receiving pane") {
            source.notice?.contains("Copied") == true && receiver.page?.items.contains(where: { $0.id == "f101" }) == true
        }
        let copied = await (wire.paneCopies, wire.paneCopyReadbacks, wire.contentReads)
        try UIVerification.require(copied.0 == 1 && copied.1 == 1 && copied.2 == before + 1
            && source.page?.items.contains(where: { $0.id == "f52" && $0.name == Wire.paneCopyName }) == true,
            "The copy didn’t verify the new ID and preserve the original")
        try await verifyPaneVersionCopy(source, receiver: receiver, window: window, wire: wire)
        return copied.2
    }

    private static func verifyPaneVersionCopy(_ source: PCloudAPITabController, receiver: PCloudAPITabController,
                                              window: NSWindow, wire: Wire) async throws {
        func button(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title && $0.isEnabled }
        }
        let before = await (wire.revisionContentReads, wire.uploadPosts)
        for confirm in [false, true] {
            guard let index = source.page?.items.firstIndex(where: { $0.id == "f52" }) else {
                throw UIVerification.Failure(message: "Missing the earlier pCloud pane Copy source")
            }
            source.listing.selectSourceIndex(index)
            source.showRevisionHistory()
            try await UIVerification.waitUntil("Show pCloud version actions with a receiving pane") { button("Copy Version in pCloud…") != nil }
            button("Copy Version in pCloud…")?.performClick(nil)
            try await UIVerification.waitUntil("Choose the version copy destination") { button("Choose Folder") != nil }
            guard let view = window.attachedSheet?.contentView,
                  let table = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTableView }).first,
                  table.numberOfRows == 2 else { throw UIVerification.Failure(message: "Missing the current folder and checked pCloud pane") }
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            button("Choose Folder")?.performClick(nil)
            try await UIVerification.waitUntil("Review the receiving pCloud pane") { button("Copy Version") != nil }
            let labels = window.attachedSheet?.contentView.map {
                UIVerification.viewTree(from: $0).compactMap { $0 as? NSTextField }.map(\.stringValue)
            } ?? []
            try UIVerification.require(labels.contains(where: { $0.contains("Pane") && $0.contains("Work") }),
                                       "The version review did not name its receiving pane")
            try await answerNameReview(in: window, button: confirm ? "Copy Version" : "Cancel", name: Wire.revisionCopyName)
            try await UIVerification.waitUntil("Finish the reviewed pCloud pane version copy") {
                window.attachedSheet == nil && source.canShowFileProperties
            }
            let counts = await (wire.revisionContentReads, wire.uploadPosts, wire.versionPaneCopies, wire.versionPaneReadbacks)
            try UIVerification.require(counts == (before.0 + (confirm ? 1 : 0), before.1, confirm ? 1 : 0, confirm ? 1 : 0),
                "The pCloud pane version copy used unexpected reads or writes")
        }
        try UIVerification.require(receiver.page?.items.contains(where: { $0.id == "f103" && $0.name == Wire.revisionCopyName }) == true
            && source.page?.items.contains(where: { $0.id == "f52" && $0.name == Wire.paneCopyName }) == true,
            "The earlier version was not published independently of the current source")
    }

    private static func verifyOtherAccountPaneCopy(in browser: BrowserViewController, peer: BrowserViewController,
                                                   source: PCloudAPITabController, window: NSWindow, root: URL,
                                                   wire: Wire, sourceReads: Int) async throws {
        let otherWire = Wire(receivingAccount: true)
        ApplicationPCloudAPI.shared.showGenerated(from: peer, authorize: { consent, _ in
            try generatedReply(to: consent, user: 92, token: Wire.receivingToken)
        }, makeSession: { grant, writing, trash in
            try PCloudRESTSession(grant: grant, allowingFileUpload: writing, allowingFileTrash: trash, generatedRequest: { request, limit in
                try await otherWire.receive(request, limit: limit)
            })
        })
        try await UIVerification.waitUntil("Review the second pCloud account") { window.attachedSheet != nil }
        let controls = window.attachedSheet?.contentView.map { UIVerification.viewTree(from: $0).compactMap { $0 as? NSButton } } ?? []
        guard let writes = controls.first(where: { $0.title == "Allow creating folders and uploading copies" }),
              let connect = controls.first(where: { $0.title == "Connect" }) else {
            throw UIVerification.Failure(message: "Missing the second pCloud account’s sign-in controls")
        }
        writes.performClick(nil)
        connect.performClick(nil)
        try await UIVerification.waitUntil("Open the second account beside the first") {
            peer.currentPCloudAPITab?.page?.account?.email == Wire.receivingEmail
        }
        guard let other = peer.currentPCloudAPITab, let sourcePage = source.page, let targetPage = other.page,
              !sourcePage.representsSameAccount(as: targetPage) else {
            throw UIVerification.Failure(message: "The second pane did not retain a separate pCloud account")
        }
        let receivingTab = peer.activeID
        defer { peer.closeTab(id: receivingTab) }
        other.uploadHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        browser.workspace?.activate(browser, focus: false)
        let action = #selector(BrowserViewController.copyPCloudToPCloudPane(_:))
        guard let index = source.page?.items.firstIndex(where: { $0.id == "f52" }),
              let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the source file or pane Copy command for the second account")
        }
        source.listing.selectSourceIndex(index)
        let sourcePosts = await wire.uploadPostAttempts
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The File menu refused the second pCloud account")
        try await UIVerification.waitUntil("Show the receiving account in the Copy review") { window.attachedSheet != nil }
        let description = window.attachedSheet?.contentView.map {
            UIVerification.viewTree(from: $0).compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: " ")
        } ?? ""
        try UIVerification.require(description.contains(Wire.receivingEmail), "The copy review did not name the receiving account")
        try await answerNameReview(in: window, button: "Create Copy", name: Wire.paneCopyName)
        try await UIVerification.waitUntil("Verify and list the cross-account copy") {
            other.page?.items.contains(where: { $0.id == "f102" && $0.name == Wire.paneCopyName }) == true && !other.isLoading
        }
        let (receivedPosts, receivedReads) = await (otherWire.uploadPosts, otherWire.uploadReadbacks)
        let (finalSourcePosts, finalSourceReads, serverCopies) = await (wire.uploadPostAttempts, wire.contentReads, wire.paneCopies)
        try UIVerification.require(receivedPosts == 1 && receivedReads == 1 && finalSourcePosts == sourcePosts
            && finalSourceReads == sourceReads + 1 && serverCopies == 1
            && source.page?.items.contains(where: { $0.id == "f52" && $0.name == Wire.paneCopyName }) == true,
            "The second account did not receive exactly one verified copy while keeping the original")
    }

    private static func verifyUpload(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                     root: URL, wire: Wire) async throws {
        let input = root.appendingPathComponent("Generated Note.txt")
        let bytes = wire.localUploadBytes
        try await Task.detached { try bytes.write(to: input, options: .withoutOverwriting) }.value
        tab.uploadHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        tab.uploadSourceForVerification = { input }
        defer { tab.uploadSourceForVerification = nil }
        let previousBoard = browser.transferPasteboard, clipboard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = clipboard
        defer { browser.transferPasteboard = previousBoard; clipboard.releaseGlobally() }
        window.makeKey()
        browser.focusBrowserContent()
        let upload = #selector(BrowserViewController.uploadPCloudFile(_:))
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let uploadItem = BrowserMenus.commandItem(upload, in: menu) else {
            throw UIVerification.Failure(message: "Missing the pCloud Upload File command")
        }
        func respond(_ title: String, beforeClick: () throws -> Void = {}, beforeSettling: () async throws -> Void = {}) async throws {
            func replyButton() -> NSButton? {
                guard let content = window.attachedSheet?.contentView else { return nil }
                return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title }
            }
            try await UIVerification.waitUntil("Open the pCloud upload review") { replyButton()?.isEnabled == true }
            try beforeClick()
            replyButton()?.performClick(nil)
            try await beforeSettling()
            try await UIVerification.waitUntil("Settle the pCloud upload review") { tab.canUploadFile }
        }
        try UIVerification.require(browser.validateMenuItem(uploadItem) && NSApp.sendAction(upload, to: browser, from: uploadItem),
            "The native pCloud Upload File action was unavailable")
        try await respond("Cancel")
        try UIVerification.require(BrowserClipboard.write(nil, urls: [input], to: clipboard),
            "Could not write the generated pCloud clipboard")
        guard let pasteItem = tab.table.contextMenuProvider?()?.item(withTitle: "Paste"), let action = pasteItem.action else {
            throw UIVerification.Failure(message: "Missing the pCloud clipboard context command")
        }
        try UIVerification.require(NSApp.sendAction(action, to: pasteItem.target, from: pasteItem),
            "The clipboard context command did not open the pCloud copy review")
        try await respond("Cancel")

        let browserPaste = BrowserMenus.item("Paste", paste, target: browser)
        try UIVerification.require(browser.validateMenuItem(browserPaste) && NSApp.sendAction(paste, to: browser, from: browserPaste),
            "Paste did not reopen the pCloud copy review")
        try await respond("Upload Copy", beforeClick: {
            try UIVerification.require(BrowserClipboard.write(nil, urls: [input], to: clipboard),
                "Could not replace the generated pCloud clipboard")
        })
        let attemptsBeforeDrop = await wire.uploadPostAttempts
        try UIVerification.require(attemptsBeforeDrop == 0 && tab.notice == BrowserLocalCopyOffer.changedMessage,
            "Cancel or a changed clipboard reached the pCloud upload request")

        let move = FixtureDraggingInfo(board: clipboard, source: nil, sequence: 940, allowed: .move)
        let copy = FixtureDraggingInfo(board: clipboard, source: nil, sequence: 941, allowed: .copy)
        let listing = tab.listing, table = tab.table
        try UIVerification.require(listing.tableView(table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty
            && listing.tableView(table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
            && listing.tableView(table, acceptDrop: copy, row: -1, dropOperation: .on)
            && !listing.tableView(table, acceptDrop: copy, row: -1, dropOperation: .on),
            "pCloud did not admit exactly one local Copy drop on the pane background")
        try await respond("Upload Copy", beforeSettling: {
            try await UIVerification.waitUntil("Show the larger pCloud upload’s verification progress") {
                tab.transferProgress == .init(completed: 0, total: bytes.count)
                    && browser.status.stringValue.hasPrefix("Verifying the pCloud copy")
            }
            await wire.uploadReadbackRelease?.release()
        })
        let attempts = await wire.uploadPostAttempts
        let posts = await wire.uploadPosts, readbacks = await wire.uploadReadbacks
        let kept = try await Task.detached { try Data(contentsOf: input) == bytes }.value
        try UIVerification.require(attempts == 1 && posts == 1 && readbacks == 1 && kept
            && tab.transferProgress == nil
            && tab.page?.items.contains(where: { $0.id == "f52" && $0.name == "Generated Note.txt" }) == true
            && tab.page?.items.contains(where: { $0.id == "f94" && $0.name == "Generated Note (2).txt" && $0.byteCount == UInt64(bytes.count) }) == true,
            "The background drop did not keep the existing name and verify the separate pCloud copy")
        let evidence = ["bytes": bytes.count, "oneUpload": true, "localOriginalKept": kept, "byteVerificationFooter": true] as [String: Any]
        try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/pcloud-larger-single-upload.json"),
            options: .withoutOverwriting)
    }

    private static func verifyNewFile(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                      wire: Wire) async throws {
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.createTextFile(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing File menu New File command")
        }
        try UIVerification.require(tab.table.contextMenuProvider?()?.item(withTitle: "New File…") != nil,
            "The pCloud context menu did not offer New File")
        for button in ["Cancel", "Create File"] {
            try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "The File menu did not reach the pCloud New File action")
            try await answerNameReview(in: window, button: button, name: Wire.emptyRequested)
            try await UIVerification.waitUntil("Settle the named pCloud New File review") { tab.canUploadFile }
            let posts = await wire.uploadPosts
            try UIVerification.require(posts == (button == "Cancel" ? 1 : 2), "New File lost its submission boundary")
        }
        let readback = await wire.emptyReadbacks
        try UIVerification.require(readback == 1 && hasRevealed(tab, fileID: "f95", name: Wire.emptyName)
            && tab.notice?.contains(Wire.emptyName) == true, "New File did not reveal the exact verified Keep Both name")
    }

    private static func verifyEditorCopy(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                         root: URL, wire: Wire) async throws {
        let editors = ApplicationLocalTextEditors.shared
        let state = root.appendingPathComponent("state", isDirectory: true)
        let output = root.appendingPathComponent("Local pCloud Editor Draft.txt")
        let previousEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("editor-history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previousEngine
        }
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let selected = tab.page?.items.firstIndex(where: { $0.id == "f52" }),
              let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the checked pCloud editor command or source")
        }
        tab.listing.selectSourceIndex(selected)
        try UIVerification.require(browser.validateMenuItem(item) && item.title == "Edit a Local Copy…"
            && tab.table.contextMenuProvider?()?.item(withTitle: "Edit a Local Copy…") != nil
            && NSApp.sendAction(action, to: browser, from: item), "The browser did not open the checked pCloud draft")
        try await UIVerification.waitUntil("Open the local pCloud draft in the editor") {
            editors.documentForVerification(at: output)?.window.surface.textView.isEditable == true
                && tab.notice?.contains("Saved a local copy.") == true
        }
        guard let document = editors.documentForVerification(at: output), let editor = document.window.window,
              let content = editor.contentView,
              let publish = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Publish to pCloud…" }) else {
            throw UIVerification.Failure(message: "Missing the pCloud copy action in the local editor")
        }
        let originalBytes = try await Task.detached { try Data(contentsOf: output) }.value
        try UIVerification.require(originalBytes == Wire.download && document.window.onSaveConnectedOriginal == nil,
            "The pCloud local draft did not carry the exact selected bytes or exposed Save to the original")
        guard let shown = tab.page else { throw UIVerification.Failure(message: "Missing the generated pCloud draft source page") }
        let original = try await tab.session.readEditorDraft(id: "f52", in: shown) {
            browser.currentPCloudAPITab === tab && tab.page?.id == shown.id
        }
        try UIVerification.require(original.contents.encoded == originalBytes && publish.isEnabled
            && document.window.canPublishConnectedDraft?() == true,
            "The pCloud draft did not expose its checked publication")
        let text = document.window.surface.textView
        func replaceText(with contents: String) {
            text.insertText(contents, replacementRange: .init(location: 0, length: text.string.utf16.count))
        }
        func submit(_ capture: EditorComparisonCapture.Side) async throws -> String? {
            guard let identity = capture.editor else { throw UIVerification.Failure(message: "Missing the pCloud editor binding") }
            let contents = try TextDocumentValue.editedForSave(capture.text, format: capture.format)
            // This controlled journey uses the checked writer and the actual local
            // editor buffer. The native naming sheet requires keyboard focus.
            return try await tab.publishNamedEditorCopy(contents, named: Wire.draftRequested, of: original, in: shown) {
                !document.isClosed && document.currentURL == output && document.window.editableBufferIdentity == identity
            }
        }
        replaceText(with: String(decoding: Wire.draftBytes, as: UTF8.self))
        guard let stale = document.captureCurrentText() else { throw UIVerification.Failure(message: "Missing the initial pCloud editor buffer") }
        replaceText(with: "Changed after capturing the draft.\n")
        do {
            _ = try await submit(stale)
            throw UIVerification.Failure(message: "The superseded pCloud buffer was admitted")
        } catch PCloudRESTFailure.changed {}
        let afterStale = await wire.uploadPosts
        try UIVerification.require(afterStale == 2, "A superseded editor capture sent a pCloud upload")
        replaceText(with: String(decoding: Wire.draftBytes, as: UTF8.self))
        guard let current = document.captureCurrentText() else { throw UIVerification.Failure(message: "Missing the current pCloud editor buffer") }
        let notice = try await submit(current)
        let (posts, readbacks) = await (wire.uploadPosts, wire.draftReadbacks)
        let beforeSave = try await Task.detached { try Data(contentsOf: output) }.value
        try UIVerification.require(posts == 3 && readbacks == 1 && beforeSave == Wire.download && document.isDirty
            && hasRevealed(tab, fileID: "f96", name: Wire.draftName) && notice?.contains(Wire.draftName) == true
            && tab.page?.items.contains(where: { $0.id == "f52" && $0.name == "Generated Note.txt" }) == true
            && document.window.canPublishConnectedDraft?() == false,
            "The copy did not publish the live buffer, preserve the original and local draft, or retire the refreshed page")
        document.save()
        try await UIVerification.waitUntil("Save the pCloud draft locally") { !document.hasPendingSave && !document.isDirty }
        let local = try await Task.detached { try Data(contentsOf: output) }.value
        let afterSave = await wire.uploadPosts
        try UIVerification.require(local == Wire.draftBytes && afterSave == 3, "Ordinary editor Save changed pCloud")
        editor.performClose(nil)
        try await UIVerification.waitUntil("Close the local pCloud draft") { document.isClosed }
        let receipt = ["nativeNameSheetExercised": false, "staleDraftRefused": true, "verifiedEditorCopy": true]
        try JSONSerialization.data(withJSONObject: receipt).write(to: root.appendingPathComponent("evidence/pcloud-editor-copy.json"),
            options: .withoutOverwriting)
    }

    private static func answerNameReview(in window: NSWindow, button: String, name: String) async throws {
        try await UIVerification.waitUntil("Show the pCloud name review") { window.attachedSheet != nil }
        guard let content = window.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTextField }).first(where: \.isEditable),
              let confirm = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == button })
        else { throw UIVerification.Failure(message: "Missing the editable pCloud file name and response") }
        field.stringValue = name
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try UIVerification.require(confirm.isEnabled, "The edited pCloud name could not be confirmed")
        confirm.performClick(nil)
    }

    private static func hasRevealed(_ tab: PCloudAPITabController, fileID: String, name: String) -> Bool {
        guard let index = tab.listing.selectedSourceIndex, let page = tab.page, page.items.indices.contains(index) else { return false }
        return page.items[index].id == fileID && page.items[index].name == name
    }

    private static func verifyTrash(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                    wire: Wire) async throws {
        let action = #selector(BrowserViewController.reviewPCloudTrash(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)) else {
            throw UIVerification.Failure(message: "Missing pCloud Trash in the native Go menu")
        }
        func findButton(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        let writes = await wire.uploadPostAttempts
        try UIVerification.require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "Dispatch the pCloud Trash command")
        try await UIVerification.waitUntil("Show the generated pCloud Trash") {
            findButton("Check Restore Location")?.isEnabled == true
        }
        findButton("Check Restore Location")?.performClick(nil)
        try await UIVerification.waitUntil("Check the selected pCloud restore location") {
            findButton("Done") != nil
        }
        guard let result = window.attachedSheet?.contentView else { throw UIVerification.Failure(message: "Missing restore location") }
        let labels = UIVerification.viewTree(from: result).compactMap { ($0 as? NSTextField)?.stringValue }
        try UIVerification.require(labels.contains { $0.contains("Deleted Note (2).txt") && $0.contains("different folder") },
            "The checked proposal did not explain the new name and folder")
        findButton("Done")?.performClick(nil)
        try await UIVerification.waitUntil("Finish the pCloud Trash check") { window.attachedSheet == nil && tab.canReviewTrash }
        let resultCounts = await (wire.trashReads, wire.trashDestinations, wire.uploadPostAttempts)
        try UIVerification.require(resultCounts == (3, 1, writes), "Trash location check submitted more than metadata reads")
    }

    private static func verifyFolderDownload(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                             root: URL, wire: Wire) async throws {
        guard let workspace = browser.workspace, let index = tab.page?.items.firstIndex(where: { $0.id == "d30" }) else {
            throw UIVerification.Failure(message: "Missing the native pCloud folder fixture")
        }
        let parent = root.appendingPathComponent("pcloud-folder-receiver", isDirectory: true)
        let journal = root.appendingPathComponent("pcloud-folder-journal", isDirectory: true)
        try await Task.detached { try FileManager().createDirectory(at: parent, withIntermediateDirectories: false) }.value
        let engine = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = previous; tab.downloadDestinationForVerification = nil }
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(parent)), "Open the pCloud folder receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = engine
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("Read the local receiving folder") { peer.location.directoryURL == parent && !peer.isLoading }
        workspace.activate(browser, focus: false)
        window.makeKey()
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(index)
        let download = #selector(BrowserViewController.downloadPCloudFolder(_:)), copy = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let save = BrowserMenus.commandItem(download, in: menu), let command = BrowserMenus.commandItem(copy, in: menu) else {
            throw UIVerification.Failure(message: "Missing the native pCloud folder commands")
        }
        try UIVerification.require(browser.validateMenuItem(save) && browser.validateMenuItem(command)
            && command.title == "Copy Folder to Local Pane…", "The checked pCloud folder did not offer both local destinations")
        let priorMutations = await wire.mutationAttempts
        tab.downloadDestinationForVerification = { nil }
        try UIVerification.require(NSApp.sendAction(download, to: browser, from: save), "Dispatch the pCloud folder Download")
        try await UIVerification.waitUntil("Cancel the pCloud folder picker") { tab.canDownloadFolder }
        func button(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(NSApp.sendAction(copy, to: browser, from: command), "Dispatch the pCloud folder pane Copy")
        try await UIVerification.waitUntil("Show the pCloud folder review") { button("Copy Folder") != nil }
        let readsBeforeConfirmation = await wire.folderMemberReads
        try UIVerification.require(readsBeforeConfirmation == 0, "A folder picker or pending review downloaded a pCloud body")
        button("Copy Folder")?.performClick(nil)
        try await UIVerification.waitUntil("Show the verified pCloud folder result") {
            !tab.isLoading && tab.notice == "Copied the folder to the local pane."
        }
        let output = parent.appendingPathComponent("Work", isDirectory: true)
        let nested = output.appendingPathComponent("Nested", isDirectory: true)
        let member = nested.appendingPathComponent("Folder Member.bin")
        let verified = try await Task.detached {
            try Data(contentsOf: member) == Wire.folderMember && [output, nested, member].allSatisfy {
                try $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
            }
        }.value
        let records = try await engine.inspectExistingHistory().records.filter(\.canUndo)
        guard verified, records.count == 1, let record = records.first else {
            throw UIVerification.Failure(message: "The pCloud folder did not publish the verified bytes and Undo")
        }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: record.id)
        let (reads, writes) = await (wire.folderMemberReads, wire.mutationAttempts)
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager().fileExists(atPath: output.path)
            && reads == 1 && writes == priorMutations, "Cold local Undo or folder confirmation changed the remote pCloud fixture")
        try JSONSerialization.data(withJSONObject: ["verifiedFiles": reads, "checkedColdUndo": true, "reviewNoBodyReads": true])
            .write(to: root.appendingPathComponent("evidence/pcloud-folder-download.json"), options: .withoutOverwriting)
    }

    private static func verifyDownload(in browser: BrowserViewController, tab: PCloudAPITabController, window: NSWindow,
                                       root: URL, wire: Wire) async throws {
        let journal = root.appendingPathComponent("pcloud-download-journal", isDirectory: true)
        let oldEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: journal,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = oldEngine; tab.downloadDestinationForVerification = nil }
        guard let index = tab.page?.items.firstIndex(where: { $0.id == "f52" }) else {
            throw UIVerification.Failure(message: "Missing checked pCloud download row")
        }
        window.makeKey()
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(index)
        let command = #selector(BrowserViewController.downloadPCloudSelection(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the native pCloud Download command")
        }
        let output = root.appendingPathComponent("Generated pCloud Download.txt")
        tab.downloadDestinationForVerification = { nil }
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The File menu did not reach the pCloud Download action")
        try await UIVerification.waitUntil("Cancel the pCloud local picker") { tab.canDownloadSelection }
        let cancelled = await wire.contentReads
        try UIVerification.require(cancelled == 0 && !FileManager.default.fileExists(atPath: output.path),
            "Cancel read or published a pCloud file")

        tab.downloadDestinationForVerification = { output }
        try UIVerification.require(NSApp.sendAction(command, to: browser, from: item), "Couldn’t dispatch the checked pCloud Download command")
        try await UIVerification.waitUntil("Verify and publish the checked pCloud bytes") {
            tab.notice == "Downloaded a verified copy from pCloud." && !tab.isLoading
        }
        let observed = try await Task.detached { try Data(contentsOf: output) }.value
        let reads = await wire.contentReads
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        try UIVerification.require(observed == Wire.download && reads == 1 && marked,
            "The native pCloud download did not publish one checked, publicly marked copy")

        let state = root.appendingPathComponent("pcloud-download-state", isDirectory: true)
        try await AppStoragePreparation.owner(for: state).prepare()
        tab.downloadStagingForVerification = state
        defer { tab.downloadStagingForVerification = nil }
        guard let large = tab.page?.items.firstIndex(where: { $0.id == "f54" }) else {
            throw UIVerification.Failure(message: "Missing the generated large pCloud file")
        }
        tab.listing.selectSourceIndex(large)
        let largeOutput = root.appendingPathComponent("Generated Large pCloud Download.bin")
        tab.downloadDestinationForVerification = { largeOutput }
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The native Download command declined a supported large pCloud file")
        try await UIVerification.waitUntil("Show pCloud download byte progress and Stop") {
            tab.isLoading && tab.transferProgress == .init(completed: Wire.largeDownload.count, total: Wire.largeDownload.count)
                && browser.statusContextButton.title == "Stop" && browser.status.stringValue.contains(" of ")
        }
        browser.statusContextButton.performClick(nil)
        try await UIVerification.waitUntil("Drain the stopped pCloud download") { tab.canDownloadSelection }
        await wire.downloadReadback?.release()
        try UIVerification.require(!FileManager.default.fileExists(atPath: largeOutput.path) && tab.transferProgress == nil,
            "Stopping before checked publication left a local pCloud file or progress")
        try UIVerification.require(NSApp.sendAction(command, to: browser, from: item), "Couldn’t restart the pCloud download")
        try await UIVerification.waitUntil("Publish the checked large pCloud copy") {
            tab.notice == "Downloaded a verified copy from pCloud." && !tab.isLoading
        }
        let streamingReads = await wire.largeContentReads
        let largeMarked = try largeOutput.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        let largeBytes = try await Task.detached { try Data(contentsOf: largeOutput) }.value
        try UIVerification.require(streamingReads == 2 && largeMarked && largeBytes == Wire.largeDownload,
            "The completed pCloud stream did not publish the expected marked local copy")
    }

    /// Generated only. The lock covers every fixture slot and there is no native Keychain path.

    private actor Wire {
        static let token = "generated-pcloud-api-authorization"
        static let receivingToken = "generated-pcloud-second-authorization"
        static let receivingEmail = "receiving@pcloud.example"
        static let download = Data("Native pCloud bytes.\n".utf8)
        static let largeDownload = Data(repeating: 0x63, count: (4 << 20) + 37)
        static let revision = Data("Old text\n".utf8)
        static let largeRevision = Data(repeating: 0x77, count: (4 << 20) + 46)
        static let upload = Data("Separate generated pCloud upload.\n".utf8)
        static let coldUploadName = "Generated Activity.txt"
        static let groupFiles: [(name: String, bytes: Data)] = [
            ("Batch One.txt", Data("First generated upload.\n".utf8)),
            ("Batch Two.txt", Data([0, 103, 223, 7]))
        ]
        static let emptyRequested = "Generated Report.csv"
        static let emptyName = "Generated Report (2).csv"
        static let draftRequested = "Editor Draft Export.md"
        static let draftName = "Editor Draft Export (2).md"
        static let draftBytes = Data("Edited pCloud draft ✓.\n".utf8)
        static let revisionCopyName = "Generated Note (earlier version).txt"
        static let duplicateName = "Generated Note Copy.txt"
        static let paneCopyName = "Generated Note.txt"
        static let renamedFolderName = "Generated Renamed Folder"
        static let folderMember = Data([0x50, 0x43, 0, 255])
        private(set) var requests = 0
        private(set) var transportRequests = 0
        private(set) var mutationAttempts = 0
        private(set) var submissions: [String] = []
        private(set) var contentReads = 0
        private(set) var largeContentReads = 0
        private(set) var folderMemberReads = 0
        private(set) var trashReads = 0
        private(set) var trashDestinations = 0
        private(set) var trashSubmissions: [Int] = []
        private(set) var uploadPostAttempts = 0
        private(set) var uploadPosts = 0
        private(set) var uploadReadbacks = 0
        private(set) var emptyReadbacks = 0
        private(set) var draftReadbacks = 0
        private(set) var revisionReads = 0
        private(set) var revisionContentReads = 0
        private(set) var largeRevisionContentReads = 0
        private(set) var cancelledRevisionReadbacks = 0
        private var earlierReadbackPending = false
        private(set) var revisionCopyReadbacks = 0
        private(set) var duplicates = 0
        private(set) var duplicateReadbacks = 0
        private(set) var paneCopies = 0
        private(set) var paneCopyReadbacks = 0
        private(set) var versionPaneCopies = 0
        private(set) var versionPaneReadbacks = 0
        private(set) var accountReads = 0
        private(set) var renamePosts = 0
        private let receivingAccount: Bool
        private let groupRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        private let groupFolderName: String?
        private var usesGroupFiles: Bool { groupRelease != nil || groupFolderName != nil }
        let downloadReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        let revisionReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        let uploadReadbackRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease?
        let localUploadBytes: Data
        private let losesFirstUploadReply: Bool
        private var uploadParent: Int {
            if groupFolderName != nil { return 80 }
            return losesFirstUploadReply ? 35 : 0
        }

        init(receivingAccount: Bool = false, groupRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease? = nil,
             groupFolderName: String? = nil, losesFirstUploadReply: Bool = false,
             downloadReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease? = nil,
             revisionReadback: OperationAccessRecoveryVerification.GeneratedUploadRelease? = nil,
             uploadReadbackRelease: OperationAccessRecoveryVerification.GeneratedUploadRelease? = nil) {
            self.receivingAccount = receivingAccount
            self.groupRelease = groupRelease
            self.groupFolderName = groupFolderName
            self.losesFirstUploadReply = losesFirstUploadReply
            self.downloadReadback = downloadReadback
            self.revisionReadback = revisionReadback
            self.uploadReadbackRelease = uploadReadbackRelease
            localUploadBytes = uploadReadbackRelease == nil ? Self.upload : Data(repeating: 0x39, count: (5 << 20) + 17)
        }

        func waitForEarlierReadback() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !earlierReadbackPending {
                guard ContinuousClock.now < deadline else { throw UIVerification.Failure(message: "Missing the deferred pCloud revision check") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func receive(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            transportRequests += 1
            if request.httpMethod != "GET" { mutationAttempts += 1 }
            guard let url = request.url, url.scheme == "https" else { throw PCloudRESTFailure.unexpectedReply }
            if url.host == "c63.pcloud.com" {
                guard request.httpMethod == "GET", url.query == nil,
                      request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil
                else { throw PCloudRESTFailure.unexpectedReply }
                if usesGroupFiles, let index = Self.groupFiles.indices.first(where: { url.path == "/generated-content/group-\($0)" }),
                   index < uploadPosts, limit == Self.groupFiles[index].bytes.count {
                    uploadReadbacks += 1
                    return (200, Self.groupFiles[index].bytes)
                }
                switch url.path {
                case "/generated-content/account-copy" where receivingAccount && limit == Self.download.count && uploadPosts == 1:
                    uploadReadbacks += 1
                    return (200, Self.download)
                case "/generated-content/one-file" where limit == Self.download.count:
                    contentReads += 1
                    return (200, Self.download)
                case "/generated-content/folder-member" where downloadReadback != nil && limit == Self.folderMember.count:
                    folderMemberReads += 1
                    return (200, Self.folderMember)
                case "/generated-content/large-file" where downloadReadback != nil && limit == Self.largeDownload.count
                    && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity":
                    largeContentReads += 1
                    return (200, Self.largeDownload)
                case "/generated-content/earlier" where limit == Self.revision.count:
                    revisionContentReads += 1
                    return (200, Self.revision)
                case "/generated-content/large-earlier" where revisionReadback != nil && limit == Self.largeRevision.count:
                    largeRevisionContentReads += 1
                    return (200, Self.largeRevision)
                case "/generated-content/uploaded-copy" where limit == localUploadBytes.count && uploadPosts >= 1:
                    try await uploadReadbackRelease?.waitForRelease()
                    uploadReadbacks += 1
                    return (200, localUploadBytes)
                case "/generated-content/empty" where limit == 0 && uploadPosts >= 2:
                    emptyReadbacks += 1
                    return (200, Data())
                case "/generated-content/draft" where limit == Self.draftBytes.count && uploadPosts >= 3:
                    draftReadbacks += 1
                    return (200, Self.draftBytes)
                case "/generated-content/revision-copy" where limit == Self.revision.count && uploadPosts >= 4:
                    revisionCopyReadbacks += 1
                    return (200, Self.revision)
                case "/generated-content/native-copy" where limit == Self.download.count && duplicates == 1:
                    duplicateReadbacks += 1
                    return (200, Self.download)
                case "/generated-content/pane-copy" where limit == Self.download.count && paneCopies == 1:
                    paneCopyReadbacks += 1
                    return (200, Self.download)
                case "/generated-content/pane-version" where limit == Self.revision.count && versionPaneCopies == 1:
                    versionPaneReadbacks += 1
                    return (200, Self.revision)
                default: throw PCloudRESTFailure.unexpectedReply
                }
            }
            guard url.host == "eapi.pcloud.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + (receivingAccount ? Self.receivingToken : Self.token) else {
                throw PCloudRESTFailure.unexpectedReply
            }
            requests += 1
            let value: String
            switch (request.httpMethod, url.path) {
            case ("GET", "/userinfo"):
                accountReads += 1
                value = receivingAccount ? #"{"result":0,"userid":92,"email":"\#(Self.receivingEmail)"}"#
                    : #"{"result":0,"userid":47,"email":"generated@pcloud.example","quota":32768,"usedquota":8192}"#
            case ("GET", "/checksumfile"):
                let (metadata, data, _) = try checkedFileQuery(url.query, suffix: "")
                if url.query == "fileid=54", largeContentReads == 1 { try await downloadReadback?.waitForRelease() }
                let sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
                let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                value = #"{"result":0,"metadata":\#(metadata),"sha1":"\#(sha1)","sha256":"\#(sha256)"}"#
            case ("GET", "/stat"):
                let (metadata, _, _) = try checkedFileQuery(url.query, suffix: "")
                value = #"{"result":0,"metadata":\#(metadata)}"#
            case ("GET", "/listrevisions"):
                let sha1 = Insecure.SHA1.hash(data: Self.revision).map { String(format: "%02x", $0) }.joined()
                let checksumField: String
                switch url.query {
                case "fileid=52": checksumField = ""
                case "fileid=52&showchecksums=1": checksumField = #","sha1":"\#(sha1)""#
                default: throw PCloudRESTFailure.unexpectedReply
                }
                revisionReads += 1
                let larger: String
                if let revisionReadback {
                    if !checksumField.isEmpty && largeRevisionContentReads == 1 {
                        earlierReadbackPending = true
                        defer { earlierReadbackPending = false }
                        do { try await revisionReadback.waitForRelease() }
                        catch is CancellationError {
                            cancelledRevisionReadbacks += 1
                            throw PCloudRESTFailure.unavailable
                        }
                    }
                    let digest = Insecure.SHA1.hash(data: Self.largeRevision).map { String(format: "%02x", $0) }.joined()
                    let checksum = checksumField.isEmpty ? "" : #","sha1":"\#(digest)""#
                    larger = #",{"revisionid":62,"size":\#(Self.largeRevision.count),"hash":"18446744073709551604","created":"Wed, 17 Sep 2013 07:31:46 +0000"\#(checksum)}"#
                } else { larger = "" }
                value = #"{"result":0,"metadata":\#(downloadFile),"revisions":[{"revisionid":61,"size":\#(Self.revision.count),"hash":"18446744073709551610","created":"Thu, 18 Sep 2013 07:31:46 +0000"\#(checksumField)}\#(larger)]}"#
            case ("GET", "/getfilelink"):
                let path: String
                if url.query == "fileid=52&revisionid=61&forcedownload=1&skipfilename=1" {
                    path = "/generated-content/earlier"
                } else if revisionReadback != nil && url.query == "fileid=52&revisionid=62&forcedownload=1&skipfilename=1" {
                    path = "/generated-content/large-earlier"
                } else {
                    path = try checkedFileQuery(url.query, suffix: "&forcedownload=1&skipfilename=1").2
                }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
                let expires = formatter.string(from: .now.addingTimeInterval(600))
                value = #"{"result":0,"hosts":["c63.pcloud.com"],"path":"\#(path)","expires":"\#(expires)"}"#
            case ("GET", "/trash_list"):
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "folderid", value: "0")],
                      limit == (192 << 10) else { throw PCloudRESTFailure.unexpectedReply }
                trashReads += 1
                let rows = [trashEntry] + trashSubmissions.map { deletedMetadata($0, listing: true) }
                value = #"{"result":0,"metadata":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"isdeleted":true,"modified":"Thu, 19 Sep 2013 07:31:46 +0000","contents":[\#(rows.joined(separator: ","))]}}"#
            case ("GET", "/trash_restorepath"):
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "fileid", value: "62")],
                      limit == (32 << 10) else { throw PCloudRESTFailure.unexpectedReply }
                trashDestinations += 1
                let moved = trashEntry.replacingOccurrences(of: "Deleted Note.txt", with: "Deleted Note (2).txt")
                value = #"{"result":0,"metadata":\#(moved),"destination":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}}"#
            case ("GET", "/listfolder"):
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                switch query.first(where: { $0.name == "folderid" })?.value {
                case "0" where groupFolderName != nil:
                    let children = submissions.map { item(80, name: $0, parent: 0) }
                    value = folder(0, name: "/", parent: nil, children: children)
                case "80" where groupFolderName != nil && submissions.count == 1:
                    let listedCount = query.contains(.init(name: "nofiles", value: "1")) ? 0 : uploadPosts
                    let uploaded = Self.groupFiles.prefix(listedCount).enumerated().map { index, file in
                        uploadMetadata(110 + index, file.name, file.bytes.count, parent: 80)
                    }
                    value = folder(80, name: submissions[0], parent: 0, children: uploaded)
                case "0" where groupRelease != nil:
                    let uploaded = Self.groupFiles.prefix(uploadPosts).enumerated().map { index, file in
                        uploadMetadata(110 + index, file.name, file.bytes.count)
                    }
                    value = folder(0, name: "/", parent: nil, children: uploaded)
                case "0" where receivingAccount:
                    value = folder(0, name: "/", parent: nil, children: uploadPosts == 1 ? [accountCopyFile] : [])
                case "0":
                    var uploads = uploadPosts >= 1 && uploadParent == 0 ? [uploadedFile] : []
                    if uploadPosts >= 2 { uploads += [uploadMetadata(97, Self.emptyRequested, 9), emptyFile] }
                    if uploadPosts >= 3 { uploads += [uploadMetadata(98, Self.draftRequested, 7), draftFile] }
                    if uploadPosts >= 4 { uploads.append(revisionCopyFile) }
                    if duplicates == 1 { uploads.append(duplicateFile) }
                    let files = (trashSubmissions.contains(52) ? [] : [downloadFile])
                        + (downloadReadback == nil || trashSubmissions.contains(54) ? [] : [largeDownloadFile])
                    value = folder(0, name: "/", parent: nil, children: [item(30, name: "Work", parent: 0)] + files + results() + uploads)
                case "30":
                    var children = [item(35, name: "Nested", parent: 30)]
                    if paneCopies == 1, !query.contains(.init(name: "nofiles", value: "1")) { children.append(paneCopyFile) }
                    if versionPaneCopies == 1, !query.contains(.init(name: "nofiles", value: "1")) { children.append(versionPaneFile) }
                    value = folder(30, name: "Work", parent: 0, children: children)
                case "35":
                    let hasFiles = !query.contains(.init(name: "nofiles", value: "1"))
                    var children = uploadParent == 35 && uploadPosts == 1 && hasFiles ? [uploadedFile] : []
                    if downloadReadback != nil, hasFiles { children.append(folderMemberMetadata) }
                    value = folder(35, name: "Nested", parent: 30, children: children)
                case "70" where submissions.first == "Generated Folder":
                    value = folder(70, name: displayedFolderName, parent: 0, children: [])
                default: throw PCloudRESTFailure.unexpectedReply
                }
            case ("POST", "/uploadfile"):
                uploadPostAttempts += 1
                if usesGroupFiles {
                    let index = uploadPosts
                    guard Self.groupFiles.indices.contains(index) else { throw PCloudRESTFailure.unexpectedReply }
                    let file = Self.groupFiles[index], id = 110 + index
                    try checkMultipart(request, name: file.name, bytes: file.bytes)
                    if index == 0 { try await groupRelease?.waitForRelease() }
                    uploadPosts += 1
                    let metadata = uploadMetadata(id, file.name, file.bytes.count, parent: uploadParent)
                    value = #"{"result":0,"fileids":[\#(id)],"metadata":[\#(metadata)]}"#
                    break
                }
                let upload: (id: Int, requested: String, bytes: Data, metadata: String)
                switch (receivingAccount, uploadPosts) {
                case (true, 0): upload = (102, Self.paneCopyName, Self.download, accountCopyFile)
                case (false, 0) where losesFirstUploadReply: upload = (94, Self.coldUploadName, Self.upload, uploadedFile)
                case (false, 0): upload = (94, "Generated Note.txt", localUploadBytes, uploadedFile)
                case (false, 1): upload = (95, Self.emptyRequested, Data(), emptyFile)
                case (false, 2): upload = (96, Self.draftRequested, Self.draftBytes, draftFile)
                case (false, 3): upload = (99, Self.revisionCopyName, Self.revision, revisionCopyFile)
                default: throw PCloudRESTFailure.unexpectedReply
                }
                try checkMultipart(request, name: upload.requested, bytes: upload.bytes)
                uploadPosts += 1
                if losesFirstUploadReply, uploadPosts == 1 { throw PCloudRESTFailure.unavailable }
                value = #"{"result":0,"fileids":[\#(upload.id)],"metadata":[\#(upload.metadata)]}"#
            case ("POST", "/copyfile"):
                guard !receivingAccount, url.query == nil, request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
                      let body = request.httpBody
                else { throw PCloudRESTFailure.unexpectedReply }
                switch String(decoding: body, as: UTF8.self) {
                case "fileid=52&tofolderid=0&toname=Generated%20Note%20Copy.txt&noover=1" where duplicates == 0:
                    duplicates += 1
                    value = #"{"result":0,"metadata":\#(duplicateFile)}"#
                case "fileid=52&tofolderid=30&toname=Generated%20Note.txt&noover=1" where paneCopies == 0:
                    paneCopies += 1
                    value = #"{"result":0,"metadata":\#(paneCopyFile)}"#
                case "fileid=52&revisionid=61&tofolderid=30&toname=Generated%20Note%20%28earlier%20version%29.txt&noover=1" where versionPaneCopies == 0:
                    versionPaneCopies += 1
                    value = #"{"result":0,"metadata":\#(versionPaneFile)}"#
                default: throw PCloudRESTFailure.unexpectedReply
                }
            case ("POST", "/createfolder"):
                guard let bytes = request.httpBody, request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
                      let fields = URLComponents(string: "?" + String(decoding: bytes, as: UTF8.self))?.queryItems,
                      fields.count == 2, fields[0] == .init(name: "folderid", value: "0"), fields[1].name == "name",
                      let name = fields[1].value, !submissions.contains(name) else { throw PCloudRESTFailure.unexpectedReply }
                submissions.append(name)
                if name == groupFolderName, submissions.count == 1 {
                    value = #"{"result":0,"metadata":\#(item(80, name: name, parent: 0))}"#
                    break
                }
                if name == "Unconfirmed Folder" { throw PCloudRESTFailure.unavailable }
                guard name == "Generated Folder" else { throw PCloudRESTFailure.unexpectedReply }
                value = #"{"result":0,"metadata":\#(item(70, name: name, parent: 0))}"#
            case ("POST", "/renamefolder"):
                guard !receivingAccount, renamePosts == 0, url.query == nil,
                      request.httpBody == Data("folderid=70&toname=Generated%20Renamed%20Folder".utf8),
                      request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded"
                else { throw PCloudRESTFailure.unexpectedReply }
                renamePosts += 1
                value = #"{"result":0,"metadata":\#(item(70, name: displayedFolderName, parent: 0))}"#
            case ("POST", "/deletefile"):
                guard !receivingAccount, url.query == nil, let body = request.httpBody,
                      let id = [52, 54].first(where: { body == Data("fileid=\($0)".utf8) }), !trashSubmissions.contains(id)
                else { throw PCloudRESTFailure.unexpectedReply }
                trashSubmissions.append(id)
                if id == 54 { throw PCloudRESTFailure.unavailable }
                value = #"{"result":0,"metadata":\#(deletedMetadata(id, listing: false))}"#
            default: throw PCloudRESTFailure.unexpectedReply
            }
            let body = Data(value.utf8)
            guard body.count <= limit else { throw PCloudRESTFailure.responseLimit }
            return (200, body)
        }

        private func results() -> [String] {
            submissions.enumerated().map { item(70 + $0.offset, name: $0.offset == 0 ? displayedFolderName : $0.element, parent: 0) }
        }

        private var displayedFolderName: String { renamePosts == 0 ? "Generated Folder" : Self.renamedFolderName }

        private var trashEntry: String {
            #"{"fileid":62,"id":"f62","parentfolderid":0,"origparentfolderid":30,"name":"Deleted Note.txt","isfolder":false,"ismine":true,"isshared":false,"isdeleted":true,"size":16,"hash":7161,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        }

        private func deletedMetadata(_ id: Int, listing: Bool) -> String {
            let original = id == 52 ? downloadFile : largeDownloadFile
            return String(original.dropLast()) + (listing ? #", "isdeleted":true,"origparentfolderid":0}"# : #", "isdeleted":true}"#)
        }

        private var downloadFile: String {
            #"{"fileid":52,"id":"f52","parentfolderid":0,"name":"Generated Note.txt","isfolder":false,"ismine":true,"isshared":false,"size":\#(Self.download.count),"hash":3861,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        }

        private var largeDownloadFile: String { uploadMetadata(54, "Generated Large.bin", Self.largeDownload.count) }

        private var uploadedFile: String {
            let name = losesFirstUploadReply ? Self.coldUploadName : "Generated Note (2).txt"
            return #"{"fileid":94,"id":"f94","parentfolderid":\#(uploadParent),"name":"\#(name)","isfolder":false,"ismine":true,"isshared":false,"size":\#(localUploadBytes.count),"hash":6481,"modified":"Thu, 19 Sep 2013 07:32:46 +0000"}"#
        }

        private var emptyFile: String { uploadMetadata(95, Self.emptyName, 0) }
        private var draftFile: String { uploadMetadata(96, Self.draftName, Self.draftBytes.count) }
        private var revisionCopyFile: String { uploadMetadata(99, Self.revisionCopyName, Self.revision.count) }
        private var duplicateFile: String { uploadMetadata(100, Self.duplicateName, Self.download.count) }
        private var paneCopyFile: String { uploadMetadata(101, Self.paneCopyName, Self.download.count, parent: 30) }
        private var accountCopyFile: String { uploadMetadata(102, Self.paneCopyName, Self.download.count) }
        private var versionPaneFile: String { uploadMetadata(103, Self.revisionCopyName, Self.revision.count, parent: 30) }
        private var folderMemberMetadata: String { uploadMetadata(86, "Folder Member.bin", Self.folderMember.count, parent: 35) }

        private func uploadMetadata(_ id: Int, _ name: String, _ byteCount: Int, parent: Int = 0) -> String {
            #"{"fileid":\#(id),"id":"f\#(id)","parentfolderid":\#(parent),"name":"\#(name)","isfolder":false,"ismine":true,"isshared":false,"size":\#(byteCount),"hash":\#(id + 6000),"modified":"Thu, 19 Sep 2013 07:32:46 +0000"}"#
        }

        private func checkedFileQuery(_ query: String?, suffix: String) throws -> (String, Data, String) {
            if usesGroupFiles, let index = Self.groupFiles.indices.first(where: { query == "fileid=\(110 + $0)" + suffix }),
               index < uploadPosts {
                let file = Self.groupFiles[index]
                return (uploadMetadata(110 + index, file.name, file.bytes.count, parent: uploadParent), file.bytes, "/generated-content/group-\(index)")
            }
            if receivingAccount {
                guard query == "fileid=102" + suffix, uploadPosts == 1 else { throw PCloudRESTFailure.unexpectedReply }
                return (accountCopyFile, Self.download, "/generated-content/account-copy")
            }
            if query == "fileid=52" + suffix { return (downloadFile, Self.download, "/generated-content/one-file") }
            if query == "fileid=54" + suffix, downloadReadback != nil {
                return (largeDownloadFile, Self.largeDownload, "/generated-content/large-file")
            }
            if query == "fileid=86" + suffix, downloadReadback != nil {
                return (folderMemberMetadata, Self.folderMember, "/generated-content/folder-member")
            }
            if query == "fileid=94" + suffix, uploadPosts >= 1 { return (uploadedFile, localUploadBytes, "/generated-content/uploaded-copy") }
            if query == "fileid=95" + suffix, uploadPosts >= 2 { return (emptyFile, Data(), "/generated-content/empty") }
            if query == "fileid=96" + suffix, uploadPosts >= 3 { return (draftFile, Self.draftBytes, "/generated-content/draft") }
            if query == "fileid=99" + suffix, uploadPosts >= 4 { return (revisionCopyFile, Self.revision, "/generated-content/revision-copy") }
            if query == "fileid=100" + suffix, duplicates == 1 { return (duplicateFile, Self.download, "/generated-content/native-copy") }
            if query == "fileid=101" + suffix, paneCopies == 1 { return (paneCopyFile, Self.download, "/generated-content/pane-copy") }
            if query == "fileid=103" + suffix, versionPaneCopies == 1 { return (versionPaneFile, Self.revision, "/generated-content/pane-version") }
            throw PCloudRESTFailure.unexpectedReply
        }

        private func checkMultipart(_ request: URLRequest, name: String, bytes: Data) throws {
            let prefix = "multipart/form-data; boundary="
            guard let contentType = request.value(forHTTPHeaderField: "Content-Type"),
                  contentType.hasPrefix(prefix + "Traverse-"), request.url?.query == nil else {
                throw PCloudRESTFailure.unexpectedReply
            }
            let boundary = contentType.dropFirst(prefix.count)
            var expected = Data()
            for (key, value) in [("folderid", String(uploadParent)), ("nopartial", "1"), ("renameifexists", "1")] {
                expected.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)
            }
            expected.append(contentsOf: ("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n"
                + "Content-Type: application/octet-stream\r\n\r\n").utf8)
            expected.append(bytes)
            expected.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            guard request.httpBody == expected else { throw PCloudRESTFailure.unexpectedReply }
        }

        private func item(_ id: Int, name: String, parent: Int?) -> String {
            let parentField = parent.map { #","parentfolderid":\#($0)"# } ?? ""
            return #"{"folderid":\#(id),"id":"d\#(id)","name":"\#(name)","isfolder":true,"ismine":true,"isshared":false,"cancreate":true,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"\#(parentField)}"#
        }

        private func folder(_ id: Int, name: String, parent: Int?, children: [String]) -> String {
            let metadata = String(item(id, name: name, parent: parent).dropLast()) + #","contents":[\#(children.joined(separator: ","))]}"#
            return #"{"result":0,"metadata":\#(metadata)}"#
        }
    }
}
#endif
