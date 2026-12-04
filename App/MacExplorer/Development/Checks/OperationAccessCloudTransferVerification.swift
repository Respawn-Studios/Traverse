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
    static func oneDrivePaneCopyReceiver(contents: Data, writes: GeneratedWebDAVFolderCreates,
                                                mediaReads: GeneratedProviderBodyReads,
                                                afterMediaRead: @escaping @Sendable () async -> Void = {}) -> OneDriveSession {
        let checksum = Insecure.SHA1.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let rootID = "A1330FF6690!100", fileID = "A1330FF6690!101", drive = "A1330FF6690"
        let graph = "/v1.0/drives/\(drive)"
        let children = graph + "/items/" + rootID + "/children"
        let uploadRoute = graph + "/items/" + rootID + ":/Copy.txt:/createUploadSession"
        let filePath = graph + "/items/" + fileID
        let upload = "https://generated.up.1drv.com/up/pane-copy?ticket=fixture"
        let media = "https://generated.files.1drv.com/pane-copy?ticket=fixture"
        let copied = """
            {"id":"\(fileID)","name":"Copy.txt","size":\(contents.count),"file":{"hashes":{"sha1Hash":"\(checksum)"}},
             "eTag":"item-one","cTag":"content-one","parentReference":{"id":"\(rootID)","driveId":"\(drive)"}}
            """
        return OneDriveSession(generatedRequest: { request, _ in
            guard let url = request.url else { throw OneDriveFailure.unexpectedReply }
            if url.absoluteString == upload {
                guard request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.httpBody == contents, await writes.record("Copy.txt") else { throw OneDriveFailure.changed }
                return (201, Data(copied.utf8), [:])
            }
            if url.absoluteString == media {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil else {
                    throw OneDriveFailure.changed
                }
                await mediaReads.record()
                await afterMediaRead()
                return (200, contents, [:])
            }
            switch (url.path, request.httpMethod) {
            case ("/consumers/oauth2/v2.0/token", "POST"):
                return (200, Data(#"{"token_type":"Bearer","scope":"Files.ReadWrite","expires_in":900,"access_token":"generated-microsoft-token"}"#.utf8), [:])
            case ("/v1.0/me/drives", "GET"):
                return (200, Data(#"{"value":[{"id":"\#(drive)","driveType":"personal"}]}"#.utf8), [:])
            case (graph + "/root", "GET"):
                return (200, Data(#"{"id":"\#(rootID)","name":"root","root":{},"folder":{}}"#.utf8), [:])
            case (children, "GET"):
                let items = await writes.contains("Copy.txt") ? copied : ""
                return (200, Data("{\"value\":[\(items)]}".utf8), [:])
            case (graph + "/root:/Copy.txt", "GET"), (filePath, "GET"):
                return await writes.contains("Copy.txt") ? (200, Data(copied.utf8), [:]) : (404, Data(), [:])
            case (filePath + "/content", "GET"):
                return (302, Data(), ["Location": media])
            case (uploadRoute, "POST"):
                let expires = Date().addingTimeInterval(600).formatted(.iso8601)
                return (200, Data(#"{"uploadUrl":"\#(upload)","expirationDateTime":"\#(expires)","nextExpectedRanges":["0-"]}"#.utf8), [:])
            default: throw OneDriveFailure.unexpectedReply
            }
        })
    }

    static func verifyOneDriveSiblingCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let wire = GeneratedOneDriveSiblingCopy(stagesCopy: true)
        let sourceSession = OneDriveSession(generatedRequest: { request, _ in try await wire.send(request) })
        let receiverSession = OneDriveSession(generatedRequest: { request, _ in try await wire.send(request) })
        let signIn = try OneDriveConsent.generated(allowingChanges: true)
        let sourcePage = try await sourceSession.connect(signIn.consent, callback: signIn.callback)
        let targetGrant = try OneDriveConsent.generated(allowingChanges: true)
        let targetRoot = try await receiverSession.connect(targetGrant.consent, callback: targetGrant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(sourceSession, page: sourcePage, in: browser),
            "Install the generated OneDrive source")
        guard let source = browser.currentOneDriveTab else { throw Failure.invalid }
        let fixture = root.appendingPathComponent("source", isDirectory: true)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Split the receiving OneDrive pane")
        let peer = workspace.activeBrowser, inactive = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationOneDrive.shared.installGenerated(receiverSession, page: targetRoot, in: peer),
            "Install the receiving OneDrive account")
        guard let receiver = peer.currentOneDriveTab, let folderIndex = targetRoot.items.firstIndex(where: \.isFolder),
              let sourceIndex = sourcePage.items.firstIndex(where: { !$0.isFolder }) else { throw Failure.invalid }
        let receivingTab = peer.activeID
        try require(sourcePage.items[sourceIndex].canCopyWithinOneDrive && !sourcePage.items[sourceIndex].canDuplicate,
            "Select the larger staged file through the new pane-copy offer")
        let directory = root.appendingPathComponent("onedrive-sibling-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: directory).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: directory)
        receiver.publicationHistoryForVerification = .init(stateDirectory: directory)
        receiver.listing.selectSourceIndex(folderIndex)
        peer.openSelection(nil)
        try await wait("Browse the checked receiving folder") { receiver.page?.folder.name == "Reports" && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(sourceIndex)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.copyToOtherPane(_:)), menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu), browser.validateMenuItem(item),
              item.title == "Copy to OneDrive Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "Open the OneDrive copy review")
        try await wait("Cancel copy to the OneDrive pane") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(inactive); return "Copy.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Reject the retired receiving pane visit") { !source.isLoading && peer.activeID == inactive }
        try require(await wire.counts == [0, 0, 0], "Cancel or stale visit reached a OneDrive body or upload")
        peer.selectTab(receivingTab)
        try await wait("Restore the checked receiver") { !receiver.isLoading && receiver.page?.folder.name == "Reports" }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { title, current in title == "Copy to OneDrive Pane" && current == "Budget.txt" ? "Copy.txt" : nil }
        browser.copyToOtherPane(nil)
        try await wait("Finish the checked OneDrive pane copy") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Copy.txt"]
        }
        try require(await wire.counts == [1, 2, 1], "The OneDrive pane copy failed exact source, two upload ranges or readback bounds")
        try require(source.page?.id == sourcePage.id && source.page?.items.contains(where: { $0.name == "Budget.txt" }) == true
            && source.notice == "Copied to the OneDrive pane.", "The native copy lost its source or result status")
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    static func verifyOneDriveSiblingMove(in browser: BrowserViewController, root: URL, movingFolder: Bool) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let name = movingFolder ? "Empty" : "Budget.txt"
        let wire = GeneratedOneDriveSiblingMove(movingFolder: movingFolder)
        func session() -> OneDriveSession { .init(generatedRequest: { request, _ in try await wire.send(request) }) }
        let sender = session(), receiver = session()
        let first = try OneDriveConsent.generated(allowingChanges: true)
        let second = try OneDriveConsent.generated(allowingChanges: true)
        let origin = try await sender.connect(first.consent, callback: first.callback)
        let receivingRoot = try await receiver.connect(second.consent, callback: second.callback)
        try require(ApplicationOneDrive.shared.installGenerated(sender, page: origin, in: browser), "Install the OneDrive move source")
        guard let source = browser.currentOneDriveTab, let selected = origin.items.firstIndex(where: { $0.name == name }) else {
            throw Failure.invalid
        }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Split the OneDrive move destination")
        let peer = workspace.activeBrowser
        try require(ApplicationOneDrive.shared.installGenerated(receiver, page: receivingRoot, in: peer), "Install the OneDrive receiver")
        guard let target = peer.currentOneDriveTab, let folder = receivingRoot.items.firstIndex(where: { $0.name == "Reports" })
        else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-sibling-move", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        target.publicationHistoryForVerification = .init(stateDirectory: state)
        target.listing.selectSourceIndex(folder)
        peer.openSelection(nil)
        try await wait("Open the separate unshared Reports folder") { target.page?.folder.name == "Reports" && !target.isLoading }
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(selected)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.moveToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        let title = movingFolder ? "Move Empty Folder to OneDrive Pane…" : "Move to OneDrive Pane…"
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              command.title == title, source.table.contextMenuProvider?()?.item(withTitle: title) != nil
        else { throw Failure.missingButton }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open the native OneDrive move confirmation")
        try await wait("Review the move before it can submit") { window.attachedSheet != nil }
        guard let cancelled = window.attachedSheet else { throw Failure.invalid }
        window.endSheet(cancelled, returnCode: .alertSecondButtonReturn)
        try await wait("Cancel OneDrive Move") { !source.isLoading && window.attachedSheet == nil }
        try require(await wire.writes == 0, "Cancel submitted a OneDrive move")
        browser.focusBrowserContent()
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the same selected item again")
        try await wait("Show the OneDrive move confirmation again") { window.attachedSheet != nil }
        guard let accepted = window.attachedSheet else { throw Failure.invalid }
        window.endSheet(accepted, returnCode: .alertFirstButtonReturn)
        try await wait("Apply both verified OneDrive pane listings") {
            !source.isLoading && !target.isLoading && source.page?.items.map(\.name) == ["Reports"]
                && target.page?.items.map(\.name) == [name]
        }
        try require(await wire.writes == 1 && source.notice == "Moved in OneDrive." && target.notice == "Moved in OneDrive.",
            "Move did not settle the original and receiving pane exactly once")
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private actor GeneratedOneDriveSiblingMove {
        private let drive = "A1560FF6690", rootID = "A1560FF6690!100", folderID = "A1560FF6690!101", fileID = "A1560FF6690!102"
        private let movingFolder: Bool
        private(set) var writes = 0

        init(movingFolder: Bool) { self.movingFolder = movingFolder }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            func reply(_ value: [String: Any]) throws -> (Int, Data, [String: String]) {
                (200, try JSONSerialization.data(withJSONObject: value), [:])
            }
            if url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return try reply(["token_type": "Bearer", "scope": "Files.ReadWrite", "expires_in": 900, "access_token": "generated-token"])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token"
            else { throw Failure.invalid }
            let path = "/v1.0/drives/\(drive)", child = "\(path)/items/\(folderID)", file = "\(path)/items/\(fileID)"
            if url.path == file, request.httpMethod == "PATCH" {
                guard writes == 0, url.query == nil, request.value(forHTTPHeaderField: "If-Match") == #""before""#,
                      let body = request.httpBody, let value = try JSONSerialization.jsonObject(with: body) as? [String: [String: String]],
                      value == ["parentReference": ["id": folderID]] else { throw Failure.invalid }
                writes += 1
            } else if request.httpMethod != "GET" { throw Failure.invalid }
            let folder: [String: Any] = ["id": folderID, "name": "Reports", "folder": [:], "parentReference": ["id": rootID, "driveId": drive]]
            let name = movingFolder ? "Empty" : "Budget.txt"
            var row: [String: Any] = ["id": fileID, "name": name, "eTag": writes == 0 ? #""before""# : #""after""#, "cTag": "same-content",
                "parentReference": ["id": writes == 0 ? rootID : folderID, "driveId": drive]]
            if movingFolder { row["folder"] = ["childCount": 0] }
            else {
                row["size"] = 24
                row["file"] = ["hashes": ["quickXorHash": "ZiX1M8koW8DWm5glGcET3FAGIsg="]]
            }
            switch url.path {
            case "/v1.0/me/drives": return try reply(["value": [["id": drive, "driveType": "personal"]]])
            case path + "/root": return try reply(["id": rootID, "name": "root", "folder": [:], "root": [:]])
            case path + "/items/" + rootID + "/children": return try reply(["value": writes == 0 ? [folder, row] : [folder]])
            case child: return try reply(folder)
            case child + "/children": return try reply(["value": writes == 0 ? [] : [row]])
            case file: return try reply(row)
            case file + "/children" where movingFolder:
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [
                    .init(name: "$select", value: "id"), .init(name: "$top", value: "1")
                ] else { throw Failure.invalid }
                return try reply(["value": []])
            case file + "/permissions", child + "/permissions", path + "/items/" + rootID + "/permissions":
                let permissions: [[String: Any]] = movingFolder ? [["id": "generated-owner", "roles": ["owner"]]] : []
                return try reply(["value": permissions])
            case path + "/root:/" + name: return writes == 0 ? try reply(row) : (404, Data(), [:])
            case child + ":/" + name: return writes == 0 ? (404, Data(), [:]) : try reply(row)
            default: throw Failure.invalid
            }
        }
    }

    static func verifyOneDriveSiblingFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let wire = GeneratedOneDriveFolderUpload(withSourceFolder: true)
        func session() -> OneDriveSession { .init(generatedRequest: { request, _ in try await wire.send(request) }) }
        let origin = session(), target = session()
        let first = try OneDriveConsent.generated(allowingChanges: true)
        let second = try OneDriveConsent.generated(allowingChanges: true)
        let sourcePage = try await origin.connect(first.consent, callback: first.callback)
        let targetRoot = try await target.connect(second.consent, callback: second.callback)
        try require(ApplicationOneDrive.shared.installGenerated(origin, page: sourcePage, in: browser), "Open the source OneDrive pane")
        guard let source = browser.currentOneDriveTab, let sourceIndex = sourcePage.items.firstIndex(where: { $0.name == "Origin" })
        else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Split the same-account OneDrive pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationOneDrive.shared.installGenerated(target, page: targetRoot, in: peer), "Open the receiving OneDrive account")
        guard let receiver = peer.currentOneDriveTab else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let state = root.appendingPathComponent("onedrive-folder-pane-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        receiver.publicationHistoryForVerification = .init(stateDirectory: state)
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(sourceIndex)
        try require(!source.canCopyToOneDrivePane, "The same parent became a different receiving folder")
        func open(_ name: String) async throws {
            workspace.activate(peer, focus: false)
            guard let row = receiver.page?.items.firstIndex(where: { $0.name == name }) else { throw Failure.invalid }
            receiver.listing.selectSourceIndex(row)
            peer.openSelection(nil)
            try await wait("Open the checked receiving folder") { !receiver.isLoading && receiver.page?.folder.name == name }
            workspace.activate(browser, focus: false)
        }
        try await open("Origin")
        try require(!source.canCopyToOneDrivePane, "The source folder admitted a recursive destination")
        workspace.activate(peer, focus: false)
        peer.goUp(nil)
        try await wait("Return the receiving pane to its root") { !receiver.isLoading && receiver.page?.folder.isRoot == true }
        try await open("Destination")
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(command) && command.title == "Copy Folder to OneDrive Pane…"
            && source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil, "Open the reviewed same-account folder copy")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviewed = false
        browser.operationNamePrompt = { title, initial in
            reviewed = title == "Copy Folder to OneDrive Pane" && initial == "Origin"
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the sealed OneDrive inventory")
        try await wait("Cancel OneDrive folder copy") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Completed" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse a retired OneDrive pane") { !source.isLoading && peer.activeID == local }
        let early = await (wire.sourceReads, wire.submissions)
        try require(reviewed && early == (0, []), "Cancel or a stale visit read a body or created a copy")
        peer.selectTab(receiverTab)
        try await wait("Reopen the exact receiving OneDrive folder") { !receiver.isLoading && receiver.page?.folder.name == "Destination" }
        workspace.activate(browser, focus: false)
        for name in ["Completed", "Completed", "Interrupted"] {
            let occupied = receiver.page?.items.contains(where: { $0.name == name }) == true
            browser.operationNamePrompt = { _, _ in name }
            browser.copyToOtherPane(nil)
            try await wait("Settle the same-account folder copy") { !source.isLoading && !receiver.isLoading }
            try require(receiver.page?.items.contains(where: { $0.name == name }) == true,
                "The receiving OneDrive page did not show the named folder. \(source.notice ?? "No status.")")
            if occupied {
                let reads = await wire.sourceReads
                try require(source.notice == OneDriveFailure.nameInUse.userMessage && reads == 2,
                    "An occupied name read another source body")
            } else if name == "Completed" {
                try require(source.notice == "Copied the folder to OneDrive." && source.notice == receiver.notice,
                    "Report the verified same-account copy in both panes")
            } else {
                try require(receiver.hasPublicationActivity && source.notice?.contains("Verified 1 of 2 items") == true,
                    "The uncertain child needs a visible Activity record")
            }
        }
        let writes = ["Completed", "Completed/A.txt", "Completed/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt"]
        let settled = await (wire.sourceReads, wire.submissions)
        try require(settled == (4, writes) && source.page?.id == sourcePage.id, "The same-account copy replayed a publication or changed visits")
        let cold = session()
        let fresh = try OneDriveConsent.generated(allowingChanges: true)
        let start = try await cold.connect(fresh.consent, callback: fresh.callback)
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let records = try await cold.pendingPublications(in: start, history: history)
        guard records.count == 1, let record = records.first, record.title == "Upload copy · Destination / Interrupted / B.txt"
        else { throw Failure.invalid }
        let result = try await cold.checkPublication(record, in: start, history: history)
        let after = await wire.submissions
        try require(result == .matchingFileVisible && after == writes, "Cold Activity must verify the accepted child without replay")
        await cold.disconnect()
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    static func verifyOneDriveFolderDuplicate(in browser: BrowserViewController, root: URL) async throws {
        let wire = GeneratedOneDriveFolderUpload(withSourceFolder: true)
        let origin = OneDriveSession(generatedRequest: { request, _ in try await wire.send(request) })
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let starting = try await origin.connect(grant.consent, callback: grant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(origin, page: starting, in: browser), "Open the generated OneDrive account")
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-duplicate-folder-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = OneDrivePublicationHistory(stateDirectory: state)
        owner.publicationHistoryForVerification = history
        let tab = browser.activeID, menu = BrowserMenus.menu(.file, target: browser)
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        func selectOrigin() throws {
            guard let index = owner.page?.items.firstIndex(where: { $0.name == "Origin" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(command)
                && owner.table.contextMenuProvider?()?.item(withTitle: "Duplicate Folder…") != nil,
                "OneDrive offered no folder duplicate in the normal file actions")
        }
        let originalPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = originalPrompt }
        var reviewed = false
        browser.operationNamePrompt = { title, name in
            reviewed = title == "Duplicate Folder in OneDrive" && name == "Origin Copy"
            return nil
        }
        try selectOrigin()
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the exact OneDrive folder")
        try await wait("Cancel the duplicate without a source read") { !owner.isLoading }
        let afterCancel = await (wire.submissions, wire.sourceReads)
        try require(reviewed && afterCancel == ([], 0),
            "Cancel read a source body or submitted OneDrive changes")
        for name in ["Completed", "Completed", "Interrupted"] {
            try selectOrigin()
            let occupied = owner.page?.items.contains(where: { $0.name == name }) == true
            browser.operationNamePrompt = { _, _ in name }
            try require(NSApp.sendAction(action, to: browser, from: command), "Submit the reviewed OneDrive duplicate")
            try await wait("Settle the OneDrive folder duplicate") { !owner.isLoading }
            try require(browser.activeID == tab && owner.page?.folder.isRoot == true
                && owner.page?.items.contains(where: { $0.name == "Origin" }) == true
                && owner.page?.items.contains(where: { $0.name == name }) == true,
                "The duplicate changed the open tab, moved the source or missed its sibling")
            if occupied {
                let reads = await wire.sourceReads
                try require(owner.notice == OneDriveFailure.nameInUse.userMessage && reads == 2,
                    "An existing destination read more source data")
            } else if name == "Completed" {
                try require(owner.notice == "Duplicated “Completed” in OneDrive.", "The complete folder copy did not settle")
            } else {
                try require(owner.hasPublicationActivity && owner.notice?.contains("Verified 1 of 2 items") == true,
                    "An uncertain member did not leave its own Activity")
            }
        }
        let expected = ["Completed", "Completed/A.txt", "Completed/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt"]
        let submitted = await (wire.submissions, wire.sourceReads)
        try require(submitted == (expected, 4), "OneDrive copied outside the reviewed shape or tried twice")
        let cold = OneDriveSession(generatedRequest: { request, _ in try await wire.send(request) })
        let login = try OneDriveConsent.generated(allowingChanges: true)
        let fresh = try await cold.connect(login.consent, callback: login.callback)
        let records = try await cold.pendingPublications(in: fresh, history: history)
        guard records.count == 1, let record = records.first, record.title.hasSuffix("Interrupted / B.txt") else { throw Failure.invalid }
        let result = try await cold.checkPublication(record, in: fresh, history: history)
        let checked = await wire.submissions
        try require(result == .matchingFileVisible && checked == expected, "Cold OneDrive review resubmitted or lost the child")
        await cold.disconnect()
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private actor GeneratedOneDriveSiblingCopy {
        let bytes: Data
        let digest: String
        let drive = "A1550FF6690", root = "A1550FF6690!100", folder = "A1550FF6690!101"
        let original = "A1550FF6690!102", copy = "A1550FF6690!103"
        let ticket = "https://generated.up.1drv.com/up/sibling?ticket=generated"
        let sourceMedia = "https://generated.files.1drv.com/source?ticket=generated"
        let copyMedia = "https://generated.files.1drv.com/copy?ticket=generated"
        let allowsChanges: Bool
        var counts = [0, 0, 0]
        var signIns = 0
        var uploadedBytes = 0

        init(allowingChanges: Bool = true, stagesCopy: Bool = false) {
            self.allowsChanges = allowingChanges
            let bytes = stagesCopy ? Data(repeating: 0x41, count: 5 << 20) + Data([0x42])
                : Data("A generated OneDrive pane copy.\n".utf8)
            self.bytes = bytes
            digest = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            func reply(_ json: Any, status: Int = 200) throws -> (Int, Data, [String: String]) {
                (status, try JSONSerialization.data(withJSONObject: json), [:])
            }
            func row(_ id: String, named name: String, in parent: String) -> [String: Any] {
                ["id": id, "name": name, "size": bytes.count, "eTag": "item-" + id, "cTag": "bytes",
                 "file": ["hashes": ["sha1Hash": digest]], "parentReference": ["id": parent, "driveId": drive]]
            }
            let originalRow = row(original, named: "Budget.txt", in: root), copied = row(copy, named: "Copy.txt", in: folder)
            if url.path == "/consumers/oauth2/v2.0/token" && request.httpMethod == "POST" {
                signIns += 1
                return try reply(["token_type": "Bearer", "scope": allowsChanges ? "Files.ReadWrite" : "Files.Read",
                    "expires_in": 900, "access_token": "generated-token"])
            }
            if url.absoluteString == ticket {
                let end = min(uploadedBytes + (5 << 20), bytes.count)
                guard uploadedBytes < end, request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Content-Range") == "bytes \(uploadedBytes)-\(end - 1)/\(bytes.count)",
                      request.httpBody == bytes.subdata(in: uploadedBytes..<end) else { throw Failure.invalid }
                uploadedBytes = end
                counts[1] += 1
                let expires = Date().addingTimeInterval(600).formatted(.iso8601)
                return uploadedBytes == bytes.count ? try reply(copied, status: 201)
                    : try reply(["expirationDateTime": expires, "nextExpectedRanges": ["\(uploadedBytes)-"]], status: 202)
            }
            if url.absoluteString == sourceMedia || url.absoluteString == copyMedia {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                counts[url.absoluteString == sourceMedia ? 0 : 2] += 1
                return (200, bytes, [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token"
            else { throw Failure.invalid }
            let route = "/v1.0/drives/\(drive)", container = route + "/items/" + folder
            if request.httpMethod == "POST" && url.path == container + ":/Copy.txt:/createUploadSession" {
                let expiration = Date().addingTimeInterval(600).formatted(.iso8601)
                return try reply(["uploadUrl": ticket, "expirationDateTime": expiration, "nextExpectedRanges": ["0-"]])
            }
            guard request.httpMethod == "GET" else { throw Failure.invalid }
            let folderRow: [String: Any] = ["id": folder, "name": "Reports", "folder": [:], "parentReference": ["id": root, "driveId": drive]]
            switch url.path {
            case "/v1.0/me/drives": return try reply(["value": [["id": drive, "driveType": "personal"]]])
            case route + "/root": return try reply(["id": root, "name": "root", "root": [:], "folder": [:]])
            case route + "/items/" + root + "/children": return try reply(["value": [folderRow, originalRow]])
            case container: return try reply(folderRow)
            case container + "/children": return try reply(["value": uploadedBytes == bytes.count ? [copied] : []])
            case route + "/items/" + original: return try reply(originalRow)
            case route + "/items/" + original + "/content": return (302, Data(), ["Location": sourceMedia])
            case container + ":/Copy.txt", route + "/items/" + copy:
                return uploadedBytes == bytes.count ? try reply(copied) : (404, Data(), [:])
            case route + "/items/" + copy + "/content": return (302, Data(), ["Location": copyMedia])
            default: throw Failure.invalid
            }
        }
    }

    static func verifyConnectedFolderTabs(in browser: BrowserViewController) async throws {
        let tabDestination = browser.settings.newTabDestination
        browser.settings.newTabDestination = .currentFolder
        defer { browser.settings.newTabDestination = tabDestination }
        func dispatch(_ action: Selector, table: RemoteFileTableView) throws {
            browser.focusBrowserContent()
            let file = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(action, in: file), browser.validateMenuItem(item),
                  table.contextMenuProvider?()?.item(withTitle: item.title) != nil,
                  NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
        }

        let microsoft = GeneratedOneDriveSiblingCopy(allowingChanges: false)
        let oneDrive = OneDriveSession(generatedRequest: { request, _ in try await microsoft.send(request) })
        let microsoftSignIn = try OneDriveConsent.generated()
        let oneDrivePage = try await oneDrive.connect(microsoftSignIn.consent, callback: microsoftSignIn.callback)
        try require(ApplicationOneDrive.shared.installGenerated(oneDrive, page: oneDrivePage, in: browser), "Install OneDrive")
        guard let origin = browser.currentOneDriveTab else { throw Failure.invalid }
        let oneDriveOriginal = browser.activeID
        try await verifyCloudConnectionDisplayName(in: browser, root: .oneDrive(origin.root), connectionTab: oneDriveOriginal)
        try await wait("Reattach the original OneDrive tab") { browser.currentOneDriveTab === origin && !origin.isLoading && origin.page != nil }
        guard let currentOneDrivePage = origin.page, let oneDriveFolder = currentOneDrivePage.items.firstIndex(where: \.isFolder) else {
            throw Failure.invalid
        }
        origin.listing.selectSourceIndex(oneDriveFolder)
        try dispatch(#selector(BrowserViewController.openOneDriveFolderInNewTab(_:)), table: origin.table)
        try await wait("Open a separate OneDrive tab") {
            browser.activeID != oneDriveOriginal && browser.currentOneDriveTab?.page?.folder.name == "Reports"
        }
        guard let oneDriveBranch = browser.currentOneDriveTab, let oneDriveListing = oneDriveBranch.page?.id else { throw Failure.invalid }
        let oneDriveTabID = browser.activeID
        try require(origin.page?.id == currentOneDrivePage.id && oneDriveBranch.page?.canCreateFolder == false,
            "Opening the OneDrive tab changed its origin or scope")
        browser.nameCurrentCloudConnection("Generated Reports")
        browser.newTab(nil)
        try await wait("Open the current OneDrive folder using New Tab") {
            browser.activeID != oneDriveTabID && browser.currentOneDriveTab?.page?.folder.name == "Reports"
        }
        guard let currentOneDrive = browser.currentOneDriveTab, let newOneDrivePage = currentOneDrive.page else { throw Failure.invalid }
        let currentOneDriveID = browser.activeID
        try require(oneDriveBranch.page?.id == oneDriveListing
            && currentOneDrive.root.connectionID != oneDriveBranch.root.connectionID
            && browser.tabs[browser.activeIndex].connectionName(for: browser.location) == "Generated Reports"
            && !newOneDrivePage.canCreateFolder, "New Tab changed the origin, scope, or name of the OneDrive folder")
        browser.closeTab(id: oneDriveTabID)
        browser.closeTab(id: oneDriveOriginal)
        currentOneDrive.refresh()
        try await wait("Refresh OneDrive after closing the source tab") {
            !currentOneDrive.isLoading && currentOneDrive.page?.id != newOneDrivePage.id
        }
        let oneDriveSignIns = await microsoft.signIns, oneDriveCounts = await microsoft.counts
        try require(oneDriveSignIns == 1 && oneDriveCounts == [0, 0, 0], "OneDrive branching requested credentials or file data")
        browser.closeTab(id: currentOneDriveID)

        let dropboxFixture = GeneratedDropboxFolderTab()
        let dropbox = DropboxSession(generatedRequest: { request, _ in try await dropboxFixture.send(request) })
        let dropboxSignIn = try DropboxConsent.generated()
        let dropboxPage = try await dropbox.connect(dropboxSignIn.consent, callback: dropboxSignIn.callback)
        try require(ApplicationDropbox.shared.installGenerated(dropbox, page: dropboxPage, in: browser), "Install Dropbox")
        guard let dropboxOrigin = browser.currentDropboxTab else { throw Failure.invalid }
        let dropboxOriginal = browser.activeID
        dropboxOrigin.listing.selectSourceIndex(0)
        try dispatch(#selector(BrowserViewController.openDropboxFolderInNewTab(_:)), table: dropboxOrigin.table)
        try await wait("Open a separate Dropbox tab") {
            browser.activeID != dropboxOriginal && browser.currentDropboxTab?.page?.items.map(\.name) == ["Note.txt"]
        }
        guard let branch = browser.currentDropboxTab, let listing = branch.page?.id else { throw Failure.invalid }
        try require(dropboxOrigin.page?.id == dropboxPage.id && branch.page?.canCreateFiles == false,
            "Opening the Dropbox tab changed its origin or scope")
        let dropboxTabID = browser.activeID
        browser.focusBrowserContent()
        let duplicate = #selector(BrowserViewController.duplicateCurrentTab(_:))
        try require(browser.commandEnabled(duplicate) && NSApp.sendAction(duplicate, to: browser, from: nil),
            "Duplicate Tab did not admit the checked Dropbox folder")
        try await wait("Duplicate the current Dropbox tab") {
            browser.activeID != dropboxTabID && browser.currentDropboxTab?.page?.items.map(\.name) == ["Note.txt"]
        }
        guard let currentDropbox = browser.currentDropboxTab, let currentDropboxPage = currentDropbox.page else { throw Failure.invalid }
        try require(branch.page?.id == listing && currentDropbox.root.connectionID != branch.root.connectionID
            && !currentDropboxPage.canCreateFiles, "Duplicate Tab changed the Dropbox origin or scope")
        browser.closeTab(id: dropboxTabID)
        browser.closeTab(id: dropboxOriginal)
        currentDropbox.refresh()
        try await wait("Refresh Dropbox after closing the source tab") { !currentDropbox.isLoading && currentDropbox.page?.id != currentDropboxPage.id }
        try require(await dropboxFixture.signIns == 1, "Dropbox branching requested another credential")
        browser.closeTab(id: browser.activeID)
        await ApplicationOneDrive.shared.closeAndDrain()
        await ApplicationDropbox.shared.closeAndDrain()

        let local = browser.activeID
        let googleSignIns = GeneratedProviderBodyReads()
        let drive = GoogleDriveSession(generatedTransport: { request, limit in
            if request.url?.host == "oauth2.googleapis.com" { await googleSignIns.record() }
            guard !(request.url?.query?.contains("alt=media") ?? false) else { throw Failure.invalid }
            if request.url?.host == "www.googleapis.com", request.url?.path == "/drive/v3/about" {
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { throw Failure.invalid }
                return Data(#"{"user":{"permissionId":"generated-account","displayName":"Generated Work Account"}}"#.utf8)
            }
            return try sharedDriveResponse(request, limit)
        })
        let (consent, response) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await drive.connectAccount(consent, callback: response, clientSecret: nil, nickname: "Checked Drive")
        let driveRoot = try await drive.beginBrowser(from: account)
        let driveOrigin = GoogleDriveBrowserTabController(root: driveRoot, session: drive, reconnectIdentity: account.reconnectIdentity)
        try require(browser.installGoogleDriveTab(driveOrigin, nickname: account.accountNickname), "Install generated Google Drive")
        let driveOriginal = browser.activeID
        try await wait { driveOrigin.page?.showsAccountDrive == true && !driveOrigin.checking }
        let firstPage = driveOrigin.page?.id
        browser.newTab(nil)
        try await wait("Open My Drive in a new tab") {
            browser.activeID != driveOriginal && browser.currentGoogleDriveTab?.page?.showsAccountDrive == true
        }
        guard let newDrive = browser.currentGoogleDriveTab, let newDrivePage = newDrive.page else { throw Failure.invalid }
        let driveTab = browser.activeID, count = browser.tabs.count
        try require(driveOrigin.page?.id == firstPage && newDrive.root.browserID != driveRoot.browserID
            && browser.tabs[browser.activeIndex].displayName == "Checked Drive"
            && newDrivePage.path == driveOrigin.page?.path
            && newDrivePage.reconnectIdentity == account.reconnectIdentity, "New Tab changed the account or path")
        for id in [driveTab, driveOriginal] {
            guard let presentation = browser.tabStrip.presentationForVerification(id: id) else { throw Failure.invalid }
            try require(presentation.image?.isTemplate == false
                && presentation.tooltip?.hasPrefix("Open Checked Drive in Google Drive") == true
                && presentation.tooltip?.contains("Connected as Generated Work Account") == true
                && presentation.accessibility?.contains("Connected as Generated Work Account") == true,
                "The Drive tab did not distinguish its brand and connected account before selection")
        }
        try require(browser.tabStrip.presentationForVerification(id: local)?.tooltip?.contains("Generated Work Account") != true,
            "Cloud account details were reused for a local tab")
        browser.newTab(nil)
        browser.selectTab(local)
        try await wait("Retire a brand-new Drive tab after navigating away") { !newDrive.checking }
        try require(browser.activeID == local && browser.tabs.count == count, "A stale Drive listing opened a new tab")
        browser.closeTab(id: driveOriginal)
        browser.selectTab(driveTab)
        try await wait("Refresh My Drive after closing its original tab") { !newDrive.checking && newDrive.page?.id != newDrivePage.id }
        try require(await googleSignIns.count == 1, "Opening the current Google Drive folder requested another sign-in")
        browser.closeTab(id: driveTab)
        await drive.disconnect()
    }

    private static func verifyCloudConnectionDisplayName(in browser: BrowserViewController, root: BrowserLocation,
                                                          connectionTab: UUID) async throws {
        guard let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let volumeReader = browser.readVolumesForVerification
        browser.readVolumesForVerification = { [] }
        defer { browser.readVolumesForVerification = volumeReader }
        try require(browser.openNewTab(at: .computer), "Open generated This Mac for the connected tile")
        let computerTab = browser.activeID
        defer { browser.closeTab(id: computerTab); browser.selectTab(connectionTab) }
        guard let connection = browser.oneDriveTabs[connectionTab] else { throw Failure.invalid }
        let unchangedPage = connection.page?.id

        func name(_ title: String, outcome: String) async throws {
            guard let item = browser.volumeBrowser.connectedServers.onCloudMenu?(.live(root))?.item(withTitle: "Rename Connection…"),
                  let action = item.action, browser.validateMenuItem(item), NSApp.sendAction(action, to: browser, from: item) else {
                throw Failure.missingButton
            }
            try await wait("Show the connection display-name form") { window.attachedSheet?.contentView != nil }
            guard let view = window.attachedSheet?.contentView,
                  let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Connection display name" }),
                  let button = find(outcome, in: view) else { throw Failure.missingButton }
            field.stringValue = title
            button.performClick(nil)
            try await wait("Close the connection display-name form") { window.attachedSheet == nil }
        }
        func visibleName() -> String? { browser.cloudStorageLocationRows.first { $0.location == root }?.title }
        let defaultName = visibleName()
        try require(defaultName != nil, "This Mac lost the connected provider tile")
        try await name("  Team Archive  ", outcome: "Cancel")
        try require(visibleName() == defaultName, "Cancel renamed the connection")
        try await name("  Team Archive  ", outcome: "Save Name")
        try await wait("Update the connected tile and exact origin tab") {
            visibleName() == "Team Archive"
                && browser.tabs.first(where: { $0.id == connectionTab })?.connectionName(for: root) == "Team Archive"
        }
        try require(browser.activeID == computerTab && browser.showsComputerVolumes,
            "Naming a connection changed the This Mac visit")
        try await name("", outcome: "Save Name")
        try await wait("Restore the default connection display name") { visibleName() == defaultName }
        try require(browser.oneDriveTabs[connectionTab] === connection && connection.page?.id == unchangedPage,
            "Naming a connection changed the background session or page")
    }

    private actor GeneratedDropboxFolderTab {
        var signIns = 0

        func send(_ request: URLRequest) throws -> (Int, Data, String?) {
            guard let url = request.url, request.httpMethod == "POST", url.host == "api.dropboxapi.com" else { throw Failure.invalid }
            let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
            let child = #"{".tag":"file","id":"id:note","name":"Note.txt","size":12,"path_lower":"/reports/note.txt"}"#
            if url.path == "/oauth2/token", request.value(forHTTPHeaderField: "Authorization") == nil {
                signIns += 1
                return (200, Data(#"{"access_token":"generated-bearer","token_type":"bearer","expires_in":3600,"scope":"files.metadata.read account_info.read files.content.read","account_id":"dbid:generated"}"#.utf8), nil)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-bearer" else { throw Failure.invalid }
            if url.path == "/2/users/get_current_account" {
                return (200, Data(#"{"account_id":"dbid:generated","disabled":false}"#.utf8), nil)
            }
            guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let path = fields["path"] as? String else { throw Failure.invalid }
            switch (url.path, path) {
            case ("/2/files/get_metadata", "id:reports"): return (200, Data(folder.utf8), nil)
            case ("/2/files/list_folder", ""), ("/2/files/list_folder", "id:reports"):
                let entries = path.isEmpty ? folder : child
                return (200, Data("{\"entries\":[\(entries)],\"cursor\":\"generated\",\"has_more\":false}".utf8), nil)
            default: throw Failure.invalid
            }
        }
    }

    static func verifyOneDriveVersionCopy(in browser: BrowserViewController, root: URL) async throws {
        let wire = GeneratedOneDriveVersionCopy()
        let session = OneDriveSession(generatedRequest: { request, _ in try await wire.send(request) })
        let signIn = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(signIn.consent, callback: signIn.callback)
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Install generated OneDrive")
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let directory = root.appendingPathComponent("onedrive-version-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: directory).prepare()
        owner.publicationHistoryForVerification = .init(stateDirectory: directory)
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyEarlierOneDriveVersion(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let restore = #selector(BrowserViewController.restoreEarlierOneDriveVersion(_:))
        guard let restoreItem = BrowserMenus.commandItem(restore, in: menu), browser.validateMenuItem(restoreItem),
              owner.table.contextMenuProvider?()?.item(withTitle: restoreItem.title) != nil
        else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous; owner.versionCopyChoiceForVerification = nil }
        var choices = 0, confirm = false
        owner.versionCopyChoiceForVerification = { history, view in
            guard history.versions.count == 1, let version = history.versions.first, version.canCopyToNewFile,
                  find("Choose Version", in: view) != nil, find("Cancel", in: view) != nil else { return nil }
            choices += 1
            return confirm ? version.id : nil
        }
        browser.operationNamePrompt = { title, name in
            title == "Copy Earlier OneDrive Version" && name == "Budget (earlier version).txt" ? "Earlier.txt" : nil
        }
        try require(NSApp.sendAction(action, to: browser, from: item), "Open the OneDrive version-copy review")
        try await wait("Cancel the earlier OneDrive copy") { choices == 1 && !owner.isLoading }
        try require(await wire.counts == [0, 0, 0], "Cancel reached historical bytes or remote publication")
        confirm = true
        try require(NSApp.sendAction(action, to: browser, from: item), "Submit reviewed version copy")
        try await wait("Check the earlier OneDrive copy") {
            choices == 2 && !owner.isLoading && owner.notice == "Copied the earlier version in OneDrive."
                && owner.page?.items.map(\.name).sorted() == ["Budget.txt", "Earlier.txt"]
        }
        try require(await wire.counts == [1, 1, 1], "The version copy did not complete exactly one source read, upload and readback")
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private actor GeneratedOneDriveVersionCopy {
        let currentBytes = Data("Current generated budget.\n".utf8)
        let earlierBytes = Data("Earlier OneDrive draft.\n".utf8)
        let drive = "A1550FF6690", root = "A1550FF6690!100"
        let original = "A1550FF6690!102", copy = "A1550FF6690!103"
        let ticket = "https://generated.up.1drv.com/up/earlier?ticket=generated"
        let earlierMedia = "https://generated.files.1drv.com/earlier?ticket=generated"
        let copyMedia = "https://generated.files.1drv.com/copy?ticket=generated"
        var counts = [0, 0, 0]

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            func reply(_ object: Any, status: Int = 200) throws -> (Int, Data, [String: String]) {
                (status, try JSONSerialization.data(withJSONObject: object), [:])
            }
            func row(_ id: String, _ name: String, _ bytes: Data) -> [String: Any] {
                let digest = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                return ["id": id, "name": name, "size": bytes.count, "eTag": "\"item-" + id + "\"", "cTag": "bytes",
                    "file": ["hashes": ["sha1Hash": digest]], "parentReference": ["id": root, "driveId": drive]]
            }
            let source = row(original, "Budget.txt", currentBytes), output = row(copy, "Earlier.txt", earlierBytes)
            if url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return try reply(["token_type": "Bearer", "scope": "Files.ReadWrite", "expires_in": 900, "access_token": "generated-token"])
            }
            if url.absoluteString == ticket {
                guard counts[1] == 0, request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.httpBody == earlierBytes else { throw Failure.invalid }
                counts[1] += 1
                return try reply(output, status: 201)
            }
            if url.absoluteString == earlierMedia || url.absoluteString == copyMedia {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                counts[url.absoluteString == earlierMedia ? 0 : 2] += 1
                return (200, earlierBytes, [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token"
            else { throw Failure.invalid }
            let route = "/v1.0/drives/\(drive)/items/", folder = route + root, file = route + original
            let versions = file + "/versions", earlier = versions + "/3.0"
            let named = "/v1.0/drives/\(drive)/root:/Earlier.txt"
            if request.httpMethod == "POST" && url.path == folder + ":/Earlier.txt:/createUploadSession" {
                guard let data = request.httpBody, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let item = body["item"] as? [String: Any], item["name"] as? String == "Earlier.txt",
                      item["fileSize"] as? Int == earlierBytes.count, item["@microsoft.graph.conflictBehavior"] as? String == "fail"
                else { throw Failure.invalid }
                return try reply(["uploadUrl": ticket, "expirationDateTime": Date().addingTimeInterval(600).formatted(.iso8601),
                    "nextExpectedRanges": ["0-"]])
            }
            guard request.httpMethod == "GET" else { throw Failure.invalid }
            let latest: [String: Any] = ["id": "4.0", "size": currentBytes.count, "lastModifiedDateTime": "2026-11-24T11:00:00Z"]
            let saved: [String: Any] = ["id": "3.0", "size": earlierBytes.count, "lastModifiedDateTime": "2026-11-24T10:00:00Z"]
            switch url.path {
            case "/v1.0/me/drives": return try reply(["value": [["id": drive, "driveType": "personal"]]])
            case "/v1.0/drives/\(drive)/root": return try reply(["id": root, "name": "root", "root": [:], "folder": [:]])
            case folder + "/children": return try reply(["value": counts[1] == 1 ? [source, output] : [source]])
            case file: return try reply(source)
            case versions: return try reply(["value": [latest, saved]])
            case versions + "/current": return try reply(latest)
            case earlier: return try reply(saved)
            case earlier + "/content": return (302, Data(), ["Location": earlierMedia])
            case named, route + copy: return counts[1] == 1 ? try reply(output) : (404, Data(), [:])
            case route + copy + "/content": return (302, Data(), ["Location": copyMedia])
            default: throw Failure.invalid
            }
        }
    }

    static func verifyOneDriveNextcloudPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = Data("Generated OneDrive note\n".utf8)
        let inventory = GeneratedWebDAVFolderCreates(), reads = GeneratedProviderBodyReads()
        try require(await inventory.record("Copy.txt"), "Could not seed the generated OneDrive source")
        let oneDrive = oneDrivePaneCopyReceiver(contents: contents, writes: inventory, mediaReads: reads)
        let signIn = try OneDriveConsent.generated(allowingChanges: true)
        let sourcePage = try await oneDrive.connect(signIn.consent, callback: signIn.callback)
        try require(ApplicationOneDrive.shared.installGenerated(oneDrive, page: sourcePage, in: browser),
            "Could not install the generated OneDrive source")
        guard let source = browser.currentOneDriveTab else { throw Failure.invalid }

        let wire = GeneratedNextcloudFileCopies(contents: contents)
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let target = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        workspace.activate(browser, focus: false)
        let fixture = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Could not split a Nextcloud pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: target, in: peer), "Could not open Nextcloud in the receiving pane")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverID = peer.activeID
        let state = root.appendingPathComponent("nextcloud-pane-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        receiver.fileCopyHistoryForVerification = .init(stateDirectory: state)
        workspace.activate(browser, focus: false)
        source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              item.title == "Copy to Nextcloud Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "The OneDrive copy command did not dispatch")
        try await wait("Cancel Copy to Nextcloud") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "OneDrive.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the retired Nextcloud pane visit") { !source.isLoading && peer.activeID == local }
        let earlyReads = await reads.count, earlyWrites = await wire.putNames
        try require(earlyReads == 0 && earlyWrites.isEmpty, "Cancel or a stale receiver moved provider data")
        peer.selectTab(receiverID)
        try await wait("Reopen the checked Nextcloud pane") { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, _ in "OneDrive.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Show the verified Nextcloud output") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["OneDrive.txt"]
        }
        let copiedReads = await reads.count, copiedNames = await wire.putNames, checkedReads = await wire.bodyReads
        try require(copiedReads == 1 && copiedNames == ["OneDrive.txt"] && checkedReads == 1
            && source.page?.id == sourcePage.id && source.page?.items.first?.name == "Copy.txt"
            && source.notice == "Copied from OneDrive to Nextcloud.", "The OneDrive and Nextcloud panes did not settle one checked copy")
    }

    static func verifyOneDriveNextcloudFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let graph = GeneratedOneDriveFolderDownload(filename: "A.txt")
        let sender = OneDriveSession(generatedRequest: { request, _ in try await graph.send(request) })
        let consent = try OneDriveConsent.generated()
        let sourcePage = try await sender.connect(consent.consent, callback: consent.callback)
        try require(ApplicationOneDrive.shared.installGenerated(sender, page: sourcePage, in: browser), "Open the checked OneDrive source")
        guard let source = browser.currentOneDriveTab else { throw Failure.invalid }
        let bytes = GeneratedOneDriveFolderDownload.contents
        let dav = GeneratedNextcloudFileCopies(contents: bytes, uncertainFolderMember: "Interrupted/A.txt")
        let recipient = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let destination = try await recipient.connect(to: server) { _ in true }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open the receiving pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(recipient, page: destination, in: peer), "Bind the Nextcloud folder")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let state = root.appendingPathComponent("nextcloud-receive-folder", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let folders = WebDAVFolderHistory(stateDirectory: state), copies = WebDAVFileCopyHistory(stateDirectory: state)
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        receiver.folderHistoryForVerification = folders
        receiver.fileCopyHistoryForVerification = copies

        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(0)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(source.canCopyToNextcloudPane && browser.validateMenuItem(command), "Admit a selected folder copy to the receiving pane")
        try require(command.title == "Copy Folder to Nextcloud Pane…", "Label the File menu action for a folder copy")
        try require(source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil, "Offer the folder copy on the selected row")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviewed = false
        browser.operationNamePrompt = { title, name in
            reviewed = title == "Copy Folder to Nextcloud Pane" && name == "Reports"
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Review a OneDrive folder copy")
        try await wait("Cancel the folder copy") { !source.isLoading }
        try require(reviewed, "The selected OneDrive folder did not reach review")
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Complete" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the stale Nextcloud visit") { !source.isLoading && peer.activeID == local }
        let before = await (graph.bodyReads, dav.createdGroups, dav.groupWrites)
        try require(before == (0, [], []), "Cancel or a retired visit used file data")

        peer.selectTab(receiverTab)
        try await wait("Reopen the receiving page") { !receiver.isLoading && receiver.page?.folder.isRoot == true }
        workspace.activate(browser, focus: false)
        for name in ["Complete", "Complete", "Interrupted", "FolderReview"] {
            let occupied = receiver.page?.items.contains(where: { $0.name == name }) == true
            if name == "FolderReview" { await graph.changeVersionAfterNextRead() }
            browser.operationNamePrompt = { _, _ in name }
            browser.copyToOtherPane(nil)
            try await wait("Settle a checked OneDrive folder copy") {
                !source.isLoading && !receiver.isLoading && receiver.page?.items.contains(where: { $0.name == name }) == true
            }
            switch (name, occupied) {
            case ("Complete", false):
                try require(source.notice == "Copied the folder to Nextcloud." && source.notice == receiver.actionStatus,
                    "Both panes should report the verified folder copy")
            case ("Complete", true):
                let reads = await graph.bodyReads
                try require(reads == 1 && source.notice == WebDAVFailure.nameInUse.userMessage, "An occupied name fetched a new source body")
            case ("Interrupted", _):
                try require(receiver.hasCopyActivity && source.notice?.contains("Copy Activity") == true,
                    "An unconfirmed child did not remain in Activity")
            default:
                try require(source.notice?.contains(OneDriveFailure.changed.userMessage) == true,
                    "The changed OneDrive revision did not stop the reviewed copy")
            }
        }
        let requests = await (graph.bodyReads, dav.createdGroups, dav.groupWrites, dav.folderContents("Complete"), dav.folderContents("FolderReview"))
        try require(requests == (3, ["Complete", "Interrupted", "FolderReview"], ["Complete/A.txt", "Interrupted/A.txt"], ["A.txt": bytes], [:])
            && source.page?.id == sourcePage.id, "Unexpected publication, repeat, or source navigation")
        let cold = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let start = try await cold.connect(to: server) { _ in true }
        let reopened = WebDAVFileCopyHistory(stateDirectory: state)
        let remaining = try await cold.pendingFileCopies(in: start, history: reopened)
        guard remaining.count == 1, let record = remaining.first, record.displayName == "Interrupted / A.txt",
              let parent = start.items.first(where: { $0.name == "Interrupted" }) else { throw Failure.invalid }
        try require(try await cold.checkFileCopy(record, in: start, history: reopened) == .parentNotOpen, "Activity did not preserve the exact child path")
        let child = try await cold.openFolder(parent, from: start)
        let verified = try await cold.checkFileCopy(record, in: child, history: reopened)
        let submissions = await dav.groupWrites
        try require(verified == .matchingBytes && submissions == requests.2, "Cold Activity replayed or failed to verify the existing publication")
        await cold.disconnect()
        await ApplicationOneDrive.shared.closeAndDrain()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyDriveNextcloudFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let drive = GeneratedDriveNextcloudFolder(contents: driveFixtureBody)
        let sender = GoogleDriveSession(generatedTransport: { try await drive.send($0, limit: $1) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await sender.connectAccount(consent, callback: callback, clientSecret: nil)
        let origin = try await sender.beginBrowser(from: account)
        let wire = GeneratedNextcloudFileCopies(contents: driveFixtureBody, uncertainFolderMember: "Interrupted/A.txt")
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        func recipient() -> WebDAVSession {
            .init(serverChanges: .previewCheckedChanges, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        }
        let dav = recipient()
        let destination = try await dav.connect(to: server) { _ in true }
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(origin, session: sender, in: browser) {
            try await wait("Load the My Drive folder for the other pane") {
                browser.currentGoogleDriveTab?.page?.items.contains { $0.id == "private_folder" } == true
            }
            guard let source = browser.currentGoogleDriveTab, let page = source.page,
                  let selected = page.items.firstIndex(where: { $0.id == "private_folder" }) else { throw Failure.invalid }
            workspace.activate(browser, focus: false)
            try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
                "Open the receiving pane")
            let peer = workspace.activeBrowser, local = peer.activeID
            peer.permitsBackgroundVerification = true
            try require(ApplicationWebDAV.shared.installGenerated(dav, page: destination, in: peer), "Open the writable Nextcloud fixture")
            guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
            let receiverTab = peer.activeID
            let state = root.appendingPathComponent("drive-nextcloud-folder-activity", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            receiver.folderHistoryForVerification = .init(stateDirectory: state)
            receiver.fileCopyHistoryForVerification = .init(stateDirectory: state)
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            source.table.selectRowIndexes(.init(integer: selected), byExtendingSelection: false)
            guard let command = BrowserMenus.commandItem(#selector(BrowserViewController.copyToOtherPane(_:)),
                in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            try require(command.title == "Copy Folder to Nextcloud Pane…" && browser.validateMenuItem(command)
                && source.table.contextMenuProvider?()?.item(withTitle: command.title)?.isEnabled == true,
                "The normal My Drive folder did not expose the Nextcloud pane copy")
            let previous = browser.operationNamePrompt
            defer { browser.operationNamePrompt = previous }
            var reviews = 0
            browser.operationNamePrompt = { title, initial in
                if title == "Copy Folder to Nextcloud Pane" && initial == "Reports" { reviews += 1 }
                return nil
            }
            await drive.setChildShared(true)
            browser.copyToOtherPane(nil)
            try await wait("Refuse a shared My Drive child") { !source.checking }
            try require(reviews == 0 && source.actionStatus == GoogleDriveFailure.folderCopyToNextcloudUnavailable.userMessage,
                "A shared Drive file reached folder review")
            await drive.setChildShared(false)
            browser.copyToOtherPane(nil)
            try await wait("Drain the cancelled Google Drive copy") { !source.checking && reviews == 1 }
            browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Complete" }
            browser.copyToOtherPane(nil)
            try await wait("Discard a retired receiving pane") { !source.checking && peer.activeID == local }
            let untouched = await (drive.readCount, wire.createdGroups)
            try require(untouched == (0, []), "Refusal, Cancel, or the retired pane accessed media or published a folder")
            peer.selectTab(receiverTab)
            try await wait("Return to a checked Nextcloud page") { !receiver.isLoading && receiver.page?.folder.isRoot == true }
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            for name in ["Complete", "Complete", "Interrupted", "FolderReview"] {
                let occupied = receiver.page?.items.contains { $0.name == name } == true
                if name == "FolderReview" { await drive.changeVersionAfterNextRead() }
                browser.operationNamePrompt = { _, _ in name }
                browser.copyToOtherPane(nil)
                try await wait("Settle the My Drive to Nextcloud copy") {
                    !source.checking && !receiver.isLoading && receiver.page?.items.contains { $0.name == name } == true
                }
                if occupied {
                    try require(await drive.readCount == 1 && source.actionStatus == WebDAVFailure.nameInUse.userMessage,
                        "The occupied folder name reached Drive media")
                } else if name == "Complete" {
                    try require(source.actionStatus == "Copied the folder to Nextcloud." && source.actionStatus == receiver.actionStatus,
                        "Report the exact new folder in both panes")
                } else if name == "Interrupted" {
                    try require(receiver.hasCopyActivity && source.actionStatus?.contains("Copy Activity") == true,
                        "The lost reply was not reviewable")
                } else {
                    try require(source.actionStatus?.contains(GoogleDriveFailure.changed.userMessage) == true,
                        "A changed Drive revision did not stop the child")
                }
            }
            let settled = await (drive.readCount, wire.createdGroups, wire.groupWrites,
                wire.folderContents("Complete"), wire.folderContents("FolderReview"))
            try require(settled == (3, ["Complete", "Interrupted", "FolderReview"], ["Complete/A.txt", "Interrupted/A.txt"],
                ["A.txt": driveFixtureBody], [:]) && source.page?.id == page.id, "Unexpected repeated or changed publication")
            let cold = recipient()
            let current = try await cold.connect(to: server) { _ in true }
            let history = WebDAVFileCopyHistory(stateDirectory: state)
            let records = try await cold.pendingFileCopies(in: current, history: history)
            guard records.count == 1, let record = records.first, record.displayName == "Interrupted / A.txt",
                  let folder = current.items.first(where: { $0.name == "Interrupted" }) else { throw Failure.invalid }
            let next = try await cold.openFolder(folder, from: current)
            let confirmed = try await cold.checkFileCopy(record, in: next, history: history)
            let submissions = await wire.groupWrites
            try require(confirmed == .matchingBytes && submissions == settled.2,
                "Cold Nextcloud Activity did not verify only the already submitted child")
            await cold.disconnect()
            await ApplicationWebDAV.shared.closeAndDrain()
        }
    }

    static func verifyNextcloudDriveFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let original = ["A.txt": driveFixtureBody, "B.txt": secondDriveFixtureBody]
        let dav = GeneratedNextcloudFileCopies(contents: driveFixtureBody, initialFolders: ["Reports": original])
        let sender = WebDAVSession(serverChanges: .readOnly, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let start = try await sender.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(sender, page: start, in: browser), "Open the checked Nextcloud source")
        guard let source = browser.currentWebDAVTab else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open a second pane for My Drive")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        let google = GeneratedMyDriveFolderReceiver()
        func session() -> GoogleDriveSession { .init(generatedTransport: { try await google.send($0, limit: $1) }) }
        let receiving = session()
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await receiving.connectAccount(consent, callback: callback, clientSecret: nil)
        let target = try await receiving.beginBrowser(from: account)
        let state = root.appendingPathComponent("nextcloud-drive-folder-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = GoogleDriveCopyHistory(stateDirectory: state)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(target, session: receiving, in: peer) {
            try await wait("Load the receiving My Drive listing") { peer.currentGoogleDriveTab?.page != nil }
            guard let receiver = peer.currentGoogleDriveTab else { throw Failure.invalid }
            let tab = peer.activeID
            receiver.reviewHistoryForVerification = history
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            source.listing.selectSourceIndex(0)
            let action = #selector(BrowserViewController.copyToOtherPane(_:))
            guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            try require(browser.validateMenuItem(command) && command.title == "Copy Folder to Google Drive Pane…"
                && source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil, "Offer the Nextcloud folder Copy in both menus")
            let prior = browser.operationNamePrompt
            defer { browser.operationNamePrompt = prior }
            var reviewed = false
            browser.operationNamePrompt = { title, name in
                reviewed = title == "Copy Folder to Google Drive Pane" && name == "Reports"
                return nil
            }
            try require(NSApp.sendAction(action, to: browser, from: command), "Review the source inventory")
            try await wait("Cancel the reviewed folder copy") { !source.isLoading && reviewed }
            browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Complete" }
            browser.copyToOtherPane(nil)
            try await wait("Refuse the retired receiver") { !source.isLoading && peer.activeID == local }
            let unused = await (dav.bodyReads, google.writes)
            try require(unused == (0, []), "Cancel or retirement used source bytes or a Drive write")
            peer.selectTab(tab)
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            try await wait("Reopen the receiving My Drive page") { !receiver.checking && receiver.page != nil }
            for name in ["Complete", "Complete", "Interrupted"] {
                let occupied = receiver.page?.items.contains { $0.name == name } == true
                browser.operationNamePrompt = { _, _ in name }
                browser.copyToOtherPane(nil)
                try await wait("Settle a Nextcloud to My Drive folder copy") {
                    !source.isLoading && !receiver.checking && receiver.page?.items.contains { $0.name == name } == true
                }
                if occupied {
                    try require(await dav.bodyReads == 2 && source.actionStatus == GoogleDriveFailure.copyNameTaken.userMessage,
                        "An occupied Drive folder caused another source read")
                } else if name == "Complete" {
                    try require(source.actionStatus?.contains("Verified 2 of 2") == true && source.actionStatus == receiver.actionStatus,
                        "Report exact checked copies in both panes")
                } else {
                    try require(source.actionStatus?.contains("Verified 1 of 2") == true && receiver.hasPendingPublicationReview,
                        "Retain a review after a lost child response")
                }
            }
            let retained = await (dav.folderContents("Reports"), google.contents(in: "Complete"), google.writes)
            try require(retained.0 == original && retained.1 == original
                && retained.2 == ["Complete", "Complete/A.txt", "Complete/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt"],
                "Copy changed the original, put bytes in the wrong place or submitted twice")
            let cold = session()
            let (reconnectConsent, reconnectCallback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
            let sameAccount = try await cold.connectAccount(reconnectConsent, callback: reconnectCallback, clientSecret: nil)
            let reopened = try await cold.browse(cold.beginBrowser(from: sameAccount))
            guard let folder = reopened.items.first(where: { $0.name == "Interrupted" }) else { throw Failure.invalid }
            let child = try await cold.navigate(from: reopened, to: .child(folder.id))
            let reopenedHistory = GoogleDriveCopyHistory(stateDirectory: state)
            let records = try await cold.copyReviews(in: child, history: reopenedHistory)
            guard records.count == 1, let review = records.first, review.name == "B.txt" else { throw Failure.invalid }
            guard case .created(_, "B.txt", false)? = try await cold.verifyCopy(review, in: child, history: reopenedHistory)
            else { throw Failure.invalid }
            let replay = await google.writes
            try require(try await reopenedHistory.pendingCopies().isEmpty && replay == retained.2,
                "Cold Drive Activity replayed the upload or failed to verify it")
            await cold.disconnect()

            workspace.activate(peer, focus: false)
            peer.focusBrowserContent()
            guard let copyRow = receiver.page?.items.firstIndex(where: { $0.name == "Complete" }) else { throw Failure.invalid }
            receiver.table.selectRowIndexes(.init(integer: copyRow), byExtendingSelection: false)
            receiver.uploadNameForVerification = "Complete copy"
            defer { receiver.uploadNameForVerification = nil }
            let duplicate = #selector(BrowserViewController.duplicateSelection(_:))
            guard let command = BrowserMenus.commandItem(duplicate, in: BrowserMenus.menu(.file, target: peer)) else {
                throw Failure.missingButton
            }
            try require(peer.validateMenuItem(command) && receiver.table.contextMenuProvider?()?.item(withTitle: "Duplicate…")?.isEnabled == true,
                "Offer the checked My Drive folder Duplicate in the File and row menus")
            try require(NSApp.sendAction(duplicate, to: peer, from: command), "Duplicate the checked My Drive folder")
            try await wait("Verify the new My Drive folder and its exact files") {
                !receiver.checking && receiver.page?.items.contains { $0.name == "Complete copy" } == true
            }
            let duplicateResult = await (google.contents(in: "Complete"), google.contents(in: "Complete copy"), google.writes)
            try require(duplicateResult == (original, original, replay + ["Complete copy", "Complete copy/A.txt", "Complete copy/B.txt"])
                && receiver.actionStatus?.contains("Verified 2 of 2") == true,
                "Duplicate only the checked files under a new folder without touching the source")

            guard let myDrive = receiver.page, let targetItem = myDrive.items.first(where: { $0.name == "Complete copy" }),
                  let row = myDrive.items.firstIndex(where: { $0.name == "Complete" }) else { throw Failure.invalid }
            let opened = try await receiving.openChildInSeparateBrowser(id: targetItem.id, from: myDrive)
            let sourcePaneTab = browser.activeID
            try require(ApplicationGoogleDrive.shared.installDriveFolderTab(opened, relatedTo: receiver, from: peer, in: browser),
                "Open a different folder in a second My Drive pane")
            let destinationTab = browser.activeID
            defer {
                browser.closeTab(id: destinationTab)
                browser.selectTab(sourcePaneTab)
            }
            try await wait("Open the separate checked folder") { browser.currentGoogleDriveTab?.page?.id == opened.id }
            guard let targetPane = browser.currentGoogleDriveTab else { throw Failure.invalid }
            targetPane.reviewHistoryForVerification = history
            workspace.activate(peer, focus: false)
            peer.focusBrowserContent()
            receiver.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
            receiver.uploadNameForVerification = "Complete"
            let copy = #selector(BrowserViewController.copyDriveItemToOtherPane(_:))
            guard let paneCopy = BrowserMenus.commandItem(copy, in: BrowserMenus.menu(.file, target: peer)) else { throw Failure.missingButton }
            try require(peer.validateMenuItem(paneCopy)
                && receiver.table.contextMenuProvider?()?.item(withTitle: "Copy to Other Drive Pane…")?.isEnabled == true
                && receiver.tableView(receiver.table, pasteboardWriterForRow: row) != nil,
                "Offer the checked folder through the menu and native drag source")
            try require(NSApp.sendAction(copy, to: peer, from: paneCopy), "Copy the checked folder to the other My Drive pane")
            try await wait("Refresh only the receiving My Drive folder") {
                !receiver.checking && !targetPane.checking && targetPane.page?.items.contains { $0.name == "Complete" } == true
            }
            let paneResult = await (google.contents(in: "Complete"), google.contents(in: "Complete", under: "Complete copy"), google.writes)
            try require(paneResult == (original, original, duplicateResult.2 + ["Complete copy/Complete", "Complete/A.txt", "Complete/B.txt"])
                && receiver.page?.id == myDrive.id && receiver.actionStatus == targetPane.actionStatus,
                "Folder copy used the exact receiving pane and reports the verified files in both panes")
        }
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    private actor GeneratedMyDriveFolderReceiver {
        private struct Item {
            let id: String, parent: String, name: String, mime: String, marker: String
            let contents: Data?
            var version = 1
            var fields: [String: Any] {
                var value: [String: Any] = ["id": id, "name": name, "version": String(version), "mimeType": mime, "parents": [parent],
                    "trashed": false, "isAppAuthorized": true, "ownedByMe": true, "shared": false,
                    "appProperties": ["traverseDraftCopy": marker],
                    "capabilities": contents == nil ? ["canAddChildren": true, "canListChildren": true] : ["canDownload": true, "canCopy": true]]
                if let contents {
                    value["size"] = String(contents.count)
                    value["sha256Checksum"] = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
                }
                return value
            }
        }
        private var items: [Item] = []
        private var reservations = 0
        private var failedRead: String?
        private(set) var writes: [String] = []

        init(uncertainPath: String = "Interrupted/B.txt") { self.uncertainPath = uncertainPath }
        private let uncertainPath: String

        private func folderPath(_ id: String) -> String? {
            guard let folder = items.first(where: { $0.id == id && $0.contents == nil }) else { return nil }
            return folderPath(folder.parent).map { $0 + "/" + folder.name } ?? folder.name
        }

        func fileAtRoot(named name: String) -> Data? {
            items.first { $0.parent == "root_fixture" && $0.name == name }?.contents
        }

        func advanceFolderVersion(named name: String) throws {
            guard let index = items.firstIndex(where: { $0.parent == "root_fixture" && $0.name == name && $0.contents == nil })
            else { throw Failure.invalid }
            items[index].version += 1
        }

        func contents(in name: String, under parent: String? = nil) -> [String: Data] {
            let parentID = parent.flatMap { name in items.first { $0.parent == "root_fixture" && $0.name == name }?.id } ?? "root_fixture"
            guard let folder = items.first(where: { $0.parent == parentID && $0.name == name }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: items.compactMap { item in
                guard item.parent == folder.id, let data = item.contents else { return nil }
                return (item.name, data)
            })
        }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            guard url.host == "www.googleapis.com" else { return try sharedDriveResponse(request, limit) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
            switch (request.httpMethod, url.path) {
            case ("GET", "/drive/v3/files/generateIds"):
                reservations += 1
                return try json(["ids": ["nextcloud_output_\(reservations)"], "space": "drive"])
            case ("GET", "/drive/v3/files"):
                guard let expression = query.first(where: { $0.name == "q" })?.value else { throw Failure.invalid }
                let prefix = expression.split(separator: "'", omittingEmptySubsequences: false)
                guard prefix.count >= 3, prefix[2].hasPrefix(" in parents and trashed = false") else { throw Failure.invalid }
                return try json(["files": items.filter { item in
                    item.parent == prefix[1] && (prefix.count == 3 || prefix.count == 5 && item.name == prefix[3])
                }.map(\.fields)])
            case ("POST", "/drive/v3/files"), ("POST", "/upload/drive/v3/files"):
                return try addItem(request, isFolder: url.path == "/drive/v3/files")
            default:
                if request.httpMethod == "GET", url.path.hasPrefix("/drive/v3/files/"),
                   let item = items.first(where: { $0.id == url.lastPathComponent }) {
                    if query.contains(.init(name: "alt", value: "media")) {
                        guard let contents = item.contents, limit == contents.count else { throw Failure.invalid }
                        if failedRead == item.id { failedRead = nil; throw GoogleDriveFailure.serviceUnavailable }
                        return contents
                    }
                    return try json(item.fields)
                }
                return try sharedDriveResponse(request, limit)
            }
        }

        private func addItem(_ request: URLRequest, isFolder: Bool) throws -> Data {
            guard let body = request.httpBody else { throw Failure.invalid }
            let metadata: Data, contents: Data?
            if isFolder { metadata = body; contents = nil }
            else {
                let blank = Data("\r\n\r\n".utf8)
                guard let boundary = request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last,
                      let start = body.range(of: blank)?.upperBound,
                      let part = body.range(of: Data("\r\n--\(boundary)\r\n".utf8), in: start..<body.endIndex),
                      let data = body.range(of: blank, in: part.upperBound..<body.endIndex)?.upperBound,
                      let end = body.range(of: Data("\r\n--\(boundary)--\r\n".utf8), in: data..<body.endIndex)?.lowerBound
                else { throw Failure.invalid }
                metadata = body[start..<part.lowerBound]; contents = body[data..<end]
            }
            guard let fields = try JSONSerialization.jsonObject(with: metadata) as? [String: Any],
                  let id = fields["id"] as? String, id == "nextcloud_output_\(reservations)",
                  let name = fields["name"] as? String, let mime = fields["mimeType"] as? String,
                  let parents = fields["parents"] as? [String], parents.count == 1, let parent = parents.first,
                  let marker = (fields["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: marker) != nil,
                  !items.contains(where: { $0.id == id || ($0.parent == parent && $0.name == name) }) else { throw Failure.invalid }
            let parentPath = folderPath(parent)
            guard parent == "root_fixture" || parentPath != nil,
                  isFolder == (mime == "application/vnd.google-apps.folder") else {
                throw Failure.invalid
            }
            items.append(.init(id: id, parent: parent, name: name, mime: mime, marker: marker, contents: contents))
            let written = parentPath.map { $0 + "/" + name } ?? name
            writes.append(written)
            if written == uncertainPath {
                failedRead = id
                throw GoogleDriveFailure.serviceUnavailable
            }
            return try JSONSerialization.data(withJSONObject: ["id": id])
        }
    }

    static func verifyDriveOneDrivePaneCopy(in browser: BrowserViewController, root: URL, nested: Bool = false) async throws {
        guard let workspace = browser.workspace, let first = GeneratedOneDriveFolderUpload.files["A.txt"],
              let second = GeneratedOneDriveFolderUpload.files["B.txt"] else { throw Failure.invalid }
        let drive = GeneratedDriveNextcloudFolder(contents: first, rootFile: second, nestedCopy: nested)
        let sourceSession = GoogleDriveSession(generatedTransport: { try await drive.send($0, limit: $1) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await sourceSession.connectAccount(consent, callback: callback, clientSecret: nil)
        let origin = try await sourceSession.beginBrowser(from: account)
        let microsoft = GeneratedOneDriveFolderUpload(withSourceFolder: true,
            uncertainMember: nested ? "Interrupted/Parts/B.txt" : "Interrupted/A.txt", copyingSubfolders: nested)
        func connect() async throws -> (OneDriveSession, OneDrivePage) {
            let session = OneDriveSession(generatedRequest: { request, _ in try await microsoft.send(request) })
            let grant = try OneDriveConsent.generated(allowingChanges: true)
            return (session, try await session.connect(grant.consent, callback: grant.callback))
        }
        let (target, destination) = try await connect()
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(origin, session: sourceSession, in: browser) {
            try await wait("Show the generated My Drive listing") { browser.currentGoogleDriveTab?.page != nil }
            guard let source = browser.currentGoogleDriveTab, let originalPage = source.page,
                  let folder = originalPage.items.firstIndex(where: { $0.id == "private_folder" }) else { throw Failure.invalid }
            workspace.activate(browser, focus: false)
            try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
                "Open the second pane")
            let peer = workspace.activeBrowser, local = peer.activeID
            peer.permitsBackgroundVerification = true
            try require(ApplicationOneDrive.shared.installGenerated(target, page: destination, in: peer), "Open the checked OneDrive pane")
            guard let receiver = peer.currentOneDriveTab else { throw Failure.invalid }
            let oneDriveTab = peer.activeID
            let state = root.appendingPathComponent("drive-onedrive-activity", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            receiver.publicationHistoryForVerification = .init(stateDirectory: state)
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            source.table.selectRowIndexes(.init(integer: folder), byExtendingSelection: false)
            let action = #selector(BrowserViewController.copyToOtherPane(_:))
            guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  command.title == "Copy Folder to OneDrive Pane…", browser.validateMenuItem(command),
                  source.table.contextMenuProvider?()?.item(withTitle: command.title)?.isEnabled == true
            else { throw Failure.missingButton }
            let previous = browser.operationNamePrompt
            defer { browser.operationNamePrompt = previous }
            if nested {
                let checked = try await sourceSession.oneDriveFolderCopySource(id: "private_folder", in: originalPage, to: destination)
                try require(checked.containsSubfolders && checked.itemNames == ["A.txt", "Empty/", "Parts/", "Parts/B.txt"]
                    && checked.byteCount == first.count + second.count, "Review both exact file paths and the empty folder")
                var reviews = 0
                browser.operationNamePrompt = { _, _ in reviews += 1; return nil }
                await drive.setDeepChild(true)
                try require(NSApp.sendAction(action, to: browser, from: command), "Check unsupported deeper folders")
                try await wait("Refuse deeper folders before review") {
                    !source.checking && source.actionStatus == OneDriveFailure.invalidConnectedFolder.userMessage
                }
                try require(reviews == 0, "A deeper folder got to confirmation")
                await drive.setDeepChild(false)
                browser.copyToOtherPane(nil)
                try await wait("Cancel the bounded folder copy") { !source.checking && reviews == 1 }
                let before = await (drive.readCount, microsoft.submissions)
                try require(before == (0, []), "Cancel read source data or created a folder")
                for name in ["Completed", "Interrupted"] {
                    browser.operationNamePrompt = { _, _ in name }
                    browser.copyToOtherPane(nil)
                    try await wait("Settle the checked folder copy") {
                        !source.checking && !receiver.isLoading && receiver.page?.items.contains { $0.name == name } == true
                    }
                }
                let submitted = await microsoft.submissions
                let expected = ["Completed", "Completed/A.txt", "Completed/Empty", "Completed/Parts", "Completed/Parts/B.txt",
                    "Interrupted", "Interrupted/A.txt", "Interrupted/Empty", "Interrupted/Parts", "Interrupted/Parts/B.txt"]
                let bodyReads = await drive.readCount
                try require(submitted == expected && receiver.hasPublicationActivity && source.actionStatus?.contains("Parts/B.txt") == true
                    && bodyReads == 4, "Create each checked path once and retain the exact uncertain child")
                let (cold, coldPage) = try await connect()
                let history = OneDrivePublicationHistory(stateDirectory: state)
                let pending = try await cold.pendingPublications(in: coldPage, history: history)
                guard pending.count == 1, let record = pending.first,
                      record.title == "Upload copy · Interrupted / Parts / B.txt" else { throw Failure.invalid }
                let readback = try await cold.checkPublication(record, in: coldPage, history: history)
                let writesAfterReview = await microsoft.submissions
                try require(readback == .matchingFileVisible && writesAfterReview == submitted,
                    "Cold review verified the exact nested file without another submission")
                await cold.disconnect()
                await ApplicationOneDrive.shared.closeAndDrain()
                return
            }
            var reviews = 0
            browser.operationNamePrompt = { title, initial in
                if title == "Copy Folder to OneDrive Pane" && initial == "Reports" { reviews += 1 }
                return nil
            }
            await drive.setChildShared(true)
            browser.copyToOtherPane(nil)
            try await wait("Refuse a shared My Drive child") { !source.checking }
            try require(reviews == 0 && source.actionStatus == OneDriveFailure.invalidConnectedFolder.userMessage, "Refuse before review")
            await drive.setChildShared(false)
            try require(NSApp.sendAction(action, to: browser, from: command), "Open the folder review")
            try await wait("Cancel the folder review") { !source.checking && reviews == 1 }
            browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Completed" }
            browser.copyToOtherPane(nil)
            try await wait("Retire a changed OneDrive visit") { !source.checking && peer.activeID == local }
            let refused = await (drive.readCount, microsoft.submissions)
            try require(refused == (0, []), "Refusal or cancellation read source data or wrote to OneDrive")
            peer.selectTab(oneDriveTab)
            try await wait("Reopen OneDrive") { !receiver.isLoading && receiver.page != nil }
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            for name in ["Completed", "Completed", "Interrupted"] {
                let occupied = receiver.page?.items.contains { $0.name == name } == true
                browser.operationNamePrompt = { _, _ in name }
                browser.copyToOtherPane(nil)
                try await wait("Settle the checked folder transfer") {
                    !source.checking && !receiver.isLoading && receiver.page?.items.contains { $0.name == name } == true
                }
                if occupied {
                    try require(await drive.readCount == 1 && source.actionStatus == OneDriveFailure.nameInUse.userMessage,
                        "The existing folder caused another body read")
                } else if name == "Completed" {
                    try require(source.actionStatus == "Copied the folder to OneDrive." && receiver.notice == source.actionStatus,
                        "Report the verified folder in both panes")
                } else {
                    try require(receiver.hasPublicationActivity && source.actionStatus?.contains("OneDrive Activity") == true,
                        "The lost child reply did not leave review")
                }
            }

            @MainActor func selectFile() throws {
                guard let file = source.page?.items.firstIndex(where: { $0.id == "private_root_file" }) else { throw Failure.invalid }
                source.table.selectRowIndexes(.init(integer: file), byExtendingSelection: false)
            }
            try selectFile()
            browser.operationNamePrompt = { title, initial in title == "Copy to OneDrive Pane" && initial == "B.txt" ? initial : nil }
            await drive.changeVersionAfterNextRead()
            browser.copyToOtherPane(nil)
            try await wait("Refuse a changed file after reading the data") { !source.checking && !receiver.isLoading }
            let writesAfterChange = await microsoft.submissions.count
            try require(source.actionStatus == GoogleDriveFailure.changed.userMessage && writesAfterChange == 4,
                "A changed Drive file reached publication")
            browser.refresh(nil)
            try await wait("Get the new exact source version") { !source.checking && source.page?.id != originalPage.id }
            try selectFile()
            try require(source.table.contextMenuProvider?()?.item(withTitle: "Copy to OneDrive Pane…")?.isEnabled == true,
                "Offer Copy in the file's row menu")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            @MainActor func drag(sequence: Int, mask: NSDragOperation = .copy) throws -> FixtureDraggingInfo {
                board.clearContents()
                guard let marker = source.tableView(source.table, pasteboardWriterForRow: source.table.selectedRow),
                      board.writeObjects([marker]), source.beginDownloadDragForVerification(board: board, sequence: sequence)
                else { throw Failure.invalid }
                return FixtureDraggingInfo(board: board, source: source.table, sequence: sequence, allowed: mask)
            }
            let move = try drag(sequence: 821, mask: .move)
            try require(receiver.listing.tableView(receiver.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty,
                "The cross-provider drag offered Move")
            let stale = try drag(sequence: 822)
            source.table.deselectAll(nil)
            try selectFile()
            try require(!receiver.listing.tableView(receiver.table, acceptDrop: stale, row: -1, dropOperation: .on),
                "A reselected file admitted an old drag")
            let copy = try drag(sequence: 823)
            try require(receiver.listing.tableView(receiver.table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
                && receiver.listing.tableView(receiver.table, acceptDrop: copy, row: -1, dropOperation: .on),
                "The checked file did not reach the receiving pane")
            try require(!receiver.listing.tableView(receiver.table, acceptDrop: copy, row: -1, dropOperation: .on),
                "The same drag was admitted twice")
            try await wait("Settle the copied file") { !source.checking && !receiver.isLoading }
            try require(source.actionStatus == "Copied from Google Drive to OneDrive." && receiver.notice == source.actionStatus
                && receiver.page?.items.contains(where: { $0.name == "B.txt" }) == true,
                "Read back the exact file in both panes: \(source.actionStatus ?? "no source status"); \(receiver.notice ?? "no receiving status")")
            let copied = await (drive.readCount, microsoft.submissions)
            try require(copied == (4, ["Completed", "Completed/A.txt", "Interrupted", "Interrupted/A.txt", "B.txt"]),
                "The fixture did not receive exactly the checked copies")

            @MainActor func receivingFolderRow() throws -> Int {
                guard let items = receiver.page?.items,
                      let index = items.firstIndex(where: { $0.name == "Destination" }),
                      let row = (0..<receiver.table.numberOfRows).first(where: { receiver.listing.sourceIndex(for: $0) == index })
                else { throw Failure.invalid }
                return row
            }
            let childRow = try receivingFolderRow()
            let missingChild = try drag(sequence: 824)
            try require(receiver.listing.tableView(receiver.table, validateDrop: missingChild, proposedRow: childRow,
                proposedDropOperation: .on) == .copy
                && !receiver.listing.tableView(receiver.table, acceptDrop: missingChild, row: -1, dropOperation: .on),
                "A drop reviewed for a child folder fell back to the root")
            let staleChild = try drag(sequence: 825)
            try require(receiver.listing.tableView(receiver.table, validateDrop: staleChild, proposedRow: childRow,
                proposedDropOperation: .on) == .copy, "Offer Copy on the visible private OneDrive folder")
            await microsoft.advanceDestinationVersion()
            try require(receiver.listing.tableView(receiver.table, acceptDrop: staleChild, row: childRow, dropOperation: .on),
                "The attached stale row should reach worker revalidation")
            try await wait("Check the receiving folder revision before content access") { !source.checking && !receiver.isLoading }
            let afterStale = await (drive.readCount, microsoft.submissions)
            try require(afterStale == copied && source.actionStatus == OneDriveFailure.changed.userMessage,
                "A changed folder received a read or write")
            let earlierPage = receiver.page?.id
            receiver.refresh()
            try await wait("Show the fresh OneDrive folder observation") { !receiver.isLoading && receiver.page?.id != earlierPage }
            let currentRow = try receivingFolderRow()
            let child = try drag(sequence: 826)
            try require(receiver.listing.tableView(receiver.table, validateDrop: child, proposedRow: currentRow,
                proposedDropOperation: .on) == .copy
                && receiver.listing.tableView(receiver.table, acceptDrop: child, row: currentRow, dropOperation: .on)
                && !receiver.listing.tableView(receiver.table, acceptDrop: child, row: currentRow, dropOperation: .on),
                "Send the exact folder drop once")
            try await wait("Settle the verified folder drop") { !source.checking && !receiver.isLoading }
            let childCopied = await (drive.readCount, microsoft.submissions)
            try require(childCopied == (copied.0 + 1, copied.1 + ["Destination/B.txt"])
                && source.actionStatus == "Copied to “Destination” in OneDrive." && source.actionStatus == receiver.notice
                && receiver.page?.path.count == destination.path.count,
                "The content landed inside the visible child without navigating its pane")
            let (cold, coldPage) = try await connect()
            let history = OneDrivePublicationHistory(stateDirectory: state)
            let pending = try await cold.pendingPublications(in: coldPage, history: history)
            guard pending.count == 1, let child = pending.first, child.title == "Upload copy · Interrupted / A.txt"
            else { throw Failure.invalid }
            let verified = try await cold.checkPublication(child, in: coldPage, history: history)
            let writesAfterReview = await microsoft.submissions
            try require(verified == .matchingFileVisible && writesAfterReview == childCopied.1, "Verify the submitted child without replay")
            await cold.disconnect()
            await ApplicationOneDrive.shared.closeAndDrain()
        }
    }

    static func verifyOneDriveDrivePaneCopy(in browser: BrowserViewController, root: URL, nested: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let microsoft = GeneratedOneDriveFolderUpload(withSourceFolder: true, sourceIncludesSubfolders: nested)
        let sender = OneDriveSession(generatedRequest: { request, _ in try await microsoft.send(request) })
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let sourcePage = try await sender.connect(grant.consent, callback: grant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(sender, page: sourcePage, in: browser), "Show the OneDrive root")
        guard let source = browser.currentOneDriveTab, let folder = sourcePage.items.firstIndex(where: { $0.name == "Origin" })
        else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open a second pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        let google = GeneratedMyDriveFolderReceiver(uncertainPath: nested ? "Interrupted/Parts/B.txt" : "Interrupted/B.txt")
        func makeSession() -> GoogleDriveSession { .init(generatedTransport: { try await google.send($0, limit: $1) }) }
        let target = makeSession()
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await target.connectAccount(consent, callback: callback, clientSecret: nil)
        let origin = try await target.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(origin, session: target, in: peer) {
            try await wait("Show the writable My Drive pane") { peer.currentGoogleDriveTab?.page != nil }
            guard let receiver = peer.currentGoogleDriveTab else { throw Failure.invalid }
            let targetTab = peer.activeID
            let state = root.appendingPathComponent("onedrive-drive-activity", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            receiver.reviewHistoryForVerification = .init(stateDirectory: state)
            source.publicationHistoryForVerification = .init(stateDirectory: state)
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            source.listing.selectSourceIndex(folder)
            let action = #selector(BrowserViewController.copyToOtherPane(_:))
            guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  command.title == "Copy Folder to Google Drive Pane…", browser.validateMenuItem(command),
                  source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
            let previous = browser.operationNamePrompt
            defer { browser.operationNamePrompt = previous }
            if nested {
                guard let destination = receiver.page else { throw Failure.invalid }
                let checked = try await sender.googleDriveCopySource(sourcePage.items[folder], in: sourcePage,
                    to: destination, confirming: { true })
                try require(checked.containsSubfolders && checked.itemNames == ["A.txt", "Empty/", "Parts/", "Parts/B.txt"],
                    "The reviewed OneDrive inventory includes exact subfolders and file paths")
            }
            var reviewed = false
            browser.operationNamePrompt = { title, initial in
                reviewed = title == "Copy Folder to Google Drive Pane" && initial == "Origin"
                return nil
            }
            try require(NSApp.sendAction(action, to: browser, from: command), "Open the checked folder review")
            try await wait("Cancel the folder review") { !source.isLoading && reviewed }
            browser.operationNamePrompt = { _, _ in peer.selectTab(localTab); return "Complete" }
            browser.copyToOtherPane(nil)
            try await wait("Retire the changed My Drive pane") { !source.isLoading && peer.activeID == localTab }
            let unused = await (microsoft.sourceReads, google.writes)
            try require(unused == (0, []), "Cancel or a retired pane used source bodies or a Drive write")
            peer.selectTab(targetTab)
            try await wait("Reopen the My Drive pane") { !receiver.checking && receiver.page != nil }
            workspace.activate(browser, focus: false)
            browser.focusBrowserContent()
            for name in ["Complete", "Complete", "Interrupted"] {
                let occupied = receiver.page?.items.contains { $0.name == name } == true
                browser.operationNamePrompt = { _, _ in name }
                browser.copyToOtherPane(nil)
                try await wait("Settle the folder copy") {
                    !source.isLoading && !receiver.checking && receiver.page?.items.contains(where: { $0.name == name }) == true
                }
                if occupied {
                    try require(await microsoft.sourceReads == 2 && source.notice == GoogleDriveFailure.copyNameTaken.userMessage,
                        "An occupied target caused another source read")
                } else if name == "Complete" {
                    try require(source.notice?.contains("Verified 2 of 2") == true && source.notice == receiver.actionStatus,
                        "Both panes report the verified folder")
                    if nested {
                        try require(source.notice?.contains("2 of 2 subfolders") == true, "Report the verified subfolders")
                    }
                } else {
                    try require(receiver.hasPendingPublicationReview && source.notice?.contains("Drive Activity") == true,
                        "Retain the accepted child for Activity")
                }
            }
            if nested {
                let output = await (google.contents(in: "Complete"), google.contents(in: "Parts", under: "Complete"), google.writes,
                    microsoft.sourceReads)
                let expected = ["Complete", "Complete/A.txt", "Complete/Empty", "Complete/Parts", "Complete/Parts/B.txt",
                    "Interrupted", "Interrupted/A.txt", "Interrupted/Empty", "Interrupted/Parts", "Interrupted/Parts/B.txt"]
                try require(output.0["A.txt"] == GeneratedOneDriveFolderUpload.files["A.txt"]
                    && output.1["B.txt"] == GeneratedOneDriveFolderUpload.files["B.txt"]
                    && output.2 == expected && output.3 == 4, "Preserve exact bytes and every folder, including the empty one")
                let cold = makeSession()
                let (newConsent, newCallback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
                let same = try await cold.connectAccount(newConsent, callback: newCallback, clientSecret: nil)
                let reopened = try await cold.browse(cold.beginBrowser(from: same))
                guard let interrupted = reopened.items.first(where: { $0.name == "Interrupted" }) else { throw Failure.invalid }
                let parent = try await cold.navigate(from: reopened, to: .child(interrupted.id))
                guard let parts = parent.items.first(where: { $0.name == "Parts" }) else { throw Failure.invalid }
                let recovered = try await cold.navigate(from: parent, to: .child(parts.id))
                let history = GoogleDriveCopyHistory(stateDirectory: state)
                let receipts = try await cold.copyReviews(in: recovered, history: history)
                guard receipts.count == 1, let receipt = receipts.first, receipt.name == "B.txt",
                      case .created(_, "B.txt", false)? = try await cold.verifyCopy(receipt, in: recovered, history: history)
                else { throw Failure.invalid }
                try require(await google.writes == expected, "Cold review verifies the nested file without repeating the write")
                await cold.disconnect()
                return
            }
            source.activateSelection()
            try await wait("Open the original OneDrive folder") {
                !source.isLoading && source.page?.items.contains { $0.name == "B.txt" } == true
            }
            guard let index = source.page?.items.firstIndex(where: { $0.name == "B.txt" }) else { throw Failure.invalid }
            source.listing.selectSourceIndex(index)
            browser.operationNamePrompt = { title, initial in title == "Copy to Google Drive Pane" && initial == "B.txt" ? initial : nil }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            @MainActor func drag(sequence: Int) throws -> FixtureDraggingInfo {
                board.clearContents()
                guard let marker = source.listing.tableView(source.table, pasteboardWriterForRow: source.table.selectedRow),
                      board.writeObjects([marker]), source.localFileDrag.beginForVerification(board: board, sequence: sequence)
                else { throw Failure.invalid }
                return FixtureDraggingInfo(board: board, source: source.table, sequence: sequence, allowed: .copy)
            }
            let drop = try drag(sequence: 824)
            try require(receiver.tableView(receiver.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
                && receiver.tableView(receiver.table, acceptDrop: drop, row: -1, dropOperation: .on),
                "Send the checked OneDrive marker to the exact My Drive pane")
            try require(!receiver.tableView(receiver.table, acceptDrop: drop, row: -1, dropOperation: .on), "Admit the drag once")
            try await wait("Settle the file copy") { !source.isLoading && !receiver.checking }
            let local = await (google.contents(in: "Complete"), google.fileAtRoot(named: "B.txt"), google.writes, microsoft.sourceReads)
            try require(local.0 == GeneratedOneDriveFolderUpload.files && local.1 == GeneratedOneDriveFolderUpload.files["B.txt"]
                && local.2 == ["Complete", "Complete/A.txt", "Complete/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt", "B.txt"]
                && local.3 == 5 && receiver.page?.items.contains(where: { $0.name == "B.txt" }) == true,
                "Verify the exact new copies in My Drive: \(source.notice ?? "no source status"); \(receiver.actionStatus ?? "no receiving status")")

            @MainActor func receivingFolderRow() throws -> Int {
                guard let items = receiver.page?.items, let row = items.firstIndex(where: { $0.name == "Complete" })
                else { throw Failure.invalid }
                return row
            }
            let childRow = try receivingFolderRow()
            let retired = try drag(sequence: 825)
            try require(receiver.tableView(receiver.table, validateDrop: retired, proposedRow: childRow, proposedDropOperation: .on) == .copy
                && !receiver.tableView(receiver.table, acceptDrop: retired, row: -1, dropOperation: .on),
                "A My Drive folder drop fell back to the current folder")
            browser.operationNamePrompt = { title, _ in title == "Copy to Google Drive Pane" ? "Inside.txt" : nil }
            let stale = try drag(sequence: 826)
            try require(receiver.tableView(receiver.table, validateDrop: stale, proposedRow: childRow, proposedDropOperation: .on) == .copy,
                "Offer the checked My Drive folder")
            try await google.advanceFolderVersion(named: "Complete")
            try require(receiver.tableView(receiver.table, acceptDrop: stale, row: childRow, dropOperation: .on),
                "The attached row should reach worker revision checking")
            try await wait("Check the exact displayed destination revision") { !source.isLoading && !receiver.checking }
            let afterStale = await (microsoft.sourceReads, google.writes)
            try require(afterStale == (local.3, local.2) && source.notice == GoogleDriveFailure.changed.userMessage,
                "A changed receiving folder admitted content or a Drive write")
            let lastPage = receiver.page?.id
            peer.refresh(nil)
            try await wait("Refresh the receiving My Drive page") { !receiver.checking && receiver.page?.id != lastPage }
            let current = try receivingFolderRow(), currentPage = receiver.page?.id
            let child = try drag(sequence: 827)
            try require(receiver.tableView(receiver.table, validateDrop: child, proposedRow: current, proposedDropOperation: .on) == .copy
                && receiver.tableView(receiver.table, acceptDrop: child, row: current, dropOperation: .on)
                && !receiver.tableView(receiver.table, acceptDrop: child, row: current, dropOperation: .on),
                "Send the checked folder drop once")
            try await wait("Read back one file in the child without opening it") { !source.isLoading && !receiver.checking }
            let copiedChild = await (google.contents(in: "Complete"), google.fileAtRoot(named: "Inside.txt"), google.writes, microsoft.sourceReads)
            var expected = GeneratedOneDriveFolderUpload.files
            expected["Inside.txt"] = expected["B.txt"]
            try require(copiedChild.0 == expected && copiedChild.1 == nil && copiedChild.2 == local.2 + ["Complete/Inside.txt"]
                && copiedChild.3 == local.3 + 1 && receiver.page?.id == currentPage && peer.activeID == targetTab
                && source.notice == "Verified Inside.txt in Complete." && receiver.actionStatus == source.notice,
                "Verify the exact child bytes and keep its parent tab in view")
            let cold = makeSession()
            let (newConsent, newCallback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
            let same = try await cold.connectAccount(newConsent, callback: newCallback, clientSecret: nil)
            let reopened = try await cold.browse(cold.beginBrowser(from: same))
            guard let interrupted = reopened.items.first(where: { $0.name == "Interrupted" }) else { throw Failure.invalid }
            let parent = try await cold.navigate(from: reopened, to: .child(interrupted.id))
            let history = GoogleDriveCopyHistory(stateDirectory: state)
            let receipts = try await cold.copyReviews(in: parent, history: history)
            guard receipts.count == 1, let receipt = receipts.first, receipt.name == "B.txt",
                  case .created(_, "B.txt", false)? = try await cold.verifyCopy(receipt, in: parent, history: history)
            else { throw Failure.invalid }
            try require(await google.writes == copiedChild.2, "Cold Activity verification sent no second publication")
            await cold.disconnect()
        }
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private actor GeneratedDriveNextcloudFolder {
        let contents: Data
        let rootFile: Data?
        private let nestedCopy: Bool
        private var deepChild = false
        private var childShared = false
        private var advanceOnRead = false
        private var version = 1
        private(set) var readCount = 0

        init(contents: Data, rootFile: Data? = nil, nestedCopy: Bool = false) {
            self.contents = contents
            self.rootFile = rootFile
            self.nestedCopy = nestedCopy
        }
        func setChildShared(_ value: Bool) { childShared = value }
        func setDeepChild(_ value: Bool) { deepChild = value }
        func changeVersionAfterNextRead() { advanceOnRead = true }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            guard url.host == "www.googleapis.com" else { return try sharedDriveResponse(request, limit) }
            guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated"
            else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let folder = #"{"id":"private_folder","name":"Reports","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"parents":["root_fixture"],"ownedByMe":true,"shared":false,"capabilities":{"canListChildren":true}}"#
            let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
            let file = #"{"id":"private_child","name":"A.txt","mimeType":"text/plain","version":"\#(version)","trashed":false,"parents":["private_folder"],"ownedByMe":true,"shared":\#(childShared),"size":"\#(contents.count)","sha256Checksum":"\#(hash)","capabilities":{"canDownload":true}}"#
            let rootFileRow = rootFile.map { body in
                let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                return #"{"id":"private_root_file","name":"B.txt","mimeType":"text/plain","version":"\#(version)","trashed":false,"parents":["root_fixture"],"ownedByMe":true,"shared":false,"size":"\#(body.count)","sha256Checksum":"\#(digest)","capabilities":{"canDownload":true}}"#
            }
            func folderRow(_ id: String, _ name: String, parent: String) -> String {
                #"{"id":"\#(id)","name":"\#(name)","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"parents":["\#(parent)"],"ownedByMe":true,"shared":false,"capabilities":{"canListChildren":true}}"#
            }
            let empty = folderRow("private_empty", "Empty", parent: "private_folder")
            let parts = folderRow("private_parts", "Parts", parent: "private_folder")
            let extra = folderRow("private_deep", "Deep", parent: "private_parts")
            let member = rootFileRow?.replacingOccurrences(of: "private_root_file", with: "private_nested_file")
                .replacingOccurrences(of: "root_fixture", with: "private_parts")
            switch url.path {
            case "/drive/v3/files/private_folder":
                guard query.contains(where: { $0.name == "fields" && $0.value?.contains("ownedByMe") == true }) else { throw Failure.invalid }
                return Data(folder.utf8)
            case "/drive/v3/files/private_child":
                if query == [.init(name: "alt", value: "media")] {
                    guard !childShared, limit == contents.count else { throw Failure.invalid }
                    readCount += 1
                    if advanceOnRead { advanceOnRead = false; version += 1 }
                    return contents
                }
                guard query.contains(where: { $0.name == "fields" && $0.value?.contains("ownedByMe") == true }) else { throw Failure.invalid }
                return Data(file.utf8)
            case "/drive/v3/files/private_root_file":
                guard let rootFile, let rootFileRow else { throw Failure.invalid }
                if query == [.init(name: "alt", value: "media")] {
                    guard limit == rootFile.count else { throw Failure.invalid }
                    readCount += 1
                    if advanceOnRead { advanceOnRead = false; version += 1 }
                    return rootFile
                }
                return Data(rootFileRow.utf8)
            case "/drive/v3/files/private_empty" where nestedCopy: return Data(empty.utf8)
            case "/drive/v3/files/private_parts" where nestedCopy: return Data(parts.utf8)
            case "/drive/v3/files/private_nested_file" where nestedCopy:
                guard let rootFile, let member else { throw Failure.invalid }
                if query == [.init(name: "alt", value: "media")] {
                    guard limit == rootFile.count else { throw Failure.invalid }
                    readCount += 1
                    return rootFile
                }
                return Data(member.utf8)
            case "/drive/v3/files":
                let expression = query.first(where: { $0.name == "q" })?.value
                if expression == "'root_fixture' in parents and trashed = false" {
                    let rows = [folder, rootFileRow].compactMap { $0 }.joined(separator: ",")
                    return Data("{\"files\":[\(rows)]}".utf8)
                }
                if nestedCopy, expression == "'private_empty' in parents and trashed = false" {
                    return Data("{\"files\":[]}".utf8)
                }
                if nestedCopy, expression == "'private_parts' in parents and trashed = false", let member {
                    return Data("{\"files\":[\(member)\(deepChild ? "," + extra : "")]}".utf8)
                }
                guard expression == "'private_folder' in parents and trashed = false",
                      query.contains(where: { $0.name == "fields" && $0.value?.contains("ownedByMe,shared") == true })
                else { throw Failure.invalid }
                let children = nestedCopy ? [file, empty, parts] : [file]
                return Data("{\"files\":[\(children.joined(separator: ","))]}".utf8)
            default: return try sharedDriveResponse(request, limit)
            }
        }
    }

    static func verifyDropboxNextcloudFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let requestFixture = GeneratedDropboxFolderDownload(filename: "A.txt")
        let sender = DropboxSession(generatedRequest: { request, _ in try await requestFixture.send(request) })
        let consent = try DropboxConsent.generated()
        let sourcePage = try await sender.connect(consent.consent, callback: consent.callback)
        try require(ApplicationDropbox.shared.installGenerated(sender, page: sourcePage, in: browser), "Open the checked Dropbox source")
        guard let source = browser.currentDropboxTab else { throw Failure.invalid }
        let contents = GeneratedDropboxFolderDownload.contents
        let wire = GeneratedNextcloudFileCopies(contents: contents)
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let target = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open a separate receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: target, in: peer), "Open the checked Nextcloud target")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("dropbox-folder-copy-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        receiver.folderHistoryForVerification = .init(stateDirectory: state)
        receiver.fileCopyHistoryForVerification = .init(stateDirectory: state)
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(0)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(command) && command.title == "Copy Folder to Nextcloud Pane…",
            "Expose the selected Dropbox folder in the File menu")
        try require(source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil, "Expose the action on the selected row")
        let old = browser.operationNamePrompt
        defer { browser.operationNamePrompt = old }
        var reviews = 0
        browser.operationNamePrompt = { _, _ in reviews += 1; return nil }
        await requestFixture.showNestedFolder(true)
        try require(NSApp.sendAction(action, to: browser, from: command), "Check the nested Dropbox folder")
        try await wait("Refuse nested Dropbox source") { !source.isLoading }
        try require(source.actionStatus == DropboxFailure.folderPaneCopyUnavailable.userMessage && reviews == 0,
            "The nested source reached review")
        await requestFixture.showNestedFolder(false)
        try require(NSApp.sendAction(action, to: browser, from: command), "Cancel the copy review")
        try await wait("Drain the cancelled Dropbox copy") { !source.isLoading && reviews == 1 }
        let denied = await (requestFixture.bodyReads, wire.createdGroups)
        try require(denied == (0, []), "Refusal or cancellation accessed a body or created an output")

        for name in ["Complete", "FolderReview"] {
            if name == "FolderReview" { await requestFixture.shareAfterNextRead() }
            browser.operationNamePrompt = { title, initial in
                title == "Copy Folder to Nextcloud Pane" && initial == "Reports" ? name : nil
            }
            try require(NSApp.sendAction(action, to: browser, from: command), "Copy the reviewed Dropbox folder")
            try await wait("Settle the Dropbox folder transfer") { !source.isLoading && !receiver.isLoading }
            let message = source.actionStatus ?? ""
            try require(receiver.page?.items.contains(where: { $0.name == name }) == true,
                "The receiving pane did not show the checked folder. \(message)")
            if name == "Complete" {
                try require(message == "Copied the folder to Nextcloud." && message == receiver.actionStatus,
                    "Report the verified folder in both panes")
            } else {
                try require(message.contains(DropboxFailure.changed.userMessage), "A new Dropbox share did not stop the copy")
            }
        }
        let settled = await (requestFixture.bodyReads, wire.createdGroups, wire.groupWrites,
            wire.folderContents("Complete"), wire.folderContents("FolderReview"))
        try require(settled == (2, ["Complete", "FolderReview"], ["Complete/A.txt"], ["A.txt": contents], [:])
            && source.page?.id == sourcePage.id, "Dropbox bytes were repeated, mutated, or published after sharing changed")
        await ApplicationDropbox.shared.closeAndDrain()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyDropboxPaneMove(in browser: BrowserViewController, root: URL, coldActivity: Bool,
                                              folder: Bool) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let wire = GeneratedDropboxPaneMove(loseReply: coldActivity, folder: folder)
        let name = folder ? "Archive" : "Note.txt"
        let moveTitle = folder ? "Move Folder" : "Move File"
        func open() async throws -> (DropboxSession, DropboxPage) {
            let session = DropboxSession(generatedRequest: { try await wire.send($0, limit: $1) })
            let auth = try DropboxConsent.generated(allowingNewItems: true)
            return (session, try await session.connect(auth.consent, callback: auth.callback))
        }
        let (sourceSession, sourcePage) = try await open()
        try require(ApplicationDropbox.shared.installGenerated(sourceSession, page: sourcePage, in: browser), "Open the source Dropbox pane")
        guard let source = browser.currentDropboxTab else { throw Failure.invalid }
        let sourceTab = browser.activeID
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Create a second Dropbox pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        let (receiverSession, start) = try await open()
        try require(ApplicationDropbox.shared.installGenerated(receiverSession, page: start, in: peer), "Open the receiving Dropbox pane")
        guard let receiver = peer.currentDropboxTab, let receivingIndex = start.items.firstIndex(where: { $0.name == "Incoming" }),
              let itemIndex = sourcePage.items.firstIndex(where: { $0.name == name }) else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let state = root.appendingPathComponent("dropbox-pane-move-history")
        try await PrivateStateDirectory(directory: state).prepare()
        let history = DropboxPublicationHistory(stateDirectory: state)
        source.publicationHistoryForVerification = history
        receiver.publicationHistoryForVerification = history
        receiver.listing.selectSourceIndex(receivingIndex)
        receiver.activateSelection()
        try await wait("Show the exact receiving Dropbox folder") { !receiver.isLoading && receiver.page?.folder.name == "Incoming" }
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(itemIndex)
        let action = #selector(BrowserViewController.moveToOtherPane(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              item.title == "Move to Dropbox Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        func review() async throws -> NSView {
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Review the Dropbox move")
            try await wait("Show the move review") {
                window.attachedSheet?.contentView.map { find(moveTitle, in: $0) != nil } == true
            }
            guard let content = window.attachedSheet?.contentView else { throw Failure.missingButton }
            return content
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the move") { !source.isLoading }
        guard let stale = find(moveTitle, in: try await review()) else { throw Failure.missingButton }
        peer.selectTab(local)
        stale.performClick(nil)
        try await wait("Refuse the retired receiving tab") { !source.isLoading && peer.activeID == local }
        try require(await wire.moves.isEmpty, "Cancel or stale destination dispatched a mutation")
        peer.selectTab(receiverTab)
        try await wait("Reconnect the displayed receiver") { !receiver.isLoading && receiver.page?.folder.name == "Incoming" }
        workspace.activate(browser, focus: false)
        guard let confirm = find(moveTitle, in: try await review()) else { throw Failure.missingButton }
        confirm.performClick(nil)
        try await wait("Settle the Dropbox request") { !source.isLoading && !receiver.isLoading }
        try require(await wire.moves == ["id:incoming/" + name], "The operation did not submit exactly one move")
        guard let current = receiver.page else { throw Failure.invalid }
        if coldActivity {
            try await wait("Show the unconfirmed move in the footer") {
                source.hasPublicationActivity && browser.statusContextButton.title == "Review…"
            }
        } else {
            try require(source.page?.items.map(\.name) == ["Incoming"] && receiver.page?.items.map(\.name) == [name]
                && receiver.page?.items.first?.isFolder == folder,
                "The same-ID move or pane refresh did not settle (\(source.actionStatus ?? "no status"))")
            try require(try await receiverSession.pendingPublications(in: current, history: history).isEmpty,
                "A verified move left an unresolved record")
        }
        browser.closeTab(id: sourceTab)
        peer.closeTab(id: receiverTab)
        await ApplicationDropbox.shared.closeAndDrain()
        guard coldActivity else { return }

        let (reopened, page) = try await open()
        workspace.activate(browser, focus: false)
        let localTab = browser.activeID
        try require(ApplicationDropbox.shared.installGenerated(reopened, page: page, in: browser), "Reopen the same checked Dropbox account")
        guard let resumed = browser.currentDropboxTab else { throw Failure.invalid }
        let reopenedTab = browser.activeID
        resumed.publicationHistoryForVerification = history
        try await wait("Recover Dropbox Activity in a fresh tab") {
            resumed.hasPublicationActivity && browser.statusContextButton.title == "Review…"
        }
        guard let shown = resumed.page, let review = try await reopened.pendingPublications(in: shown, history: history).first else {
            throw Failure.invalid
        }
        try require(try await reopened.checkPublication(review, in: shown, history: history) == (folder ? .movedFolderVisible : .movedFileVisible),
            "Cold review could not verify the receiving location")
        let unreadable = root.appendingPathComponent("unavailable-dropbox-activity")
        try await Task.detached { try Data([0]).write(to: unreadable, options: .withoutOverwriting) }.value
        let reads = await wire.reads
        resumed.publicationHistoryForVerification = .init(stateDirectory: unreadable)
        try await wait("Report the unavailable local Activity") {
            resumed.activityUnavailable && resumed.hasPublicationActivity && browser.statusContextButton.title == "Check Again"
        }
        try require(browser.statusContext.stringValue.contains("Activity unavailable"), "The footer omitted the unavailable store")
        resumed.publicationHistoryForVerification = history
        try await wait("Restore the local Activity action") {
            !resumed.activityUnavailable && resumed.hasPublicationActivity && browser.statusContextButton.title == "Review…"
        }
        let final = await (wire.reads, wire.moves)
        try require(final == (reads, ["id:incoming/" + name]), "A passive local review called Dropbox")
        browser.selectTab(localTab)
        try require(browser.statusContextButton.title != "Review…", "A Dropbox control escaped its tab")
        browser.closeTab(id: reopenedTab)
        await ApplicationDropbox.shared.closeAndDrain()
    }

    private actor GeneratedDropboxPaneMove {
        private let incoming = [".tag": "folder", "id": "id:incoming", "name": "Incoming", "path_lower": "/incoming"]
        let loseReply: Bool
        let folder: Bool
        private(set) var moves: [String] = []
        private(set) var reads = 0

        init(loseReply: Bool, folder: Bool) { self.loseReply = loseReply; self.folder = folder }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, String?) {
            guard let url = request.url, url.host() == "api.dropboxapi.com", request.httpMethod == "POST" else { throw Failure.invalid }
            func reply(_ value: [String: Any]) throws -> (Int, Data, String?) {
                let data = try JSONSerialization.data(withJSONObject: value)
                guard data.count <= limit else { throw Failure.invalid }
                return (200, data, nil)
            }
            switch url.path() {
            case "/oauth2/token":
                return try reply(["access_token": "generated-bearer", "token_type": "bearer", "expires_in": 3600,
                    "account_id": "dbid:generated", "scope": "account_info.read files.metadata.read files.content.read files.content.write"])
            case "/2/users/get_current_account": return try reply(["account_id": "dbid:generated", "disabled": false])
            default: break
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-bearer", let body = request.httpBody,
                  let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw Failure.invalid }
            let name = folder ? "Archive" : "Note.txt"
            let origin = "/" + name, target = "id:incoming/" + name, moved = !moves.isEmpty
            func row(inChild: Bool) -> [String: Any] {
                var item: [String: Any] = [".tag": folder ? "folder" : "file", "id": "id:note", "name": name,
                    "path_lower": (inChild ? "/incoming/" : "/") + name.lowercased()]
                if !folder {
                    item["size"] = 23
                    item["rev"] = "0123456789abcdef"
                    item["has_explicit_shared_members"] = false
                    item["content_hash"] = "f814a036208e58bed2241c1de84dd8fdcdea54898b270f89e9a597fdd3c35b6a"
                }
                return item
            }
            if url.path() == "/2/files/move_v2" {
                guard !moved, fields.count == 4, fields["from_path"] as? String == "id:note", fields["to_path"] as? String == target,
                      fields["autorename"] as? Bool == false, fields["allow_ownership_transfer"] as? Bool == false else { throw Failure.invalid }
                moves.append(target)
                if loseReply { return (503, Data(), nil) }
                return try reply(["metadata": row(inChild: true)])
            }
            guard let path = fields["path"] as? String else { throw Failure.invalid }
            reads += 1
            switch url.path() {
            case "/2/files/list_folder":
                if path == "id:note", folder {
                    guard fields["limit"] as? Int == 1, fields["include_mounted_folders"] as? Bool == true else { throw Failure.invalid }
                    return try reply(["entries": [], "has_more": false, "cursor": "complete"])
                }
                guard path.isEmpty || path == "id:incoming" else { throw Failure.invalid }
                let entries = path.isEmpty ? (moved ? [incoming] : [incoming, row(inChild: false)]) : (moved ? [row(inChild: true)] : [])
                return try reply(["entries": entries, "has_more": false, "cursor": "complete"])
            case "/2/files/get_metadata":
                if path == "id:incoming" { return try reply(incoming) }
                if path == "id:note" || path == origin && !moved || path == target && moved { return try reply(row(inChild: moved)) }
                guard path == origin || path == target else { throw Failure.invalid }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            default: throw Failure.invalid
            }
        }
    }

    static func verifyClassicDAVPaneMove(in browser: BrowserViewController, root: URL, provider: WebDAVProvider) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let classic = provider == .ownCloudServer
        let name = provider.name
        let contents = Data("Generated classic DAV cross-folder move.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents],
            initialFolders: ["Complete": [:]], paneMoveFixture: true, classicPermissions: classic)
        func connect() async throws -> (WebDAVSession, WebDAVFolderPage) {
            let session = WebDAVSession(serverChanges: .previewCheckedChanges,
                generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
            let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
            let page = if classic {
                try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
            } else { try await session.connect(to: server) { _ in true } }
            return (session, page)
        }
        let (origin, from) = try await connect()
        let (destination, toRoot) = try await connect()
        guard let child = toRoot.items.first(where: { $0.name == "Complete" }),
              let index = from.items.firstIndex(where: { $0.name == "Source.txt" }) else { throw Failure.invalid }
        let to = try await destination.openFolder(child, from: toRoot)
        try require(ApplicationWebDAV.shared.installGenerated(origin, page: from, in: browser), "Could not open the checked \(name) source")
        guard let selected = browser.currentWebDAVTab else { throw Failure.invalid }
        let tab = browser.activeID
        workspace.activate(browser, focus: false)
        let local = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "Could not split the receiving \(name) pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(destination, page: to, in: peer), "Could not open the checked receiving folder")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverID = peer.activeID
        let state = root.appendingPathComponent("webdav-pane-move-history")
        try await PrivateStateDirectory(directory: state).prepare()
        let history: WebDAVFileRenameHistory = classic ? .ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        selected.renameHistoryForVerification = history
        receiver.renameHistoryForVerification = history
        workspace.activate(browser, focus: false)
        selected.listing.selectSourceIndex(index)
        let action = #selector(BrowserViewController.moveToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), item.title == "Move to \(name) Pane…",
              selected.table.contextMenuProvider?()?.item(withTitle: item.title) != nil else { throw Failure.missingButton }
        func review() async throws -> NSView {
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Review the \(name) cross-folder move")
            try await wait("Show the checked \(name) move") {
                window.attachedSheet?.contentView.map { find("Move File", in: $0) != nil } == true
            }
            guard let view = window.attachedSheet?.contentView else { throw Failure.missingButton }
            return view
        }
        guard let cancel = find("Cancel", in: try await review()) else { throw Failure.missingButton }
        cancel.performClick(nil)
        try await wait("Cancel the \(name) move") { !selected.isLoading }
        guard let prior = find("Move File", in: try await review()) else { throw Failure.missingButton }
        peer.selectTab(localTab)
        prior.performClick(nil)
        try await wait("Reject a retired receiving visit") { !selected.isLoading && peer.activeID == localTab }
        let early = await (wire.moveTargets, wire.bodyReads)
        try require(early.0.isEmpty && early.1 == 0, "Cancel or a stale pane reached the server move")
        peer.selectTab(receiverID)
        try await wait("Restore the receiving \(name) tab") { !receiver.isLoading && receiver.page?.folder.name == "Complete" }
        workspace.activate(browser, focus: false)
        guard let confirm = find("Move File", in: try await review()) else { throw Failure.missingButton }
        confirm.performClick(nil)
        try await wait("Finish the \(name) move and refresh") { !selected.isLoading && !receiver.isLoading }
        let proof = await (wire.moveTargets, wire.bodyReads, wire.putNames, wire.hasExactPaneMove)
        try require(proof.0 == ["Complete/Source.txt"] && proof.1 == 0 && proof.2.isEmpty && proof.3,
            "The move did not preserve the checked file with one bodyless request (\(selected.actionStatus ?? "no status"))")
        try require(selected.page?.items.map(\.name) == ["Complete"] && receiver.page?.items.map(\.name) == ["Source.txt"],
            "The move did not refresh both displayed folders (\(selected.actionStatus ?? "no status"))")
        guard let page = receiver.page else { throw Failure.invalid }
        try require(try await destination.pendingFileRenames(in: page, history: history).isEmpty, "A verified move left a pending record")
        browser.closeTab(id: tab)
        peer.closeTab(id: receiverID)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudFolderPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let body = Data("Generated checked folder member.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: body,
            initialFolders: ["SourceFolder": ["A.txt": body], "SourceFolder/Parts": ["B.txt": body],
                             "SourceFolder/Empty": [:], "Incoming": [:]])
        let from = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let to = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        let sourcePage = try await from.connect(to: server) { _ in true }
        let rootPage = try await to.connect(to: server) { _ in true }
        guard let targetFolder = rootPage.items.first(where: { $0.name == "Incoming" }),
              let sourceIndex = sourcePage.items.firstIndex(where: { $0.name == "SourceFolder" }) else { throw Failure.invalid }
        let targetPage = try await to.openFolder(targetFolder, from: rootPage)
        try require(ApplicationWebDAV.shared.installGenerated(from, page: sourcePage, in: browser), "Open the checked Nextcloud source")
        guard let sender = browser.currentWebDAVTab else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open the Nextcloud receiving pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(to, page: targetPage, in: peer), "Bind the receiving account and folder")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let privateState = root.appendingPathComponent("nextcloud-folder-pane-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: privateState).prepare()
        let folders = WebDAVFolderHistory(stateDirectory: privateState)
        let copies = WebDAVFileCopyHistory(stateDirectory: privateState)
        receiver.folderHistoryForVerification = folders
        receiver.fileCopyHistoryForVerification = copies
        sender.folderHistoryForVerification = folders
        sender.fileCopyHistoryForVerification = copies
        workspace.activate(browser, focus: false)
        sender.listing.selectSourceIndex(sourceIndex)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(menu), menu.title == "Copy Folder to Nextcloud Pane…",
              sender.table.contextMenuProvider?()?.item(withTitle: menu.title) != nil else { throw Failure.missingButton }
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: menu), "Review the checked Nextcloud folder")
        try await wait("Cancel checked Nextcloud folder copy") { !sender.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Copied" }
        browser.copyToOtherPane(nil)
        try await wait("Drop the stale receiving Nextcloud visit") { peer.activeID == local && !sender.isLoading }
        let early = await (wire.createdGroups, wire.groupWrites, wire.bodyReads)
        try require(early == ([], [], 0), "Cancel or a stale peer read or wrote a file body")
        peer.selectTab(receiverTab)
        try await wait("Reopen the checked receiving visit") { !receiver.isLoading && receiver.page?.folder.name == "Incoming" }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { title, suggested in
            title == "Copy Folder to Nextcloud Pane" && suggested == "SourceFolder" ? "Copied" : nil
        }
        browser.copyToOtherPane(nil)
        try await wait("Publish the checked folder and both files") {
            !sender.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Copied"]
        }
        let written = await (wire.createdGroups, wire.groupWrites, wire.bodyReads, wire.hasExactFolderPaneCopy)
        try require(written == (["Incoming/Copied", "Incoming/Copied/Empty", "Incoming/Copied/Parts"],
            ["Incoming/Copied/A.txt", "Incoming/Copied/Parts/B.txt"], 4, true),
            "The pane copy did not preserve the checked folders, files, and original tree")
        guard let shown = receiver.page else { throw Failure.invalid }
        let activity = try await (to.pendingFolderReviews(in: shown, history: folders), to.pendingFileCopies(in: shown, history: copies))
        try require(activity.0.isEmpty && activity.1.isEmpty && sender.actionStatus == "Copied the folder to Nextcloud."
            && sender.page?.id == sourcePage.id, "The two panes did not settle the new folder copy")

        browser.focusBrowserContent()
        sender.listing.selectSourceIndex(sourceIndex)
        let duplicate = #selector(BrowserViewController.duplicateSelection(_:))
        guard let duplicateItem = BrowserMenus.commandItem(duplicate, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(duplicateItem),
              sender.table.contextMenuProvider?()?.item(withTitle: "Duplicate Folder…") != nil else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in "SourceFolder" }
        try require(NSApp.sendAction(duplicate, to: browser, from: duplicateItem), "Review an occupied duplicate name")
        try await wait("Refuse the occupied duplicate") { !sender.isLoading }
        let declined = await (wire.createdGroups, wire.groupWrites, wire.bodyReads)
        try require(declined == (written.0, written.1, 4), "An occupied duplicate read or wrote a body")
        browser.operationNamePrompt = { title, suggested in
            title == "Duplicate Nextcloud Folder" && suggested == "SourceFolder Copy" ? "Duplicated" : nil
        }
        try require(NSApp.sendAction(duplicate, to: browser, from: duplicateItem), "Duplicate the folder in its own pane")
        try await wait("Publish the independent same-folder duplicate") {
            !sender.isLoading && sender.page?.items.contains(where: { $0.name == "Duplicated" }) == true
        }
        let duplicated = await (wire.createdGroups, wire.groupWrites, wire.bodyReads, wire.hasExactFolderDuplicate)
        try require(duplicated == (written.0 + ["Duplicated", "Duplicated/Empty", "Duplicated/Parts"],
            written.1 + ["Duplicated/A.txt", "Duplicated/Parts/B.txt"], 8, true)
            && sender.actionStatus == "Duplicated as “Duplicated”.", "Same-folder copy did not settle one complete duplicate")
        guard let current = sender.page else { throw Failure.invalid }
        let remaining = try await (from.pendingFolderReviews(in: current, history: folders), from.pendingFileCopies(in: current, history: copies))
        let selected = sender.listing.selectedSourceIndices.compactMap { current.items.indices.contains($0) ? current.items[$0].name : nil }
        try require(remaining.0.isEmpty && remaining.1.isEmpty && selected == ["SourceFolder"],
            "The duplicate changed the original selection or retained an unexpected record")
    }

    static func verifyNextcloudOneDriveFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let files = GeneratedOneDriveFolderUpload.files
        let dav = GeneratedNextcloudFileCopies(contents: Data(), initialFolders: ["Reports": files, "Nested": [:], "Nested/Child": [:]])
        let source = WebDAVSession(serverChanges: .readOnly, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let sourcePage = try await source.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(source, page: sourcePage, in: browser), "Open the checked Nextcloud source")
        guard let sender = browser.currentWebDAVTab, let reports = sourcePage.items.firstIndex(where: { $0.name == "Reports" }),
              let nested = sourcePage.items.firstIndex(where: { $0.name == "Nested" }) else { throw Failure.invalid }
        let remote = GeneratedOneDriveFolderUpload()
        let target = OneDriveSession(generatedRequest: { request, _ in try await remote.send(request) })
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let targetPage = try await target.connect(grant.consent, callback: grant.callback)
        workspace.activate(browser, focus: false)
        let localFolder = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(localFolder)), "Open the OneDrive receiving pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationOneDrive.shared.installGenerated(target, page: targetPage, in: peer), "Bind the OneDrive receiving folder")
        guard let receiver = peer.currentOneDriveTab else { throw Failure.invalid }
        let receivingTab = peer.activeID
        let state = root.appendingPathComponent("nextcloud-onedrive-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = OneDrivePublicationHistory(stateDirectory: state)
        receiver.publicationHistoryForVerification = history

        workspace.activate(browser, focus: false)
        sender.listing.selectSourceIndex(reports)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)), browser.validateMenuItem(command),
              command.title == "Copy Folder to OneDrive Pane…",
              sender.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviews = 0
        browser.operationNamePrompt = { title, initial in
            if title == "Copy Folder to OneDrive Pane" && initial == "Reports" { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open the native folder copy action")
        try await wait("Cancel the checked cross-provider copy") { !sender.isLoading }
        try require(reviews == 1, "The flat folder did not reach review (\(sender.actionStatus ?? "no status"))")
        sender.listing.selectSourceIndex(nested)
        browser.copyToOtherPane(nil)
        try await wait("Reject a folder with a subfolder") { !sender.isLoading && sender.actionStatus == OneDriveFailure.invalidConnectedFolder.userMessage }
        sender.listing.selectSourceIndex(reports)
        browser.operationNamePrompt = { _, _ in peer.selectTab(localTab); return "Completed" }
        browser.copyToOtherPane(nil)
        try await wait("Retire a changed receiving pane") { !sender.isLoading && peer.activeID == localTab }
        let preflight = await (dav.bodyReads, remote.submissions)
        try require(preflight == (0, []), "Cancel, an unsupported folder or a stale destination used bodies or writes")

        peer.selectTab(receivingTab)
        try await wait("Reopen OneDrive") { !receiver.isLoading && receiver.page != nil }
        workspace.activate(browser, focus: false)
        for name in ["Completed", "Completed", "Interrupted"] {
            let alreadyExists = receiver.page?.items.contains(where: { $0.name == name }) == true
            browser.operationNamePrompt = { _, _ in name }
            browser.copyToOtherPane(nil)
            try await wait("Settle the checked folder copy") {
                !sender.isLoading && !receiver.isLoading && receiver.page?.items.contains(where: { $0.name == name }) == true
            }
            if alreadyExists {
                let reads = await dav.bodyReads
                try require(sender.actionStatus == OneDriveFailure.nameInUse.userMessage && reads == 2,
                    "An occupied OneDrive name read another Nextcloud body")
            } else if name == "Completed" {
                try require(sender.actionStatus == "Copied the folder to OneDrive." && sender.actionStatus == receiver.notice,
                    "The panes did not show the verified copy")
            } else {
                try require(receiver.hasPublicationActivity && receiver.notice?.contains("Verified 1 of 2 items") == true,
                    "The partially verified folder lost its Activity notice")
            }
        }
        let writes = ["Completed", "Completed/A.txt", "Completed/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt"]
        let proof = await (dav.bodyReads, dav.folderContents("Reports"), dav.groupWrites, remote.submissions)
        try require(proof == (4, files, [], writes) && sender.page?.id == sourcePage.id,
            "The copy did not preserve the exact Nextcloud data or repeated a OneDrive request")
        let cold = OneDriveSession(generatedRequest: { request, _ in try await remote.send(request) })
        let fresh = try OneDriveConsent.generated(allowingChanges: true)
        let recoveredPage = try await cold.connect(fresh.consent, callback: fresh.callback)
        let reopened = OneDrivePublicationHistory(stateDirectory: state)
        let pending = try await cold.pendingPublications(in: recoveredPage, history: reopened)
        guard pending.count == 1, let child = pending.first, child.title == "Upload copy · Interrupted / B.txt" else { throw Failure.invalid }
        let checked = try await cold.checkPublication(child, in: recoveredPage, history: reopened)
        let settledWrites = await remote.submissions
        try require(checked == .matchingFileVisible && settledWrites == writes,
            "Cold OneDrive Activity did not verify the accepted child without resubmission")
        await cold.disconnect()
        await ApplicationOneDrive.shared.closeAndDrain()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudDropboxFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let files = ["A.txt": GeneratedDropboxFolderUpload.contents, "B.txt": Data()]
        let dav = GeneratedNextcloudFileCopies(contents: Data(), initialFolders: ["Reports": files, "Nested/Child": [:], "Nested": [:]])
        let source = WebDAVSession(serverChanges: .readOnly, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let sourcePage = try await source.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(source, page: sourcePage, in: browser), "Open the Nextcloud source")
        guard let sender = browser.currentWebDAVTab, let reports = sourcePage.items.firstIndex(where: { $0.name == "Reports" }),
              let nested = sourcePage.items.firstIndex(where: { $0.name == "Nested" }) else { throw Failure.invalid }
        let remote = GeneratedDropboxFolderUpload(expectedFiles: files)
        let target = DropboxSession(generatedRequest: { request, _ in try await remote.send(request) })
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let targetPage = try await target.connect(grant.consent, callback: grant.callback)
        workspace.activate(browser, focus: false)
        let local = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "Open the Dropbox receiving pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationDropbox.shared.installGenerated(target, page: targetPage, in: peer), "Bind the Dropbox App Folder")
        guard let receiver = peer.currentDropboxTab else { throw Failure.invalid }
        let receivingTab = peer.activeID
        let state = root.appendingPathComponent("nextcloud-dropbox-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = DropboxPublicationHistory(stateDirectory: state)
        receiver.publicationHistoryForVerification = history

        workspace.activate(browser, focus: false)
        sender.listing.selectSourceIndex(reports)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)), browser.validateMenuItem(command),
              command.title == "Copy Folder to Dropbox Pane…",
              sender.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        var reviews = 0
        browser.operationNamePrompt = { title, name in
            if title == "Copy Folder to Dropbox Pane" && name == "Reports" { reviews += 1 }
            return nil
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open the native Dropbox folder copy")
        try await wait("Cancel the reviewed folder") { !sender.isLoading }
        try require(reviews == 1, "The selected Nextcloud folder did not reach Dropbox review")
        sender.listing.selectSourceIndex(nested)
        browser.copyToOtherPane(nil)
        try await wait("Refuse a nested folder before Dropbox writes") {
            !sender.isLoading && sender.actionStatus == DropboxFailure.invalidUploadFolder.userMessage
        }
        sender.listing.selectSourceIndex(reports)
        browser.operationNamePrompt = { _, _ in peer.selectTab(localTab); return "Finished" }
        browser.copyToOtherPane(nil)
        try await wait("Retire the stale Dropbox pane") { !sender.isLoading && peer.activeID == localTab }
        let preflight = await (dav.bodyReads, remote.submissions)
        try require(preflight == (0, []), "Cancel, nested or stale target used bodies or wrote to Dropbox")

        peer.selectTab(receivingTab)
        try await wait("Return to the App Folder") { !receiver.isLoading && receiver.page != nil }
        workspace.activate(browser, focus: false)
        for name in ["Finished", "Finished", "Interrupted"] {
            let occupied = receiver.page?.items.contains(where: { $0.name == name }) == true
            browser.operationNamePrompt = { _, _ in name }
            browser.copyToOtherPane(nil)
            try await wait("Settle the Dropbox folder copy") {
                !sender.isLoading && !receiver.isLoading && receiver.page?.items.contains(where: { $0.name == name }) == true
            }
            if occupied {
                let count = await dav.bodyReads
                try require(sender.actionStatus == DropboxFailure.nameInUse.userMessage && count == 2,
                    "A conflict read a source body again (\(sender.actionStatus ?? "no status"))")
            } else if name == "Finished" {
                try require(sender.actionStatus == "Copied the folder to Dropbox." && sender.actionStatus == receiver.actionStatus,
                    "The panes did not agree on the completed folder")
            } else {
                try require(receiver.hasPublicationActivity && receiver.actionStatus?.contains("Verified 1 of 2 items") == true,
                    "The partially verified folder lost its Activity notice")
            }
        }
        let writes = ["/Finished", "id:finished/A.txt", "id:finished/B.txt", "/Interrupted", "id:interrupted/A.txt", "id:interrupted/B.txt"]
        let proof = await (dav.bodyReads, dav.folderContents("Reports"), dav.groupWrites, remote.submissions)
        try require(proof == (4, files, [], writes) && sender.page?.id == sourcePage.id,
            "The Nextcloud contents changed or Dropbox wrote outside the reviewed names")
        let cold = DropboxSession(generatedRequest: { request, _ in try await remote.send(request) })
        let fresh = try DropboxConsent.generated(allowingNewItems: true)
        let coldPage = try await cold.connect(fresh.consent, callback: fresh.callback)
        let reopened = DropboxPublicationHistory(stateDirectory: state)
        let pending = try await cold.pendingPublications(in: coldPage, history: reopened)
        guard let child = pending.first, pending.count == 1, child.title == "B.txt in Interrupted" else { throw Failure.invalid }
        let observed = try await cold.checkPublication(child, in: coldPage, history: reopened)
        let submitted = await remote.submissions
        try require(observed == .requestedShapeVisible && submitted == writes, "Cold Dropbox Activity retried or lost the uncertain file")
        await cold.disconnect()
        await ApplicationDropbox.shared.closeAndDrain()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudSiblingPaneCopy(in browser: BrowserViewController, root: URL, fromTrash: Bool = false,
                                                         streaming: Bool = false, classic: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = streaming ? Data(repeating: 0x21, count: (17 << 20) + 2_051) : Data("Generated Nextcloud sibling copy.\n".utf8)
        let occupant = Data("Preserve an existing file.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents],
            initialFolders: ["Complete": classic ? ["Occupied.txt": occupant] : [:]],
            removed: fromTrash ? contents : nil, classicPermissions: classic)
        func connection(_ changes: WebDAVServerChanges) -> WebDAVSession {
            WebDAVSession(serverChanges: changes, generatedRequest: { try await wire.send($0, reading: $1, limit: $2) })
        }
        let sourceSession = connection(.readOnly), receiverSession = connection(.previewCheckedChanges)
        let server = try WebDAVServer(address: "https://nextcloud-copy.example.test")
        func connect(_ session: WebDAVSession) async throws -> WebDAVFolderPage {
            if classic {
                try await session.connectOwnCloud(to: server, username: "generated-login", appPassword: "generated-app-password")
            } else { try await session.connect(to: server) { _ in true } }
        }
        let start = try await connect(sourceSession), other = try await connect(receiverSession)
        let name = fromTrash ? "Deleted.txt" : "Source.txt"
        guard let folder = other.items.first(where: { $0.name == "Complete" }) else { throw Failure.invalid }
        let target = try await receiverSession.openFolder(folder, from: other)
        try require(ApplicationWebDAV.shared.installGenerated(sourceSession, page: start, in: browser),
            "Could not open the generated source Nextcloud folder")
        guard let source = browser.currentWebDAVTab else { throw Failure.invalid }
        if fromTrash {
            source.openTrash()
            try await wait("Open the generated Nextcloud Trash") { source.page?.folder.isTrash == true && !source.isLoading }
        }
        guard let sourcePage = source.page, let sourceIndex = sourcePage.items.firstIndex(where: { $0.name == name }) else {
            throw Failure.invalid
        }
        workspace.activate(browser, focus: false)
        let local = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "Could not split a Nextcloud pane")
        let peer = workspace.activeBrowser, localTab = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(receiverSession, page: target, in: peer),
            "Could not open the generated Nextcloud receiving folder")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let state = root.appendingPathComponent("nextcloud-sibling-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = classic ? WebDAVFileCopyHistory.ownCloudServer(stateDirectory: state) : .init(stateDirectory: state)
        receiver.fileCopyHistoryForVerification = history
        if streaming { receiver.downloadStagingForVerification = state }

        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(sourceIndex)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        let commandTitle = classic ? "Copy to ownCloud Server Pane…" : fromTrash ? "Copy from Trash to Nextcloud Pane…" : "Copy to Nextcloud Pane…"
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              item.title == commandTitle, source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not cancel the Nextcloud pane copy")
        try await wait("Cancel Nextcloud pane copy") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(localTab); return "A.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Retire the receiving Nextcloud visit") { !source.isLoading && peer.activeID == localTab }
        let beforeReads = await wire.bodyReads, beforeWrites = await wire.groupWrites
        let beforeTrashReads = await wire.trashReads, beforeCopies = await wire.copyTargets
        try require(beforeReads == 0 && beforeTrashReads == 0 && beforeWrites.isEmpty && beforeCopies.isEmpty,
            "Cancel or a stale receiving visit used file data")

        peer.selectTab(receiverTab)
        try await wait("Reopen the receiving Nextcloud folder") { !receiver.isLoading && receiver.page?.folder.name == "Complete" }
        workspace.activate(browser, focus: false)
        let inputTitle = classic ? "Copy to ownCloud Server Folder" : fromTrash ? "Copy from Nextcloud Trash" : "Copy to Nextcloud Folder"
        if classic {
            browser.operationNamePrompt = { _, _ in "Occupied.txt" }
            browser.copyToOtherPane(nil)
            try await wait("Refuse the occupied receiving ownCloud name") {
                !source.isLoading && !receiver.isLoading && receiver.actionStatus == WebDAVFailure.nameInUse.userMessage
            }
            try require(await wire.copyTargets.isEmpty, "An occupied receiving name sent COPY")
        }
        browser.operationNamePrompt = { title, initial in title == inputTitle && initial == name ? "A.txt" : nil }
        if fromTrash {
            await wire.setTrashReplacement(Data(repeating: 0x61, count: contents.count))
            browser.copyToOtherPane(nil)
            try await wait("Refuse changed bytes before publication") { !source.isLoading && !receiver.isLoading }
            let changedReads = await wire.trashReads, writes = await wire.groupWrites
            try require(changedReads == 4 && writes.isEmpty && receiver.page?.items.isEmpty == true,
                "A late Trash version change reached publication")
            await wire.setTrashReplacement(nil)
        }
        let refusedChunks = ["start Complete/B.txt", "part Complete/B.txt", "part Complete/B.txt", "part Complete/B.txt"]
        if streaming {
            await wire.prepareStreamedSiblingCopies()
            browser.operationNamePrompt = { _, _ in "B.txt" }
            browser.copyToOtherPane(nil)
            try await wait("Hold publication after the source version changes") {
                !source.isLoading && !receiver.isLoading && receiver.hasCopyActivity
            }
            let events = await wire.chunkLog, reads = await wire.bodyReads
            try require(events == refusedChunks && reads == 1 && receiver.page?.items.isEmpty == true,
                "Changed source bytes were published or the source was reread without need")
            await wire.allowUnchangedSiblingSource()
            browser.operationNamePrompt = { _, _ in "A.txt" }
        }
        browser.copyToOtherPane(nil)
        try await wait("Show the verified Nextcloud pane copy") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == (classic ? ["A.txt", "Occupied.txt"] : ["A.txt"])
        }
        if classic {
            let submitted = await (wire.copyTargets, wire.bodyReads, wire.hasExactSiblingCopy)
            try require(submitted == (["Complete/A.txt"], 3, true) && source.page?.id == sourcePage.id
                && receiver.actionStatus == "Copied to this ownCloud Server folder.",
                "The ownCloud COPY did not verify both exact files")
            browser.operationNamePrompt = { _, _ in "B.txt" }
            browser.copyToOtherPane(nil)
            try await wait("Retain one unsettled cross-pane ownCloud copy") {
                !source.isLoading && !receiver.isLoading && receiver.hasCopyActivity
            }
            let cold = connection(.previewCheckedChanges), coldRoot = try await connect(cold)
            guard let folder = coldRoot.items.first(where: { $0.name == "Complete" }) else { throw Failure.invalid }
            let coldPage = try await cold.openFolder(folder, from: coldRoot)
            let coldHistory = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: state)
            let reviews = try await cold.pendingFileCopies(in: coldPage, history: coldHistory)
            guard reviews.count == 1, let record = reviews.first, record.displayName == "Complete / B.txt" else {
                throw UIVerification.Failure(message: "The receiving folder did not retain the exact ownCloud copy record")
            }
            try require(try await cold.checkFileCopy(record, in: coldPage, history: coldHistory) == .matchingBytes,
                "Cold review did not verify the previously submitted copy")
            let (targets, destination) = await (wire.copyTargets, wire.folderContents("Complete"))
            try require(targets == ["Complete/A.txt", "Complete/B.txt"]
                && destination == ["A.txt": contents, "B.txt": contents, "Occupied.txt": occupant],
                "Pending review replayed a COPY or displaced an existing file")
            await cold.disconnect()
            return
        }
        let reads = await wire.bodyReads, writes = await wire.groupWrites, trashReads = await wire.trashReads
        let exact = fromTrash ? await wire.hasExactTrashPaneCopy : await wire.hasExactSiblingCopy
        let notice = fromTrash ? "Copied from Nextcloud Trash to Nextcloud." : "Copied to this Nextcloud folder."
        if streaming {
            let events = await wire.chunkLog
            let success = ["start Complete/A.txt", "part Complete/A.txt", "part Complete/A.txt", "part Complete/A.txt", "publish Complete/A.txt"]
            guard let receivingPage = receiver.page else { throw Failure.invalid }
            let records = try await receiverSession.pendingFileCopies(in: receivingPage, history: history)
            guard let uncertain = records.first, uncertain.displayName == "Complete / B.txt" || uncertain.displayName == "B.txt"
            else { throw Failure.invalid }
            let state = try await receiverSession.checkFileCopy(uncertain, in: receivingPage, history: history)
            try require(events == refusedChunks + success && writes.isEmpty && reads == 3 && records.count == 1
                && state == .nameVacant && receiver.downloadProgress == nil, "The streamed copy or cold activity disagreed with the exact provider receipts")
        }
        try require((streaming || (reads == (fromTrash ? 1 : 2) && writes == ["Complete/A.txt"]))
            && trashReads == (fromTrash ? 8 : 0) && exact && source.page?.id == sourcePage.id
            && receiver.actionStatus == notice, "The checked copy did not preserve both exact files")
    }

    static func verifyAmazonS3NextcloudPaneCopy(in browser: BrowserViewController, root: URL, streaming: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = streaming ? Data(repeating: 0x3c, count: (16 << 20) + 19)
            : Data("Checked bytes from a generated Amazon S3 object.\n".utf8)
        let reads = GeneratedProviderBodyReads(), heads = GeneratedProviderBodyReads()
        let bucket = "generated-traverse-bucket", tag = "\"fixture-s3-source\""
        let s3 = S3BucketSession(allowingServerChanges: false, generatedRequest: { request, limit in
            guard let route = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
                  route.host == "s3.us-east-1.amazonaws.com", request.httpBody == nil else { throw S3Failure.changed }
            if route.path == "/" + bucket, request.httpMethod == "GET" {
                guard route.queryItems?.contains(.init(name: "prefix", value: "Reviewed/")) == true else { throw S3Failure.changed }
                let response = """
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>\(bucket)</Name>
                    <Prefix>Reviewed%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    <Contents><Key>Reviewed%2FSource.txt</Key><Size>\(contents.count)</Size><ETag>\(tag)</ETag></Contents></ListBucketResult>
                    """
                return (200, Data(response.utf8), [:])
            }
            guard route.path == "/" + bucket + "/Reviewed/Source.txt", route.query == nil,
                  request.value(forHTTPHeaderField: "If-Match") == tag,
                  request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw S3Failure.changed }
            let headers = ["ETag": tag, "Content-Length": String(contents.count), "x-amz-version-id": "checked-v1"]
            if request.httpMethod == "HEAD", limit == 0 {
                await heads.record()
                if streaming, await heads.count == 5 {
                    var changed = headers
                    changed["x-amz-version-id"] = "changed-before-publish"
                    return (200, Data(), changed)
                }
                return (200, Data(), headers)
            }
            guard request.httpMethod == "GET", limit == contents.count else { throw S3Failure.changed }
            await reads.record()
            return (200, contents, headers)
        })
        let account = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let target = try S3BucketTarget(endpoint: "", bucket: bucket, prefix: "Reviewed", region: "us-east-1", service: .amazon)
        let start = try await s3.connect(to: target, using: account)
        try require(ApplicationS3Bucket.shared.installGenerated(s3, page: start, in: browser), "Could not open the checked Amazon S3 source")
        guard let source = browser.currentS3BucketTab else { throw Failure.invalid }

        let dav = GeneratedNextcloudFileCopies(contents: contents)
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await dav.send($0, reading: $1, limit: $2)
        })
        let receiving = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Could not split the receiving Nextcloud pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: receiving, in: peer), "Could not open the receiving Nextcloud pane")
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let receiverTab = peer.activeID
        let state = root.appendingPathComponent("s3-nextcloud-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = WebDAVFileCopyHistory(stateDirectory: state)
        receiver.fileCopyHistoryForVerification = history
        workspace.activate(browser, focus: false)
        source.listing.selectSourceIndex(0)
        if streaming {
            try require(!source.canCopyToNextcloudPane, "The large S3 copy lacked a receiving staging requirement")
            receiver.downloadStagingForVerification = state
            await dav.prepareStreamedS3Copies()
        }
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let menu = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              menu.title == "Copy to Nextcloud Pane…", browser.validateMenuItem(menu),
              source.table.contextMenuProvider?()?.item(withTitle: menu.title) != nil else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: menu), "The Amazon S3 copy command did not dispatch")
        try await wait("Cancel Copy to Nextcloud") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "S3.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse a retired Nextcloud copy pane") { !source.isLoading && peer.activeID == local }
        let before = await heads.count
        let refused = await dav.putNames
        try require(before == 0 && refused.isEmpty, "Cancel or stale pane started an object read or mutation")
        peer.selectTab(receiverTab)
        try await wait("Restore the Nextcloud receiving pane") { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        let successName = streaming ? "Chunked.bin" : "S3.txt"
        let refusedChunks = ["start Stopped.bin", "part Stopped.bin", "part Stopped.bin", "part Stopped.bin"]
        if streaming {
            browser.operationNamePrompt = { _, _ in "Stopped.bin" }
            browser.copyToOtherPane(nil)
            try await wait("Hold the changed S3 object before publishing the Nextcloud copy") {
                !source.isLoading && !receiver.isLoading && receiver.hasCopyActivity
            }
            let events = await dav.chunkLog
            try require(events == refusedChunks && receiver.page?.items.isEmpty == true,
                "The changed object reached the final Nextcloud name")
            guard let receivingPage = receiver.page else { throw Failure.invalid }
            let pending = try await nextcloud.pendingFileCopies(in: receivingPage, history: history)
            guard let record = pending.first, pending.count == 1, record.displayName == "Stopped.bin" else { throw Failure.invalid }
            try require(try await nextcloud.checkFileCopy(record, in: receivingPage, history: history) == .nameVacant,
                "Nextcloud Activity could not check the unpublished name")
        }
        browser.operationNamePrompt = { _, _ in successName }
        browser.copyToOtherPane(nil)
        try await wait("Show the checked S3 copy in Nextcloud") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == [successName]
        }
        let headCount = await heads.count, readCount = await reads.count, writes = await dav.putNames, readback = await dav.bodyReads
        if streaming {
            let complete = ["start Chunked.bin", "part Chunked.bin", "part Chunked.bin", "part Chunked.bin", "publish Chunked.bin"]
            let events = await dav.chunkLog, copies = await dav.verifiedChunkedFiles
            let stage = state.appendingPathComponent("nextcloud-upload-staging", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: stage.path).sorted()
            try require(headCount == 10 && readCount == 2 && writes.isEmpty && readback == 1
                && events == refusedChunks + complete && copies == [successName]
                && names == [".record-lock", ".traverse-nextcloud-upload-v1"] && receiver.downloadProgress == nil,
                "The larger pane copy repeated a request, kept a stage or changed data")
        } else {
            try require(headCount == 4 && readCount == 1 && writes == [successName] && readback == 1,
                "The smaller copy did not settle one verified Nextcloud write")
        }
        try require(source.page?.id == start.id && source.page?.items.map(\.name) == ["Source.txt"]
            && receiver.actionStatus == "Copied from Amazon S3 to Nextcloud.",
            "The two panes did not settle one checked copy with an unchanged source")
    }

    static func verifyNextcloudAmazonS3PaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = Data("Checked copy from a generated Nextcloud server.\n".utf8)
        let dav = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents])
        let nextcloud = WebDAVSession(serverChanges: .readOnly, generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let page = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: page, in: browser),
            "Could not install the generated Nextcloud source")
        guard let source = browser.currentWebDAVTab else { throw Failure.invalid }

        let aws = GeneratedS3Upload(contents: contents)
        let session = S3BucketSession(generatedRequest: { try await aws.send($0, limit: $1) })
        let location = try S3BucketTarget(endpoint: "", bucket: "generated-traverse-bucket", prefix: "Reviewed/Nested +",
            region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let target = try await session.connect(to: location, using: key)
        workspace.activate(browser, focus: false)
        let fixture = root.appendingPathComponent("source", isDirectory: true)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Could not split an Amazon S3 pane")
        let peer = workspace.activeBrowser, local = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: target, in: peer),
            "Could not install the checked Amazon S3 receiver")
        guard let receiver = peer.currentS3BucketTab else { throw Failure.invalid }
        let receiverID = peer.activeID
        let state = root.appendingPathComponent("s3-pane-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        receiver.uploadHistoryForVerification = .init(stateDirectory: state)

        workspace.activate(browser, focus: false)
        source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              item.title == "Copy to Amazon S3 Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not cancel Copy to Amazon S3")
        try await wait("Cancel Copy to Amazon S3") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(local); return "Verified.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Retire the Amazon S3 pane visit") { !source.isLoading && peer.activeID == local }
        var requests = await aws.submitted
        let earlyReads = await dav.bodyReads
        try require(earlyReads == 0 && requests.isEmpty, "Cancel or a stale Amazon S3 receiver moved provider data")
        peer.selectTab(receiverID)
        try await wait("Reopen the Amazon S3 receiver") {
            receiver.page?.prefix == "Reviewed/Nested +/" && !receiver.isLoading
        }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { title, suggested in
            title == "Copy to Amazon S3" && suggested == "Source.txt" ? "Verified.txt" : nil
        }
        browser.copyToOtherPane(nil)
        try await wait("Show the receiving S3 progress") { source.isLoading && receiver.transferProgress?.total == 1 }
        await aws.release.release()
        try await wait("Show the checked Amazon S3 copy") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Verified.txt"]
        }
        requests = await aws.submitted
        let checkedReads = await dav.bodyReads
        try require(checkedReads == 1 && requests == ["Verified.txt"] && source.page?.id == page.id
            && source.page?.items.first?.name == "Source.txt" && receiver.notice == "Copied from Nextcloud to Amazon S3.",
            "The Nextcloud and Amazon S3 panes did not settle exactly one copy")
    }

    static func verifyLocalToNextcloudPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window,
              let source = browser.location.directoryURL else { throw Failure.invalid }
        let contents = Data("Checked local upload from another pane.\n".utf8)
        let names = ["Batch-A.txt", "Batch-B.txt"]
        let urls = names.map { source.appendingPathComponent($0) }
        let replacement = root.appendingPathComponent("replacement")
        try await Task.detached {
            for url in urls + [replacement] { try contents.write(to: url, options: .withoutOverwriting) }
        }.value
        browser.loadLocation()
        try await wait("List the original local files") {
            !browser.isLoading && urls.allSatisfy { browser.rowsByURL[$0] != nil }
        }
        let dav = GeneratedNextcloudFileCopies(contents: contents)
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let page = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(source)), "Could not open the receiving pane")
        let peer = workspace.activeBrowser, formerID = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: page, in: peer), "Could not open the checked Nextcloud destination")
        let receiverID = peer.activeID
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("local-pane-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        receiver.fileCopyHistoryForVerification = .init(stateDirectory: state)
        let prompt = peer.operationNamePrompt
        defer { peer.operationNamePrompt = prompt }
        workspace.activate(browser, focus: false)
        browser.renderFilePresentation(selection: Set(urls))
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
              let retired = CloudLocalPaneUpload.available(from: browser, in: window).first,
              let staleDestinationOffer = browser.captureLocalFilesForPaneCopy(upTo: 8) else { throw Failure.missingButton }
        peer.selectTab(formerID)
        try require(!retired.admit(staleDestinationOffer, from: browser, in: window),
            "A changed receiver visit still accepted the offered files")
        peer.selectTab(receiverID)
        try await wait("Restore the writable receiver") { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        peer.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "The native File menu did not dispatch the upload review")
        try await wait("Cancel the receiving pane's upload review") { workspace.activeBrowser === peer && !receiver.isLoading }
        let cancelledWrites = await dav.putNames
        try require(cancelledWrites.isEmpty, "Cancel sent an upload")

        workspace.activate(browser, focus: false)
        browser.renderFilePresentation(selection: [urls[0]])
        guard let old = browser.displayedEntries.first(where: { $0.url == urls[0] }), let modified = old.modifiedAt,
              let target = CloudLocalPaneUpload.available(from: browser, in: window).first else { throw Failure.invalid }
        let retained = root.appendingPathComponent("original")
        try FileManager.default.moveItem(at: urls[0], to: retained)
        try FileManager.default.moveItem(at: replacement, to: urls[0])
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: urls[0].path)
        // Keep the old row to exercise the worker even if the listing refreshes.
        let oldOffer = BrowserLocalCopyOffer(paneRows: [old], remainsCurrent: { true })
        var staleReviewShown = false
        peer.operationNamePrompt = { _, proposed in staleReviewShown = true; return proposed }
        try require(target.admit(oldOffer, from: browser, in: window), "Could not submit the generated stale-row control")
        try await wait("Refuse a different inode before review") { !receiver.isLoading }
        let staleWrites = await dav.putNames
        try require(!staleReviewShown && staleWrites.isEmpty, "A same-size and same-time replacement reached the receiving writer")

        workspace.activate(browser, focus: false)
        browser.loadLocation()
        try await wait("List the replacement as a new selection") {
            !browser.isLoading && browser.displayedEntries.first(where: { $0.url == urls[0] }).map {
                !$0.identifiesSameListedFile(as: old)
            } == true
        }
        browser.renderFilePresentation(selection: Set(urls))
        let clipboard = browser.transferPasteboard.changeCount
        peer.operationNamePrompt = { title, _ in title == "Upload Files" ? "Confirm" : nil }
        browser.copyToOtherPane(nil)
        try await wait("Verify the two local files in the receiving pane") {
            !receiver.isLoading && receiver.page?.items.map(\.name).sorted() == names
        }
        let writes = await dav.putNames, readback = await dav.bodyReads
        try require(writes == names && readback == 2 && browser.transferPasteboard.changeCount == clipboard
            && urls.allSatisfy { OperationAccessFixtureIO.readRegular($0, maximum: 512) == contents }
            && OperationAccessFixtureIO.readRegular(retained, maximum: 512) == contents,
            "The copy did not preserve the original files and clipboard or settle exactly once")
        peer.closeTab(id: receiverID)
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyNextcloudDropboxPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = Data("Checked data between two generated cloud panes.\n".utf8)
        let digest = SHA256.hash(data: Data(SHA256.hash(data: contents))).map { String(format: "%02x", $0) }.joined()
        let dav = GeneratedNextcloudFileCopies(contents: contents, initialFiles: ["Source.txt": contents])
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await dav.send($0, reading: $1, limit: $2) })
        let sourcePage = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: sourcePage, in: browser),
            "Could not open the checked Nextcloud source")
        guard let source = browser.currentWebDAVTab else { throw Failure.invalid }
        let sourceID = browser.activeID
        let original = """
            {"name":"Dropbox.txt","id":"id:generated-original","path_lower":"/dropbox.txt","size":\(contents.count),
             "rev":"0123456789abcdef","content_hash":"\(digest)"}
            """
        let copyName = "Nextcloud.txt"
        let copy = """
            {"name":"\(copyName)","id":"id:generated-copy","path_lower":"/nextcloud.txt","size":\(contents.count),
             "rev":"1123456789abcdef","content_hash":"\(digest)"}
            """
        func fileRow(_ body: String) -> String { "{\".tag\":\"file\"," + body.dropFirst() }
        let originalRow = fileRow(original), copyRow = fileRow(copy)
        let writes = GeneratedWebDAVFolderCreates(), reads = GeneratedProviderBodyReads(), sharing = GeneratedComparisonFence()
        let dropbox = DropboxSession(generatedRequest: { request, _ in
            switch request.url?.path {
            case "/oauth2/token":
                let token = #"{"access_token":"generated-dropbox-token","token_type":"bearer","expires_in":600,"scope":"account_info.read files.metadata.read files.content.read files.content.write","account_id":"dbid:receiver"}"#
                return (200, Data(token.utf8), nil)
            case "/2/users/get_current_account":
                return (200, Data(#"{"account_id":"dbid:receiver","disabled":false}"#.utf8), nil)
            case "/2/files/list_folder":
                let rows = await writes.contains(copyName) ? [originalRow, copyRow] : [originalRow]
                return (200, Data("{\"entries\":[\(rows.joined(separator: ","))],\"cursor\":\"end\",\"has_more\":false}".utf8), nil)
            case "/2/files/get_metadata":
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                else { throw DropboxFailure.changed }
                switch fields["path"] as? String {
                case "id:generated-original":
                    guard fields["include_has_explicit_shared_members"] as? Bool == true else { throw DropboxFailure.changed }
                    let members = await sharing.changed ? "true" : "false"
                    let response = "{\"has_explicit_shared_members\":\(members)," + originalRow.dropFirst()
                    return (200, Data(response.utf8), nil)
                case "id:generated-copy", "/" + copyName:
                    if await writes.contains(copyName) { return (200, Data(copyRow.utf8), nil) }
                    return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
                default: throw DropboxFailure.unexpectedReply
                }
            case "/2/files/upload":
                guard request.url?.host == "content.dropboxapi.com",
                      let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let fields = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any],
                      fields["path"] as? String == "/" + copyName, (fields["mode"] as? [String: String]) == [".tag": "add"],
                      fields["autorename"] as? Bool == false, fields["strict_conflict"] as? Bool == true,
                      fields["content_hash"] as? String == digest, request.httpBody == contents,
                      await writes.record(copyName) else { throw DropboxFailure.changed }
                return (200, Data(copy.utf8), nil)
            case "/2/files/download":
                guard request.url?.host == "content.dropboxapi.com",
                      let argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      try JSONDecoder().decode([String: String].self, from: Data(argument.utf8)) == ["path": "rev:0123456789abcdef"]
                else { throw DropboxFailure.changed }
                await reads.record()
                return (200, contents, original)
            default: throw DropboxFailure.unexpectedReply
            }
        })
        let authorization = try DropboxConsent.generated(allowingNewItems: true)
        let target = try await dropbox.connect(authorization.consent, callback: authorization.callback)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Could not open another cloud pane")
        let peer = workspace.activeBrowser, localID = peer.activeID
        peer.permitsBackgroundVerification = true
        try require(ApplicationDropbox.shared.installGenerated(dropbox, page: target, in: peer),
            "Could not install the Dropbox test receiver")
        guard let receiver = peer.currentDropboxTab else { throw Failure.invalid }
        let receiverID = peer.activeID
        let state = root.appendingPathComponent("nextcloud-dropbox-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.fileCopyHistoryForVerification = .init(stateDirectory: state)
        receiver.publicationHistoryForVerification = .init(stateDirectory: state)

        workspace.activate(browser, focus: false)
        source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let action = #selector(BrowserViewController.copyToOtherPane(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: fileMenu), browser.validateMenuItem(item),
              item.title == "Copy to Dropbox Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
        else { throw Failure.missingButton }
        let originalPrompt = browser.operationNamePrompt, originalPeerPrompt = peer.operationNamePrompt
        defer { browser.operationNamePrompt = originalPrompt; peer.operationNamePrompt = originalPeerPrompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not dispatch Copy to Dropbox")
        try await wait("Cancel Copy to Dropbox") { !source.isLoading }
        browser.operationNamePrompt = { _, _ in peer.selectTab(localID); return copyName }
        browser.copyToOtherPane(nil)
        try await wait("Retire the Dropbox receiving visit") { !source.isLoading && peer.activeID == localID }
        let cancelled = await dav.bodyReads, premature = await writes.names
        try require(cancelled == 0 && premature.isEmpty, "Cancel or a stale Dropbox pane moved provider data")
        peer.selectTab(receiverID)
        try await wait("Restore Dropbox receiver") { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, _ in copyName }
        browser.copyToOtherPane(nil)
        try await wait("Show the new Dropbox copy") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.contains { $0.name == copyName } == true
        }
        let received = await writes.names, davReads = await dav.bodyReads
        try require(received == [copyName] && davReads == 1 && receiver.actionStatus == "Copied from Nextcloud."
            && source.page?.id == sourcePage.id, "The checked Dropbox receiver did not settle the exact new data")

        workspace.activate(peer, focus: false)
        guard let index = receiver.page?.items.firstIndex(where: { $0.name == "Dropbox.txt" }) else { throw Failure.invalid }
        receiver.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        let reverseMenu = BrowserMenus.menu(.file, target: peer)
        guard let reverse = BrowserMenus.commandItem(action, in: reverseMenu), peer.validateMenuItem(reverse),
              reverse.title == "Copy to Nextcloud Pane…", receiver.table.contextMenuProvider?()?.item(withTitle: reverse.title) != nil
        else { throw Failure.missingButton }
        await sharing.arm()
        await sharing.readOtherSide()
        peer.operationNamePrompt = { _, _ in "FromDropbox.txt" }
        try require(NSApp.sendAction(action, to: peer, from: reverse), "Could not dispatch Copy to Nextcloud")
        try await wait("Refuse a newly shared Dropbox source") { !source.isLoading && !receiver.isLoading }
        let refused = await reads.count, unchanged = await dav.putNames
        try require(refused == 0 && unchanged.isEmpty, "A newly shared source reached a body read or conditional upload")
        await sharing.reset()
        let dropboxPage = receiver.page?.id
        peer.copyToOtherPane(nil)
        try await wait("Show the checked Nextcloud copy") {
            !source.isLoading && !receiver.isLoading && source.page?.items.map(\.name).sorted() == ["FromDropbox.txt", "Source.txt"]
        }
        let returned = await reads.count, uploads = await dav.putNames, verified = await dav.bodyReads
        try require(returned == 1 && uploads == ["FromDropbox.txt"] && verified == 2
            && source.actionStatus == "Copied from Dropbox to Nextcloud." && receiver.page?.id == dropboxPage,
            "The reverse copy did not retain the exact Dropbox selection and verify the new file")
        peer.closeTab(id: receiverID)
        browser.closeTab(id: sourceID)
        await ApplicationDropbox.shared.closeAndDrain()
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    private static func generatedDrivePaneCopyBytes(exportingOffice: Bool) throws -> Data {
        if exportingOffice {
            // Stored ZIP with [Content_Types].xml, _rels/.rels and word/document.xml fixture payloads.
            guard let bytes = Data(base64Encoded: """
            UEsDBBQAAAAAAAAAIQB1HysMDAAAAAwAAAATAAAAW0NvbnRlbnRfVHlwZXNdLnhtbDxnZW5lcmF0
            ZWQvPlBLAwQUAAAAAAAAACEAdR8rDAwAAAAMAAAACwAAAF9yZWxzLy5yZWxzPGdlbmVyYXRlZC8+
            UEsDBBQAAAAAAAAAIQB1HysMDAAAAAwAAAARAAAAd29yZC9kb2N1bWVudC54bWw8Z2VuZXJhdGVk
            Lz5QSwECFAMUAAAAAAAAACEAdR8rDAwAAAAMAAAAEwAAAAAAAAAAAAAAgAEAAAAAW0NvbnRlbnRf
            VHlwZXNdLnhtbFBLAQIUAxQAAAAAAAAAIQB1HysMDAAAAAwAAAALAAAAAAAAAAAAAACAAT0AAABf
            cmVscy8ucmVsc1BLAQIUAxQAAAAAAAAAIQB1HysMDAAAAAwAAAARAAAAAAAAAAAAAACAAXIAAAB3
            b3JkL2RvY3VtZW50LnhtbFBLBQYAAAAAAwADALkAAACtAAAAAAA=
            """, options: .ignoreUnknownCharacters) else { throw Failure.invalid }
            return bytes
        }
        return Data("Generated cross-provider copy.\n".utf8)
    }

    private static func generatedDrivePaneCopySource(_ content: Data, exportingOffice: Bool) async throws
        -> (GoogleDriveSession, GoogleDriveFolderLocation, DriveVersionRetentionFixture, GeneratedProviderBodyReads) {
        let sourceWire = DriveVersionRetentionFixture(currentBytes: content, reportsWorkspaceDocument: exportingOffice)
        let reads = GeneratedProviderBodyReads()
        let sourceSession = GoogleDriveSession(generatedTransport: { request, limit in
            if let url = request.url, url.path == "/drive/v3/files/retention_fixture/export" {
                let mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
                guard exportingOffice, request.httpMethod == "GET", limit == 4 << 20,
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [.init(name: "mimeType", value: mime)]
                else { throw GoogleDriveFailure.changed }
                await reads.record()
                return content
            }
            if request.url?.query == "alt=media" {
                guard request.url?.path == "/drive/v3/files/retention_fixture", request.httpMethod == "GET",
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated", limit == content.count
                else { throw GoogleDriveFailure.changed }
                await reads.record()
                return content
            }
            return try await sourceWire.send(request, limit: limit)
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await sourceSession.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await sourceSession.beginBrowser(from: account)
        return (sourceSession, location, sourceWire, reads)
    }

    static func verifyPCloudNextcloudPaneCopy(in browser: BrowserViewController, root: URL) async throws {
        let wire = GeneratedPCloudPaneSource()
        let pcloud = try PCloudRESTSession(region: .europe, oauthUserID: 7, accessToken: GeneratedPCloudPaneSource.token,
            generatedRequest: { try await wire.send($0, limit: $1) })
        let page = try await pcloud.openRoot()
        let source = PCloudAPITabController(session: pcloud, root: page, savedShortcut: nil)
        guard let workspace = browser.workspace, browser.installPCloudAPITab(source, nickname: "Generated pCloud"),
              let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let sourceTab = browser.activeID
        let occupied = "Occupied.bin", targetName = "pCloud Copy.bin"
        let occupant = Data([13, 21])
        let targetWire = GeneratedNextcloudFileCopies(contents: GeneratedPCloudPaneSource.bytes, initialFiles: [occupied: occupant])
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges,
            generatedRequest: { try await targetWire.send($0, reading: $1, limit: $2) })
        let target = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
            "Open a second pane for the scoped destination")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: target, in: peer), "Open the checked Nextcloud pane")
        let targetTab = peer.activeID
        guard let receiver = peer.currentWebDAVTab else { throw Failure.invalid }
        let storage = root.appendingPathComponent("pcloud-nextcloud-copy", isDirectory: true)
        try await PrivateStateDirectory(directory: storage).prepare()
        let history = WebDAVFileCopyHistory(stateDirectory: storage)
        receiver.fileCopyHistoryForVerification = history
        let previous = browser.operationNamePrompt
        defer {
            browser.operationNamePrompt = previous
            peer.closeTab(id: targetTab)
            browser.closeTab(id: sourceTab)
        }
        workspace.activate(browser, focus: false)
        window.makeKey()
        source.listing.selectSourceIndex(0)
        let action = #selector(BrowserViewController.copyPCloudToNextcloudPane(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), source.table.contextMenuProvider?()?.item(withTitle: command.title) != nil
        else { throw Failure.missingButton }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Offer the pCloud Copy review")
        try await wait("Cancel the pCloud copy") { source.canCopyToNextcloudPane }
        let cancelled = await (wire.checksumReads, wire.bodyReads, targetWire.putNames)
        try require(cancelled.0 == 0 && cancelled.1 == 0 && cancelled.2.isEmpty, "Cancel started a provider transfer")
        browser.operationNamePrompt = { _, _ in occupied }
        try require(NSApp.sendAction(action, to: browser, from: command), "Check the occupied Nextcloud name")
        try await wait("Refuse the pCloud copy to an occupied name") { source.canCopyToNextcloudPane && !receiver.isLoading }
        let refused = await (wire.bodyReads, targetWire.putNames, targetWire.fileContents(occupied))
        try require(refused.0 == 0 && refused.1.isEmpty && refused.2 == occupant, "The refusal read the body or altered the occupant")
        browser.operationNamePrompt = { _, _ in targetName }
        try require(NSApp.sendAction(action, to: browser, from: command), "Create one checked Nextcloud file")
        try await wait("Settle the checked Nextcloud copy") {
            source.canCopyToNextcloudPane && !receiver.isLoading
        }
        try require(receiver.page?.items.contains { $0.name == targetName } == true,
            "Nextcloud did not list the checked copy: \(source.notice ?? "no result")")
        guard let refreshed = receiver.page else { throw Failure.invalid }
        let copyRecords = try await nextcloud.pendingFileCopies(in: refreshed, history: history)
        let verified = await (wire.bodyReads, targetWire.putNames, targetWire.bodyReads, targetWire.fileContents(targetName))
        try require(verified.0 == 1 && verified.1 == [targetName] && verified.2 == 1 && verified.3 == GeneratedPCloudPaneSource.bytes
            && copyRecords.isEmpty && source.page?.items.map(\.name) == ["Original.bin"],
            "The receiver did not settle one verified copy while retaining the source")
        await source.disconnect(refreshingCloudLocations: false)
        await nextcloud.disconnect()
    }

    private actor GeneratedPCloudPaneSource {
        static let bytes = Data([0, 255, 2, 3])
        static let token = "generated-pcloud-pane-copy-token"
        private(set) var bodyReads = 0
        private(set) var checksumReads = 0
        private let file = #"{"fileid":51,"id":"f51","parentfolderid":0,"name":"Original.bin","isfolder":false,"ismine":true,"isshared":false,"size":4,"hash":12345,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data) {
            guard request.httpMethod == "GET", let url = request.url, url.scheme == "https", request.httpBody == nil
            else { throw PCloudRESTFailure.changed }
            if url.host == "c63.pcloud.com" {
                guard url.path == "/fixture/pane-copy", limit == Self.bytes.count,
                      request.value(forHTTPHeaderField: "Authorization") == nil else { throw PCloudRESTFailure.changed }
                bodyReads += 1
                return (200, Self.bytes)
            }
            guard url.host == "eapi.pcloud.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token
            else { throw PCloudRESTFailure.changed }
            let reply: String
            switch url.path {
            case "/userinfo":
                reply = #"{"result":0,"userid":7}"#
            case "/listfolder":
                reply = #"{"result":0,"metadata":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000","contents":[\#(file)]}}"#
            case "/checksumfile":
                guard url.query == "fileid=51" else { throw PCloudRESTFailure.changed }
                checksumReads += 1
                let sha1 = Insecure.SHA1.hash(data: Self.bytes).map { String(format: "%02x", $0) }.joined()
                let digest = SHA256.hash(data: Self.bytes).map { String(format: "%02x", $0) }.joined()
                reply = #"{"result":0,"metadata":\#(file),"sha1":"\#(sha1)","sha256":"\#(digest)"}"#
            case "/getfilelink":
                guard url.query == "fileid=51&forcedownload=1&skipfilename=1" else { throw PCloudRESTFailure.changed }
                reply = #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/fixture/pane-copy","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#
            default: throw PCloudRESTFailure.changed
            }
            return (200, Data(reply.utf8))
        }
    }

    static func verifyDriveNextcloudPaneCopy(in browser: BrowserViewController, root: URL,
                                                     exportingOffice: Bool) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let content = try generatedDrivePaneCopyBytes(exportingOffice: exportingOffice)
        let (sourceSession, location, sourceWire, reads) = try await generatedDrivePaneCopySource(content, exportingOffice: exportingOffice)
        let copyName = exportingOffice ? "Drive Copy.docx" : "Drive Copy.txt"
        let occupied = exportingOffice ? "Occupied.docx" : "Occupied.txt"
        let occupant = Data("Generated Nextcloud occupant.\n".utf8)
        let wire = GeneratedNextcloudFileCopies(contents: content, initialFiles: [occupied: occupant])
        let nextcloud = WebDAVSession(serverChanges: .previewCheckedChanges, generatedRequest: {
            try await wire.send($0, reading: $1, limit: $2)
        })
        let target = try await nextcloud.connect(to: WebDAVServer(address: "https://nextcloud-copy.example.test")) { _ in true }
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: sourceSession, in: browser) {
            try await wait("Show the checked Google Drive row") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let source = browser.currentGoogleDriveTab, let sourcePage = source.page else { throw Failure.invalid }
            workspace.activate(browser, focus: false)
            let fixture = root.appendingPathComponent("source", isDirectory: true)
            try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Could not split a Nextcloud pane")
            let peer = workspace.activeBrowser, local = peer.activeID
            peer.permitsBackgroundVerification = true
            try require(ApplicationWebDAV.shared.installGenerated(nextcloud, page: target, in: peer),
                "Could not install the Nextcloud receiving pane")
            guard let receiver = peer.currentWebDAVTab, let listing = receiver.table.dataSource else { throw Failure.invalid }
            let receiverTab = peer.activeID
            let state = root.appendingPathComponent("drive-nextcloud-copy", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            receiver.fileCopyHistoryForVerification = .init(stateDirectory: state)
            let priorPrompt = browser.operationNamePrompt
            defer {
                browser.operationNamePrompt = priorPrompt
                peer.closeTab(id: receiverTab)
            }
            workspace.activate(browser, focus: false)
            source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let title = exportingOffice ? "Export Word Copy to Nextcloud Pane…" : "Copy to Nextcloud Pane…"
            guard let rowItem = source.table.contextMenuProvider?()?.item(withTitle: title),
                  rowItem.isEnabled, let action = rowItem.action else { throw Failure.missingButton }
            if !exportingOffice {
                let fileMenu = BrowserMenus.menu(.file, target: browser)
                guard let copy = BrowserMenus.commandItem(#selector(BrowserViewController.copyToOtherPane(_:)), in: fileMenu),
                      browser.validateMenuItem(copy), copy.title == title else { throw Failure.missingButton }
            }
            browser.operationNamePrompt = { _, _ in nil }
            try require(NSApp.sendAction(action, to: rowItem.target, from: rowItem), "Could not show the copy review")
            try await wait("Cancel the copy review") { !source.checking }
            browser.operationNamePrompt = { _, _ in occupied }
            try require(NSApp.sendAction(action, to: rowItem.target, from: rowItem), "Could not check the occupied destination")
            try await wait("Keep the Nextcloud occupant") { !source.checking && !receiver.isLoading }
            let preflight = await (reads.count, wire.putNames, wire.fileContents(occupied))
            try require(preflight.0 == 0 && preflight.1.isEmpty && preflight.2 == occupant,
                "Cancel or a destination conflict read the source body or changed the destination")
            if exportingOffice {
                try require(source.tableView(source.table, pasteboardWriterForRow: 0) == nil,
                    "The Office export appeared as a stored-file drag")
                browser.operationNamePrompt = { _, _ in "Wrong Format.txt" }
                try require(NSApp.sendAction(action, to: rowItem.target, from: rowItem), "Could not check the Office extension")
                try await wait("Refuse the wrong Office extension") { !source.checking && !receiver.isLoading }
                let wrongName = await (reads.count, wire.putNames)
                try require(wrongName.0 == 0 && wrongName.1.isEmpty, "A wrong Office extension reached the transfer")
                browser.operationNamePrompt = { _, _ in copyName }
                try require(NSApp.sendAction(action, to: rowItem.target, from: rowItem), "Could not submit the reviewed export")
            } else {
                let board = NSPasteboard(name: .init("org.traverse.check.drive-nextcloud.\(UUID().uuidString)"))
                let sequence = 43
                defer {
                    RemoteDownloadDrag.end(table: source.table, sequence: sequence)
                    board.releaseGlobally()
                }
                guard let marker = source.tableView(source.table, pasteboardWriterForRow: 0) else { throw Failure.invalid }
                try require(board.writeObjects([marker]) && source.beginDownloadDragForVerification(board: board, sequence: sequence),
                    "Could not establish the checked Drive drag")
                let drag = FixtureDraggingInfo(board: board, source: source.table, sequence: sequence, allowed: .copy)
                try require(listing.tableView?(receiver.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .copy,
                    "The Nextcloud pane did not accept the checked Drive file")
                peer.selectTab(local)
                try require(listing.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) != true,
                    "The old receiving visit accepted a drop")
                peer.selectTab(receiverTab)
                try await wait("Restore the Nextcloud receiving pane") { peer.currentWebDAVTab === receiver && !receiver.isLoading }
                workspace.activate(browser, focus: false)
                browser.operationNamePrompt = { _, _ in copyName }
                try require(listing.tableView?(receiver.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .copy
                    && listing.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) == true
                    && listing.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) != true,
                    "The fresh receiving visit did not accept the drag exactly once")
            }
            try await wait("Settle the Nextcloud copy") { !source.checking && !receiver.isLoading }
            let settled = await (reads.count, wire.putNames, wire.bodyReads, wire.fileContents(copyName), sourceWire.writes)
            try require(Set(receiver.page?.items.map(\.name) ?? []) == [copyName, occupied],
                "The receiving listing did not show the verified Nextcloud copy: \(receiver.actionStatus ?? "no status") "
                    + "(source reads \(settled.0), PUTs \(settled.1.count), readbacks \(settled.2))")
            try require(settled.0 == 1 && settled.1 == [copyName] && settled.2 == 1 && settled.3 == content
                && settled.4.isEmpty && source.page?.id == sourcePage.id, "The checked copy did not preserve the original or verify exactly once")
        }
        await ApplicationWebDAV.shared.closeAndDrain()
    }

    static func verifyDriveDropboxPaneCopy(in browser: BrowserViewController, root: URL, exportingOffice: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let content = try generatedDrivePaneCopyBytes(exportingOffice: exportingOffice)
        let copyName = exportingOffice ? "Drive Copy.docx" : "Drive Copy.txt"
        let (sourceSession, location, sourceWire, reads) = try await generatedDrivePaneCopySource(content, exportingOffice: exportingOffice)

        let outputHash = SHA256.hash(data: Data(SHA256.hash(data: content))).map { String(format: "%02x", $0) }.joined()
        let result = """
            {"id":"id:drive-copy","name":"\(copyName)","path_lower":"/\(copyName.lowercased())","size":\(content.count),
             "rev":"0123456789abcdef","content_hash":"\(outputHash)"}
            """
        let row = "{\".tag\":\"file\"," + result.dropFirst()
        let writes = GeneratedWebDAVFolderCreates()
        let destination = DropboxSession(generatedRequest: { request, _ in
            switch request.url?.path {
            case "/oauth2/token":
                return (200, Data(#"{"access_token":"generated","token_type":"bearer","expires_in":600,"scope":"account_info.read files.metadata.read files.content.read files.content.write","account_id":"dbid:drive-copy"}"#.utf8), nil)
            case "/2/users/get_current_account":
                return (200, Data(#"{"account_id":"dbid:drive-copy","disabled":false}"#.utf8), nil)
            case "/2/files/list_folder":
                let rows = await writes.contains(copyName) ? row : ""
                return (200, Data("{\"entries\":[\(rows)],\"cursor\":\"end\",\"has_more\":false}".utf8), nil)
            case "/2/files/get_metadata":
                guard let body = request.httpBody, let fields = try? JSONDecoder().decode([String: String].self, from: body),
                      fields["path"] == "/" + copyName || fields["path"] == "id:drive-copy"
                else { throw DropboxFailure.unexpectedReply }
                if await writes.contains(copyName) { return (200, Data(row.utf8), nil) }
                guard fields["path"] == "/" + copyName else { throw DropboxFailure.unexpectedReply }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            case "/2/files/upload":
                guard request.url?.host == "content.dropboxapi.com",
                      let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let fields = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any],
                      fields["path"] as? String == "/" + copyName, (fields["mode"] as? [String: String]) == [".tag": "add"],
                      fields["autorename"] as? Bool == false, fields["strict_conflict"] as? Bool == true,
                      fields["content_hash"] as? String == outputHash, request.httpBody == content,
                      await writes.record(copyName) else { throw DropboxFailure.changed }
                return (200, Data(result.utf8), nil)
            default: throw DropboxFailure.unexpectedReply
            }
        })
        let dropbox = try DropboxConsent.generated(allowingNewItems: true)
        let receiving = try await destination.connect(dropbox.consent, callback: dropbox.callback)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: sourceSession, in: browser) {
            try await wait("Show the checked Drive source") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let source = browser.currentGoogleDriveTab, let sourcePage = source.page else { throw Failure.invalid }
            workspace.activate(browser, focus: false)
            try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source", isDirectory: true))),
                "Could not create the receiving Dropbox pane")
            let peer = workspace.activeBrowser, localTab = peer.activeID
            peer.permitsBackgroundVerification = true
            try require(ApplicationDropbox.shared.installGenerated(destination, page: receiving, in: peer),
                "Could not show the generated Dropbox pane")
            guard let receiver = peer.currentDropboxTab, let dataSource = receiver.table.dataSource else { throw Failure.invalid }
            let receiverTab = peer.activeID
            let state = root.appendingPathComponent("drive-dropbox-copy-state", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            receiver.publicationHistoryForVerification = .init(stateDirectory: state)
            let oldPrompt = browser.operationNamePrompt
            defer {
                browser.operationNamePrompt = oldPrompt
                peer.closeTab(id: receiverTab)
            }
            workspace.activate(browser, focus: false)
            source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            if exportingOffice {
                let title = "Export Word Copy to Dropbox Pane…"
                guard let item = source.table.contextMenuProvider?()?.item(withTitle: title), let action = item.action else {
                    throw Failure.missingButton
                }
                try require(item.isEnabled && source.tableView(source.table, pasteboardWriterForRow: 0) == nil,
                    "The Office export menu or its copy-only boundary is missing")
                browser.operationNamePrompt = { _, _ in nil }
                try require(NSApp.sendAction(action, to: item.target, from: item), "Could not open the Office export review")
                try await wait("Cancel the Office export review") { !source.checking }
                let cancelled = await (reads.count, writes.names)
                try require(cancelled.0 == 0 && cancelled.1.isEmpty, "Cancel fetched or wrote an Office copy")

                browser.operationNamePrompt = { _, _ in copyName }
                try require(NSApp.sendAction(action, to: item.target, from: item), "Could not export the Office copy")
                try await wait("Verify the Office copy in Dropbox") {
                    receiver.page?.items.map(\.name) == [copyName] && !receiver.isLoading && !source.checking
                }
                let submitted = await (reads.count, writes.names, sourceWire.writes)
                try require(submitted.0 == 1 && submitted.1 == [copyName] && submitted.2.isEmpty
                    && source.page?.id == sourcePage.id, "The confirmed export did not preserve the original and verified copy")
                return
            }
            let action = #selector(BrowserViewController.copyToOtherPane(_:))
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
                  item.title == "Copy to Dropbox Pane…", source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
            else { throw Failure.missingButton }
            browser.operationNamePrompt = { _, _ in nil }
            try require(NSApp.sendAction(action, to: browser, from: item), "Could not open Copy to Dropbox")
            try await wait("Dismiss the Copy review") { !source.checking }
            let cancelled = await (reads.count, writes.names)
            try require(cancelled.0 == 0 && cancelled.1.isEmpty, "Cancel read or wrote a provider body")

            let board = NSPasteboard(name: .init("org.traverse.check.drive-dropbox.\(UUID().uuidString)"))
            let sequence = 21
            defer {
                RemoteDownloadDrag.end(table: source.table, sequence: sequence)
                board.releaseGlobally()
            }
            guard let marker = source.tableView(source.table, pasteboardWriterForRow: 0) else { throw Failure.invalid }
            try require(board.writeObjects([marker]) && source.beginDownloadDragForVerification(board: board, sequence: sequence),
                "Could not establish the generated Drive drag")
            let drag = FixtureDraggingInfo(board: board, source: source.table, sequence: sequence, allowed: .copy)
            let accepted = dataSource.tableView?(receiver.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on)
            try require(accepted == .copy, "The visible Dropbox pane refused the checked Drive drop")
            peer.selectTab(localTab)
            try require(dataSource.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) != true,
                "A drop was accepted after the receiving visit changed")
            peer.selectTab(receiverTab)
            try await wait("Restore the Dropbox pane") { peer.currentDropboxTab === receiver && !receiver.isLoading }
            workspace.activate(browser, focus: false)
            browser.operationNamePrompt = { _, _ in copyName }
            let restored = dataSource.tableView?(receiver.table, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on)
            try require(restored == .copy
                && dataSource.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) == true
                && dataSource.tableView?(receiver.table, acceptDrop: drag, row: -1, dropOperation: .on) != true,
                "The generated Drive drop was refused or admitted twice")
            try await wait("Check the uploaded Dropbox file") {
                receiver.page?.items.map(\.name) == [copyName] && !receiver.isLoading && !source.checking
            }
            let submitted = await (reads.count, writes.names, sourceWire.writes)
            try require(submitted.0 == 1 && submitted.1 == [copyName] && submitted.2.isEmpty
                && source.page?.id == sourcePage.id, "The transfer did not preserve the exact original and checked copy")
        }
        await ApplicationDropbox.shared.closeAndDrain()
    }

    static func verifyDropboxOneDrivePaneCopy(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let contents = Data("Generated OneDrive note\n".utf8)
        let hash = SHA256.hash(data: Data(SHA256.hash(data: contents))).map { String(format: "%02x", $0) }.joined()
        let dropboxFile = """
            {"name":"Source.txt","id":"id:pane-copy","path_lower":"/source.txt","size":\(contents.count),
             "rev":"0123456789abcdef","content_hash":"\(hash)"}
            """
        let row = "{\".tag\":\"file\"," + dropboxFile.dropFirst()
        let reads = GeneratedProviderBodyReads()
        let comparisonFence = GeneratedComparisonFence()
        let returnWrites = GeneratedWebDAVFolderCreates()
        let checkedName = "Round Trip.txt"
        let returnedFile = """
            {"name":"\(checkedName)","id":"id:one-drive-return","path_lower":"/round trip.txt","size":\(contents.count),
             "rev":"1123456789abcdef","content_hash":"\(hash)"}
            """
        let returnedRow = "{\".tag\":\"file\"," + returnedFile.dropFirst()
        let dropbox = DropboxSession(generatedRequest: { request, _ in
            switch request.url?.path {
            case "/oauth2/token":
                let token = #"{"access_token":"generated-dropbox-token","token_type":"bearer","expires_in":600,"scope":"account_info.read files.metadata.read files.content.read files.content.write","account_id":"dbid:source"}"#
                return (200, Data(token.utf8), nil)
            case "/2/users/get_current_account":
                return (200, Data(#"{"account_id":"dbid:source","disabled":false}"#.utf8), nil)
            case "/2/files/list_folder":
                let items = await returnWrites.contains(checkedName) ? [row, returnedRow] : [row]
                return (200, Data("{\"entries\":[\(items.joined(separator: ","))],\"cursor\":\"end\",\"has_more\":false}".utf8), nil)
            case "/2/files/get_metadata":
                guard let body = request.httpBody, let fields = try? JSONDecoder().decode([String: String].self, from: body)
                else { throw DropboxFailure.unexpectedReply }
                switch fields["path"] {
                case "id:pane-copy":
                    let current = await comparisonFence.changed ? row.replacingOccurrences(of: "0123456789abcdef", with: "2123456789abcdef") : row
                    return (200, Data(current.utf8), nil)
                case "id:one-drive-return": return (200, Data(returnedRow.utf8), nil)
                case "/" + checkedName:
                    return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
                default: throw DropboxFailure.unexpectedReply
                }
            case "/2/files/upload":
                guard let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let fields = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any],
                      fields["path"] as? String == "/" + checkedName,
                      (fields["mode"] as? [String: String]) == [".tag": "add"],
                      fields["content_hash"] as? String == hash, fields["strict_conflict"] as? Bool == true,
                      request.httpBody == contents, await returnWrites.record(checkedName) else { throw DropboxFailure.changed }
                return (200, Data(returnedFile.utf8), nil)
            case "/2/files/download":
                guard request.url?.host == "content.dropboxapi.com" else { throw DropboxFailure.changed }
                await reads.record()
                return (200, contents, dropboxFile)
            default: throw DropboxFailure.unexpectedReply
            }
        })
        let dropboxConsent = try DropboxConsent.generated(allowingNewItems: true)
        let sourcePage = try await dropbox.connect(dropboxConsent.consent, callback: dropboxConsent.callback)
        let sourceLocal = browser.activeID
        try require(ApplicationDropbox.shared.installGenerated(dropbox, page: sourcePage, in: browser),
            "Could not open the checked Dropbox tab")
        guard let source = browser.currentDropboxTab else { throw Failure.invalid }
        let writes = GeneratedWebDAVFolderCreates()
        let mediaReads = GeneratedProviderBodyReads()
        let oneDrive = oneDrivePaneCopyReceiver(contents: contents, writes: writes, mediaReads: mediaReads) {
            await comparisonFence.readOtherSide()
        }
        let oneDriveConsent = try OneDriveConsent.generated(allowingChanges: true)
        let target = try await oneDrive.connect(oneDriveConsent.consent, callback: oneDriveConsent.callback)
        let fixture = root.appendingPathComponent("source", isDirectory: true)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Could not create the receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        let peerLocal = peer.activeID
        try require(ApplicationOneDrive.shared.installGenerated(oneDrive, page: target, in: peer), "Could not open the checked OneDrive tab")
        guard let receiver = peer.currentOneDriveTab else { throw Failure.invalid }
        let receiverID = peer.activeID
        let state = root.appendingPathComponent("pane-copy-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        source.publicationHistoryForVerification = .init(stateDirectory: state)
        receiver.publicationHistoryForVerification = .init(stateDirectory: state)
        workspace.activate(browser, focus: false)
        source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let selector = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(selector, in: menu),
              browser.validateMenuItem(item), item.title == "Copy to OneDrive Pane…",
              source.table.contextMenuProvider?()?.item(withTitle: item.title) != nil else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        let previousPeer = peer.operationNamePrompt
        defer { browser.operationNamePrompt = previous; peer.operationNamePrompt = previousPeer }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(selector, to: browser, from: item), "The native File menu did not open the copy review")
        try await wait("Cancel a cross-cloud Copy") { !source.isLoading }
        let cancelledReads = await reads.count, cancelledWrites = await writes.names
        try require(cancelledReads == 0 && cancelledWrites.isEmpty, "Cancelling a cross-cloud Copy moved provider data")
        browser.operationNamePrompt = { _, _ in peer.selectTab(peerLocal); return "Copy.txt" }
        browser.copyToOtherPane(nil)
        try await wait("Refuse the retired receiving pane visit") { peer.activeID == peerLocal && !source.isLoading }
        let staleReads = await reads.count, staleWrites = await writes.names
        try require(staleReads == 0 && staleWrites.isEmpty, "A stale receiver opened one of the provider bodies")
        peer.selectTab(receiverID)
        try await wait { receiver.page?.folder.isRoot == true && !receiver.isLoading }
        workspace.activate(browser, focus: false)
        browser.operationNamePrompt = { _, _ in "Copy.txt" }
        browser.copyToOtherPane(nil)
        try await wait("One copy in the checked receiver") {
            !source.isLoading && !receiver.isLoading && receiver.page?.items.map(\.name) == ["Copy.txt"]
        }
        let finalReads = await reads.count, finalWrites = await writes.names
        try require(finalReads == 1 && finalWrites == ["Copy.txt"],
            "The native cross-cloud Copy did not send exactly one generated file")
        try require(source.page?.id == sourcePage.id && source.page?.items.first?.name == "Source.txt"
            && source.actionStatus == "Copied to OneDrive.", "The original Dropbox page or copy feedback changed unexpectedly")
        receiver.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try await verifyCloudPaneTextComparison(in: browser, peer: peer, contents: contents, fence: comparisonFence)
        let comparedReads = await reads.count, unsentCopies = await writes.names
        try require(comparedReads == 3 && unsentCopies == ["Copy.txt"], "Cloud text comparison submitted a writer or skipped its checked reads")
        let oneDrivePage = receiver.page?.id
        let beforeReturn = await mediaReads.count
        workspace.activate(peer, focus: false)
        receiver.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let reverseMenu = BrowserMenus.menu(.file, target: peer)
        guard let reverse = BrowserMenus.commandItem(selector, in: reverseMenu), peer.validateMenuItem(reverse),
              reverse.title == "Copy to Dropbox Pane…", receiver.table.contextMenuProvider?()?.item(withTitle: reverse.title) != nil
        else { throw Failure.missingButton }
        peer.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(selector, to: peer, from: reverse), "The File menu did not dispatch the reverse copy review")
        try await wait("Cancel the copy to Dropbox") { !receiver.isLoading }
        let cancelledMediaReads = await mediaReads.count, cancelledReturnWrites = await returnWrites.names
        try require(cancelledMediaReads == beforeReturn && cancelledReturnWrites.isEmpty,
            "Cancelling the copy to Dropbox read the source or submitted a write")
        peer.operationNamePrompt = { _, _ in checkedName }
        peer.copyToOtherPane(nil)
        try await wait("Checked copy from OneDrive") {
            !receiver.isLoading && !source.isLoading && source.page?.items.contains(where: { $0.name == checkedName }) == true
        }
        let finalMediaReads = await mediaReads.count, finalReturnWrites = await returnWrites.names
        try require(finalMediaReads == beforeReturn + 1 && finalReturnWrites == [checkedName]
            && receiver.page?.id == oneDrivePage && receiver.notice == "Copied to Dropbox."
            && source.actionStatus == "Copied from OneDrive.",
            "Copy to Dropbox did not preserve the source, submit one verified copy or update both panes")
        peer.closeTab(id: receiverID)
        browser.closeTab(id: browser.activeID)
        workspace.activate(peer, focus: false)
        _ = workspace.closeActivePane()
        browser.selectTab(sourceLocal)
        await ApplicationDropbox.shared.closeAndDrain()
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    private static func verifyCloudPaneTextComparison(in browser: BrowserViewController, peer: BrowserViewController,
                                                       contents: Data, fence: GeneratedComparisonFence) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        browser.focusBrowserContent()
        let selector = #selector(BrowserViewController.compareTextFiles(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(selector, in: menu) else { throw Failure.missingButton }
        try require(item.title == "Compare Text with Other Pane…" && browser.validateMenuItem(item)
            && NSApp.sendAction(selector, to: browser, from: item), "Native text comparison did not admit the two selected cloud files")
        try await wait("Compare checked Dropbox and OneDrive text") { workspace.textComparisonWindow?.planForVerification != nil }
        guard let first = workspace.textComparisonWindow, let plan = first.planForVerification else { throw Failure.invalid }
        try require(plan.before.encoded == contents && plan.current.encoded == contents && first.labels.source == "Dropbox and OneDrive"
            && plan.sourceEditors.before == nil && plan.sourceEditors.current == nil,
            "The comparison did not capture both checked provider revisions")
        await first.closeAndDrain()
        await fence.arm()
        try require(browser.compareSelectedText(with: peer), "The paired cloud comparison could not be restarted")
        try await wait("Refuse a changed Dropbox original after reading OneDrive") {
            guard let next = workspace.textComparisonWindow else { return false }
            return next !== first && !next.hasWorkForVerification
        }
        guard let second = workspace.textComparisonWindow else { throw Failure.invalid }
        let changed = await fence.changed
        try require(changed && second.planForVerification == nil, "A new comparison presented a stale provider revision")
        await second.closeAndDrain()
        await fence.reset()
    }
}
#endif
