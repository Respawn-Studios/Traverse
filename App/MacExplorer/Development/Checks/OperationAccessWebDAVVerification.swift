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
    static func verifyNextcloudFolderUpload(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data("Generated folder with nested subfolders.\n".utf8)
        let source = root.appendingPathComponent("source/Selected Batch", isDirectory: true)
        let fileNames = ["A.txt", "B.txt", "Docs/Parts/C.txt"]
        try await Task.detached {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            for name in ["Docs", "Docs/Parts", "Empty"] {
                try FileManager.default.createDirectory(at: source.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: false)
            }
            for file in fileNames { try bytes.write(to: source.appendingPathComponent(file), options: .withoutOverwriting) }
        }.value
        let wire = GeneratedNextcloudFileCopies(contents: bytes)
        func connection() -> WebDAVSession {
            .init(serverChanges: .previewCheckedChanges, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        }
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let session = connection()
        let page = try await session.connect(to: server) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Could not open the Nextcloud upload destination")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let profile = root.appendingPathComponent("nextcloud-folder-upload-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: profile).prepare()
        let folders = WebDAVFolderHistory(stateDirectory: profile), copies = WebDAVFileCopyHistory(stateDirectory: profile)
        owner.folderHistoryForVerification = folders
        owner.fileCopyHistoryForVerification = copies
        owner.uploadFolderForVerification = source
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadWebDAVFolder(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command) else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Folder upload command did not dispatch")
        try await wait("Cancel the reviewed upload") { !owner.isLoading }
        let initialGroups = await wire.createdGroups, initialWrites = await wire.groupWrites
        try require(initialGroups.isEmpty && initialWrites.isEmpty, "Cancelled upload created an item")

        browser.operationNamePrompt = { title, name in title == "Upload Folder to Nextcloud" && name == "Selected Batch" ? "Complete" : nil }
        try await verifyReviewedLocalFolderDrop(source, into: browser, listing: owner.listing) {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Complete"] && owner.actionStatus == "Uploaded the folder to Nextcloud."
        }
        browser.operationNamePrompt = { _, _ in "Interrupted" }
        try require(NSApp.sendAction(action, to: browser, from: command), "The interrupted folder upload did not start")
        try await wait("Retain the submitted child in Copy Activity") {
            !owner.isLoading && owner.hasCopyActivity && owner.page?.items.map(\.name) == ["Complete", "Interrupted"]
        }
        browser.operationNamePrompt = { _, _ in "FolderReview" }
        try require(NSApp.sendAction(action, to: browser, from: command), "The unconfirmed subfolder did not start")
        try await wait("Retain an unconfirmed subfolder in Folder Activity") {
            !owner.isLoading && owner.hasFolderActivity && owner.actionStatus?.contains("in Folder Activity") == true
        }
        let requests = await wire.createdGroups, writes = await wire.groupWrites
        try require(requests == ["Complete", "Complete/Docs", "Complete/Docs/Parts", "Complete/Empty", "Interrupted", "Interrupted/Docs",
                                 "Interrupted/Docs/Parts", "FolderReview", "FolderReview/Docs"]
            && writes == ["Complete/A.txt", "Complete/B.txt", "Complete/Docs/Parts/C.txt", "Interrupted/A.txt", "Interrupted/B.txt",
                          "Interrupted/Docs/Parts/C.txt", "FolderReview/A.txt", "FolderReview/B.txt"],
            "A refused or later child was sent unexpectedly")
        try require(fileNames.allSatisfy { OperationAccessFixtureIO.readRegular(source.appendingPathComponent($0), maximum: 128) == bytes },
            "The local folder upload modified its sources")
        let cold = connection()
        let reopened = try await cold.connect(to: server) { _ in true }
        let pending = try await cold.pendingFileCopies(in: reopened, history: copies)
        guard let record = pending.first, pending.count == 1, record.displayName == "Interrupted / Docs / Parts / C.txt",
              let child = reopened.items.first(where: { $0.name == "Interrupted" })?.folder else { throw Failure.invalid }
        try require(try await cold.checkFileCopy(record, in: reopened, history: copies) == .parentNotOpen,
            "Parent Activity tried to verify a different folder")
        let intermediate = try await cold.list(child)
        try require(try await cold.pendingFileCopies(in: intermediate, history: copies).map(\.id) == [record.id],
            "The nested copy was invisible from its ancestor")
        guard let actual = intermediate.items.first(where: { $0.name == "Docs" })?.folder else { throw Failure.invalid }
        let firstLevel = try await cold.list(actual)
        guard let produced = firstLevel.items.first(where: { $0.name == "Parts" })?.folder else { throw Failure.invalid }
        let destination = try await cold.list(produced)
        try require(try await cold.checkFileCopy(record, in: destination, history: copies) == .matchingBytes,
            "Cold review could not confirm the exact unacknowledged child")
        guard let folderReview = reopened.items.first(where: { $0.name == "FolderReview" })?.folder else { throw Failure.invalid }
        let reviewParent = try await cold.list(folderReview)
        let pendingFolders = try await cold.pendingFolderReviews(in: reviewParent, history: folders)
        guard let review = pendingFolders.first, pendingFolders.count == 1, review.displayName == "FolderReview / Docs"
        else { throw Failure.invalid }
        try require(try await cold.verifyFolderReview(review, in: reviewParent, history: folders) == .folderVisible,
            "Cold review did not report the exact unconfirmed subfolder")
        let checkedWrites = await wire.groupWrites, checkedFolders = await wire.createdGroups
        try require(checkedWrites == writes && checkedFolders == requests, "Readback repeated a submitted request")
        await cold.disconnect()
    }

    static func verifyNextcloudLargeDownload(in browser: BrowserViewController, root: URL,
                                                    provider: WebDAVProvider = .nextcloud, grouped: Bool = false) async throws {
        let length = (grouped || provider != .nextcloud ? 16 : 64) << 20
        let bytes = Data(repeating: 0x5e, count: length + 257)
        let name = "Stream.bin", note = "Small.txt", small = Data("Small selected file.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: bytes, initialFiles: grouped ? [name: bytes, note: small] : [name: bytes],
            classicPermissions: provider == .ownCloudServer)
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if provider == .ownCloudServer {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else {
            try await session.connect(to: server) { _ in true }
        }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "The large download did not open its checked page")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        if grouped {
            owner.table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
            let beforeStaging = await wire.bodyReads
            try require(owner.table.numberOfSelectedRows == 2 && !owner.canDownload && beforeStaging == 0,
                "The larger selected group was admitted before private staging")
            let state = root.appendingPathComponent("private-webdav-download", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.downloadStagingForVerification = state
            try require(owner.canDownload
                && owner.table.contextMenuProvider?()?.item(withTitle: "Download Selected Files…") != nil,
                "The verified group lacked the download command")
            try await verifyProviderCopyToLocalPane(in: browser, root: root, name: name, contents: bytes,
                additional: [(note, small)], readCount: { await wire.bodyReads }) { !owner.isLoading }
            let holding = state.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
            let staging = try FileManager.default.contentsOfDirectory(atPath: holding.path).sorted()
            try require(await wire.bodyReads == 2 && staging == [".record-lock", ".traverse-nextcloud-download-v1"],
                "The larger selection repeated a file or left a named stage")
            return
        }
        try await verifyLargeWebDAVDownload(in: browser, owner: owner, root: root, bytes: bytes,
            readCount: { await wire.bodyReads })
    }

    static func verifyLargeWebDAVFolder(in browser: BrowserViewController, root: URL, provider: WebDAVProvider) async throws {
        let fields: [String: Data] = ["A.txt": Data(repeating: 0x5a, count: (9 << 20) + 19),
                                     "B.txt": Data(repeating: 0x62, count: 8 << 20), "C.txt": Data()]
        let wire = GeneratedNextcloudFileCopies(contents: Data(), initialFolders: ["Complete": fields, "Complete/Empty": [:]],
            classicPermissions: provider == .ownCloudServer, standardDAV: provider == .standard)
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if provider == .ownCloudServer {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else if provider == .standard {
            try await session.connectStandard(to: server, username: "generated-login", appCredential: "generated-app-password")
        } else { try await session.connect(to: server) { _ in true } }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open checked folder-download fixture")
        guard let owner = browser.currentWebDAVTab, let row = page.items.firstIndex(where: { $0.name == "Complete" }) else { throw Failure.invalid }
        let previous = browser.recoverableFileOperations
        let journal = root.appendingPathComponent("large-folder-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal, activity: ApplicationFileActivity.beginOperation,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = previous }
        owner.listing.selectSourceIndex(row)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.downloadWebDAVFolderSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item) else { throw Failure.missingButton }
        let state = root.appendingPathComponent("large-folder-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let destination = root.appendingPathComponent("Downloaded Folder", isDirectory: true)
        var choices = 0
        owner.folderDownloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Check a large folder before staging is available")
        try await wait("Refuse a large folder without staging") { !owner.isLoading }
        let beforeStaging = await wire.bodyReads
        try require(choices == 0 && beforeStaging == 0 && owner.actionStatus == WebDAVFailure.downloadStagingUnavailable.userMessage,
            "The large folder bypassed or obscured its private staging requirement")
        owner.downloadStagingForVerification = state
        try require(NSApp.sendAction(action, to: browser, from: item), "Cancel the large checked folder")
        try await wait("Cancel after folder inventory") { choices == 1 && !owner.isLoading }
        try require(await wire.bodyReads == 0, "Cancelling a large folder accessed its file data")

        await wire.changeDownloadFolderAfterBody(true)
        owner.folderDownloadDestinationForVerification = { choices += 1; return destination }
        try require(NSApp.sendAction(action, to: browser, from: item), "Check a late membership change")
        try await wait("Refuse the changed folder after its staged reads") { choices == 2 && !owner.isLoading }
        let label = provider == .nextcloud ? "nextcloud" : "webdav"
        let holding = state.appendingPathComponent(label + "-download-staging", isDirectory: true)
        let infrastructure = [".record-lock", ".traverse-\(label)-download-v1"]
        try require(await wire.bodyReads == fields.count, "The membership fixture did not reach the staged reads")
        let names = try FileManager.default.contentsOfDirectory(atPath: holding.path).sorted()
        try require(!FileManager.default.fileExists(atPath: destination.path) && names == infrastructure,
            "The changed folder published or retained a named staging file")
        let earlyRecords = try await engine.inspectExistingHistory().records
        try require(earlyRecords.isEmpty, "The stale transfer entered publication history")

        await wire.changeDownloadFolderAfterBody(false)
        try require(NSApp.sendAction(action, to: browser, from: item), "Download the stable folder into a fresh name")
        try await wait("Publish the verified large folder") { choices == 3 && !owner.isLoading && owner.actionStatus == "Folder downloaded." }
        let actual = await Task.detached {
            fields.allSatisfy { name, bytes in
                let output = destination.appendingPathComponent(name)
                if bytes.isEmpty {
                    let values = try? output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    return values?.isRegularFile == true && values?.isSymbolicLink == false && values?.fileSize == 0
                }
                return OperationAccessFixtureIO.readRegular(output, maximum: bytes.count) == bytes
            }
        }.value
        try require(await wire.bodyReads == 2 * fields.count && actual && owner.page?.id == page.id,
            "The streamed folder repeated a read, changed its visit, or published different bytes")
        for url in [destination, destination.appendingPathComponent("Empty", isDirectory: true)] + fields.keys.map({ destination.appendingPathComponent($0) }) {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                "A published folder member missed its public mark")
        }
        try require(try FileManager.default.contentsOfDirectory(atPath: holding.path).sorted() == infrastructure,
            "The successful folder download left a named private payload")
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard let record = records.first, records.count == 1, record.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path),
            "Cold Undo did not remove the streamed folder copy")
    }

    static func verifyWebDAVFolderPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let bytes = Data("Generated folder pane copy.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: Data(), initialFolders: ["Complete": ["A.txt": bytes], "Complete/Empty": [:]],
            standardDAV: true)
        let session = WebDAVSession(generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test/")
        let page = try await session.connectStandard(to: server, username: "generated-login", appCredential: "generated-app-password")
        let history = root.appendingPathComponent("webdav-pane-folder-history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let oldEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = operations
        defer { browser.recoverableFileOperations = oldEngine }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open the folder copy fixture")
        guard let owner = browser.currentWebDAVTab, let row = page.items.firstIndex(where: { $0.name == "Complete" }) else { throw Failure.invalid }
        let occupied = root.appendingPathComponent("Occupied", isDirectory: true)
        let vacant = root.appendingPathComponent("Vacant", isDirectory: true)
        let oldParent = root.appendingPathComponent("Previous Parent", isDirectory: true)
        let sentinel = occupied.appendingPathComponent("Complete/Keep.txt"), output = vacant.appendingPathComponent("Complete", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vacant, withIntermediateDirectories: false)
        try Data("Keep existing local content.\n".utf8).write(to: sentinel, options: .withoutOverwriting)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(occupied)), "Open the local receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.recoverableFileOperations = operations
        try await wait("List the occupied local receiver") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser, focus: false)
        owner.listing.selectSourceIndex(row)
        let command = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && item.title == "Copy Folder to Local Pane…"
            && owner.table.contextMenuProvider?()?.item(withTitle: "Copy Folder to Local Pane…") != nil,
            "The checked WebDAV folder did not offer its local-pane copy")
        func send() throws { try require(NSApp.sendAction(command, to: browser, from: item), "Dispatch the folder copy") }
        try send()
        try await wait("Refuse the occupied folder before asking for data") {
            !owner.isLoading && owner.actionStatus == FileOperationFailure.conflict.userMessage
        }
        try require(await wire.bodyReads == 0, "An occupied local name started a provider body read")
        peer.navigate(to: .directory(vacant))
        try await wait("List the vacant peer") { !peer.isLoading && peer.orderingTask == nil }

        func review() async throws -> NSView {
            try send()
            try await wait("Review the checked folder and its receiving pane") {
                find("Copy Folder", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the folder transfer") { !owner.isLoading }
        try require(await wire.bodyReads == 0 && !FileManager.default.fileExists(atPath: output.path),
            "Cancel reached file bytes or made a local folder")

        guard let stale = find("Copy Folder", in: try await review()) else { throw Failure.missingButton }
        try FileManager.default.moveItem(at: vacant, to: oldParent)
        try FileManager.default.createDirectory(at: vacant, withIntermediateDirectories: false)
        stale.performClick(nil)
        try await wait("Reject the replaced local parent") {
            !owner.isLoading && owner.actionStatus == FileOperationFailure.destinationChanged.userMessage
        }
        try require(await wire.bodyReads == 0 && !FileManager.default.fileExists(atPath: output.path),
            "A replacement folder acquired the earlier copy approval")

        workspace.activate(browser, focus: false)
        peer.dragDrop.permitsVerification = true
        peer.refresh(nil)
        try await wait("Prepare the checked WebDAV folder-drop destination") {
            peer.dragDrop.hasPreparedDestinationForVerification(vacant) && !peer.isLoading && peer.orderingTask == nil
        }
        try beginVerifiedCloudFolderDrop(from: owner.table, to: peer,
            marker: { owner.listing.fileDragWriter?(owner.table.selectedRow) },
            register: { owner.localFileDrag.beginForVerification(board: $0, sequence: $1) })
        try await wait("Review the checked WebDAV drop") {
            find("Copy Folder", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
        }
        guard let copy = find("Copy Folder", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView)
        else { throw Failure.missingButton }
        copy.performClick(nil)
        try await wait("Publish into the explicitly reviewed local pane") {
            !owner.isLoading && owner.actionStatus == "Copied the folder to the local pane."
        }
        let file = output.appendingPathComponent("A.txt"), empty = output.appendingPathComponent("Empty", isDirectory: true)
        let data = await Task.detached { OperationAccessFixtureIO.readRegular(file, maximum: bytes.count) }.value
        let marked = try [file, output, empty].allSatisfy { try $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false }
        try require(await wire.bodyReads == 1 && data == bytes && marked && owner.page?.id == page.id,
            "The folder copy changed its source visit or missed checked bytes and marks")
        await browser.recoveryInspectionTask?.value
        await peer.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let inspection = try await cold.inspectExistingHistory()
        try require(inspection.records.count == 1 && inspection.records.first?.canUndo == true,
            "The idle folder copy history has \(inspection.readiness) readiness and \(inspection.records.count) records")
        guard let record = inspection.records.first else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && OperationAccessFixtureIO.readRegular(sentinel, maximum: 64) == Data("Keep existing local content.\n".utf8),
            "Undo did not remove just the verified folder copy")
    }

    static func verifyCloudFolderPaneCopy(in browser: BrowserViewController, root: URL, history: URL,
        table: RemoteFileTableView, name: String, files: [(String, Data)], emptyFolders: [String] = [],
        selectionIsCurrent: () -> Bool, settled: () -> Bool, status: () -> String?, readCount: () async -> Int,
        beginDrop: ((BrowserViewController) throws -> Void)? = nil) async throws {
        guard let workspace = browser.workspace, let operations = browser.recoverableFileOperations else { throw Failure.invalid }
        let receiver = root.appendingPathComponent("Checked Receiver", isDirectory: true)
        let previous = root.appendingPathComponent("Replaced Receiver", isDirectory: true)
        try FileManager.default.createDirectory(at: receiver, withIntermediateDirectories: false)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(receiver)), "Open a local receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.recoverableFileOperations = operations
        try await wait("List the receiving pane") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser, focus: false)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)),
              let context = table.contextMenuProvider?()?.item(withTitle: "Copy Folder to Local Pane…"),
              let contextAction = context.action else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && item.title == context.title, "File and row commands agree on the selected folder")
        let output = receiver.appendingPathComponent(name, isDirectory: true)
        let before = await readCount()
        func review(_ sender: NSMenuItem, dropping: Bool = false) async throws -> NSView {
            if dropping, let beginDrop {
                workspace.activate(browser, focus: false)
                peer.dragDrop.permitsVerification = true
                peer.refresh(nil) // Observe the exact directory that replaced the refused target.
                try await wait("Prepare the checked folder-drop destination") {
                    peer.dragDrop.hasPreparedDestinationForVerification(receiver) && !peer.isLoading && peer.orderingTask == nil
                }
                try beginDrop(peer)
            } else {
                let action = sender === item ? command : contextAction
                let target: AnyObject? = sender === item ? browser : sender.target
                try require(NSApp.sendAction(action, to: target, from: sender), "Show the checked native folder review")
            }
            try await wait("Wait for the receiving-folder review") {
                find("Copy Folder", in: browser.viewIfLoaded?.window?.attachedSheet?.contentView) != nil
            }
            guard let sheet = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
            return sheet
        }
        guard let cancel = find("Cancel", in: try await review(item)) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel before reading provider bytes") { settled() }
        let afterCancel = await readCount()
        try require(afterCancel == before, "The cancelled copy requested provider bodies")
        guard let accept = find("Copy Folder", in: try await review(context)) else { throw Failure.missingButton }
        try FileManager.default.moveItem(at: receiver, to: previous)
        try FileManager.default.createDirectory(at: receiver, withIntermediateDirectories: false)
        accept.performClick(nil)
        try await wait("Decline the substituted receiving folder") { settled() }
        let afterReplacement = await readCount()
        try require(afterReplacement == before && !FileManager.default.fileExists(atPath: output.path),
            "The replacement folder inherited another object's review")
        guard let publish = find("Copy Folder", in: try await review(item, dropping: beginDrop != nil)) else { throw Failure.missingButton }
        publish.performClick(nil)
        try await wait("Publish the checked folder into the receiving pane") { settled() && status() == "Copied the folder to the local pane." }
        let actual = await Task.detached { files.map { OperationAccessFixtureIO.readRegular(output.appendingPathComponent($0.0), maximum: $0.1.count) } }.value
        let bodyCount = await readCount()
        try require(actual == files.map { Optional($0.1) } && bodyCount == before + files.count && selectionIsCurrent(),
            "The copied folder missed checked bytes or changed the source selection")
        for url in [output] + (files.map(\.0) + emptyFolders).map({ output.appendingPathComponent($0) }) {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                "The copied folder missed a local publication mark")
        }
        await browser.recoveryInspectionTask?.value
        await peer.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let inverted = await cold.undo(recordID: record.id)
        try require(inverted.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the verified folder copy")
    }

    static func beginVerifiedCloudFolderDrop(from table: RemoteFileTableView, to peer: BrowserViewController,
        marker: () -> (any NSPasteboardWriting)?, register: (NSPasteboard, Int) -> Bool) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sequence = 701
        guard let mark = marker(), board.writeObjects([mark]), register(board, sequence) else {
            throw UIVerification.Failure(message: "The checked folder did not offer an in-app Copy drag")
        }
        let drop = FixtureDraggingInfo(board: board, source: table, sequence: sequence, allowed: .copy)
        try require(peer.dragDrop.acceptDrop(drop, row: -1, operation: .on)
            && !peer.dragDrop.acceptDrop(drop, row: -1, operation: .on), "The folder drop was refused or replayable")
    }

    static func verifyLargeWebDAVDownload(in browser: BrowserViewController, owner: WebDAVTabController,
        root: URL, bytes: Data, readCount: () async -> Int, replacingRoot: ((Bool) async -> Void)? = nil) async throws {
        let provider = owner.root.provider
        let previous = browser.recoverableFileOperations
        let journal = root.appendingPathComponent("large-webdav-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: journal,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = previous }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.downloadWebDAVSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(!browser.validateMenuItem(command), "The larger item offered Download without private staging")
        let state = root.appendingPathComponent("private-webdav-download", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.downloadStagingForVerification = state
        var choices = 0
        owner.downloadDestinationForVerification = { choices += 1; return nil }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "The large download command was not available on the checked row")
        try await wait("Cancel the large download chooser") { !owner.isLoading && choices == 1 }
        try require(await readCount() == 0, "Cancel requested a large provider body")
        let destination = root.appendingPathComponent("source/Downloaded.bin")
        if let replacingRoot {
            await replacingRoot(true)
            owner.downloadDestinationForVerification = { destination }
            try require(NSApp.sendAction(action, to: browser, from: command), "The changed-root check did not dispatch")
            try await wait("Refuse download under a replaced Personal space root") { !owner.isLoading }
            try require(await readCount() == 0 && !FileManager.default.fileExists(atPath: destination.path),
                "The changed Personal space could still request or publish its body")
            await replacingRoot(false)
        }
        owner.downloadDestinationForVerification = { choices += 1; return destination }
        try require(NSApp.sendAction(action, to: browser, from: command), "The large download command did not dispatch")
        try await wait("Settle the large checked download") { !owner.isLoading && choices == 2 }
        try require(owner.actionStatus == "Downloaded from \(provider.name).",
            "The generated large download reported \(owner.actionStatus ?? "no transfer status").")
        let matches = await Task.detached { OperationAccessFixtureIO.matchesRegular(destination, bytes: bytes) }.value
        let label = provider == .nextcloud ? "nextcloud" : "webdav"
        let stores = state.appendingPathComponent(label + "-download-staging", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: stores.path).sorted()
        try require(await readCount() == 1, "The checked transfer requested the provider body more than once")
        try require(matches, "The published file differs from the checked provider body")
        try require(names == [".record-lock", ".traverse-\(label)-download-v1"], "The closed transfer retained a named stage")
        try require(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil,
            "The large download missed its ordinary public mark")
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory(limit: 4).records
        guard let record = records.first(where: { $0.locations.contains(destination) && $0.canUndo }) else {
            throw UIVerification.Failure(message: "The streamed copy was absent from the isolated journal")
        }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path),
            "Cold Undo did not remove the verified generated copy")
    }

    static func verifyNextcloudTrashCopy(in browser: BrowserViewController, root: URL, large: Bool) async throws {
        let contents = large ? Data(repeating: 0x45, count: (4 << 20) + 17) : Data("Generated recoverable Trash file.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents, removed: contents)
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let start = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: start, in: browser), "The Trash copy fixture did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let existing = browser.recoverableFileOperations
        let history = root.appendingPathComponent("nextcloud-trash-download-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = existing }
        owner.openTrash()
        try await wait("Nextcloud Trash") { owner.page?.folder.isTrash == true && !owner.isLoading }
        if !large {
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.openNextcloudTrashInBrowser(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)) else { throw Failure.missingButton }
            var addresses: [URL] = []
            owner.browserLinkForVerification = { addresses.append($0) }
            let requests = await wire.requests
            let route = "https://nextcloud-copy.example.test/index.php/apps/files/trashbin"
            try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
                && NSApp.sendAction(action, to: browser, from: item), "The current Trash page did not offer its browser handoff")
            try await wait("Open Nextcloud Trash in the browser") { !owner.isLoading && addresses.count == 1 }
            try require(await wire.requests == requests && addresses.first?.absoluteString == route,
                "The page handoff read the provider or returned an unexpected route")
            owner.listing.selectSourceIndex(0)
            guard let menu = owner.table.contextMenuProvider?(), let link = menu.item(withTitle: "Show in Nextcloud Trash"),
                  let action = link.action, owner.canShowInNextcloudTrash else { throw Failure.missingButton }
            try require(NSApp.sendAction(action, to: link.target, from: link), "The checked Trash row could not be shown in the browser")
            try await wait("Show the selected Nextcloud Trash file") { !owner.isLoading && addresses.count == 2 }
            try require(await wire.requests == requests + 1 && addresses.last?.absoluteString == route + "/51",
                "The Trash row handoff did not use one exact metadata read and a file ID")
            owner.browserLinkForVerification = nil
        }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.downloadNextcloudTrashCopy(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        let staging = root.appendingPathComponent("private-nextcloud-trash-download", isDirectory: true)
        if large {
            try require(owner.page?.items.first?.requiresTrashDownloadStaging == true && !browser.validateMenuItem(item),
                "The large Trash download was admitted without private staging")
            try await PrivateStateDirectory(directory: staging).prepare()
            owner.downloadStagingForVerification = staging
        }
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
            && !owner.canDownload && !owner.canEditLocalCopy && !owner.canRenameSelection,
            "The selected Trash entry obtained incorrect normal access")
        var choices = 0
        owner.downloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Trash copy did not dispatch")
        try await wait("Cancel saving a local copy from Trash") { !owner.isLoading && choices == 1 }
        try require(await wire.trashReads == 0, "Cancel downloaded the deleted file")
        let target = root.appendingPathComponent("Recovered from Trash.txt")
        owner.downloadDestinationForVerification = { choices += 1; return target }
        try require(NSApp.sendAction(action, to: browser, from: item), "Trash copy did not restart")
        try await wait("Saving the exact selected Trash file") {
            !owner.isLoading && choices == 2 && owner.actionStatus == "Saved a local copy from Nextcloud Trash."
        }
        let copy = OperationAccessFixtureIO.readRegular(target, maximum: contents.count)
        let marked = try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        try require(await wire.trashReads == 2 && copy == contents && marked && owner.page?.items.first?.name == "Deleted.txt",
            "The checked local copy changed the file or its Trash entry")
        if large {
            let spool = staging.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
            let remaining = try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted()
            try require(remaining == [".record-lock", ".traverse-nextcloud-download-v1"], "The verified copy retained a named stage")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: target.path),
            "Cold Undo did not remove the local copy")
        browser.closeTab(id: browser.activeID)
    }

    static func verifyNextcloudTrashFormerFolder(in browser: BrowserViewController, root: URL) async throws {
        let data = Data("Generated Nextcloud Trash file.\n".utf8), sentinel = Data("Unchanged existing file.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: data, initialFolders: ["Reports": ["B.txt": sentinel]],
            removed: data, uncertainFolderMember: "Reports/C.txt", formerTrashLocation: "Reports/Deleted.txt")
        let address = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        func connection() -> WebDAVSession {
            .init(serverChanges: .previewCheckedChanges, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        }
        let remote = connection()
        let start = try await remote.connect(to: address) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(remote, page: start, in: browser), "Open generated Nextcloud Files")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let privateState = root.appendingPathComponent("trash-former-folder-state", isDirectory: true)
        try await PrivateStateDirectory(directory: privateState).prepare()
        let history = WebDAVFileCopyHistory(stateDirectory: privateState)
        owner.fileCopyHistoryForVerification = history
        owner.openTrash()
        try await wait("Open generated Nextcloud Trash") { owner.page?.folder.isTrash == true && !owner.isLoading }
        let visit = owner.page?.id
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyFromTrashToFormerFolder(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil,
            "Expose the checked former-folder copy in both menus")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviews = 0
        browser.operationNamePrompt = { title, initial in
            if title == "Copy to Former Folder" && initial == "Deleted.txt" { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "Choose a new filename in the reviewed former folder")
        try await wait("Cancel the generated copy review") { !owner.isLoading && reviews == 1 }
        browser.operationNamePrompt = { _, _ in await wire.setFormerFolderChanged(true); return "A.txt" }
        browser.copyFromTrashToFormerFolder(nil)
        try await wait("Refuse the replaced former folder") { !owner.isLoading && owner.actionStatus == WebDAVFailure.changed.userMessage }
        await wire.setFormerFolderChanged(false)
        browser.operationNamePrompt = { _, _ in "B.txt" }
        browser.copyFromTrashToFormerFolder(nil)
        try await wait("Keep the occupied name") { !owner.isLoading && owner.actionStatus == WebDAVFailure.nameInUse.userMessage }
        let untouched = await (wire.trashReads, wire.groupWrites)
        try require(untouched == (0, []), "Cancel, replacement or collision read Trash file data or wrote a remote item")

        browser.operationNamePrompt = { _, _ in "A.txt" }
        browser.copyFromTrashToFormerFolder(nil)
        try await wait("Verify one new file in the former folder") {
            !owner.isLoading && owner.actionStatus?.contains("Copied the file to Nextcloud › Reports") == true
        }
        browser.operationNamePrompt = { _, _ in "C.txt" }
        browser.copyFromTrashToFormerFolder(nil)
        try await wait("Report the lost reply in Copy Activity") { !owner.isLoading && owner.actionStatus?.contains("Copy Activity") == true }
        let published = await (wire.trashReads, wire.groupWrites, wire.folderContents("Reports"))
        try require(published == (8, ["Reports/A.txt", "Reports/C.txt"], ["A.txt": data, "B.txt": sentinel, "C.txt": data])
            && owner.page?.id == visit && owner.page?.items.first?.name == "Deleted.txt", "Checked copy changed the original Trash visit or occupant")

        let cold = connection()
        let home = try await cold.connect(to: address) { _ in true }
        let pending = WebDAVFileCopyHistory(stateDirectory: privateState)
        let copies = try await cold.pendingFileCopies(in: home, history: pending)
        guard copies.count == 1, let record = copies.first, record.displayName == "Reports / C.txt",
              let folder = home.items.first(where: { $0.name == "Reports" }) else { throw Failure.invalid }
        let destination = try await cold.openFolder(folder, from: home)
        let result = try await cold.checkFileCopy(record, in: destination, history: pending)
        let laterWrites = await wire.groupWrites
        try require(result == .matchingBytes && laterWrites == published.1, "Cold Copy Activity resubmitted the file")
        await cold.disconnect()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudTrashFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        let body = Data("Generated file in a deleted folder.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: body, removedFolder: true)
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let starting = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: starting, in: browser), "Install the generated Nextcloud folder")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let prior = browser.recoverableFileOperations
        let history = root.appendingPathComponent("nextcloud-trash-folder-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = prior; owner.folderDownloadDestinationForVerification = nil }
        owner.openTrash()
        try await wait("Open the generated Trash") { owner.page?.folder.isTrash == true && !owner.isLoading }
        let page = owner.page?.id
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.downloadWebDAVFolderSelection(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              let menu = owner.table.contextMenuProvider?(), menu.item(withTitle: item.title) != nil else { throw Failure.missingButton }
        try require(item.title == "Download a Folder Copy from Trash…" && browser.validateMenuItem(item)
            && !owner.canOpenSelection && !owner.canDownload && !owner.canDownloadNextcloudTrashCopy,
            "The deleted folder did not expose only its checked local-copy command")
        var chosen = 0
        owner.folderDownloadDestinationForVerification = { chosen += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Review the folder copy")
        try await wait("Cancel before a deleted file is read") { chosen == 1 && !owner.isLoading }
        try require(await wire.trashReads == 0, "A cancelled Trash folder copy read a file")

        let target = root.appendingPathComponent("Copied from Trash", isDirectory: true)
        owner.folderDownloadDestinationForVerification = { chosen += 1; return target }
        try require(NSApp.sendAction(action, to: browser, from: item), "Save the reviewed local folder")
        try await wait("Publish the checked folder copy") { !owner.isLoading && owner.actionStatus == "Saved a local folder copy from Nextcloud Trash." }
        let restored = target.appendingPathComponent("Reports/Result.txt")
        let zero = target.appendingPathComponent("Reports/Zero.txt")
        let empty = target.appendingPathComponent("Reports/Empty", isDirectory: true)
        let directory = try FileManager.default.contentsOfDirectory(atPath: empty.path)
        let zeroBytes = try Data(contentsOf: zero)
        let readback = await Task.detached { OperationAccessFixtureIO.readRegular(restored, maximum: body.count) }.value
        let reads = await wire.trashReads
        try require(chosen == 2 && reads == 4 && readback == body && zeroBytes.isEmpty && directory.isEmpty
            && owner.page?.id == page && owner.page?.items.first?.name == "DeletedFolder", "The output or starting Trash visit changed")
        for url in [target, restored, empty, zero] {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil,
                "A published Trash member lost its local mark")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let inverse = await cold.undo(recordID: record.id)
        try require(inverse.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: target.path),
            "Cold Undo left the local folder copy")
        browser.closeTab(id: browser.activeID)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyWebDAVChunkedUpload(in browser: BrowserViewController, root: URL, classic: Bool = false,
                                                  largeClassic: Bool = false) async throws {
        let chunkSize = classic ? 2 << 20 : 6 << 20
        var bytes = Data(repeating: 0x11, count: chunkSize)
        let additional = largeClassic ? 3 : classic ? 0 : 1
        for index in 0..<additional { bytes.append(Data(repeating: 0x22 + UInt8(index), count: chunkSize)) }
        bytes.append(Data(repeating: 0x33, count: classic ? 19 : (5 << 20) + 19))
        let wire = GeneratedNextcloudFileCopies(contents: bytes, classicPermissions: classic)
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        func connection() -> WebDAVSession {
            WebDAVSession(serverChanges: .previewCheckedChanges,
                generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        }
        func connect(_ session: WebDAVSession) async throws -> WebDAVFolderPage {
            if classic {
                try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
            } else { try await session.connect(to: server) { _ in true } }
        }
        func history(in directory: URL) -> WebDAVFileCopyHistory {
            classic ? .ownCloudServer(stateDirectory: directory) : .init(stateDirectory: directory)
        }
        func sequence(for filename: String) -> [String] {
            let parts = (bytes.count + chunkSize - 1) / chunkSize
            return ["start " + filename] + Array(repeating: "part " + filename, count: parts) + ["publish " + filename]
        }
        let session = connection()
        let start = try await connect(session)
        try require(ApplicationWebDAV.shared.installGenerated(session, page: start, in: browser), "The larger upload fixture did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("chunked-upload-state", isDirectory: true)
        let activity = history(in: state)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.downloadStagingForVerification = state
        owner.fileCopyHistoryForVerification = activity
        let file = root.appendingPathComponent("Generated Chunked Source.bin")
        try bytes.write(to: file, options: .withoutOverwriting)
        owner.uploadSourceForVerification = file
        let selected = try await NextcloudUploadSource.observe(file, excluding: [], retaining: true, allowingChunked: true)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadWebDAVFileCopy(_:))
        if classic {
            let before = await wire.requests
            try require(!owner.canUploadLocalFile && !browser.commandEnabled(action) && owner.canReviewCopies
                && BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) == nil,
                "Classic ownCloud exposed staged upload or hid Copy Activity")
            do {
                _ = try await session.uploadFileCopy(selected, named: "Held.bin", in: start, excluding: [], history: activity,
                    stagingIn: state, confirming: { true })
                throw Failure.invalid
            } catch WebDAVFailure.fileCopyUnavailable {}
            let (after, stages) = await (wire.requests, wire.chunkLog)
            let reviews = try await session.pendingFileCopies(in: start, history: activity)
            try require(after == before && stages.isEmpty && reviews.isEmpty
                && OperationAccessFixtureIO.readRegular(file, maximum: bytes.count) == bytes,
                "A held upload sent a provider request or changed its source")
            return
        }
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command) else { throw Failure.missingButton }
        let oldPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = oldPrompt }
        var confirms = 0
        browser.operationNamePrompt = { _, _ in confirms += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "The larger upload did not dispatch")
        try await wait("Cancel chunked upload review") { confirms == 1 && !owner.isLoading }
        try require(await wire.chunkLog.isEmpty, "Cancel opened a provider upload")

        browser.operationNamePrompt = { _, _ in "Chunked.bin" }
        try require(NSApp.sendAction(action, to: browser, from: command), "The new upload command stopped dispatching")
        try await wait("Show verified chunked upload") {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Chunked.bin"] && owner.actionStatus == "Uploaded “Chunked.bin”."
        }
        let success = sequence(for: "Chunked.bin")
        try require(await wire.chunkLog == success && owner.downloadProgress == nil,
            "The new upload was retried, skipped a chunk or left progress behind")

        browser.operationNamePrompt = { _, _ in "Lost.bin" }
        try require(NSApp.sendAction(action, to: browser, from: command), "The uncertain upload did not dispatch")
        try await wait("Retain the uncertain chunked upload") {
            !owner.isLoading && owner.actionStatus == "Check Copy Activity before using this name again."
        }
        let lost = sequence(for: "Lost.bin")
        try require(await wire.chunkLog == success + lost, "An unconfirmed upload replayed a request")
        guard let currentPage = owner.page else { throw Failure.invalid }
        var stillAdmitted = true
        let stopped = try await session.uploadFileCopy(selected, named: "Stopped.bin", in: currentPage, excluding: [],
            history: activity, stagingIn: state, reporting: { _, _ in stillAdmitted = false }, confirming: { stillAdmitted })
        let finalEvents = success + lost + ["start Stopped.bin", "part Stopped.bin"]
        let stoppedEvents = await wire.chunkLog
        try require(stopped == .needsReview && stoppedEvents == finalEvents,
            "A stopped upload sent a later chunk or published")

        let cold = connection()
        let reopened = try await connect(cold)
        let coldHistory = history(in: state)
        let records = try await cold.pendingFileCopies(in: reopened, history: coldHistory)
        guard records.count == 2, let uncertain = records.first(where: { $0.displayName == "Lost.bin" }),
              let interrupted = records.first(where: { $0.displayName == "Stopped.bin" }) else { throw Failure.invalid }
        try require(try await cold.checkFileCopy(uncertain, in: reopened, history: coldHistory) == .matchingBytes,
            "Cold review could not verify the large copy's staged digest")
        try require(try await cold.checkFileCopy(interrupted, in: reopened, history: coldHistory) == .nameVacant,
            "An interrupted stage was reported as a published file")
        try await cold.clearFileCopy(uncertain, in: reopened, history: coldHistory)
        try await cold.clearFileCopy(interrupted, in: reopened, history: coldHistory)
        let events = await wire.chunkLog, regularWrites = await wire.putNames, copies = await wire.verifiedChunkedFiles
        try require(events == finalEvents && regularWrites.isEmpty && copies == ["Chunked.bin", "Lost.bin"]
            && OperationAccessFixtureIO.readRegular(file, maximum: bytes.count) == bytes,
            "Cold review changed the provider or the selected local original")
        await cold.disconnect()
    }

    static func verifyOwnCloudFolderUpload(in browser: BrowserViewController, root: URL) async throws {
        let contents = Data("Generated classic ownCloud folder upload.\n".utf8)
        let source = root.appendingPathComponent("source/Local Group", isDirectory: true)
        let file = source.appendingPathComponent("Docs/Member.txt")
        try await Task.detached {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file, options: .withoutOverwriting)
        }.value
        let wire = GeneratedNextcloudFileCopies(contents: contents, classicPermissions: true)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let page = try await session.connectOwnCloud(to: WebDAVServer(address: "https://nextcloud-copy.example.test"),
            username: "generated-login", appPassword: "generated-app-password")
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open classic ownCloud")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let profile = root.appendingPathComponent("owncloud-folder-upload-state")
        try await PrivateStateDirectory(directory: profile).prepare()
        let folders = WebDAVFolderHistory(stateDirectory: profile)
        let copies = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: profile)
        owner.fileCopyHistoryForVerification = copies
        owner.folderHistoryForVerification = folders
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadWebDAVFolder(_:))
        let before = await wire.requests
        try require(!owner.canUploadLocalFolder && !browser.commandEnabled(action)
            && BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) == nil
            && owner.canCreateFolder && owner.canReviewCopies, "Classic ownCloud folder upload exposed the wrong commands")
        let selection = try await NextcloudUploadFolder.observe(source, excluding: [], retaining: true)
        do {
            _ = try await session.uploadLocalFolder(selection, named: "Held Folder", in: page, excluding: [], folders: folders,
                copies: copies, confirming: { true }, reporting: { _, _ in })
            throw Failure.invalid
        } catch WebDAVFailure.fileCopyUnavailable {}
        let (after, groups, stages) = await (wire.requests, wire.createdGroups, wire.chunkLog)
        try require(after == before && groups.isEmpty && stages.isEmpty
            && OperationAccessFixtureIO.readRegular(file, maximum: 128) == contents,
            "A held folder upload sent a provider request or changed the local file")
    }

    private actor GeneratedOwnCloudSearch {
        private let root = "/remote.php/dav/files/generated-uid"
        private(set) var reports = 0, unexpectedRequests = 0
        private var permitsOpening = false

        func allowExactFile() { permitsOpening = true }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> (Int, Data, String?, String?) {
            guard let url = request.url, url.host == "owncloud-search.example.test",
                  request.value(forHTTPHeaderField: "Authorization") ==
                    "Basic " + Data("fixture-user:fixture-app-password".utf8).base64EncodedString()
            else { throw WebDAVFailure.changed }
            let path = url.path(percentEncoded: true)
            if request.httpMethod == "GET", path == "/ocs/v1.php/cloud/user" {
                return (200, Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated-uid"}}}"#.utf8), nil, nil)
            }
            let folder = root + "/Reports"
            func row(_ path: String, id: Int, directory: Bool = false, permissions: String = "RCK") -> String {
                """
                <d:response><d:href>\(path)</d:href><d:propstat><d:prop>
                  <d:resourcetype>\(directory ? "<d:collection/>" : "")</d:resourcetype>
                  <d:getetag>&quot;generated-tag&quot;</d:getetag><d:getcontentlength>12</d:getcontentlength>
                  <oc:fileid>\(id)</oc:fileid><oc:id>generated-\(id)</oc:id><oc:permissions>\(permissions)</oc:permissions>
                </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                """
            }
            func response(_ rows: String) -> (Int, Data, String?, String?) {
                (207, Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">" + rows + "</d:multistatus>").utf8), nil, nil)
            }
            let isRoot = path == root || path == root + "/"
            let isFolder = path == folder || path == folder + "/"
            let hit = folder + "/Needle%20%26%20Tag.txt"
            if request.httpMethod == "REPORT", isRoot, statuses == [207], limit == 1 << 20,
               let body = request.httpBody.map({ String(decoding: $0, as: UTF8.self) }),
               body.contains("<oc:pattern>Needle &amp; Tag</oc:pattern>"), body.contains("<oc:limit>") {
                reports += 1
                return response(row(hit, id: 21) + row(folder + "/ContentOnly.txt", id: 22)
                    + row(folder + "/Needle%20%26%20Tag%20Shared.txt", id: 23, permissions: "RSM"))
            }
            if request.httpMethod == "PROPFIND", statuses == [207], isRoot || isFolder {
                let children = request.value(forHTTPHeaderField: "Depth") == "1"
                if isRoot {
                    return response(row(root + "/", id: 1, directory: true) + (children ? row(folder + "/", id: 11, directory: true) : ""))
                }
                let listing = children ? row(hit, id: permitsOpening ? 21 : 121) : ""
                return response(row(folder + "/", id: 11, directory: true) + listing)
            }
            unexpectedRequests += 1
            throw WebDAVFailure.unexpectedReply
        }
    }

    static func verifyOwnCloudNameSearch(in browser: BrowserViewController) async throws {
        let wire = GeneratedOwnCloudSearch()
        let server = try WebDAVServer(address: "https://owncloud-search.example.test")
        let session = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let page = try await session.connectOwnCloud(to: server, username: "fixture-user", appPassword: "fixture-app-password")
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open the generated ownCloud root")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let sourceTab = browser.activeID
        defer { owner.filenameQueryForVerification = nil }
        let command = #selector(BrowserViewController.findNamesInWebDAVAccount(_:))
        guard let menu = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.go, target: browser)),
              menu.title == "Find by Name in ownCloud Server…" else { throw Failure.missingButton }
        browser.focusBrowserContent()
        owner.filenameQueryForVerification = { nil }
        try require(browser.validateMenuItem(menu) && NSApp.sendAction(command, to: browser, from: menu), "Open ownCloud search")
        try await wait("Cancel the ownCloud search") { !owner.isLoading }
        try require(await wire.reports == 0, "Cancel submitted the report")
        owner.filenameQueryForVerification = { "Needle & Tag" }
        try require(NSApp.sendAction(command, to: browser, from: menu), "Submit one scoped ownCloud REPORT")
        try await wait("Show the checked filename matches") { !owner.isLoading && owner.page?.folder.isOwnCloudNameSearch == true }
        guard let results = owner.page, let item = results.items.first else { throw Failure.invalid }
        owner.listing.selectSourceIndex(0)
        try require(results.items.map(\.name) == ["Needle & Tag.txt"] && results.isIncomplete && results.serverChanges == .readOnly
            && !owner.canDownload && !item.canReadText && !owner.canCreateFolder && item.containingFolderNames == ["Reports"],
            "The read-only search retained a content-only match, shared result or file action")
        browser.openSelection(nil)
        try await wait("Refuse a replaced result") { !owner.isLoading }
        try require(owner.page?.id == results.id, "Opening the result adopted a different file")
        await wire.allowExactFile()
        let openInTab = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
        guard let folderTab = BrowserMenus.commandItem(openInTab, in: BrowserMenus.menu(.file, target: browser))
        else { throw Failure.missingButton }
        try require(browser.validateMenuItem(folderTab) && NSApp.sendAction(openInTab, to: browser, from: folderTab),
            "Open the containing folder in a read-only tab")
        try await wait("Show the checked file in another tab") {
            browser.activeID != sourceTab && browser.currentWebDAVTab?.page?.folder.name == "Reports"
        }
        let reportsInNewTab = await wire.reports
        try require(browser.currentWebDAVTab?.page?.serverChanges == .readOnly
            && browser.currentWebDAVTab?.listing.selectedSourceIndices == [0] && reportsInNewTab == 1,
            "A result tab lost its file or gained write access")
        browser.closeTab(id: browser.activeID)
        try await wait("Return to the active Search view") {
            browser.activeID == sourceTab && !owner.isLoading && owner.page?.folder.isOwnCloudNameSearch == true
        }
        owner.listing.selectSourceIndex(0)
        browser.openSelection(nil)
        try await wait("Open and select the exact reported file") {
            !owner.isLoading && owner.page?.folder.name == "Reports" && owner.listing.selectedSourceIndices == [0]
        }
        let observations = await (wire.reports, wire.unexpectedRequests)
        try require(!owner.canSearchAccountNames && observations.0 == 2 && observations.1 == 0,
            "Leaving the results expanded the report scope or read a file body")
        browser.closeTab(id: browser.activeID)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyOwnCloudEmptyFile(in browser: BrowserViewController, root: URL) async throws {
        let occupant = Data("Generated existing file.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: Data(), initialFiles: ["Occupied.txt": occupant], classicPermissions: true)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let page = try await session.connectOwnCloud(to: WebDAVServer(address: "https://nextcloud-copy.example.test"),
            username: "generated-login", appPassword: "generated-app-password")
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open classic ownCloud")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("owncloud-empty-file-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let copies = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: state)
        owner.fileCopyHistoryForVerification = copies
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.createTextFile(_:))
        let before = await wire.requests
        try require(!owner.canCreateEmptyTextFile && !browser.commandEnabled(action) && owner.canReviewCopies,
            "Classic ownCloud offered staged New Text File or hid Copy Activity")
        for name in ["Occupied.txt", "Blank.txt"] {
            do {
                _ = try await session.createEmptyTextFile(named: name, in: page, history: copies) { true }
                throw Failure.invalid
            } catch WebDAVFailure.fileCopyUnavailable {}
        }
        let (after, log, retained) = await (wire.requests, wire.chunkLog, wire.fileContents("Occupied.txt"))
        let reviews = try await session.pendingFileCopies(in: page, history: copies)
        try require(after == before && log.isEmpty && retained == occupant && reviews.isEmpty,
            "A held empty file changed the provider or left a record")
        browser.closeTab(id: browser.activeID)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudFolderTab(in browser: BrowserViewController) async throws {
        let contents = Data("Generated folder item.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents],
            initialFolders: ["Complete": ["A.txt": contents]])
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let start = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: start, in: browser), "Folder tab fixture did not open")
        guard let owner = browser.currentWebDAVTab, let file = start.items.firstIndex(where: { $0.name == "Source.txt" }),
              let folder = start.items.firstIndex(where: { $0.name == "Complete" }) else { throw Failure.invalid }
        let source = browser.activeID
        let command = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(file)
        try require(!browser.validateMenuItem(item), "A file acquired the separate folder action")
        owner.listing.selectSourceIndex(folder)
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil,
            "The checked folder did not expose separate tab actions")
        let before = await wire.requests
        try require(NSApp.sendAction(command, to: browser, from: item), "Open Folder in New Tab did not dispatch")
        try await wait("Separate checked folder tab") {
            browser.activeID != source && browser.currentWebDAVTab?.page?.folder.name == "Complete"
        }
        guard let child = browser.currentWebDAVTab else { throw Failure.invalid }
        try require(child !== owner && child.root.connectionID != owner.root.connectionID && child.reconnectIdentity == owner.reconnectIdentity
            && child.page?.items.map(\.name) == ["A.txt"] && child.page?.serverChanges == .readOnly
            && browser.breadcrumbLocations.count == 2 && browser.webDAVTabs[source] === owner,
            "The child tab did not preserve the checked path, account and access scope")
        let requests = await wire.requests - before
        let reads = await wire.bodyReads
        let writes = await wire.putNames
        try require(requests == 4 && reads == 0 && writes.isEmpty,
            "Opening the folder did not use exactly four metadata requests")
        let childTab = browser.activeID
        browser.focusBrowserContent()
        browser.nameCurrentCloudConnection("Generated Nextcloud")
        try require(browser.canDuplicateTab(id: childTab), "The checked Nextcloud folder could not be duplicated")
        browser.duplicateCurrentTab(nil)
        try await wait("Duplicate the current Nextcloud collection") {
            browser.activeID != childTab && browser.currentWebDAVTab?.page?.folder.name == "Complete"
        }
        guard let current = browser.currentWebDAVTab else { throw Failure.invalid }
        try require(current.root.connectionID != child.root.connectionID && current.reconnectIdentity == child.reconnectIdentity
            && current.page?.serverChanges == .readOnly && current.page?.items.map(\.name) == ["A.txt"]
            && browser.tabs[browser.activeIndex].connectionName(for: .webDAV(current.root)) == "Generated Nextcloud",
            "Duplicating the collection changed the exact route, name or read-only scope")
        browser.closeTab(id: source)
        browser.closeTab(id: childTab)
        let beforeRefresh = current.page?.id
        current.refresh()
        try await wait("Separate tab still live after closing both origins") {
            !current.isLoading && current.page?.id != beforeRefresh && current.page?.items.map(\.name) == ["A.txt"]
        }
        let finalReads = await wire.bodyReads, finalWrites = await wire.putNames
        try require(finalReads == 0 && finalWrites.isEmpty, "Duplicating the collection read or changed a remote file")
        browser.closeTab(id: browser.activeID)
    }

    static func verifyNextcloudEditTags(in browser: BrowserViewController) async throws {
        let contents = Data("Generated tag target.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents])
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let start = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: start, in: browser), "Nextcloud tag fixture did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.editSelectedNextcloudTags(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let action = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(action) && owner.table.contextMenuProvider?()?.item(withTitle: "Edit Nextcloud Tags…") != nil,
            "The selected Nextcloud file did not expose Edit Tags")
        var choices = 0
        func dispatch() throws {
            try require(NSApp.sendAction(command, to: browser, from: action), "Edit Nextcloud Tags did not dispatch")
        }
        owner.editTagForVerification = { _, _ in choices += 1; return nil }
        try dispatch()
        try await wait("Cancel editing tags") { choices == 1 && !owner.isLoading }
        try require(await wire.tagMutations.isEmpty, "Cancel sent a tag change")
        owner.editTagForVerification = { review, surface in
            @MainActor func button(in node: NSView) -> NSButton? {
                if let button = node as? NSButton, button.accessibilityIdentifier() == "webdav-update-tag" { return button }
                return node.subviews.lazy.compactMap { button(in: $0) }.first
            }
            guard review.fileName == "Source.txt", review.tags.count == 1, let entry = review.tags.first,
                  entry.name == "Editable Tag", button(in: surface)?.title == (entry.isAssigned ? "Remove Tag" : "Apply Tag")
            else { return nil }
            choices += 1
            return entry.id
        }
        try dispatch()
        try await wait("Apply checked tag") { choices == 2 && !owner.isLoading && owner.actionStatus == "Applied the Nextcloud tag." }
        try dispatch()
        try await wait("Remove checked tag") { choices == 3 && !owner.isLoading && owner.actionStatus == "Removed the Nextcloud tag." }
        try require(await wire.tagMutations == ["PUT", "DELETE"], "The app replayed or skipped a tag mutation")
        try require(await wire.bodyReads == 0, "Changing tags requested an actual file body")
        owner.editTagForVerification = nil
    }

    static func verifyNextcloudLargeVersion(in browser: BrowserViewController, root: URL) async throws {
        let previous = Data(repeating: 0x29, count: (16 << 20) + 73)
        let current = Data("Current generated text.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: current, initialFiles: ["Source.txt": current], earlier: previous)
        let session = WebDAVSession(serverChanges: .readOnly, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let connected = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: connected, in: browser), "Nextcloud Version History did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let stage = root.appendingPathComponent("private-version-stage", isDirectory: true)
        try await PrivateStateDirectory(directory: stage).prepare()
        owner.downloadStagingForVerification = stage
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        try await verifyWebDAVVersionDownload(in: browser, owner: owner, root: root, bytes: previous, readCount: { await wire.versionReads },
            expectedReads: 2)
        let stores = stage.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: stores.path).sorted()
        try require(await wire.putNames.isEmpty, "Downloading a large earlier version wrote to Nextcloud")
        try require(names == [".record-lock", ".traverse-nextcloud-download-v1"], "The earlier version left a named temporary item")
    }

    static func verifyNextcloudFileCopy(in browser: BrowserViewController, root: URL) async throws {
        let contents = Data("Generated upload from the local picker.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = try await session.connect(to: server) { _ in true }
        let prior = browser.activeID
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "The Nextcloud copy fixture did not open")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let profile = root.appendingPathComponent("nextcloud-upload-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: profile).prepare()
        let history = WebDAVFileCopyHistory(stateDirectory: profile)
        owner.fileCopyHistoryForVerification = history
        let source = root.appendingPathComponent("source/Nextcloud Upload Input.txt")
        try contents.write(to: source, options: .withoutOverwriting)
        owner.uploadSourceForVerification = source
        let upload = #selector(BrowserViewController.uploadWebDAVFileCopy(_:))
        let newText = #selector(BrowserViewController.createTextFile(_:))
        let activity = #selector(BrowserViewController.reviewNextcloudCopies(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let uploadItem = BrowserMenus.commandItem(upload, in: menu), let newItem = BrowserMenus.commandItem(newText, in: menu),
              let activityItem = BrowserMenus.commandItem(activity, in: menu) else { throw Failure.missingButton }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(uploadItem) && browser.validateMenuItem(newItem) && browser.validateMenuItem(activityItem)
            && NSApp.sendAction(upload, to: browser, from: uploadItem), "Nextcloud did not offer its native file commands")
        try await wait("Cancel Nextcloud upload") { !owner.isLoading }
        try require(await wire.putNames.isEmpty, "Cancelled Nextcloud upload made a write")

        browser.operationNamePrompt = { title, initial in title == "New File in Nextcloud" && initial == "Untitled" ? "Blank.txt" : nil }
        try require(NSApp.sendAction(newText, to: browser, from: newItem), "New Nextcloud text file did not dispatch")
        try await wait("Create and read back empty Nextcloud file") { !owner.isLoading && owner.page?.items.map(\.name) == ["Blank.txt"] }
        browser.operationNamePrompt = { title, initial in title == "Upload a Copy to Nextcloud" && initial == "Nextcloud Upload Input.txt" ? "Upload.txt" : nil }
        try require(NSApp.sendAction(upload, to: browser, from: uploadItem), "Nextcloud upload did not dispatch")
        try await wait("Publish generated local file on Nextcloud") {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Blank.txt", "Upload.txt"] && owner.actionStatus == "Uploaded “Upload.txt”."
        }
        try require(try Data(contentsOf: source) == contents, "Nextcloud modified the local source")
        let previousBoard = browser.transferPasteboard, clipboard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = clipboard
        defer { browser.transferPasteboard = previousBoard; clipboard.releaseGlobally() }
        try require(BrowserClipboard.write(nil, urls: [source], to: clipboard), "Could not place a file on the generated clipboard")
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        browser.operationNamePrompt = { _, _ in "Pasted.txt" }
        try require(browser.commandEnabled(paste) && NSApp.sendAction(paste, to: browser, from: nil), "Nextcloud Paste a Copy did not start")
        try require(BrowserClipboard.write(nil, urls: [source], to: clipboard), "Could not replace the generated offer")
        try await wait("Refuse changed Nextcloud clipboard") { !owner.isLoading && owner.actionStatus == BrowserLocalCopyOffer.changedMessage }
        try require(await wire.putNames == ["Blank.txt", "Upload.txt"], "A stale clipboard submitted an upload")
        try require(NSApp.sendAction(paste, to: browser, from: nil), "Current Copy could not be pasted into Nextcloud")
        try await wait("Paste one checked local copy into Nextcloud") { !owner.isLoading && owner.actionStatus == "Uploaded “Pasted.txt”." }
        browser.operationNamePrompt = { _, _ in "Unconfirmed.txt" }
        try require(NSApp.sendAction(upload, to: browser, from: uploadItem), "The lost-response case did not dispatch")
        try await wait("Offer Nextcloud Copy Activity after an uncertain response") {
            !owner.isLoading && owner.hasCopyActivity && browser.statusContextButton.title == "Review…"
        }
        guard let current = owner.page else { throw Failure.invalid }
        let records = try await session.pendingFileCopies(in: current, history: history)
        let writes = await wire.putNames
        try require(records.map(\.displayName) == ["Unconfirmed.txt"] && writes == ["Blank.txt", "Upload.txt", "Pasted.txt", "Unconfirmed.txt"],
            "Nextcloud did not retain the exact unconfirmed request")
        try await verifyNextcloudTags(in: browser, owner: owner, wire: wire)
        try await verifyNextcloudDraftCopy(in: browser, owner: owner, session: session, wire: wire, root: root, original: contents)
        try await verifyNextcloudDuplicate(in: browser, owner: owner, wire: wire)
        let group = ["Batch-A.txt", "Batch-B.txt"].map { root.appendingPathComponent("source/" + $0) }
        for url in group { try contents.write(to: url, options: .withoutOverwriting) }
        let previousWrites = await wire.putNames
        try require(BrowserClipboard.write(nil, urls: group, to: clipboard), "Could not place the generated file group on the clipboard")
        browser.focusBrowserContent()
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(paste, to: browser, from: nil), "Nextcloud group Paste could not review the local files")
        try await wait("Cancel the reviewed file group") { !owner.isLoading }
        try require(await wire.putNames == previousWrites, "Cancelling a group sent a file write")
        browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "confirm" : nil }
        try require(NSApp.sendAction(paste, to: browser, from: nil), "Nextcloud group Paste could not submit the reviewed local files")
        try await wait("Refresh after both checked Nextcloud uploads") {
            !owner.isLoading && owner.actionStatus == "Verified 2 of 2 uploads."
                && group.allSatisfy { url in owner.page?.items.contains { $0.name == url.lastPathComponent } == true }
        }
        try require(await wire.putNames == previousWrites + group.map(\.lastPathComponent)
            && group.allSatisfy { OperationAccessFixtureIO.readRegular($0, maximum: 64) == contents },
            "The Nextcloud group changed local data or did not send one write per checked name")
        let priorUploads = await wire.putNames
        let larger = root.appendingPathComponent("source/Large Input.bin")
        let largeBytes = GeneratedNextcloudFileCopies.largeCopy
        try await Task.detached { try largeBytes.write(to: larger, options: .withoutOverwriting) }.value
        owner.uploadSourceForVerification = larger
        browser.operationNamePrompt = { _, _ in "Large.bin" }
        try require(NSApp.sendAction(upload, to: browser, from: uploadItem), "The larger single-file upload did not start")
        try await wait("Verify the larger Nextcloud copy") {
            !owner.isLoading && owner.actionStatus == "Uploaded “Large.bin”." &&
                owner.page?.items.first(where: { $0.name == "Large.bin" })?.byteCount == Int64(largeBytes.count)
        }
        try require(await wire.putNames == priorUploads + ["Large.bin"], "The larger file sent more than one write")
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try require(browser.activeID == prior, "Closing the generated connection did not retire its tab")
        try await verifyColdNextcloudActivity(in: browser, server: server, history: history,
            unreadableProfile: profile.appendingPathComponent("missing-state", isDirectory: true), wire: wire)
    }

    private static func verifyColdNextcloudActivity(in browser: BrowserViewController, server: WebDAVServer,
        history: WebDAVFileCopyHistory, unreadableProfile: URL, wire: GeneratedNextcloudFileCopies) async throws {
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let page = try await session.connect(to: server) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Could not reconnect the generated account")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        owner.fileCopyHistoryForVerification = history
        owner.renameHistoryForVerification = .init(stateDirectory: unreadableProfile)
        let previousRequests = await wire.requests
        owner.checkLocalActivity()
        try await wait("Surface earlier Nextcloud copy records beside the unreadable rename store") {
            owner.hasCopyActivity && owner.activityUnavailable && browser.statusContextButton.title == "Review…"
        }
        try require(await wire.requests == previousRequests, "The private activity check sent a provider request")
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    private static func verifyNextcloudDuplicate(in browser: BrowserViewController, owner: WebDAVTabController,
                                                 wire: GeneratedNextcloudFileCopies) async throws {
        guard let source = owner.page?.items.firstIndex(where: { $0.name == "Upload.txt" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(source)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in nil }
        try require(item.title == "Duplicate…" && browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The checked Nextcloud original did not offer Duplicate")
        try await wait("Cancel Nextcloud Duplicate") { !owner.isLoading }
        try require(await wire.copyTargets.isEmpty, "Cancelling Duplicate sent a COPY")
        browser.operationNamePrompt = { title, proposal in title == "Duplicate in Nextcloud" && proposal == "Upload Copy.txt" ? "Duplicated.txt" : nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Nextcloud Duplicate did not dispatch")
        try await wait("Read back the checked server-side duplicate") {
            !owner.isLoading && owner.actionStatus == "Duplicated as “Duplicated.txt”."
                && owner.page?.items.contains { $0.name == "Duplicated.txt" } == true
        }
        let copies = await wire.copyTargets, exact = await wire.hasExactDuplicate
        try require(copies == ["Duplicated.txt"] && exact, "The duplicate dispatched more than once or changed its source")
    }

    static func verifyOwnCloudDuplicate(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data("Generated ownCloud copy.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: bytes, initialFiles: ["Source.txt": bytes], classicPermissions: true)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let connected = try await session.connectOwnCloud(to: WebDAVServer(address: "https://nextcloud-copy.example.test"),
            username: "generated-login", appPassword: "generated-app-password")
        try require(ApplicationWebDAV.shared.installGenerated(session, page: connected, in: browser), "The ownCloud copy fixture did not open")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("owncloud-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.fileCopyHistoryForVerification = .ownCloudServer(stateDirectory: state)
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.duplicateSelection(_:))
        let file = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: file) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && owner.canReviewCopies && !owner.canCreateFileCopy
            && browser.commandEnabled(#selector(BrowserViewController.uploadWebDAVFileCopy(_:))),
            "The ownCloud tab did not admit a scoped Duplicate")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "Cancel Duplicate did not dispatch")
        try await wait("Cancel ownCloud Duplicate") { !owner.isLoading }
        try require(await wire.copyTargets.isEmpty, "Cancel submitted a Duplicate request")
        let expectedTitle = "Duplicate in \(WebDAVProvider.ownCloudServer.name)"
        browser.operationNamePrompt = { title, _ in title == expectedTitle ? "Duplicated.txt" : nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "Confirmed Duplicate did not dispatch")
        try await wait("One ownCloud duplicate beside its source") {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Duplicated.txt", "Source.txt"]
                && owner.actionStatus == "Duplicated as “Duplicated.txt”."
        }
        try require(await wire.copyTargets == ["Duplicated.txt"], "Duplicate sent more than one COPY")
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyClassicDAVRename(in browser: BrowserViewController, root: URL,
                                               provider: WebDAVProvider = .nextcloud) async throws {
        let canary = Data("Generated checked content.\n".utf8)
        let classic = provider == .ownCloudServer
        let wire = GeneratedNextcloudFileCopies(contents: canary,
            initialFiles: ["Source.txt": canary, "Occupied.txt": canary, "Uncertain.txt": canary], classicPermissions: classic)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if classic {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else { try await session.connect(to: server) { _ in true } }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "The checked rename fixture did not open")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("webdav-rename-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history: WebDAVFileRenameHistory = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        owner.renameHistoryForVerification = history
        let action = #selector(BrowserViewController.renameSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        let savedPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = savedPrompt }
        func select(_ name: String) throws {
            guard let offset = owner.page?.items.firstIndex(where: { $0.name == name }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(offset)
            browser.focusBrowserContent()
        }
        try select("Source.txt")
        if classic {
            try require(owner.canReviewRenames && !owner.canCreateFileCopy && !owner.canMoveToWebDAVPane,
                "Classic Rename granted a separate file-copy or cross-pane writer")
        }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The selected Nextcloud file did not offer Rename")
        try await wait("Cancel Nextcloud Rename") { !owner.isLoading }
        try require(await wire.moveTargets.isEmpty, "Cancelling Rename sent a request")
        browser.operationNamePrompt = { _, _ in "Occupied.txt" }
        try require(NSApp.sendAction(action, to: browser, from: item), "The occupied name check did not dispatch")
        try await wait("Refuse an occupied Nextcloud name") { !owner.isLoading && owner.actionStatus == WebDAVFailure.nameInUse.userMessage }
        try require(await wire.moveTargets.isEmpty, "An occupied name dispatched Move")
        browser.operationNamePrompt = { title, source in title == "Rename \(provider.name) File" && source == "Source.txt" ? "Moved.txt" : nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "The accepted rename did not dispatch")
        try await wait("Rename and reselect the exact Nextcloud item") {
            guard !owner.isLoading, owner.actionStatus == "Renamed to “Moved.txt”.", let page = owner.page,
                  let offset = owner.listing.selectedSourceIndex, page.items.indices.contains(offset) else { return false }
            return page.items[offset].name == "Moved.txt" && !page.items.contains { $0.name == "Source.txt" }
        }
        try select("Uncertain.txt")
        browser.operationNamePrompt = { _, _ in "Review.txt" }
        try require(NSApp.sendAction(action, to: browser, from: item), "The lost-response rename did not dispatch")
        try await wait("Offer Rename Activity for one unsettled item") {
            !owner.isLoading && owner.hasRenameActivity && browser.statusContextButton.title == "Review File Changes…"
        }
        guard let displayed = owner.page else { throw Failure.invalid }
        let records = try await session.pendingFileRenames(in: displayed, history: history)
        guard let record = records.first else { throw Failure.invalid }
        try require(records.map(\.displayName) == ["Uncertain.txt → Review.txt"]
            && browser.commandEnabled(#selector(BrowserViewController.reviewNextcloudRenames(_:))),
            "The exact Nextcloud rename receipt was unavailable")
        try require(try await session.checkFileRename(record, in: displayed, history: history) == .newNameVisible,
            "Read-only review did not find the same generated file at the new name")
        let actions = await wire.moveTargets, bodies = await wire.bodyReads
        try require(actions == ["Moved.txt", "Review.txt"] && bodies == 0, "The rename replayed or opened a file")
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyWebDAVOriginalSave(in browser: BrowserViewController, root: URL, provider: WebDAVProvider,
                                                  restoringEarlier: Bool = false) async throws {
        let classic = provider == .ownCloudServer
        let original = Data("Generated WebDAV original.\n".utf8)
        let edited = try TextDocumentValue.original(GeneratedNextcloudFileCopies.editedDraft)
        let editedAgain = try TextDocumentValue.original(GeneratedNextcloudFileCopies.secondEditedDraft)
        let wire = GeneratedNextcloudFileCopies(contents: original, initialFiles: ["Upload.txt": original],
            earlier: restoringEarlier ? edited.encoded : nil, originalSaveFixture: true, classicPermissions: classic)
        let openCloud = provider == .openCloud ? GeneratedOpenCloudOriginal(contents: original) : nil
        let policy: WebDAVServerChanges = provider == .nextcloud ? .previewCheckedChanges : .qualifiedWrites
        let session = WebDAVSession(serverChanges: policy, originalSaveProvider: provider,
            generatedRequest: { request, statuses, limit in
                if let openCloud { return try await openCloud.send(request, reading: statuses, limit: limit) }
                return try await wire.send(request, reading: statuses, limit: limit)
            })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if provider == .openCloud {
            try await session.connectPersonalSpace(on: server, provider: provider, username: "generated-user", appToken: "generated-token")
        } else if classic {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else {
            try await session.connect(to: server) { _ in true }
        }
        try require(page.serverChanges == policy
            && ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
            "The connected original did not open with the expected write policy")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab, let window = browser.viewIfLoaded?.window, let row = page.items.first else { throw Failure.invalid }
        let state = root.appendingPathComponent("state", isDirectory: true)
        owner.originalSaveHistoryForVerification = switch provider {
        case .ownCloudServer: .ownCloudServer(stateDirectory: state)
        case .openCloud: .openCloud(stateDirectory: state)
        default: .init(stateDirectory: state)
        }
        owner.fileCopyHistoryForVerification = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        if restoringEarlier {
            try await PrivateStateDirectory(directory: state).prepare()
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.restoreEarlierNextcloudVersion(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item) else { throw Failure.missingButton }
            var reviews = 0, restore = false
            owner.versionRestoreChoiceForVerification = { report, view in
                guard let offered = report.versions.first, report.canRestoreText(offered),
                      offered.byteCount == Int64(edited.encoded.count), find("Restore Version", in: view)?.isEnabled == true
                else { return nil }
                reviews += 1
                return restore ? offered.id : nil
            }
            defer { owner.versionRestoreChoiceForVerification = nil }
            try require(NSApp.sendAction(action, to: browser, from: item), "Review the checked Nextcloud restore")
            try await wait("Cancel the earlier version restore") { !owner.isLoading && reviews == 1 }
            let afterCancel = await (wire.originalSaveLog, wire.versionReads)
            try require(afterCancel.0.isEmpty && afterCancel.1 == 0, "Cancel requested a lock or historical contents")
            restore = true
            try require(NSApp.sendAction(action, to: browser, from: item), "Restore the selected earlier version")
            try await wait("Verify the checked Nextcloud restore") {
                !owner.isLoading && owner.actionStatus == "Restored the earlier Nextcloud contents."
            }
            let checked = await (wire.originalSaveLog, wire.versionReads, wire.fileContents("Upload.txt"))
            try require(checked.0 == ["lock", "put", "unlock"] && checked.1 == 1 && checked.2 == edited.encoded
                && owner.page?.id != page.id && owner.hasOriginalSaveActivity == false,
                "The native restore did not use one checked update and exact readback")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        let read = try await session.readTextForEditing(row, in: page)
        guard let draft = owner.connectedDraft(for: row, in: page.folder, original: read.draft), let save = draft.originalSave
        else { throw Failure.invalid }
        try require(save.isAvailable() && draft.providerName == provider.name && draft.original.isAvailable()
            && (provider == .nextcloud ? draft.publication?.isAvailable() == true : draft.publication == nil),
            "The checked draft had the wrong original, copy or compare action")

        func sentOperations() async -> [String] {
            if let openCloud { return await openCloud.originalSaveLog }
            return await wire.originalSaveLog
        }

        func submit(_ value: TextDocumentValue, button title: String, remembering: Bool = false) async throws -> String? {
            let task = Task { try await save.save(value, window, { true }) }
            do {
                try await wait("Review \(provider.name) original save") { window.attachedSheet != nil }
                guard let view = window.attachedSheet?.contentView else { throw Failure.missingButton }
                let heading = "Save to \(provider.name) Original?"
                try require(UIVerification.viewTree(from: view).contains { ($0 as? NSTextField)?.stringValue == heading },
                    "Show the checked original review for the connected provider")
                guard let button = find(title, in: view), let remember = find("Skip this confirmation for this draft", in: view),
                      remember.state == .off else { throw Failure.missingButton }
                if remembering { remember.state = .on }
                button.performClick(nil)
                return try await task.value
            } catch {
                task.cancel()
                _ = await task.result
                throw error
            }
        }

        func saveWithoutReview(_ value: TextDocumentValue) async throws -> String? {
            var finished = false
            let task = Task {
                defer { finished = true }
                return try await save.save(value, window, { true })
            }
            do {
                try await wait("Save with the confirmation already checked for this draft") { finished || window.attachedSheet != nil }
                try require(finished && window.attachedSheet == nil, "The verified draft repeated its confirmation")
                return try await task.value
            } catch {
                task.cancel()
                _ = await task.result
                throw error
            }
        }

        let cancelled = try await submit(edited, button: "Cancel", remembering: true), afterCancel = await sentOperations()
        try require(cancelled == nil && afterCancel.isEmpty, "Cancel made a provider write")
        if provider == .nextcloud { await wire.refuseNextPostSaveListing() }
        let notice = try await submit(edited, button: "Save to Original", remembering: true)
        let log = await sentOperations()
        try require(notice?.contains("Saved and verified") == true && log == ["lock", "put", "unlock"],
            "The native original review failed or repeated a request")
        if provider == .nextcloud {
            let failures = await wire.postSaveListingFailures
            try require(failures == 1 && notice?.contains("Refresh") == true && owner.page?.id == page.id && !save.isAvailable(),
                "A failed listing did not hold the next Save until the verified revision is displayed")
            owner.refresh()
            try await wait("Refresh a verified Nextcloud original after a lost listing") {
                !owner.isLoading && owner.page?.id != page.id && save.isAvailable()
            }
        }
        let checkedOriginal = try await draft.original.read()
        try require(save.isAvailable() && draft.original.isAvailable() && checkedOriginal.encoded == edited.encoded,
            "The editor did not bind to the same checked original after refresh")
        let noChange = if provider == .nextcloud { try await submit(edited, button: "Save to Original", remembering: true) }
            else { try await saveWithoutReview(edited) }
        let afterNoChange = await sentOperations()
        try require(noChange == "There are no draft changes to send." && afterNoChange == log,
            "The next original review repeated the already saved changes")
        let second = if provider == .nextcloud { try await submit(editedAgain, button: "Save to Original", remembering: true) }
            else { try await saveWithoutReview(editedAgain) }
        let secondLog = await sentOperations(), secondOriginal = try await draft.original.read()
        try require(second?.contains("Saved and verified") == true && secondLog == log + log
            && secondOriginal.encoded == editedAgain.encoded, "The next edit did not use the verified revision")
        let latest: TextDocumentValue
        if provider == .nextcloud {
            latest = try .original(GeneratedNextcloudFileCopies.thirdEditedDraft)
            try require(try await saveWithoutReview(latest)?.contains("Saved and verified") == true,
                "The next verified revision did not remember the reviewed choice")
        } else { latest = editedAgain }
        let finalLog = await sentOperations(), finalOriginal = try await draft.original.read()
        try require(finalOriginal.encoded == latest.encoded && finalLog == (provider == .nextcloud ? log + log + log : log + log),
            "The last checked edit did not use one lock, update and unlock")

        if provider == .openCloud {
            save.resetConfirmation?()
        } else {
            let visit = browser.locationVisitID
            browser.navigate(to: .webDAV(page.folder))
            try await wait("Verify the same original in a new folder visit") {
                browser.locationVisitID != visit && !owner.isLoading && save.isAvailable()
            }
        }
        let revisit = try await submit(latest, button: "Cancel"), afterRevisit = await sentOperations()
        try require(revisit == nil && afterRevisit == finalLog, "A reset draft reused the earlier confirmation")
        let other = Data("A different generated revision.\n".utf8)
        if let openCloud { await openCloud.replaceContents(other) }
        else { await wire.setUploadRevision(other) }
        let previousPage = owner.page?.id
        owner.refresh()
        try await wait("Withhold original Save after another revision appears") {
            !owner.isLoading && owner.page?.id != previousPage && !save.isAvailable() && draft.original.isAvailable()
        }
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    private actor GeneratedOpenCloudOriginal {
        private let account = "33ae3b60-419b-4183-ada2-fe0a9bf72252"
        private let file = "2916683a-06ec-45de-9660-dc17081051d7"
        private var drive: String { "generated$" + account }
        private var root: String { "/dav/spaces/" + drive + "/" }
        private var name: String { root + "Original.txt" }
        private var byID: String { "/dav/spaces/" + drive + "!" + file + "/" }
        private var tag: String { "\"generated-\(revision)\"" }
        private var contents: Data
        private var revision = 1
        private var token: String?
        private(set) var originalSaveLog: [String] = []

        init(contents: Data) { self.contents = contents }

        func replaceContents(_ contents: Data) {
            self.contents = contents
            revision += 1
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> (Int, Data, String?, String?) {
            guard let url = request.url, url.host == "nextcloud-copy.example.test",
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated-user:generated-token".utf8).base64EncodedString()
            else { throw Failure.invalid }
            let path = address.path
            if address.query != nil {
                let graph = "/graph/v1beta1/drives/" + drive
                guard request.httpMethod == "GET", address.queryItems == [.init(name: "$count", value: "true")],
                      [graph + "/root/permissions", graph + "/items/" + drive + "!" + file + "/permissions"].contains(path)
                else { throw Failure.invalid }
                let count = #"{"@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"],"@odata.count":0}"#
                return (200, Data(count.utf8), nil, nil)
            }
            switch (request.httpMethod, path) {
            case ("GET", "/graph/v1.0/me"):
                return (200, Data(#"{"id":"\#(account)"}"#.utf8), nil, nil)
            case ("GET", "/graph/v1.0/me/drive"):
                let body = #"{"id":"\#(drive)","driveType":"personal","owner":{"user":{"id":"\#(account)"}},"root":{"id":"\#(drive)","webDavUrl":"https://nextcloud-copy.example.test\#(root)"}}"#
                return (200, Data(body.utf8), nil, nil)
            case ("PROPFIND", root):
                let children = request.value(forHTTPHeaderField: "Depth") == "1" ? properties(name) : ""
                return report(folderProperties + children)
            case ("PROPFIND", name):
                return report(properties(path))
            case ("PROPFIND", byID):
                return report(properties(path, lock: token.map { discovery($0, depth: "") } ?? ""))
            case ("GET", byID):
                guard statuses == [200], limit == contents.count, request.value(forHTTPHeaderField: "If-Match") == tag
                else { throw Failure.invalid }
                return (200, contents, tag, nil)
            case ("LOCK", byID):
                guard token == nil, request.value(forHTTPHeaderField: "If-Match") == tag,
                      request.value(forHTTPHeaderField: "Depth") == "0" else { throw Failure.invalid }
                let acquired = "urn:uuid:" + UUID().uuidString.lowercased()
                token = acquired
                originalSaveLog.append("lock")
                let body = "<d:prop xmlns:d=\"DAV:\">\(discovery(acquired, depth: "<d:depth>0</d:depth>"))</d:prop>"
                return (200, Data(body.utf8), nil, "<\(acquired)>")
            case ("PUT", byID):
                guard let token, let edited = request.httpBody, request.value(forHTTPHeaderField: "If-Match") == tag,
                      request.value(forHTTPHeaderField: "If") == "(<\(token)>)" else { throw Failure.invalid }
                replaceContents(edited)
                originalSaveLog.append("put")
                return (204, Data(), tag, drive + "!" + file)
            case ("UNLOCK", byID):
                guard let token, request.value(forHTTPHeaderField: "Lock-Token") == "<\(token)>" else { throw Failure.invalid }
                self.token = nil
                originalSaveLog.append("unlock")
                return (204, Data(), nil, nil)
            default: throw Failure.invalid
            }
        }

        private func discovery(_ token: String, depth: String) -> String {
            """
            <d:lockdiscovery><d:activelock><d:lockscope><d:exclusive/></d:lockscope><d:locktype><d:write/></d:locktype>
            \(depth)<d:timeout>Second-30</d:timeout><d:locktoken><d:href>\(token)</d:href></d:locktoken></d:activelock></d:lockdiscovery>
            """
        }

        private var folderProperties: String {
            row(root, identifier: drive + "!" + account, properties: "<d:resourcetype><d:collection/></d:resourcetype><o:permissions>RDNVCKZP</o:permissions>")
        }

        private func properties(_ path: String, lock: String = "") -> String {
            row(path, identifier: drive + "!" + file, properties: """
                <d:resourcetype/><d:getcontentlength>\(contents.count)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
                <o:permissions>RW</o:permissions>\(lock)
                """)
        }

        private func row(_ path: String, identifier: String, properties: String) -> String {
            """
            <d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)
            <o:fileid>\(identifier)</o:fileid><o:id>\(identifier)</o:id></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            """
        }

        private func report(_ rows: String) -> (Int, Data, String?, String?) {
            (207, Data("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\">\(rows)</d:multistatus>".utf8), nil, nil)
        }
    }

    private static func verifyNextcloudDraftCopy(in browser: BrowserViewController, owner: WebDAVTabController,
        session: WebDAVSession, wire: GeneratedNextcloudFileCopies, root: URL, original: Data) async throws {
        guard let page = owner.page, let source = page.items.first(where: { $0.name == "Upload.txt" }),
              let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        try await verifyProviderLocalDraft(in: browser, root: root, contents: original) { !owner.isLoading }
        let captured = try await session.readTextForEditing(source, in: page)
        guard let connected = owner.connectedDraft(for: source, in: page.folder, original: captured.draft),
              let publication = connected.publication else { throw Failure.invalid }
        try require(publication.provider == .nextcloud && publication.isAvailable()
            && connected.original.isAvailable(), "The checked Nextcloud draft lost its editor actions")
        try require(try await connected.original.read().encoded == original, "The Nextcloud comparison lost its original")
        let edited = try TextDocumentValue.original(GeneratedNextcloudFileCopies.editedDraft)
        let writes = await wire.putNames
        browser.operationNamePrompt = { _, _ in nil }
        try require(try await publication.publish(edited, window, nil, { true }) == nil, "Cancel reached Nextcloud publication")
        try require(await wire.putNames == writes, "Cancelling the draft copy sent a write")
        var editorCaptureIsCurrent = true
        browser.operationNamePrompt = { _, _ in
            editorCaptureIsCurrent = false
            return "Stale Draft.txt"
        }
        do {
            _ = try await publication.publish(edited, window, nil, { editorCaptureIsCurrent })
            throw Failure.invalid
        } catch WebDAVFailure.changed {}
        try require(await wire.putNames == writes, "Changing the editor capture during review uploaded stale text")
        browser.operationNamePrompt = { title, initial in
            title == "Publish New Nextcloud Copy" && initial == "Upload Copy.txt" ? "Edited.txt" : nil
        }
        let notice = try await publication.publish(edited, window, nil, { true })
        try require(notice?.contains("Published “Edited.txt”") == true && owner.page?.items.contains { $0.name == "Edited.txt" } == true,
            "The checked Nextcloud draft did not reach the browser")
        try require(await wire.putNames == writes + ["Edited.txt"], "The draft updated or resubmitted the wrong name")
        try require(try await connected.original.read().encoded == original, "Publishing the draft changed the original")
        let revised = Data("A newer generated server revision.\n".utf8)
        await wire.setUploadRevision(revised)
        let remote = try await connected.original.read()
        try require(remote.encoded == revised, "The editor comparison did not read the new revision of the same file")
        let labels = EditorComparisonWindow.Labels(title: "Compare with Nextcloud Original", source: source.name,
            left: "Nextcloud Original", right: "Local Editor Draft", detail: "Generated checked snapshots.", refresh: nil)
        let comparison = EditorComparisonWindow(relativeTo: window, settings: browser.settings, pointSize: 13, labels: labels) {
            throw Failure.invalid
        }
        let capture = EditorComparisonCapture(left: .init(text: remote.text, format: remote.format, language: .plain),
            right: .init(text: edited.text, format: edited.format, language: .plain), openedOriginal: captured.contents)
        try require(comparison.present(capture, visible: false), "The draft comparison did not accept the checked snapshots")
        do {
            try await wait("Publish the three-way cloud draft comparison") { !comparison.preparing }
            try require(comparison.position?.draftChange == .bothChanged && comparison.draftChangesCaption != nil
                && comparison.planForVerification?.before.encoded == revised && comparison.planForVerification?.current.encoded == edited.encoded,
                "The native comparison lost one of the three checked versions")
        } catch {
            await comparison.closeAndDrain()
            throw error
        }
        await comparison.closeAndDrain()
        let previousPage = owner.page?.id
        owner.refresh()
        try await wait("Keep Compare available and withhold publication from the changed original") {
            !owner.isLoading && owner.page?.id != previousPage && connected.original.isAvailable() && !publication.isAvailable()
        }
        try require(await wire.putNames == writes + ["Edited.txt"], "Comparing with a newer revision made a write")
        await wire.setUploadRevision(nil)
        owner.refresh()
        try await wait("Restore the generated file for the subsequent duplicate check") {
            !owner.isLoading && publication.isAvailable()
        }
    }

    private static func verifyNextcloudTags(in browser: BrowserViewController, owner: WebDAVTabController,
                                            wire: GeneratedNextcloudFileCopies) async throws {
        let command = #selector(BrowserViewController.browseNextcloudTags(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        owner.tagChoiceForVerification = { _ in nil }
        defer { owner.tagChoiceForVerification = nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The Nextcloud root did not offer Browse Tags")
        try await wait("Cancel Nextcloud Tag chooser") { !owner.isLoading }
        try require(await wire.tagReports == 0, "Cancelling the tag chooser sent a tagged-items request")
        owner.tagChoiceForVerification = { catalog in catalog.tags.first(where: { $0.name == "Fixture Tag" })?.id }
        try require(NSApp.sendAction(command, to: browser, from: item), "Nextcloud Browse Tags did not dispatch")
        try await wait("Present tagged Nextcloud files") {
            !owner.isLoading && owner.page?.folder.isTagSearch == true && owner.page?.items.map(\.name) == ["Upload.txt"]
        }
        owner.listing.selectSourceIndex(0)
        try require(await wire.tagReports == 1 && browser.statusContext.stringValue.contains("System tag")
            && !owner.canDownload && !owner.canEditLocalCopy && !owner.canCreateFileCopy
            && owner.table.contextMenuProvider?()?.item(withTitle: "Open Containing Folder") != nil,
            "The tagged result lost its containing-folder action or gained a file writer")
        browser.openSelection(nil)
        try await wait("Open the tagged item's actual folder") {
            guard !owner.isLoading, let page = owner.page, page.folder.isRoot, let index = owner.listing.selectedSourceIndex,
                  page.items.indices.contains(index) else { return false }
            return page.items[index].name == "Upload.txt"
        }
    }

    actor GeneratedNextcloudFileCopies {
        static let editedDraft = Data("Generated local editor changes.\n".utf8)
        static let secondEditedDraft = Data("More reviewed editor changes.\n".utf8)
        static let thirdEditedDraft = Data("More changes to the verified draft.\n".utf8)
        static let largeCopy = Data(repeating: 0x61, count: 5 << 20)
        let contents: Data
        var putNames: [String] = []
        var moveTargets: [String] = []
        var copyTargets: [String] = []
        var createdGroups: [String] = []
        var groupWrites: [String] = []
        var requests = 0
        var bodyReads = 0
        var versionReads = 0
        private(set) var versionLabelWrites = 0
        private var versionLabelXML: String?
        var tagReports = 0
        private(set) var tagMutations: [String] = []
        private(set) var trashReads = 0
        private var editableTagIsAssigned = false
        private let root: String
        private let tag = "\"generated-tag\""
        private var files: [String: Data]
        private let originalSaveFixture: Bool
        private let paneMoveFixture: Bool
        private let classicPermissions: Bool
        private let standardDAV: Bool
        private let uncertainFolderMember: String?
        private var originalLocked = false
        private var originalSaveRevision = 0
        private let originalToken = "opaquelocktoken:00000000-0000-4000-8000-000000000038"
        private(set) var originalSaveLog: [String] = []
        private var rejectsPostSaveListing = false
        private(set) var postSaveListingFailures = 0
        private var groups: [String: [String: Data]] = [:]
        private var movedFrom: [String: String] = [:]
        private var revisedUpload = false
        private var changesSiblingSource = false
        private var changesDownloadedFolder = false
        private let earlier: Data?
        private let removed: Data?
        private let removedFolder: Bool
        private let formerTrashLocation: String
        private var formerFolderChanged = false
        private var trashReplacement: (afterReads: Int, data: Data)?
        private struct StagedUpload {
            let target: String
            var acceptedBytes = 0
            var acceptedParts = 0
        }
        private var stagedUploads: [String: StagedUpload] = [:]
        private var chunkTargets = ["Chunked.bin", "Lost.bin", "Stopped.bin"]
        private(set) var chunkLog: [String] = []

        init(contents: Data, initialFiles: [String: Data] = [:], earlier: Data? = nil,
             initialFolders: [String: [String: Data]] = [:], removed: Data? = nil, originalSaveFixture: Bool = false,
             paneMoveFixture: Bool = false, classicPermissions: Bool = false, standardDAV: Bool = false, removedFolder: Bool = false,
             uncertainFolderMember: String? = nil, formerTrashLocation: String = "Deleted.txt") {
            self.contents = contents
            files = initialFiles
            self.earlier = earlier
            groups = initialFolders
            self.removed = removed
            self.removedFolder = removedFolder
            self.originalSaveFixture = originalSaveFixture
            self.paneMoveFixture = paneMoveFixture
            self.classicPermissions = classicPermissions
            self.standardDAV = standardDAV
            self.uncertainFolderMember = uncertainFolderMember
            self.formerTrashLocation = formerTrashLocation
            root = standardDAV ? "/" : "/remote.php/dav/files/generated-uid/"
        }
        var hasExactDuplicate: Bool { files["Upload.txt"] == contents && files["Duplicated.txt"] == contents }
        var hasExactSiblingCopy: Bool { files["Source.txt"] == contents && groups["Complete"]?["A.txt"] == contents }
        var hasExactFolderPaneCopy: Bool {
            groups["SourceFolder"] == ["A.txt": contents] && groups["SourceFolder/Parts"] == ["B.txt": contents]
                && groups["SourceFolder/Empty"] == [:] && groups["Incoming/Copied"] == groups["SourceFolder"]
                && groups["Incoming/Copied/Parts"] == groups["SourceFolder/Parts"] && groups["Incoming/Copied/Empty"] == [:]
        }
        var hasExactFolderDuplicate: Bool {
            groups["Duplicated"] == groups["SourceFolder"] && groups["Duplicated/Parts"] == groups["SourceFolder/Parts"]
                && groups["Duplicated/Empty"] == [:] && hasExactFolderPaneCopy
        }
        var hasExactPaneMove: Bool { files["Source.txt"] == nil && groups["Complete"]?["Source.txt"] == contents }
        var hasExactTrashPaneCopy: Bool { removed != nil && files["Deleted.txt"] == nil && groups["Complete"]?["A.txt"] == removed }
        var hasExactVersionCopy: Bool { earlier != nil && files["Source.txt"] == contents && files["Recovered.txt"] == earlier }
        func folderContents(_ name: String) -> [String: Data]? { groups[name] }
        func fileContents(_ name: String) -> Data? { files[name] }
        func setFormerFolderChanged(_ changed: Bool) { formerFolderChanged = changed }
        func refuseNextPostSaveListing() { rejectsPostSaveListing = true }
        var verifiedChunkedFiles: [String] { files.filter { $0.value == contents }.keys.sorted() }

        func setTrashReplacement(_ bytes: Data?) {
            trashReplacement = bytes.map { (afterReads: trashReads + 2, data: $0) }
        }

        func setUploadRevision(_ revision: Data?) {
            if files["Upload.txt"] != nil {
                revisedUpload = revision != nil
                files["Upload.txt"] = revision ?? contents
            }
        }

        func prepareStreamedSiblingCopies() {
            chunkTargets = ["Complete/B.txt", "Complete/A.txt"]
            changesSiblingSource = true
        }

        func allowUnchangedSiblingSource() { changesSiblingSource = false }

        func prepareStreamedS3Copies() { chunkTargets = ["Stopped.bin", "Chunked.bin"] }

        func changeDownloadFolderAfterBody(_ changes: Bool) {
            changesDownloadedFolder = changes
            if !changes { groups["Complete"]?.removeValue(forKey: "Extra.txt") }
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> (Int, Data, String?, String?) {
            guard let url = request.url, url.host == "nextcloud-copy.example.test" else { throw WebDAVFailure.changed }
            if standardDAV {
                guard request.httpMethod == "PROPFIND" || request.httpMethod == "GET",
                      request.value(forHTTPHeaderField: "Authorization") == "Basic "
                          + Data("generated-login:generated-app-password".utf8).base64EncodedString(),
                      request.httpBody.map({ !String(decoding: $0, as: UTF8.self).contains("owncloud") }) != false
                else { throw WebDAVFailure.changed }
            }
            requests += 1
            let path = url.path
            switch (request.httpMethod, path) {
            case ("POST", "/index.php/login/v2"):
                return (200, Data(#"{"poll":{"token":"generated","endpoint":"https://nextcloud-copy.example.test/index.php/login/v2/poll"},"login":"https://nextcloud-copy.example.test/index.php/login/v2/flow/generated"}"#.utf8), nil, nil)
            case ("POST", "/index.php/login/v2/poll"):
                return (200, Data(#"{"server":"https://nextcloud-copy.example.test","loginName":"generated-login","appPassword":"generated-app-password"}"#.utf8), nil, nil)
            case ("GET", "/ocs/v1.php/cloud/user"):
                return (200, Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated-uid"}}}"#.utf8), nil, nil)
            default: break
            }
            let uploads = "/remote.php/dav/uploads/generated-uid/"
            if path.hasPrefix(uploads) {
                return try acceptChunkRequest(request, suffix: String(path.dropFirst(uploads.count)), statuses: statuses, limit: limit)
            }
            let trash = "/remote.php/dav/trashbin/generated-uid/trash/"
            if removedFolder, path == String(trash.dropLast()) || path.hasPrefix(trash) {
                return try sendTrashFolder(request, root: trash, path: path, statuses: statuses, limit: limit)
            }
            let deleted = trash + "Deleted.txt.d1725000000"
            if let removed, path == deleted || path == trash || path == String(trash.dropLast()) {
                guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true else {
                    throw WebDAVFailure.changed
                }
                if request.httpMethod == "GET", path == deleted {
                    guard request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                          request.value(forHTTPHeaderField: "If-Match") == nil, limit == removed.count
                    else { throw WebDAVFailure.changed }
                    trashReads += 1
                    let bytes = trashReplacement.flatMap { trashReads > $0.afterReads ? $0.data : nil } ?? removed
                    return (200, bytes, nil, nil)
                }
                guard request.httpMethod == "PROPFIND", statuses == [207] else { throw WebDAVFailure.changed }
                let depth = path == deleted ? "0" : "1"
                guard request.value(forHTTPHeaderField: "Depth") == depth else { throw WebDAVFailure.changed }
                func row(_ href: String, _ properties: String) -> String {
                    "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                }
                let file = row(deleted, "<d:resourcetype/><d:getcontentlength>\(removed.count)</d:getcontentlength><d:getetag>unquoted-tag</d:getetag>"
                    + "<o:fileid>51</o:fileid><o:id>00000051oc-generated</o:id><nc:trashbin-filename>Deleted.txt</nc:trashbin-filename>"
                    + "<nc:trashbin-original-location>\(formerTrashLocation)</nc:trashbin-original-location><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>")
                let rows = path == deleted ? file : row(trash, "<d:resourcetype><d:collection/></d:resourcetype>") + file
                return (207, Data(("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\">"
                    + rows + "</d:multistatus>").utf8), nil, nil)
            }
            let versionSource = originalSaveFixture && files["Upload.txt"] != nil
                ? (name: "Upload.txt", id: 12) : (name: "Source.txt", id: 21)
            let versionRoot = classicPermissions ? "/remote.php/dav/meta/\(versionSource.id)/v/"
                : "/remote.php/dav/versions/generated-uid/versions/\(versionSource.id)/"
            let isVersionRoot = path == versionRoot || path == String(versionRoot.dropLast())
            if let earlier, isVersionRoot || path.hasPrefix(versionRoot) {
                let stamp = "1725000000", live = "1750000000"
                let earlierTag = classicPermissions ? "\"earlier-version\"" : stamp
                guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true else {
                    throw WebDAVFailure.changed
                }
                if request.httpMethod == "GET", path == versionRoot + stamp {
                    guard request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                          request.value(forHTTPHeaderField: "If-Match") == (classicPermissions ? earlierTag : nil),
                          limit == earlier.count else { throw WebDAVFailure.changed }
                    versionReads += 1
                    return (200, earlier, earlierTag, nil)
                }
                func row(_ id: String, _ properties: String) -> String {
                    "<d:response><d:href>\(versionRoot + id)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                }
                if request.httpMethod == "PROPPATCH", path == versionRoot + stamp {
                    let proposed = "QA &amp; review"
                    guard paneMoveFixture, statuses == [207], limit == 16 << 10, versionLabelWrites == 0,
                          request.value(forHTTPHeaderField: "If-Match") == stamp,
                          request.httpBody.map({ String(decoding: $0, as: UTF8.self) })?.contains("<nc:version-label>\(proposed)</nc:version-label>") == true
                    else { throw WebDAVFailure.changed }
                    versionLabelXML = proposed
                    versionLabelWrites += 1
                    let changed = row(stamp, "<nc:version-label/>")
                    return (207, Data("<d:multistatus xmlns:d=\"DAV:\" xmlns:nc=\"http://nextcloud.org/ns\">\(changed)</d:multistatus>".utf8), nil, nil)
                }
                guard request.httpMethod == "PROPFIND", statuses == [207] else { throw WebDAVFailure.changed }
                func version(_ id: String, bytes: Int) -> String {
                    let label = paneMoveFixture && id == stamp ? "<nc:version-label>\(versionLabelXML ?? "")</nc:version-label>" : ""
                    let tag = id == stamp ? earlierTag : "\"current-version\""
                    let modified = id == stamp ? "Fri, 30 Aug 2024 06:40:00 GMT" : "Sun, 15 Jun 2025 15:06:40 GMT"
                    return row(id, "<d:resourcetype/><d:getetag>\(classicPermissions ? tag : id)</d:getetag>"
                        + "<d:getcontentlength>\(bytes)</d:getcontentlength>\(label)<d:getlastmodified>\(modified)</d:getlastmodified>")
                }
                let old = version(stamp, bytes: earlier.count)
                let entries = if isVersionRoot && request.value(forHTTPHeaderField: "Depth") == "1" {
                    row("", "<d:resourcetype><d:collection/></d:resourcetype>") + old + version(live, bytes: contents.count)
                } else if path == versionRoot + stamp && request.value(forHTTPHeaderField: "Depth") == "0" { old }
                else { throw WebDAVFailure.changed }
                let response = "<d:multistatus xmlns:d=\"DAV:\" xmlns:nc=\"http://nextcloud.org/ns\">\(entries)</d:multistatus>"
                return (207, Data(response.utf8), nil, nil)
            }
            let assigned = "/remote.php/dav/systemtags-assigned/"
            if (path == assigned || path == String(assigned.dropLast())), request.httpMethod == "PROPFIND" {
                guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true,
                      request.value(forHTTPHeaderField: "Depth") == "1", statuses == [207] else { throw WebDAVFailure.changed }
                let rows = """
                <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                <d:response><d:href>\(assigned)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                <d:response><d:href>/remote.php/dav/systemtags/7</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><o:id>7</o:id><o:display-name>Fixture Tag</o:display-name><o:user-visible>true</o:user-visible></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
                return (207, Data(rows.utf8), nil, nil)
            }
            let availableTags = "/remote.php/dav/systemtags", mappedTags = "/remote.php/dav/systemtags-relations/files/21"
            if path == availableTags || path == availableTags + "/" || path.hasPrefix(availableTags + "/")
                || path == mappedTags || path.hasPrefix(mappedTags + "/") {
                return try editTags(request, path: path.hasSuffix("/") ? String(path.dropLast()) : path, catalog: availableTags,
                    relations: mappedTags, statuses: statuses, limit: limit)
            }
            guard path == String(root.dropLast()) || path.hasPrefix(root),
                  request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true else { throw WebDAVFailure.changed }
            let name = path.hasPrefix(root) ? String(path.dropFirst(root.count)) : ""
            let ownership: String
            if paneMoveFixture || originalSaveFixture && classicPermissions,
               let body = request.httpBody.map({ String(decoding: $0, as: UTF8.self) }), body.contains("<oc:owner-id/>") {
                guard body.contains("<nc:mount-type/>") != classicPermissions else { throw WebDAVFailure.changed }
                ownership = "<o:owner-id>generated-uid</o:owner-id><o:share-types/>" + (classicPermissions ? "" : "<n:mount-type/>")
            } else { ownership = "" }
            func number(_ name: String) -> Int {
                ["Blank.txt": 11, "Upload.txt": 12, "Pasted.txt": 13, "Edited.txt": 14, "Duplicated.txt": 16,
                 "Batch-A.txt": 17, "Batch-B.txt": 18, "OneDrive.txt": 19, "Large.bin": 24,
                 "Source.txt": 21, "Occupied.txt": 22, "Uncertain.txt": 23, "Recovered.txt": 25, "S3.txt": 26, "FromDropbox.txt": 27, "Draft.txt": 28,
                 "CurrentDraft.py": 29, "Drive Copy.txt": 30, "Drive Copy.docx": 47, "Occupied.docx": 48,
                 "pCloud Copy.bin": 49, "Occupied.bin": 50,
                 "Chunked.bin": 71, "Lost.bin": 72, "Stopped.bin": 73,
                 "Complete/A.txt": 41, "Complete/B.txt": 42, "Complete/C.txt": 43, "Complete/Docs/C.txt": 44,
                 "Interrupted/A.txt": 51, "Interrupted/B.txt": 52, "Interrupted/Docs/C.txt": 53,
                 "Complete/Docs/Parts/C.txt": 45, "Interrupted/Docs/Parts/C.txt": 54,
                 "FolderReview/A.txt": 61, "FolderReview/B.txt": 62,
                 "SourceFolder/A.txt": 82, "SourceFolder/Parts/B.txt": 83,
                 "Incoming/Copied/A.txt": 86, "Incoming/Copied/Parts/B.txt": 87,
                 "Duplicated/A.txt": 95, "Duplicated/Parts/B.txt": 96, "Reports/A.txt": 98,
                 "Reports/B.txt": 99][movedFrom[name] ?? name] ?? 15
            }
            func identifier(_ name: String) -> String { "000000\(number(name))oc-generated" }
            func validator(_ name: String) -> String {
                if name == "Upload.txt" {
                    if originalSaveFixture, originalLocked, !classicPermissions { return "\"generated-lease\"" }
                    if revisedUpload { return "\"next-revision\"" }
                    if originalSaveFixture, originalSaveRevision > 0 { return "\"saved-\(originalSaveRevision)\"" }
                }
                if name == "Source.txt", changesSiblingSource, chunkLog.contains("part Complete/B.txt") { return "\"next-revision\"" }
                return tag
            }
            func row(_ name: String, size: Int, extra: String = "") -> String {
                let time = name == versionSource.name && earlier != nil
                    ? "<d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>" : ""
                let permissions = classicPermissions ? "RDNVW" : "GDNRVW"
                let identity = standardDAV ? "" : "<o:id>\(identifier(name))</o:id><o:fileid>\(number(name))</o:fileid><o:permissions>\(permissions)</o:permissions>"
                var uri = URLComponents()
                uri.path = root + name
                let href = uri.percentEncodedPath.replacingOccurrences(of: "&", with: "&amp;")
                return "<d:response><d:href>\(href)</d:href><d:propstat><d:prop><d:resourcetype/>\(identity)<d:getetag>\(validator(name))</d:getetag><d:getcontentlength>\(size)</d:getcontentlength>\(extra)\(time)\(ownership)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            func dav(_ content: String) -> (Int, Data, String?, String?) {
                (207, Data("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\" xmlns:n=\"http://nextcloud.org/ns\">\(content)</d:multistatus>".utf8), nil, nil)
            }
            let knownGroups = ["Complete": 31, "Interrupted": 32, "Complete/Docs": 33, "Complete/Empty": 34,
                "Interrupted/Docs": 35, "Interrupted/Empty": 36, "FolderReview": 37, "FolderReview/Docs": 38, "FolderReview/Empty": 39,
                "Complete/Docs/Parts": 46, "Interrupted/Docs/Parts": 55,
                "SourceFolder": 81, "Incoming": 84, "Incoming/Copied": 85, "SourceFolder/Empty": 88, "SourceFolder/Parts": 89,
                "Incoming/Copied/Empty": 90, "Incoming/Copied/Parts": 91, "Duplicated": 92, "Duplicated/Empty": 93,
                "Duplicated/Parts": 94, "Reports": 97, "Nested": 101, "Nested/Child": 102]
            func folderRow(_ group: String) -> String {
                let number = group == "Reports" && formerFolderChanged ? 197 : knownGroups[group] ?? 40
                let href = group.isEmpty ? root : root + group + "/"
                let identity = standardDAV ? "" : "<o:permissions>RCK</o:permissions><o:fileid>\(number)</o:fileid><o:id>000000\(number)oc-generated</o:id>"
                return "<d:response><d:href>\(href)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>\(identity)\(ownership)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            func parentPath(of name: String) -> String { name.split(separator: "/").dropLast().joined(separator: "/") }
            func subfolderRows(in parent: String) -> String {
                groups.keys.filter { parentPath(of: $0) == parent }.sorted().map(folderRow).joined()
            }
            let components = name.split(separator: "/").map(String.init)
            let resolvedName = components.joined(separator: "/")
            let group = knownGroups[resolvedName] == nil ? parentPath(of: name) : resolvedName
            if let groupID = knownGroups[group] {
                let member = group == resolvedName ? nil : components.last
                switch request.httpMethod {
                case "MKCOL" where member == nil:
                    let parent = parentPath(of: group)
                    guard groups[group] == nil, parent.isEmpty || groups[parent] != nil,
                          request.value(forHTTPHeaderField: "If-None-Match") == "*", statuses.isEmpty, limit == 0
                    else { throw WebDAVFailure.changed }
                    groups[group] = [:]
                    createdGroups.append(group)
                    return (group == "FolderReview/Docs" ? 503 : 201, Data(), nil, "000000\(groupID)oc-generated")
                case "PROPFIND":
                    guard let files = groups[group] else { return (404, Data(), nil, nil) }
                    if let member {
                        guard let bytes = files[member] else { return (404, Data(), nil, nil) }
                        return dav(row(group + "/" + member, size: bytes.count))
                    }
                    let children = request.value(forHTTPHeaderField: "Depth") == "1" ? files.keys.sorted().map {
                        row(group + "/" + $0, size: files[$0]?.count ?? 0)
                    }.joined() + subfolderRows(in: group) : ""
                    return dav(folderRow(group) + children)
                case "PUT":
                    guard let member, ["A.txt", "B.txt", "C.txt"].contains(member), let files = groups[group], files[member] == nil,
                          request.value(forHTTPHeaderField: "If-None-Match") == "*", statuses.isEmpty, limit == 0, request.httpBody == contents
                    else { throw WebDAVFailure.changed }
                    let path = group + "/" + member
                    groupWrites.append(path)
                    groups[group]?[member] = contents
                    return (path == "Interrupted/Docs/C.txt" || path == "Interrupted/Docs/Parts/C.txt" || path == uncertainFolderMember ? 503 : 201,
                        Data(), nil, identifier(path))
                case "GET":
                    guard let member, let body = groups[group]?[member], request.value(forHTTPHeaderField: "If-Match") == tag,
                          request.value(forHTTPHeaderField: "Accept-Encoding") == "identity", limit == body.count else { throw WebDAVFailure.changed }
                    bodyReads += 1
                    if changesDownloadedFolder && group == "Complete" && member == "B.txt" {
                        groups[group]?["Extra.txt"] = Data("A late generated member".utf8)
                    }
                    return (200, body, tag, nil)
                default: throw WebDAVFailure.changed
                }
            }
            if originalSaveFixture, name == "Upload.txt", let data = files[name] {
                let lockHeader = "<\(originalToken)>"
                switch request.httpMethod {
                case "PROPFIND" where request.httpBody.map({ String(decoding: $0, as: UTF8.self).contains("<d:lockdiscovery/>") }) == true:
                    var extras = classicPermissions ? ""
                        : "<o:owner-id>generated-uid</o:owner-id><o:share-types/><n:mount-type/><n:lock>\(originalLocked ? "1" : "")</n:lock>"
                    if originalLocked {
                        if !classicPermissions { extras += "<n:lock-owner-type>2</n:lock-owner-type><n:lock-timeout>30</n:lock-timeout>" }
                        extras += """
                            <d:lockdiscovery><d:activelock><d:lockscope><d:exclusive/></d:lockscope><d:locktype><d:write/></d:locktype>
                            <d:lockroot><d:href>\(path)</d:href></d:lockroot><d:depth>\(classicPermissions ? "0" : "infinity")</d:depth><d:timeout>Second-30</d:timeout>
                            <d:locktoken><d:href>\(originalToken)</d:href></d:locktoken></d:activelock></d:lockdiscovery>
                            """
                    } else { extras += "<d:lockdiscovery/>" }
                    return dav(row(name, size: data.count, extra: extras))
                case "LOCK":
                    guard !originalLocked, request.value(forHTTPHeaderField: "If-Match") == validator(name),
                          request.value(forHTTPHeaderField: "Depth") == "0", request.value(forHTTPHeaderField: "Timeout") == "Second-30"
                    else { throw WebDAVFailure.changed }
                    originalLocked = true
                    originalSaveLog.append("lock")
                    return (200, Data(), nil, lockHeader)
                case "PUT":
                    let drafts = [Self.editedDraft, Self.secondEditedDraft, Self.thirdEditedDraft]
                    guard drafts.indices.contains(originalSaveRevision) else { throw WebDAVFailure.changed }
                    let expected = drafts[originalSaveRevision]
                    guard originalLocked, request.value(forHTTPHeaderField: "If") == "(\(lockHeader))",
                          request.value(forHTTPHeaderField: "If-Match") == validator(name), request.httpBody == expected
                    else { throw WebDAVFailure.changed }
                    files[name] = expected
                    if classicPermissions { originalSaveRevision += 1 }
                    originalSaveLog.append("put")
                    return (204, Data(), validator(name), nil)
                case "UNLOCK":
                    guard originalLocked, request.value(forHTTPHeaderField: "Lock-Token") == lockHeader else { throw WebDAVFailure.changed }
                    originalLocked = false
                    if !classicPermissions { originalSaveRevision += 1 }
                    originalSaveLog.append("unlock")
                    return (204, Data(), nil, nil)
                default: break
                }
            }
            switch request.httpMethod {
            case "PROPFIND":
                if rejectsPostSaveListing, originalSaveFixture, originalSaveRevision == 1, !originalLocked,
                   name.isEmpty, request.value(forHTTPHeaderField: "Depth") == "1" {
                    rejectsPostSaveListing = false
                    postSaveListingFailures += 1
                    return (503, Data(), nil, nil)
                }
                let entries: String
                if name.isEmpty {
                    entries = (standardDAV ? folderRow("") : "<d:response><d:href>\(root)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><o:permissions>RCK</o:permissions><o:fileid>10</o:fileid><o:id>00000010oc-generated</o:id><d:getetag>\(tag)</d:getetag>\(ownership)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
                        + (request.value(forHTTPHeaderField: "Depth") == "1" ?
                            files.keys.sorted().map { row($0, size: files[$0]?.count ?? 0) }.joined() + subfolderRows(in: "") : "")
                } else if let bytes = files[name] { entries = row(name, size: bytes.count) }
                else { return (404, Data(), nil, nil) }
                return dav(entries)
            case "PUT":
                let expected = name == "Recovered.txt" ? earlier
                    : ["Blank.txt": Data(), "Edited.txt": Self.editedDraft, "Large.bin": Self.largeCopy][name] ?? contents
                guard ["Blank.txt", "Upload.txt", "Pasted.txt", "Unconfirmed.txt", "Edited.txt", "Batch-A.txt", "Batch-B.txt",
                       "OneDrive.txt", "Large.bin", "Recovered.txt", "S3.txt", "FromDropbox.txt", "Drive Copy.txt", "Drive Copy.docx",
                       "pCloud Copy.bin"].contains(name),
                      !putNames.contains(name),
                      request.value(forHTTPHeaderField: "If-None-Match") == "*", statuses.isEmpty, limit == 0,
                      let body = request.httpBody, body == expected
                else { throw WebDAVFailure.changed }
                putNames.append(name)
                if name == "Unconfirmed.txt" { return (503, Data(), nil, nil) }
                files[name] = body
                return (201, Data(), nil, identifier(name))
            case "MOVE":
                let destinations = ["Source.txt": paneMoveFixture ? "Complete/Source.txt" : "Moved.txt", "Uncertain.txt": "Review.txt"]
                guard let target = destinations[name], !moveTargets.contains(target), files[target] == nil,
                      !paneMoveFixture || (groups["Complete"] != nil && groups["Complete"]?[name] == nil),
                      request.value(forHTTPHeaderField: "Destination") == "https://nextcloud-copy.example.test" + root + target,
                      request.value(forHTTPHeaderField: "If-Match") == tag, request.value(forHTTPHeaderField: "Overwrite") == "F",
                      request.httpBody == nil && statuses.isEmpty && limit == 0,
                      let body = files.removeValue(forKey: name) else { throw WebDAVFailure.changed }
                movedFrom[target] = name
                if paneMoveFixture { groups["Complete"]?[name] = body }
                else { files[target] = body }
                moveTargets.append(target)
                return target == "Review.txt" ? (503, Data(), nil, nil) : (201, Data(), nil, identifier(target))
            case "COPY":
                if classicPermissions, groups["Complete"] != nil {
                    guard name == "Source.txt", let body = files[name], request.httpBody == nil, statuses.isEmpty, limit == 0,
                          request.value(forHTTPHeaderField: "If-Match") == tag,
                          request.value(forHTTPHeaderField: "Overwrite") == "F",
                          let member = ["A.txt", "B.txt"].first(where: {
                              request.value(forHTTPHeaderField: "Destination")
                                  == "https://nextcloud-copy.example.test" + root + "Complete/" + $0
                          }), groups["Complete"]?[member] == nil else { throw WebDAVFailure.changed }
                    let target = "Complete/" + member
                    groups["Complete"]?[member] = body
                    copyTargets.append(target)
                    return (member == "B.txt" ? 503 : 201, Data(), nil, identifier(target))
                }
                let target = "Duplicated.txt"
                let original = classicPermissions ? "Source.txt" : "Upload.txt"
                guard name == original, files[target] == nil, let body = files[name], request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Destination") == "https://nextcloud-copy.example.test" + root + target,
                      request.value(forHTTPHeaderField: "If-Match") == tag, request.value(forHTTPHeaderField: "Overwrite") == "F",
                      statuses.isEmpty, limit == 0 else { throw WebDAVFailure.changed }
                files[target] = body
                copyTargets.append(target)
                return (201, Data(), nil, identifier(target))
            case "REPORT":
                guard name.isEmpty, statuses == [207], let body = files["Upload.txt"],
                      request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:systemtag>7</oc:systemtag>") == true
                else { throw WebDAVFailure.changed }
                tagReports += 1
                let extras = #"<n:system-tags><n:system-tag o:id="7">Fixture Tag</n:system-tag></n:system-tags>"#
                return (207, Data("<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\" xmlns:n=\"http://nextcloud.org/ns\">\(row("Upload.txt", size: body.count, extra: extras))</d:multistatus>".utf8), nil, nil)
            case "GET":
                bodyReads += 1
                guard let body = files[name], request.value(forHTTPHeaderField: "If-Match") == validator(name), limit == body.count else {
                    throw WebDAVFailure.changed
                }
                return (200, body, validator(name), nil)
            default: throw WebDAVFailure.changed
            }
        }

        private func sendTrashFolder(_ request: URLRequest, root: String, path: String, statuses: Set<Int>, limit: Int) throws
            -> (Int, Data, String?, String?) {
            guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true else { throw Failure.invalid }
            let selected = root + "DeletedFolder.d1725000000"
            let reports = selected + "/Reports", empty = reports + "/Empty"
            let result = reports + "/Result.txt", zero = reports + "/Zero.txt"
            if request.httpMethod == "GET" && (path == result || path == zero) {
                let body = path == result ? contents : Data()
                guard statuses == [200], limit == body.count, request.value(forHTTPHeaderField: "If-Match") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw Failure.invalid }
                trashReads += 1
                return (200, body, nil, nil)
            }
            guard request.httpMethod == "PROPFIND", statuses == [207] else { throw Failure.invalid }
            let depth = request.value(forHTTPHeaderField: "Depth")
            let key = path.hasSuffix("/") ? String(path.dropLast()) : path
            func row(_ href: String, name: String, id: Int, bytes: Int?) -> String {
                let kind = bytes.map { "<d:resourcetype/><d:getcontentlength>\($0)</d:getcontentlength>" }
                    ?? "<d:resourcetype><d:collection/></d:resourcetype>"
                return """
                    <d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(kind)
                    <o:fileid>\(id)</o:fileid><o:id>oc-generated-\(id)</o:id><d:getetag>unquoted-node-\(id)</d:getetag>
                    <nc:trashbin-filename>\(name)</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>
                    <nc:trashbin-original-location>Previous/\(name)</nc:trashbin-original-location>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    """
            }
            let folder = row(selected + "/", name: "DeletedFolder", id: 61, bytes: nil)
            let reportsRow = row(reports + "/", name: "Reports", id: 62, bytes: nil)
            let emptyRow = row(empty + "/", name: "Empty", id: 63, bytes: nil)
            let file = row(result, name: "Result.txt", id: 64, bytes: contents.count)
            let zeroRow = row(zero, name: "Zero.txt", id: 65, bytes: 0)
            let rows: String
            switch (key, depth) {
            case (String(root.dropLast()), "1"): rows = row(root, name: "Trash", id: 60, bytes: nil) + folder
            case (selected, "1"): rows = folder + reportsRow
            case (selected, "0"): rows = folder
            case (reports, "1"): rows = reportsRow + file + emptyRow + zeroRow
            case (empty, "1"): rows = emptyRow
            case (result, "0"): rows = file
            case (zero, "0"): rows = zeroRow
            default: throw Failure.invalid
            }
            let xml = "<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\" xmlns:nc=\"http://nextcloud.org/ns\">"
                + rows + "</d:multistatus>"
            return (207, Data(xml.utf8), nil, nil)
        }

        private func acceptChunkRequest(_ request: URLRequest, suffix: String, statuses: Set<Int>, limit: Int)
            throws -> (Int, Data, String?, String?) {
            let components = suffix.split(separator: "/", omittingEmptySubsequences: false)
            let origin = "https://nextcloud-copy.example.test"
            let maxChunk = classicPermissions ? 2 << 20 : 6 << 20
            let stagedTag = "\"checked-stage\""
            guard let folder = components.first, folder.hasPrefix("traverse-"),
                  let id = UUID(uuidString: String(folder.dropFirst("traverse-".count))),
                  folder == "traverse-" + id.uuidString.lowercased(),
                  request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true
            else { throw WebDAVFailure.changed }
            let stage = String(folder)
            if request.httpMethod == "PROPFIND" {
                guard components.count == 2, components[1] == ".file", let upload = stagedUploads[stage],
                      upload.acceptedBytes == uploadBody(for: upload.target).count, request.value(forHTTPHeaderField: "Depth") == "0",
                      request.value(forHTTPHeaderField: "Destination") == nil, statuses == [207] else { throw WebDAVFailure.changed }
                let response = """
                    <d:multistatus xmlns:d="DAV:"><d:response><d:href>/remote.php/dav/uploads/generated-uid/\(stage)/.file</d:href>
                    <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>\(upload.acceptedBytes)</d:getcontentlength>
                    <d:getetag>\(stagedTag)</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
                    </d:response></d:multistatus>
                    """
                return (207, Data(response.utf8), nil, nil)
            }
            guard statuses.isEmpty, limit == 0 else { throw WebDAVFailure.changed }
            if request.httpMethod == "MKCOL", components.count == 1,
               request.value(forHTTPHeaderField: "If-None-Match") == "*", request.httpBody == nil, stagedUploads[stage] == nil,
               request.value(forHTTPHeaderField: "Destination") == nil, let target = chunkTargets.first,
               request.value(forHTTPHeaderField: "OC-Total-Length") == String(uploadBody(for: target).count) {
                chunkTargets.removeFirst()
                stagedUploads[stage] = .init(target: target)
                chunkLog.append("start " + target)
                return (201, Data(), nil, nil)
            }
            guard components.count == 2, var upload = stagedUploads[stage] else { throw WebDAVFailure.changed }
            let target = upload.target
            let body = uploadBody(for: target)
            guard request.value(forHTTPHeaderField: "OC-Total-Length") == String(body.count) else { throw WebDAVFailure.changed }
            if request.httpMethod == "PUT", let part = request.httpBody, !part.isEmpty, upload.acceptedBytes < body.count,
               components[1] == String(format: "%05d", upload.acceptedParts + 1),
               part.count == min(maxChunk, body.count - upload.acceptedBytes),
               part.elementsEqual(body[upload.acceptedBytes..<(upload.acceptedBytes + part.count)]),
               request.value(forHTTPHeaderField: "If-None-Match") == "*", request.value(forHTTPHeaderField: "Destination") == nil {
                upload.acceptedParts += 1
                upload.acceptedBytes += part.count
                stagedUploads[stage] = upload
                chunkLog.append("part " + target)
                return (201, Data(), nil, nil)
            }
            let possible = ["Chunked.bin": "00000071oc-generated", "Lost.bin": "00000072oc-generated", "Stopped.bin": "00000073oc-generated",
                "Recovered.txt": "00000025oc-generated", "Uncertain.txt": "00000023oc-generated", "Draft.txt": "00000028oc-generated",
                "CurrentDraft.py": "00000029oc-generated",
                "Blank.txt": "00000011oc-generated", "Unconfirmed.txt": "00000015oc-generated",
                "Complete/A.txt": "00000041oc-generated", "Complete/B.txt": "00000042oc-generated",
                "Complete/Docs/Parts/C.txt": "00000045oc-generated", "Interrupted/A.txt": "00000051oc-generated",
                "Interrupted/B.txt": "00000052oc-generated", "Interrupted/Docs/Parts/C.txt": "00000054oc-generated"]
            let destinationComponents = target.split(separator: "/").map(String.init)
            let destinationGroup = destinationComponents.dropLast().joined(separator: "/")
            let member = destinationComponents.last ?? ""
            let vacant = destinationGroup.isEmpty ? files[target] == nil : groups[destinationGroup].map { $0[member] == nil } == true
            guard request.httpMethod == "MOVE", components[1] == ".file", request.httpBody == nil, vacant,
                  upload.acceptedBytes == body.count, request.value(forHTTPHeaderField: "Overwrite") == "F",
                  request.value(forHTTPHeaderField: "If-Match") == stagedTag,
                  request.value(forHTTPHeaderField: "Destination") == origin + root + target, let fileID = possible[target]
            else { throw WebDAVFailure.changed }
            stagedUploads.removeValue(forKey: stage)
            if !destinationGroup.isEmpty { groups[destinationGroup]?[member] = body }
            else { files[target] = body }
            chunkLog.append("publish " + target)
            return (target == "Lost.bin" || target == "Unconfirmed.txt" || target == uncertainFolderMember ? 503 : 201, Data(), nil, fileID)
        }

        private func uploadBody(for target: String) -> Data {
            if let earlier, target == "Recovered.txt" || target == "Uncertain.txt" { return earlier }
            return contents
        }

        private func editTags(_ request: URLRequest, path: String, catalog: String, relations: String,
                              statuses: Set<Int>, limit: Int) throws -> (Int, Data, String?, String?) {
            guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true else { throw WebDAVFailure.changed }
            if request.httpMethod == "PROPFIND" {
                let definition = path == catalog + "/7"
                guard definition || path == relations || path == catalog,
                      request.value(forHTTPHeaderField: "Depth") == (definition ? "0" : "1"), statuses == [207] else {
                    throw WebDAVFailure.changed
                }
                func row(_ href: String, properties: String) -> String {
                    "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                }
                func tag(_ id: Int, path: String, assignable: Bool) -> String {
                    row(path, properties: "<d:resourcetype/><o:id>\(id)</o:id><o:display-name>Editable Tag</o:display-name>"
                        + "<o:user-visible>true</o:user-visible><o:user-assignable>\(assignable)</o:user-assignable><o:can-assign>true</o:can-assign>")
                }
                let collection = row(path + "/", properties: "<d:resourcetype><d:collection/></d:resourcetype>")
                let elements = if definition { tag(7, path: path, assignable: true) }
                    else if path == catalog { collection + tag(7, path: catalog + "/7", assignable: true)
                        + tag(8, path: catalog + "/8", assignable: false) }
                    else { collection + (editableTagIsAssigned ? tag(7, path: relations + "/7", assignable: true) : "") }
                let body = "<d:multistatus xmlns:d=\"DAV:\" xmlns:o=\"http://owncloud.org/ns\">\(elements)</d:multistatus>"
                return (207, Data(body.utf8), nil, nil)
            }
            let method = editableTagIsAssigned ? "DELETE" : "PUT"
            guard request.httpMethod == method, path == relations + "/7", statuses.isEmpty, limit == 0, request.httpBody == nil,
                  request.value(forHTTPHeaderField: editableTagIsAssigned ? "If-Match" : "If-None-Match") == "*"
            else { throw WebDAVFailure.changed }
            tagMutations.append(method)
            editableTagIsAssigned.toggle()
            return (editableTagIsAssigned ? 201 : 204, Data(), nil, nil)
        }
    }

    static func verifyCustomWebDAVRootFolder(in browser: BrowserViewController, root: URL) async throws {
        let collection = "/fixture/"
        let name = "Generated Folder"
        let child = collection + "Generated%20Folder"
        let endpoint = try WebDAVServer(address: "https://webdav.example.test:8443" + collection)
        let authorization = "Basic " + Data("generated:application-token".utf8).base64EncodedString()
        let requests = GeneratedWebDAVFolderCreates()
        let wireCalls = GeneratedProviderBodyReads()
        let transport: @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?) = { request, statuses, limit in
            await wireCalls.record()
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.host == "webdav.example.test", parts.port == 8443,
                  parts.query == nil, parts.fragment == nil,
                  request.value(forHTTPHeaderField: "Authorization") == authorization else { throw WebDAVFailure.differentServer }
            let path = parts.percentEncodedPath
            if request.httpMethod == "MKCOL" {
                guard path == child, statuses.isEmpty, limit == 0, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*", await requests.record(name)
                else { throw WebDAVFailure.changed }
                await requests.reached("MKCOL")
                return (201, Data(), nil, nil)
            }
            guard request.httpMethod == "PROPFIND", statuses == [207],
                  let body = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })
            else { throw WebDAVFailure.changed }
            func row(_ path: String, _ properties: String) -> String {
                "<d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop>"
                    + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            let folder = "<d:resourcetype><d:collection/></d:resourcetype>"
            let principal = "<d:current-user-principal><d:href>/principals/generated/</d:href></d:current-user-principal>"
            let rows: String
            switch (path, request.value(forHTTPHeaderField: "Depth")) {
            case (collection, "0") where body.contains("<d:resource-id/>"):
                guard limit == 16 << 10, body.contains("<d:current-user-privilege-set/>"),
                      request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store" else { throw WebDAVFailure.changed }
                await requests.reached("check root")
                rows = row(collection, folder + principal
                    + "<d:resource-id><d:href>urn:uuid:7ad66524-54d7-4bde-9de2-398ad4c5f0d5</d:href></d:resource-id>"
                    + "<d:current-user-privilege-set><d:privilege><d:bind/></d:privilege></d:current-user-privilege-set>")
            case (collection, "0") where body.contains("<d:current-user-principal/>"):
                await requests.reached("check principal")
                rows = row(collection, principal)
            case (collection, "1"):
                await requests.reached("list root")
                rows = row(collection, folder) + (await requests.contains(name) ? row(child + "/", folder) : "")
            case (child, "0"):
                guard !(await requests.contains(name)) else { throw WebDAVFailure.changed }
                await requests.reached("check vacant name")
                return (404, Data(), nil, nil)
            case (child + "/", "1"):
                guard await requests.contains(name) else { throw WebDAVFailure.changed }
                await requests.reached("read back child")
                rows = row(child + "/", folder)
            default: throw WebDAVFailure.changed
            }
            return (207, Data(("<d:multistatus xmlns:d=\"DAV:\">" + rows + "</d:multistatus>").utf8), nil, nil)
        }
        let named = WebDAVSession(generatedRequest: transport)
        let namedPage = try await named.connectStandard(to: endpoint, username: "generated", appCredential: "application-token",
            provider: .synology, allowingRootFolderCreation: true)
        let namedRequests = await (requests.stages, wireCalls.count)
        try require(!namedPage.canCreateFolder && !namedPage.canReviewFolderActivity && namedRequests == (["list root"], 1),
            "The named Standard DAV provider acquired the Custom WebDAV capability")
        await named.disconnect()

        let state = root.appendingPathComponent("custom-webdav-folder-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = WebDAVFolderHistory(stateDirectory: state)
        let session = WebDAVSession(generatedRequest: transport)
        let page = try await session.connectStandard(to: endpoint, username: "generated", appCredential: "application-token",
            allowingRootFolderCreation: true)
        let local = browser.activeID
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open the opted-in Custom WebDAV root")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        owner.folderHistoryForVerification = history
        let previousPrompt = browser.operationNamePrompt
        browser.operationNamePrompt = nil
        defer { browser.operationNamePrompt = previousPrompt }
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.createFolder(_:))
        guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        try require(owner.page?.folder.isRoot == true && browser.validateMenuItem(item) && owner.canReviewFolderActivity
            && !owner.canCreateFileCopy && !page.canCreateEmptyTextFile
            && browser.statusContext.stringValue.contains("New Folder available"),
            "The Custom WebDAV root did not expose its folder-only command")
        func review() async throws -> NSView {
            try require(NSApp.sendAction(command, to: browser, from: item), "Dispatch native Custom WebDAV New Folder")
            try await wait("Open the Custom WebDAV folder name sheet") {
                find("Create Folder", in: window.attachedSheet?.contentView) != nil
            }
            guard let content = window.attachedSheet?.contentView else { throw Failure.missingButton }
            return content
        }
        let before = await (requests.stages, wireCalls.count)
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the Custom WebDAV folder name sheet") { !owner.isLoading && window.attachedSheet == nil }
        let cancelled = await (requests.stages, wireCalls.count, requests.names)
        try require((cancelled.0, cancelled.1) == before && cancelled.2.isEmpty, "Cancel sent a server request")

        let reviewContent = try await review()
        guard let field = UIVerification.viewTree(from: reviewContent).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityLabel() == "Folder name" }),
              let create = find("Create Folder", in: reviewContent) else { throw Failure.missingButton }
        field.stringValue = name
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        try require(create.isEnabled, "The generated Custom WebDAV folder name was rejected")
        create.performClick(nil)
        try await wait("Finish the checked Custom WebDAV folder request") {
            !owner.isLoading && window.attachedSheet == nil && owner.actionStatus != nil
        }
        let sent = await (requests.stages, wireCalls.count, requests.names)
        let sequence = ["check vacant name", "check root", "MKCOL", "read back child", "check root", "list root"]
        guard let refreshed = owner.page else { throw Failure.invalid }
        let records = try await session.pendingFolderReviews(in: refreshed, history: history)
        try require(refreshed.id != page.id && refreshed.items.map(\.name) == [name] && refreshed.items.first?.isFolder == true
            && owner.actionStatus?.contains("accepted the request") == true && records.isEmpty && sent.2 == [name]
            && sent.1 == before.1 + sequence.count && Array(sent.0.dropFirst(before.0.count)) == sequence,
            "New Folder did not settle one exclusive request with an independent readback and refreshed listing")
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The Custom WebDAV tab did not drain")
    }

    static func verifyStandardWebDAVBrowser(in browser: BrowserViewController, root: URL,
        provider: WebDAVProvider = .standard, staged: Bool = false, onlyFolderTab: Bool = false) async throws {
        let pydio = provider == .pydioCells
        let command = pydio ? #selector(BrowserViewController.connectPydioCells(_:))
            : #selector(BrowserViewController.connectStandardWebDAV(_:))
        try require(CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.webDAV(provider)) && browser.commandEnabled(command),
            "The DAV provider was missing from the native connection choices")
        let panel = try await ApplicationWebDAV.shared.verifyConnectionSurface(provider, settings: browser.settings,
            capture: root.appendingPathComponent(provider.rawValue + "-connection.png"))
        try require(panel, "The DAV form did not enforce its address, masked credential and persistence policy")
        let absolute = "https://webdav.example.test:8443"
        let collection = pydio ? "/fixture/dav/personal-files/" : "/fixture/"
        let child = collection + "Checked%20Folder/"
        let name = staged ? "Large.bin" : "Note & Text.txt"
        let file = child + (staged ? name : "Note%20%26%20Text.txt")
        let wireName = staged ? file : child + "Note%20&amp;%20Text.txt"
        let contents = staged ? Data(repeating: 0x6d, count: (17 << 20) + 41) : Data("Generated WebDAV text.\n".utf8)
        let imageName = "Thumbnail.png"
        let imagePath = child + imageName
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC")
        else { throw Failure.invalid }
        let validator = "\"checked-webdav-version\""
        let auth = "Basic " + Data("generated:application-token".utf8).base64EncodedString()
        let reads = GeneratedProviderBodyReads()
        let rasterReads = GeneratedProviderBodyReads()
        let quotaReads = GeneratedProviderBodyReads()
        let firstBody = GeneratedUploadRelease()
        let transport: @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?) = { request, statuses, limit in
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "webdav.example.test", parts.port == 8443, parts.query == nil,
                  request.value(forHTTPHeaderField: "Authorization") == auth else { throw WebDAVFailure.differentServer }
            let path = parts.percentEncodedPath
            if request.httpMethod == "GET", path == file {
                guard request.httpBody == nil, request.value(forHTTPHeaderField: "If-Match") == validator,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      !staged || request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store" else { throw WebDAVFailure.changed }
                await reads.record()
                return (200, contents, validator, nil)
            }
            if request.httpMethod == "GET", path == imagePath {
                guard request.httpBody == nil, request.value(forHTTPHeaderField: "If-Match") == validator,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      statuses == [200], limit == png.count else { throw WebDAVFailure.changed }
                await rasterReads.record()
                if await rasterReads.count == 1 { try await firstBody.waitForRelease() }
                return (200, png, validator, nil)
            }
            guard request.httpMethod == "PROPFIND", statuses == [207],
                  let properties = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }),
                  !properties.contains("owncloud") else { throw WebDAVFailure.changed }
            func row(_ href: String, kind: String) -> String {
                "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(kind)</d:prop>"
                    + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            if properties.contains("<d:current-user-principal/>") {
                guard !pydio, path == collection, request.value(forHTTPHeaderField: "Depth") == "0" else { throw WebDAVFailure.changed }
                let xml = row(collection, kind: "<d:current-user-principal><d:href>/principals/generated/</d:href></d:current-user-principal>")
                return (207, Data(("<d:multistatus xmlns:d=\"DAV:\">" + xml + "</d:multistatus>").utf8), nil, nil)
            }
            guard properties.contains("<d:getetag/>") else { throw WebDAVFailure.changed }
            let folder = "<d:resourcetype><d:collection/></d:resourcetype>"
            let normalFile = row(wireName, kind: "<d:resourcetype/><d:getetag>\(validator)</d:getetag>"
                + "<d:getcontentlength>\(contents.count)</d:getcontentlength>")
            let imageFile = row(imagePath, kind: "<d:resourcetype/><d:getetag>\(validator)</d:getetag>"
                + "<d:getcontentlength>\(png.count)</d:getcontentlength>")
            let xml: String
            switch (path, request.value(forHTTPHeaderField: "Depth")) {
            case (collection, "0") where properties.contains("<d:quota-used-bytes/>"):
                guard properties.contains("<d:quota-available-bytes/>") else { throw WebDAVFailure.changed }
                await quotaReads.record()
                xml = row(collection, kind: folder + "<d:quota-available-bytes>1048576</d:quota-available-bytes>"
                    + "<d:quota-used-bytes>393216</d:quota-used-bytes>")
            case (collection, "1"): xml = row(collection, kind: folder) + row(child, kind: folder)
            case (collection, "0") where onlyFolderTab: xml = row(collection, kind: folder)
            case (child, "1"): xml = row(child, kind: folder) + normalFile + imageFile
            case (child, "0") where staged || onlyFolderTab: xml = row(child, kind: folder)
            case (file, "0"): xml = normalFile
            case (imagePath, "0"): xml = imageFile
            default: throw WebDAVFailure.changed
            }
            return (207, Data(("<d:multistatus xmlns:d=\"DAV:\">" + xml + "</d:multistatus>").utf8), nil, nil)
        }
        let session = WebDAVSession(generatedRequest: transport)
        let installation = try WebDAVServer(address: absolute + collection)
        let server = try pydio ? installation.pydioCellsCollection() : installation
        let initial = try await session.connectStandard(to: server, username: "generated", appCredential: "application-token",
                                                         observingAccount: !pydio, provider: provider)
        let local = browser.activeID
        try require(ApplicationWebDAV.shared.installGenerated(session, page: initial, in: browser), "The DAV collection did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let tab = browser.activeID
        try require(owner.page?.items.first?.name == "Checked Folder" && browser.statusContext.stringValue.contains("Read-only")
            && !owner.canCreateFolder && !owner.canOpenFavorites && !owner.canCreateFileCopy
            && initial.canReviewFolderActivity == (provider == .standard && initial.reconnectIdentity.canReopenSameAccount),
            "The standard collection exceeded its read-only provider support")
        if !staged && !onlyFolderTab {
            guard owner.canCheckStorage, browser.statusContextButton.title == "Check Storage",
                  browser.statusContextButton.actionHandler != nil else { throw Failure.missingButton }
            owner.checkStorage()
            try await wait("Show quota for the current DAV collection") {
                owner.storageStatus?.available == .bytes(1_048_576) && owner.storageStatus?.usedBytes == 393_216 && !owner.isLoading
            }
            let inquiries = await (quotaReads.count, reads.count, rasterReads.count)
            try require(inquiries == (1, 0, 0) && browser.statusContext.stringValue.contains("Read-only")
                && browser.statusContext.stringValue.contains("available")
                && browser.statusStorage.usage == .init(used: 393_216, limit: 1_441_792, title: "Reported folder storage"),
                "The quota inquiry changed admission, read a body or omitted reported usage")
        }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        if onlyFolderTab {
            let action = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab") != nil
                && NSApp.sendAction(action, to: browser, from: item), "The checked WebDAV folder could not open a new tab")
            try await wait("Open the checked collection in a new tab") {
                browser.activeID != tab && browser.currentWebDAVTab?.page?.folder.name == "Checked Folder"
            }
            guard let child = browser.currentWebDAVTab else { throw Failure.invalid }
            try require(child !== owner && child.root.connectionID != owner.root.connectionID && child.reconnectIdentity == owner.reconnectIdentity
                && child.page?.serverChanges == .readOnly && browser.webDAVTabs[tab] === owner,
                "The new folder did not retain the same sign-in with an independent read-only visit")
            let original = browser.activeID, setting = browser.settings.newTabDestination
            browser.settings.newTabDestination = .currentFolder
            defer { browser.settings.newTabDestination = setting }
            browser.focusBrowserContent()
            browser.newTab(nil)
            try await wait("Open the active DAV collection through ordinary New Tab") {
                browser.activeID != original && browser.currentWebDAVTab?.page?.folder.name == "Checked Folder"
            }
            guard let duplicate = browser.currentWebDAVTab, duplicate !== child,
                  duplicate.reconnectIdentity == child.reconnectIdentity, duplicate.page?.serverChanges == .readOnly
            else { throw Failure.invalid }
            browser.closeTab(id: tab)
            browser.closeTab(id: original)
            let before = duplicate.page?.id
            duplicate.refresh()
            try await wait("Refresh the new tab after closing the original") {
                !duplicate.isLoading && duplicate.page?.id != before && duplicate.page?.items.contains { $0.name == name } == true
            }
            let fileReads = await reads.count, imageReads = await rasterReads.count
            try require(fileReads == 0 && imageReads == 0, "Opening a new tab read remote file bodies")
            browser.closeTab(id: browser.activeID)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "Independent WebDAV tabs did not drain")
            return
        }
        browser.openSelection(nil)
        try await wait("Standard WebDAV child") { owner.page?.folder.name == "Checked Folder" && !owner.isLoading }
        try require(owner.storageStatus == nil, "The prior collection’s quota followed navigation")
        if staged {
            try require(owner.page?.items.first?.name == name && owner.page?.items.first?.requiresDownloadStaging == true,
                "The large checked representation did not offer staging")
            try await verifyLargeWebDAVDownload(in: browser, owner: owner, root: root, bytes: contents, readCount: { await reads.count })
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession,
                "The standard DAV stream did not drain on close")
            return
        }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(owner.canOpenSelection && owner.canDownload && !owner.canBrowseWebDAVVersions,
            "The qualified DAV file could not be read or acquired an extension-specific version action")
        browser.openSelection(nil)
        try await wait("Standard WebDAV text snapshot") { owner.verifiedSnapshotContents?.encoded == contents && !owner.isLoading }
        try await verifyProviderCopyToLocalPane(in: browser, root: root, name: name, contents: contents, readCount: { await reads.count }) { !owner.isLoading }
        guard let imageIndex = owner.page?.items.firstIndex(where: { $0.name == imageName }),
              let fileIndex = owner.page?.items.firstIndex(where: { $0.name == name }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(imageIndex)
        try require(owner.canOpenSelection && owner.table.contextMenuProvider?()?.item(withTitle: "Preview") != nil,
            "The exact WebDAV image did not offer native Preview")
        browser.openSelection(nil)
        try await wait("WebDAV raster media request") { await rasterReads.count == 1 }
        owner.listing.selectSourceIndex(fileIndex)
        await firstBody.release()
        try await wait("WebDAV raster stale read drain") { !owner.isLoading }
        try require(owner.verifiedRasterWindow == nil, "A changed cloud selection opened a stale raster")
        owner.listing.selectSourceIndex(imageIndex)
        browser.openSelection(nil)
        try await wait("Checked WebDAV raster Preview") { !owner.isLoading && owner.verifiedRasterWindow?.title == imageName }
        guard let rasterWindow = owner.verifiedRasterWindow else { throw Failure.invalid }
        try await UIVerification.snapshot(rasterWindow, to: root.appendingPathComponent("standard-raster-preview.png"))
        try require(await rasterReads.count == 2, "Displaying the captured WebDAV raster made a second network request")
        ApplicationWebDAV.shared.disconnect(owner)
        try require(owner.page == nil && owner.table.numberOfRows == 0, "The disconnected DAV server retained stale rows")
        if pydio {
            try require(WebDAVReconnectVisit(from: browser) == nil && !initial.reconnectIdentity.canReopenSameAccount,
                "A session-only Pydio connection acquired same-account reconnect")
        } else {
            try require(browser.statusContextButton.title == "Reconnect…", "The checked WebDAV principal had no reconnect action")
            guard let visit = WebDAVReconnectVisit(from: browser) else { throw Failure.invalid }
            let reconnect = try await ApplicationWebDAV.shared.verifyReconnectSurface(visit, settings: browser.settings,
                capture: root.appendingPathComponent("standard-reconnect.png"))
            try require(reconnect, "The standard WebDAV reconnect form did not lock its original collection")
            let fresh = WebDAVSession(generatedRequest: transport)
            let freshPage = try await fresh.connectStandard(to: server, username: "generated", appCredential: "application-token", matching: visit.identity)
            try require(ApplicationWebDAV.shared.installGenerated(fresh, page: freshPage, in: browser, replacing: visit)
                && browser.activeID == tab && browser.currentWebDAVTab?.page?.id == freshPage.id && !browser.tabs[browser.activeIndex].canGoBack,
                "Standard WebDAV did not reopen the same principal at the root in its original tab")
        }
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession && owner.verifiedRasterWindow == nil,
            "Closing the DAV tab did not drain its session and snapshots")
    }

    static func verifyNamedWebDAVBrowsers(in browser: BrowserViewController, root: URL) async throws {
        let routes = CloudConnectionChooser.newConnectionRoutes(in: browser)
        let cases: [(WebDAVProvider, Selector, String, String, String, PCloudWebDAVRegion?, String?)] = [
            (.koofr, #selector(BrowserViewController.connectKoofr(_:)), "generated@example.test", "app.koofr.net", "/dav/Koofr/", nil, nil),
            (.hetznerStorageBox, #selector(BrowserViewController.connectHetznerStorageBox(_:)), "u12345-sub1",
                "u12345-sub1.your-storagebox.de", "/", nil, nil),
            (.pCloud, #selector(BrowserViewController.connectPCloud(_:)), "generated@example.test", "ewebdav.pcloud.com", "/", .europe, nil),
            (.kDrive, #selector(BrowserViewController.connectKDrive(_:)), "generated@example.test",
                "123456.connect.kdrive.infomaniak.com", "/", nil, "123456"),
            (.fastmail, #selector(BrowserViewController.connectFastmailFiles(_:)), "generated@example.test",
                "myfiles.fastmail.com", "/", nil, nil),
        ]
        let local = browser.activeID
        for (provider, action, username, host, path, region, driveID) in cases {
            try require(routes.contains(.webDAV(provider)) && browser.commandEnabled(action),
                "The named WebDAV provider was missing from the connection menu")
            let panel = try await ApplicationWebDAV.shared.verifyConnectionSurface(provider, settings: browser.settings,
                capture: root.appendingPathComponent("\(provider.rawValue)-connection.png"))
            try require(panel, "The named WebDAV form did not offer session-only masked sign-in")
            let basic = "Basic " + Data("\(username):generated-credential".utf8).base64EncodedString()
            let session = WebDAVSession(generatedRequest: { request, statuses, _ in
                guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parts.scheme == "https", parts.host == host, parts.port == nil, parts.percentEncodedPath == path,
                      request.httpMethod == "PROPFIND", request.value(forHTTPHeaderField: "Depth") == "1",
                      request.value(forHTTPHeaderField: "Authorization") == basic, statuses == [207] else {
                    throw WebDAVFailure.differentServer
                }
                let xml = """
                    <d:multistatus xmlns:d="DAV:">
                    <d:response><d:href>\(path)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    <d:response><d:href>\(path)Notes.txt</d:href><d:propstat><d:prop><d:resourcetype/>
                    <d:getetag>"notes-v1"</d:getetag><d:getcontentlength>7</d:getcontentlength></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """
                return (207, Data(xml.utf8), nil, nil)
            })
            let server = try WebDAVSession.namedWebDAVServer(for: provider, username: username, pCloudRegion: region, kDriveID: driveID)
            let page = try await session.connectStandard(to: server, username: username, appCredential: "generated-credential", provider: provider)
            try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
                "The named WebDAV folder did not open")
            guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            try require(owner.page?.items.first?.name == "Notes.txt" && owner.canDownload && !owner.canCreateFolder
                && !owner.canOpenFavorites && !owner.canBrowseWebDAVVersions && owner.canCheckStorage
                && browser.statusContext.stringValue.contains(provider.name) && browser.statusContext.stringValue.contains("Read-only"),
                "The named WebDAV browser lost its provider or exceeded its checked read-only capabilities")
            let tab = browser.activeID
            ApplicationWebDAV.shared.disconnect(owner)
            try require(owner.page == nil && owner.table.numberOfRows == 0 && browser.statusContextButton.title == "Connect…",
                "A session-only WebDAV provider retained data or claimed an account-bound reconnect")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The named connection did not drain")
        }
    }

    enum WebDAVReportJourney: Sendable { case recentFiles, incomingShares, publicLinks, comments, commentPost, itemActivity }

    static func verifyWebDAVBrowser(_ provider: WebDAVProvider, in browser: BrowserViewController, root: URL,
                                            serverChanges: WebDAVServerChanges = .qualifiedWrites,
                                            onlyClassicVersions: Bool = false, onlyClassicTrash: Bool = false,
                                            reportJourney: WebDAVReportJourney? = nil) async throws {
        let menu = BrowserMenus.menu(.go, target: browser)
        let approval = provider == .nextcloud
        let command = approval ? #selector(BrowserViewController.connectNextcloud(_:))
            : #selector(BrowserViewController.connectOwnCloudServer(_:))
        try require(CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.webDAV(provider)) && browser.commandEnabled(command),
            "The native WebDAV connection action was unavailable")
        if approval && reportJourney == nil {
            let choice = try await browser.verifyCloudConnectionChooser(to: root.appendingPathComponent("cloud-connections.png"))
            try require(choice && BrowserMenus.commandItem(#selector(BrowserViewController.openCloudConnectionChooser(_:)), in: menu) != nil,
                "The native unified connection chooser omitted an available provider")
        }
        if reportJourney == nil {
            let panel = try await ApplicationWebDAV.shared.verifyConnectionSurface(provider, settings: browser.settings,
                capture: root.appendingPathComponent("connection.png"))
            try require(panel, "The WebDAV connection panel had the wrong approval or password controls")
        }
        let readme = Data("Generated read-only note\n".utf8)
        let historical = Data("Earlier generated note\n".utf8)
        let username = approval ? "generated-login" : "generated-owncloud-login"
        let secret = approval ? "generated-app-password" : "generated-owncloud-token"
        let binding = "Basic " + Data((username + ":" + secret).utf8).base64EncodedString()
        let mutations = GeneratedWebDAVFolderCreates()
        let restores = GeneratedWebDAVFolderCreates()
        let favoriteChanges = GeneratedWebDAVFolderCreates()
        let nameSearches = GeneratedProviderBodyReads()
        let incomingCatalogs = GeneratedProviderBodyReads(), incomingDetails = GeneratedProviderBodyReads()
        let bodyReads = GeneratedProviderBodyReads()
        let historicalReads = GeneratedProviderBodyReads()
        let sharingReads = GeneratedProviderBodyReads(), sharingRelease = GeneratedUploadRelease()
        let publicLinkReads = GeneratedProviderBodyReads()
        let commentReads = GeneratedProviderBodyReads()
        let commentPosts = GeneratedProviderBodyReads(), commentVerifications = GeneratedProviderBodyReads()
        let commentDraft = "Review & revise. Thanks ☀︎"
        let itemActivityReads = GeneratedProviderBodyReads()
        let commentPath = "/files/remote.php/dav/comments/files/10042"
        let reconnectSteps = GeneratedWebDAVFolderCreates()
        let remoteRoot = "/files/remote.php/dav/files/generated-uid/"
        let sharesPath = "/files/ocs/\(approval ? "v2.php" : "v1.php")/apps/files_sharing/api/v1/shares"
        let incomingPath = remoteRoot + "Shared.txt"
        let acceptedFields = approval ? "\"hide_download\":0" : "\"state\":0,\"uid_file_owner\":\"generated-other\""
        let incomingRow = #"{"id":"81","file_source":51,"file_target":"/Shared.txt","path":"/Owner.txt","item_type":"file","share_type":0,"permissions":1,"share_with":"generated-uid","uid_owner":"generated-other",\#(acceptedFields)}"#
        let pendingRow = #"{"id":"82","file_source":52,"file_target":"/Pending.txt","item_type":"file","share_type":0,"permissions":1,"state":1,"share_with":"generated-uid","uid_owner":"generated-other","uid_file_owner":"generated-other"}"#
        let trashRoot = approval ? "/files/remote.php/dav/trashbin/generated-uid/trash/"
            : "/files/remote.php/dav/trash-bin/generated-uid/"
        let versionsRoot = approval ? "/files/remote.php/dav/versions/generated-uid/versions/10042" : "/files/remote.php/dav/meta/10042/v"
        let revision = "1725000000"
        let currentRevision = "1750000000"
        let historicalPath = versionsRoot + "/" + revision
        let historicalTag = approval ? revision : "\"generated-historical-tag\""
        let reportsPath = remoteRoot + "Reports/"
        let restorePath = reportsPath + "Old.txt"
        let quarterlyPath = reportsPath + "Quarterly/"
        let reportPath = quarterlyPath + "Results.txt"
        let folderBody = Data("Generated checked report\n".utf8)
        let folderReads = GeneratedProviderBodyReads()
        let folderReadRelease = GeneratedUploadRelease()
        let folderFixture = GeneratedComparisonFence()
        let publications: [String: (name: String, serverID: String?)] = [
            remoteRoot + "Created": ("Created", "00000021oc-generated"),
            remoteRoot + "Unconfirmed": ("Unconfirmed", nil),
            reportsPath + "Inside": ("Inside", "00000022oc-generated"),
        ]
        let fixtureRequest: @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?) = { request, statuses, limit in
            guard request.url?.host == "nextcloud.example.test" else { throw WebDAVFailure.differentServer }
            if request.httpMethod == "PROPFIND", await reconnectSteps.contains("expired"), await !reconnectSteps.contains("approved") {
                return (401, Data(), nil, nil)
            }
            switch (request.httpMethod, request.url?.path) {
            case ("POST", "/files/index.php/login/v2"):
                guard approval, request.value(forHTTPHeaderField: "Authorization") == nil else { throw WebDAVFailure.unexpectedReply }
                return (200, Data(#"{"poll":{"token":"generated","endpoint":"https://nextcloud.example.test/files/index.php/login/v2/poll"},"login":"https://nextcloud.example.test/files/index.php/login/v2/flow/generated"}"#.utf8), nil, nil)
            case ("POST", "/files/index.php/login/v2/poll"):
                guard approval, request.httpBody == Data("token=generated".utf8) else { throw WebDAVFailure.unexpectedReply }
                return (200, Data(#"{"server":"https://nextcloud.example.test/files","loginName":"generated-login","appPassword":"generated-app-password"}"#.utf8), nil, nil)
            case ("GET", "/files/ocs/v1.php/cloud/user"):
                guard request.value(forHTTPHeaderField: "Authorization") == binding else { throw WebDAVFailure.accessDenied }
                return (200, Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated-uid"}}}"#.utf8), nil, nil)
            case ("GET", let path?) where reportJourney == .incomingShares && (path == sharesPath || path == sharesPath + "/81"):
                let catalog = path == sharesPath
                let expectedQuery = catalog ? "format=json&shared_with_me=true" + (approval ? "" : "&state=accepted") : "format=json"
                guard request.value(forHTTPHeaderField: "Authorization") == binding, statuses == [200], request.httpBody == nil,
                      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true", limit == (catalog ? 512 << 10 : 16 << 10),
                      request.url?.query == expectedQuery, approval || catalog
                else { throw Failure.invalid }
                if catalog { await incomingCatalogs.record() }
                else { await incomingDetails.record() }
                let rows: String
                if approval { rows = incomingRow }
                else if await incomingCatalogs.count == 3 { rows = pendingRow }
                else { rows = incomingRow + "," + pendingRow }
                let status = approval ? 200 : 100
                return (200, Data(#"{"ocs":{"meta":{"status":"ok","statuscode":\#(status)},"data":[\#(rows)]}}"#.utf8), nil, nil)
            case ("GET", sharesPath):
                guard approval || reportJourney == .publicLinks, request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true", statuses == [200], limit == 128 << 10,
                      request.url?.query == "format=json&path=/Readme.txt&shared_with_me=false&reshares=false&subfiles=false"
                else { throw Failure.invalid }
                if reportJourney == .publicLinks {
                    await publicLinkReads.record()
                    let count = await publicLinkReads.count
                    let token = count == 5 ? "GeneratedToken02" : "GeneratedToken01"
                    let host = count == 6 ? "unrelated.example.test" : "nextcloud.example.test"
                    let labelKey = approval ? "label" : "name"
                    let body = """
                        {"ocs":{"meta":{"status":"ok","statuscode":\(approval ? 200 : 100)},"data":[
                        {"id":"19","file_source":10042,"share_type":0,"path":"/Readme.txt","uid_owner":"generated-uid"},
                        {"id":"20","file_source":10042,"share_type":3,"path":"/Readme.txt","uid_owner":"generated-uid",
                         "uid_file_owner":"generated-uid","item_type":"file","permissions":1,"\(labelKey)":"Generated public listing",
                         "expiration":"2032-01-02 23:59:59","token":"\(token)","url":"https://\(host)/files/index.php/s/\(token)"},
                        {"id":"21","file_source":10042,"share_type":3,"path":"/Readme.txt","uid_owner":"generated-uid",
                         "uid_file_owner":"generated-uid","item_type":"file","permissions":3,"\(labelKey)":"Generated edit link"}
                        ]}}
                        """
                    return (200, Data(body.utf8), nil, nil)
                }
                let body = """
                    {"ocs":{"meta":{"status":"ok","statuscode":200},"data":[
                    {"id":"19","file_source":10042,"share_type":0,"path":"/Readme.txt","uid_owner":"generated-uid","expiration":null,
                     "share_with_displayname":"Generated private recipient"},
                    {"id":"20","file_source":10042,"share_type":3,"path":"/Readme.txt","uid_owner":"generated-uid",
                     "expiration":"2032-01-02 23:59:59","token":"Generated private link"}
                    ]}}
                    """
                return (200, Data(body.utf8), nil, nil)
            case ("GET", "/files/remote.php/dav/files/generated-uid/Readme.txt"):
                guard request.value(forHTTPHeaderField: "If-Match") == "\"nextcloud-version\"" else {
                    throw WebDAVFailure.changed
                }
                await bodyReads.record()
                return (200, readme, "\"nextcloud-version\"", nil)
            case ("GET", historicalPath):
                guard request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity", limit == historical.count,
                      request.value(forHTTPHeaderField: "If-Match") == (approval ? nil : historicalTag) else { throw WebDAVFailure.changed }
                await historicalReads.record()
                return (200, historical, historicalTag, nil)
            case ("GET", reportPath):
                guard await folderFixture.armed, request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "If-Match") == "\"generated-results\"" else { throw WebDAVFailure.changed }
                await folderReads.record()
                try await folderReadRelease.waitForRelease()
                return (200, folderBody, "\"generated-results\"", nil)
            case ("MKCOL", let path?):
                guard request.httpBody == nil, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      request.value(forHTTPHeaderField: "Authorization") == binding,
                      let output = publications[path] else { throw WebDAVFailure.unexpectedReply }
                guard await mutations.record(output.name) else { throw WebDAVFailure.changed }
                return output.serverID == nil ? (503, Data(), nil, nil) : (201, Data(), nil, output.serverID)
            case ("MOVE", let path?) where onlyClassicTrash && path == trashRoot + "83":
                guard request.httpBody == nil, statuses.isEmpty, limit == 0,
                      request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "Destination") == "https://nextcloud.example.test" + restorePath,
                      request.value(forHTTPHeaderField: "Overwrite") == "F",
                      request.value(forHTTPHeaderField: "If-Match") == #""retired""#,
                      await restores.record("Old.txt") else { throw WebDAVFailure.changed }
                return (201, Data(), nil, "00000083oc-generated")
            case ("PROPPATCH", let path?) where path == remoteRoot + "Readme.txt":
                guard request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "If-Match") == "\"nextcloud-version\"",
                      request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:favorite>1</oc:favorite>") == true,
                      await favoriteChanges.record("Readme.txt") else { throw WebDAVFailure.changed }
                let report = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(path)</d:href><d:propstat><d:prop><o:favorite/></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """
                return (207, Data(report.utf8), nil, nil)
            case ("GET", "/files/ocs/v2.php/apps/activity/api/v2/activity/filter") where reportJourney == .itemActivity:
                guard approval, request.value(forHTTPHeaderField: "Authorization") == binding, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "OCS-APIRequest") == "true", statuses == [200, 204], limit == 128 << 10,
                      request.url?.query == "format=json&object_type=files&object_id=10042&limit=16&sort=desc"
                else { throw Failure.invalid }
                await itemActivityReads.record()
                let reply = """
                    {"ocs":{"meta":{"status":"ok","statuscode":200},"data":[
                    {"activity_id":31,"object_type":"files","object_id":10042,"subject":"Changed the generated file",
                    "datetime":"2026-12-01T12:00:00+00:00","objects":{"10042":"Readme.txt"},
                    "link":"https://unrelated.example.test/never-open"},
                    {"activity_id":30,"object_type":"files","object_id":10043,"subject":"Unrelated item"},
                    {"activity_id":29,"object_type":"files","object_id":10042,"subject":"Grouped with another item",
                    "objects":{"10042":"Readme.txt","10043":"Another.txt"}}
                    ]}}
                    """
                return (200, Data(reply.utf8), nil, nil)
            case ("POST", commentPath) where reportJourney == .commentPost:
                struct Draft: Decodable { let message: String; let actorType: String; let verb: String }
                guard request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                      statuses == [201], limit == 0, let body = request.httpBody,
                      let posted = try? JSONDecoder().decode(Draft.self, from: body),
                      posted.message == commentDraft, posted.actorType == "users", posted.verb == "comment"
                else { throw Failure.invalid }
                await commentPosts.record()
                let address = await commentPosts.count == 1
                    ? "https://nextcloud.example.test" + commentPath + "/37" : "https://wrong.example.test" + commentPath + "/38"
                return (201, Data(), nil, address)
            case ("PROPFIND", let path?) where reportJourney == .commentPost && path == commentPath + "/37":
                guard await commentPosts.count == 1, request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "Depth") == "0", statuses == [207], limit == 16 << 10 else { throw Failure.invalid }
                await commentVerifications.record()
                let reply = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(path)</d:href><d:propstat><d:prop>
                    <o:id>37</o:id><o:objectId>10042</o:objectId><o:objectType>files</o:objectType>
                    <o:verb>comment</o:verb><o:message>Review &amp; revise. Thanks ☀︎</o:message>
                    <o:actorType>users</o:actorType><o:actorId>generated-uid</o:actorId><o:parentId>0</o:parentId>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    </d:multistatus>
                    """
                return (207, Data(reply.utf8), nil, nil)
            case ("REPORT", commentPath) where reportJourney == .comments || reportJourney == .commentPost:
                guard approval, request.url?.query == nil, request.value(forHTTPHeaderField: "Authorization") == binding,
                      request.value(forHTTPHeaderField: "Cache-Control") == "no-store", statuses == [207], limit == 96 << 10,
                      let report = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }),
                      report.contains("<oc:filter-comments xmlns:oc=\"http://owncloud.org/ns\">"),
                      report.contains("<oc:limit>11</oc:limit>") else { throw Failure.invalid }
                await commentReads.record()
                let reply = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(commentPath)/37</d:href><d:propstat><d:prop>
                    <o:id>37</o:id><o:objectId>10042</o:objectId><o:objectType>files</o:objectType>
                    <o:verb>comment</o:verb><o:message>Review &amp; revise.</o:message>
                    <o:actorDisplayName>Generated Partner</o:actorDisplayName><o:isUnread>true</o:isUnread>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """
                return (207, Data(reply.utf8), nil, nil)
            case ("REPORT", let path?):
                let target = path.hasSuffix("/") ? path : path + "/"
                guard request.value(forHTTPHeaderField: "Authorization") == binding, target == remoteRoot,
                      request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:favorite>1</oc:favorite>") == true
                else { throw WebDAVFailure.changed }
                let report = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(reportsPath)</d:href><d:propstat><d:prop>
                    <d:resourcetype><d:collection/></d:resourcetype><o:fileid>11</o:fileid>
                    <o:id>00000011oc-generated</o:id><o:favorite>1</o:favorite></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    <d:response><d:href>\(reportsPath)Results.txt</d:href><d:propstat><d:prop>
                    <d:resourcetype/><o:fileid>26</o:fileid><o:favorite>1</o:favorite></d:prop>
                    <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                    """
                return (207, Data(report.utf8), nil, nil)
            case ("SEARCH", let path?) where approval && (path == "/files/remote.php/dav" || path == "/files/remote.php/dav/"):
                guard request.value(forHTTPHeaderField: "Authorization") == binding,
                      let query = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }),
                      query.contains("<d:href>/files/generated-uid</d:href><d:depth>infinity</d:depth>")
                else { throw WebDAVFailure.changed }
                await nameSearches.record()
                if reportJourney == .recentFiles {
                    guard query.contains("<d:not><d:is-collection/></d:not>"), query.contains("<d:descending/>")
                    else { throw WebDAVFailure.changed }
                    let report = """
                        <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                        <d:response><d:href>\(reportsPath)Results.txt</d:href><d:propstat><d:prop>
                        <d:resourcetype/><o:fileid>26</o:fileid><o:id>00000026oc-generated</o:id>
                        <d:getlastmodified>Mon, 16 Jun 2025 15:06:40 GMT</d:getlastmodified>
                        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                        <d:response><d:href>\(remoteRoot)Readme.txt</d:href><d:propstat><d:prop>
                        <d:resourcetype/><o:fileid>10042</o:fileid><o:id>00010042oc-generated</o:id>
                        <d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>
                        </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                        </d:multistatus>
                        """
                    return (207, Data(report.utf8), nil, nil)
                }
                guard query.contains("<d:literal>%Results%</d:literal>") else { throw WebDAVFailure.changed }
                let report = """
                    <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                    <d:response><d:href>\(reportsPath)Results.txt</d:href><d:propstat><d:prop>
                    <d:resourcetype/><o:fileid>26</o:fileid><o:id>00000026oc-generated</o:id><o:favorite>0</o:favorite>
                    <d:getetag>"generated-results"</d:getetag>
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                    <d:response><d:href>/files/remote.php/dav/</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status></d:response>
                    </d:multistatus>
                    """
                return (207, Data(report.utf8), nil, nil)
            case ("PROPFIND", let path?):
                let root = remoteRoot
                let spelledPath = path.hasSuffix("/") ? path : path + "/"
                let depth = request.value(forHTTPHeaderField: "Depth")
                guard request.value(forHTTPHeaderField: "Authorization") == binding else { throw WebDAVFailure.accessDenied }
                func row(_ path: String, folder: Bool, attributes: String = "") -> String {
                    let type = folder ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
                    return """
                        <d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(type)\(attributes)</d:prop>
                        <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                        """
                }
                let readmePath = root + "Readme.txt"
                let favorite = await favoriteChanges.contains("Readme.txt") ? 1 : 0
                let replacedCommentSource = await commentReads.count == 2
                let replacedActivitySource = await itemActivityReads.count == 2
                let readmeID = replacedCommentSource || replacedActivitySource ? 10043 : 10042
                let attributes = """
                    <d:getcontentlength>\(readme.count)</d:getcontentlength>
                    <d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>
                    <d:getetag>"nextcloud-version"</d:getetag><o:fileid>\(readmeID)</o:fileid><o:favorite>\(favorite)</o:favorite>
                    <o:id>000\(readmeID)oc-generated</o:id><o:permissions>\(approval ? "RG" : "RDNVW")</o:permissions>
                    """
                let readmeRow = row(readmePath, folder: false, attributes: attributes)
                let requestedProperties = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                if let requestedProperties, requestedProperties.contains("<oc:share-types/>") {
                    if !approval, reportJourney == .publicLinks {
                        guard path == readmePath, depth == "0", statuses == [207], limit == 16 << 10,
                              requestedProperties.contains("<oc:owner-id/>"), !requestedProperties.contains("<nc:lock/>")
                        else { throw Failure.invalid }
                        let noLongerOwned = await publicLinkReads.count == 9
                        let reportedOwner = noLongerOwned ? "other-owner" : "generated-uid"
                        let proof = "<o:owner-id>\(reportedOwner)</o:owner-id><o:share-types><o:share-type>3</o:share-type></o:share-types>"
                        let envelope = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">"#
                        return (207, Data((envelope + row(readmePath, folder: false, attributes: attributes + proof)
                            + "</d:multistatus>").utf8), nil, nil)
                    }
                    guard approval, path == readmePath, depth == "0", statuses == [207], limit == 16 << 10,
                          requestedProperties.contains("<nc:system-tags/>"), requestedProperties.contains("<nc:lock/>"),
                          !requestedProperties.contains("lock-token")
                    else { throw Failure.invalid }
                    await sharingReads.record()
                    if reportJourney != .publicLinks, await sharingReads.count == 3 { try await sharingRelease.waitForRelease() }
                    let properties = """
                        <o:owner-display-name>Fixture owner</o:owner-display-name><nc:mount-type/>
                        <o:share-types><o:share-type>0</o:share-type><o:share-type>3</o:share-type></o:share-types>
                        <ocs:share-permissions>17</ocs:share-permissions>
                        <nc:system-tags><nc:system-tag o:id="5">Project &amp; plans</nc:system-tag>
                        <nc:system-tag o:id="7">Team review</nc:system-tag></nc:system-tags>
                        <nc:lock>1</nc:lock><nc:lock-owner-type>1</nc:lock-owner-type>
                        <nc:lock-owner-displayname>Document Editor</nc:lock-owner-displayname>
                        <nc:lock-time>1795687200</nc:lock-time><nc:lock-timeout>1800</nc:lock-timeout>
                        """
                    let envelope = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns" xmlns:ocs="http://open-collaboration-services.org/ns">"#
                    return (207, Data((envelope + row(readmePath, folder: false, attributes: attributes + properties) + "</d:multistatus>").utf8), nil, nil)
                }
                let rootRow = row(root, folder: true,
                    attributes: "<o:fileid>10</o:fileid><o:id>00000010oc-generated</o:id><o:permissions>RCK</o:permissions>")
                if reportJourney == .incomingShares, path == incomingPath || depth == "1" && spelledPath == root {
                    let shared = row(incomingPath, folder: false,
                        attributes: #"<o:fileid>51</o:fileid><o:id>00000051oc-generated</o:id><o:permissions>RSG</o:permissions><d:getetag>"shared-version"</d:getetag><d:getcontentlength>12</d:getcontentlength>"#)
                    let rows = spelledPath == root ? rootRow + shared : shared
                    let envelope = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">"#
                    return (207, Data((envelope + rows + "</d:multistatus>").utf8), nil, nil)
                }
                let reportsRow = row(reportsPath, folder: true,
                    attributes: "<o:fileid>11</o:fileid><o:id>00000011oc-generated</o:id><o:permissions>RGCK</o:permissions><o:favorite>1</o:favorite>")
                let versionedReport = await folderFixture.armed
                let reportProperties = "<o:fileid>26</o:fileid><o:id>00000026oc-generated</o:id><o:permissions>RG</o:permissions>"
                    + "<d:getcontentlength>\(folderBody.count)</d:getcontentlength><d:getetag>\"generated-results\"</d:getetag>"
                let report = row(reportPath, folder: false, attributes: versionedReport ? reportProperties : "")
                let quarterly = row(quarterlyPath, folder: true,
                    attributes: "<o:fileid>31</o:fileid><o:id>00000031oc-generated</o:id><o:permissions>RCK</o:permissions>")
                let wantsQuota = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("quota-used-bytes") == true
                let quota = rootRow.replacingOccurrences(of: "</d:prop>", with:
                    "<d:quota-available-bytes>5242880</d:quota-available-bytes><d:quota-used-bytes>1024</d:quota-used-bytes></d:prop>")
                let createdRow = row(root + "Created/", folder: true,
                    attributes: "<o:fileid>21</o:fileid><o:id>00000021oc-generated</o:id>")
                let insideRow = row(reportsPath + "Inside/", folder: true,
                    attributes: "<o:fileid>22</o:fileid><o:id>00000022oc-generated</o:id>")
                let created = await mutations.contains("Created")
                let inside = await mutations.contains("Inside")
                let restored = await restores.contains("Old.txt")
                let items: String
                if approval, depth == "1", spelledPath == trashRoot {
                    let deleted = """
                        <nc:trashbin-filename>Old.txt</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>
                        <nc:trashbin-original-location>Reports/Old.txt</nc:trashbin-original-location><d:getcontentlength>12</d:getcontentlength>
                        """
                    guard request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("trashbin-deletion-time") == true else {
                        throw WebDAVFailure.changed
                    }
                    items = row(trashRoot, folder: true) + row(trashRoot + "Old.txt.d1725000000", folder: false, attributes: deleted)
                }
                else if onlyClassicTrash, depth == "1", spelledPath == trashRoot {
                    let deleted = """
                        <o:trashbin-original-filename>Old.txt</o:trashbin-original-filename>
                        <o:trashbin-delete-timestamp>1725000000</o:trashbin-delete-timestamp>
                        <o:trashbin-original-location>Reports/Old.txt</o:trashbin-original-location><d:getcontentlength>12</d:getcontentlength>
                        <d:getetag>"retired"</d:getetag>
                        """
                    guard requestedProperties?.contains("<oc:trashbin-delete-timestamp/>") == true else {
                        throw WebDAVFailure.changed
                    }
                    items = row(trashRoot, folder: true) + (restored ? "" : row(trashRoot + "83", folder: false, attributes: deleted))
                }
                else if onlyClassicTrash, depth == "0", path == restorePath {
                    guard restored else { return (404, Data(), nil, nil) }
                    items = row(restorePath, folder: false, attributes: """
                        <d:getcontentlength>12</d:getcontentlength><d:getetag>"retired"</d:getetag>
                        <o:fileid>83</o:fileid><o:id>00000083oc-generated</o:id><o:permissions>RG</o:permissions>
                        """)
                }
                else if path == versionsRoot || path == versionsRoot + "/" || path == historicalPath {
                    let extra = approval ? "<nc:version-label>Draft</nc:version-label>"
                        : "<d:getlastmodified>Fri, 30 Aug 2024 06:40:00 GMT</d:getlastmodified>"
                    let values = "<d:getcontentlength>\(historical.count)</d:getcontentlength><d:getetag>\(historicalTag)</d:getetag>" + extra
                    let historicalRow = row(historicalPath, folder: false, attributes: values)
                    if approval && path == historicalPath && depth == "0" { items = historicalRow }
                    else if !approval && depth == "1" && spelledPath == versionsRoot + "/" {
                        guard requestedProperties?.contains("<d:getlastmodified/>") == true else { throw WebDAVFailure.changed }
                        items = row(spelledPath, folder: true) + historicalRow
                    } else if approval && depth == "1" && spelledPath == versionsRoot + "/" {
                        let live = "<d:getcontentlength>\(readme.count)</d:getcontentlength><d:getetag>\(currentRevision)</d:getetag>"
                        items = row(spelledPath, folder: true)
                            + row(versionsRoot + "/" + currentRevision, folder: false, attributes: live) + historicalRow
                    } else { throw WebDAVFailure.changed }
                }
                else if depth == "0" && path == readmePath { items = readmeRow }
                else if depth == "0" && path == reportPath && versionedReport { items = report }
                else if depth == "0" && spelledPath == root { items = wantsQuota ? quota : rootRow }
                else if depth == "0" && spelledPath == reportsPath { items = reportsRow }
                else if depth == "0" && path == reportsPath + "Inside" {
                    guard inside else { return (404, Data(), nil, nil) }
                    items = insideRow
                }
                else if depth == "0" && (path == root + "Created" || path == root + "Unconfirmed") {
                    guard created && path == root + "Created" else { return (404, Data(), nil, nil) }
                    items = createdRow
                }
                else if depth == "1" {
                    switch spelledPath {
                    case root: items = rootRow + reportsRow + readmeRow + (created ? createdRow : "")
                    case reportsPath:
                        items = reportsRow + (versionedReport ? quarterly
                            : row(reportsPath + "Results.txt", folder: false,
                                attributes: "<o:fileid>26</o:fileid><o:id>00000026oc-generated</o:id>"))
                            + (inside ? insideRow : "")
                    case quarterlyPath where versionedReport: items = quarterly + report
                    case reportsPath + "Inside/" where inside: items = insideRow
                    case root + "Created/" where created: items = createdRow
                    default: throw WebDAVFailure.changed
                    }
                } else {
                    throw WebDAVFailure.unexpectedReply
                }
                let envelope = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">"#
                return (207, Data((envelope + items + "</d:multistatus>").utf8), nil, nil)
            default: throw WebDAVFailure.unexpectedReply
            }
        }
        let session = WebDAVSession(serverChanges: serverChanges, generatedRequest: fixtureRequest)
        let server = try WebDAVServer(address: "https://nextcloud.example.test/files")
        let page = if approval {
            try await session.connect(to: server) { url in url.host == "nextcloud.example.test" }
        } else {
            try await session.connectOwnCloud(to: server, username: username, appPassword: secret)
        }
        let local = browser.activeID
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
            "The checked Nextcloud listing could not open as a native tab")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        if reportJourney == .commentPost {
            var alert: NSAlert?
            owner.commentsAlertForVerification = { alert = $0 }
            defer { owner.commentsAlertForVerification = nil }
            let action = #selector(BrowserViewController.postNextcloudComment(_:))
            let initialPosts = await commentPosts.count
            try require(initialPosts == 0 && !browser.commandEnabled(action), "Without a selection the comment command was live")
            guard let index = page.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item) else { throw Failure.missingButton }
            func compose(post: Bool) async throws {
                try require(NSApp.sendAction(action, to: browser, from: item), "Open the selected-file comment composer")
                try await wait("Show the comment composer") {
                    browser.view.window?.attachedSheet?.contentView.map { find("Post Comment", in: $0) != nil } == true
                }
                guard let content = browser.view.window?.attachedSheet?.contentView, let confirm = find("Post Comment", in: content),
                      let cancel = find("Cancel", in: content),
                      let input = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTextField })
                        .first(where: { $0.accessibilityLabel() == "Comment" })
                else { throw Failure.missingButton }
                try require(!confirm.isEnabled, "An empty draft was eligible to post")
                input.stringValue = commentDraft
                input.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: input))
                try require(confirm.isEnabled, "An eligible comment could not be posted")
                (post ? confirm : cancel).performClick(nil)
                try await wait("Settle the comment choice") { !owner.isLoading }
            }
            try await compose(post: false)
            try require(await commentPosts.count == 0, "Cancel created a server comment")
            try await compose(post: true)
            try require(await commentVerifications.count == 1 && owner.actionStatus == "Posted the comment in Nextcloud.",
                "The checked comment was not confirmed")
            try await compose(post: true)
            try require(owner.actionStatus == "Comment unconfirmed. Check Comments before posting again." && !browser.commandEnabled(action),
                "An unconfirmed comment allowed another submission without review")
            browser.showNextcloudComments(nil)
            try await wait("Review the file comments without reposting") { !owner.isLoading && alert != nil }
            let counts = await (commentPosts.count, commentVerifications.count, commentReads.count, bodyReads.count, mutations.names)
            try require(counts.0 == 2 && counts.1 == 1 && counts.2 == 1 && counts.3 == 0 && counts.4.isEmpty
                && alert?.informativeText.contains("Check whether your comment appears here") == true,
                "An external response, read-only report or cancel escaped the exact comment request")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        if reportJourney == .itemActivity {
            let action = #selector(BrowserViewController.showNextcloudItemActivity(_:))
            var alert: NSAlert?
            owner.itemActivityAlertForVerification = { alert = $0 }
            defer { owner.itemActivityAlertForVerification = nil }
            try require(await itemActivityReads.count == 0 && !browser.commandEnabled(action), "Activity read without a selected file")
            guard let index = page.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item),
                  NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
            try await wait("Read the checked Nextcloud item activity") { !owner.isLoading && alert != nil }
            let content = (alert?.accessoryView as? NSScrollView)?.documentView as? NSTextView
            try require(alert?.messageText == "Nextcloud File Activity" && content?.isEditable == false
                && content?.isAutomaticLinkDetectionEnabled == false && content?.string.hasSuffix("\nChanged the generated file") == true
                && content?.string.contains("Another.txt") == false && alert?.informativeText.contains("Some events") == true
                && browser.statusContextMetrics.stringValue.contains("1 recent event shown")
                && browser.statusContextButton.title == "Item Activity…", "File-scoped plain activity or footer was missing")
            alert = nil
            try require(NSApp.sendAction(action, to: browser, from: item), "Check Nextcloud activity again")
            try await wait("Refuse activity for a replaced source") {
                !owner.isLoading && owner.actionStatus == WebDAVFailure.changed.userMessage
            }
            let counts = await (itemActivityReads.count, commentReads.count, bodyReads.count, mutations.names, favoriteChanges.names)
            try require(alert == nil && counts.0 == 2 && counts.1 == 0 && counts.2 == 0 && counts.3.isEmpty && counts.4.isEmpty
                && owner.page?.id == page.id, "Activity retargeted or fetched contents")
            owner.table.deselectAll(nil)
            try require(browser.statusContextMetrics.isHidden, "The activity count outlived its selection")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The activity connection did not drain")
            return
        }
        if reportJourney == .comments {
            let action = #selector(BrowserViewController.showNextcloudComments(_:))
            var alert: NSAlert?
            owner.commentsAlertForVerification = { alert = $0 }
            defer { owner.commentsAlertForVerification = nil }
            try require(await commentReads.count == 0 && !browser.commandEnabled(action), "Comments read without a selected file")
            guard let index = page.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            try require(!browser.commandEnabled(#selector(BrowserViewController.postNextcloudComment(_:))),
                "A read-only Nextcloud connection could post a comment")
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item) else { throw Failure.missingButton }
            try require(browser.statusContextButton.title == "Comments…" && NSApp.sendAction(action, to: browser, from: item),
                "Nextcloud Comments was missing from the selected file")
            try await wait("Read the checked Nextcloud comments") { !owner.isLoading && alert != nil }
            let text = (alert?.accessoryView as? NSScrollView)?.documentView as? NSTextView
            try require(alert?.messageText == "Nextcloud Comments" && text?.isEditable == false
                && text?.isAutomaticLinkDetectionEnabled == false && text?.string == "Generated Partner · Unread\nReview & revise.",
                "The server comment did not appear as read-only text")
            alert = nil
            try require(NSApp.sendAction(action, to: browser, from: item), "Check the selected file again")
            try await wait("Refuse comments for a replaced source") {
                !owner.isLoading && owner.actionStatus == WebDAVFailure.changed.userMessage
            }
            let counts = await (commentReads.count, bodyReads.count, mutations.names, favoriteChanges.names)
            try require(alert == nil && counts.0 == 2 && counts.1 == 0 && counts.2.isEmpty && counts.3.isEmpty && owner.page?.id == page.id,
                "Comments retargeted, marked as read, or loaded file contents")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "The comments connection did not drain")
            return
        }
        if reportJourney == .publicLinks {
            try await verifyClassicPublicLinks(in: browser, owner: owner, reads: publicLinkReads, provider: provider)
            let (bodies, writes) = await (bodyReads.count, mutations.names)
            try require(bodies == 0 && writes.isEmpty, "Existing public links opened file data or requested a server change")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        if reportJourney == .recentFiles {
            let action = #selector(BrowserViewController.showRecentlyModifiedInNextcloud(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.go, target: browser)) else { throw Failure.missingButton }
            try require(item.title == "Recently Modified" && browser.validateMenuItem(item)
                && NSApp.sendAction(action, to: browser, from: item), "Recently Modified did not run from the Go menu")
            try await wait("Nextcloud recent metadata") { owner.page?.folder.isRecentFiles == true && !owner.isLoading }
            try require(owner.page?.items.map(\.name) == ["Results.txt", "Readme.txt"]
                && browser.statusContext.stringValue.contains("Recently modified · Read-only")
                && !browser.commandEnabled(action) && !owner.canCreateFolder, "The recent view lost its order or read-only scope")
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            try require(!browser.commandEnabled(#selector(BrowserViewController.downloadWebDAVSelection(_:))),
                "A recent metadata row acquired a direct download")
            browser.openSelection(nil)
            try await wait("Find the recent file in its checked folder") {
                guard let page = owner.page, let index = owner.listing.selectedSourceIndex else { return false }
                return !owner.isLoading && page.folder.name == "Reports" && page.items[index].name == "Results.txt"
            }
            let reads = await bodyReads.count
            try require(await nameSearches.count == 1 && reads == 0, "The recent view fetched a file body or repeated the search")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        if reportJourney == .incomingShares {
            guard let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
            let action = #selector(BrowserViewController.browseClassicIncomingShares(_:))
            @MainActor func pick(_ choice: String) async throws {
                let menu = BrowserMenus.menu(.go, target: browser)
                guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
                      NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
                try await wait("Show the provider's received shares") {
                    window.attachedSheet?.title == "Shared with Me in \(provider.name)"
                }
                guard let content = window.attachedSheet?.contentView, let button = find(choice, in: content) else { throw Failure.missingButton }
                try require(UIVerification.nativeTables(in: content).first?.numberOfRows == 1,
                    "An unaccepted share appeared as an eligible mounted item")
                button.performClick(nil)
            }
            try await pick("Cancel")
            try await wait("Cancel the incoming share catalog") { !owner.isLoading && window.attachedSheet == nil }
            try require(await incomingDetails.count == 0 && browser.activeID == tab, "Cancel opened an incoming share")
            if !approval {
                try await pick("Open Read-Only Tab")
                try await wait("Refuse a share that left the accepted catalog") { !owner.isLoading && window.attachedSheet == nil }
                try require(browser.activeID == tab && owner.actionStatus != nil, "A no-longer-accepted share opened a tab")
            }
            try await pick("Open Read-Only Tab")
            try await wait("Finish opening the incoming share") { !owner.isLoading && window.attachedSheet == nil }
            let facts = await (incomingCatalogs.count, incomingDetails.count, bodyReads.count)
            try require(browser.activeID != tab, "Open did not install the share tab (list \(facts.0), selected \(facts.1)): \(owner.actionStatus ?? "no status")")
            try await wait("Open the checked incoming file in a read-only tab") {
                guard browser.activeID != tab, let opened = browser.currentWebDAVTab, let listing = opened.page,
                      !opened.isLoading, let index = opened.listing.selectedSourceIndex else { return false }
                return listing.serverChanges == .readOnly && !listing.canCreateFolder && !listing.canCreateFileCopy
                    && listing.items[index].name == "Shared.txt"
            }
            try require(facts == (approval ? (2, 2, 0) : (6, 0, 0)) && owner.page?.id == page.id,
                "Opening the share read a body or changed its source tab")
            browser.closeTab(id: browser.activeID)
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        let privateRoot = root.appendingPathComponent("webdav-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: privateRoot).prepare()
        let history = WebDAVFolderHistory(stateDirectory: privateRoot)
        owner.folderHistoryForVerification = history
        try require(page.folder.provider == provider && tab != local && browser.isRemoteLocation && browser.location.directoryURL == nil
            && browser.activeFileView === owner.table && owner.page?.id == page.id && owner.table.numberOfRows == 2,
            "The native Nextcloud tab did not adopt the checked initial page")
        try require(browser.cloudStorageLocationRows.contains {
            $0.location == .webDAV(page.folder) && $0.detail == "nextcloud.example.test/files"
        } && browser.statusContext.stringValue.contains("nextcloud.example.test/files")
            && browser.statusContext.stringValue.contains("Connected as "),
            "The connected WebDAV tab or its checked server label was missing")
        if approval {
            let capture = root.appendingPathComponent("connected-cloud-connections.png")
            let choice = try await browser.verifyCloudConnectionChooser(to: capture)
            try require(choice, "The connected provider chooser did not expose its native filter")
        }
        try require(owner.storageStatus == nil && owner.canCheckStorage, "The server storage action was unavailable")
        owner.checkStorage()
        try await wait("WebDAV explicit storage") {
            owner.storageStatus?.available == .bytes(5 << 20) && owner.storageStatus?.usedBytes == 1024 && !owner.isLoading
        }
        try require(browser.statusContext.stringValue.contains("available")
            && browser.statusStorage.usage == .init(used: 1024, limit: (5 << 20) + 1024, title: "Reported folder storage"),
            "Server storage did not reach the current browser footer")
        owner.table.selectRowIndexes(.init(integer: 1), byExtendingSelection: false)
        try require(browser.status.stringValue.contains("1 file selected")
            && browser.status.stringValue.contains(FileSizeText.string(Int64(readme.count)))
            && browser.statusContext.stringValue.contains("available"),
            "The current file size replaced or failed to accompany the server status")
        try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.downloadWebDAVSelection(_:))),
            "The checked Nextcloud text and download actions were unavailable")
        if onlyClassicTrash {
            owner.ownCloudRestoreHistoryForVerification = .init(stateDirectory: privateRoot)
            try await verifyWebDAVTrash(in: browser, owner: owner, access: "Can restore eligible files")
            try require(owner.canReviewOwnCloudRestores && !owner.canRestoreOwnCloudSelection,
                "The ownCloud root did not retain review separately from restore")
            browser.openWebDAVTrash(nil)
            try await wait("ownCloud Trash for Restore") { owner.page?.folder.isTrash == true && !owner.isLoading }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let openFormer = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
            browser.focusBrowserContent()
            guard let formerItem = BrowserMenus.commandItem(openFormer, in: BrowserMenus.menu(.file, target: browser)) else {
                throw Failure.missingButton
            }
            try require(formerItem.title == "Open Former Folder in New Tab" && browser.validateMenuItem(formerItem)
                && NSApp.sendAction(openFormer, to: browser, from: formerItem), "Open the checked ownCloud former folder")
            try await wait("Read-only former ownCloud folder opens separately") {
                browser.activeID != tab && browser.currentWebDAVTab?.page?.folder.name == "Reports"
                    && browser.currentWebDAVTab?.page?.path.count == 2
                    && browser.currentWebDAVTab?.page?.serverChanges == .readOnly
            }
            try require(await restores.names.isEmpty && owner.page?.items.map(\.name) == ["Old.txt"],
                "Opening the former folder changed the Trash state")
            browser.closeTab(id: browser.activeID)
            try await wait("Return to the untouched ownCloud Trash tab") { browser.activeID == tab && !owner.isLoading }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let restore = #selector(BrowserViewController.restoreOwnCloudSelection(_:))
            let restoreWithName = #selector(BrowserViewController.restoreOwnCloudSelectionWithDifferentName(_:))
            func showRestore(_ command: Selector) async throws -> NSView {
                browser.focusBrowserContent()
                guard let item = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser))
                else { throw Failure.invalid }
                try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
                    "Dispatch checked ownCloud Trash restore")
                try await wait("ownCloud Restore confirmation") {
                    browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Restore File", in: $0) != nil } == true
                }
                guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
                return content
            }
            if serverChanges == .qualifiedWrites {
                let alternate = try await showRestore(restoreWithName)
                guard let cancelAlternate = find("Cancel", in: alternate),
                      let disabledRestore = find("Restore File", in: alternate) else { throw Failure.missingButton }
                try require(!disabledRestore.isEnabled, "Restore With a Different Name accepted the unchanged name")
                cancelAlternate.performClick(nil)
                try await wait("Cancel ownCloud alternate-name Restore") { !owner.isLoading }
                try require(await restores.names.isEmpty, "Closing the name sheet submitted a restore")
            } else {
                try require(BrowserMenus.commandItem(restoreWithName, in: BrowserMenus.menu(.file, target: browser)) == nil,
                    "Preview Trash offered the Development alternate-name restore")
            }
            let cancelled = try await showRestore(restore)
            guard let cancel = find("Cancel", in: cancelled) else { throw Failure.missingButton }
            cancel.performClick(nil)
            try await wait("Cancel ownCloud Restore") { !owner.isLoading }
            try require(await restores.names.isEmpty, "Cancel submitted a restore")
            let accepted = try await showRestore(restore)
            guard let confirm = find("Restore File", in: accepted) else { throw Failure.missingButton }
            confirm.performClick(nil)
            try await wait("Read ownCloud restore result") {
                !owner.isLoading && owner.page?.items.isEmpty == true && owner.actionStatus == "Restored in ownCloud."
            }
            try require(await restores.names == ["Old.txt"] && owner.canReviewOwnCloudRestores && !owner.hasOwnCloudRestoreActivity,
                "The server received more than one Restore or the verified receipt stayed pending")
            let counters = await (bodyReads.count, historicalReads.count, mutations.names.isEmpty, favoriteChanges.names.isEmpty)
            try require(counters.0 == 0 && counters.1 == 0 && counters.2 && counters.3,
                "Classic ownCloud Trash used a content reader or writer")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession,
                "The classic ownCloud Trash tab did not drain")
            return
        }
        if onlyClassicVersions {
            try require(!approval && !owner.canCopyEarlierVersionOnServer,
                "Classic version history admitted a Nextcloud write action")
            try await verifyWebDAVVersions(in: browser, owner: owner, label: nil)
            try await verifyWebDAVVersionDownload(in: browser, owner: owner, root: root, bytes: historical,
                readCount: { await historicalReads.count })
            let wroteNothing = await (mutations.names.isEmpty, favoriteChanges.names.isEmpty)
            try require(wroteNothing.0 && wroteNothing.1,
                "Classic version history used a provider writer")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession,
                "The classic version browser did not drain")
            return
        }
        if serverChanges == .readOnly {
            try require(!page.allowsFolderChanges && browser.statusContext.stringValue.contains("Read-only")
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.changeWebDAVFavorite(_:)))
                && !owner.canReviewFolderActivity && owner.canOpenFavorites && owner.canOpenTrash,
                "A read-only Nextcloud tab lost a read action or acquired a server write")
            try await verifyProviderCopyToLocalPane(in: browser, root: root, name: "Readme.txt", contents: readme, readCount: { await bodyReads.count }) {
                !owner.isLoading
            }
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession,
                "The read-only Nextcloud browser did not drain")
            return
        }
        if serverChanges == .previewCheckedChanges {
            if !approval {
                owner.fileCopyHistoryForVerification = .ownCloudServer(stateDirectory: privateRoot)
                let folderCommand = #selector(BrowserViewController.createFolder(_:))
                let fileCommand = #selector(BrowserViewController.createTextFile(_:))
                let favoriteCommand = #selector(BrowserViewController.changeWebDAVFavorite(_:))
                try require(page.canCreateFolder && page.canCreateEmptyTextFile && !page.canCreateFileCopy && owner.canOpenTrash
                    && browser.statusContext.stringValue.contains("Can create files and folders")
                    && browser.commandEnabled(folderCommand) && browser.commandEnabled(fileCommand) && !browser.commandEnabled(favoriteCommand),
                    "The classic ownCloud Preview did not offer its checked folder and empty file commands")
                guard let item = BrowserMenus.commandItem(folderCommand, in: BrowserMenus.menu(.file, target: browser))
                else { throw Failure.invalid }
                func review() async throws -> NSView {
                    browser.focusBrowserContent()
                    try require(browser.validateMenuItem(item) && NSApp.sendAction(folderCommand, to: browser, from: item),
                        "Dispatch checked ownCloud folder creation")
                    try await wait("Review the classic ownCloud folder name") {
                        browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Create Folder", in: $0) != nil } == true
                    }
                    guard let content = browser.viewIfLoaded?.window?.attachedSheet?.contentView else { throw Failure.missingButton }
                    return content
                }
                let cancelled = try await review()
                guard let cancel = find("Cancel", in: cancelled) else { throw Failure.missingButton }
                cancel.performClick(nil)
                try await wait("Cancel the classic ownCloud creation") { !owner.isLoading }
                try require(await mutations.names.isEmpty, "Cancel submitted a classic ownCloud request")
                let accepted = try await review()
                guard let confirm = find("Create Folder", in: accepted), let name = UIVerification.viewTree(from: accepted)
                    .compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Folder name" })
                else { throw Failure.missingButton }
                name.stringValue = "Created"
                name.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: name))
                try require(confirm.isEnabled, "The checked ownCloud folder name was refused")
                confirm.performClick(nil)
                try await wait("Read the created ownCloud folder") {
                    !owner.isLoading && owner.page?.items.contains { $0.name == "Created" && $0.isFolder } == true
                }
                try require(await mutations.names == ["Created"] && owner.actionStatus?.contains("Folder created") == true
                    && !owner.hasFolderActivity, "The ownCloud writer sent more than one change or lacked exact readback")
                browser.closeTab(id: tab)
                await ApplicationWebDAV.shared.closeAndDrain()
                try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession,
                    "The classic ownCloud Preview browser did not drain")
                return
            }
            try require(page.canCreateFolder && page.canCreateFileCopy && browser.statusContext.stringValue.contains("Can create files and folders")
                && browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
                && browser.commandEnabled(#selector(BrowserViewController.changeWebDAVFavorite(_:)))
                && owner.canOpenFavorites && owner.canOpenTrash, "The Nextcloud Preview policy omitted a checked action")
            browser.changeWebDAVFavorite(nil)
            try await wait("Nextcloud Preview favorite readback") {
                !owner.isLoading && owner.page?.items.contains { $0.name == "Readme.txt" && $0.isFavorite == true } == true
            }
            let prompt = browser.operationNamePrompt
            defer { browser.operationNamePrompt = prompt }
            browser.operationNamePrompt = { _, _ in "Created" }
            browser.createFolder(nil)
            try await wait("Nextcloud Preview folder created") {
                !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Created" && $0.isFolder }) == true
            }
            browser.operationNamePrompt = { _, _ in "Unconfirmed" }
            browser.createFolder(nil)
            try await wait("Nextcloud Preview folder Activity") { !owner.isLoading && owner.hasFolderActivity }
            guard let activityPage = owner.page else { throw Failure.invalid }
            let records = try await session.pendingFolderReviews(in: activityPage, history: history)
            let submitted = await mutations.names
            try require(records.map(\.name) == ["Unconfirmed"] && submitted == ["Created", "Unconfirmed"],
                "Nextcloud Preview repeated a folder write or lost Folder Activity")
            try require(await favoriteChanges.names == ["Readme.txt"], "Nextcloud Preview repeated a favorite change")
            browser.closeTab(id: tab)
            await ApplicationWebDAV.shared.closeAndDrain()
            return
        }
        let browserLink = #selector(BrowserViewController.openSelectionInNextcloud(_:))
        if approval {
            var opened: URL?
            owner.browserLinkForVerification = { opened = $0 }
            let commands = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(browserLink, in: commands) else { throw Failure.invalid }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(browserLink, to: browser, from: item),
                "The selected Nextcloud row omitted Open in Browser")
            try await wait("Nextcloud internal browser link") {
                !owner.isLoading && opened?.absoluteString == "https://nextcloud.example.test/files/index.php/f/10042"
            }
            try await verifyNextcloudCopyLink(in: browser, owner: owner, menu: commands)
            owner.browserLinkForVerification = nil
            let readsBefore = await bodyReads.count
            try await verifyNextcloudSharing(in: browser, owner: owner, root: root, reads: sharingReads, release: sharingRelease)
            try require(await bodyReads.count == readsBefore, "The Nextcloud sharing command read a file body")
        } else {
            try require(!browser.commandEnabled(browserLink) && !browser.commandEnabled(#selector(BrowserViewController.showNextcloudSharing(_:))),
                "Classic ownCloud acquired a Nextcloud-specific action")
        }
        browser.openSelection(nil)
        try await wait("Nextcloud read-only snapshot") { owner.verifiedSnapshotContents?.encoded == readme && !owner.isLoading }
        try await verifyProviderLocalDraft(in: browser, root: root, contents: readme) { !owner.isLoading }
        guard let listed = page.items.first(where: { $0.name == "Readme.txt" }),
              let draft = owner.connectedDraft(for: listed, in: page.folder) else { throw Failure.invalid }
        try require(draft.providerName == provider.name && draft.publication == nil && draft.original.isAvailable(),
            "The WebDAV draft did not retain only the original comparison action")
        let original = try await draft.original.read()
        try require(original.encoded == readme, "The WebDAV draft comparison did not read the checked original")
        if approval {
            try await verifyWebDAVVersions(in: browser, owner: owner)
            try await verifyWebDAVVersionDownload(in: browser, owner: owner, root: root, bytes: historical,
                readCount: { await historicalReads.count })
            try await verifyWebDAVOneDriveCopy(in: browser, owner: owner, root: root, contents: readme, reads: bodyReads)
            try await verifyProviderCopyToLocalPane(in: browser, root: root, name: "Readme.txt", contents: readme, readCount: { await bodyReads.count }) {
                !owner.isLoading
            }
            guard let index = owner.page?.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
            try await verifySingleCloudFileDrop(in: browser, listing: owner.listing, source: owner.localFileDrag, root: root,
                provider: "Nextcloud", sourceIndex: index, name: "Readme.txt", bytes: readme, readCount: { await bodyReads.count }, settled: { !owner.isLoading }) {
                    owner.actionStatus
                }
        } else {
            try require(!browser.commandEnabled(#selector(BrowserViewController.showWebDAVVersionHistory(_:))),
                "Classic ownCloud acquired the Nextcloud version route")
        }
        await folderFixture.arm()
        try await verifyWebDAVFolderDownload(in: browser, owner: owner, root: root, body: folderBody, reads: folderReads,
            release: folderReadRelease)
        await folderFixture.reset()
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("Nextcloud checked child") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        try require(!draft.original.isAvailable(), "An unrelated folder inherited the saved draft’s original")
        try require(browser.location.displayName == "Reports" && owner.table.numberOfRows == 1
            && browser.breadcrumbLocations.count == 2 && owner.storageStatus == nil,
            "The checked child retained the previous folder’s storage or lacked its breadcrumb")
        if approval {
            var opened: URL?
            owner.browserLinkForVerification = { opened = $0 }
            let menu = BrowserMenus.menu(.go, target: browser)
            let action = #selector(BrowserViewController.openNextcloudFolderInBrowser(_:))
            guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
            try require(owner.table.numberOfSelectedRows == 0 && browser.validateMenuItem(item)
                && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
                && NSApp.sendAction(action, to: browser, from: item), "The checked folder omitted its browser actions")
            try await wait("Nextcloud current folder link") {
                !owner.isLoading && opened?.absoluteString == "https://nextcloud.example.test/files/index.php/f/11"
            }
            try await verifyNextcloudCopyLink(in: browser, owner: owner, menu: menu, folder: true)
            owner.browserLinkForVerification = nil
        } else {
            try require(!browser.commandEnabled(#selector(BrowserViewController.openNextcloudFolderInBrowser(_:))),
                "Classic ownCloud acquired a Nextcloud folder handoff")
        }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(!browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.downloadWebDAVSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.editTextInTraverse(_:))),
            "An unversioned Nextcloud file acquired a body-read action")
        let priorNamePrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = priorNamePrompt }
        browser.operationNamePrompt = { _, _ in "Inside" }
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "The checked WebDAV child folder did not admit New Folder")
        browser.createFolder(nil)
        try await wait("WebDAV nested folder creation") {
            !owner.isLoading && owner.page?.folder.name == "Reports" && owner.page?.items.contains(where: { $0.name == "Inside" }) == true
        }
        browser.goBack(nil)
        try await wait("Nextcloud Back") { owner.page?.folder.isRoot == true && !owner.isLoading }
        browser.goForward(nil)
        try await wait("Nextcloud Forward") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        browser.goUp(nil)
        try await wait("Nextcloud Up") { owner.page?.folder.isRoot == true && !owner.isLoading }
        guard let reportIndex = owner.page?.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(reportIndex)
        let prior = owner.page?.id
        browser.refresh(nil)
        try await wait("Nextcloud Refresh") { owner.page?.id != prior && owner.page?.folder.isRoot == true && !owner.isLoading }
        let refreshedSelection = owner.listing.selectedSourceIndex.flatMap { index in
            owner.page?.items.indices.contains(index) == true ? owner.page?.items[index].name : nil
        }
        try require(refreshedSelection == "Reports", "Refreshing the checked WebDAV folder lost its selected provider identity")
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "The checked own-files root did not admit native New Folder")
        browser.operationNamePrompt = { _, _ in "Created" }
        browser.createFolder(nil)
        try await wait("WebDAV verified folder creation") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Created" }) == true
        }
        browser.operationNamePrompt = { _, _ in "Unconfirmed" }
        browser.createFolder(nil)
        try await wait("WebDAV unconfirmed folder activity") { !owner.isLoading && owner.hasFolderActivity }
        guard let activityPage = owner.page else { throw Failure.invalid }
        let records = try await session.pendingFolderReviews(in: activityPage, history: history)
        let submitted = await mutations.names
        try require(records.map(\.name) == ["Unconfirmed"] && submitted == ["Inside", "Created", "Unconfirmed"],
            "The WebDAV folder action replayed a request or lost its local review")
        try await verifyWebDAVFavorites(in: browser, owner: owner)
        try await verifyFavoriteChange(in: browser, owner: owner)
        if approval {
            try await verifyNextcloudNameSearch(in: browser, owner: owner, requests: nameSearches, bodies: bodyReads)
            try await verifyWebDAVTrash(in: browser, owner: owner)
        } else {
            try require(!browser.commandEnabled(#selector(BrowserViewController.openWebDAVTrash(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.findNamesInNextcloud(_:)))
                && BrowserMenus.menu(.go, target: browser).item(withTitle: "Nextcloud Trash") == nil,
                "Classic ownCloud acquired a Nextcloud-only route")
        }
        try require(await favoriteChanges.names == ["Readme.txt"], "Favorites sent the provider request more than once")
        if approval {
            try require(browser.location == .webDAV(owner.root), "The generated Nextcloud root was not current")
            browser.tabs[browser.activeIndex].nameCurrentConnection("Generated Studio")
            _ = await reconnectSteps.record("expired")
            browser.refresh(nil)
            try await wait("Nextcloud expired connection") {
                !owner.isConnected && !owner.isLoading && browser.statusContextButton.title == "Reconnect…"
            }
            guard let visit = WebDAVReconnectVisit(from: browser) else { throw Failure.invalid }
            let controls = try await ApplicationWebDAV.shared.verifyReconnectSurface(visit, settings: browser.settings,
                capture: root.appendingPathComponent("reconnect.png"))
            let selectedReconnect = browser.hasDefaultReconnectCloudChoiceForVerification(.webDAV(visit.location))
            let chooser = try await browser.verifyCloudConnectionChooser(to: root.appendingPathComponent("choose-reconnect.png"))
            try require(controls && selectedReconnect && chooser && owner.page == nil && owner.table.numberOfRows == 0
                && owner.table.contextMenuProvider?()?.item(withTitle: "Reconnect…") != nil && !owner.canDownload,
                "Nextcloud retained stale authority or lost its exact reconnect action")
            _ = await reconnectSteps.record("approved")
            let newSession = WebDAVSession(generatedRequest: fixtureRequest)
            let newPage = try await newSession.connect(to: server, matching: visit.identity) { url in url.host == "nextcloud.example.test" }
            let count = browser.tabs.count
            browser.selectTab(local)
            try require(!browser.hasDefaultReconnectCloudChoiceForVerification(.webDAV(visit.location))
                && !ApplicationWebDAV.shared.installGenerated(newSession, page: newPage, in: browser, replacing: visit),
                "A late reconnect replaced an unrelated tab")
            browser.selectTab(tab)
            guard let current = WebDAVReconnectVisit(from: browser) else { throw Failure.invalid }
            try require(ApplicationWebDAV.shared.installGenerated(newSession, page: newPage, in: browser, replacing: current)
                && browser.activeID == tab && browser.tabs.count == count && browser.currentWebDAVTab?.page?.id == newPage.id
                && browser.currentWebDAVTab?.root.connectionID != owner.root.connectionID
                && browser.tabs[browser.activeIndex].connectionName(for: .webDAV(newPage.folder)) == "Generated Studio"
                && !browser.hasDefaultReconnectCloudChoiceForVerification(.webDAV(newPage.folder))
                && !browser.commandEnabled(#selector(BrowserViewController.goBack(_:))),
                "Nextcloud did not reopen its checked root in the same tab with new navigation")
        }
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession
            && !browser.focusCloudStorageLocation(.webDAV(page.folder)),
            "Closing the Nextcloud tab did not drain its connection")
    }

    private static func verifyWebDAVOneDriveCopy(in browser: BrowserViewController, owner: WebDAVTabController,
                                                root: URL, contents: Data, reads: GeneratedProviderBodyReads) async throws {
        guard let workspace = browser.workspace, let original = owner.page?.id else { throw Failure.invalid }
        let writes = GeneratedWebDAVFolderCreates(), media = GeneratedProviderBodyReads()
        let session = oneDrivePaneCopyReceiver(contents: contents, writes: writes, mediaReads: media)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let destination = try await session.connect(consent.consent, callback: consent.callback)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root)), "Could not create the OneDrive receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        let local = peer.activeID
        try require(ApplicationOneDrive.shared.installGenerated(session, page: destination, in: peer),
            "Could not open the checked OneDrive receiver")
        let remote = peer.activeID
        guard let receiver = peer.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("webdav-pane-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        receiver.publicationHistoryForVerification = .init(stateDirectory: state)
        workspace.activate(browser, focus: false)
        let oldPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = oldPrompt }
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        let before = await reads.count
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item) && item.title == "Copy to OneDrive Pane…"
            && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
            && NSApp.sendAction(action, to: browser, from: item), "The current Nextcloud row did not offer a checked OneDrive copy")
        try await wait("Cancel the Nextcloud to OneDrive sheet") { !owner.isLoading && !receiver.isLoading }
        let afterCancel = await reads.count, cancelledWrites = await writes.names
        try require(afterCancel == before && cancelledWrites.isEmpty, "Cancelling the copy read or submitted a body")
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Copy.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the former Nextcloud copy destination") { peer.activeID == local && !owner.isLoading }
        let afterStale = await reads.count, staleWrites = await writes.names
        try require(afterStale == before && staleWrites.isEmpty, "A former OneDrive destination read or received a body")
        peer.selectTab(remote)
        try await wait("Return to the checked OneDrive receiver") { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, _ in "Copy.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Read back Nextcloud bytes in OneDrive") {
            !owner.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Copy.txt"]
        }
        let after = await reads.count, copied = await writes.names, readbacks = await media.count
        try require(after == before + 1 && copied == ["Copy.txt"] && readbacks == 1 && owner.page?.id == original
            && owner.actionStatus == "Copied to OneDrive.", "The copy changed the original or did not verify a single new item")
        receiver.listing.selectSourceIndex(0)
        try require(browser.compareSelectedText(with: peer), "The checked Nextcloud and OneDrive text rows could not be compared")
        try await wait("Compare checked Nextcloud and OneDrive revisions") { workspace.textComparisonWindow?.planForVerification != nil }
        guard let comparison = workspace.textComparisonWindow, let plan = comparison.planForVerification else { throw Failure.invalid }
        try require(plan.before.encoded == contents && plan.current.encoded == contents && comparison.labels.source == "Nextcloud and OneDrive",
            "The Nextcloud comparison did not capture both displayed snapshots")
        await comparison.closeAndDrain()
        peer.closeTab(id: remote)
        peer.closeTab(id: local)
        await ApplicationOneDrive.shared.closeAndDrain()
        workspace.activate(browser, focus: false)
    }

    private static func verifyNextcloudCopyLink(in browser: BrowserViewController, owner: WebDAVTabController,
                                               menu: NSMenu, folder: Bool = false) async throws {
        let action = folder ? #selector(BrowserViewController.copyNextcloudFolderLink(_:))
            : #selector(BrowserViewController.copyNextcloudLink(_:))
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        let board = NSPasteboard.withUniqueName(), previous = browser.transferPasteboard, writer = browser.clipboardWriter
        browser.transferPasteboard = board
        browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
        defer {
            browser.transferPasteboard = previous
            browser.clipboardWriter = writer
            board.releaseGlobally()
        }
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
            && NSApp.sendAction(action, to: browser, from: item), "The Nextcloud link action was unavailable")
        try await wait("Copy checked Nextcloud link") { !owner.isLoading }
        let expected = folder ? "https://nextcloud.example.test/files/index.php/f/11" : "https://nextcloud.example.test/files/index.php/f/10042"
        try require(board.string(forType: .string) == expected, "The checked Nextcloud link contained an unexpected address")
        if folder { return }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not start the changed clipboard case")
        board.clearContents()
        guard board.setString("newer clipboard", forType: .string) else { throw Failure.invalid }
        try await wait("Changed Nextcloud clipboard") { !owner.isLoading }
        try require(board.string(forType: .string) == "newer clipboard", "A delayed Nextcloud link replaced a newer clipboard value")
    }

    private static func verifyNextcloudSharing(in browser: BrowserViewController, owner: WebDAVTabController,
        root: URL, reads: GeneratedProviderBodyReads, release: GeneratedUploadRelease) async throws {
        let action = #selector(BrowserViewController.showNextcloudSharing(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        var reports: [NextcloudSharingDetails] = []
        owner.sharingDetailsForVerification = { reports.append($0) }
        defer { owner.sharingDetailsForVerification = nil }
        try require(item.title == "Nextcloud Details…" && browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Nextcloud Details…") != nil
            && NSApp.sendAction(action, to: browser, from: item), "The checked Nextcloud row omitted its native details")
        try await wait("Checked Nextcloud sharing properties") { !owner.isLoading && reports.count == 1 }
        guard let report = reports.first else { throw Failure.invalid }
        try require(report.owner == "Fixture owner" && report.location == .account && report.kinds == [.person, .link]
            && report.accountShares == .reported(total: 2, publicLinks: 1, expiringLinks: 1)
            && report.sharePermissions == [.read, .share] && report.systemTags == ["Project & plans", "Team review"]
            && report.fileLock == .locked(kind: .app, displayName: "Document Editor",
                createdAt: Date(timeIntervalSince1970: 1_795_687_200), expiration: .at(Date(timeIntervalSince1970: 1_795_689_000))),
            "The native Nextcloud action changed its reported sharing, tag or lock facts")
        let alert = WebDAVTabController.makeSharingAlert(report, for: "Readme.txt")
        alert.layout()
        let rendered = alert.accessoryView.map { UIVerification.viewTree(from: $0).compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        try require(rendered.contains("Shares from this account") && rendered.contains("1 · 1 with an expiry")
            && !rendered.contains(where: { $0.contains("Generated private") }), "Show aggregate counts and no private OCS fields")
        try await UIVerification.snapshot(alert.window, to: root.appendingPathComponent("nextcloud-details.png"))
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not start the stale Nextcloud sharing case")
        try await wait("Nextcloud sharing request in flight") {
            let count = await reads.count
            return owner.isLoading && count == 3
        }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        await release.release()
        try await wait("Changed Nextcloud sharing selection") { !owner.isLoading }
        try require(reports.count == 1, "Sharing details reached a later selection")
        owner.table.selectRowIndexes(.init(integer: 1), byExtendingSelection: false)
    }

    private static func verifyClassicPublicLinks(in browser: BrowserViewController, owner: WebDAVTabController,
        reads: GeneratedProviderBodyReads, provider: WebDAVProvider) async throws {
        let action = #selector(BrowserViewController.copyExistingPublicLink(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), let window = browser.viewIfLoaded?.window,
              let row = owner.page?.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
        try require(!browser.commandEnabled(action), "An unselected page offered a public link")
        owner.listing.selectSourceIndex(row)
        browser.focusBrowserContent()
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil,
            "The selected file did not offer its existing public links")
        let board = NSPasteboard.withUniqueName(), previous = browser.transferPasteboard, writer = browser.clipboardWriter
        browser.transferPasteboard = board
        browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
        defer { browser.transferPasteboard = previous; browser.clipboardWriter = writer; board.releaseGlobally() }
        let original = "Foreground clipboard"
        guard board.setString(original, forType: .string) else { throw Failure.invalid }

        func review() async throws -> NSView {
            try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch existing public link review")
            try await wait("Present the existing public links") { find("Copy Link", in: window.attachedSheet?.contentView) != nil }
            guard let view = window.attachedSheet?.contentView else { throw Failure.missingSheet }
            return view
        }
        let cancelView = try await review()
        guard let cancel = find("Cancel", in: cancelView) else { throw Failure.missingButton }
        let labels = UIVerification.viewTree(from: cancelView).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(labels.contains("Generated public listing") && !labels.contains(where: { $0.contains("GeneratedToken") || $0.contains("Generated edit link") }),
            "The sheet disclosed a link address or offered a link with editing permission")
        cancel.performClick(nil)
        try await wait("Cancel link review") { !owner.isLoading && window.attachedSheet == nil }
        let afterCancel = await reads.count
        try require(board.string(forType: .string) == original && afterCancel == 1,
            "Cancel wrote to the clipboard or rechecked an unselected link")

        let confirmed = try await review()
        guard let copy = find("Copy Link", in: confirmed) else { throw Failure.missingButton }
        copy.performClick(nil)
        try await wait("Copy the checked public link") { !owner.isLoading && window.attachedSheet == nil }
        let exact = "https://nextcloud.example.test/files/index.php/s/GeneratedToken01"
        let afterCopy = await reads.count
        try require(board.string(forType: .string) == exact && afterCopy == 3,
            "The clipboard did not receive the same checked link")

        let stale = try await review()
        guard let staleCopy = find("Copy Link", in: stale) else { throw Failure.missingButton }
        staleCopy.performClick(nil)
        try await wait("Refuse a link changed after review") { !owner.isLoading && window.attachedSheet == nil }
        let afterStale = await reads.count
        try require(board.string(forType: .string) == exact && afterStale == 5
            && owner.actionStatus == WebDAVFailure.changed.userMessage, "The changed address reached the clipboard")

        try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the outside-installation refusal")
        try await wait("Refuse an unrelated address") { !owner.isLoading }
        let afterOutside = await reads.count
        try require(window.attachedSheet == nil && board.string(forType: .string) == exact && afterOutside == 6,
            "The unrelated host reached the link review")

        let overwritten = try await review()
        guard let lastCopy = find("Copy Link", in: overwritten) else { throw Failure.missingButton }
        board.clearContents()
        guard board.setString("Newer clipboard", forType: .string) else { throw Failure.invalid }
        lastCopy.performClick(nil)
        try await wait("Preserve a changed clipboard") { !owner.isLoading && window.attachedSheet == nil }
        let afterClipboard = await reads.count
        try require(board.string(forType: .string) == "Newer clipboard" && afterClipboard == 8,
            "A checked link replaced a newer clipboard value")
        if provider == .ownCloudServer {
            try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch changed DAV owner check")
            try await wait("Refuse an owner changed after the OCS read") { !owner.isLoading }
            let count = await reads.count
            try require(count == 9 && window.attachedSheet == nil && board.string(forType: .string) == "Newer clipboard"
                && owner.actionStatus == WebDAVFailure.changed.userMessage, "A stale owning account reached the clipboard")
        }
    }

    private static func verifyNextcloudNameSearch(in browser: BrowserViewController, owner: WebDAVTabController,
                                                  requests: GeneratedProviderBodyReads, bodies: GeneratedProviderBodyReads) async throws {
        let action = #selector(BrowserViewController.findNamesInNextcloud(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        guard let item = menu.item(withTitle: "Find by Name in Nextcloud…"), let prior = owner.page?.id else { throw Failure.invalid }
        defer { owner.filenameQueryForVerification = nil }
        owner.filenameQueryForVerification = { nil }
        try require(item.action == action && browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The checked Nextcloud folder omitted server filename search")
        try await wait("Cancel Nextcloud filename search") { !owner.isLoading }
        try require(await requests.count == 0 && owner.page?.id == prior, "Cancelling filename search made a request or changed the page")

        owner.filenameQueryForVerification = { "Results" }
        try require(NSApp.sendAction(action, to: browser, from: item), "The Nextcloud search command could not be sent")
        try await wait("Nextcloud filename search") { owner.page?.folder.isSearch == true && !owner.isLoading }
        try require(!browser.commandEnabled(#selector(BrowserViewController.openNextcloudFolderInBrowser(_:))),
            "A virtual search folder acquired a Nextcloud folder link")
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(await requests.count == 1 && owner.page?.items.map(\.name) == ["Results.txt"]
            && owner.page?.items.first?.containingFolderNames == ["Reports"]
            && owner.table.tableColumn(withIdentifier: .init("location"))?.isHidden == false
            && browser.status.stringValue.contains("Partial search") && browser.breadcrumbLocations.count == 2
            && !owner.canCheckStorage && !owner.canCreateFolder && !owner.canChangeFavorite && !owner.canOpenFavorites,
            "Nextcloud filename search lost its location, partial status or checked command scope")
        let open = #selector(BrowserViewController.openWebDAVFolderInNewTab(_:))
        let searchTab = browser.activeID, searchPage = owner.page?.id
        let priorReads = await bodies.count
        guard let folder = BrowserMenus.commandItem(open, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(folder), folder.title == "Show in Folder in New Tab",
              owner.table.contextMenuProvider?()?.item(withTitle: folder.title) != nil,
              NSApp.sendAction(open, to: browser, from: folder) else { throw Failure.missingButton }
        try await wait("Select the Nextcloud result in its own folder tab") {
            guard browser.activeID != searchTab, let branch = browser.currentWebDAVTab, branch !== owner,
                  let page = branch.page, let index = branch.listing.selectedSourceIndex else { return false }
            return page.folder.name == "Reports" && page.items[index].name == "Results.txt"
        }
        try require(await requests.count == 1 && owner.page?.id == searchPage, "The new folder reran or replaced the search")
        try require(await bodies.count == priorReads, "Viewing the folder read its selected file")
        browser.closeTab(id: browser.activeID)
        try await wait("Reload the original Nextcloud query when returning to its tab") {
            browser.activeID == searchTab && owner.page?.folder.isSearch == true && !owner.isLoading
        }
        try require(await requests.count == 2, "Returning to the search loaded a different scope")
        browser.goUp(nil)
        try await wait("Up from Nextcloud filename search") { owner.page?.folder.isRoot == true && !owner.isLoading }
    }

    static func verifyWebDAVTrash(in browser: BrowserViewController, owner: WebDAVTabController,
                                         file: String = "Old.txt", access: String = "Read-only") async throws {
        let name = "\(owner.root.provider.name) Trash"
        let menu = BrowserMenus.menu(.go, target: browser)
        let action = #selector(BrowserViewController.openWebDAVTrash(_:))
        guard let item = menu.item(withTitle: name) else { throw Failure.invalid }
        try require(item.action == action && browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The checked connection did not offer Trash")
        try await wait(name) { owner.page?.folder.isTrash == true && !owner.isLoading }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let location = owner.table.tableColumn(withIdentifier: .init("location"))
        let date = owner.table.tableColumn(withIdentifier: .init("modified"))
        try require(owner.page?.items.map(\.name) == [file] && browser.breadcrumbLocations.count == 2
            && owner.page?.items.first?.originalLocation == "Reports/" + file
            && owner.page?.items.first?.deletedAt != nil
            && location?.title == "Original Location" && location?.isHidden == false && date?.title == "Date Deleted"
            && browser.statusContext.stringValue.contains(access)
            && browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.downloadWebDAVSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.editTextInTraverse(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))) && !owner.canReviewFolderActivity,
            "Trash omitted metadata or acquired live-file actions")
        if owner.root.provider != .nextcloud {
            let fileMenu = BrowserMenus.menu(.file, target: browser)
            try require(!browser.commandEnabled(#selector(BrowserViewController.downloadNextcloudTrashCopy(_:)))
                && fileMenu.item(withTitle: "Download a Copy from Trash…") == nil,
                "Read-only Trash acquired a provider file-copy action")
        }
        let filter = String(file.prefix(3)).uppercased()
        browser.setRemoteLoadedQuery(filter)
        let id = owner.page?.id
        browser.refresh(nil)
        try await wait(name + " refresh") {
            owner.page?.folder.isTrash == true && owner.page?.id != id && !owner.isLoading && browser.remoteLoadedQuery == filter
        }
        try require(owner.table.numberOfRows == 1 && browser.status.stringValue.contains("1 of 1 loaded items shown"),
            "Trash refresh lost the active local name filter")
        browser.goUp(nil)
        try await wait(name + " Up") { owner.page?.folder.isRoot == true && !owner.isLoading }
        try require(location?.isHidden == true && date?.title == "Date Modified" && browser.remoteLoadedQuery.isEmpty,
            "Leaving Trash retained its columns in the ordinary folder")
    }

    private static func verifyWebDAVFavorites(in browser: BrowserViewController, owner: WebDAVTabController) async throws {
        let menu = BrowserMenus.menu(.go, target: browser)
        let action = #selector(BrowserViewController.openWebDAVFavorites(_:))
        guard let item = menu.item(withTitle: "Favorites") else { throw Failure.invalid }
        try require(item.action == action && browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The connected WebDAV browser had no native Favorites command")
        try await wait("WebDAV Favorites") { owner.page?.folder.isFavorites == true && !owner.isLoading }
        try require(owner.page?.items.map(\.name) == ["Reports", "Results.txt"] && browser.breadcrumbLocations.count == 2
            && owner.table.tableColumn(withIdentifier: .init("location"))?.isHidden == false
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))) && !owner.canReviewFolderActivity,
            "WebDAV Favorites omitted the reported rows, location, or read-only admission")
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("Open WebDAV favorite folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        try require(owner.table.tableColumn(withIdentifier: .init("location"))?.isHidden == true
            && owner.page?.items.contains(where: { $0.name == "Results.txt" }) == true,
            "Opening the checked favorite folder did not return to its normal listing")
        browser.goBack(nil)
        try await wait("WebDAV Favorites Back") { owner.page?.folder.isFavorites == true && !owner.isLoading }
    }

    private static func verifyFavoriteChange(in browser: BrowserViewController, owner: WebDAVTabController) async throws {
        browser.goUp(nil)
        try await wait("Up from WebDAV Favorites") { owner.page?.folder.isRoot == true && !owner.isLoading }
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "Readme.txt" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        let action = #selector(BrowserViewController.changeWebDAVFavorite(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        try require(browser.validateMenuItem(item) && item.title == "Add to Favorites"
            && NSApp.sendAction(action, to: browser, from: item), "The checked WebDAV file did not offer Add to Favorites")
        try await wait("Verified favorite change") {
            !owner.isLoading && owner.page?.items.first(where: { $0.name == "Readme.txt" })?.isFavorite == true
        }
        owner.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        try require(browser.validateMenuItem(item) && item.title == "Remove from Favorites",
            "Verified favorite state did not update the command")
    }

    actor GeneratedWebDAVFolderCreates {
        private(set) var names: [String] = []
        private(set) var stages: [String] = []
        func reached(_ stage: String) { stages.append(stage) }
        func contains(_ name: String) -> Bool { names.contains(name) }
        func record(_ name: String) -> Bool {
            guard !contains(name) else { return false }
            names.append(name)
            return true
        }
    }

    actor GeneratedProviderBodyReads {
        private(set) var count = 0
        func record() { count += 1 }
    }

    actor GeneratedComparisonFence {
        private(set) var armed = false
        private(set) var changed = false
        func arm() { armed = true }
        func readOtherSide() { if armed { changed = true } }
        func reset() { armed = false; changed = false }
    }

    actor GeneratedUploadRelease {
        private var released = false
        func release() { released = true }
        func waitForRelease() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !released {
                guard ContinuousClock.now < deadline else { throw Failure.invalid }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    static func verifyNextcloudVersionLabel(in browser: BrowserViewController, root: URL) async throws {
        let current = Data("Current generated version.\n".utf8), earlier = Data("Earlier generated version.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: current, initialFiles: ["Source.txt": current], earlier: earlier, paneMoveFixture: true)
        let session = WebDAVSession(serverChanges: .qualifiedWrites, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let page = try await session.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open the generated Nextcloud source")
        guard let owner = browser.currentWebDAVTab, let selected = page.items.first else { throw Failure.invalid }
        let state = root.appendingPathComponent("version-label-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = NextcloudVersionLabelHistory(stateDirectory: state)
        owner.versionLabelHistoryForVerification = history
        let action = #selector(BrowserViewController.labelEarlierNextcloudVersion(_:))
        let review = #selector(BrowserViewController.reviewNextcloudVersionLabels(_:))
        try require(BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) == nil,
            "Version label did not require a selected checked file")
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let change = BrowserMenus.commandItem(action, in: menu), let activity = BrowserMenus.commandItem(review, in: menu),
              browser.validateMenuItem(change), browser.validateMenuItem(activity),
              owner.table.contextMenuProvider?()?.item(withTitle: change.title) != nil else { throw Failure.missingButton }
        var choices = 0, prompts = 0
        owner.versionLabelChoiceForVerification = { versions, view in
            guard versions.count == 1, let version = versions.first, version.id == "1725000000", version.label == nil,
                  find("Continue", in: view)?.isEnabled == true else { return nil }
            choices += 1
            return version.id
        }
        let originalPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = originalPrompt; owner.versionLabelChoiceForVerification = nil }
        browser.operationNamePrompt = { title, previous in
            if title == "Set Version Label" && previous.isEmpty { prompts += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: change), "Open version label review")
        try await wait("Cancel at the version label prompt") { !owner.isLoading && prompts == 1 }
        try require(await wire.versionLabelWrites == 0, "Cancel submitted a Nextcloud label")
        browser.operationNamePrompt = { _, _ in "QA & review" }
        try require(NSApp.sendAction(action, to: browser, from: change), "Review the label and confirm")
        try await wait("Confirm the recorded Nextcloud version label") {
            !owner.isLoading && owner.actionStatus == "Saved the label on the earlier Nextcloud version."
        }
        let result = try await session.versionHistory(for: selected, in: page)
        let counters = await (wire.versionLabelWrites, wire.bodyReads, wire.versionReads, wire.putNames)
        try require(choices == 2 && counters == (1, 0, 0, []) && result.versions.first?.label == "QA & review",
            "Version labelling changed file data, sent two requests, or lost the saved label")
        try require(try await session.pendingNextcloudVersionLabels(in: page, history: history).isEmpty,
            "The verified label did not settle its local record")
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyWebDAVVersionCopy(in browser: BrowserViewController, root: URL, classic: Bool) async throws {
        let current = Data("Current generated document\n".utf8), saved = Data("Earlier generated document\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: current, initialFiles: ["Source.txt": current], earlier: saved,
            classicPermissions: classic)
        let session = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if classic {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else { try await session.connect(to: server) { _ in true } }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
            "The checked WebDAV source did not open")
        guard let owner = browser.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("version-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history: WebDAVFileCopyHistory = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        owner.fileCopyHistoryForVerification = history
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyEarlierVersionOnServer(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        if classic {
            try require(!owner.canCopyEarlierVersionOnServer && !browser.commandEnabled(action)
                && BrowserMenus.commandItem(action, in: menu) == nil && owner.canReviewCopies,
                "Classic ownCloud exposed staged historical publication or hid Copy Activity")
            guard let original = page.items.first else { throw Failure.invalid }
            let versions = try await session.versionHistory(for: original, in: page)
            guard let version = versions.versions.first else { throw Failure.invalid }
            let before = await wire.requests
            do {
                _ = try await session.copyEarlierVersionOnServer(id: version.id, from: versions, named: "Held.txt",
                    in: page, history: history) { true }
                throw Failure.invalid
            } catch WebDAVFailure.fileCopyUnavailable {}
            let (after, reads, stages) = await (wire.requests, wire.versionReads, wire.chunkLog)
            try require(after == before && reads == 0 && stages.isEmpty, "A held historical copy sent a provider request")
            return
        }
        let title = "Copy Earlier Version in Nextcloud"
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              item.title == title + "…",
              owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil else { throw Failure.missingButton }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt; owner.versionCopyChoiceForVerification = nil }
        var selectedVersionSheet = 0, selectedNameSheet = 0
        owner.versionCopyChoiceForVerification = { _, _ in selectedVersionSheet += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not cancel the earlier version picker")
        try await wait("Cancel the earlier version picker") { !owner.isLoading }
        try require(selectedVersionSheet == 1, "The generated version picker did not open. \(owner.actionStatus ?? "No status.")")
        owner.versionCopyChoiceForVerification = { report, content in
            @MainActor func hasChoice(in view: NSView) -> Bool {
                if let button = view as? NSButton, button.title == "Choose Version", button.isEnabled { return true }
                return view.subviews.contains { hasChoice(in: $0) }
            }
            guard hasChoice(in: content), report.versions.count == 1, let version = report.versions.first,
                  version.id == "1725000000", version.canCopyOnServer else { return nil }
            selectedVersionSheet += 1
            return version.id
        }
        browser.operationNamePrompt = { _, _ in selectedNameSheet += 1; return nil }
        browser.copyEarlierVersionOnServer(nil)
        try await wait("Cancel the earlier version filename") { !owner.isLoading && selectedNameSheet == 1 }
        let (earlyWrites, earlyStages, earlyReads) = await (wire.putNames, wire.chunkLog, wire.versionReads)
        try require(earlyWrites.isEmpty && earlyStages.isEmpty && earlyReads == 0 && selectedVersionSheet == 2,
            "A cancelled version copy moved bytes")

        browser.operationNamePrompt = { label, name in
            selectedNameSheet += 1
            return label == title && name == "Source (earlier version).txt" ? "Recovered.txt" : nil
        }
        browser.copyEarlierVersionOnServer(nil)
        try await wait("Show the checked separate version copy") {
            !owner.isLoading && owner.page?.items.map(\.name) == ["Recovered.txt", "Source.txt"]
                && owner.actionStatus == "Created “Recovered.txt” from the earlier version."
        }
        let exact = await wire.hasExactVersionCopy
        let (reads, writes, stages) = await (wire.versionReads, wire.putNames, wire.chunkLog)
        guard let final = owner.page else { throw Failure.invalid }
        let records = try await session.pendingFileCopies(in: final, history: history)
        try require(exact && reads == 2 && writes == ["Recovered.txt"] && stages.isEmpty && records.isEmpty
                    && selectedVersionSheet == 3 && selectedNameSheet == 2,
                    "The version copy did not publish one verified sibling and preserve the exact original")
    }

    static func verifyWebDAVVersionDraft(in browser: BrowserViewController, root: URL, classic: Bool) async throws {
        let current = Data("Current generated document\n".utf8), saved = Data("Earlier generated document\n".utf8)
        let provider: WebDAVProvider = classic ? .ownCloudServer : .nextcloud
        let wire = GeneratedNextcloudFileCopies(contents: current, initialFiles: ["Source.txt": current], earlier: saved,
            originalSaveFixture: classic, classicPermissions: classic)
        let session = WebDAVSession(serverChanges: classic ? .qualifiedWrites : .previewCheckedChanges, originalSaveProvider: provider, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let page = if classic {
            try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
        } else { try await session.connect(to: server) { _ in true } }
        try require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser), "Open a checked provider original")
        guard let owner = browser.currentWebDAVTab, let original = page.items.first else { throw Failure.invalid }
        let state = root.appendingPathComponent("version-draft-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let copyHistory: WebDAVFileCopyHistory = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        let originalHistory: WebDAVOriginalSaveHistory = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        owner.fileCopyHistoryForVerification = copyHistory
        owner.originalSaveHistoryForVerification = originalHistory
        let old = browser.recoverableFileOperations
        let localState = root.appendingPathComponent("state", isDirectory: true)
        let journal = localState.appendingPathComponent("history")
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: journal,
            protecting: [localState], activity: ApplicationFileActivity.beginOperation)
        let editors = ApplicationLocalTextEditors.shared
        defer {
            owner.versionChoiceForVerification = nil
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = old
        }
        var destinations = 0
        let output = root.appendingPathComponent("Local Earlier Version.txt")
        editors.previewCopyDestinationForVerification = { _, _ in
            destinations += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.showWebDAVVersionHistory(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item), "Version History is unavailable for the generated original")
        var reviews = 0
        owner.versionChoiceForVerification = { _, view in
            let option = find("Open as an editable local draft", in: view)
            if option?.state == .off { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "Review the earlier provider version")
        try await wait("Cancel Version History without reading the document") { !owner.isLoading }
        let early = await (wire.versionReads, wire.bodyReads, wire.putNames)
        try require(reviews == 1 && destinations == 0 && early == (0, 0, []),
            "The draft option was missing, defaulted on, or accessed file data before selection")
        owner.versionChoiceForVerification = { report, view in
            guard let version = report.versions.first(where: \.canReadText),
                  let option = find("Open as an editable local draft", in: view), option.isEnabled, option.state == .off else { return nil }
            return (version.id, .draft)
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "Open the earlier version as a local draft")
        try await wait("Write the verified local earlier draft") { !owner.isLoading }
        try require(destinations == 1 && owner.actionStatus?.contains("Saved a local copy.") == true,
            "The earlier version did not reach the local writer. \(owner.actionStatus ?? "No status.")")
        let reads = await (wire.versionReads, wire.bodyReads, wire.putNames)
        try require(reads == (1, 1, []) && (try Data(contentsOf: output)) == saved && owner.page?.id == page.id,
            "The earlier version opened different bytes, dropped the current source, or wrote to the provider")
        let available = try await session.versionHistory(for: original, in: page)
        guard let version = available.versions.first else { throw Failure.invalid }
        let capture = try await session.readVersionForLocalDraft(id: version.id, from: available, in: page)
        let binding = owner.connectedDraft(for: original, in: page.folder, original: capture.original, allowsOriginalSave: false)
        try require(capture.contents.encoded == saved
            && (classic ? binding?.publication == nil : binding?.publication?.isAvailable() == true) && binding?.originalSave == nil
            && !capture.original.canReviewOriginalSave(in: page),
            "The version draft did not retain its copy-only provider binding")
        let comparison = try await binding?.original.read().encoded
        let submitted = await wire.putNames
        try require(comparison == current && submitted.isEmpty,
            "The version draft could not compare the exact current original independently")
        let edited = try TextDocumentValue.original(Data("Edited local draft\n".utf8))
        do {
            _ = try await session.saveOriginalDraft(edited, of: capture.original, in: page, history: originalHistory) { true }
            throw Failure.invalid
        } catch WebDAVFailure.originalSaveUnavailable {}
        if classic {
            let currentDraft = try await session.readTextForEditing(original, in: page)
            guard let witness = currentDraft.draft, witness.canReviewOriginalSave(in: page),
                  let connected = owner.connectedDraft(for: original, in: page.folder, original: witness) else { throw Failure.invalid }
            try require(currentDraft.contents.encoded == current && connected.originalSave?.isAvailable() == true && connected.publication == nil,
                "The staged hold removed current local drafts or original Save")
            let before = await wire.requests
            for origin in [capture.original, witness] {
                do {
                    _ = try await session.publishDraftCopy(edited, named: "Held.txt", of: origin, in: page, history: copyHistory) { true }
                    throw Failure.invalid
                } catch WebDAVFailure.fileCopyUnavailable {}
            }
            let (after, stages) = await (wire.requests, wire.chunkLog)
            let pending = try await session.pendingFileCopies(in: page, history: copyHistory)
            try require(after == before && stages.isEmpty && pending.isEmpty,
                "A held current or historical draft submitted a request or left a record")
        }
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyWebDAVVersions(in browser: BrowserViewController, owner: WebDAVTabController,
                                             filename: String = "Readme.txt", label: String? = "Draft") async throws {
        let action = #selector(BrowserViewController.showWebDAVVersionHistory(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let actionItem = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        var shownCount: Int?
        owner.versionChoiceForVerification = { report, view in
            @MainActor func hasControl(_ target: String, in node: NSView) -> Bool {
                if (node as? NSButton)?.title == target { return true }
                return node.subviews.contains { hasControl(target, in: $0) }
            }
            guard hasControl("Compare to Current", in: view), let version = report.versions.first,
                  report.fileName == filename, version.label == label, version.canReadText else { return nil }
            shownCount = report.versions.count
            return (id: version.id, action: .compare)
        }
        defer { owner.versionChoiceForVerification = nil }
        let provider = owner.root.provider.name
        try require(browser.validateMenuItem(actionItem) && NSApp.sendAction(action, to: browser, from: actionItem),
            "\(provider) didn't dispatch its selected version history")
        try await wait("\(provider) saved/current comparison") {
            owner.verifiedVersionComparison?.changes.isEmpty == false && !owner.isLoading
        }
        let matchesCount = shownCount.map {
            browser.statusContextMetrics.stringValue.hasPrefix($0 == 1 ? "1 earlier version shown" : "\($0.formatted()) earlier versions shown")
        } == true
        try require(matchesCount && owner.actionStatus?.contains("saved and current") == true,
            "\(provider) history or its read-only comparison wasn't presented")
        let selected = owner.listing.selectedSourceIndices
        owner.table.deselectAll(nil)
        try require(!browser.statusContextMetrics.stringValue.contains("earlier version"), "The version count survived deselection")
        owner.listing.selectSourceIndices(selected)
    }

    static func verifyWebDAVVersionDownload(in browser: BrowserViewController, owner: WebDAVTabController,
        root: URL, bytes: Data, readCount: () async -> Int, expectedReads: Int = 1,
        replacingRoot: ((Bool) async -> Void)? = nil) async throws {
        let previous = browser.recoverableFileOperations
        let priorStaging = owner.downloadStagingForVerification
        let history = root.appendingPathComponent("provider-version-download-history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        browser.recoverableFileOperations = operations
        defer {
            browser.recoverableFileOperations = previous
            owner.versionChoiceForVerification = nil
            owner.chooseVersionDestinationForVerification = nil
            owner.downloadStagingForVerification = priorStaging
        }
        let action = #selector(BrowserViewController.showWebDAVVersionHistory(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        var stagingAvailable = priorStaging != nil
        var refusedLargeVersion = false
        owner.versionChoiceForVerification = { report, view in
            @MainActor func hasDownloadButton(in node: NSView) -> Bool {
                if let button = node as? NSButton, button.title == "Download Version…" { return button.isEnabled }
                return node.subviews.contains { hasDownloadButton(in: $0) }
            }
            guard let selected = report.versions.first else { return nil }
            let canChoose = report.canDownload(selected, stagingAvailable: stagingAvailable)
            let enabled = hasDownloadButton(in: view)
            if replacingRoot != nil && !stagingAvailable {
                refusedLargeVersion = selected.byteCount == Int64(bytes.count) && !canChoose && !enabled
            }
            guard canChoose, enabled else { return nil }
            return (id: selected.id, action: .download)
        }
        let before = await readCount()
        var choosers = 0
        owner.chooseVersionDestinationForVerification = { choosers += 1; return nil }
        let staging: URL?
        if replacingRoot != nil {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Inspect the large version without staging")
            try await wait("Withhold the large download when staging is unavailable") { !owner.isLoading && refusedLargeVersion }
            let readsWithoutStaging = await readCount()
            try require(choosers == 0 && readsWithoutStaging == before, "The large version bypassed private staging")
            let state = root.appendingPathComponent("private-personal-version", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.downloadStagingForVerification = state
            stagingAvailable = true
            staging = state
        } else { staging = nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The version download command was not available")
        try await wait("Cancel the version download picker") { !owner.isLoading && choosers == 1 }
        try require(await readCount() == before, "Cancelling the version destination read file bytes")
        let destination = root.appendingPathComponent("Downloaded Earlier Version.txt")
        owner.chooseVersionDestinationForVerification = { choosers += 1; return destination }
        let page = owner.page?.id
        let rejectsBeforeDestination = owner.root.provider == .ownCloudInfiniteScale
        if let replacingRoot {
            await replacingRoot(true)
            try require(NSApp.sendAction(action, to: browser, from: item), "Check the selected version after root replacement")
            try await wait("Refuse a changed Personal space before a version GET") {
                !owner.isLoading && choosers == (rejectsBeforeDestination ? 1 : 2)
                    && (!rejectsBeforeDestination || owner.actionStatus == WebDAVFailure.changed.userMessage)
            }
            await replacingRoot(false)
            try require(await readCount() == before && !FileManager.default.fileExists(atPath: destination.path),
                "A replaced Personal space admitted its earlier-version bytes")
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "The version download did not reopen")
        try await wait("Publish only the selected version") { !owner.isLoading && owner.actionStatus == "Downloaded the earlier version." }
        let marked = try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        let received = await readCount()
        let checked = await Task.detached { OperationAccessFixtureIO.readRegular(destination, maximum: bytes.count) }.value
        let expectedChoosers = replacingRoot == nil || rejectsBeforeDestination ? 2 : 3
        try require(choosers == expectedChoosers && received == before + expectedReads && owner.page?.id == page && marked && checked == bytes,
            "The version download changed the provider page or did not capture the exact marked version")
        if let staging {
            let namespace = staging.appendingPathComponent("webdav-download-staging", isDirectory: true)
            let entries = try FileManager.default.contentsOfDirectory(atPath: namespace.path).sorted()
            try require(entries == [".record-lock", ".traverse-webdav-download-v1"], "The earlier version left a named stage")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let result = await cold.undo(recordID: record.id)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path),
            "The historical local download could not be undone")
    }

    static func verifyWebDAVFolderDownload(in browser: BrowserViewController, owner: WebDAVTabController,
        root: URL, body: Data, reads: GeneratedProviderBodyReads, release: GeneratedUploadRelease,
        memberPath: [String] = ["Quarterly", "Results.txt"], replacingRoot: ((Bool) async -> Void)? = nil) async throws {
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(index)
        let priorEngine = browser.recoverableFileOperations
        let priorStaging = owner.downloadStagingForVerification
        let history = root.appendingPathComponent("provider-folder-download-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = priorEngine
            owner.folderDownloadDestinationForVerification = nil
            owner.downloadStagingForVerification = priorStaging
        }
        let command = #selector(BrowserViewController.downloadWebDAVFolderSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        var picks = 0
        owner.folderDownloadDestinationForVerification = { picks += 1; return nil }
        let page = owner.page?.id
        let staging: URL?
        if let replacingRoot {
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
                "Check the larger folder before staging is enabled")
            try await wait("Do not offer a destination without staging") { !owner.isLoading }
            try require(await reads.count == 0 && picks == 0, "The large folder bypassed its staging requirement")
            let state = root.appendingPathComponent("private-personal-folder", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.downloadStagingForVerification = state
            staging = state
            await replacingRoot(true)
            try require(NSApp.sendAction(command, to: browser, from: item), "Check the replaced Personal root")
            try await wait("Refuse a replaced Personal root") { !owner.isLoading }
            await replacingRoot(false)
            try require(await reads.count == 0 && picks == 0, "A replaced Personal root admitted a folder read")
        } else { staging = nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The selected WebDAV folder did not offer a download in the File menu")
        try await wait("Cancel the WebDAV folder download") { !owner.isLoading && picks == 1 }
        try require(await reads.count == 0, "Cancelling the folder destination read a provider file")
        let output = root.appendingPathComponent("Downloaded Reports", isDirectory: true)
        owner.folderDownloadDestinationForVerification = { picks += 1; return output }
        try require(NSApp.sendAction(command, to: browser, from: item), "The folder download action did not reopen")
        try await wait("Show the WebDAV transfer footer during the checked read") {
            await reads.count == 1 && owner.downloadProgress == .init(completed: 0, total: staging == nil ? 1 : body.count)
                && browser.statusContext.stringValue.contains("File transfer") && browser.statusContextButton.title == "Stop"
        }
        await release.release()
        try await wait("Publish the checked WebDAV folder") { !owner.isLoading && owner.actionStatus == "Folder downloaded." }
        try require(owner.downloadProgress == nil && !browser.statusContext.stringValue.contains("File transfer"),
            "The idle WebDAV footer retained a completed transfer")
        var tree = [output]
        for (index, component) in memberPath.enumerated() {
            guard let parent = tree.last else { throw Failure.invalid }
            tree.append(parent.appendingPathComponent(component, isDirectory: index + 1 < memberPath.count))
        }
        guard let member = tree.last, !memberPath.isEmpty else { throw Failure.invalid }
        for url in tree {
            let marked = try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
            try require(marked, "The local folder download lost an expected quarantine mark")
        }
        let copy = await Task.detached { OperationAccessFixtureIO.readRegular(member, maximum: body.count) }.value
        try require(await reads.count == 1 && picks == 2 && owner.page?.id == page && copy == body,
            "The local folder did not contain the checked bytes or changed the browser visit")
        if let staging {
            let namespace = staging.appendingPathComponent("webdav-download-staging", isDirectory: true)
            let entries = try FileManager.default.contentsOfDirectory(atPath: namespace.path).sorted()
            try require(entries == [".record-lock", ".traverse-webdav-download-v1"], "The large folder left a named stage")
        }
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let result = await cold.undo(recordID: record.id)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the generated WebDAV folder copy")
    }

    static func hasVersionDownloadButton(_ view: NSView) -> Bool {
        if let button = view as? NSButton, button.title == "Download Version…" { return button.isEnabled }
        return view.subviews.contains { hasVersionDownloadButton($0) }
    }

    static func choosesCloudVersionDownload(_ id: UUID, in view: NSView) -> CloudVersionPresentation.Choice? {
        hasVersionDownloadButton(view) ? .init(id: id, action: .download) : nil
    }

    static func verifyCloudVersionDownload(in browser: BrowserViewController, root: URL, action: Selector,
        menuKind: BrowserMenus.Kind = .file, bytes: Data, reads: GeneratedProviderBodyReads, page: () -> UUID?, settled: () -> Bool,
        status: () -> String?, pickingDestination: ((() -> URL?)?) -> Void) async throws {
        let priorEngine = browser.recoverableFileOperations
        let history = root.appendingPathComponent("provider-version-download-history", isDirectory: true)
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = priorEngine
            pickingDestination(nil)
        }
        let menu = BrowserMenus.menu(menuKind, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        let originalPage = page(), originalReads = await reads.count
        var choices = 0
        pickingDestination { choices += 1; return nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The selected version did not offer a local download")
        try await wait("Cancel the earlier-version download") { settled() && choices == 1 }
        try require(await reads.count == originalReads, "Cancelling before a destination read the version body")

        let output = root.appendingPathComponent("Downloaded Earlier Version.txt")
        pickingDestination { choices += 1; return output }
        try require(NSApp.sendAction(action, to: browser, from: item), "Version History did not reopen")
        try await wait("Publish the exact earlier version") { settled() && status() == "Downloaded the earlier version." }
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        let copy = await Task.detached { OperationAccessFixtureIO.readRegular(output, maximum: bytes.count) }.value
        try require(await reads.count == originalReads + 1 && choices == 2 && page() == originalPage && marked && copy == bytes,
            "The earlier version did not produce exactly one verified local copy")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let result = await cold.undo(recordID: record.id)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Local Undo did not remove the historical version copy")
    }

    static func verifySingleCloudFileDrop(in browser: BrowserViewController, listing: CloudFileListingView,
        source: CloudLocalFileDrag, root: URL, provider: String, sourceIndex: Int, name: String,
        bytes: Data, readCount: () async -> Int, settled: () -> Bool, status: () -> String?) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let history = root.appendingPathComponent("provider-drop-history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = operations
        defer { browser.recoverableFileOperations = previous }
        let occupied = root.appendingPathComponent("\(provider) Occupied Drop", isDirectory: true)
        let available = root.appendingPathComponent("\(provider) Vacant Drop", isDirectory: true)
        let canary = occupied.appendingPathComponent(name), output = available.appendingPathComponent(name)
        let original = Data("Existing generated object.\n".utf8)
        try await Task.detached {
            for folder in [occupied, available] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
            try original.write(to: canary, options: .withoutOverwriting)
        }.value
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(occupied)), "The generated \(provider) drop had no receiving pane")
        let receiver = workspace.activeBrowser
        receiver.permitsBackgroundVerification = true
        receiver.dragDrop.permitsVerification = true
        receiver.folderAccess = FolderAccessController(stateDirectory: nil)
        receiver.recoverableFileOperations = operations
        defer {
            receiver.closeTab(id: receiver.activeID)
            workspace.activate(browser, focus: false)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drag(sequence: Int, allowing mask: NSDragOperation = .copy) throws -> FixtureDraggingInfo {
            workspace.activate(browser, focus: false)
            listing.selectSourceIndex(sourceIndex)
            let sourceRow = listing.table.selectedRow
            board.clearContents()
            guard sourceRow >= 0, let marker = listing.tableView(listing.table, pasteboardWriterForRow: sourceRow),
                  board.writeObjects([marker]), source.beginForVerification(board: board, sequence: sequence)
            else { throw Failure.invalid }
            return FixtureDraggingInfo(board: board, source: listing.table, sequence: sequence, allowed: mask)
        }
        func waitForDestination(_ directory: URL) async throws {
            try await wait("List the \(provider) drop folder") { !receiver.isLoading && receiver.orderingTask == nil }
            receiver.dragDrop.selectionDidChange()
            try await wait("Prepare the \(provider) drop folder") { receiver.dragDrop.hasPreparedDestinationForVerification(directory) }
        }
        try await waitForDestination(occupied)
        let before = await readCount()
        let move = try drag(sequence: 945, allowing: .move)
        try require(receiver.dragDrop.validateDrop(move, row: -1, operation: .on).isEmpty,
            "\(provider) drag offered Move")
        let stale = try drag(sequence: 946)
        listing.table.deselectAll(nil)
        listing.selectSourceIndex(sourceIndex)
        try require(!receiver.dragDrop.acceptDrop(stale, row: -1, operation: .on), "A reselected \(provider) row preserved an earlier drag")
        let collision = try drag(sequence: 947)
        try require(receiver.dragDrop.validateDrop(collision, row: -1, operation: .on) == .copy,
            "A \(provider) file was not offered as local Copy")
        try require(await readCount() == before, "Hovering a \(provider) drag read a remote body")
        try require(receiver.dragDrop.acceptDrop(collision, row: -1, operation: .on), "The occupied folder did not accept a checked copy request")
        try await wait("Refuse an occupied \(provider) drop output") { settled() && status() == FileOperationFailure.conflict.userMessage }
        try require(await readCount() == before && OperationAccessFixtureIO.readRegular(canary, maximum: 64) == original,
            "The occupied drop reached the provider or changed the earlier local file")
        receiver.navigate(to: .directory(available))
        try await waitForDestination(available)
        let switched = try drag(sequence: 948)
        try require(receiver.dragDrop.acceptDrop(switched, row: -1, operation: .on), "The changed-destination check was not admitted")
        receiver.navigate(to: .directory(occupied))
        try await wait("Refuse the changed \(provider) drop visit") { settled() && !receiver.isLoading }
        try require(await readCount() == before && !FileManager.default.fileExists(atPath: output.path),
            "A drop to an earlier visit reached the provider or created a file")
        receiver.navigate(to: .directory(available))
        try await waitForDestination(available)
        let accepted = try drag(sequence: 949)
        try require(receiver.dragDrop.acceptDrop(accepted, row: -1, operation: .on)
            && !receiver.dragDrop.acceptDrop(accepted, row: -1, operation: .on), "A \(provider) drop was refused or replayable")
        try await wait("Complete the checked \(provider) drop") { settled() && status() == "Copied to the local pane." }
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
        try require(await readCount() == before + 1 && workspace.activeBrowser === receiver && marked
            && OperationAccessFixtureIO.readRegular(output, maximum: 64 << 10) == bytes,
            "The \(provider) drop did not land the checked marked bytes in the receiving pane")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first, record.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Undo did not retire the checked \(provider) drop")
    }
}
#endif
