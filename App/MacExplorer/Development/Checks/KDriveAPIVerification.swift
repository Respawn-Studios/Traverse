#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage

@MainActor enum KDriveAPIVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        guard let window = browser.viewIfLoaded?.window else { throw UIVerification.Failure(message: "Missing browser window") }
        try UIVerification.require(CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.kDriveAPI),
            "The Development connection chooser did not offer kDrive API")
        let checkingRename = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_RENAME_ONLY"] == "1"
        let checkingRememberedSave = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_DRAFT_ONLY"] == "1"
        let checkingFolderDownload = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_FOLDER_DOWNLOAD_ONLY"] == "1"
        let checkingTrash = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_TRASH_ONLY"] == "1"
        let movingToTrash = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_MOVE_TO_TRASH_ONLY"] == "1"
        let checkingPaneMove = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_PANE_MOVE_ONLY"] == "1"
        let wire = Wire(offerRenameFolders: checkingRename, offerFolderDownload: checkingFolderDownload,
                        offerTrash: checkingTrash, fileTrashEnabled: movingToTrash, fileMoveEnabled: checkingPaneMove)
        let app = ApplicationKDriveAPI.shared
        app.generatedVault = .generatedMemoryQualification()
        let origin = browser.activeID
        func button(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        func input(_ id: String) -> NSTextField? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == id }
        }
        func formSession() -> KDriveRESTSession {
            KDriveRESTSession(generatedHTTPReply: { try await wire.downloadReply($0, limit: $1) })
        }
        app.generatedSession = formSession
        func clearGeneratedConnections() async {
            await app.closeAndDrain()
            app.resetGeneratedShortcuts()
            app.generatedVault = nil
            app.generatedSession = nil
        }
        func signIn(allowingEdits: Bool, allowingCopies: Bool = false, allowingRename: Bool = false,
                    allowingTrash: Bool = false, allowingMove: Bool = false, nickname: String? = nil,
                    rememberingCreation: Bool = false) async throws {
            ApplicationKDriveAPI.shared.showGenerated(from: browser, session: formSession())
            try await UIVerification.waitUntil("Show the secure kDrive form") { button("Connect") != nil }
            guard let drive = input("kdrive-api-drive-id"), let token = input("kdrive-api-token") as? NSSecureTextField,
                  let optIn = button("Allow checked text edits in this session"),
                  let fileCopies = button("Allow new files and folders in this session"),
                  let fileRename = button("Allow renaming files and empty folders"),
                  let fileMove = button("Allow moving files between kDrive panes"),
                  let fileTrash = button("Allow moving files to Trash in this session"),
                  let savedCreation = button("Remember creation access for this connection"),
                  let savedRename = button("Remember rename access for this connection") else {
                throw UIVerification.Failure(message: "Could not find the secure connection fields")
            }
            try UIVerification.require(optIn.state == .off && fileCopies.state == .off && fileRename.state == .off && fileTrash.state == .off
                && fileMove.state == .off
                && !savedCreation.isEnabled && !savedRename.isEnabled,
                "kDrive writes must be independently opt-in")
            if allowingEdits { optIn.performClick(nil) }
            if allowingCopies { fileCopies.performClick(nil) }
            if allowingRename { fileRename.performClick(nil) }
            if allowingTrash { fileTrash.performClick(nil) }
            if allowingMove { fileMove.performClick(nil) }
            if let nickname {
                guard let remember = button("Remember this kDrive on this Mac"), let name = input("kdrive-api-nickname") else {
                    throw UIVerification.Failure(message: "The kDrive saved-connection choice was missing")
                }
                try UIVerification.require(remember.state == .off, "Remembering a kDrive token must be opt-in")
                name.stringValue = nickname
                remember.performClick(nil)
            }
            if rememberingCreation {
                try UIVerification.require(savedCreation.isEnabled && savedCreation.state == .off, "The saved creation grant was not optional")
                savedCreation.performClick(nil)
            }
            drive.stringValue = "88"
            token.stringValue = Wire.token
            token.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: token))
            try UIVerification.require(button("Connect")?.isEnabled == true, "The connection did not accept a generated Drive ID and token")
            button("Connect")?.performClick(nil)
            try await UIVerification.waitUntil("Open the generated kDrive root") {
                browser.currentKDriveAPITab?.page?.items.first?.name == "Personal"
            }
        }

        do {
            if checkingPaneMove {
                try await signIn(allowingEdits: false, allowingCopies: true, allowingMove: true)
                try await verifyPaneMove(in: browser, window: window, root: root, wire: wire)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            if movingToTrash {
                try await signIn(allowingEdits: false, allowingTrash: true)
                try await verifyMoveToTrash(in: browser, window: window, root: root, wire: wire)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            if checkingTrash {
                try await signIn(allowingEdits: false)
                try await verifyTrash(in: browser, window: window, root: root, wire: wire)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            if checkingFolderDownload {
                try await signIn(allowingEdits: false)
                try await verifyFolderDownload(in: browser, window: window, wire: wire, root: root)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            if checkingRename {
                try await signIn(allowingEdits: false, allowingRename: true)
                try await verifyFileRename(in: browser, window: window, wire: wire, root: root)
                try await verifyFolderRename(in: browser, window: window, wire: wire, root: root)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            if ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_UPLOAD_GROUP_ONLY"] == "1" {
                try await signIn(allowingEdits: false, allowingCopies: true)
                try await verifyGeneratedPaneGroup(in: browser, wire: wire, root: root)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            let checkingColdCopy = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_COPY_ACTIVITY_ONLY"] == "1"
            let checkingAcknowledgement = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_ACKNOWLEDGED_COPY_ONLY"] == "1"
            let copyingEarlier = ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_VERSION_PANE_COPY_ONLY"] == "1"
            if copyingEarlier || checkingColdCopy || checkingAcknowledgement
                || ProcessInfo.processInfo.environment["MAC_EXPLORER_KDRIVE_PANE_COPY_ONLY"] == "1" {
                let reply: PaneCopyReply = checkingAcknowledgement ? .interruptedReadback : checkingColdCopy ? .lost : .verified
                try await signIn(allowingEdits: false, allowingCopies: copyingEarlier && reply == .verified)
                try await verifyConnectedPaneCopy(in: browser, window: window, sourceWire: wire, root: root,
                                                   reply: reply, copyingEarlier: copyingEarlier)
                browser.closeTab(id: browser.activeID)
                await clearGeneratedConnections()
                return
            }
            ApplicationKDriveAPI.shared.showGenerated(from: browser, session: formSession())
            try await UIVerification.waitUntil("Present the kDrive connection form") { button("Connect") != nil }
            try UIVerification.require(button("Connect")?.isEnabled == false && input("kdrive-api-token") is NSSecureTextField,
                "The kDrive connection did not require a masked token and Drive ID")
            button("Cancel")?.performClick(nil)
            try await UIVerification.waitUntil("Cancel the kDrive sign-in") {
                window.attachedSheet == nil && !ApplicationKDriveAPI.shared.hasManagedSession
            }
            let cancelled = await wire.requests
            try UIVerification.require(cancelled.isEmpty && browser.activeID == origin, "Cancel connected to kDrive or changed the tab")

            try await signIn(allowingEdits: false)
            guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing the kDrive tab owner") }
            let connectedTab = browser.activeID
            defer { if browser.tabs.contains(where: { $0.id == connectedTab }) { browser.closeTab(id: connectedTab) } }
            try UIVerification.require(browser.breadcrumbLocations == [.kDriveAPI(tab.root)]
                && browser.cloudStorageLocationRows.contains(where: { $0.location == .kDriveAPI(tab.root) })
                && tab.page?.hasMore == true, "kDrive lost its separate root, sidebar entry or next page")
            let nextPage = browser.statusContextButton
            try UIVerification.require(!nextPage.isHidden && nextPage.title == "Next Page",
                "The footer did not offer the rest of the kDrive listing: \(browser.statusContext.stringValue) / \(nextPage.title)")
            window.makeKey()
            browser.focusBrowserContent()
            let footerHasFocus = window.isKeyWindow && window.attachedSheet == nil && browser.isActiveCommandPane
            if footerHasFocus { nextPage.performClick(nil) }
            else { tab.nextPage() }
            do {
                try await UIVerification.waitUntil("Show the cursor-bound kDrive continuation") {
                    tab.page?.items.first?.name == "Following.txt" && tab.page?.isFirstPage == false
                }
            } catch {
                let calls = await wire.requests
                throw UIVerification.Failure(message: "kDrive continuation did not show. Footer focus \(footerHasFocus), requested cursor \(calls.contains("/3/drive/88/files/1/files?cursor")), state \(tab.failure ?? tab.busyCaption)")
            }
            try UIVerification.require(!browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "An unqualified kDrive page advertised a local file command")

            browser.refresh(nil)
            try await UIVerification.waitUntil("Return to the checked first page") { tab.page?.isFirstPage == true }
            tab.listing.selectSourceIndex(0)
            browser.openSelection(nil)
            try await UIVerification.waitUntil("Open the selected kDrive folder") { tab.page?.items.first?.name == "Note.txt" }
            try UIVerification.require(browser.breadcrumbLocations.count == 2 && tab.page?.isCompleteListing == true,
                "The kDrive child did not retain its checked ancestry")
            browser.goBack(nil)
            try await UIVerification.waitUntil("Recheck the kDrive root on Back") { tab.page?.items.first?.name == "Personal" }
            browser.goForward(nil)
            try await UIVerification.waitUntil("Recheck the kDrive child on Forward") { tab.page?.items.first?.name == "Note.txt" }
            tab.listing.selectSourceIndex(0)
            try UIVerification.require(!browser.commandEnabled(#selector(BrowserViewController.editTextInTraverse(_:))),
                "A browse-only kDrive connection offered checked edits")
            let endpoints = await wire.requests
            try UIVerification.require(endpoints.filter { $0 == "/2/profile" }.count == 1
                && endpoints.filter { $0 == "/3/drive/88/files/40/files" }.count == 2
                && endpoints.contains("/3/drive/88/files/1/files?cursor"), "Unexpected requests during native kDrive browsing")
            let storage = browser.statusStorage
            try UIVerification.require(storage.usage?.fraction == 0.25 && !storage.isHidden
                && browser.statusContextButton.title == "Check Storage", "kDrive did not show account storage with a refresh action")
            let pageBeforeQuota = tab.page?.id
            await wire.updateStorageFixture(to: 6 << 20)
            if window.isKeyWindow, window.attachedSheet == nil { browser.statusContextButton.performClick(nil) }
            else { tab.checkStorage() }
            try await UIVerification.waitUntil("Update the reported kDrive storage") { storage.usage?.fraction == 0.5 && !tab.isLoading }
            let quotaReads = Array(await wire.requests.dropFirst(endpoints.count))
            try UIVerification.require(quotaReads == ["/2/profile", "/2/drive/88"] && tab.page?.id == pageBeforeQuota,
                "Checking storage changed the kDrive folder or read more than account metadata")
            browser.closeTab(id: connectedTab)
            await ApplicationKDriveAPI.shared.closeAndDrain()
            try UIVerification.require(browser.activeID == origin && !ApplicationKDriveAPI.shared.hasManagedSession,
                "Closing kDrive left a session or pending request")
            let nickname = "Generated Work kDrive"
            try await signIn(allowingEdits: true, nickname: nickname)
            guard let shortcut = app.savedShortcuts.first else { throw UIVerification.Failure(message: "No remembered kDrive was published") }
            try UIVerification.require(app.savedShortcuts.count == 1 && shortcut.nickname == nickname
                && browser.statusContext.stringValue.contains("Connected as Generated Infomaniak"),
                "kDrive did not show the checked account and separate nickname")
            try await verifyDraft(in: browser, window: window, wire: wire, root: root,
                                  rememberingConfirmation: checkingRememberedSave)
            try UIVerification.require(app.savedShortcuts == [shortcut] && browser.currentKDriveAPITab == nil,
                "Closing the kDrive tab removed its saved connection")
            if checkingRememberedSave {
                await clearGeneratedConnections()
                return
            }
            browser.navigate(to: .computer)
            let row = BrowserCloudConnectionTile.Target.savedKDriveAPI(shortcut)
            try UIVerification.require(browser.volumeBrowser.connectedServers.onCloudMenu?(row)?.item(withTitle: "Manage Connection…") != nil,
                "This Mac did not expose saved kDrive management")
            try UIVerification.require(browser.volumeBrowser.connectedServers.onOpenCloud?(row) == true && window.attachedSheet == nil,
                "This Mac didn’t reopen saved kDrive directly")
            try await UIVerification.waitUntil("Open remembered kDrive without sign-in") {
                browser.currentKDriveAPITab?.savedShortcut == shortcut && browser.currentKDriveAPITab?.page?.isFirstPage == true
            }
            try UIVerification.require(browser.currentKDriveAPITab?.page?.permitsOriginalTextSave == false && window.attachedSheet == nil,
                "Reopening the saved kDrive connection reused an earlier write opt-in or displayed a sign-in sheet")
            try await verifySavedDownload(in: browser, window: window, wire: wire, root: root)
            browser.closeTab(id: browser.activeID)
            await app.closeAndDrain()
            let writerName = "Generated Write kDrive"
            try await signIn(allowingEdits: false, allowingCopies: true, nickname: writerName, rememberingCreation: true)
            try await verifyFileCopies(in: browser, window: window, wire: wire, root: root)
            browser.closeTab(id: browser.activeID)
            await app.closeAndDrain()
            guard let writerShortcut = app.savedShortcuts.first(where: { $0.nickname == writerName }) else {
                throw UIVerification.Failure(message: "The named kDrive creation grant did not survive closing its tab")
            }
            try await verifySavedCreation(in: browser, window: window, shortcut: writerShortcut, wire: wire, root: root)
            browser.closeTab(id: browser.activeID)
        } catch {
            await clearGeneratedConnections()
            throw error
        }
        await clearGeneratedConnections()
    }

    private static func verifyPaneMove(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire) async throws {
        guard let source = browser.currentKDriveAPITab, let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Missing the generated kDrive move source")
        }
        let state = root.appendingPathComponent("checked-kdrive-pane-move", isDirectory: true)
        let originalTab = browser.activeID
        source.copyStateDirectoryForVerification = state
        browser.focusBrowserContent()
        source.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the checked kDrive move source") { source.page?.items.first?.name == "Note.txt" }
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .computer), "Open the receiving kDrive pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        workspace.activate(browser, focus: false)
        browser.focusBrowserContent()
        guard let folder = source.page?.items.firstIndex(where: { $0.id == 84 }) else {
            throw UIVerification.Failure(message: "Missing the generated destination folder")
        }
        source.listing.selectSourceIndex(folder)
        let open = #selector(BrowserViewController.openKDriveFolderInNewTab(_:))
        guard let item = BrowserMenus.commandItem(open, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "The kDrive folder did not offer Open Folder in New Tab")
        }
        try UIVerification.require(source.menu()?.item(withTitle: item.title)?.target === source
            && browser.validateMenuItem(item) && NSApp.sendAction(open, to: browser, from: item), "Dispatch the checked folder to a new tab")
        try await UIVerification.waitUntil("Open the second kDrive tab without credentials") {
            browser.activeID != originalTab && browser.currentKDriveAPITab?.page?.trail.last?.id == 84 && window.attachedSheet == nil
        }
        try UIVerification.require(browser.tabs[browser.activeIndex].displayName == "Move Destination",
            "A separately opened kDrive folder should keep its own tab name")
        guard let receiver = browser.currentKDriveAPITab, receiver !== source else {
            throw UIVerification.Failure(message: "The checked fork did not own a separate tab")
        }
        let receiverTab = browser.activeID
        receiver.copyStateDirectoryForVerification = state
        try UIVerification.require(workspace.moveTab(receiverTab, from: browser, into: peer, before: nil), "Move the checked kDrive tab to the other pane")
        defer { peer.closeTab(id: receiverTab); workspace.activate(browser, focus: false) }
        workspace.activate(browser, focus: false)
        browser.activateTab(originalTab)
        browser.focusBrowserContent()
        source.listing.selectSourceIndex(0)
        let selector = #selector(BrowserViewController.moveToOtherPane(_:))
        func sheetButton(_ title: String) -> NSButton? {
            guard let content = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        func showMove() async throws {
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(selector, in: menu), item.title == "Move to kDrive Pane…" else {
                throw UIVerification.Failure(message: "The normal File menu omitted Move to kDrive Pane")
            }
            try UIVerification.require(source.menu()?.item(withTitle: item.title)?.target === source,
                "The checked source file did not offer Move in its selection menu")
            try UIVerification.require(browser.validateMenuItem(item), "The checked source file did not enable Move in File")
            try UIVerification.require(NSApp.sendAction(selector, to: browser, from: item), "The File menu could not dispatch Move")
            try await UIVerification.waitUntil("Present one native kDrive Move confirmation") { sheetButton("Move File")?.isEnabled == true }
        }
        try await showMove()
        sheetButton("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel without sending a move") { window.attachedSheet == nil && source.canMoveToKDrivePane }
        let cancelledSubmissions = await wire.paneMoveSubmissions
        try UIVerification.require(cancelledSubmissions == 0 && receiver.page?.items.isEmpty == true,
            "Cancelling the native Move affected a listing or submitted a request")

        try await showMove()
        sheetButton("Move File")?.performClick(nil)
        try await UIVerification.waitUntil("Refresh both panes after the verified kDrive move") {
            source.page?.items.allSatisfy { $0.id != 51 } == true && receiver.page?.items.contains { $0.id == 51 && $0.name == "Note.txt" } == true
        }
        let requests = await wire.requests, submissions = await wire.paneMoveSubmissions
        try UIVerification.require(submissions == 1 && !requests.contains(where: { $0.hasSuffix("/download") })
            && !source.hasRenameActivity && !receiver.hasRenameActivity, "Verified Move downloaded, repeated, or left unnecessary activity")
        let evidence: [String: Any] = ["passed": true, "nativeConfirmations": 2, "requestsAfterCancel": cancelledSubmissions,
            "moveSubmissions": submissions, "bothListingsRefreshed": true, "verifiedFileID": 51,
            "bodyRequests": 0, "liveProvider": false, "openedDestinationWithoutSecondSignIn": true]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("evidence/kdrive-pane-move.json"), options: .withoutOverwriting)
    }

    private static func verifyFileRename(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL) async throws {
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing the kDrive tab owner") }
        tab.copyStateDirectoryForVerification = root.appendingPathComponent("checked-kdrive-rename", isDirectory: true)
        defer { tab.copyStateDirectoryForVerification = nil }
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(0)
        let rename = #selector(BrowserViewController.renameSelection(_:))
        try UIVerification.require(!browser.commandEnabled(rename), "kDrive allowed changing a root folder")
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the checked private kDrive folder") { tab.page?.items.first?.name == "Note.txt" }
        tab.listing.selectSourceIndex(0)
        func button(_ title: String) -> NSButton? {
            guard let sheet = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: sheet).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(browser.commandEnabled(rename) && tab.menu()?.item(withTitle: "Rename…") != nil
            && !tab.canCreateFiles, "The checked rename grant affected another write command or missed Rename")
        let before = await wire.requests
        browser.renameSelection(nil)
        try await UIVerification.waitUntil("Open the native kDrive Rename sheet") { button("Rename") != nil }
        try UIVerification.require(button("Rename")?.isEnabled == false, "An unchanged kDrive name was accepted")
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the kDrive Rename sheet") {
            window.attachedSheet == nil && browser.commandEnabled(rename)
        }
        let afterCancel = await wire.requests
        try UIVerification.require(afterCancel == before, "Cancel queried or changed the generated kDrive file")

        browser.renameSelection(nil)
        try await UIVerification.waitUntil("Reopen the kDrive Rename sheet") { button("Rename") != nil }
        guard let sheet = window.attachedSheet?.contentView, let field = UIVerification.viewTree(from: sheet)
            .compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.stringValue == "Note.txt" })
        else { throw UIVerification.Failure(message: "Missing the current kDrive name field") }
        field.currentEditor()?.string = Wire.renamedName
        field.stringValue = Wire.renamedName
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try UIVerification.require(button("Rename")?.isEnabled == true, "The Rename sheet refused a fresh valid name")
        button("Rename")?.performClick(nil)
        try await UIVerification.waitUntil("Show the renamed kDrive file and its verification") {
            tab.page?.items.first?.id == 51 && tab.page?.items.first?.name == Wire.renamedName && !tab.isLoading
                && tab.notice?.contains(Wire.renamedName) == true
        }
        let calls = Array(await wire.requests.dropFirst(before.count))
        let received = await wire.contents
        let sent = await wire.renameSubmissions
        try UIVerification.require(sent == 1 && received == Wire.original && !calls.contains("/2/drive/88/files/51/download")
            && !tab.hasRenameActivity, "Rename lost the file identity, needed a body read, or left a settled review")
    }

    private static func verifyFolderRename(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL) async throws {
        guard let tab = browser.currentKDriveAPITab, let page = tab.page,
              let occupied = page.items.firstIndex(where: { $0.id == 74 }),
              let empty = page.items.firstIndex(where: { $0.id == 73 }) else {
            throw UIVerification.Failure(message: "Missing the generated folders for kDrive Rename")
        }
        tab.copyStateDirectoryForVerification = root.appendingPathComponent("checked-kdrive-folder-rename", isDirectory: true)
        defer { tab.copyStateDirectoryForVerification = nil }
        func button(_ title: String) -> NSButton? {
            guard let sheet = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: sheet).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        let command = #selector(BrowserViewController.renameSelection(_:))
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(occupied)
        let before = await wire.requests.count
        try UIVerification.require(browser.commandEnabled(command), "The selected kDrive folder did not offer Rename")
        browser.renameSelection(nil)
        try await UIVerification.waitUntil("Reject a nonempty kDrive folder before opening the name sheet") {
            window.attachedSheet == nil && tab.notice == KDriveRESTRenameFailure.folderNotEmpty.userMessage && !tab.isLoading
        }
        tab.listing.selectSourceIndex(empty)
        browser.renameSelection(nil)
        try await UIVerification.waitUntil("Check an empty kDrive folder and show the Rename sheet") { button("Rename") != nil }
        try UIVerification.require(button("Rename")?.isEnabled == false, "The unchanged folder name was accepted")
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Dismiss the checked folder rename without sending it") {
            window.attachedSheet == nil && browser.commandEnabled(command)
        }
        try UIVerification.require(await wire.folderRenameSubmissions == 0, "Cancel or nonempty folder admission sent a rename")

        browser.renameSelection(nil)
        try await UIVerification.waitUntil("Reopen the folder Rename sheet") { button("Rename") != nil }
        guard let sheet = window.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
                .first(where: { $0.isEditable && $0.stringValue == Wire.emptyFolderName })
        else { throw UIVerification.Failure(message: "Missing the checked folder name field") }
        field.currentEditor()?.string = Wire.renamedFolder
        field.stringValue = Wire.renamedFolder
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try UIVerification.require(button("Rename")?.isEnabled == true, "A valid checked folder name was refused")
        button("Rename")?.performClick(nil)
        try await UIVerification.waitUntil("Show the verified same-ID folder after Rename") {
            !tab.isLoading && tab.notice?.contains(Wire.renamedFolder) == true
                && tab.page?.items.contains(where: { $0.id == 73 && $0.name == Wire.renamedFolder }) == true
        }
        let calls = Array(await wire.requests.dropFirst(before))
        try UIVerification.require(await wire.folderRenameSubmissions == 1 && !tab.hasRenameActivity
            && calls.contains("/3/drive/88/files/74/files") && calls.contains("/3/drive/88/files/73/files")
            && !calls.contains(where: { $0.hasSuffix("/download") }), "Folder Rename skipped emptiness, sent twice, or read a body")
    }

    private static func verifySavedDownload(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL) async throws {
        guard let tab = browser.currentKDriveAPITab, let rootPage = tab.page, rootPage.permitsOriginalTextSave == false else {
            throw UIVerification.Failure(message: "Missing the browse-only remembered kDrive connection")
        }
        let journal = root.appendingPathComponent("kdrive-download-history", isDirectory: true)
        let output = root.appendingPathComponent("Received kDrive Note.txt")
        let priorEngine = browser.recoverableFileOperations
        let engine = RecoverableFileOperations(journalDirectory: journal,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = engine
        defer {
            browser.recoverableFileOperations = priorEngine
            tab.downloadDestinationForVerification = nil
        }
        window.makeKey()
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(0)
        func downloadItem() -> NSMenuItem? {
            tab.table.contextMenuProvider?()?.item(withTitle: "Download from kDrive…")
        }
        try UIVerification.require(downloadItem() == nil, "A kDrive folder offered the one-file download action")
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Read the private folder on the remembered kDrive") {
            tab.page?.items.first?.id == 51 && tab.page?.connectionID == rootPage.connectionID
        }
        tab.listing.selectSourceIndex(0)
        try UIVerification.require(!browser.commandEnabled(#selector(BrowserViewController.editTextInTraverse(_:)))
            && tab.page?.canOfferNewFiles == false, "The browse-only saved connection acquired write authority")
        let before = await wire.requests
        let priorPosts = await wire.submissions
        tab.downloadDestinationForVerification = { nil }
        func dispatchDownload() throws {
            guard let item = downloadItem(), let action = item.action else {
                throw UIVerification.Failure(message: "Missing the remembered kDrive file download command")
            }
            try UIVerification.require(NSApp.sendAction(action, to: item.target, from: item), "The kDrive menu did not dispatch Download")
        }
        try dispatchDownload()
        try await UIVerification.waitUntil("Cancel the remembered kDrive download picker") { downloadItem() != nil }
        let afterCancel = await wire.requests
        try UIVerification.require(afterCancel == before && !FileManager.default.fileExists(atPath: output.path),
            "Cancel read kDrive or created the destination")
        tab.downloadDestinationForVerification = { output }
        try dispatchDownload()
        try await UIVerification.waitUntil("Complete the marked kDrive download") {
            !tab.isLoading && tab.notice == "Downloaded a verified copy from kDrive."
        }
        let (bytes, marked) = try await Task.detached {
            (try Data(contentsOf: output), try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        }.value
        let requests = await wire.requests, posts = await wire.submissions
        let downloadRequests = Array(requests.dropFirst(before.count))
        try UIVerification.require(bytes == Wire.secondEdit && marked && posts == priorPosts
            && downloadRequests.filter { $0 == "/2/drive/88/files/51/download" }.count == 1
            && downloadRequests.filter { $0 == "/2/profile" }.count == 2
            && downloadRequests.filter { $0 == "/3/drive/88/files/51" }.count == 2,
            "The remembered download lost exact bytes, the local mark or revision/folder revalidation")
        let records = try await engine.inspectExistingHistory().records
        guard records.count == 1, let local = records.first, local.canUndo else {
            throw UIVerification.Failure(message: "The kDrive download did not retain a local Undo")
        }
        let reopened = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undo = await reopened.undo(recordID: local.id)
        let requestsAfterUndo = await wire.requests
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && requestsAfterUndo == requests, "Reopened local Undo did not remove only the marked output")
        try await verifyVersionHistory(in: browser, window: window, wire: wire, output: output, engine: engine, reopened: reopened)
        try await verifyLargerSavedDownload(in: browser, tab: tab, wire: wire, root: root, engine: engine, reopened: reopened)
    }

    private static func verifyLargerSavedDownload(in browser: BrowserViewController, tab: KDriveAPITabController, wire: Wire,
        root: URL, engine: RecoverableFileOperations, reopened: RecoverableFileOperations) async throws {
        let output = root.appendingPathComponent("Received large kDrive file.bin")
        let priorState = tab.copyStateDirectoryForVerification
        tab.copyStateDirectoryForVerification = root.appendingPathComponent("kdrive-large-download-state", isDirectory: true)
        defer { tab.copyStateDirectoryForVerification = priorState }

        await wire.showLargerDownload()
        browser.refresh(nil)
        try await UIVerification.waitUntil("List the larger file on the remembered kDrive") {
            !tab.isLoading && tab.page?.items.contains { $0.id == 86 && $0.canDownloadToMac } == true
        }
        guard let row = tab.page?.items.firstIndex(where: { $0.id == 86 }) else {
            throw UIVerification.Failure(message: "Missing the larger kDrive file row")
        }
        tab.listing.selectSourceIndex(row)
        guard let item = tab.table.contextMenuProvider?()?.item(withTitle: "Download from kDrive…"), let action = item.action else {
            throw UIVerification.Failure(message: "Missing the larger kDrive download command")
        }
        tab.downloadDestinationForVerification = { output }
        let (before, posts) = await (wire.requests, wire.submissions)
        do {
            try UIVerification.require(NSApp.sendAction(action, to: item.target, from: item), "The kDrive larger-file command did not dispatch")
            try await UIVerification.waitUntil("Show the larger kDrive download in the footer") {
                tab.transferProgress == .init(completed: 0, total: Wire.largeBytes.count)
                    && browser.statusContextButton.title == "Stop" && !browser.statusContextProgress.isHidden
            }
        } catch {
            await wire.releaseLargerDownload()
            throw error
        }
        await wire.releaseLargerDownload()
        try await UIVerification.waitUntil("Publish the verified larger kDrive copy") {
            !tab.isLoading && tab.transferProgress == nil && FileManager.default.fileExists(atPath: output.path)
        }
        let (bytes, marked) = try await Task.detached {
            (try Data(contentsOf: output), try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        }.value
        let calls = Array(await wire.requests.dropFirst(before.count))
        let currentPosts = await wire.submissions
        try UIVerification.require(bytes == Wire.largeBytes && marked && currentPosts == posts
            && calls.filter { $0 == "/2/drive/88/files/86/download" }.count == 1
            && calls.filter { $0 == "/native-kdrive-receipt" }.count == 1
            && calls.filter { $0 == "/3/drive/88/files/86" }.count == 2,
            "The streamed kDrive copy lost bytes, its local mark or provider revision checks")
        let records = try await engine.inspectExistingHistory().records.filter(\.canUndo)
        guard records.count == 1, let record = records.first else {
            throw UIVerification.Failure(message: "Missing the larger kDrive local Undo")
        }
        let undo = await reopened.undo(recordID: record.id)
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo failed for the larger kDrive copy")
        let evidence: [String: Any] = ["bytes": bytes.count, "footerProgress": true, "publicQuarantine": marked,
            "coldUndo": true, "credentialFreeDelivery": true, "providerWrites": currentPosts - posts]
        try JSONSerialization.data(withJSONObject: evidence).write(to: root.appendingPathComponent("evidence/kdrive-large-download.json"),
            options: .withoutOverwriting)
        await wire.hideLargerDownload()
    }

    private static func verifyVersionHistory(in browser: BrowserViewController, window: NSWindow, wire: Wire,
        output: URL, engine: RecoverableFileOperations, reopened: RecoverableFileOperations) async throws {
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing kDrive Version History owner") }
        try UIVerification.require(!tab.canRestoreEarlierVersion, "A browse-only kDrive connection could restore a version")
        let previous = await wire.requests
        let original = await wire.contents
        let selector = #selector(BrowserViewController.showKDriveVersionHistory(_:))
        func choose(_ title: String) async throws {
            window.makeKey()
            browser.focusBrowserContent()
            guard let item = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item), NSApp.sendAction(selector, to: browser, from: item)
            else { throw UIVerification.Failure(message: "The File menu did not open kDrive Version History") }
            try await UIVerification.waitUntil("Show kDrive Version History") { window.attachedSheet?.title == "kDrive Version History" }
            guard let content = window.attachedSheet?.contentView,
                  let button = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }),
                  button.isEnabled else { throw UIVerification.Failure(message: "Missing selected kDrive version action") }
            button.performClick(nil)
        }
        try await choose("Cancel")
        try await UIVerification.waitUntil("Close kDrive Version History without reading a body") { tab.canShowVersionHistory }
        let afterCancel = await wire.requests.dropFirst(previous.count)
        let contentPath = "/2/drive/88/files/51/versions/7/download"
        try UIVerification.require(!afterCancel.contains(contentPath), "Cancel fetched kDrive version contents")

        try await choose("Open Read-Only Version")
        try await UIVerification.waitUntil("Open the exact earlier text in a read-only window") {
            guard let view = tab.snapshotForVerification?.window.surface.textView else { return false }
            return !view.isEditable && view.string == String(decoding: Wire.earlier, as: UTF8.self)
        }
        await tab.snapshotForVerification?.closeAndDrain()
        tab.downloadDestinationForVerification = { output }
        try await choose("Download Version…")
        try await UIVerification.waitUntil("Save the checked earlier kDrive version") {
            !tab.isLoading && tab.notice == "Downloaded an earlier version from kDrive."
        }
        let (bytes, marked) = try await Task.detached {
            (try Data(contentsOf: output), try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        }.value
        let packets = await wire.requests, stillOriginal = await wire.contents
        let history = try await engine.inspectExistingHistory().records
        guard let saved = history.first(where: \.canUndo) else {
            throw UIVerification.Failure(message: "The earlier version did not retain local Undo")
        }
        try UIVerification.require(bytes == Wire.earlier && marked && stillOriginal == original
            && packets.dropFirst(previous.count).filter { $0 == contentPath }.count == 2
            && !packets.dropFirst(previous.count).contains("/2/drive/88/files/51/download"),
            "kDrive Version History adopted the current file, changed the original or missed the local mark")
        let undo = await reopened.undo(recordID: saved.id)
        let afterUndo = await wire.requests
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && afterUndo == packets, "Earlier kDrive version Undo did not remain local")

        try await choose("Compare to Current")
        try await UIVerification.waitUntil("Open the read-only kDrive version comparison") {
            tab.canShowVersionHistory && tab.versionComparisonForVerification != nil
        }
        guard let comparison = tab.versionComparisonForVerification else {
            throw UIVerification.Failure(message: "Missing the selected kDrive comparison")
        }
        let comparisonRequests = await wire.requests.dropFirst(afterUndo.count)
        let currentBody = "/2/drive/88/files/51/download"
        let comparedOriginal = await wire.contents
        try UIVerification.require(comparison.before.encoded == Wire.earlier && comparison.current.encoded == original
            && !comparison.changes.isEmpty && comparison.sourceEditors.before == nil && comparison.sourceEditors.current == nil
            && comparisonRequests.filter { $0 == contentPath || $0 == currentBody } == [contentPath, currentBody]
            && !comparisonRequests.contains { $0.hasSuffix("/upload") } && comparedOriginal == original,
            "The version comparison did not keep the exact earlier and current text as read-only snapshots")
    }

    private static func verifySavedCreation(in browser: BrowserViewController, window: NSWindow,
        shortcut: KDriveSavedConnection.SavedShortcut, wire: Wire, root: URL) async throws {
        browser.navigate(to: .computer)
        window.makeKey()
        let row = BrowserCloudConnectionTile.Target.savedKDriveAPI(shortcut)
        try UIVerification.require(browser.volumeBrowser.connectedServers.onOpenCloud?(row) == true && window.attachedSheet == nil,
            "The saved creation connection did not open directly from This Mac")
        try await UIVerification.waitUntil("Open the named kDrive creation connection without signing in again") {
            browser.currentKDriveAPITab?.savedShortcut == shortcut && browser.currentKDriveAPITab?.page?.isFirstPage == true
        }
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing saved kDrive owner") }
        let previousPrompt = browser.operationNamePrompt
        defer {
            tab.copyStateDirectoryForVerification = nil
            browser.operationNamePrompt = previousPrompt
        }
        tab.copyStateDirectoryForVerification = root.appendingPathComponent("saved-kdrive-write", isDirectory: true)
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Recheck creation permission on the saved account’s private folder") {
            tab.canCreateFiles && tab.canCreateFolder && tab.page?.permitsOriginalTextSave == false
        }
        let action = #selector(BrowserViewController.createTextFile(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "No New File action after reopening the saved kDrive")
        }
        var expected = await wire.createdFiles
        expected[Wire.savedName] = Data()
        browser.operationNamePrompt = { title, _ in title == FilenamePrompt.newFileTitle ? Wire.savedName : nil }
        try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The reopened connection did not dispatch its explicitly remembered creation permission")
        try await UIVerification.waitUntil("Verify the file created after reopening kDrive") {
            tab.page?.items.contains { $0.name == Wire.savedName && $0.byteCount == 0 } == true && !tab.isLoading
        }
        let after = await wire.createdFiles
        try UIVerification.require(after == expected && window.attachedSheet == nil,
            "Reopening created more than the one reviewed kDrive file")

        guard let source = tab.page?.items.firstIndex(where: { $0.id == 51 }) else {
            throw UIVerification.Failure(message: "The original kDrive file disappeared after a separate creation")
        }
        tab.listing.selectSourceIndex(source)
        let duplicate = #selector(BrowserViewController.duplicateSelection(_:))
        guard let copy = BrowserMenus.commandItem(duplicate, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the kDrive Duplicate action")
        }
        let before = await wire.requests
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(browser.validateMenuItem(copy) && NSApp.sendAction(duplicate, to: browser, from: copy),
            "The native File menu did not dispatch kDrive Duplicate")
        try await UIVerification.waitUntil("Settle the cancelled kDrive Duplicate") { tab.canDuplicateFile }
        let afterCancel = await wire.requests
        try UIVerification.require(afterCancel == before, "Cancelling Duplicate contacted kDrive")
        browser.operationNamePrompt = { title, initial in title == "Duplicate kDrive File" && initial == Wire.duplicateName ? initial : nil }
        try UIVerification.require(NSApp.sendAction(duplicate, to: browser, from: copy), "Confirm the checked kDrive Duplicate")
        try await UIVerification.waitUntil("Read back and list the verified duplicate") {
            !tab.isLoading && tab.page?.items.contains { $0.name == Wire.duplicateName } == true
        }
        expected[Wire.duplicateName] = Wire.secondEdit
        let copied = await wire.createdFiles, original = await wire.contents
        let copyRequests = await wire.requests.dropFirst(before.count)
        try UIVerification.require(copied == expected && original == Wire.secondEdit
            && copyRequests.filter { $0 == "/2/drive/88/files/51/download" }.count == 1
            && copyRequests.filter { $0 == "/2/drive/88/files/68/download" }.count == 1,
            "The duplicate failed exact readback or changed the original kDrive file")
        try await verifyVersionCopy(in: browser, window: window, owner: tab, wire: wire, previousCopies: expected)
    }

    private static func verifyVersionCopy(in browser: BrowserViewController, window: NSWindow, owner: KDriveAPITabController,
        wire: Wire, previousCopies: [String: Data]) async throws {
        let firstRequest = await wire.requests.count
        let selector = #selector(BrowserViewController.showKDriveVersionHistory(_:))
        func click(_ title: String) throws {
            guard let view = window.attachedSheet?.contentView,
                  let button = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }),
                  button.isEnabled else { throw UIVerification.Failure(message: "Missing kDrive earlier-copy choice") }
            button.performClick(nil)
        }
        for answer in ["Cancel", "Copy Version"] {
            window.makeKey()
            browser.focusBrowserContent()
            guard let row = owner.page?.items.firstIndex(where: { $0.id == 51 }),
                  let command = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser)) else {
                throw UIVerification.Failure(message: "Missing the original kDrive source after Duplicate")
            }
            owner.listing.selectSourceIndex(row)
            try UIVerification.require(browser.validateMenuItem(command) && NSApp.sendAction(selector, to: browser, from: command),
                "The saved write connection did not open kDrive Version History")
            try await UIVerification.waitUntil("Open kDrive Version History for a separate copy") {
                window.attachedSheet?.title == "kDrive Version History"
            }
            try click("Copy Version in kDrive…")
            try await UIVerification.waitUntil("Show the proposed separate version filename") {
                guard let view = window.attachedSheet?.contentView else { return false }
                return UIVerification.viewTree(from: view).contains { ($0 as? NSButton)?.title == "Copy Version" }
            }
            let text = window.attachedSheet?.contentView.flatMap { view in
                UIVerification.viewTree(from: view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)?.stringValue
            }
            try UIVerification.require(text == Wire.versionCopyName, "The kDrive version did not propose a separate filename")
            try click(answer)
            if answer == "Cancel" {
                try await UIVerification.waitUntil("Cancel the kDrive earlier copy before reading it") { owner.canShowVersionHistory }
                let calls = await wire.requests.dropFirst(firstRequest)
                try UIVerification.require(!calls.contains("/2/drive/88/files/51/versions/7/download"),
                    "Cancelling the earlier copy read its contents")
            }
        }
        try await UIVerification.waitUntil("Publish and read back the exact earlier kDrive version") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == Wire.versionCopyName }) == true
        }
        var expected = previousCopies
        expected[Wire.versionCopyName] = Wire.earlier
        let calls = await wire.requests.dropFirst(firstRequest)
        let copies = await wire.createdFiles, original = await wire.contents
        try UIVerification.require(copies == expected && original == Wire.secondEdit
            && calls.filter { $0 == "/2/drive/88/files/51/versions/7/download" }.count == 1
            && calls.filter { $0 == "/2/drive/88/files/69/download" }.count == 1
            && !calls.contains("/2/drive/88/files/51/download"),
            "The verified earlier copy missed readback or disturbed the current kDrive file")
    }

    private static func verifyDraft(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL,
                                    rememberingConfirmation: Bool = false) async throws {
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing kDrive edit session") }
        let tabID = browser.activeID, editors = ApplicationLocalTextEditors.shared
        let output = root.appendingPathComponent("Generated kDrive Draft.txt"), state = root.appendingPathComponent("state", isDirectory: true)
        let oldEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        let history = KDriveRESTTextSaveHistory(stateDirectory: state)
        tab.draftHistoryForVerification = history
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = oldEngine
            if browser.tabs.contains(where: { $0.id == tabID }) { browser.closeTab(id: tabID) }
        }
        tab.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the private kDrive folder for editing") { tab.page?.canOfferOriginalTextDraft == true }
        tab.listing.selectSourceIndex(0)
        window.makeKey()
        browser.focusBrowserContent()
        let editAction = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let item = BrowserMenus.commandItem(editAction, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing File menu command for the kDrive draft")
        }
        try UIVerification.require(browser.validateMenuItem(item) && item.title == "Edit a Local Copy…"
            && NSApp.sendAction(editAction, to: browser, from: item), "The File menu did not open the checked kDrive draft")
        try await UIVerification.waitUntil("Finish preparing the local kDrive draft") { tab.notice != nil }
        try UIVerification.require(tab.notice?.contains("Saved a local copy.") == true,
            "The local kDrive copy did not finish: \(tab.notice ?? "no status")")
        try await UIVerification.waitUntil("Open the local kDrive draft editor") {
            editors.documentForVerification(at: output)?.window.surface.textView.isEditable == true
        }
        guard let document = editors.documentForVerification(at: output), let native = document.window.window else {
            throw UIVerification.Failure(message: "Missing generated local editor")
        }
        let saved = try await Task.detached { try Data(contentsOf: output) }.value
        try UIVerification.require(saved == Wire.original && document.window.connectedOriginalSaveTitle == "Save Changes to kDrive…",
            "The local edit did not preserve the selected text and provider action")
        let text = document.window.surface.textView
        func edit(_ bytes: Data) {
            text.insertText(String(decoding: bytes, as: UTF8.self), replacementRange: .init(location: 0, length: text.string.utf16.count))
        }
        func beginSave(_ stage: String) async throws {
            if !native.isKeyWindow { native.makeKey() }
            try await UIVerification.waitUntil("Focus the kDrive draft for \(stage)") {
                native.isKeyWindow && native.attachedSheet == nil && document.canCaptureCurrentText
                    && document.window.editableBufferIdentity != nil && document.window.canSaveConnectedOriginal?() == true
            }
            guard let action = document.window.onSaveConnectedOriginal else {
                throw UIVerification.Failure(message: "The checked kDrive save was unavailable")
            }
            action()
            try UIVerification.require(document.hasPendingFileWork, "The kDrive editor did not begin \(stage)")
        }
        func respond(_ title: String, remember: Bool = false, replacingCapture: Bool = false) async throws {
            try await beginSave(title)
            try await UIVerification.waitUntil("Show the checked kDrive Save review") {
                native.attachedSheet != nil || !document.hasPendingFileWork
            }
            guard let content = native.attachedSheet?.contentView else {
                throw UIVerification.Failure(message: "The kDrive Save skipped a required review")
            }
            let buttons = UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }
            guard let choice = buttons.first(where: { $0.title == title }),
                  let checkbox = buttons.first(where: { $0.title == "Skip this confirmation for this draft" }),
                  checkbox.isEnabled, checkbox.state == .off else {
                throw UIVerification.Failure(message: "Missing kDrive Save review control")
            }
            if remember { checkbox.performClick(nil) }
            if replacingCapture { text.insertText("Changed during review.\n", replacementRange: .init(location: 0, length: text.string.utf16.count)) }
            choice.performClick(nil)
            try await UIVerification.waitUntil("Settle the kDrive Save review") {
                !document.hasPendingFileWork && native.attachedSheet == nil
            }
        }
        func saveLocally() async throws {
            let before = await wire.submissions
            document.save()
            try await UIVerification.waitUntil("Keep the edited local draft") { !document.hasPendingSave && !document.isDirty }
            let after = await wire.submissions
            try UIVerification.require(before == after, "A local Save uploaded to kDrive")
        }
        edit(Wire.edited)
        try await respond("Cancel", remember: rememberingConfirmation)
        let cancelledCount = await wire.submissions
        try UIVerification.require(cancelledCount == 0, "Cancel uploaded to kDrive")
        try await respond("Save Changes", remember: rememberingConfirmation, replacingCapture: true)
        let staleCount = await wire.submissions
        try UIVerification.require(staleCount == 0, "A changed editor capture uploaded to kDrive")
        edit(Wire.edited)
        try await respond("Save Changes", remember: rememberingConfirmation)
        let submittedCount = await wire.submissions, uploadedText = await wire.contents
        try UIVerification.require(submittedCount == 1 && uploadedText == Wire.edited,
            "The App did not submit one conditional write of the edited draft")
        if rememberingConfirmation { try await saveLocally() }
        edit(Wire.secondEdit)
        if rememberingConfirmation {
            try await beginSave("the second save")
            try await UIVerification.waitUntil("Settle the next explicit save with draft confirmation remembered") {
                !document.hasPendingFileWork || native.attachedSheet != nil
            }
            try UIVerification.require(native.attachedSheet == nil, "The verified successor asked for the same confirmation")
        } else {
            try await respond("Save Changes")
        }
        let finalCount = await wire.submissions, finalText = await wire.contents
        try UIVerification.require(finalCount == 2 && finalText == Wire.secondEdit,
            "The open editor did not use the independently checked revision for its second Save")
        guard let page = tab.page else { throw UIVerification.Failure(message: "The kDrive page closed during local backup review") }
        let report = try await tab.session.originalTextSaveActivity(in: page, history: history)
        var savedBackups = Set<Data>()
        for record in report.reviews where record.verifiedAt != nil {
            let backup = try await tab.session.readOriginalTextSaveBackup(record, in: page, history: history)
            savedBackups.insert(backup.encoded)
        }
        try UIVerification.require(tab.hasDraftActivity && !report.hasUnavailableRecords && report.reviews.count == 2
            && savedBackups == Set([Wire.original, Wire.edited]), "kDrive Save did not preserve both verified originals")
        try await saveLocally()
        if rememberingConfirmation {
            let localBinding = document.files.binding
            document.reload()
            try await UIVerification.waitUntil("Reload the same local kDrive draft") {
                !document.hasPendingFileWork && document.files.binding != localBinding && document.currentURL == output
            }
            edit(Data("Edit after local Reload.\n".utf8))
            try await respond("Cancel")
            let afterReload = await wire.submissions
            try UIVerification.require(afterReload == 2, "Reload reused the previous editor confirmation")
            edit(Wire.secondEdit)
            try await saveLocally()
        }
        native.performClose(nil)
        try await UIVerification.waitUntil("Close the local kDrive draft") { document.isClosed }
        if rememberingConfirmation {
            try await verifyEarlierRestore(in: browser, window: window, tab: tab, wire: wire, history: history)
            let localBytes = try await Task.detached { try Data(contentsOf: output) }.value
            try UIVerification.require(localBytes == Wire.secondEdit, "Restoring the cloud original changed the retained local draft")
        }
        browser.closeTab(id: tabID)
        await ApplicationKDriveAPI.shared.closeAndDrain()
        try UIVerification.require(!ApplicationKDriveAPI.shared.hasManagedSession && window.attachedSheet == nil,
            "Closing the checked kDrive editor and tab left work to drain")
    }

    private static func verifyEarlierRestore(in browser: BrowserViewController, window: NSWindow, tab: KDriveAPITabController,
        wire: Wire, history: KDriveRESTTextSaveHistory) async throws {
        let editedPage = tab.page?.id
        tab.refresh()
        try await UIVerification.waitUntil("List the current kDrive revision after closing the draft") {
            !tab.isLoading && tab.page?.id != editedPage && tab.page?.items.first?.byteCount == Int64(Wire.secondEdit.count)
        }
        let selector = #selector(BrowserViewController.restoreEarlierKDriveVersion(_:))
        func choose(_ title: String) async throws {
            window.makeKey()
            browser.focusBrowserContent()
            tab.listing.selectSourceIndex(0)
            guard let item = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item), NSApp.sendAction(selector, to: browser, from: item) else {
                throw UIVerification.Failure(message: "The File menu did not offer checked kDrive restore")
            }
            try await UIVerification.waitUntil("Open the selected kDrive version restore sheet") {
                window.attachedSheet?.title == "Restore Earlier kDrive Version" || tab.notice != nil
            }
            guard window.attachedSheet?.title == "Restore Earlier kDrive Version" else {
                throw UIVerification.Failure(message: "The current kDrive selection did not open Restore: \(tab.notice ?? "no status")")
            }
            guard let content = window.attachedSheet?.contentView,
                  let button = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }),
                  button.isEnabled else { throw UIVerification.Failure(message: "The kDrive restore choice was unavailable") }
            button.performClick(nil)
        }
        let earlierPath = "/2/drive/88/files/51/versions/7/download"
        let priorRequests = await wire.requests.count
        try await choose("Cancel")
        try await UIVerification.waitUntil("Cancel the kDrive restore") { tab.canRestoreEarlierVersion }
        let cancelled = await wire.requests.dropFirst(priorRequests)
        let before = await wire.submissions
        try UIVerification.require(before == 2 && !cancelled.contains(earlierPath), "Cancelling the restore sent a body request or write")
        let priorPage = tab.page?.id
        try await choose("Restore as New Version")
        try await UIVerification.waitUntil("Verify the restored kDrive version and refresh its row") {
            !tab.isLoading && tab.page?.id != priorPage && tab.notice?.hasPrefix("Restored the checked text") == true
        }
        let restored = await (wire.contents, wire.submissions, wire.requests.dropFirst(priorRequests).filter { $0 == earlierPath }.count)
        guard let page = tab.page else { throw UIVerification.Failure(message: "Missing the restored kDrive page") }
        let reports = try await tab.session.pendingOriginalTextSaves(in: page, history: history)
        var backups = Set<Data>()
        for record in reports where record.verifiedAt != nil {
            backups.insert(try await tab.session.readOriginalTextSaveBackup(record, in: page, history: history).encoded)
        }
        try UIVerification.require(restored == (Wire.earlier, 3, 2) && reports.count == 3 && tab.hasDraftActivity
            && backups == Set([Wire.original, Wire.edited, Wire.secondEdit]), "Restore did not retain the exact previous version with one checked update")
    }

    private static func verifyFileCopies(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL) async throws {
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing the separate kDrive copy session") }
        let editors = ApplicationLocalTextEditors.shared
        let state = root.appendingPathComponent("new-kdrive-files", isDirectory: true)
        let draftURL = root.appendingPathComponent("kDrive Copy Draft.txt")
        let oldEngine = browser.recoverableFileOperations
        let oldPrompt = browser.operationNamePrompt
        let journal = state.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, protecting: [state],
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = engine
        tab.copyStateDirectoryForVerification = state
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: root, name: draftURL.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            browser.recoverableFileOperations = oldEngine
            browser.operationNamePrompt = oldPrompt
            editors.previewCopyDestinationForVerification = nil
            tab.copyStateDirectoryForVerification = nil
        }
        try UIVerification.require(!tab.canCreateFiles, "A partial root listing admitted a write")
        tab.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open kDrive with separate file creation only") {
            tab.page?.canOfferNewFiles == true && tab.page?.canOfferOriginalTextDraft == false
        }
        window.makeKey()
        browser.focusBrowserContent()
        let create = #selector(BrowserViewController.createTextFile(_:))
        guard let newFile = BrowserMenus.commandItem(create, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the kDrive New File command")
        }
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(browser.validateMenuItem(newFile) && NSApp.sendAction(create, to: browser, from: newFile),
            "The actual File menu did not offer a kDrive New File action")
        try await UIVerification.waitUntil("Cancel the kDrive New File review") { tab.canCreateFiles }
        let cancelled = await wire.createdFiles
        try UIVerification.require(cancelled.isEmpty, "Cancelling New File submitted a request")
        browser.operationNamePrompt = { title, _ in title == FilenamePrompt.newFileTitle ? Wire.emptyName : nil }
        try UIVerification.require(NSApp.sendAction(create, to: browser, from: newFile), "Dispatch the checked kDrive New File")
        try await UIVerification.waitUntil("Verify and list the empty kDrive file") {
            tab.page?.items.contains(where: { $0.name == Wire.emptyName && $0.byteCount == 0 }) == true && !tab.isLoading
        }
        let createFolder = #selector(BrowserViewController.createFolder(_:))
        guard let newFolder = BrowserMenus.commandItem(createFolder, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the kDrive New Folder command")
        }
        browser.operationNamePrompt = { _, _ in nil }
        try UIVerification.require(browser.validateMenuItem(newFolder)
            && tab.table.contextMenuProvider?()?.item(withTitle: "New Folder…") != nil
            && NSApp.sendAction(createFolder, to: browser, from: newFolder), "The kDrive folder creation action was unavailable")
        try await UIVerification.waitUntil("Cancel the kDrive New Folder review") { tab.canCreateFolder }
        let cancelledFolderCount = await wire.folderCreations
        try UIVerification.require(cancelledFolderCount == 0, "Cancelling New Folder submitted a request")
        browser.operationNamePrompt = { title, _ in title == "New Folder" ? Wire.folderName : nil }
        try UIVerification.require(NSApp.sendAction(createFolder, to: browser, from: newFolder), "Dispatch the checked kDrive New Folder")
        try await UIVerification.waitUntil("Verify and list the new kDrive folder") {
            tab.page?.items.contains(where: { $0.id == 66 && $0.name == Wire.folderName && $0.isFolder }) == true && !tab.isLoading
        }
        let checkedFolderCount = await wire.folderCreations, folderReads = await wire.requests
        try UIVerification.require(checkedFolderCount == 1 && folderReads.contains("/3/drive/88/files/66"),
            "The created kDrive folder was not independently read back")
        guard let original = tab.page?.items.firstIndex(where: { $0.id == 51 }) else {
            throw UIVerification.Failure(message: "New File displaced the original kDrive row")
        }
        tab.listing.selectSourceIndex(original)
        browser.editTextInTraverse(nil)
        try await UIVerification.waitUntil("Open an editable kDrive draft with separate publication") {
            editors.documentForVerification(at: draftURL)?.window.surface.textView.isEditable == true && !tab.isLoading
        }
        guard let document = editors.documentForVerification(at: draftURL), let editor = document.window.window,
              let view = editor.contentView, let publish = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton })
                .first(where: { $0.title == "Publish to kDrive…" }) else {
            throw UIVerification.Failure(message: "Missing the separate kDrive editor action")
        }
        try UIVerification.require(document.window.onSaveConnectedOriginal == nil, "The copy-only draft received original Save authority")
        editor.makeKey()
        let text = document.window.surface.textView
        text.insertText(String(decoding: Wire.copyText, as: UTF8.self), replacementRange: .init(location: 0, length: text.string.utf16.count))
        for response in ["Cancel", "Publish Copy"] {
            try UIVerification.require(publish.isEnabled && document.window.canPublishConnectedDraft?() == true,
                "The checked kDrive Publish Copy action was unavailable")
            publish.performClick(nil)
            try await UIVerification.waitUntil("Show the kDrive copy naming sheet") { editor.attachedSheet != nil }
            guard let sheet = editor.attachedSheet?.contentView,
                  let field = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField }).first(where: \.isEditable),
                  let choice = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSButton }).first(where: { $0.title == response })
            else { throw UIVerification.Failure(message: "Missing the kDrive copy name or confirmation") }
            field.stringValue = Wire.editorCopyName
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
            choice.performClick(nil)
            try await UIVerification.waitUntil("Settle the checked kDrive publication") { !document.hasPendingFileWork && !tab.isLoading }
            let copies = await wire.createdFiles
            try UIVerification.require(copies.count == (response == "Cancel" ? 1 : 2), "The editor did not send exactly the confirmed kDrive copy")
        }
        document.save()
        try await UIVerification.waitUntil("Save the separate kDrive draft on this Mac") { !document.isDirty && !document.hasPendingSave }
        let draft = try await Task.detached { try Data(contentsOf: draftURL) }.value
        let bodies = await wire.createdFiles, source = await wire.contents, edits = await wire.submissions
        let requests = await wire.requests
        try UIVerification.require(bodies == [Wire.emptyName: Data(), Wire.editorCopyName: Wire.copyText]
            && source == Wire.secondEdit && edits == 2 && draft == Wire.copyText
            && requests.contains("/2/drive/88/files/63/download") && requests.contains("/2/drive/88/files/64/download"),
            "The two new kDrive files, separate local Save or independent output readback differed")
        editor.performClose(nil)
        try await UIVerification.waitUntil("Close the separate kDrive draft") { document.isClosed }
        try await verifyPaneCopies(in: browser, window: window, owner: tab, wire: wire, root: root, engine: engine, journal: journal, state: state)
    }

    private static func verifyPaneCopies(in browser: BrowserViewController, window: NSWindow, owner: KDriveAPITabController,
        wire: Wire, root: URL, engine: RecoverableFileOperations, journal: URL, state: URL) async throws {
        guard let workspace = browser.workspace else { throw UIVerification.Failure(message: "Missing the kDrive split workspace") }
        let directory = root.appendingPathComponent("Generated kDrive Pane", isDirectory: true)
        let input = directory.appendingPathComponent("Working Input.bin")
        let output = directory.appendingPathComponent(Wire.paneName)
        try await Task.detached {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Wire.paneBytes.write(to: input, options: .withoutOverwriting)
        }.value
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(directory)),
            "Open a local pane beside the checked kDrive folder")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = engine
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("List the checked local source for kDrive") { !peer.isLoading && peer.rowsByURL[input] != nil }
        peer.renderFilePresentation(selection: [input])
        let clipboardBefore = peer.transferPasteboard.changeCount
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: peer)) else {
            throw UIVerification.Failure(message: "Missing the local-to-kDrive pane command")
        }
        browser.operationNamePrompt = { title, initial in title == "Upload File to kDrive" && initial == "Working Input.bin" ? Wire.paneName : nil }
        try UIVerification.require(peer.validateMenuItem(command) && NSApp.sendAction(action, to: peer, from: command),
            "Send the exact local binary file to the kDrive pane")
        try await UIVerification.waitUntil("Verify the clipboard-free kDrive upload") {
            !owner.isLoading && workspace.activeBrowser === browser && owner.page?.items.contains { $0.name == Wire.paneName } == true
        }
        guard let row = owner.page?.items.firstIndex(where: { $0.name == Wire.paneName }),
              let receive = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the checked kDrive download row or pane command")
        }
        owner.listing.selectSourceIndex(row)
        let oldRecords = Set(try await engine.inspectExistingHistory().records.map(\.id))
        let previous = await wire.requests
        try UIVerification.require(browser.validateMenuItem(receive) && NSApp.sendAction(action, to: browser, from: receive),
            "Copy the exact kDrive file back to the local pane")
        try await UIVerification.waitUntil("Publish the marked kDrive download to the local pane") {
            !owner.isLoading && owner.notice == "Copied to the local pane."
        }
        let (published, original, mark) = try await Task.detached {
            (try Data(contentsOf: output), try Data(contentsOf: input),
             try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        }.value
        let packets = await wire.requests, copies = await wire.createdFiles
        let reads = packets.dropFirst(previous.count).filter { $0 == "/2/drive/88/files/65/download" }
        try UIVerification.require(published == Wire.paneBytes && original == Wire.paneBytes && mark && reads.count == 1
            && copies[Wire.paneName] == Wire.paneBytes && copies.count == 3 && peer.transferPasteboard.changeCount == clipboardBefore,
            "The pane transfers changed the source or clipboard, or skipped marked byte readback")
        let new = try await engine.inspectExistingHistory().records.filter { !oldRecords.contains($0.id) && $0.canUndo }
        guard new.count == 1, let copy = new.first else { throw UIVerification.Failure(message: "The pane download recorded no local Undo") }
        let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: copy.id)
        let after = await wire.requests
        try UIVerification.require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && FileManager.default.fileExists(atPath: input.path) && after == packets,
            "Cold Undo of the pane copy changed the local original or called kDrive")
    }

    private static func verifyFolderDownload(in browser: BrowserViewController, window: NSWindow, wire: Wire, root: URL) async throws {
        guard let owner = browser.currentKDriveAPITab, let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Missing the kDrive folder source")
        }
        let parent = root.appendingPathComponent("Generated Folder Receiver", isDirectory: true)
        try await Task.detached { try FileManager().createDirectory(at: parent, withIntermediateDirectories: false) }.value
        let journal = root.appendingPathComponent("folder-download-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let older = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = older }
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("List the qualified kDrive folder") {
            owner.page?.items.contains(where: { $0.name == Wire.downloadFolderName }) == true
        }
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(parent)), "Open the local receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = engine
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("Open the receiving directory") { !peer.isLoading && peer.location.directoryURL == parent }
        workspace.activate(browser, focus: false)
        guard let index = owner.page?.items.firstIndex(where: { $0.name == Wire.downloadFolderName }) else {
            throw UIVerification.Failure(message: "Missing the listed kDrive folder")
        }
        owner.listing.selectSourceIndex(index)
        let copy = #selector(BrowserViewController.copyToOtherPane(_:)), download = #selector(BrowserViewController.downloadKDriveFolder(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(copy, in: menu), let save = BrowserMenus.commandItem(download, in: menu) else {
            throw UIVerification.Failure(message: "Missing the kDrive folder commands")
        }
        try UIVerification.require(command.title == "Copy Folder to Local Pane…" && browser.validateMenuItem(command)
            && browser.validateMenuItem(save) && owner.menu()?.item(withTitle: "Download Folder…") != nil,
            "The selected kDrive folder did not offer both native local destinations")
        func button(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(NSApp.sendAction(copy, to: browser, from: command), "Review the checked kDrive folder copy")
        try await UIVerification.waitUntil("Show the native folder review") { button("Copy Folder") != nil }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Retire the cancelled review") { window.attachedSheet == nil && owner.canDownloadFolder }
        let declined = await wire.folderBodyRequests
        try UIVerification.require(declined.isEmpty, "Cancelling the kDrive folder review downloaded file bodies")
        try UIVerification.require(NSApp.sendAction(copy, to: browser, from: command), "Open the confirmed kDrive folder review")
        try await UIVerification.waitUntil("Offer the single confirmed folder copy") { button("Copy Folder") != nil }
        await wire.pauseFolderDownload()
        button("Copy Folder")?.performClick(nil)
        do {
            try await UIVerification.waitUntil("Show cancellable kDrive folder progress") {
                owner.isLoading && owner.transferProgress?.completed == 0 && browser.statusContextButton.title == "Stop"
            }
        } catch {
            await wire.resumeFolderDownload()
            throw error
        }
        await wire.resumeFolderDownload()
        try await UIVerification.waitUntil("Show the verified kDrive folder result") {
            !owner.isLoading && owner.notice == "Copied the folder to the local pane."
        }
        let output = parent.appendingPathComponent(Wire.downloadFolderName, isDirectory: true)
        let nested = output.appendingPathComponent("Nested", isDirectory: true)
        let first = output.appendingPathComponent("One.bin"), second = nested.appendingPathComponent("Two.txt")
        let verified = try await Task.detached {
            try Data(contentsOf: first) == Wire.downloadFolderFirst && Data(contentsOf: second) == Wire.downloadFolderSecond
                && [output, first, nested, second].allSatisfy {
                    try $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
                }
        }.value
        let received = await wire.folderBodyRequests
        try UIVerification.require(verified && received.sorted() == [81, 83], "The local folder lacked exact checked bodies or native marks")
        let records = try await engine.inspectExistingHistory().records.filter(\.canUndo)
        guard records.count == 1, let record = records.first else {
            throw UIVerification.Failure(message: "The kDrive folder did not make one local Undo record")
        }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let inverse = await cold.undo(recordID: record.id)
        let afterUndo = await wire.folderBodyRequests
        try UIVerification.require(inverse.result.disposition == .succeeded && !FileManager().fileExists(atPath: output.path)
            && afterUndo == received, "Cold Undo did not keep the kDrive source independent")
        try JSONSerialization.data(withJSONObject: ["verifiedFiles": received.count, "checkedColdUndo": true, "reviewCancelled": true])
            .write(to: root.appendingPathComponent("evidence/kdrive-folder-download.json"), options: .withoutOverwriting)
    }

    private static func verifyTrash(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire) async throws {
        let action = #selector(BrowserViewController.reviewKDriveTrash(_:))
        guard let owner = browser.currentKDriveAPITab, let shown = owner.page,
              let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Missing the connected kDrive Trash command")
        }
        let before = await wire.requests.count
        try UIVerification.require(owner.menu()?.item(withTitle: "kDrive Trash…") != nil && browser.validateMenuItem(item)
            && NSApp.sendAction(action, to: browser, from: item), "A read-only kDrive connection could not review its Trash")
        try await UIVerification.waitUntil("Show the private kDrive Trash") { window.attachedSheet?.title == "kDrive Trash" }
        guard let view = window.attachedSheet?.contentView else { throw UIVerification.Failure(message: "Missing the kDrive Trash sheet") }
        let controls = UIVerification.viewTree(from: view)
        guard let table = controls.compactMap({ $0 as? NSTableView }).first,
              let search = controls.compactMap({ $0 as? NSSearchField }).first,
              let done = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Done" }) else {
            throw UIVerification.Failure(message: "Missing the kDrive Trash list, filter or Done button")
        }
        func labels(in row: Int) -> [String] {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { return [] }
            return UIVerification.viewTree(from: cell).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        try UIVerification.require(table.numberOfRows == 2 && labels(in: 0).contains("Discarded.txt")
            && labels(in: 0).contains(where: { $0.contains("Trashed") }) && labels(in: 1).contains("Discarded Folder"),
            "The kDrive sheet did not show the checked private file, folder and deletion time")
        search.stringValue = "Folder"
        search.sendAction(search.action, to: search.target)
        try UIVerification.require(table.numberOfRows == 1 && labels(in: 0).contains("Discarded Folder"),
            "Filtering kDrive Trash did not stay within the loaded listing")
        done.performClick(nil)
        try await UIVerification.waitUntil("Close kDrive Trash in the same folder") { window.attachedSheet == nil && owner.canReviewTrash }
        let calls = await wire.requests.dropFirst(before), writes = await wire.submissions
        try UIVerification.require(owner.page?.id == shown.id && writes == 0 && calls == [
            "/2/profile", "/2/drive/88", "/3/drive/88/trash", "/3/drive/88/trash", "/2/profile", "/2/drive/88"
        ], "Reviewing kDrive Trash changed the folder or sent an unrelated request")
        owner.copyStateDirectoryForVerification = root.appendingPathComponent("checked-empty-trash-activity", isDirectory: true)
        defer { owner.copyStateDirectoryForVerification = nil }
        let activity = #selector(BrowserViewController.reviewKDriveTrashActivity(_:))
        guard let command = BrowserMenus.commandItem(activity, in: BrowserMenus.menu(.file, target: browser)) else {
            throw UIVerification.Failure(message: "Trash Activity disappeared when there was no pending badge")
        }
        try UIVerification.require(!owner.hasTrashActivity && browser.validateMenuItem(command)
            && NSApp.sendAction(activity, to: browser, from: command), "The File menu could not look up local Trash Activity")
        try await UIVerification.waitUntil("Check local Trash Activity without an active badge") {
            owner.notice?.contains("no moves to kDrive Trash to review") == true
        }
        try UIVerification.require(await wire.requests.count == before + calls.count && !owner.hasTrashActivity,
            "Checking empty local Trash Activity changed provider state")
        try JSONSerialization.data(withJSONObject: ["readOnly": true, "privateRows": 2, "listingPages": 2, "filteredLocally": true,
            "manualLocalActivity": true])
            .write(to: root.appendingPathComponent("evidence/kdrive-trash.json"), options: .withoutOverwriting)
    }

    private static func verifyMoveToTrash(in browser: BrowserViewController, window: NSWindow, root: URL, wire: Wire) async throws {
        guard let tab = browser.currentKDriveAPITab else { throw UIVerification.Failure(message: "Missing the kDrive tab owner") }
        tab.copyStateDirectoryForVerification = root.appendingPathComponent("checked-kdrive-trash", isDirectory: true)
        defer { tab.copyStateDirectoryForVerification = nil }
        let command = #selector(BrowserViewController.trashSelection(_:))
        browser.focusBrowserContent()
        tab.listing.selectSourceIndex(0)
        try UIVerification.require(!browser.commandEnabled(command), "A kDrive folder could be moved to Trash")
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the private kDrive folder") { tab.page?.items.first?.name == "Note.txt" }
        tab.listing.selectSourceIndex(0)
        func button(_ title: String) -> NSButton? {
            guard let sheet = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: sheet).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        try UIVerification.require(browser.commandEnabled(command) && tab.menu()?.item(withTitle: "Move to kDrive Trash…") != nil
            && !tab.canCreateFiles && !tab.canRenameSelectedItem, "The session-only Trash option did not stay separate from other writes")
        browser.trashSelection(nil)
        try await UIVerification.waitUntil("Review moving one file to kDrive Trash") { button("Move to Trash") != nil }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel the move to kDrive Trash") {
            window.attachedSheet == nil && browser.commandEnabled(command)
        }
        try UIVerification.require(await wire.trashSubmissions == 0, "Cancel moved the selected kDrive file")
        browser.trashSelection(nil)
        try await UIVerification.waitUntil("Confirm moving the selected file to kDrive Trash") { button("Move to Trash") != nil }
        button("Move to Trash")?.performClick(nil)
        try await UIVerification.waitUntil("Show verified kDrive Trash and refresh") {
            tab.page?.items.isEmpty == true && !tab.isLoading && tab.notice?.contains("Moved “Note.txt”") == true
        }
        let requests = await wire.requests
        let submissions = await wire.trashSubmissions
        try UIVerification.require(submissions == 1 && requests.filter { $0 == "/3/drive/88/trash/51" }.count == 1
            && !requests.contains(where: { $0.hasSuffix("/download") }) && !tab.hasTrashActivity
            && !browser.commandEnabled(command), "The native review did not make one checked metadata-only Trash move")
        try JSONSerialization.data(withJSONObject: ["generatedTrashMove": true, "cancelledWithoutWrite": true,
            "submissions": submissions, "verifiedExactTrashID": true, "pendingActivity": false])
            .write(to: root.appendingPathComponent("evidence/kdrive-file-trash.json"), options: .withoutOverwriting)
    }

    private enum PaneCopyReply: Sendable { case verified, lost, interruptedReadback }

    private static func verifyConnectedPaneCopy(in browser: BrowserViewController, window: NSWindow,
        sourceWire: Wire, root: URL, reply: PaneCopyReply, copyingEarlier: Bool) async throws {
        guard let source = browser.currentKDriveAPITab, let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Missing the kDrive source pane")
        }
        let state = root.appendingPathComponent("kdrive-pane-copy-state", isDirectory: true)
        source.copyStateDirectoryForVerification = state
        source.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the source kDrive folder") { source.page?.items.first?.name == "Note.txt" }
        let copyName = copyingEarlier ? Wire.versionCopyName : "Note.txt"
        let resultName = reply == .interruptedReadback ? "Received " + copyName : copyName
        let sourceBody = copyingEarlier ? "/2/drive/88/files/51/versions/7/download" : "/2/drive/88/files/51/download"
        let wire = PaneReceiverWire(reply: reply, requestedName: copyName, resultName: resultName,
                                    bytes: copyingEarlier ? Wire.earlier : Wire.original)
        func receivingSession() -> KDriveRESTSession {
            KDriveRESTSession(generatedHTTPReply: { try await wire.send($0, limit: $1) })
        }
        let session = receivingSession()
        let receivingRoot = try await session.connect(token: PaneReceiverWire.token, driveID: 89, permittingFileCopies: true)
        let placed = try await session.openFolder(42, in: receivingRoot)
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .computer), "Open the receiving kDrive pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        let receiver = KDriveAPITabController(session: session, root: placed, savedShortcut: nil)
        receiver.copyStateDirectoryForVerification = state
        try UIVerification.require(peer.installKDriveAPITab(receiver, nickname: "Receiving kDrive"), "Install the second kDrive connection")
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(0)
        let selector = #selector(BrowserViewController.copyToOtherPane(_:))
        func dispatchCopy() async throws {
            if copyingEarlier {
                let history = #selector(BrowserViewController.showKDriveVersionHistory(_:))
                guard let item = BrowserMenus.commandItem(history, in: BrowserMenus.menu(.file, target: browser)) else {
                    throw UIVerification.Failure(message: "Missing Version History for the kDrive pane copy")
                }
                try UIVerification.require(browser.validateMenuItem(item) && NSApp.sendAction(history, to: browser, from: item),
                    "Open Version History from the selected kDrive file")
                try await UIVerification.waitUntil("Offer a separate copy of the earlier version") {
                    sheetButton("Copy Version in kDrive…")?.isEnabled == true
                }
                sheetButton("Copy Version in kDrive…")?.performClick(nil)
                return
            }
            let context = source.menu()?.item(withTitle: "Copy to kDrive Pane…")
            guard let file = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser)),
                  file.title == "Copy to kDrive Pane…", context?.target === source else {
                throw UIVerification.Failure(message: "The kDrive pane copy was missing from the File or selection menu")
            }
            try UIVerification.require(browser.validateMenuItem(file) && NSApp.sendAction(selector, to: browser, from: file),
                "Dispatch Copy to the independently connected kDrive pane")
        }
        func sheetButton(_ title: String) -> NSButton? {
            guard let view = window.attachedSheet?.contentView else { return nil }
            return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first(where: { $0.title == title })
        }
        func reviewCopy() async throws {
            try await dispatchCopy()
            try await UIVerification.waitUntil("Review the kDrive copy destination") {
                sheetButton(copyingEarlier ? "Copy Version" : "Copy")?.isEnabled == true
            }
            guard let review = window.attachedSheet?.contentView else { throw UIVerification.Failure(message: "Missing Copy review") }
            let views = UIVerification.viewTree(from: review)
            if copyingEarlier, reply == .verified {
                guard let picker = views.compactMap({ $0 as? NSPopUpButton }).first else {
                    throw UIVerification.Failure(message: "Missing the current folder and peer kDrive choices")
                }
                try UIVerification.require(picker.indexOfSelectedItem == 0 && picker.itemTitles.first == "Current folder"
                    && picker.itemTitles.last?.contains("Generated Receiver") == true
                    && picker.itemTitles.last?.contains("Receiving Folder") == true,
                    "The target picker did not default to the current folder and name the receiving account")
                picker.selectItem(at: 1)
                picker.sendAction(picker.action, to: picker.target)
            } else {
                try UIVerification.require(views.compactMap { $0 as? NSTextField }
                    .contains(where: { $0.stringValue.contains("Generated Receiver") && $0.stringValue.contains("Receiving Folder") }),
                    "The copy review did not name the receiving account and folder")
            }
        }
        let originalPackets = await sourceWire.requests.count
        let confirmTitle = copyingEarlier ? "Copy Version" : "Copy"
        try await reviewCopy()
        sheetButton("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Cancel without copying the source body") {
            window.attachedSheet == nil && source.canCopyToKDrivePane
        }
        let declined = await sourceWire.requests.dropFirst(originalPackets)
        let declinedSends = await wire.submissions
        try UIVerification.require(declinedSends == 0 && !declined.contains(sourceBody),
            "Cancelling a reviewed kDrive copy read the file body or sent a create")
        if copyingEarlier, reply == .verified {
            try await reviewCopy()
            let oldDestination = receiver.page?.id
            receiver.refresh()
            try await UIVerification.waitUntil("Replace the receiving listing while the version copy is awaiting confirmation") {
                !receiver.isLoading && receiver.page?.id != oldDestination
            }
            sheetButton(confirmTitle)?.performClick(nil)
            try await UIVerification.waitUntil("Refuse the earlier copy to the stale receiving listing") {
                window.attachedSheet == nil && source.canCopyToKDrivePane
            }
            let packets = await sourceWire.requests.dropFirst(originalPackets), sends = await wire.submissions
            try UIVerification.require(sends == 0 && !packets.contains(sourceBody),
                "A replaced receiving listing read the earlier version or sent a create")
        }
        try await reviewCopy()
        sheetButton(confirmTitle)?.performClick(nil)
        if reply != .verified {
            try await UIVerification.waitUntil("Show the unconfirmed kDrive copy and its receiving Activity") {
                !receiver.isLoading && receiver.hasCopyActivity && source.notice?.contains("receiving connection") == true
            }
            let beforeRefresh = source.page?.id
            source.refresh()
            try await UIVerification.waitUntil("Refresh the sender's unrelated account") {
                !source.isLoading && source.page?.id != beforeRefresh
            }
            try UIVerification.require(!source.hasCopyActivity, "Another kDrive account showed the receiving copy record")
            peer.closeTab(id: peer.activeID)
            let fresh = receivingSession()
            let freshRoot = try await fresh.connect(token: PaneReceiverWire.token, driveID: 89)
            let reopenedPage = reply == .interruptedReadback ? try await fresh.openFolder(42, in: freshRoot) : freshRoot
            let beforeInstall = await wire.calls
            let reopened = KDriveAPITabController(session: fresh, root: reopenedPage, savedShortcut: nil)
            reopened.copyStateDirectoryForVerification = state
            try UIVerification.require(peer.installKDriveAPITab(reopened), "Reconnect to the receiving account")
            workspace.activate(peer, focus: false)
            try await UIVerification.waitUntil("Find the pending copy in the reconnected account footer") {
                reopened.hasCopyActivity && peer.statusContextButton.title == "Copy Activity…"
            }
            let afterInstall = await wire.calls
            try UIVerification.require(beforeInstall == afterInstall, "The passive Copy Activity check contacted kDrive")
            peer.statusContextButton.performClick(nil)
            try await UIVerification.waitUntil("Open the receiving account Copy Activity") { sheetButton("Check Result") != nil }
            let whenOpened = await wire.calls
            try UIVerification.require(whenOpened == beforeInstall, "Opening Copy Activity contacted kDrive")
            if reply == .interruptedReadback {
                sheetButton("Check Result")?.performClick(nil)
                try await UIVerification.waitUntil("Verify the acknowledged copy under the provider’s name") {
                    reopened.notice?.contains("Verified “\(resultName)” in kDrive") == true && !reopened.isLoading
                }
                let submitted = await wire.submissions, reads = await wire.readback
                try UIVerification.require(submitted == 1 && reads == 2,
                    "Review repeated an upload or did not read the exact acknowledged copy")
                try JSONSerialization.data(withJSONObject: ["providerNameVerified": true, "sentOnce": true,
                    "coldReads": reads - 1, "passiveProviderRequests": 0])
                    .write(to: root.appendingPathComponent("evidence/kdrive-acknowledged-copy.json"), options: .withoutOverwriting)
                return
            }
            sheetButton("Cancel")?.performClick(nil)
            try await UIVerification.waitUntil("Close the receiving Copy Activity sheet") { window.attachedSheet == nil }
            let afterReview = await wire.calls, submitted = await wire.submissions
            try UIVerification.require(afterReview == beforeInstall && submitted == 1,
                "Opening cold Copy Activity read or resubmitted the provider file")
            try JSONSerialization.data(withJSONObject: ["sentOnce": submitted == 1, "coldActivityVisible": true, "passiveProviderRequests": 0])
                .write(to: root.appendingPathComponent("evidence/kdrive-copy-activity.json"), options: .withoutOverwriting)
            return
        }
        try await UIVerification.waitUntil("Show the verified file only in the receiving kDrive pane") {
            !receiver.isLoading && receiver.page?.items.contains(where: { $0.name == copyName }) == true
                && source.notice == "Created “\(copyName)” in kDrive."
        }
        let sourcePackets = await sourceWire.requests.dropFirst(originalPackets)
        let created = await wire.submissions, readback = await wire.readback
        let sourceChanges = await sourceWire.submissions
        try UIVerification.require(created == 1 && readback == 1 && sourceChanges == 0
            && sourcePackets.filter { $0 == sourceBody }.count == 1
            && (!copyingEarlier || !sourcePackets.contains("/2/drive/88/files/51/download"))
            && source.page?.items.map(\.name) == ["Note.txt"], "The checked copy changed the source or skipped independent readback")
        try JSONSerialization.data(withJSONObject: ["verifiedCopies": created, "declinedCopies": 1, "readback": readback,
            "earlierVersion": copyingEarlier, "staleDestinationsRefused": copyingEarlier ? 1 : 0])
            .write(to: root.appendingPathComponent("evidence/kdrive-pane-copy.json"), options: .withoutOverwriting)
    }

    private actor PaneReceiverWire {
        static let token = "generated-kdrive-native-receiver"
        private let reply: PaneCopyReply
        private let requestedName: String
        private let resultName: String
        private let bytes: Data
        private(set) var submissions = 0
        private(set) var readback = 0
        private(set) var calls = 0

        init(reply: PaneCopyReply, requestedName: String, resultName: String, bytes: Data) {
            self.reply = reply
            self.requestedName = requestedName
            self.resultName = resultName
            self.bytes = bytes
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token
            else { throw KDriveRESTFailure.unexpectedReply }
            calls += 1
            let root = #"{"id":1,"drive_id":89,"parent_id":0,"name":"Root","type":"dir","visibility":"is_root","capabilities":{"can_read":true}}"#
            let folder = #"{"id":42,"drive_id":89,"parent_id":1,"name":"Receiving Folder","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true,"can_create_file":true,"can_upload":true}}"#
            let output = #"{"id":65,"drive_id":89,"parent_id":42,"name":"\#(resultName)","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(bytes.count),"mime_type":"text/plain","etag":"9923456789abcdef","capabilities":{"can_read":true}}"#
            func single(_ value: String) -> String { #"{"result":"success","data":\#(value)}"# }
            func listing(_ value: String) -> String {
                #"{"result":"success","data":[\#(value)],"cursor":null,"has_more":false,"response_at":1795000000}"#
            }
            if request.httpMethod == "POST" {
                let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                guard submissions == 0, url.path == "/3/drive/89/upload", request.httpBody == bytes,
                      values.contains(.init(name: "directory_id", value: "42")),
                      values.contains(.init(name: "file_name", value: requestedName)),
                      values.contains(.init(name: "conflict", value: "error"))
                else { throw KDriveRESTFailure.unexpectedReply }
                submissions += 1
                if reply == .lost { throw KDriveRESTFailure.unavailable }
                return (200, Data(single(output).utf8), [:])
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw KDriveRESTFailure.unexpectedReply }
            let value: String
            switch url.path {
            case "/2/profile": value = single(#"{"id":21,"display_name":"Generated Receiver"}"#)
            case "/2/drive/89": value = single(#"{"id":89,"name":"Receiving Drive","account_id":31,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/89/files/1": value = single(root)
            case "/3/drive/89/files/42": value = single(folder)
            case "/3/drive/89/files/1/files": value = listing(folder)
            case "/3/drive/89/files/42/files": value = listing(submissions == 1 ? output : "")
            case "/3/drive/89/files/65" where submissions == 1: value = single(output)
            case "/2/drive/89/files/65/download" where submissions == 1 && limit == bytes.count:
                readback += 1
                if reply == .interruptedReadback, readback == 1 { return (503, Data(), [:]) }
                return (200, bytes, ["Content-Type": "text/plain"])
            default: throw KDriveRESTFailure.unexpectedReply
            }
            return (200, Data(value.utf8), [:])
        }
    }

    private static func verifyGeneratedPaneGroup(in browser: BrowserViewController, wire: Wire, root: URL) async throws {
        guard let owner = browser.currentKDriveAPITab, let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Missing the generated kDrive group workspace")
        }
        let previousPrompt = browser.operationNamePrompt
        let state = root.appendingPathComponent("group-state", isDirectory: true)
        owner.copyStateDirectoryForVerification = state
        defer {
            owner.copyStateDirectoryForVerification = nil
            browser.operationNamePrompt = previousPrompt
        }
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Open the private folder for multi-file kDrive upload") {
            owner.page?.canOfferNewFiles == true && owner.canReceiveLocalFile
        }
        let directory = root.appendingPathComponent("Generated kDrive Group", isDirectory: true)
        let files = Wire.groupNames.map { directory.appendingPathComponent($0) }
        try await Task.detached {
            try FileManager().createDirectory(at: directory, withIntermediateDirectories: false)
            for (file, bytes) in zip(files, Wire.groupBodies) { try bytes.write(to: file, options: .withoutOverwriting) }
        }.value
        workspace.activate(browser, focus: false)
        try UIVerification.require(workspace.splitActive(at: .trailing, showing: .directory(directory)), "Open the local source pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"))
        defer {
            peer.closeTab(id: peer.activeID)
            workspace.activate(browser, focus: false)
        }
        try await UIVerification.waitUntil("List both generated local upload inputs") {
            !peer.isLoading && files.allSatisfy { peer.rowsByURL[$0] != nil }
        }
        try await verifyPaneGroup(files, to: owner, from: peer, browser: browser, wire: wire)
        try JSONSerialization.data(withJSONObject: ["verifiedUploads": files.count, "mode": "kdrive-generated-pane-group"])
            .write(to: root.appendingPathComponent("evidence/kdrive-group.json"), options: .withoutOverwriting)
    }

    private static func verifyPaneGroup(_ files: [URL], to owner: KDriveAPITabController, from peer: BrowserViewController,
        browser: BrowserViewController, wire: Wire) async throws {
        let before = await wire.requests.count
        let selector = #selector(BrowserViewController.copyToOtherPane(_:))
        func send() throws {
            peer.workspace?.activate(peer, focus: false)
            peer.focusBrowserContent()
            peer.renderFilePresentation(selection: Set(files))
            guard let item = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: peer)),
                  peer.validateMenuItem(item), NSApp.sendAction(selector, to: peer, from: item) else {
                throw UIVerification.Failure(message: "The local pane did not dispatch a checked kDrive group")
            }
        }
        browser.operationNamePrompt = { _, _ in nil }
        try send()
        try await UIVerification.waitUntil("Cancel a two-file kDrive copy") {
            peer.workspace?.activeBrowser === browser && owner.canReceiveLocalFile
        }
        let cancelled = await wire.requests.count
        try UIVerification.require(cancelled == before, "Cancelling the group contacted kDrive")
        browser.operationNamePrompt = { title, destination in
            title == "Upload Files" && destination == "Personal in kDrive" ? "Reviewed group" : nil
        }
        await wire.pauseGroupUpload()
        do {
            try send()
            try await UIVerification.waitUntil("Show kDrive upload progress in the footer") {
                owner.transferProgress == .init(completed: 0, total: 2) && browser.statusContextButton.title == "Stop"
            }
        } catch {
            await wire.resumeGroupUpload()
            throw error
        }
        await wire.resumeGroupUpload()
        try await UIVerification.waitUntil("List both verified kDrive uploads") {
            !owner.isLoading && owner.transferProgress == nil
                && Wire.groupNames.allSatisfy { name in owner.page?.items.contains { $0.name == name } == true }
        }
        let uploaded = await wire.createdFiles, calls = await wire.requests.dropFirst(before)
        try UIVerification.require(zip(Wire.groupNames, Wire.groupBodies).allSatisfy { uploaded[$0.0] == $0.1 }
            && [70, 71].allSatisfy { id in calls.filter { $0 == "/2/drive/88/files/\(id)/download" }.count == 1 },
            "The pane group skipped a verified kDrive upload or its readback")
    }

    private actor Wire {
        static let token = "generated-kdrive-native-fixture"
        static let original = Data("Before row.\n".utf8)
        static let edited = Data("After the checked kDrive edit.\n".utf8)
        static let secondEdit = Data("A second verified edit from the same local draft.\n".utf8)
        static let earlier = Data("An earlier kDrive version.\n".utf8)
        static let emptyName = "Blank"
        static let editorCopyName = "Edited kDrive Copy.txt"
        static let copyText = Data("A separate kDrive draft remains a separate file.\n".utf8)
        static let paneName = "Peer Copy.bin"
        static let paneBytes = Data([0, 255, 213, 0, 2, 5])
        static let folderName = "Reviewed kDrive Folder"
        static let savedName = "From Saved kDrive"
        static let duplicateName = "Note Copy.txt"
        static let versionCopyName = "Note (earlier version).txt"
        static let renamedName = "Reviewed Note.txt"
        static let emptyFolderName = "Empty Rename Folder"
        static let renamedFolder = "Checked Renamed Folder"
        static let groupNames = ["Group One.txt", "Group Two.txt"]
        static let groupBodies = [Data("Group one.\n".utf8), Data("Group two.\n".utf8)]
        static let downloadFolderName = "Work Notes"
        static let downloadFolderFirst = Data([0x00, 0x50, 0xff])
        static let downloadFolderSecond = Data("Checked nested source.\n".utf8)
        static let largeBytes = Data(repeating: 0x96, count: (5 << 20) + 29)
        private static let largerDelivery = "https://kdrive-node.download.kdrive.infomaniakusercontent.com/native-kdrive-receipt?test=generated"
        private static let copyNamesByID = [63: emptyName, 64: editorCopyName, 65: paneName, 67: savedName,
            68: duplicateName, 69: versionCopyName, 70: groupNames[0], 71: groupNames[1]]
        private static let tags = ["0123456789abcdef", "abcdef0123456789", "fedcba9876543210", "56789abcdef01234"]
        private(set) var contents = Wire.original
        private(set) var submissions = 0
        private(set) var renameSubmissions = 0
        private(set) var folderRenameSubmissions = 0
        private(set) var trashSubmissions = 0
        private(set) var paneMoveSubmissions = 0
        private let offerRenameFolders: Bool
        private let offerFolderDownload: Bool
        private let offerTrash: Bool
        private let fileTrashEnabled: Bool
        private let fileMoveEnabled: Bool
        private(set) var createdFiles: [String: Data] = [:]
        private(set) var folderCreations = 0
        private var operationTokens: Set<UUID> = []
        private(set) var requests: [String] = []
        private var storageUsed = 3 << 20
        private var groupPaused = false
        private var folderDownloadPaused = false
        private var offersLargerDownload = false
        private var largerDownloadPaused = false
        private(set) var folderBodyRequests: [Int] = []

        init(offerRenameFolders: Bool, offerFolderDownload: Bool = false, offerTrash: Bool = false,
             fileTrashEnabled: Bool = false, fileMoveEnabled: Bool = false) {
            self.offerRenameFolders = offerRenameFolders
            self.offerFolderDownload = offerFolderDownload
            self.offerTrash = offerTrash
            self.fileTrashEnabled = fileTrashEnabled
            self.fileMoveEnabled = fileMoveEnabled
        }

        func updateStorageFixture(to used: Int) { storageUsed = used }
        func pauseGroupUpload() { groupPaused = true }
        func resumeGroupUpload() { groupPaused = false }
        func pauseFolderDownload() { folderDownloadPaused = true }
        func resumeFolderDownload() { folderDownloadPaused = false }
        func showLargerDownload() { offersLargerDownload = true; largerDownloadPaused = true }
        func hideLargerDownload() { offersLargerDownload = false }
        func releaseLargerDownload() { largerDownloadPaused = false }

        func downloadReply(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            if request.url?.absoluteString == Self.largerDelivery {
                guard offersLargerDownload, request.httpMethod == "GET", request.httpBody == nil, limit == Self.largeBytes.count,
                      request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                while largerDownloadPaused { try await Task.sleep(for: .milliseconds(20)) }
                requests.append("/native-kdrive-receipt")
                return (200, Self.largeBytes, ["Content-Type": "application/octet-stream"])
            }
            let (status, bytes) = try await send(request, limit: limit)
            if request.url?.path == "/2/drive/88/files/86/download", status == 302 {
                return (status, bytes, ["Location": Self.largerDelivery])
            }
            let headers = request.url?.path.hasSuffix("/download") == true ? ["Content-Type": "application/octet-stream"] : [:]
            return (status, bytes, headers)
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            guard let url = request.url, url.scheme == "https", url.host == "api.infomaniak.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token else {
                throw KDriveRESTFailure.unexpectedReply
            }
            let root = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","visibility":"is_root","capabilities":{"can_read":true}}"#
            let child = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","created_at":1793900000,"created_by":17,"capabilities":{"can_read":true,"can_create_file":true,"can_create_directory":true,"can_upload":true}}"#
            let moveDestination = #"{"id":84,"drive_id":88,"parent_id":40,"name":"Move Destination","type":"dir","status":"ok","visibility":"is_in_private_space","created_at":1794000000,"created_by":17,"capabilities":{"can_read":true,"can_write":true,"can_create_file":true}}"#
            let folder = #"{"id":66,"drive_id":88,"parent_id":40,"name":"\#(Self.folderName)","type":"dir","status":"ok","visibility":"is_in_private_space","capabilities":{"can_read":true}}"#
            let downloadFolder = #"{"id":80,"drive_id":88,"parent_id":40,"name":"\#(Self.downloadFolderName)","type":"dir","status":"ok","visibility":"is_in_private_space","capabilities":{"can_read":true}}"#
            let nestedDownloadFolder = #"{"id":82,"drive_id":88,"parent_id":80,"name":"Nested","type":"dir","status":"ok","visibility":"is_in_private_space","capabilities":{"can_read":true}}"#
            let firstDownloadMember = #"{"id":81,"drive_id":88,"parent_id":80,"name":"One.bin","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(Self.downloadFolderFirst.count),"mime_type":"application/octet-stream","etag":"0123456789a0cdef","capabilities":{"can_read":true,"can_download":true}}"#
            let secondDownloadMember = #"{"id":83,"drive_id":88,"parent_id":82,"name":"Two.txt","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(Self.downloadFolderSecond.count),"mime_type":"text/plain","etag":"0123456789afcdef","capabilities":{"can_read":true,"can_download":true}}"#
            let largerFile = #"{"id":86,"drive_id":88,"parent_id":40,"name":"Larger.bin","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(Self.largeBytes.count),"revised_at":1794000005,"mime_type":"application/octet-stream","etag":"0123456789abbaef","capabilities":{"can_read":true,"can_download":true}}"#
            func renameFolder(id: Int) -> String {
                let name = id == 74 ? "Nonempty Rename Folder" : (folderRenameSubmissions == 0 ? Self.emptyFolderName : Self.renamedFolder)
                return #"{"id":\#(id),"drive_id":88,"parent_id":40,"name":"\#(name)","type":"dir","status":"ok","visibility":"is_in_private_space","created_at":1795000000,"created_by":17,"lock":null,"capabilities":{"can_read":true,"can_rename":true}}"#
            }
            func file(inTrash: Bool = false) -> String {
                let tag = Self.tags[submissions]
                let name = renameSubmissions == 0 ? "Note.txt" : Self.renamedName
                return #"{"id":51,"drive_id":88,"parent_id":\#(paneMoveSubmissions == 0 ? 40 : 84),"name":"\#(name)","type":"file","status":"\#(inTrash ? "trashed" : "ok")","visibility":"is_in_private_space","size":\#(contents.count),"mime_type":"text/plain","created_by":17,"created_at":1793900000,"revised_at":1794000000,"deleted_at":\#(inTrash ? "1795000000" : "null"),"hash":"xxh3:ee0123456789abcd","lock":null,"etag":"\#(tag)","capabilities":{"can_read":true,"can_write":true,"can_download":true,"can_rename":true,"can_delete":\#(fileTrashEnabled),"can_move":\#(fileMoveEnabled)}}"#
            }
            let more = #"{"id":52,"drive_id":88,"parent_id":1,"name":"Following.txt","type":"file","status":"ok","visibility":"is_in_private_space","size":2}"#
            func list(_ item: String, paged: Bool = false) -> String {
                let cursor = paged ? #""native-cursor""# : "null"
                return #"{"result":"success","data":[\#(item)],"cursor":\#(cursor),"has_more":\#(paged),"response_at":1795000000}"#
            }
            func addedFile(_ name: String, _ contents: Data) -> String {
                let id = Self.copyNamesByID.first(where: { $0.value == name })?.key ?? 0
                return #"{"id":\#(id),"drive_id":88,"parent_id":40,"name":"\#(name)","type":"file","status":"ok","visibility":"is_in_private_space","size":\#(contents.count),"mime_type":"text/plain","etag":"aa0123456789abcd","capabilities":{"can_read":true}}"#
            }
            if request.httpMethod == "DELETE" {
                guard fileTrashEnabled, trashSubmissions == 0, url.path == "/2/drive/88/files/51", url.query == nil,
                      request.httpBody == nil, request.value(forHTTPHeaderField: "If-Match") == nil else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                trashSubmissions += 1
                requests.append("DELETE " + url.path)
                return (200, Data(#"{"result":"success","data":{"cancel_id":"generated-trash-token","valid_until":1795000000}}"#.utf8))
            }
            if request.httpMethod == "POST" {
                if url.path == "/3/drive/88/files/51/move/84" {
                    guard fileMoveEnabled, paneMoveSubmissions == 0, url.query == nil, let data = request.httpBody,
                          request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                          try JSONDecoder().decode([String: String].self, from: data) == ["conflict": "error"] else {
                        throw KDriveRESTFailure.unexpectedReply
                    }
                    paneMoveSubmissions += 1
                    requests.append(url.path)
                    return (200, Data(#"{"result":"success","data":{"cancel_id":"generated-pane-move","valid_until":1795000000}}"#.utf8))
                }
                if url.path == "/2/drive/88/files/51/rename" {
                    guard renameSubmissions == 0, url.query == nil, let data = request.httpBody,
                          request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                          try JSONDecoder().decode([String: String].self, from: data) == ["name": Self.renamedName] else {
                        throw KDriveRESTFailure.unexpectedReply
                    }
                    renameSubmissions += 1
                    requests.append(url.path)
                    return (200, Data(#"{"result":"success","data":{"cancel_id":"51d09dd5-891a-4aba-ae01-f5626252d75f","valid_until":1795000000}}"#.utf8))
                }
                if url.path == "/2/drive/88/files/73/rename" {
                    guard offerRenameFolders, folderRenameSubmissions == 0, url.query == nil, let data = request.httpBody,
                          request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                          try JSONDecoder().decode([String: String].self, from: data) == ["name": Self.renamedFolder] else {
                        throw KDriveRESTFailure.unexpectedReply
                    }
                    folderRenameSubmissions += 1
                    requests.append(url.path)
                    return (200, Data(#"{"result":"success","data":{"cancel_id":"dc2b0537-4a1a-4b40-9094-95b87d5d19c3","valid_until":1795000000}}"#.utf8))
                }
                if url.path == "/3/drive/88/files/40/directory" {
                    guard folderCreations == 0, url.query == nil, let data = request.httpBody,
                          request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                          try JSONDecoder().decode([String: String].self, from: data) == ["name": Self.folderName]
                    else { throw KDriveRESTFailure.unexpectedReply }
                    folderCreations += 1
                    return (200, Data(#"{"result":"success","data":\#(folder)}"#.utf8))
                }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if let name = query.first(where: { $0.name == "file_name" })?.value {
                    let body = request.httpBody ?? Data()
                    let checksum = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                    var expectedBodies = [Self.emptyName: Data(), Self.editorCopyName: Self.copyText,
                                          Self.paneName: Self.paneBytes, Self.savedName: Data(), Self.duplicateName: contents,
                                          Self.versionCopyName: Self.earlier]
                    for (groupName, groupBytes) in zip(Self.groupNames, Self.groupBodies) { expectedBodies[groupName] = groupBytes }
                    guard url.path == "/3/drive/88/upload", request.value(forHTTPHeaderField: "If-Match") == nil,
                          createdFiles[name] == nil, expectedBodies[name] == body,
                          let clientToken = query.first(where: { $0.name == "client_token" })?.value, let uuid = UUID(uuidString: clientToken),
                          query == [.init(name: "directory_id", value: "40"), .init(name: "file_name", value: name),
                                    .init(name: "conflict", value: "error"), .init(name: "client_token", value: clientToken),
                                    .init(name: "total_size", value: String(body.count)), .init(name: "total_chunk_hash", value: "sha256:" + checksum)],
                          operationTokens.insert(uuid).inserted else { throw KDriveRESTFailure.unexpectedReply }
                    if Self.groupNames.contains(name) {
                        while groupPaused { try await Task.sleep(for: .milliseconds(20)) }
                    }
                    createdFiles[name] = body
                    return (200, Data(#"{"result":"success","data":\#(addedFile(name, body))}"#.utf8))
                }
                let editedTexts = [Self.edited, Self.secondEdit, Self.earlier]
                guard editedTexts.indices.contains(submissions) else { throw KDriveRESTFailure.unexpectedReply }
                let edit = editedTexts[submissions]
                let checksum = SHA256.hash(data: edit).map { String(format: "%02x", $0) }.joined()
                guard url.path == "/3/drive/88/upload", request.httpBody == edit,
                      request.value(forHTTPHeaderField: "If-Match") == Self.tags[submissions],
                      query == [.init(name: "file_id", value: "51"), .init(name: "total_size", value: String(edit.count)),
                                .init(name: "total_chunk_hash", value: "sha256:" + checksum)] else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                contents = edit
                submissions += 1
                return (200, Data(#"{"result":"success","data":\#(file())}"#.utf8))
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw KDriveRESTFailure.unexpectedReply }
            var path = url.path
            let value: String
            switch url.path {
            case "/2/profile": value = #"{"result":"success","data":{"id":17,"display_name":"Generated Infomaniak"}}"#
            case "/2/drive/88":
                value = #"{"result":"success","data":{"id":88,"name":"Generated Drive","account_id":27,"in_maintenance":false,"is_locked":false,"size":12582912,"used_size":\#(storageUsed)}}"#
            case "/3/drive/88/trash" where offerTrash:
                let ordered = "limit=64&order_by=deleted_at&order=desc"
                if url.query == ordered {
                    let file = #"{"id":90,"drive_id":88,"parent_id":40,"name":"Discarded.txt","type":"file","status":"trashed","visibility":"is_in_private_space","size":15,"deleted_at":1795000000}"#
                    let shared = #"{"id":91,"drive_id":88,"parent_id":50,"name":"Team File","type":"file","status":"trashed","visibility":"is_in_team_space_folder","size":10,"deleted_at":1794900000}"#
                    value = list(file + "," + shared, paged: true)
                } else if url.query == ordered + "&cursor=native-cursor" {
                    value = list(#"{"id":92,"drive_id":88,"parent_id":40,"name":"Discarded Folder","type":"dir","status":"trashed","visibility":"is_in_private_space","deleted_at":1794800000}"#)
                } else { throw KDriveRESTFailure.unexpectedReply }
            case "/3/drive/88/trash/51" where fileTrashEnabled && trashSubmissions == 1:
                guard url.query == nil else { throw KDriveRESTFailure.unexpectedReply }
                value = #"{"result":"success","data":\#(file(inTrash: true))}"#
            case "/3/drive/88/files/1": value = #"{"result":"success","data":\#(root)}"#
            case "/3/drive/88/files/40": value = #"{"result":"success","data":\#(child)}"#
            case "/3/drive/88/files/84" where fileMoveEnabled: value = #"{"result":"success","data":\#(moveDestination)}"#
            case "/3/drive/88/files/84/files" where fileMoveEnabled: value = list(paneMoveSubmissions == 0 ? "" : file())
            case "/3/drive/88/files/80" where offerFolderDownload: value = #"{"result":"success","data":\#(downloadFolder)}"#
            case "/3/drive/88/files/82" where offerFolderDownload: value = #"{"result":"success","data":\#(nestedDownloadFolder)}"#
            case "/3/drive/88/files/81" where offerFolderDownload: value = #"{"result":"success","data":\#(firstDownloadMember)}"#
            case "/3/drive/88/files/83" where offerFolderDownload: value = #"{"result":"success","data":\#(secondDownloadMember)}"#
            case "/3/drive/88/files/80/files" where offerFolderDownload: value = list(nestedDownloadFolder + "," + firstDownloadMember)
            case "/3/drive/88/files/82/files" where offerFolderDownload: value = list(secondDownloadMember)
            case "/2/drive/88/files/81/download", "/2/drive/88/files/83/download":
                guard offerFolderDownload, request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                else { throw KDriveRESTFailure.unexpectedReply }
                let id = url.path.contains("/81/") ? 81 : 83
                let contents = id == 81 ? Self.downloadFolderFirst : Self.downloadFolderSecond
                guard contents.count == limit else { throw KDriveRESTFailure.unexpectedReply }
                while folderDownloadPaused { try await Task.sleep(for: .milliseconds(20)) }
                folderBodyRequests.append(id)
                requests.append(url.path)
                return (200, contents)
            case "/3/drive/88/files/51": value = #"{"result":"success","data":\#(file())}"#
            case "/3/drive/88/files/86" where offersLargerDownload:
                value = #"{"result":"success","data":\#(largerFile)}"#
            case "/3/drive/88/files/51/versions":
                guard url.query == "page=1&per_page=100&total=true&order_by=created_at&order=desc" else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                value = #"{"result":"success","page":1,"pages":1,"total":1,"items_per_page":100,"data":[{"id":7,"keep_forever":true,"mime_type":"text/plain","size":\#(Self.earlier.count),"created_at":1794000000}]}"#
            case "/2/drive/88/files/51/versions/7/download":
                guard limit == Self.earlier.count, url.query == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Accept") == "application/octet-stream" else { throw KDriveRESTFailure.unexpectedReply }
                requests.append(path)
                return (200, Self.earlier)
            case "/3/drive/88/files/66":
                guard folderCreations == 1, url.query == "with=capabilities" else { throw KDriveRESTFailure.unexpectedReply }
                value = #"{"result":"success","data":\#(folder)}"#
            case "/3/drive/88/files/73", "/3/drive/88/files/74":
                guard offerRenameFolders, url.query == "with=capabilities,etag,lock,hash",
                      let id = Int(url.lastPathComponent) else { throw KDriveRESTFailure.unexpectedReply }
                value = #"{"result":"success","data":\#(renameFolder(id: id))}"#
            case "/3/drive/88/files/73/files", "/3/drive/88/files/74/files":
                guard offerRenameFolders, url.query == "limit=64" else { throw KDriveRESTFailure.unexpectedReply }
                let child = #"{"id":75,"drive_id":88,"parent_id":74,"name":"Child.txt","type":"file","status":"ok","visibility":"is_in_private_space","size":1}"#
                value = list(path.hasSuffix("/74/files") ? child : "")
            case "/3/drive/88/files/63", "/3/drive/88/files/64", "/3/drive/88/files/65", "/3/drive/88/files/67",
                 "/3/drive/88/files/68", "/3/drive/88/files/69", "/3/drive/88/files/70", "/3/drive/88/files/71":
                guard let id = Int(url.lastPathComponent), let name = Self.copyNamesByID[id], let body = createdFiles[name]
                else { throw KDriveRESTFailure.unexpectedReply }
                value = #"{"result":"success","data":\#(addedFile(name, body))}"#
            case "/2/drive/88/files/63/download", "/2/drive/88/files/64/download", "/2/drive/88/files/65/download",
                 "/2/drive/88/files/67/download", "/2/drive/88/files/68/download", "/2/drive/88/files/69/download",
                 "/2/drive/88/files/70/download", "/2/drive/88/files/71/download":
                guard let id = Int(url.deletingLastPathComponent().lastPathComponent), let name = Self.copyNamesByID[id],
                      let body = createdFiles[name], body.count <= limit, url.query == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw KDriveRESTFailure.unexpectedReply }
                requests.append(url.path)
                return (200, body)
            case "/2/drive/88/files/51/download":
                guard contents.count <= limit, url.query == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Accept") == "application/octet-stream"
                else { throw KDriveRESTFailure.unexpectedReply }
                requests.append(url.path)
                return (200, contents)
            case "/2/drive/88/files/86/download" where offersLargerDownload:
                guard limit == Self.largeBytes.count, url.query == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw KDriveRESTFailure.unexpectedReply }
                requests.append(url.path)
                return (302, Data())
            case "/3/drive/88/files/1/files":
                if url.query == "limit=64&cursor=native-cursor" {
                    path += "?cursor"
                    value = list(more)
                } else {
                    guard url.query == "limit=64" else { throw KDriveRESTFailure.unexpectedReply }
                    value = list(child, paged: true)
                }
            case "/3/drive/88/files/40/files":
                let additions = createdFiles.keys.sorted().compactMap { name in createdFiles[name].map { addedFile(name, $0) } }
                let renameFolders = offerRenameFolders ? [renameFolder(id: 73), renameFolder(id: 74)] : []
                let downloads = offerFolderDownload ? [downloadFolder] : []
                let active = trashSubmissions == 0 && paneMoveSubmissions == 0 ? [file()] : []
                let receiving = fileMoveEnabled ? [moveDestination] : []
                let larger = offersLargerDownload ? [largerFile] : []
                value = list((active + additions + (folderCreations == 1 ? [folder] : []) + renameFolders + downloads + receiving + larger).joined(separator: ","))
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let bytes = Data(value.utf8)
            guard bytes.count <= limit else { throw KDriveRESTFailure.responseLimit }
            requests.append(path)
            return (200, bytes)
        }
    }
}
#endif
