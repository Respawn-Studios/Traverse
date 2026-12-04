#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
import Darwin
import Foundation
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

extension OperationAccessRecoveryVerification {
    static func verifySeafilePaneCopy(in browser: BrowserViewController, root: URL, acrossAccounts: Bool = false) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let sourceLogin = "generated@seafile.example"
        let receiverLogin = acrossAccounts ? "receiving@seafile.example" : sourceLogin
        let wire = GeneratedSeafileRefresh(allowsUploads: true, allowsCreation: false, allowsLibraryFolderUpload: false, offersPaneCopy: true)
        let receivingWire = acrossAccounts
            ? GeneratedSeafileRefresh(allowsUploads: true, allowsCreation: false, allowsLibraryFolderUpload: false, offersPaneCopy: true,
                                      owner: receiverLogin, token: String(repeating: "d", count: 40))
            : wire
        let server = try SeafileServer(address: "https://seafile-refresh.example.test")
        func connect(writable: Bool, in browser: BrowserViewController, wire: GeneratedSeafileRefresh,
                     login: String) async throws -> SeafileTabController {
            let session = SeafileSession(generatedRequest: { try await wire.send($0, limit: $1) })
            let catalog = try await session.connect(to: server, username: login, password: "generated-password",
                allowingUploads: writable)
            try require(ApplicationSeafile.shared.installGenerated(session, page: catalog, in: browser), "Install a Seafile pane")
            guard let tab = browser.currentSeafileTab else { throw Failure.invalid }
            tab.listing.selectSourceIndex(0)
            tab.activateSelection()
            try await wait("List the independently connected library") { tab.page?.folder.name == "Generated Library" && !tab.isLoading }
            return tab
        }
        let source = try await connect(writable: false, in: browser, wire: wire, login: sourceLogin)
        let original = "Library Draft.txt", copy = "Pane Copy.txt"
        let sourcePage = source.page
        let fixture = root.appendingPathComponent("source", isDirectory: true)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Split the receiving Seafile pane")
        let peer = workspace.activeBrowser, inactive = peer.activeID
        peer.permitsBackgroundVerification = true
        let receiver = try await connect(writable: true, in: peer, wire: receivingWire, login: receiverLogin)
        let receivingTab = peer.activeID
        let state = root.appendingPathComponent("seafile-pane-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        receiver.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: state)
        guard let destinationIndex = receiver.page?.items.firstIndex(where: \.isFolder),
              let originIndex = sourcePage?.items.firstIndex(where: { $0.name == original }) else { throw Failure.invalid }
        receiver.listing.selectSourceIndex(destinationIndex)
        receiver.activateSelection()
        try await wait("Show the writable child folder") { receiver.canUploadFile && receiver.page?.folder.name == "Work+Plans" }
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(originIndex)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.copyToOtherPane(_:)), menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), browser.validateMenuItem(item),
              item.title == "Copy to Seafile Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = acrossAccounts ? nil : { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "Open the checked Seafile review")
        if acrossAccounts {
            try await wait("Show the separate-account Seafile review") { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet?.contentView, let cancel = find("Cancel", in: sheet) else { throw Failure.missingButton }
            try require(UIVerification.viewTree(from: sheet).compactMap { $0 as? NSTextField }
                .contains { $0.stringValue.contains(receiverLogin) && $0.stringValue.contains("seafile-refresh.example.test") },
                "The reviewed receiving account and server were not visible")
            cancel.performClick(nil)
        }
        try await wait("Cancel the Seafile pane copy") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(inactive); return copy }
        browser.copyToOtherPane(nil)
        try await wait("Refuse a replaced receiver tab during review") { !source.isLoading && peer.activeID == inactive }
        let readsBefore = await wire.mediaReads, uploadsBefore = await receivingWire.uploads
        try require(readsBefore == 0 && uploadsBefore.isEmpty, "Cancel or stale pane reached Seafile data")
        peer.selectTab(receivingTab)
        try await wait("Restore the Seafile receiver") { !receiver.isLoading && receiver.page?.folder.name == "Work+Plans" }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = nil
        browser.copyToOtherPane(nil)
        try await wait("Show the native Seafile filename sheet") { browser.viewIfLoaded?.window?.attachedSheet != nil }
        guard let sheet = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
              let field = UIVerification.viewTree(from: sheet).compactMap({ $0 as? NSTextField })
                  .first(where: { $0.accessibilityLabel() == "Name in Seafile" }),
              let create = find("Create Copy", in: sheet), field.stringValue == original else { throw Failure.missingButton }
        field.stringValue = copy
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        create.performClick(nil)
        try await wait("Verify and refresh the receiving pane") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == [copy]
        }
        let sourceReads = await wire.mediaReads, uploads = await receivingWire.uploads, sourceFaults = await wire.unexpectedRequests
        let reads = acrossAccounts ? sourceReads + (await receivingWire.mediaReads) : sourceReads
        let faults = acrossAccounts ? sourceFaults + (await receivingWire.unexpectedRequests) : sourceFaults
        if acrossAccounts {
            let sourceUploads = await wire.uploads
            try require(sourceReads == 1 && sourceUploads.isEmpty, "The sending account was not read-only")
        }
        try require(reads == 2 && uploads == [copy] && faults == 0 && source.page?.id == sourcePage?.id
            && source.notice == "Copied to the Seafile pane.", "Copy did not verify one original read and one exact new destination")
        await ApplicationSeafile.shared.closeAndDrain()
    }

    static func verifySeafileLibraryFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let files = ["First.txt", "Later.txt"]
        let sourceWire = GeneratedSeafileRefresh(allowsUploads: false, allowsCreation: false, allowsLibraryFolderUpload: false,
            allowsFolderDownload: true, flatFolderFiles: files)
        let destinationWire = GeneratedSeafileRefresh(allowsUploads: true, allowsCreation: false, allowsLibraryFolderUpload: true,
            libraryID: "5eae08c8-fec1-477a-ab23-bb7550eafe31")
        let address = try SeafileServer(address: "https://seafile-refresh.example.test")
        func connect(_ wire: GeneratedSeafileRefresh, in browser: BrowserViewController, writable: Bool)
            async throws -> (SeafileTabController, SeafileSession) {
            let session = SeafileSession(generatedRequest: { try await wire.send($0, limit: $1) })
            let catalog = try await session.connect(to: address, username: "generated@seafile.example", password: "generated-password",
                allowingUploads: writable, allowingNewItems: writable)
            try require(ApplicationSeafile.shared.installGenerated(session, page: catalog, in: browser), "Install the Seafile library")
            guard let tab = browser.currentSeafileTab else { throw Failure.invalid }
            tab.listing.selectSourceIndex(0)
            tab.activateSelection()
            try await wait("Open the Seafile library") { !tab.isLoading && tab.page?.folder.name == "Generated Library" }
            return (tab, session)
        }
        let (sender, _) = try await connect(sourceWire, in: browser, writable: false)
        guard let source = sender.page, let row = source.items.first(where: { $0.name == "Work+Plans" }),
              let index = source.items.firstIndex(where: { $0.id == row.id }) else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        let local = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "Open the Seafile receiving pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        let (receiver, targetSession) = try await connect(destinationWire, in: peer, writable: true)
        let receiveTab = peer.activeID
        let state = root.appendingPathComponent("seafile-library-folder-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = SeafileUploadHistory(stateDirectory: state)
        receiver.uploadHistoryForVerification = history
        guard let target = receiver.page, target.canReceiveFolderCopy(row, from: source) else { throw Failure.invalid }

        workspace.activate(browser, focus: false)
        sender.listing.selectSourceIndex(index)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)), browser.validateMenuItem(command),
              command.title == "Copy Folder to Seafile Pane…",
              sender.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviews = 0
        browser.operationNamePrompt = { title, name in
            if title == "Copy Folder to Seafile Pane" && name == "Work+Plans" { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Dispatch Seafile folder review")
        try await wait("Cancel the Seafile folder copy") { !sender.isLoading }
        try require(reviews == 1, "The flat folder review was unavailable")
        browser.operationNamePrompt = { _, _ in peer.selectTab(localTab); return "Work+Plans" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the changed Seafile receiving visit") { !sender.isLoading && peer.activeID == localTab }
        let initial = await (sourceWire.mediaReads, destinationWire.createdNames, destinationWire.uploads)
        try require(initial == (0, [], []), "A cancelled or stale copy opened bodies or submitted a write")

        peer.selectTab(receiveTab)
        try await wait("Return to the writable Seafile library") { !receiver.isLoading && receiver.page != nil }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, name in name }
        browser.copyToOtherPane(nil)
        try await wait("Verify copied Seafile contents") {
            !sender.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Work+Plans"]
        }
        try require(sender.notice == "Copied the folder to the Seafile pane." && receiver.notice == sender.notice,
            "The panes did not report the same verified copy (\(sender.notice ?? "no status"))")
        browser.copyToOtherPane(nil)
        try await wait("Refuse the occupied folder") { !sender.isLoading && sender.notice == SeafileFailure.nameInUse.userMessage }
        let stable = await (sourceWire.mediaReads, destinationWire.mediaReads, destinationWire.createdNames, destinationWire.uploads)
        try require(stable == (2, 2, ["Work+Plans"], files) && sender.page?.id == source.id,
            "The copy used a different source, repeated a body read, or submitted outside the checked folder")
        guard let current = receiver.page else { throw Failure.invalid }
        let records = try await targetSession.pendingUploads(in: current, history: history)
        let noExtra = await (sourceWire.unexpectedRequests, destinationWire.unexpectedRequests)
        try require(records.isEmpty && noExtra == (0, 0), "The verified copy left unnecessary Activity or called another route")
        await ApplicationSeafile.shared.closeAndDrain()
    }

    enum SeafileFolderJourney: Equatable { case refresh, upload, create, duplicate, folderUpload, folderDownload, folderPaneCopy, folderTab, versionCopy }

    static func verifySeafileRefreshFolder(in browser: BrowserViewController, root: URL, journey: SeafileFolderJourney) async throws {
        let writable = journey != .refresh && journey != .folderDownload && journey != .folderTab
        let folderUpload = journey == .folderUpload
        let readsEarlier = journey == .versionCopy
        let wire = GeneratedSeafileRefresh(allowsUploads: journey == .upload || journey == .duplicate || folderUpload || readsEarlier,
            allowsCreation: journey == .create, allowsLibraryFolderUpload: folderUpload,
            allowsFolderDownload: journey == .folderDownload || journey == .folderPaneCopy, offersVersionCopy: readsEarlier)
        if journey == .duplicate || readsEarlier { await wire.addGeneratedFile() }
        let session = SeafileSession(allowingServerChanges: writable, generatedRequest: { try await wire.send($0, limit: $1) })
        let page = try await session.connect(to: SeafileServer(address: "https://seafile-refresh.example.test"),
            username: "generated@seafile.example", password: "generated-password", allowingUploads: writable,
            allowingNewItems: journey == .create || folderUpload)
        try require(ApplicationSeafile.shared.installGenerated(session, page: page, in: browser), "Generated Seafile tab did not open")
        let id = browser.activeID
        guard let tab = browser.currentSeafileTab else { throw Failure.invalid }
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        tab.activateSelection()
        try await wait("Open the generated library") { tab.page?.folder.name == "Generated Library" && !tab.isLoading }
        if journey == .folderTab {
            let origin = browser.location
            tab.listing.selectSourceIndex(0)
            let action = #selector(BrowserViewController.openSeafileFolderInNewTab(_:))
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(action, in: menu),
                  tab.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab") != nil
            else { throw Failure.missingButton }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open the checked Seafile child in another tab")
            try await wait("Load the separate Seafile tab") {
                browser.activeID != id && browser.currentSeafileTab?.page?.folder.name == "Work+Plans"
            }
            let separate = browser.activeID
            let page = browser.currentSeafileTab?.page
            try require(page?.folder.connectionID != tab.page?.folder.connectionID
                && page?.path.map(\.name) == ["Seafile", "Generated Library", "Work+Plans"]
                && page?.allowsNewCopies == false && page?.canUploadNewFile == false,
                "The checked folder changed the original scope or its read-only access")
            browser.focusBrowserContent()
            browser.nameCurrentCloudConnection("Generated Library Test")
            try require(browser.canDuplicateTab(id: separate), "The checked Seafile folder could not be duplicated")
            browser.duplicateCurrentTab(nil)
            try await wait("Duplicate the active Seafile folder") {
                browser.activeID != separate && browser.currentSeafileTab?.page?.folder.name == "Work+Plans"
            }
            guard let duplicate = browser.currentSeafileTab?.page else { throw Failure.invalid }
            let duplicateID = browser.activeID
            try require(duplicate.folder.connectionID != page?.folder.connectionID && duplicate.reconnectIdentity == page?.reconnectIdentity
                && duplicate.path.map(\.name) == page?.path.map(\.name) && !duplicate.canUploadNewFile
                && browser.tabs[browser.activeIndex].connectionName(for: .seafile(duplicate.folder)) == "Generated Library Test",
                "Duplicating the Seafile visit changed its path, connection name, account or access")
            browser.selectTab(id)
            try await wait("Return to the original Seafile tab") { browser.location == origin && tab.page?.folder.name == "Generated Library" }
            browser.closeTab(id: duplicateID)
            browser.closeTab(id: separate)
            let signs = await wire.signIns, media = await wire.mediaReads, faults = await wire.unexpectedRequests
            try require(tab.isConnected && signs == 1 && media == 0 && faults == 0, "Opening the folder requested sign-in or file content")
            browser.closeTab(id: id)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if journey == .folderDownload || journey == .folderPaneCopy {
            try await verifySeafileFolderDownload(tab, in: browser, root: root, wire: wire, paneCopy: journey == .folderPaneCopy)
            browser.closeTab(id: id)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if folderUpload {
            try await verifySeafileFolderUpload(tab, in: browser, root: root, wire: wire)
            browser.closeTab(id: id)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        tab.listing.selectSourceIndex(0)
        tab.activateSelection()
        let listed = journey == .duplicate || readsEarlier ? ["Later.txt"] : []
        try await wait("Open the exact Seafile child") {
            tab.page?.folder.name == "Work+Plans" && tab.page?.items.map(\.name) == listed && !tab.isLoading
        }
        let older = browser.location, visit = browser.tabs[browser.activeIndex].historyEntryID
        let expected: [String] = switch journey {
        case .refresh: ["Later.txt"]
        case .upload: ["First.txt", "Later.txt"]
        case .create: ["Empty Folder", "Blank.txt"]
        case .duplicate: ["Later Copy.txt", "Later.txt"]
        case .versionCopy: ["Earlier.txt", "Later.txt"]
        case .folderUpload, .folderDownload, .folderPaneCopy, .folderTab: []
        }
        switch journey {
        case .create:
            tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
            let previousPrompt = browser.operationNamePrompt
            defer { browser.operationNamePrompt = previousPrompt }
            browser.operationNamePrompt = { title, _ in
                switch title {
                case "New Seafile Folder": return expected[0]
                case "New Seafile File": return expected[1]
                default: return nil
                }
            }
            for (action, name) in zip([#selector(BrowserViewController.createFolder(_:)),
                                       #selector(BrowserViewController.createTextFile(_:))], expected) {
                browser.focusBrowserContent()
                let menu = BrowserMenus.menu(.file, target: browser)
                guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
                      NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
                try await wait("Verify the new empty Seafile item") {
                    !tab.isLoading && tab.page?.items.contains(where: { $0.name == name }) == true
                        && tab.notice == "Created “\(name)” in Seafile."
                }
            }
            try require(await wire.createdNames == expected, "The Seafile subfolder creation repeated or retargeted a write")
        case .upload:
            let state = root.appendingPathComponent("state", isDirectory: true)
            tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: state)
            try require(tab.canUploadFile && !tab.canCreateTextFile && !tab.canCreateFolder,
                "The checked Seafile child lost its upload-only session separation")
            let paths = expected.map { root.appendingPathComponent("source/" + $0) }
            try await Task.detached {
                for (path, name) in zip(paths, expected) {
                    try GeneratedSeafileRefresh.data(name).write(to: path, options: .withoutOverwriting)
                }
            }.value
            let pasteboard = NSPasteboard.withUniqueName()
            let previousPasteboard = browser.transferPasteboard, previousPrompt = browser.operationNamePrompt
            browser.transferPasteboard = pasteboard
            browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "confirm" : nil }
            defer {
                browser.transferPasteboard = previousPasteboard
                browser.operationNamePrompt = previousPrompt
                pasteboard.releaseGlobally()
            }
            try require(BrowserClipboard.write(nil, urls: paths, to: pasteboard), "Generated pasteboard did not carry the inputs")
            browser.focusBrowserContent()
            browser.pasteFileURLs(nil)
            try await wait("Read back both Seafile subfolder copies") {
                tab.page?.items.map(\.name) == expected && !tab.isLoading && tab.notice == "Verified 2 of 2 uploads."
            }
            try require(await wire.uploads == expected, "The subfolder repeated or retargeted an upload")
        case .duplicate:
            tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
            tab.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.duplicateSelection(_:)), menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item) else { throw Failure.missingButton }
            let previousPrompt = browser.operationNamePrompt
            defer { browser.operationNamePrompt = previousPrompt }
            browser.operationNamePrompt = { _, _ in nil }
            try require(NSApp.sendAction(action, to: browser, from: item), "The normal Duplicate command did not dispatch")
            try await wait("Cancel the Seafile duplicate") { !tab.isLoading }
            try require(await wire.uploads.isEmpty, "Cancelling Duplicate submitted a new file")
            browser.operationNamePrompt = { title, name in title == "Duplicate Seafile File" && name == expected[0] ? name : nil }
            try require(NSApp.sendAction(action, to: browser, from: item), "The reviewed Seafile duplicate did not dispatch")
            try await wait("Verify the Seafile duplicate") {
                !tab.isLoading && tab.page?.items.map(\.name) == expected && tab.notice == "Duplicated as “Later Copy.txt” in Seafile."
            }
            try require(await wire.uploads == [expected[0]], "The Seafile duplicate repeated or targeted another name")
        case .versionCopy:
            try await verifyEarlierSeafileCopy(tab, in: browser, root: root, wire: wire)
        case .refresh:
            await wire.addGeneratedFile()
            tab.refresh()
        case .folderUpload, .folderDownload, .folderPaneCopy, .folderTab: throw Failure.invalid
        }
        try await wait("Update the same named child") { tab.page?.items.map(\.name) == expected && !tab.isLoading }
        let refreshed = browser.location
        try require(refreshed != older && refreshed == tab.page.map { .seafile($0.folder) }
            && browser.tabs[browser.activeIndex].historyEntryID == visit && browser.activeID == id,
            "Seafile refresh changed the visit instead of updating the same folder")
        browser.goBack(nil)
        try await wait("Go back to the library once") { tab.page?.folder.name == "Generated Library" && !tab.isLoading }
        browser.goForward(nil)
        try await wait("Reopen the refreshed snapshot through Forward") {
            browser.location == refreshed && tab.page?.items.map(\.name) == expected && !tab.isLoading
        }
        try require(await wire.unexpectedRequests == 0, "Seafile folder refresh reached a body or write endpoint")
        browser.closeTab(id: id)
        await ApplicationSeafile.shared.closeAndDrain()
    }

    private static func verifyEarlierSeafileCopy(_ tab: SeafileTabController, in browser: BrowserViewController,
                                                  root: URL, wire: GeneratedSeafileRefresh) async throws {
        tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyEarlierSeafileVersion(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu),
              tab.table.contextMenuProvider?()?.item(withTitle: "Copy Earlier Seafile Version…") != nil
        else { throw Failure.missingButton }
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt; tab.versionCopyChoiceForVerification = nil }
        var inspected = 0
        var confirm = false
        tab.versionCopyChoiceForVerification = { history, view in
            guard find("Cancel", in: view) != nil, find("Choose Version", in: view) != nil,
                  history.fileName == "Later.txt", history.versions.count == 1,
                  let row = history.versions.first, row.canCopyToNewFile else { return nil }
            inspected += 1
            return confirm ? row.id : nil
        }
        browser.operationNamePrompt = { title, name in
            title == "Copy Earlier Seafile Version" && name == "Later (earlier version).txt" ? "Earlier.txt" : nil
        }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "Open the checked Seafile version copy")
        try await wait("Dismiss the Seafile version review") { inspected == 1 && !tab.isLoading }
        let zeroReads = await wire.versionReads, zeroWrites = await wire.uploads.isEmpty
        try require(zeroReads == 0 && zeroWrites, "Cancelling the review reached media or a writer")
        browser.focusBrowserContent()
        confirm = true
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "Dispatch the reviewed version copy")
        try await wait("Verify the new Seafile revision copy") {
            inspected == 2 && !tab.isLoading && tab.page?.items.map(\.name) == ["Earlier.txt", "Later.txt"]
                && tab.notice == "Copied the earlier version as “Earlier.txt” in Seafile."
        }
        let reads = await wire.versionReads, writes = await wire.uploads
        try require(reads == 1 && writes == ["Earlier.txt"], "Read one exact revision and submit one copy")
    }

    private static func verifySeafileFolderUpload(_ tab: SeafileTabController, in browser: BrowserViewController,
                                                  root: URL, wire: GeneratedSeafileRefresh) async throws {
        let directory = root.appendingPathComponent("source/Work+Plans", isDirectory: true)
        let names = ["First.txt", "Later.txt"]
        try await Task.detached {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for name in names { try GeneratedSeafileRefresh.data(name).write(to: directory.appendingPathComponent(name), options: .withoutOverwriting) }
        }.value
        tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        tab.localFolderForVerification = directory
        browser.focusBrowserContent()
        let prior = browser.operationNamePrompt, visit = browser.locationVisitID
        defer { browser.operationNamePrompt = prior }
        let action = #selector(BrowserViewController.uploadSeafileFolder(_:)), menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item), tab.page?.items.isEmpty == true
        else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "The normal Seafile Upload Folder command did not dispatch")
        try await wait("Cancel the generated Seafile folder upload") { !tab.isLoading }
        try require(await wire.createdNames.isEmpty, "Cancelling Upload Folder still made a provider folder")
        browser.operationNamePrompt = { title, name in title == "Upload Folder to Seafile" && name == "Work+Plans" ? name : nil }
        try await verifyReviewedLocalFolderDrop(directory, into: browser, listing: tab.listing) {
            !tab.isLoading && tab.notice == "Uploaded the folder to Seafile." && tab.page?.items.map(\.name) == ["Work+Plans"]
        }
        let created = await wire.createdNames, uploaded = await wire.uploads
        try require(created == ["Work+Plans"] && uploaded == names && browser.locationVisitID == visit,
            "Upload Folder changed visits or repeated a request")
        tab.listing.selectSourceIndex(0)
        tab.activateSelection()
        try await wait("Read the same two files in the new Seafile folder") { !tab.isLoading && tab.page?.items.map(\.name) == names }
        try require(await wire.unexpectedRequests == 0, "Upload Folder reached an unreviewed endpoint")
    }

    private static func verifySeafileFolderDownload(_ tab: SeafileTabController, in browser: BrowserViewController,
                                                    root: URL, wire: GeneratedSeafileRefresh, paneCopy: Bool) async throws {
        let history = root.appendingPathComponent("seafile-folder-download-history", isDirectory: true)
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = prior
            tab.folderDownloadDestinationForVerification = nil
        }
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        if paneCopy {
            let page = tab.page?.id
            try await verifyCloudFolderPaneCopy(in: browser, root: root, history: history, table: tab.table, name: "Work+Plans",
                files: [("Later.txt", GeneratedSeafileRefresh.data("Later.txt"))], emptyFolders: ["Empty Folder"],
                selectionIsCurrent: { tab.page?.id == page }, settled: { !tab.isLoading }, status: { tab.notice }, readCount: { await wire.mediaReads },
                beginDrop: { peer in
                    try beginVerifiedCloudFolderDrop(from: tab.table, to: peer,
                        marker: { tab.listing.fileDragWriter?(tab.table.selectedRow) },
                        register: { tab.localFileDrag.beginForVerification(board: $0, sequence: $1) })
                })
            return
        }
        let command = #selector(BrowserViewController.downloadSeafileFolderSelection(_:)), menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), browser.validateMenuItem(item), !tab.canUploadFile
        else { throw Failure.missingButton }
        var choices = 0
        let page = tab.page?.id, visit = browser.locationVisitID
        tab.folderDownloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "The Seafile folder download did not dispatch")
        try await wait("Cancel before reading a Seafile file body") { !tab.isLoading && choices == 1 }
        try require(await wire.mediaReads == 0, "A cancelled destination picker read a file")
        let output = root.appendingPathComponent("Received", isDirectory: true)
        tab.folderDownloadDestinationForVerification = { choices += 1; return output }
        try require(NSApp.sendAction(command, to: browser, from: item), "The Seafile folder download did not reopen")
        try await wait("Publish the checked Seafile folder") { !tab.isLoading && tab.notice == "Folder downloaded from Seafile." }
        let folder = output.appendingPathComponent("Empty Folder", isDirectory: true), file = output.appendingPathComponent("Later.txt")
        for url in [output, folder, file] {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                "The checked Seafile download lost its publication mark")
        }
        let contents = GeneratedSeafileRefresh.data("Later.txt")
        let saved = await Task.detached { OperationAccessFixtureIO.readRegular(file, maximum: contents.count) }.value
        let requests = await (wire.mediaReads, wire.unexpectedRequests)
        try require(saved == contents && page == tab.page?.id && visit == browser.locationVisitID && choices == 2 && requests == (1, 0),
            "Seafile folder download used a different visit or returned a different body")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let result = await cold.undo(recordID: record.id)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove only the checked Seafile folder copy")
    }

    private actor GeneratedSeafileRefresh {
        private let library: String
        private let allowsUploads: Bool
        private let allowsCreation: Bool
        private let allowsLibraryFolderUpload: Bool
        private let allowsFolderDownload: Bool
        private let offersPaneCopy: Bool
        private let offersVersionCopy: Bool
        private let owner: String
        private let token: String
        private var hasLibraryChild: Bool
        private var files: [String] = []
        private var createdFolder: String?
        private(set) var createdNames: [String] = []
        private(set) var uploads: [String] = []
        private(set) var unexpectedRequests = 0
        private(set) var mediaReads = 0
        private(set) var versionReads = 0
        private(set) var signIns = 0

        init(allowsUploads: Bool, allowsCreation: Bool, allowsLibraryFolderUpload: Bool,
             allowsFolderDownload: Bool = false, offersPaneCopy: Bool = false, offersVersionCopy: Bool = false,
             libraryID: String = "783543dd-f00f-4624-b63a-002d260fc04c", flatFolderFiles: [String]? = nil,
             owner: String = "generated@seafile.example", token: String = String(repeating: "a", count: 40)) {
            self.library = libraryID
            self.owner = owner
            self.token = token
            self.allowsUploads = allowsUploads
            self.allowsCreation = allowsCreation
            self.allowsLibraryFolderUpload = allowsLibraryFolderUpload
            self.allowsFolderDownload = allowsFolderDownload
            self.offersPaneCopy = offersPaneCopy
            self.offersVersionCopy = offersVersionCopy
            hasLibraryChild = !allowsLibraryFolderUpload
            if let flatFolderFiles { files = flatFolderFiles }
            else if allowsFolderDownload { files = ["Later.txt"]; createdFolder = "Empty Folder" }
        }

        static func data(_ name: String) -> Data {
            let source = name == "Later Copy.txt" ? "Later.txt" : name == "Pane Copy.txt" ? "Library Draft.txt" : name
            return name == "Blank.txt" ? Data() : Data(("Generated bytes for " + source).utf8)
        }
        func addGeneratedFile() { files = ["Later.txt"] }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  url.host() == "seafile-refresh.example.test", limit >= 0 else { throw Failure.invalid }
            let count = files.count + (createdFolder == nil ? 0 : 1)
            let parent = String(repeating: ["a", "b", "c"][count], count: 40)
            let child = String(repeating: ["d", "e", "f"][count], count: 40)
            let newFolderID = String(repeating: "7", count: 40)
            let route = "/api2/repos/\(library)", directory = route + "/dir/"
            let ticket = "/seafhttp/upload-api/7029b7e2-04da-4971-b0ca-2ad65eb716bc"
            let media = "/seafhttp/files/generated-seafile-file/"
            let host = "https://seafile-refresh.example.test"
            let paneSource = "Library Draft.txt"
            func objectID(_ name: String) -> String {
                let digit = switch name {
                case "First.txt": "1"
                case "Earlier.txt": "4"
                default: "2"
                }
                return String(repeating: digit, count: 40)
            }
            func fileRow(_ name: String) -> String {
                #"{"id":"\#(objectID(name))","name":"\#(name)","type":"file","size":\#(Self.data(name).count),"mtime":1712345580,"permission":"rw"}"#
            }
            switch (request.httpMethod, components.percentEncodedPath) {
            case ("POST", "/api2/auth-token/"):
                signIns += 1
                return (200, Data(#"{"token":"\#(token)"}"#.utf8), [:])
            case ("GET", "/api2/account/info/"):
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { throw Failure.invalid }
                return (200, Data(#"{"email":"\#(owner)"}"#.utf8), [:])
            case ("GET", "/api2/repos/"):
                return (200, Data(#"[{"id":"\#(library)","name":"Generated Library","type":"repo","owner":"\#(owner)","encrypted":false,"virtual":false,"permission":"rw"}]"#.utf8), [:])
            case ("GET", directory):
                if components.queryItems?.first?.value == "/" {
                    if !hasLibraryChild { return (200, Data("[]".utf8), ["oid": String(repeating: "9", count: 40), "dir_perm": "rw"]) }
                    let row = #"{"id":"\#(child)","name":"Work+Plans","type":"dir"}"#
                    let rows = "[" + (offersPaneCopy ? row + "," + fileRow(paneSource) : row) + "]"
                    return (200, Data(rows.utf8), ["oid": parent, "dir_perm": "rw"])
                }
                if components.queryItems?.first?.value == "/Work+Plans" {
                    let folders = createdFolder.map { [#"{"id":"\#(newFolderID)","name":"\#($0)","type":"dir"}"#] } ?? []
                    let rows = "[" + (folders + files.sorted().map(fileRow)).joined(separator: ",") + "]"
                    return (200, Data(rows.utf8), ["oid": child, "dir_perm": allowsUploads || allowsCreation ? "rw" : "r"])
                }
                if let createdFolder, components.queryItems?.first?.value == "/Work+Plans/" + createdFolder {
                    return (200, Data("[]".utf8), ["oid": newFolderID, "dir_perm": "rw"])
                }
                unexpectedRequests += 1
                throw Failure.invalid
            case ("POST", directory) where allowsLibraryFolderUpload:
                guard !hasLibraryChild, components.queryItems == [.init(name: "p", value: "/Work+Plans")],
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                      request.httpBody == Data("operation=mkdir&create_parents=false".utf8) else { throw Failure.invalid }
                hasLibraryChild = true
                createdNames.append("Work+Plans")
                return (201, Data(#""success""#.utf8), ["Location": url.absoluteString])
            case ("POST", let path) where allowsCreation && (path == directory || path == route + "/file/"):
                let isFolder = path == directory
                let name = isFolder ? "Empty Folder" : "Blank.txt"
                guard components.queryItems == [.init(name: "p", value: "/Work+Plans/" + name)],
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                      request.httpBody == Data((isFolder ? "operation=mkdir&create_parents=false" : "operation=create").utf8),
                      !createdNames.contains(name) else { throw Failure.invalid }
                if isFolder { createdFolder = name }
                else { files.append(name) }
                createdNames.append(name)
                return (201, Data(#""success""#.utf8), ["Location": url.absoluteString])
            case ("GET", route + "/upload-link/") where allowsUploads:
                guard components.queryItems == [.init(name: "p", value: "/Work+Plans"), .init(name: "from", value: "api"),
                    .init(name: "replace", value: "0")] else { throw Failure.invalid }
                return (200, Data("\"\(host + ticket)\"".utf8), [:])
            case ("POST", ticket) where allowsUploads:
                let admitted = if offersVersionCopy { ["Earlier.txt"] }
                    else if offersPaneCopy { ["Pane Copy.txt"] } else { ["First.txt", "Later.txt", "Later Copy.txt"] }
                guard components.queryItems == [.init(name: "ret-json", value: "1")],
                      request.value(forHTTPHeaderField: "Authorization") == nil, let body = request.httpBody,
                      body.range(of: Data("name=\"parent_dir\"\r\n\r\n/Work+Plans\r\n".utf8)) != nil,
                      body.range(of: Data("name=\"replace\"\r\n\r\n0\r\n".utf8)) != nil,
                      let name = admitted.first(where: { body.range(of: Data("filename=\"\($0)\"".utf8)) != nil }),
                      !files.contains(name), body.range(of: Self.data(name)) != nil else { throw Failure.invalid }
                uploads.append(name)
                files.append(name)
                let reply = #"[{"id":"\#(objectID(name))","name":"\#(name)","size":\#(Self.data(name).count)}]"#
                return (200, Data(reply.utf8), [:])
            case ("GET", "/api/v2.1/repos/\(library)/file/history/") where offersVersionCopy:
                let path = "/Work+Plans/Later.txt"
                guard components.queryItems == [.init(name: "path", value: path), .init(name: "limit", value: "20")]
                else { throw Failure.invalid }
                let old = String(repeating: "8", count: 40), current = String(repeating: "9", count: 40)
                let later = #"{"commit_id":"\#(current)","rev_file_id":"\#(objectID("Later.txt"))","size":\#(Self.data("Later.txt").count),"path":"\#(path)","ctime":"2026-11-20T12:00:00Z"}"#
                let earlier = #"{"commit_id":"\#(old)","rev_file_id":"\#(objectID("Earlier.txt"))","size":\#(Self.data("Earlier.txt").count),"path":"\#(path)","ctime":"2026-11-19T12:00:00Z"}"#
                return (200, Data(#"{"data":[\#(later),\#(earlier)],"next_start_commit":false}"#.utf8), [:])
            case ("GET", route + "/file/revision/") where offersVersionCopy:
                guard components.queryItems == [.init(name: "p", value: "/Work+Plans/Later.txt"),
                    .init(name: "commit_id", value: String(repeating: "8", count: 40))] else { throw Failure.invalid }
                return (200, Data("\"\(host)/seafhttp/files/generated-seafile-version/Later.txt\"".utf8),
                    ["oid": objectID("Earlier.txt")])
            case ("GET", "/seafhttp/files/generated-seafile-version/Later.txt") where offersVersionCopy:
                let bytes = Self.data("Earlier.txt")
                guard limit == bytes.count, request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                versionReads += 1
                return (200, bytes, [:])
            case ("GET", let path) where (allowsUploads || allowsCreation || allowsFolderDownload)
                && (path == route + "/file/detail/" || path == route + "/file/"):
                let requested = components.queryItems?.first?.value
                let rootSource = offersPaneCopy && requested == "/" + paneSource ? paneSource : nil
                guard let name = rootSource ?? files.first(where: { requested == "/Work+Plans/" + $0 }) else { throw Failure.invalid }
                if path.hasSuffix("detail/") { return (200, Data(fileRow(name).utf8), [:]) }
                let segment = name.replacingOccurrences(of: " ", with: "%20")
                return (200, Data("\"\(host + media + segment)\"".utf8), ["oid": objectID(name)])
            case ("GET", let path) where (allowsUploads || allowsCreation || allowsFolderDownload) && path.hasPrefix(media):
                let names = offersPaneCopy ? files + [paneSource] : files
                guard let name = names.first(where: { media + $0.replacingOccurrences(of: " ", with: "%20") == path }),
                      request.value(forHTTPHeaderField: "Authorization") == nil else {
                    throw Failure.invalid
                }
                mediaReads += 1
                return (200, Self.data(name), [:])
            default:
                unexpectedRequests += 1
                throw Failure.invalid
            }
        }
    }

    enum SeafileTrashDownloadJourney: Equatable, Sendable { case file, folder }
    enum SeafileLargeDownloadJourney: Equatable, Sendable { case current, earlier }

    private static func verifyLargeSeafileDownload(_ tab: SeafileTabController, in browser: BrowserViewController, root: URL,
        bytes: Data, tickets: GeneratedProviderBodyReads, readback: GeneratedUploadRelease,
        journey: SeafileLargeDownloadJourney) async throws {
        let state = root.appendingPathComponent("seafile-staged-download", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent("seafile-staged-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer {
            browser.recoverableFileOperations = prior
            tab.downloadDestinationForVerification = nil
            tab.downloadStagingForVerification = nil
            tab.versionChoiceForVerification = nil
            tab.versionDownloadDestinationForVerification = nil
            Task { await readback.release() }
        }
        let earlier = journey == .earlier
        let action = earlier ? #selector(BrowserViewController.showSeafileVersionHistory(_:))
            : #selector(BrowserViewController.downloadSeafileSelection(_:))
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        if earlier {
            tab.versionChoiceForVerification = { report, view in
                guard !report.canCompare, let version = report.versions.first, version.requiresDownloadStaging,
                      !version.canReadText else { return nil }
                return choosesCloudVersionDownload(version.id, in: view)
            }
        } else {
            try require(!browser.commandEnabled(action), "A large file offered downloads without private staging")
        }
        tab.downloadStagingForVerification = state
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item) else { throw Failure.missingButton }
        var choices = 0
        func setDestination(_ choose: @escaping () -> URL?) {
            if earlier { tab.versionDownloadDestinationForVerification = choose }
            else { tab.downloadDestinationForVerification = choose }
        }
        setDestination { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Open the Seafile download destination")
        try await wait("Cancel before requesting the large Seafile file") { !tab.isLoading && choices == 1 }
        try require(await tickets.count == 0, "A cancelled chooser requested a provider ticket")
        let destination = root.appendingPathComponent("Received Seafile File.txt")
        setDestination { choices += 1; return destination }
        try require(NSApp.sendAction(action, to: browser, from: item), "Download the large file to the checked local folder")
        try await wait("Show Seafile byte progress while readback is pending") {
            tab.isLoading && tab.transferProgress == .init(completed: bytes.count, total: bytes.count)
                && browser.status.stringValue.contains(earlier ? "Downloading the earlier version" : "Downloading from Seafile")
        }
        try require(!FileManager.default.fileExists(atPath: destination.path), "Seafile published before provider readback")
        await readback.release()
        let settled = earlier ? "Downloaded the earlier version." : "Downloaded from Seafile."
        try await wait("Publish the verified Seafile download") { !tab.isLoading && tab.notice == settled }
        let saved = await Task.detached { OperationAccessFixtureIO.readRegular(destination, maximum: bytes.count) }.value
        try require(saved == bytes && choices == 2 && !tab.canUploadFile, "The intended bytes or read-only context were lost")
        try require(await tickets.count == 1, "The review requested more than one file ticket")
        try require(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil,
            "The large Seafile download lost its quarantine mark")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        guard let record = try await cold.inspectExistingHistory().records.first else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path),
            "Cold Undo did not remove just the large local download")
    }

    static func verifySeafileLibraryHistory(in browser: BrowserViewController) async throws {
        let library = "783543dd-f00f-4624-b63a-002d260fc04c", account = "generated@seafile.example"
        let token = String(repeating: "a", count: 40), root = String(repeating: "b", count: 40), head = String(repeating: "c", count: 40)
        let reads = GeneratedProviderBodyReads()
        let session = SeafileSession(generatedRequest: { request, limit in
            guard let url = request.url, url.host == "seafile.example" else { throw Failure.invalid }
            let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
            if request.httpMethod == "POST" && path == "/api2/auth-token" {
                return (200, Data(#"{"token":"\#(token)"}"#.utf8), [:])
            }
            guard request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { throw Failure.invalid }
            let body: String
            switch path {
            case "/api2/account/info": body = #"{"email":"\#(account)"}"#
            case "/api2/repos":
                body = #"[{"id":"\#(library)","name":"Checked Library","type":"repo","owner":"\#(account)","encrypted":false,"virtual":false,"permission":"r"}]"#
            case "/api2/repos/\(library)/dir": return (200, Data("[]".utf8), ["oid": root, "dir_perm": "r"])
            case "/api2/repos/\(library)":
                body = #"{"id":"\#(library)","name":"Checked Library","type":"repo","owner":"self","encrypted":false,"permission":"r","root":"\#(root)","head_commit_id":"\#(head)"}"#
            case "/api/v2.1/repos/\(library)/history":
                guard url.query == "page=1&per_page=25", limit == 128 << 10 else { throw Failure.invalid }
                await reads.record()
                body = #"{"data":[{"commit_id":"\#(head)","description":"Updated Readme.txt","time":"2026-11-30T00:00:00Z","tags":["Reviewed"]}],"more":true}"#
            default: throw Failure.invalid
            }
            return (200, Data(body.utf8), [:])
        })
        let catalog = try await session.connect(to: SeafileServer(address: "https://seafile.example"),
            username: account, password: "generated-password")
        guard ApplicationSeafile.shared.installGenerated(session, page: catalog, in: browser),
              let owner = browser.currentSeafileTab, let window = browser.view.window else { throw Failure.invalid }
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(0)
        owner.activateSelection()
        let action = #selector(BrowserViewController.showSeafileLibraryHistory(_:))
        try await wait("Offer library history in a Seafile library") { owner.canReviewLibraryHistory }
        guard let page = owner.page, let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)),
              browser.validateMenuItem(command) else { throw Failure.missingButton }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open the checked read-only history")
        try await wait("Show the named library's recent history") { window.attachedSheet != nil && !owner.isLoading }
        guard let sheet = window.attachedSheet, let content = sheet.contentView,
              let table = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTableView }).first,
              let done = find("Done", in: content) else { throw Failure.missingButton }
        let historyReads = await reads.count
        try require(table.numberOfRows == 1 && table.accessibilityLabel() == "Recent Seafile library updates"
            && historyReads == 1 && owner.page?.id == page.id, "History changed the current folder or sent unexpected requests")
        done.performClick(nil)
        try await wait("Dismiss the history sheet") { window.attachedSheet == nil }
        await ApplicationSeafile.shared.closeAndDrain()
    }

    static func verifySeafileCreateLibrary(in browser: BrowserViewController, root: URL) async throws {
        let fixture = GeneratedSeafileLibraries()
        let session = SeafileSession(generatedRequest: { request, limit in try await fixture.send(request, limit: limit) })
        let state = root.appendingPathComponent("seafile-library-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = SeafileUploadHistory(stateDirectory: state)
        let page = try await session.connect(to: SeafileServer(address: "https://seafile.example/team/"),
            username: "generated@seafile.example", password: "generated-password", allowingUploads: true,
            allowingNewItems: true, allowingLibraryCreation: true)
        guard ApplicationSeafile.shared.installGenerated(session, page: page, in: browser),
              let owner = browser.currentSeafileTab, let window = browser.view.window else { throw Failure.invalid }
        owner.uploadHistoryForVerification = history
        defer { browser.operationNamePrompt = nil }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.createSeafileLibrary(_:))
        try await wait("Offer New Seafile Library in the catalog") { owner.canCreateLibrary }
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item) else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Cancel library creation")
        try await wait("Finish Cancel") { !owner.isLoading }
        try require(await fixture.submitted.isEmpty, "Cancel submitted a library")

        for name in ["Checked Library", "Interrupted Library"] {
            browser.operationNamePrompt = { title, initial in
                title == "New Seafile Library" && initial == "Untitled Library" ? name : nil
            }
            try require(NSApp.sendAction(action, to: browser, from: item), "Submit one named Seafile library")
            try await wait("Finish library creation") { !owner.isLoading }
            if name == "Checked Library" {
                try require(owner.page?.items.contains(where: { $0.name == name && $0.isFolder }) == true
                    && owner.notice == "Created “Checked Library” in Seafile.", "A verified library was not listed")
            } else {
                try require(owner.hasUploadActivity && owner.notice == "Check Seafile Activity before trying this name again.",
                    "An interrupted request disappeared from Activity")
            }
        }
        try await verifySeafileLibraryActivity(owner, in: browser, window: window, record: "New Library · Interrupted Library",
            status: "A matching empty library is visible on Seafile. The original request remains unconfirmed.")
        try require(await fixture.submitted == ["Checked Library", "Interrupted Library"], "Activity resubmitted a Seafile library")
        await ApplicationSeafile.shared.closeAndDrain()
    }

    static func verifySeafileRenameLibrary(in browser: BrowserViewController, root: URL) async throws {
        let fixture = GeneratedSeafileLibraries()
        let session = SeafileSession(generatedRequest: { request, limit in try await fixture.send(request, limit: limit) })
        let state = root.appendingPathComponent("seafile-library-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let page = try await session.connect(to: SeafileServer(address: "https://seafile.example/team/"),
            username: "generated@seafile.example", password: "generated-password", allowingLibraryRename: true)
        guard ApplicationSeafile.shared.installGenerated(session, page: page, in: browser),
              let owner = browser.currentSeafileTab, let window = browser.view.window else { throw Failure.invalid }
        owner.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: state)
        defer { browser.operationNamePrompt = nil }
        func selectLibrary(_ name: String) throws {
            guard let index = owner.page?.items.firstIndex(where: { $0.name == name }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
        }
        try selectLibrary("Original Library")
        let action = #selector(BrowserViewController.renameSeafileLibrary(_:))
        try await wait("Offer library rename for the checked selection") { owner.canRenameLibrary && !owner.canCreateLibrary }
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item) else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Cancel the selected library rename")
        try await wait("Finish rename Cancel") { !owner.isLoading }
        try require(await fixture.renames.isEmpty, "Cancel renamed a library")

        for (before, after) in [("Original Library", "Verified Rename"), ("Verified Rename", "Interrupted Rename")] {
            try selectLibrary(before)
            browser.operationNamePrompt = { title, initial in
                title == "Rename Seafile Library" && initial == before ? after : nil
            }
            try require(NSApp.sendAction(action, to: browser, from: item), "Submit the library rename")
            try await wait("Settle the library rename") { !owner.isLoading }
            if after == "Verified Rename" {
                try require(owner.page?.items.map(\.name) == [after] && owner.notice == "Renamed “Verified Rename” in Seafile.",
                    "The confirmed library rename was missing from the catalog")
            } else {
                try require(owner.hasUploadActivity && owner.notice == "Check Seafile Activity before trying this name again.",
                    "An interrupted library rename did not retain its Activity record")
            }
        }
        try await verifySeafileLibraryActivity(owner, in: browser, window: window, record: "Rename Library · Verified Rename → Interrupted Rename",
            status: "The selected library currently has the requested name. The original request remains unconfirmed.")
        try require(await fixture.renames == ["Verified Rename", "Interrupted Rename"], "Activity replayed a rename")
        try require(await fixture.submitted.isEmpty, "Library rename also made a create request")
        await ApplicationSeafile.shared.closeAndDrain()
    }

    private static func verifySeafileLibraryActivity(_ owner: SeafileTabController, in browser: BrowserViewController,
        window: NSWindow, record: String, status: String, showsClear: Bool = true) async throws {
        let activity = #selector(BrowserViewController.reviewSeafileUploads(_:))
        guard let review = BrowserMenus.commandItem(activity, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(NSApp.sendAction(activity, to: browser, from: review), "Open the Seafile Activity sheet")
        try await wait("Review the Seafile operation") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet, let content = sheet.contentView,
              UIVerification.viewTree(from: content).compactMap({ $0 as? NSPopUpButton }).first?.itemTitles == [record]
        else { throw Failure.invalid }
        try require((find("Clear Local Record", in: content) != nil) == showsClear, "Seafile Activity showed the wrong local record actions")
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await wait("Report the visible library without attributing the interrupted request") {
            !owner.isLoading && owner.notice == status
        }
    }

    private actor GeneratedSeafileLibraries {
        private let account = "generated@seafile.example"
        private let token = String(repeating: "a", count: 40)
        private let existing = "783543dd-f00f-4624-b63a-002d260fc04c"
        private let created = "98b4630b-d201-4719-b2d5-a99df3360241"
        private let interrupted = "bedd2245-c998-4e1d-8c22-14a210a3f84c"
        private(set) var submitted: [String] = []
        private(set) var renames: [String] = []
        private var name: String { renames.last ?? "Original Library" }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let path = request.url?.path, request.url?.host == "seafile.example" else { throw Failure.invalid }
            func response(_ status: Int, _ body: Any, headers: [String: String] = [:]) throws -> (Int, Data, [String: String]) {
                let data = try JSONSerialization.data(withJSONObject: body, options: .fragmentsAllowed)
                guard data.count <= limit else { throw Failure.invalid }
                return (status, data, headers)
            }
            if path == "/team/api2/auth-token", request.httpMethod == "POST" { return try response(200, ["token": token]) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                  let components = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            else { throw Failure.invalid }
            func library(_ name: String, _ id: String) -> [String: Any] {
                ["name": name, "id": id, "type": "repo", "owner": account, "encrypted": false, "virtual": false, "permission": "rw"]
            }
            switch (request.httpMethod, path) {
            case ("GET", "/team/api2/account/info"):
                return try response(200, ["email": account])
            case ("GET", "/team/api2/repos") where components.query == "type=mine":
                return try response(200, [library(name, existing)] + submitted.map {
                    library($0, $0 == "Checked Library" ? created : interrupted)
                })
            case ("GET", "/team/api2/repos/\(existing)"):
                guard components.query == nil, request.httpBody == nil else { throw Failure.invalid }
                var details = library(name, existing)
                details["owner"] = "self"
                details["root"] = String(repeating: "d", count: 40)
                details["head_commit_id"] = String(repeating: ["a", "b", "c"][renames.count], count: 40)
                return try response(200, details)
            case ("POST", "/team/api2/repos/\(existing)") where components.query == "op=rename":
                guard request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      let body = request.httpBody, let query = String(data: body, encoding: .utf8),
                      let fields = URLComponents(string: "https://generated.test/?" + query)?.queryItems,
                      fields.count == 1, fields.first?.name == "repo_name", let name = fields.first?.value,
                      name == (renames.isEmpty ? "Verified Rename" : "Interrupted Rename"), !renames.contains(name)
                else { throw Failure.invalid }
                renames.append(name)
                return try response(name == "Verified Rename" ? 200 : 503, "success")
            case ("POST", "/team/api2/repos") where components.query == "from=web":
                guard let bytes = request.httpBody, let body = try JSONSerialization.jsonObject(with: bytes) as? [String: String],
                      body.count == 1, let name = body["name"], ["Checked Library", "Interrupted Library"].contains(name),
                      !submitted.contains(name), request.value(forHTTPHeaderField: "Cookie") == nil else { throw Failure.invalid }
                submitted.append(name)
                if name == "Interrupted Library" { return try response(503, [String: String]()) }
                return try response(200, ["repo_id": created, "repo_name": name, "repo_size": 0, "email": account,
                    "permission": "rw", "encrypted": ""])
            case ("GET", let leaf) where ["/team/api2/repos/\(created)/dir", "/team/api2/repos/\(interrupted)/dir"].contains(leaf):
                guard components.query == "p=/&recursive=0" else { throw Failure.invalid }
                return try response(200, [String](), headers: ["oid": String(repeating: "b", count: 40), "dir_perm": "rw"])
            default: throw Failure.invalid
            }
        }
    }

    static func verifySeafileBrowser(in browser: BrowserViewController, root: URL,
                                             allowingServerChanges: Bool = true, trashDownload: SeafileTrashDownloadJourney? = nil,
                                             largeDownload: SeafileLargeDownloadJourney? = nil, onlyStarChanges: Bool = false,
                                             openTrashFolder: Bool = false, copyTrashToFolder: Bool = false,
                                             compareTrashText: Bool = false, onlyEarlierDraft: Bool = false) async throws {
        if !onlyStarChanges && !copyTrashToFolder && !compareTrashText && !onlyEarlierDraft {
            let photo = root.appendingPathComponent("seafile-connection.png")
            let controls = try await ApplicationSeafile.shared.verifySignInSurface(settings: browser.settings, capture: photo,
                allowingServerChanges: allowingServerChanges)
            try require(controls && CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.seafile),
                "Seafile lacked native sign-in or a connection chooser entry")
            if allowingServerChanges {
                let previewControls = try await ApplicationSeafile.shared.verifySignInSurface(settings: browser.settings,
                    capture: root.appendingPathComponent("seafile-preview-connection.png"), sessionWriteChoice: true)
                try require(previewControls, "The Preview sign-in did not offer a fresh session write choice")
            }
        }

        let libraryID = "783543dd-f00f-4624-b63a-002d260fc04c"
        let token = String(repeating: "a", count: 40)
        let oid = String(repeating: "b", count: 40)
        let body = largeDownload != nil ? Data(repeating: 121, count: (16 << 20) + 17) : Data("Generated Seafile document.\n".utf8)
        let downloadReadback = GeneratedUploadRelease()
        let ticketPath = "/seafhttp/files/generated-onetime-ticket/Readme.txt"
        let earlier = largeDownload == .earlier ? Data(repeating: 120, count: (16 << 20) + 11) : Data("Earlier Seafile document.\n".utf8)
        let earlierPath = "/seafhttp/files/generated-revision-ticket/Readme.txt"
        let historicalReads = GeneratedProviderBodyReads(), earlierTickets = GeneratedProviderBodyReads()
        let trashed = Data("Generated Seafile Trash data.\n".utf8)
        let trashPath = "/seafhttp/files/generated-trash-version/Retired.txt"
        let trashObject = String(repeating: "8", count: 40), trashCommit = String(repeating: "9", count: 40)
        let recoveredName = "Recovered.txt", recoveredPath = "/seafhttp/files/generated-recovery-readback/Recovered.txt"
        let recoveredDetail = #"{"id":"\#(trashObject)","name":"\#(recoveredName)","type":"file","size":\#(trashed.count),"mtime":1712345580,"permission":"rw"}"#
        let formerFolderOID = String(repeating: "4", count: 40)
        let formerFolderRow = #"{"id":"\#(formerFolderOID)","name":"Notes","type":"dir"}"#
        let removedFolderObject = String(repeating: "5", count: 40)
        let deletedFolder = "/Notes/Retired Folder/"
        let deletedFile = (trashDownload == .folder ? deletedFolder : "/Notes/") + "Retired.txt"
        let currentTrashObject = String(repeating: "6", count: 40)
        let currentTrashMedia = "/seafhttp/files/generated-trash-current/Retired.txt"
        let currentTrashDetail = #"{"id":"\#(currentTrashObject)","name":"Retired.txt","type":"file","size":\#(body.count),"mtime":1712345580,"permission":"r"}"#
        let trashTickets = GeneratedProviderBodyReads(), trashMedia = GeneratedProviderBodyReads()
        let trashTrees = GeneratedProviderBodyReads()
        let earlierID = String(repeating: "d", count: 40)
        let earlierCommit = String(repeating: "e", count: 40)
        let currentCommit = String(repeating: "f", count: 40)
        let catalog = """
            {"data":[
            {"commit_id":"\(currentCommit)","rev_file_id":"\(oid)","size":\(body.count),"path":"/Readme.txt","ctime":"2026-11-24T11:00:00Z"},
            {"commit_id":"\(earlierCommit)","rev_file_id":"\(earlierID)","size":\(earlier.count),"path":"/Readme.txt","ctime":"2026-11-24T10:00:00Z"}
            ],"next_start_commit":false}
            """
        let copyName = "Readme (1).txt"
        let copyID = String(repeating: "c", count: 40)
        let copyPath = "/seafhttp/files/generated-upload-readback/Readme%20(1).txt"
        let draftName = "Draft.txt", draftID = String(repeating: "a", count: 40)
        let draftPath = "/seafhttp/files/generated-draft-readback/Draft.txt"
        let editedDraft = Data("Independent Seafile draft.\n".utf8)
        let nestedDraftName = "Nested Draft.txt", nestedDraftID = String(repeating: "e", count: 40)
        let nestedDraftPath = "/seafhttp/files/generated-nested-draft/Nested%20Draft.txt"
        let nestedDraftWrites = GeneratedWebDAVFolderCreates()
        let groupNames = ["First.txt", "Second.txt"]
        let groupID = String(repeating: "d", count: 40)
        let groupRelease = GeneratedUploadRelease()
        let creations = GeneratedWebDAVFolderCreates()
        let descendantNames = GeneratedWebDAVFolderCreates(), listReads = GeneratedProviderBodyReads()
        let bodyReads = GeneratedProviderBodyReads(), trashReads = GeneratedProviderBodyReads()
        let emptyFolder = "Work", emptyFile = "Blank.txt"
        let nestedTargetPath = "/" + emptyFolder
        let emptyOID = String(repeating: "0", count: 40)
        let nestedOID = String(repeating: "7", count: 40)
        let nestedDraftFolderOID = String(repeating: "f", count: 40)
        let searchable = "Nested Résumé.txt"
        let emptyMedia = "/seafhttp/files/generated-empty-file/Blank.txt"
        let emptyFolderRow = #"{"id":"\#(emptyOID)","name":"\#(emptyFolder)","type":"dir"}"#
        let emptyFileRow = #"{"id":"\#(emptyOID)","name":"\#(emptyFile)","type":"file","size":0,"mtime":1712345580,"permission":"rw"}"#
        @Sendable func groupPath(_ name: String) -> String { "/seafhttp/files/generated-group-readback/" + name }
        @Sendable func groupRow(_ name: String) -> String {
            #"{"id":"\#(groupID)","name":"\#(name)","type":"file","size":\#(body.count),"mtime":1712345580,"permission":"rw"}"#
        }
        let uploadPath = "/seafhttp/upload-api/7029b7e2-04da-4971-b0ca-2ad65eb716bc"
        let submissions = GeneratedWebDAVFolderCreates()
        let library = """
            [{"id":"\(libraryID)","name":"Library","type":"repo","owner":"generated@seafile.example",
            "encrypted":false,"virtual":false,"permission":"rw"}]
            """
        let fileDetail = #"{"id":"\#(oid)","name":"Readme.txt","type":"file","size":\#(body.count),"mtime":1712345580,"permission":"rw"}"#
        let copyDetail = #"{"id":"\#(copyID)","name":"\#(copyName)","type":"file","size":\#(body.count),"mtime":1712345580,"permission":"rw"}"#
        let draftDetail = #"{"id":"\#(draftID)","name":"\#(draftName)","type":"file","size":\#(editedDraft.count),"mtime":1712345580,"permission":"rw"}"#
        let nestedDraftDetail = #"{"id":"\#(nestedDraftID)","name":"\#(nestedDraftName)","type":"file","size":\#(editedDraft.count),"mtime":1712345580,"permission":"rw"}"#
        let route = "/api2/repos/\(libraryID)"
        let directory = route + "/dir/"
        let file = route + "/file/"
        let detail = file + "detail/"
        let starChanges = GeneratedWebDAVFolderCreates()
        let starRoute = "/api/v2.1/starred-items/"
        let starRow = #"{"repo_id":"\#(libraryID)","path":"/Readme.txt","obj_name":"Readme.txt","is_dir":false,"deleted":false,"repo_encrypted":false,"mtime":"2024-04-05T19:33:00+00:00"}"#
        let transport: @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String]) = { request, limit in
            guard let url = request.url, url.host == "seafile.example",
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw Failure.invalid }
            switch (request.httpMethod, parts.percentEncodedPath) {
            case ("POST", "/api2/auth-token/"): return (200, Data(#"{"token":"\#(token)"}"#.utf8), [:])
            case ("GET", "/api2/account/info/"):
                return (200, Data(#"{"email":"generated@seafile.example","usage":1280,"total":13280}"#.utf8), [:])
            case ("GET", "/api2/repos/"): return (200, Data(library.utf8), [:])
            case ("GET", starRoute) where onlyStarChanges:
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token, request.httpBody == nil,
                      limit == 1 << 20, parts.query == nil else { throw Failure.invalid }
                let star = await starChanges.names.last == "star" ? starRow : ""
                return (200, Data("{\"starred_item_list\":[\(star)]}".utf8), [:])
            case ("POST", starRoute) where onlyStarChanges:
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                      request.httpBody == Data("repo_id=\(libraryID)&path=/Readme.txt".utf8), limit == 16 << 10,
                      parts.query == nil, await starChanges.record("star") else { throw Failure.invalid }
                return (200, Data(starRow.utf8), [:])
            case ("DELETE", starRoute) where onlyStarChanges:
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token, request.httpBody == nil,
                      parts.queryItems == [.init(name: "repo_id", value: libraryID), .init(name: "path", value: "/Readme.txt")],
                      limit == 16 << 10, await starChanges.record("unstar") else { throw Failure.invalid }
                return (200, Data(#"{"success":true}"#.utf8), [:])
            case ("GET", "/api/v2.1/repos/\(libraryID)/trash/"):
                guard parts.queryItems == [.init(name: "path", value: "/"), .init(name: "show_days", value: "90")],
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token, request.httpBody == nil else {
                    throw Failure.invalid
                }
                await trashReads.record()
                if trashDownload == .folder {
                    let folder = #"{"obj_name":"Retired Folder","parent_dir":"/Notes/","is_dir":true,"deleted_time":"2026-11-24T10:00:00Z","size":"","obj_id":"","commit_id":"\#(trashCommit)"}"#
                    return (200, Data(#"{"data":[\#(folder)],"more":false}"#.utf8), [:])
                }
                let deletedSize = openTrashFolder ? 40 << 20 : trashed.count
                let trash = """
                    {"data":[{"obj_name":"Retired.txt","parent_dir":"/Notes/","is_dir":false,
                    "deleted_time":"2026-11-24T10:00:00Z","size":\(deletedSize),"obj_id":"\(trashObject)","commit_id":"\(trashCommit)"}],
                    "more":false,"scan_stat":null}
                    """
                return (200, Data(trash.utf8), [:])
            case ("GET", "/api/v2.1/repos/\(libraryID)/commits/\(trashCommit)/dir/"):
                guard trashDownload == .folder, let path = parts.queryItems?.first?.value,
                      parts.queryItems == [.init(name: "path", value: path)], limit == 256 << 10,
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token, request.httpBody == nil
                else { throw Failure.invalid }
                let response: String
                switch path {
                case "/Notes/":
                    response = #"{"dirent_list":[{"name":"Retired Folder","parent_dir":"/Notes/","obj_id":"\#(removedFolderObject)","type":"dir"}]}"#
                case deletedFolder:
                    response = #"{"dirent_list":[{"name":"Retired.txt","parent_dir":"\#(deletedFolder)","obj_id":"\#(trashObject)","type":"file","size":\#(trashed.count)},{"name":"Empty","parent_dir":"\#(deletedFolder)","obj_id":"\#(emptyOID)","type":"dir"}]}"#
                case deletedFolder + "Empty/": response = #"{"dirent_list":[]}"#
                default: throw Failure.invalid
                }
                await trashTrees.record()
                return (200, Data(response.utf8), [:])
            case ("GET", directory):
                await listReads.record()
                if (openTrashFolder || compareTrashText),
                   parts.queryItems == [.init(name: "p", value: "/Notes"), .init(name: "recursive", value: "0")] {
                    let rows = compareTrashText ? "[\(currentTrashDetail)]" : "[]"
                    return (200, Data(rows.utf8), ["oid": formerFolderOID, "dir_perm": "r"])
                }
                if parts.queryItems?.first?.value == nestedTargetPath {
                    guard await creations.contains(emptyFolder) else { throw Failure.invalid }
                    if await descendantNames.contains(searchable) {
                        let row = #"{"id":"\#(oid)","name":"\#(searchable)","type":"file","size":\#(body.count),"mtime":1712345580}"#
                        let hasDraft = await nestedDraftWrites.contains(nestedDraftName)
                        let items = hasDraft ? row + "," + nestedDraftDetail : row
                        return (200, Data("[\(items)]".utf8), ["oid": hasDraft ? nestedDraftFolderOID : nestedOID, "dir_perm": "rw"])
                    }
                    return (200, Data("[]".utf8), ["oid": emptyOID, "dir_perm": "rw"])
                }
                guard parts.queryItems?.first?.value == "/" else { throw Failure.invalid }
                let visible = await submissions.names.filter { $0 == copyName || $0 == draftName || $0 == recoveredName || groupNames.contains($0) }
                let made = await creations.names
                let hasDescendant = await descendantNames.contains(searchable)
                let hasDraft = await nestedDraftWrites.contains(nestedDraftName)
                let workOID = if hasDraft { nestedDraftFolderOID } else if hasDescendant { nestedOID } else { emptyOID }
                let folderRow = emptyFolderRow.replacingOccurrences(of: emptyOID, with: workOID)
                let rows = [fileDetail] + (openTrashFolder || compareTrashText ? [formerFolderRow] : []) + visible.map { name in
                    if name == copyName { return copyDetail }
                    if name == draftName { return draftDetail }
                    if name == recoveredName { return recoveredDetail }
                    return groupRow(name)
                }
                    + made.map { $0 == emptyFolder ? folderRow : emptyFileRow }
                let count = visible.count + made.count + (hasDescendant ? 1 : 0) + (hasDraft ? 1 : 0)
                let version = count == 0 ? oid : String(repeating: String(count), count: 40)
                return (200, Data("[\(rows.joined(separator: ","))]".utf8), ["oid": version, "dir_perm": "rw"])
            case ("GET", detail):
                if parts.queryItems?.first?.value == nestedTargetPath + "/" + nestedDraftName {
                    guard await nestedDraftWrites.contains(nestedDraftName) else { throw Failure.invalid }
                    return (200, Data(nestedDraftDetail.utf8), [:])
                }
                if compareTrashText && parts.queryItems == [.init(name: "p", value: deletedFile)] {
                    return (200, Data(currentTrashDetail.utf8), [:])
                }
                if largeDownload == .current, await bodyReads.count > 0 { try await downloadReadback.waitForRelease() }
                if largeDownload == .earlier, await historicalReads.count > 0 { try await downloadReadback.waitForRelease() }
                if parts.queryItems?.first?.value == "/" + draftName {
                    guard await submissions.contains(draftName) else { throw Failure.invalid }
                    return (200, Data(draftDetail.utf8), [:])
                }
                if parts.queryItems?.first?.value == "/" + recoveredName {
                    guard copyTrashToFolder, await submissions.contains(recoveredName) else { throw Failure.invalid }
                    return (200, Data(recoveredDetail.utf8), [:])
                }
                if parts.queryItems?.first?.value == "/" + emptyFile {
                    guard await creations.contains(emptyFile) else { throw Failure.invalid }
                    return (200, Data(emptyFileRow.utf8), [:])
                }
                if let name = groupNames.first(where: { parts.queryItems?.first?.value == "/" + $0 }) {
                    return (200, Data(groupRow(name).utf8), [:])
                }
                let requestedCopy = parts.queryItems?.first?.value == "/" + copyName
                return (200, Data((requestedCopy ? copyDetail : fileDetail).utf8), [:])
            case ("GET", file):
                await bodyReads.record()
                if parts.queryItems?.first?.value == nestedTargetPath + "/" + nestedDraftName {
                    guard await nestedDraftWrites.contains(nestedDraftName) else { throw Failure.invalid }
                    return (200, Data("\"https://seafile.example\(nestedDraftPath)\"".utf8), ["oid": nestedDraftID])
                }
                if compareTrashText && parts.queryItems?.first?.value == deletedFile {
                    return (200, Data("\"https://seafile.example\(currentTrashMedia)\"".utf8), ["oid": currentTrashObject])
                }
                if parts.queryItems?.first?.value == "/" + draftName {
                    guard await submissions.contains(draftName) else { throw Failure.invalid }
                    return (200, Data("\"https://seafile.example\(draftPath)\"".utf8), ["oid": draftID])
                }
                if parts.queryItems?.first?.value == "/" + recoveredName {
                    guard copyTrashToFolder, await submissions.contains(recoveredName) else { throw Failure.invalid }
                    return (200, Data("\"https://seafile.example\(recoveredPath)\"".utf8), ["oid": trashObject])
                }
                if parts.queryItems?.first?.value == "/" + emptyFile {
                    guard await creations.contains(emptyFile) else { throw Failure.invalid }
                    return (200, Data("\"https://seafile.example\(emptyMedia)\"".utf8), ["oid": emptyOID])
                }
                if let name = groupNames.first(where: { parts.queryItems?.first?.value == "/" + $0 }) {
                    return (200, Data("\"https://seafile.example\(groupPath(name))\"".utf8), ["oid": groupID])
                }
                let requestedCopy = parts.queryItems?.first?.value == "/" + copyName
                let offered = requestedCopy ? copyPath : ticketPath
                return (200, Data("\"https://seafile.example\(offered)\"".utf8), ["oid": requestedCopy ? copyID : oid])
            case ("GET", "/api/v2.1/repos/\(libraryID)/file/history/"):
                guard parts.queryItems == [.init(name: "path", value: "/Readme.txt"), .init(name: "limit", value: "20")],
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { throw Failure.invalid }
                return (200, Data(catalog.utf8), [:])
            case ("GET", file + "revision/"):
                if trashDownload != nil || copyTrashToFolder || compareTrashText,
                   parts.queryItems == [.init(name: "p", value: deletedFile), .init(name: "commit_id", value: trashCommit)] {
                    guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token, request.httpBody == nil else { throw Failure.invalid }
                    await trashTickets.record()
                    return (200, Data("\"https://seafile.example\(trashPath)\"".utf8), ["oid": trashObject])
                }
                guard parts.queryItems == [.init(name: "p", value: "/Readme.txt"), .init(name: "commit_id", value: earlierCommit)],
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { throw Failure.invalid }
                await earlierTickets.record()
                return (200, Data("\"https://seafile.example\(earlierPath)\"".utf8), ["oid": earlierID])
            case ("GET", trashPath):
                guard trashDownload != nil || copyTrashToFolder || compareTrashText,
                      limit == trashed.count, request.httpBody == nil, parts.query == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil
                else { throw Failure.invalid }
                await trashMedia.record()
                return (200, trashed, [:])
            case ("GET", currentTrashMedia):
                guard compareTrashText, limit == body.count, request.httpBody == nil, parts.query == nil,
                      request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, body, [:])
            case ("GET", route + "/upload-link/"):
                guard let path = parts.queryItems?.first?.value, ["/", nestedTargetPath].contains(path),
                      parts.queryItems == [.init(name: "p", value: path), .init(name: "from", value: "api"),
                          .init(name: "replace", value: "0")] else { throw Failure.invalid }
                return (200, Data("\"https://seafile.example\(uploadPath)\"".utf8), [:])
            case ("POST", directory), ("POST", file):
                let folder = parts.percentEncodedPath == directory
                let name = folder ? emptyFolder : emptyFile
                let body = folder ? "operation=mkdir&create_parents=false" : "operation=create"
                guard parts.queryItems == [.init(name: "p", value: "/" + name)], request.httpBody == Data(body.utf8),
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                      await creations.record(name) else { throw Failure.invalid }
                let returned = "https://seafile.example" + parts.percentEncodedPath + "?p=" + (folder ? "//" : "/") + name
                return (201, Data(#""success""#.utf8), ["Location": returned])
            case ("POST", uploadPath):
                guard parts.queryItems == [.init(name: "ret-json", value: "1")],
                      request.value(forHTTPHeaderField: "Authorization") == nil,
                      let submitted = request.httpBody,
                      submitted.range(of: Data("name=\"replace\"\r\n\r\n0".utf8)) != nil else { throw Failure.invalid }
                if submitted.range(of: Data("filename=\"\(nestedDraftName)\"".utf8)) != nil {
                    guard submitted.range(of: Data("name=\"parent_dir\"\r\n\r\n\(nestedTargetPath)".utf8)) != nil,
                          submitted.range(of: editedDraft) != nil,
                          await nestedDraftWrites.record(nestedDraftName) else { throw Failure.invalid }
                    return (200, Data(#"[{"id":"\#(nestedDraftID)","name":"\#(nestedDraftName)","size":\#(editedDraft.count)}]"#.utf8), [:])
                }
                if submitted.range(of: Data("filename=\"\(draftName)\"".utf8)) != nil {
                    guard submitted.range(of: editedDraft) != nil, await submissions.record(draftName) else { throw Failure.invalid }
                    return (200, Data(#"[{"id":"\#(draftID)","name":"\#(draftName)","size":\#(editedDraft.count)}]"#.utf8), [:])
                }
                if copyTrashToFolder {
                    guard submitted.range(of: Data("filename=\"\(recoveredName)\"".utf8)) != nil,
                          submitted.range(of: trashed) != nil, await submissions.record(recoveredName) else { throw Failure.invalid }
                    return (200, Data(#"[{"id":"\#(trashObject)","name":"\#(recoveredName)","size":\#(trashed.count)}]"#.utf8), [:])
                }
                guard submitted.range(of: body) != nil else { throw Failure.invalid }
                if submitted.range(of: Data("filename=\"Unconfirmed.txt\"".utf8)) != nil {
                    guard await submissions.record("Unconfirmed.txt") else { throw Failure.invalid }
                    return (200, Data(#"[{"id":"\#(oid)","name":"Unconfirmed (1).txt","size":\#(body.count)}]"#.utf8), [:])
                }
                if let name = groupNames.first(where: { submitted.range(of: Data("filename=\"\($0)\"".utf8)) != nil }) {
                    if name == groupNames[0] { try await groupRelease.waitForRelease() }
                    guard await submissions.record(name) else { throw Failure.invalid }
                    return (200, Data(#"[{"id":"\#(groupID)","name":"\#(name)","size":\#(body.count)}]"#.utf8), [:])
                }
                guard submitted.range(of: Data("filename=\"Readme.txt\"".utf8)) != nil,
                      await submissions.record(copyName) else { throw Failure.invalid }
                return (200, Data(#"[{"id":"\#(copyID)","name":"\#(copyName)","size":\#(body.count)}]"#.utf8), [:])
            case ("GET", ticketPath), ("GET", copyPath):
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, body, largeDownload == .current ? ["Content-Length": String(body.count)] : [:])
            case ("GET", draftPath):
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, editedDraft, [:])
            case ("GET", nestedDraftPath):
                guard await nestedDraftWrites.contains(nestedDraftName), limit == editedDraft.count,
                      request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, editedDraft, [:])
            case ("GET", recoveredPath):
                guard copyTrashToFolder, request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil else { throw Failure.invalid }
                return (200, trashed, [:])
            case ("GET", let path) where groupNames.contains(where: { groupPath($0) == path }):
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, body, [:])
            case ("GET", emptyMedia):
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, Data(), [:])
            case ("GET", earlierPath):
                guard request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil
                else { throw Failure.invalid }
                await historicalReads.record()
                return (200, earlier, largeDownload == .earlier ? ["Content-Length": String(earlier.count)] : [:])
            default: throw Failure.invalid
            }
        }
        let session = SeafileSession(allowingServerChanges: allowingServerChanges, generatedRequest: transport)
        let server = try SeafileServer(address: "https://seafile.example")
        let initial = try await session.connect(to: server,
            username: "generated@seafile.example", password: "generated-password", allowingUploads: true, allowingNewItems: true)
        let local = browser.activeID
        try require(ApplicationSeafile.shared.installGenerated(session, page: initial, in: browser),
            "Seafile did not install its generated library tab")
        guard let tab = browser.currentSeafileTab else { throw Failure.invalid }
        let tabID = browser.activeID
        let uploadAction = #selector(BrowserViewController.uploadSeafileFile(_:))
        let receiptRoot = root.appendingPathComponent("seafile-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: receiptRoot).prepare()
        let history = SeafileUploadHistory(stateDirectory: receiptRoot)
        tab.uploadHistoryForVerification = history
        try require(tab.table.numberOfRows == 1 && browser.statusContext.stringValue.contains("Connected as generated@seafile.example"),
            "The Seafile listing or connection footer was missing")
        try require(!browser.commandEnabled(uploadAction) && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:))),
            "The Seafile library catalog offered publication")
        try require(!browser.commandEnabled(#selector(BrowserViewController.showSeafileLibraryTrash(_:))),
            "The Seafile catalog offered Trash without a library")
        tab.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.openSelection(_:))),
            "The selected Seafile library did not offer Open")
        browser.openSelection(nil)
        try await wait("Seafile exact library") { tab.page?.folder.name == "Library" && !tab.isLoading }
        try require(tab.page?.items.first(where: { $0.name == "Readme.txt" })?.byteCount == Int64(body.count)
            && browser.breadcrumbLocations.map(\.displayName) == ["Seafile", "Library"],
            "The Seafile child listing did not retain its breadcrumb or metadata")
        if onlyEarlierDraft {
            try await verifySeafileVersionDraft(in: browser, tab: tab, root: root, session: session, prior: earlier, current: body,
                edited: editedDraft, destinationName: draftName, reads: historicalReads, submissions: submissions)
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if copyTrashToFolder {
            try await verifySeafileTrashCopy(in: browser, tab: tab, named: recoveredName)
            let counts = await (trashReads.count, trashTickets.count, trashMedia.count, bodyReads.count)
            let mutations = await (creations.names, submissions.names)
            try require(counts == (5, 2, 2, 1) && mutations.0.isEmpty && mutations.1 == [recoveredName],
                "Copy must verify the historical revision twice and submit only one new-name upload")
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if compareTrashText {
            let command = #selector(BrowserViewController.showSeafileLibraryTrash(_:))
            let openedLibraryMenu = BrowserMenus.menu(.go, target: browser)
            guard let item = BrowserMenus.commandItem(command, in: openedLibraryMenu), let window = browser.viewIfLoaded?.window,
                  let page = tab.page else { throw Failure.missingButton }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item), "Open the Seafile Trash comparison")
            try await wait("Show the selected comparison action") {
                window.attachedSheet?.contentView.map { find("Compare with Current…", in: $0) != nil } == true
            }
            guard let view = window.attachedSheet?.contentView, let compare = find("Compare with Current…", in: view),
                  let list = UIVerification.viewTree(from: view).compactMap({ $0 as? CloudFileListingView }).first
            else { throw Failure.missingButton }
            try require(!compare.isEnabled, "Trash comparison did not require a selection")
            list.selectSourceIndex(0)
            try require(compare.isEnabled, "The selected checked Trash row lacked its comparison")
            compare.performClick(nil)
            try await wait("Open the exact read-only comparison") { !tab.isLoading && tab.verifiedVersionComparison != nil }
            let comparison = tab.verifiedVersionComparison
            let counts = await (trashReads.count, trashTickets.count, trashMedia.count, bodyReads.count)
            let mutations = await (creations.names, submissions.names)
            try require(tab.page?.id == page.id && comparison?.before.encoded == trashed && comparison?.current.encoded == body
                && counts == (3, 1, 1, 1) && mutations.0.isEmpty && mutations.1.isEmpty,
                "Comparison read different data, made a change or navigated the source")
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if openTrashFolder {
            try await verifySeafileTrashFormerFolder(in: browser, tab: tab, sourceTab: tabID)
            let counts = await (trashReads.count, trashTickets.count, trashMedia.count, bodyReads.count)
            let mutations = await (creations.names, submissions.names)
            try require(counts == (3, 0, 0, 0) && mutations.0.isEmpty && mutations.1.isEmpty,
                "Opening the former folder read file data or changed the provider")
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if onlyStarChanges {
            guard let window = browser.viewIfLoaded?.window, let page = tab.page else { throw Failure.invalid }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let selector = #selector(BrowserViewController.changeSelectedSeafileStar(_:))
            @MainActor func clickSheetButton(_ title: String) async throws {
                let menu = BrowserMenus.menu(.file, target: browser)
                guard let item = BrowserMenus.commandItem(selector, in: menu), browser.validateMenuItem(item),
                      NSApp.sendAction(selector, to: browser, from: item) else { throw Failure.missingButton }
                try await wait("Seafile star review offers \(title)") {
                    window.attachedSheet?.contentView.map { find(title, in: $0) != nil } == true
                }
                guard let content = window.attachedSheet?.contentView, let button = find(title, in: content) else { throw Failure.missingButton }
                button.performClick(nil)
                try await wait("Seafile star review settled") { window.attachedSheet == nil && !tab.isLoading }
            }
            try await clickSheetButton("Cancel")
            try require(await starChanges.names.isEmpty, "Cancel submitted a Seafile star")
            try await clickSheetButton("Star")
            try require(tab.notice == "Starred in Seafile.", "The app did not confirm the personal star")
            try await clickSheetButton("Unstar")
            let reads = await bodyReads.count
            try require(await starChanges.names == ["star", "unstar"] && tab.page?.id == page.id && reads == 0
                && tab.notice == "Removed from Seafile stars.", "The star action read the file body or lost the selected library")
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if let largeDownload {
            let isEarlier = largeDownload == .earlier
            try await verifyLargeSeafileDownload(tab, in: browser, root: root, bytes: isEarlier ? earlier : body,
                tickets: isEarlier ? earlierTickets : bodyReads, readback: downloadReadback, journey: largeDownload)
            if isEarlier {
                let counts = await (bodyReads.count, historicalReads.count)
                try require(counts == (0, 1), "The earlier download read the current body or repeated the historical read")
            }
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        if let trashDownload {
            try await verifySeafileTrashDownload(in: browser, tab: tab, root: root, bytes: trashed, folder: trashDownload == .folder)
            let counts = await (trashReads.count, trashTickets.count, trashMedia.count, bodyReads.count)
            let mutations = await (creations.names, submissions.names)
            let trees = await trashTrees.count
            try require(counts == (trashDownload == .folder ? 8 : 4, 1, 1, 0) && trees == (trashDownload == .folder ? 9 : 0)
                && mutations.0.isEmpty && mutations.1.isEmpty,
                "The Seafile Trash copy read the wrong object, skipped checks, or submitted a server change")
            browser.closeTab(id: tabID)
            await ApplicationSeafile.shared.closeAndDrain()
            return
        }
        try await verifySeafileTrash(in: browser, tab: tab, root: root)
        let trashCount = await trashReads.count, bodyCount = await bodyReads.count
        try require(trashCount == 1 && bodyCount == 0, "Seafile Library Trash requested a body or an extra page")
        tab.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.trashSelection(_:))),
            "The Seafile file lost properties or gained a writer for the existing item")
        let download = #selector(BrowserViewController.downloadSeafileSelection(_:))
        try require(browser.commandEnabled(download), "The checked Seafile file did not offer Download")
        try await verifySeafileLink(in: browser, tab: tab, libraryID: libraryID, bodyReads: bodyReads)
        browser.openSelection(nil)
        try await wait("Seafile text snapshot") { !tab.isLoading && tab.verifiedSnapshotContents?.encoded == body }
        let versions = #selector(BrowserViewController.showSeafileVersionHistory(_:))
        var choseEarlier = false
        tab.versionChoiceForVerification = { report, _ in
            guard report.fileName == "Readme.txt", report.canCompare, report.versions.count == 1,
                  let version = report.versions.first, version.canReadText else { return nil }
            choseEarlier = true
            return .init(id: version.id, action: .compare)
        }
        defer { tab.versionChoiceForVerification = nil }
        let versionMenu = BrowserMenus.menu(.file, target: browser)
        guard let versionItem = BrowserMenus.commandItem(versions, in: versionMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(versionItem) && NSApp.sendAction(versions, to: browser, from: versionItem),
            "Seafile did not offer Version History for the checked file")
        try await wait("Seafile earlier and current comparison") {
            !tab.isLoading && tab.verifiedVersionComparison?.changes.isEmpty == false
        }
        try require(choseEarlier && tab.notice?.contains("saved and current") == true,
            "Seafile could not open the chosen comparison")
        tab.versionChoiceForVerification = { report, view in
            guard let version = report.versions.first, version.canDownload else { return nil }
            return choosesCloudVersionDownload(version.id, in: view)
        }
        try await verifyCloudVersionDownload(in: browser, root: root, action: versions, bytes: earlier, reads: historicalReads,
            page: { tab.page?.id }, settled: { !tab.isLoading }, status: { tab.notice }) {
                tab.versionDownloadDestinationForVerification = $0
            }
        try await verifyProviderLocalDraft(in: browser, root: root, contents: body) { !tab.isLoading }
        guard let sourceName = tab.page?.items.first?.name else { throw Failure.invalid }
        try await verifyProviderCopyToLocalPane(in: browser, root: root, name: sourceName, contents: body) { !tab.isLoading }
        try await verifySingleCloudFileDrop(in: browser, listing: tab.listing, source: tab.localFileDrag, root: root,
            provider: "Seafile", sourceIndex: 0, name: sourceName, bytes: body, readCount: { await bodyReads.count }, settled: { !tab.isLoading }) {
                tab.notice
            }
        tab.checkStorage()
        try await wait("Seafile quota") { !tab.isLoading && tab.storageStatus?.total == 13280 }
        try require(browser.statusStorage.usage?.limit == 13280 && browser.statusStorage.usage?.used != nil
            && browser.statusContextButton.title == "Switch Account…", "Seafile did not show quota and account switching")
        if !allowingServerChanges {
            try require(browser.statusContext.stringValue.contains("Read-only") && !tab.canReviewUploads && !tab.canPasteLocalFile
                && !browser.commandEnabled(uploadAction) && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:))),
                "A read-only Seafile library exposed a server write or activity control")
            try require(await submissions.names.isEmpty, "The read-only Seafile library submitted a copy")
            return
        }
        let input = root.appendingPathComponent("source/Readme.txt")
        try await Task.detached { try body.write(to: input, options: .withoutOverwriting) }.value
        tab.localUploadForVerification = input
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let uploadItem = BrowserMenus.commandItem(uploadAction, in: fileMenu) else { throw Failure.invalid }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(uploadItem) && NSApp.sendAction(uploadAction, to: browser, from: uploadItem),
            "The Seafile library omitted its reviewed Upload a Copy command")
        try await wait("Seafile cancelled upload") { !tab.isLoading }
        try require(await submissions.names.isEmpty, "Cancelling the Seafile upload submitted a file")
        let board = NSPasteboard.withUniqueName()
        let previousBoard = browser.transferPasteboard
        browser.transferPasteboard = board
        defer { browser.transferPasteboard = previousBoard; board.releaseGlobally() }
        try require(BrowserClipboard.write(nil, urls: [input], to: board), "Seafile could not read the generated clipboard offer")
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        browser.clipboardState.feedback = .init(intent: .move, urls: [input], changeCount: board.changeCount)
        try require(!browser.commandEnabled(paste), "Seafile accepted Cut and Paste as an upload")
        browser.clipboardState.clear()
        try require(browser.commandEnabled(paste), "Seafile omitted Paste for an eligible local file")
        browser.operationNamePrompt = { _, initial in board.clearContents(); return initial }
        browser.pasteFileURLs(nil)
        try await wait("Seafile stale clipboard") { !tab.isLoading && tab.notice == BrowserLocalCopyOffer.changedMessage }
        try require(await submissions.names.isEmpty, "A stale Seafile clipboard offer sent bytes")
        let dragBoard = NSPasteboard.withUniqueName()
        defer { dragBoard.releaseGlobally() }
        guard let tableOwner = tab.table.dataSource else { throw Failure.invalid }
        try require(dragBoard.writeObjects([input as NSURL]), "Could not create the Seafile Copy drop")
        let move = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 856, allowed: .move)
        let copy = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 857, allowed: .copy)
        try require(tableOwner.tableView?(tab.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on) == [],
            "Seafile accepted a Move-only drop")
        browser.operationNamePrompt = { _, initial in initial }
        try require(tableOwner.tableView?(tab.table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
            && tableOwner.tableView?(tab.table, acceptDrop: copy, row: -1, dropOperation: .on) == true,
            "Seafile did not admit the generated Copy drop")
        try await wait("Seafile keeps both copies") {
            !tab.isLoading && tab.page?.items.map(\.name) == ["Readme.txt", copyName]
                && tab.notice?.contains(copyName) == true
        }
        let retained = await Task.detached { OperationAccessFixtureIO.readRegular(input, maximum: 1024) }.value
        try require(await submissions.names == [copyName] && retained == body
            && tableOwner.tableView?(tab.table, acceptDrop: copy, row: -1, dropOperation: .on) == false,
            "Seafile submitted more than one copy or changed the original local file")
        let groupFiles = groupNames.map { root.appendingPathComponent("source").appendingPathComponent($0) }
        try await Task.detached { for file in groupFiles { try body.write(to: file, options: .withoutOverwriting) } }.value
        try require(BrowserClipboard.write(nil, urls: groupFiles, to: board), "Could not offer the generated Seafile group")
        browser.operationNamePrompt = { _, _ in nil }
        browser.pasteFileURLs(nil)
        try await wait("Cancel a Seafile group review") { !tab.isLoading }
        try require(await submissions.names == [copyName], "Cancelling a Seafile group sent an upload")
        browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "Approved" : nil }
        browser.pasteFileURLs(nil)
        try await wait("Seafile group footer progress") {
            tab.transferProgress == .init(completed: 0, total: 2)
                && !browser.statusContextProgress.isHidden && browser.statusContextButton.title == "Stop"
        }
        await groupRelease.release()
        try await wait("Seafile group publication") {
            !tab.isLoading && tab.notice == "Verified 2 of 2 uploads."
                && groupNames.allSatisfy { name in tab.page?.items.contains(where: { $0.name == name }) == true }
        }
        let groupIntact = try await Task.detached { try groupFiles.allSatisfy { try Data(contentsOf: $0) == body } }.value
        try require(groupIntact && browser.statusContextProgress.isHidden,
            "Seafile group uploads altered the local originals or left a progress bar")
        let newFolder = #selector(BrowserViewController.createFolder(_:)), newFile = #selector(BrowserViewController.createTextFile(_:))
        guard let folderCommand = BrowserMenus.commandItem(newFolder, in: BrowserMenus.menu(.file, target: browser)),
              let fileCommand = BrowserMenus.commandItem(newFile, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.invalid }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(folderCommand) && NSApp.sendAction(newFolder, to: browser, from: folderCommand),
            "The Seafile writable root omitted the ordinary New Folder command")
        try await wait("Cancel a Seafile folder") { !tab.isLoading }
        try require(await creations.names.isEmpty, "Cancelling a Seafile folder sent a write")
        browser.operationNamePrompt = { title, _ in title == "New Seafile Folder" ? emptyFolder : emptyFile }
        try require(NSApp.sendAction(newFolder, to: browser, from: folderCommand), "Could not submit the generated Seafile folder")
        try await wait("Checked empty Seafile folder") {
            !tab.isLoading && tab.page?.items.contains(where: { $0.name == emptyFolder && $0.isFolder }) == true
        }
        try require(browser.validateMenuItem(fileCommand) && NSApp.sendAction(newFile, to: browser, from: fileCommand),
            "The Seafile writable root omitted the ordinary New Text File command")
        try await wait("Checked empty Seafile file") {
            !tab.isLoading && tab.page?.items.contains(where: { $0.name == emptyFile && $0.byteCount == 0 }) == true
        }
        try require(await creations.names == [emptyFolder, emptyFile], "The Seafile new-item route repeated a write")
        try require(BrowserClipboard.write(nil, urls: [input], to: board), "Seafile lost its local clipboard")
        browser.operationNamePrompt = { _, _ in "Unconfirmed.txt" }
        browser.pasteFileURLs(nil)
        try await wait("Seafile unknown upload outcome") {
            !tab.isLoading && tab.hasUploadActivity && browser.statusContextButton.title == "Review…"
        }
        let invalidStore = root.appendingPathComponent("invalid-seafile-activity-directory")
        try await Task.detached { try Data([0]).write(to: invalidStore, options: .withoutOverwriting) }.value
        tab.uploadHistoryForVerification = SeafileUploadHistory(stateDirectory: invalidStore)
        try await wait("Seafile Activity unavailable") {
            tab.activityUnavailable && tab.hasUploadActivity && browser.statusContextButton.title == "Check Again"
        }
        tab.uploadHistoryForVerification = history
        try await wait("Seafile Activity available again") {
            !tab.activityUnavailable && tab.hasUploadActivity && browser.statusContextButton.title == "Review…"
        }
        browser.selectTab(local)
        let openCloudChoice = try await browser.verifyCloudConnectionChooser(to: root.appendingPathComponent("connected-cloud-storage.png"))
        try require(openCloudChoice && browser.verifyOpenCloudChoice(.seafile(initial.folder)) && browser.activeID == tabID,
            "Cloud Storage did not reopen the exact connected Seafile tab")
        browser.selectTab(local)
        try require(browser.activeID == local && browser.focusCloudStorageLocation(.seafile(initial.folder))
            && browser.activeID == tabID, "Locations did not preserve the existing Seafile tab")
        try await wait("Seafile Locations preserves child") { tab.page?.folder.name == "Library" && !tab.isLoading }
        try await verifySeafileDraftPublication(in: browser, tab: tab, catalog: initial.folder,
            originalBytes: body, edited: editedDraft, name: draftName, submissions: submissions)
        try require(await descendantNames.record(searchable), "The generated Seafile child was already present")
        tab.refresh()
        try await wait("Refresh the Seafile search scope") { tab.page?.folder.name == "Library" && !tab.isLoading }
        try await verifySeafileCachedDraftInChild(in: browser, tab: tab, session: session, root: root, child: emptyFolder,
            name: nestedDraftName, edited: editedDraft, writes: nestedDraftWrites)
        try await verifySeafileNameSearch(in: browser, tab: tab, listingReads: listReads)
        browser.goUp(nil)
        try await wait("Seafile Up") {
            tab.page?.folder.isRoot == true && !tab.isLoading && tab.hasUploadActivity && browser.statusContextButton.title == "Review…"
        }
        try require(await submissions.names == [copyName] + groupNames + ["Unconfirmed.txt", draftName],
            "Checking Seafile Upload Activity submitted another copy")
        let captured = try WorkspaceSession.capture(browser.tabs, activeID: tabID)
        try require(captured.tabs.count == browser.tabs.count - 1,
            "A live Seafile route escaped into workspace restore data")
        let tabsBeforeReconnect = browser.tabs.count
        ApplicationSeafile.shared.disconnect(tab)
        try require(!tab.isConnected && tab.page == nil && tab.table.numberOfRows == 0
            && browser.statusContextButton.title == "Reconnect…", "Seafile exposed stale rows or had no reconnect action")
        guard let heldVisit = SeafileReconnectVisit(from: browser) else { throw Failure.invalid }
        let reconnectPanel = try await ApplicationSeafile.shared.verifySignInSurface(settings: browser.settings,
            capture: root.appendingPathComponent("seafile-reconnect.png"), replacing: heldVisit)
        try require(reconnectPanel, "Seafile didn’t offer a native reconnect form with the original server")
        let next = SeafileSession(allowingServerChanges: false, generatedRequest: transport)
        let nextPage = try await next.connect(to: server, username: "generated@seafile.example",
            password: "generated-password", matching: heldVisit.identity)
        browser.selectTab(local)
        try require(!ApplicationSeafile.shared.installGenerated(next, page: nextPage, in: browser, replacing: heldVisit),
            "Seafile reconnected in another tab")
        browser.selectTab(tabID)
        guard let currentVisit = SeafileReconnectVisit(from: browser) else { throw Failure.invalid }
        try require(ApplicationSeafile.shared.installGenerated(next, page: nextPage, in: browser, replacing: currentVisit)
            && browser.activeID == tabID && browser.tabs.count == tabsBeforeReconnect
            && browser.currentSeafileTab?.page?.folder == nextPage.folder && !browser.tabs[browser.activeIndex].canGoBack,
            "Seafile did not reopen the same account at its new root in the original tab")
        guard let cold = browser.currentSeafileTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        cold.uploadHistoryForVerification = history
        try await wait("Find the Seafile upload after a read-only reconnect") { cold.canReviewUploads && cold.hasUploadActivity }
        try require(!cold.canUploadFile && !cold.canCreateLibrary, "Checking Seafile Activity enabled writes")
        try await verifySeafileLibraryActivity(cold, in: browser, window: window, record: "Library / Unconfirmed.txt",
            status: "Seafile reported “Unconfirmed (1).txt”. Traverse couldn’t verify its current data.", showsClear: false)
        try require(await submissions.names == [copyName] + groupNames + ["Unconfirmed.txt", draftName],
            "Checking the acknowledged upload submitted another request")
        browser.closeTab(id: tabID)
        await ApplicationSeafile.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationSeafile.shared.hasManagedSession
            && !browser.hasOpenCloudChoiceForVerification(.seafile(initial.folder)),
            "Closing Seafile did not drain the managed session")
    }

    private static func verifySeafileTrash(in browser: BrowserViewController, tab: SeafileTabController, root: URL) async throws {
        let command = #selector(BrowserViewController.showSeafileLibraryTrash(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), let page = tab.page else { throw Failure.invalid }
        var received: SeafileTrashReport?
        tab.trashForVerification = { received = $0 }
        defer { tab.trashForVerification = nil }
        try require(browser.validateMenuItem(item) && tab.table.contextMenuProvider?()?.item(withTitle: "Library Trash…") != nil
            && NSApp.sendAction(command, to: browser, from: item), "The current library omitted its Trash command")
        try await wait("Review the Seafile library trash") { !tab.isLoading && received != nil }
        guard let received else { throw Failure.invalid }
        try require(received.items.map(\.name) == ["Retired.txt"] && received.items.map(\.originalFolder) == ["/Notes"]
            && !received.isIncomplete && tab.page?.id == page.id, "The Trash report changed the listed library")
        let alert = SeafileTabController.makeTrashAlert(received, in: page.folder)
        alert.layout()
        try require(alert.buttons.map(\.title) == ["Done"] && (alert.accessoryView as? CloudFileListingView)?.table.numberOfRows == 1,
            "The Seafile Trash display lost its read-only report")
        try await UIVerification.snapshot(alert.window, to: root.appendingPathComponent("seafile-library-trash.png"))
    }

    private static func verifySeafileTrashDownload(in browser: BrowserViewController, tab: SeafileTabController,
                                                    root: URL, bytes: Data, folder: Bool) async throws {
        let command = #selector(BrowserViewController.showSeafileLibraryTrash(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), let page = tab.page,
              let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let prior = browser.recoverableFileOperations
        let history = root.appendingPathComponent("seafile-trash-download-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = engine
        let destination = root.appendingPathComponent(folder ? "source/Seafile Trash Folder" : "source/Seafile Trash Copy.txt")
        tab.trashDownloadDestinationForVerification = { destination }
        defer {
            browser.recoverableFileOperations = prior
            tab.trashDownloadDestinationForVerification = nil
        }
        func review() async throws -> NSView {
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item), "Open Seafile Library Trash")
            try await wait("Show the generated Trash review") { window.attachedSheet?.contentView.map { find("Done", in: $0) != nil } == true }
            guard let view = window.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        let cancelled = try await review()
        guard let close = find("Done", in: cancelled), let disabled = find("Download a Copy…", in: cancelled) else { throw Failure.missingButton }
        try require(!disabled.isEnabled, "Seafile Trash required a selected row")
        close.performClick(nil)
        try await wait("Close Seafile Trash without downloading") { !tab.isLoading }
        try require(!FileManager.default.fileExists(atPath: destination.path), "Closing Trash wrote a file")
        let selected = try await review()
        guard let listing = UIVerification.viewTree(from: selected).first(where: { $0 is CloudFileListingView }) as? CloudFileListingView,
              let copy = find("Download a Copy…", in: selected) else { throw Failure.missingButton }
        listing.selectSourceIndex(0)
        try require(copy.isEnabled, "The checked deleted item could not download")
        copy.performClick(nil)
        try await wait("Complete the generated Trash download") { !tab.isLoading && window.attachedSheet == nil }
        try require(tab.notice == "Downloaded a copy from Seafile Trash.",
            "The Seafile Trash copy did not complete (\(tab.notice ?? "no status"))")
        let member = folder ? destination.appendingPathComponent("Retired.txt") : destination
        let checkedBytes = try Data(contentsOf: member)
        let mark = try member.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        try require(tab.page?.id == page.id && checkedBytes == bytes && mark != nil,
            "The Trash download lost its bytes, origin page, or public protection")
        if folder {
            let empty = try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("Empty").path)
            try require(empty.isEmpty, "The checked Trash copy lost its empty child folder")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path),
            "Undo could not remove the local Trash copy")
    }

    private static func verifySeafileTrashCopy(in browser: BrowserViewController, tab: SeafileTabController,
        named name: String) async throws {
        let command = #selector(BrowserViewController.showSeafileLibraryTrash(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.go, target: browser)),
              let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let oldPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = oldPrompt }
        var namesRequested = 0
        for cancel in [true, false] {
            browser.operationNamePrompt = { title, _ in
                guard title == "Copy from Seafile Trash" else { return nil }
                namesRequested += 1
                return cancel ? nil : name
            }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
                "Open Seafile Library Trash from the checked folder")
            try await wait("Present Copy to This Folder") {
                window.attachedSheet?.contentView.map { find("Copy to This Folder…", in: $0) != nil } == true
            }
            guard let view = window.attachedSheet?.contentView, let copy = find("Copy to This Folder…", in: view),
                  let rows = UIVerification.viewTree(from: view).first(where: { $0 is CloudFileListingView }) as? CloudFileListingView
            else { throw Failure.missingButton }
            try require(!copy.isEnabled, "Unselected Trash row must not admit a copy")
            rows.selectSourceIndex(0)
            try require(copy.isEnabled, "Eligible deleted row did not offer a new copy")
            copy.performClick(nil)
            try await wait("Finish the selected Seafile Trash copy action") { window.attachedSheet == nil && !tab.isLoading }
            try require(tab.page?.items.contains(where: { $0.name == name }) == !cancel,
                "Submitted only the reviewed copy, after the naming prompt")
        }
        try require(namesRequested == 2 && tab.notice == "Copied the deleted item as “\(name)” in Seafile.",
            "The copy kept the same folder and reported the verified new file")
    }

    private static func verifySeafileTrashFormerFolder(in browser: BrowserViewController, tab: SeafileTabController,
        sourceTab: UUID) async throws {
        let command = #selector(BrowserViewController.showSeafileLibraryTrash(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), let page = tab.page,
              let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        browser.focusBrowserContent()
        try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item), "Open Seafile Library Trash")
        try await wait("Show Open Former Folder in the generated Trash review") {
            window.attachedSheet?.contentView.map { find("Open Former Folder", in: $0) != nil } == true
        }
        guard let view = window.attachedSheet?.contentView, let open = find("Open Former Folder", in: view),
              let list = UIVerification.viewTree(from: view).first(where: { $0 is CloudFileListingView }) as? CloudFileListingView
        else { throw Failure.missingButton }
        try require(!open.isEnabled && find("Download a Copy…", in: view) == nil, "Trash did not require the checked row")
        list.selectSourceIndex(0)
        try require(open.isEnabled, "The current folder at the old path could not be opened")
        open.performClick(nil)
        try await wait("Open the former Seafile folder in a new tab") { browser.activeID != sourceTab && !tab.isLoading }
        guard let opened = browser.currentSeafileTab?.page else { throw Failure.invalid }
        try require(opened.folder.name == "Notes" && !opened.canUploadNewFile
            && browser.breadcrumbLocations.map(\.displayName) == ["Seafile", "Library", "Notes"]
            && tab.page?.id == page.id, "The former folder was not independently opened with its checked route")
        browser.closeTab(id: browser.activeID)
    }

    private static func verifySeafileDraftPublication(in browser: BrowserViewController, tab: SeafileTabController,
        catalog: SeafileLocation, originalBytes: Data, edited: Data, name: String, submissions: GeneratedWebDAVFolderCreates) async throws {
        guard let page = tab.page, let original = page.items.first(where: { $0.name == "Readme.txt" }),
              let priorRead = tab.draftOriginalReader(original, in: page.folder) else { throw Failure.invalid }
        let origin = SeafileDraftOrigin(tab: tab, folder: page.folder, original: original, offersPublishing: true)
        let draft = origin.editorDraft
        let window = NativeTextEditorWindow(displayName: "Generated editor draft", installChrome: { _ in })
        defer { window.window?.close() }
        guard let publication = draft.publication else { throw Failure.invalid }
        window.configureConnectedDraft(.seafile, folderName: publication.folderName)
        try require(draft.original.isAvailable() && publication.isAvailable() && window.cloudDraftButton.title == "Publish to Seafile…",
            "The Seafile editor draft lost its native copy or original comparison")
        try require(try await draft.original.read().encoded == originalBytes, "Seafile compared a different original")
        let captured = try TextDocumentValue.original(edited)
        do {
            _ = try await tab.publishDraft(captured, named: name, of: original, in: catalog, confirming: { true })
            throw Failure.invalid
        } catch SeafileFailure.changed {}
        try require(await !submissions.contains(name), "The Seafile draft escaped its library")
        let outcome = try await tab.publishDraft(captured, named: name, of: original, in: page.folder, confirming: { true })
        try require(outcome == .created(name: name, localRecordRetained: false)
            && browser.status.stringValue.contains(name) && tab.page?.items.contains { $0.name == name } == true,
            "The Seafile draft was not verified as a separate file")
        do {
            _ = try await priorRead()
            throw Failure.invalid
        } catch SeafileFailure.changed {}
        try require(try await draft.original.read().encoded == originalBytes, "The editor copy changed the original Seafile file")
    }

    private static func verifySeafileCachedDraftInChild(in browser: BrowserViewController, tab: SeafileTabController,
        session: SeafileSession, root: URL, child: String, name: String, edited: Data, writes: GeneratedWebDAVFolderCreates) async throws {
        guard let page = tab.page, let original = page.items.first(where: { $0.name == "Readme.txt" })
        else { throw UIVerification.Failure(message: "The checked Seafile draft source is missing") }
        let draft = try await session.readTextForLocalDraft(original, in: page)
        let origin = SeafileDraftOrigin(tab: tab, folder: page.folder, original: original, cached: draft.source, offersPublishing: true)
        guard let publication = origin.editorDraft.publication else {
            throw UIVerification.Failure(message: "The checked Seafile draft lost its copy action")
        }
        func openChild() async throws -> SeafileTabController.CachedDraftDestination {
            guard let index = tab.page?.items.firstIndex(where: { $0.isFolder && $0.name == child })
            else { throw UIVerification.Failure(message: "The checked Seafile receiving folder is missing") }
            browser.focusBrowserContent()
            tab.listing.selectSourceIndex(index)
            browser.openSelection(nil)
            try await wait("Open the receiving Seafile folder") { !tab.isLoading && tab.page?.folder.name == child }
            guard let target = tab.cachedDraftDestination(for: draft.source) else {
                throw UIVerification.Failure(message: "The current Seafile child did not accept the cached draft")
            }
            return target
        }
        let previous = try await openChild()
        browser.goUp(nil)
        try await wait("Leave the original Seafile receiving visit") { !tab.isLoading && tab.page?.folder.name == "Library" }
        let destination = try await openChild()
        try require(publication.isAvailable() && destination.page.folder.name == child && destination.visit != previous.visit,
            "The draft did not adopt the checked receiving folder")
        let value = try TextDocumentValue.original(edited)
        do {
            _ = try await tab.publishCachedDraft(value, named: name, from: draft.source, into: previous) { true }
            throw Failure.invalid
        } catch SeafileFailure.changed {}
        do {
            _ = try await tab.publishCachedDraft(value, named: name, from: draft.source, into: destination) { false }
            throw Failure.invalid
        } catch SeafileFailure.changed {}
        try require(await writes.names.isEmpty, "A changed receiving visit or cancelled draft submitted a Seafile write")
        let outcome = try await tab.publishCachedDraft(value, named: name, from: draft.source, into: destination) { true }
        let publishedNames = await writes.names
        try require(outcome == .created(name: name, localRecordRetained: false) && publishedNames == [name],
            "The verified child publication did not submit exactly one copy")
        try require(tab.page?.items.contains(where: { $0.name == name }) == true
            && browser.status.stringValue.contains(name), "The receiving pane did not show the independently verified copy")
        let output = root.appendingPathComponent("Generated Provider Draft.txt")
        let local = try await Task.detached { try Data(contentsOf: output) }.value
        try require(local == draft.contents.encoded, "Cloud publication touched the independent local draft")
        browser.goUp(nil)
        try await wait("Return to the original Seafile folder") { !tab.isLoading && tab.page?.folder.name == "Library" }
        try require(tab.page?.items.contains(where: { $0.name == "Readme.txt" }) == true
            && tab.page?.items.contains(where: { $0.name == name }) == false,
            "Publishing a copy in the child changed the original folder")
    }

    private static func verifySeafileLink(in browser: BrowserViewController, tab: SeafileTabController,
                                          libraryID: String, bodyReads: GeneratedProviderBodyReads) async throws {
        let open = #selector(BrowserViewController.openSelectionInSeafile(_:))
        let copy = #selector(BrowserViewController.copySelectedSeafileLink(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let openItem = BrowserMenus.commandItem(open, in: fileMenu),
              let copyItem = BrowserMenus.commandItem(copy, in: fileMenu) else { throw Failure.missingButton }
        let board = NSPasteboard.withUniqueName(), previousBoard = browser.transferPasteboard
        let previousWriter = browser.clipboardWriter
        var opened: [URL] = []
        tab.browserLinkForVerification = { opened.append($0) }
        browser.transferPasteboard = board
        browser.clipboardWriter = { BrowserClipboard.publish($0, urls: $1, to: board) }
        defer {
            tab.browserLinkForVerification = nil
            browser.transferPasteboard = previousBoard
            browser.clipboardWriter = previousWriter
            board.releaseGlobally()
        }
        let before = await bodyReads.count
        let exact = "https://seafile.example/lib/\(libraryID)/file/Readme.txt"
        try require(browser.validateMenuItem(openItem) && browser.validateMenuItem(copyItem)
            && tab.table.contextMenuProvider?()?.item(withTitle: "Copy Seafile Link") != nil
            && NSApp.sendAction(open, to: browser, from: openItem), "Seafile did not offer the checked link for this file")
        try await wait("Checked Seafile link") { !tab.isLoading && opened.count == 1 }
        try require(opened.first?.absoluteString == exact && NSApp.sendAction(copy, to: browser, from: copyItem),
            "Seafile did not deliver the checked browser address")
        try await wait("Copy checked Seafile link") { !tab.isLoading }
        try require(board.string(forType: .string) == exact, "Seafile copied an address other than the checked file link")
        try require(NSApp.sendAction(copy, to: browser, from: copyItem), "Could not start the changed clipboard case")
        board.clearContents()
        guard board.setString("newer clipboard", forType: .string) else { throw Failure.invalid }
        try await wait("Changed Seafile clipboard") { !tab.isLoading }
        let after = await bodyReads.count
        try require(board.string(forType: .string) == "newer clipboard" && after == before,
            "The checked Seafile link requested the file body or replaced a newer clipboard value")
    }

    private static func verifySeafileNameSearch(in browser: BrowserViewController, tab: SeafileTabController,
                                                listingReads: GeneratedProviderBodyReads) async throws {
        let command = #selector(BrowserViewController.findNamesInSeafile(_:))
        let item = BrowserMenus.menu(.go, target: browser).item(withTitle: "Find by Name in Seafile…")
        try require(item?.action == command && browser.commandEnabled(command), "Seafile did not expose filename search")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let before = await listingReads.count
        browser.operationNamePrompt = { _, _ in nil }
        browser.findNamesInSeafile(nil)
        try await wait("Seafile name search Cancel") { !tab.isLoading }
        try require(await listingReads.count == before, "Cancelling Seafile filename search read directory metadata")
        browser.operationNamePrompt = { _, _ in "resume" }
        browser.findNamesInSeafile(nil)
        try await wait("Seafile filename results") { tab.page?.folder.nameSearch == "resume" && !tab.isLoading }
        try require(tab.page?.items.map(\.name) == ["Nested Résumé.txt"] && tab.page?.items.first?.containingPath == "Library / Work"
            && browser.statusContextButton.title == "Back to Folder", "Seafile did not show the checked descendant result")
        tab.listing.selectSourceIndex(0)
        try require(tab.table.contextMenuProvider?()?.item(withTitle: "Show in Folder") != nil
            && !tab.canShowProperties && !tab.canEditLocalCopy && !tab.canDownload && !tab.canUploadFile
            && !tab.canOpenBrowserLink,
            "A Seafile search result gained ordinary file operations")
        browser.openSelection(nil)
        try await wait("Reveal the checked Seafile descendant") {
            tab.page?.folder.name == "Work" && !tab.isLoading && tab.table.numberOfSelectedRows == 1
        }
        try require(tab.canDownload && tab.listing.selectedSourceIndex == 0, "Seafile did not select the item in its checked folder")
        browser.goBack(nil)
        try await wait("Back to Seafile search") { tab.page?.folder.nameSearch == "resume" && !tab.isLoading }
        browser.goUp(nil)
        try await wait("Back to the searched Seafile folder") { tab.page?.folder.name == "Library" && !tab.isLoading }
    }

    private static func verifySeafileVersionDraft(in browser: BrowserViewController, tab: SeafileTabController, root: URL,
        session: SeafileSession, prior: Data, current: Data, edited: Data, destinationName: String,
        reads: GeneratedProviderBodyReads, submissions: GeneratedWebDAVFolderCreates) async throws {
        guard let page = tab.page, let item = page.items.first else { throw Failure.invalid }
        let previous = browser.recoverableFileOperations
        let state = root.appendingPathComponent("state", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        let editors = ApplicationLocalTextEditors.shared
        let output = root.appendingPathComponent("Seafile Earlier Draft.txt")
        var chooserCount = 0, optionDefaultedOff = false
        editors.previewCopyDestinationForVerification = { _, _ in
            chooserCount += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            tab.versionChoiceForVerification = nil
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previous
        }
        tab.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.showSeafileVersionHistory(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(menu) else { throw Failure.missingButton }
        tab.versionChoiceForVerification = { _, view in
            if let option = find("Open as an editable local draft", in: view), option.isEnabled && option.state == .off {
                optionDefaultedOff = true
            }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: menu), "Open Seafile Version History")
        try await wait("Cancel without reading the version") { !tab.isLoading }
        let readsBefore = await reads.count, submittedBefore = await submissions.names
        try require(optionDefaultedOff && chooserCount == 0 && readsBefore == 0 && submittedBefore.isEmpty
            && browser.statusContextMetrics.stringValue.hasPrefix("1 earlier version shown"),
            "Cancel or the default draft option accessed text or created a copy")
        tab.table.deselectAll(nil)
        try require(browser.statusContextMetrics.isHidden, "Seafile version count survived deselection")
        tab.listing.selectSourceIndex(0)
        tab.versionChoiceForVerification = { report, _ in
            report.versions.first.map { .init(id: $0.id, opensEditableDraft: true) }
        }
        try require(NSApp.sendAction(action, to: browser, from: menu), "Choose an earlier version as an editable draft")
        try await wait("Write a checked local Seafile version draft") { !tab.isLoading }
        let afterLocal = await (reads.count, submissions.names)
        try require(FileManager.default.fileExists(atPath: output.path),
            "The local version draft did not publish after \(afterLocal.0) reads and \(chooserCount) choices. \(tab.notice ?? "No status.")")
        let bytes = try await Task.detached { try Data(contentsOf: output) }.value
        try require(chooserCount == 1 && bytes == prior && afterLocal.0 == 1 && afterLocal.1.isEmpty
            && tab.page?.id == page.id && tab.notice?.contains("Saved a local copy.") == true,
            "The editable version did not save just the earlier bytes locally")
        let report = try await session.versionHistory(for: item, in: page)
        guard let version = report.versions.first else { throw Failure.invalid }
        let draft = try await session.readVersionForLocalDraft(version.id, from: report, in: page)
        let binding = SeafileDraftOrigin(tab: tab, folder: page.folder, original: item, earlier: draft.source,
            offersPublishing: true).editorDraft
        let comparison = try await binding.original.read()
        try require(binding.originalSave == nil && binding.publication?.isAvailable() == true && comparison.encoded == current,
            "The earlier draft did not keep its copy-only origin and current-file comparison")
        let outcome = try await tab.publishDraft(TextDocumentValue.original(edited), named: destinationName, of: item,
            in: page.folder, earlier: draft.source) { true }
        let writes = await submissions.names
        try require(outcome == .created(name: destinationName, localRecordRetained: false)
            && writes == [destinationName] && tab.page?.items.first(where: { $0.name == item.name })?.matchesDraftOriginal(item) == true,
            "Publishing the draft did not create exactly one checked new item alongside the current original")
    }
}
#endif
