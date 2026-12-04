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
    static func verifyOneDriveFolderDownload(in browser: BrowserViewController, root: URL, paneCopy: Bool) async throws {
        let history = root.appendingPathComponent("OneDrive Folder Recovery", isDirectory: true)
        let state = root.appendingPathComponent("OneDrive Activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let requestFixture = GeneratedOneDriveFolderDownload()
        let session = OneDriveSession(generatedRequest: { request, _ in try await requestFixture.send(request) })
        let grant = try OneDriveConsent.generated()
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Open OneDrive folder fixture")
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        owner.publicationHistoryForVerification = OneDrivePublicationHistory(stateDirectory: state)
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = prior
            owner.folderDownloadDestinationForVerification = nil
        }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        if paneCopy {
            guard let selected = page.items.first?.name else { throw Failure.invalid }
            try await verifyCloudFolderPaneCopy(in: browser, root: root, history: history, table: owner.table, name: selected,
                files: [("Draft.txt", GeneratedOneDriveFolderDownload.contents)], selectionIsCurrent: { owner.page?.id == page.id },
                settled: { !owner.isLoading }, status: { owner.notice }, readCount: { await requestFixture.bodyReads },
                beginDrop: { peer in
                    try beginVerifiedCloudFolderDrop(from: owner.table, to: peer,
                        marker: { owner.listing.fileDragWriter?(owner.table.selectedRow) },
                        register: { owner.localFileDrag.beginForVerification(board: $0, sequence: $1) })
                })
            await ApplicationOneDrive.shared.closeAndDrain()
            return
        }
        let menu = BrowserMenus.menu(.file, target: browser), action = #selector(BrowserViewController.downloadOneDriveFolderSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let visit = browser.locationVisitID
        var choices = 0
        owner.folderDownloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open OneDrive folder destination")
        try await wait("Cancel OneDrive folder destination") { !owner.isLoading && choices == 1 }
        try require(await requestFixture.bodyReads == 0, "The cancelled OneDrive picker read a file")

        let output = root.appendingPathComponent("Received Reports", isDirectory: true)
        owner.folderDownloadDestinationForVerification = { choices += 1; return output }
        try require(NSApp.sendAction(action, to: browser, from: command), "Download the reviewed OneDrive folder")
        try await wait("Publish OneDrive folder") { !owner.isLoading && owner.notice == "Folder downloaded from OneDrive." }
        let child = output.appendingPathComponent("Draft.txt")
        for url in [output, child] {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                "The OneDrive folder copy lost its publication mark")
        }
        let expected = GeneratedOneDriveFolderDownload.contents
        let bytes = await Task.detached { OperationAccessFixtureIO.readRegular(child, maximum: expected.count) }.value
        try require(bytes == expected && choices == 2 && visit == browser.locationVisitID && owner.page?.id == page.id,
            "OneDrive download changed the visit or output bytes")
        try require(await requestFixture.bodyReads == 1, "OneDrive did not read exactly one file revision")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let only = records.first, only.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: only.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the OneDrive copy")
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    actor GeneratedOneDriveFolderDownload {
        static let contents = Data("One checked OneDrive revision.\n".utf8)
        private let drive = "A1110FF6690", root = "A1110FF6690!100", folder = "A1110FF6690!101", file = "A1110FF6690!102"
        private let media = "https://generated.files.1drv.com/draft?ticket=generated"
        private let filename: String
        private var revision = 0, changesOnRead = false
        private(set) var bodyReads = 0

        init(filename: String = "Draft.txt") { self.filename = filename }

        func changeVersionAfterNextRead() { changesOnRead = true }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            func reply(_ json: Any) throws -> (Int, Data, [String: String]) {
                (200, try JSONSerialization.data(withJSONObject: json), [:])
            }
            if url.host == "login.microsoftonline.com", url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return try reply(["token_type": "Bearer", "scope": "Files.Read", "expires_in": 900, "access_token": "generated-token"])
            }
            if url.absoluteString == media {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw Failure.invalid }
                bodyReads += 1
                if changesOnRead { changesOnRead = false; revision += 1 }
                return (200, Self.contents, [:])
            }
            guard url.host == "graph.microsoft.com", request.httpMethod == "GET",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token" else { throw Failure.invalid }
            let route = "/v1.0/drives/\(drive)"
            let rootRow: [String: Any] = ["id": root, "name": "root", "root": [:], "folder": [:]]
            let folderRow: [String: Any] = ["id": folder, "name": "Reports", "folder": [:], "eTag": "folder", "cTag": "tree",
                "parentReference": ["id": root, "driveId": drive]]
            let digest = Insecure.SHA1.hash(data: Self.contents).map { String(format: "%02x", $0) }.joined()
            let fileRow: [String: Any] = ["id": file, "name": filename, "size": Self.contents.count, "eTag": "draft-\(revision)", "cTag": "bytes",
                "file": ["hashes": ["sha1Hash": digest]], "parentReference": ["id": folder, "driveId": drive]]
            switch url.path {
            case "/v1.0/me/drives": return try reply(["value": [["id": drive, "driveType": "personal"]]])
            case route + "/root": return try reply(rootRow)
            case route + "/items/" + root + "/children": return try reply(["value": [folderRow]])
            case route + "/items/" + folder: return try reply(folderRow)
            case route + "/items/" + folder + "/children":
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
                    $0.name == "$top" && $0.value == "25"
                }) == true else { throw Failure.invalid }
                return try reply(["value": [fileRow]])
            case route + "/items/" + file: return try reply(fileRow)
            case route + "/items/" + file + "/content": return (302, Data(), ["Location": media])
            default: throw Failure.invalid
            }
        }
    }

    static func verifyOneDriveFolderUpload(in browser: BrowserViewController, root: URL) async throws {
        let source = root.appendingPathComponent("OneDrive Local Folder", isDirectory: true)
        let state = root.appendingPathComponent("onedrive-folder-activity", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        for (name, bytes) in GeneratedOneDriveFolderUpload.files {
            try bytes.write(to: source.appendingPathComponent(name), options: .withoutOverwriting)
        }
        try await PrivateStateDirectory(directory: state).prepare()
        let fixture = GeneratedOneDriveFolderUpload(withSourceFolder: true)
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let session = OneDriveSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Open the checked OneDrive folder fixture")
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        owner.publicationHistoryForVerification = history
        owner.uploadFolderForVerification = source
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadOneDriveFolder(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Cancel OneDrive Upload Folder")
        try await wait("Cancel OneDrive Upload Folder") { !owner.isLoading }
        try require(await fixture.submissions.isEmpty, "Cancel made a OneDrive write request")

        let firstName = "A.txt", first = source.appendingPathComponent(firstName)
        guard let original = GeneratedOneDriveFolderUpload.files[firstName] else { throw Failure.invalid }
        let replacement = Data("A changed generated local file".utf8)
        browser.operationNamePrompt = { _, _ in
            try? replacement.write(to: first, options: .atomic)
            return "Completed"
        }
        try require(NSApp.sendAction(action, to: browser, from: command), "Check a replaced OneDrive upload file")
        try await wait("Refuse a changed local OneDrive input") { !owner.isLoading }
        try require(await fixture.submissions.isEmpty, "Changed local selection reached a OneDrive create")
        try require(OperationAccessFixtureIO.readRegular(first, maximum: 4096) == replacement, "The generated replacement did not occur")
        try original.write(to: first, options: .atomic)

        guard let workspace = browser.workspace, let window = browser.view.window,
              let listing = owner.table.delegate as? CloudFileListingView else { throw Failure.invalid }
        window.setContentSize(.init(width: 1200, height: 740))
        try require(workspace.splitActive(at: .trailing, showing: .directory(source)),
            "Could not put an ordinary local folder beside OneDrive")
        let peer = workspace.activeBrowser
        defer { _ = workspace.closeLastTab(in: peer) }
        for name in ["Completed", "Interrupted"] {
            browser.operationNamePrompt = { title, initial in
                title == "Upload Folder to OneDrive" && initial == "OneDrive Local Folder" ? name : nil
            }
            if name == "Completed" {
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                try require(board.writeObjects([source as NSURL, first as NSURL]), "Create a mixed generated Copy offer")
                let mixed = FixtureDraggingInfo(board: board, source: nil, sequence: 815, allowed: .copy)
                try require(listing.tableView(owner.table, validateDrop: mixed, proposedRow: -1, proposedDropOperation: .on) == [],
                    "OneDrive admitted a mixed folder and file drop")
                board.clearContents()
                try require(board.writeObjects([source as NSURL]), "Create the generated one-folder Copy offer")
                let drop = FixtureDraggingInfo(board: board, source: nil, sequence: 816, allowed: .copy)
                try require(!browser.isActiveCommandPane
                    && listing.tableView(owner.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
                    && listing.tableView(owner.table, acceptDrop: drop, row: -1, dropOperation: .on)
                    && workspace.activeBrowser === browser,
                    "A folder drop did not activate and admit the checked inactive OneDrive pane")
            } else {
                try require(NSApp.sendAction(action, to: browser, from: command), "Submit the checked OneDrive folder")
            }
            try await wait("Show the OneDrive folder result") {
                !owner.isLoading && owner.page?.items.contains(where: { $0.name == name && $0.isFolder }) == true
            }
            if name == "Completed" {
                try require(owner.notice == "Uploaded “Completed” to OneDrive.", "OneDrive did not verify the upload")
            } else {
                try require(owner.hasPublicationActivity && owner.notice?.contains("Verified 1 of 2 uploads") == true,
                    "OneDrive did not show partial progress and a pending child")
            }
        }
        guard let page = owner.page, let target = page.items.firstIndex(where: { $0.name == "Destination" }) else {
            throw Failure.invalid
        }
        owner.listing.selectSourceIndex(target)
        var row = owner.table.selectedRow
        let visit = browser.locationVisitID, tab = browser.activeID
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects([first as NSURL]), "Create the generated single-file folder row offer")
        let wrongTarget = FixtureDraggingInfo(board: board, source: nil, sequence: 817, allowed: .copy)
        try require(row >= 0 && listing.tableView(owner.table, validateDrop: wrongTarget,
                proposedRow: row, proposedDropOperation: .on) == .copy
            && !listing.tableView(owner.table, acceptDrop: wrongTarget, row: -1, dropOperation: .on),
            "A checked OneDrive row drop was redirected to the open folder")

        browser.operationNamePrompt = { title, _ in title == "Upload to OneDrive" ? "A.txt" : nil }
        let rowDrop = FixtureDraggingInfo(board: board, source: nil, sequence: 818, allowed: .copy)
        try require(listing.tableView(owner.table, validateDrop: rowDrop, proposedRow: row, proposedDropOperation: .on) == .copy
            && listing.tableView(owner.table, acceptDrop: rowDrop, row: row, dropOperation: .on),
            "Upload one file to the checked OneDrive folder row")
        try await wait("Verify the OneDrive folder-row upload") {
            !owner.isLoading && owner.notice == "Copy uploaded to “Destination” in OneDrive."
        }
        try require(browser.activeID == tab && browser.locationVisitID == visit && browser.location == .oneDrive(page.folder)
            && !listing.tableView(owner.table, acceptDrop: rowDrop, row: row, dropOperation: .on),
            "The folder-row upload navigated or accepted a repeated offer")

        guard let refreshed = owner.page, let newTarget = refreshed.items.firstIndex(where: { $0.name == "Destination" }) else {
            throw Failure.invalid
        }
        owner.listing.selectSourceIndex(newTarget)
        row = owner.table.selectedRow

        let occupied = FixtureDraggingInfo(board: board, source: nil, sequence: 819, allowed: .copy)
        try require(listing.tableView(owner.table, validateDrop: occupied, proposedRow: row, proposedDropOperation: .on) == .copy
            && listing.tableView(owner.table, acceptDrop: occupied, row: row, dropOperation: .on),
            "Check the already occupied OneDrive folder-row name")
        try await wait("Refuse the occupied OneDrive child slot") {
            !owner.isLoading && owner.notice == OneDriveFailure.nameInUse.userMessage
        }

        let second = source.appendingPathComponent("B.txt")
        board.clearContents()
        try require(board.writeObjects([second as NSURL]), "Create the second generated single-file offer")
        await fixture.changeDestinationVersionOnNextTicket()
        browser.operationNamePrompt = { title, _ in title == "Upload to OneDrive" ? "B.txt" : nil }
        let stale = FixtureDraggingInfo(board: board, source: nil, sequence: 820, allowed: .copy)
        try require(listing.tableView(owner.table, validateDrop: stale, proposedRow: row, proposedDropOperation: .on) == .copy
            && listing.tableView(owner.table, acceptDrop: stale, row: row, dropOperation: .on),
            "Check the reviewed OneDrive row that changes when a ticket is issued")
        try await wait("Refuse the changed OneDrive child before submission") {
            !owner.isLoading && owner.notice == OneDriveFailure.changed.userMessage
        }
        let expected = ["Completed", "Completed/A.txt", "Completed/B.txt", "Interrupted", "Interrupted/A.txt", "Interrupted/B.txt",
                        "Destination/A.txt"]
        try require(await fixture.submissions == expected, "OneDrive submitted unexpected or repeated mutations")
        try require(OperationAccessFixtureIO.readRegular(first, maximum: 4096) == original, "The upload modified the local source")
        let cold = OneDriveSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let fresh = try OneDriveConsent.generated(allowingChanges: true)
        let recoveredPage = try await cold.connect(fresh.consent, callback: fresh.callback)
        let reopened = OneDrivePublicationHistory(stateDirectory: state)
        let pending = try await cold.pendingPublications(in: recoveredPage, history: reopened)
        guard pending.count == 1, let child = pending.first, child.title == "Upload copy · Interrupted / B.txt" else {
            throw Failure.invalid
        }
        let status = try await cold.checkPublication(child, in: recoveredPage, history: reopened)
        let writes = await fixture.submissions
        try require(status == .matchingFileVisible && writes == expected,
            "Cold OneDrive Activity could not independently verify the child without resubmission")
        await cold.disconnect()
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    actor GeneratedOneDriveFolderUpload {
        static let files = ["A.txt": Data("First generated OneDrive file\n".utf8),
                            "B.txt": Data("Second generated OneDrive file\n".utf8)]
        private let drive = "A1110FF6690", root = "A1110FF6690!100", bearer = "Bearer generated-microsoft-token"
        private var route: String { "/v1.0/drives/\(drive)" }
        private static let source = "A1110FF6690!Origin"
        private static let destination = "A1110FF6690!Destination"
        private var folderNames: [String: String] = [:]
        private var folderParents: [String: String] = [:]
        private var published: [String: (parent: String, name: String)] = [:]
        private var tickets: [String: (parent: String, name: String)] = [:]
        private var changeDestinationAtTicket = false
        private var destinationVersion = 1
        private let uncertainMember: String
        private let copyingSubfolders: Bool
        private(set) var submissions: [String] = []
        private(set) var sourceReads = 0

        init(withSourceFolder: Bool = false, uncertainMember: String = "Interrupted/B.txt", copyingSubfolders: Bool = false,
             sourceIncludesSubfolders: Bool = false) {
            self.uncertainMember = uncertainMember
            self.copyingSubfolders = copyingSubfolders
            if withSourceFolder {
                folderNames = [Self.source: "Origin", Self.destination: "Destination"]
                for name in Self.files.keys {
                    let parent = sourceIncludesSubfolders && name == "B.txt" ? Self.source + "-Parts" : Self.source
                    published[Self.source + "-" + name.prefix(1)] = (parent, name)
                }
                if sourceIncludesSubfolders {
                    for name in ["Empty", "Parts"] {
                        let id = Self.source + "-" + name
                        folderNames[id] = name
                        folderParents[id] = Self.source
                    }
                }
            }
        }

        func changeDestinationVersionOnNextTicket() { changeDestinationAtTicket = true }
        func advanceDestinationVersion() { destinationVersion += 1 }

        private func path(to folder: String) -> String {
            guard let name = folderNames[folder] else { return "" }
            let parent = folderParents[folder].map(path(to:)) ?? ""
            return parent.isEmpty ? name : parent + "/" + name
        }

        func send(_ request: URLRequest) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            func reply(_ json: Any, status: Int = 200) throws -> (Int, Data, [String: String]) {
                (status, try JSONSerialization.data(withJSONObject: json), [:])
            }
            if url.host == "login.microsoftonline.com", url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return try reply(["token_type": "Bearer", "scope": "Files.ReadWrite", "expires_in": 900, "access_token": "generated-microsoft-token"])
            }
            if url.host == "generated.up.1drv.com", let ticket = tickets.removeValue(forKey: url.absoluteString),
               let bytes = Self.files[ticket.name] {
                guard request.httpMethod == "PUT", request.httpBody == bytes, request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(bytes.count - 1)/\(bytes.count)" else { throw Failure.invalid }
                let id = ticket.parent + "-" + ticket.name.prefix(1)
                guard published[id] == nil else { throw Failure.invalid }
                published[id] = ticket
                let parentPath = self.path(to: ticket.parent)
                let location = parentPath.isEmpty ? ticket.name : parentPath + "/" + ticket.name
                submissions.append(location)
                if ticket.parent == Self.destination { destinationVersion += 1 }
                if location == uncertainMember { return (503, Data(), [:]) }
                return try reply(file(id, parent: ticket.parent, name: ticket.name), status: 201)
            }
            if url.host == "generated.files.1drv.com", let item = published[url.lastPathComponent], let bytes = Self.files[item.name] {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw Failure.invalid }
                if item.parent == Self.source || folderParents[item.parent] == Self.source { sourceReads += 1 }
                return (200, bytes, [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == bearer else { throw Failure.invalid }
            let path = url.path
            if request.httpMethod == "POST" {
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw Failure.invalid }
                if fields["folder"] != nil {
                    let base = route + "/items/"
                    guard path.hasPrefix(base), path.hasSuffix("/children"), let name = fields["name"] as? String else { throw Failure.invalid }
                    let parent = String(path.dropFirst(base.count).dropLast("/children".count))
                    let allowed = if copyingSubfolders && ["Completed", "Interrupted"].contains(folderNames[parent] ?? "") {
                        ["Empty", "Parts"].contains(name)
                    } else {
                        (parent == root || parent == Self.destination && folderNames[parent] != nil)
                            && ["Completed", "Interrupted"].contains(name)
                    }
                    guard allowed,
                          fields["@microsoft.graph.conflictBehavior"] as? String == "fail",
                          (fields["folder"] as? [String: Any])?.isEmpty == true else { throw Failure.invalid }
                    let id = ["Empty", "Parts"].contains(name) ? parent + "-" + name : drive + "!" + name
                    guard folderNames[id] == nil else { throw Failure.invalid }
                    folderNames[id] = name
                    folderParents[id] = parent
                    submissions.append(copyingSubfolders ? self.path(to: id) : name)
                    return try reply(folder(id, name), status: 201)
                }
                let tail = path.dropFirst((route + "/items/").count).split(separator: "/").map(String.init)
                guard path.hasPrefix(route + "/items/"), tail.count == 3, tail[0].hasSuffix(":"), tail[1].hasSuffix(":"),
                      tail[2] == "createUploadSession", let item = fields["item"] as? [String: Any] else { throw Failure.invalid }
                let parent = String(tail[0].dropLast()), name = String(tail[1].dropLast())
                guard parent == root || folderNames[parent] != nil, let bytes = Self.files[name], item["name"] as? String == name,
                      item["fileSize"] as? Int == bytes.count, item["@microsoft.graph.conflictBehavior"] as? String == "fail" else { throw Failure.invalid }
                let address = "https://generated.up.1drv.com/up/\(parent)/\(name)?proof=generated"
                guard tickets[address] == nil else { throw Failure.invalid }
                tickets[address] = (parent, name)
                if parent == Self.destination && changeDestinationAtTicket {
                    changeDestinationAtTicket = false
                    destinationVersion += 1
                }
                return try reply(["uploadUrl": address, "expirationDateTime": Date().addingTimeInterval(600).formatted(.iso8601), "nextExpectedRanges": ["0-"]])
            }
            guard request.httpMethod == "GET" else { throw Failure.invalid }
            if path == "/v1.0/me/drives" { return try reply(["value": [["id": drive, "driveType": "personal"]]]) }
            if path == route + "/root" { return try reply(["id": root, "name": "root", "folder": [String: String](), "root": [String: String]()]) }
            if path == route + "/items/" + root + "/children" { return try reply(["value": children(in: root)]) }
            for (id, name) in folderNames {
                let location = route + "/items/" + id
                let parent = folderParents[id] ?? root
                if path == location || path == route + "/items/" + parent + ":/" + name
                    || parent == root && path == route + "/root:/" + name { return try reply(folder(id, name)) }
                if path == location + "/children" { return try reply(["value": children(in: id)]) }
            }
            for (id, entry) in published {
                let location = route + "/items/" + id
                if path == location || path == route + "/items/" + entry.parent + ":/" + entry.name
                    || entry.parent == root && path == route + "/root:/" + entry.name {
                    return try reply(file(id, parent: entry.parent, name: entry.name))
                }
                if path == location + "/content" { return (302, Data(), ["Location": "https://generated.files.1drv.com/\(id)?proof=generated"]) }
            }
            return (404, Data(), [:])
        }

        private func folder(_ id: String, _ name: String) -> [String: Any] {
            var result: [String: Any] = ["id": id, "name": name, "folder": [String: String](),
                "parentReference": ["id": folderParents[id] ?? root, "driveId": drive]]
            if id == Self.source || folderParents[id] == Self.source {
                result["eTag"] = "\"original-folder\""
                result["cTag"] = "\"original-contents\""
            }
            if id == Self.destination {
                result["eTag"] = "\"destination-\(destinationVersion)\""
                result["cTag"] = "\"destination-contents\""
            }
            return result
        }

        private func children(in parent: String) -> [[String: Any]] {
            let folders = folderNames.filter { (folderParents[$0.key] ?? root) == parent }.map { folder($0.key, $0.value) }
            let files = published.filter { $0.value.parent == parent }.map { file($0.key, parent: parent, name: $0.value.name) }
            return folders + files
        }

        private func file(_ id: String, parent: String, name: String) -> [String: Any] {
            let bytes = Self.files[name] ?? Data()
            let sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return ["id": id, "name": name, "size": bytes.count, "file": ["hashes": ["sha1Hash": sha1]],
                    "eTag": "\"generated-item\"", "cTag": "\"generated-contents\"", "parentReference": ["id": parent, "driveId": drive]]
        }
    }

    private static func verifyLargeOneDriveDownload(_ owner: OneDriveTabController, in browser: BrowserViewController, root: URL,
        bytes: Data, reads: GeneratedProviderBodyReads, readback: GeneratedUploadRelease, earlier: Bool) async throws {
        let state = root.appendingPathComponent("onedrive-staged-download", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent("onedrive-staged-history", isDirectory: true)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = previous
            owner.downloadDestinationForVerification = nil
            owner.downloadStagingForVerification = nil
            owner.versionDownloadDestinationForVerification = nil
            owner.versionChoiceForVerification = nil
            owner.publicationHistoryForVerification = nil
            Task { await readback.release() }
        }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        try require(!owner.canDownload && !owner.canRenameSelectedItem, "OneDrive offered a writer or an unbacked large download")
        owner.downloadStagingForVerification = state
        let action = earlier ? #selector(BrowserViewController.showOneDriveVersionHistory(_:))
            : #selector(BrowserViewController.downloadOneDriveSelection(_:))
        if earlier {
            owner.publicationHistoryForVerification = OneDrivePublicationHistory(stateDirectory: state)
            owner.versionChoiceForVerification = { report, view in
                guard !report.canCompare, let version = report.versions.first, version.requiresDownloadStaging else { return nil }
                return choosesCloudVersionDownload(version.id, in: view)
            }
        }
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item) else { throw Failure.missingButton }
        var choices = 0
        func chooseDestination(_ url: URL?) {
            let choose = { choices += 1; return url }
            if earlier { owner.versionDownloadDestinationForVerification = choose }
            else { owner.downloadDestinationForVerification = choose }
        }
        chooseDestination(nil)
        try require(NSApp.sendAction(action, to: browser, from: item), "Choose a destination for the larger OneDrive file")
        try await wait("Cancel before reading OneDrive content") { !owner.isLoading }
        try require(await reads.count == 0 && choices == 1, "The OneDrive chooser did not cancel without reading the file")
        let output = root.appendingPathComponent("Received OneDrive File.txt")
        chooseDestination(output)
        try require(NSApp.sendAction(action, to: browser, from: item), "Download to the checked local destination")
        try await wait("Show OneDrive byte progress while the final Graph check waits") {
            owner.isLoading && owner.uploadProgress == .init(completed: bytes.count, total: bytes.count)
                && browser.status.stringValue.contains(earlier ? "Downloading the earlier version" : "Downloading from OneDrive")
        }
        try require(!FileManager.default.fileExists(atPath: output.path), "OneDrive published before the final tag check")
        await readback.release()
        let settled = earlier ? "Downloaded the earlier version." : "Downloaded from OneDrive."
        try await wait("Publish the checked OneDrive file") { !owner.isLoading && owner.notice == settled }
        let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        let matches = await Task.detached { OperationAccessFixtureIO.matchesRegular(output, bytes: bytes) }.value
        try require(await reads.count == 1 && choices == 2 && marked && matches && !owner.canRenameSelectedItem,
            "OneDrive lost the verified body, public mark or read-only selection")
        let spool = state.appendingPathComponent("onedrive-download-staging", isDirectory: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted()
        try require(names == [".record-lock", ".traverse-onedrive-download-v1"], "OneDrive left a named stage")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the separate OneDrive copy")
    }

    static func verifyLargeOneDriveUpload(in browser: BrowserViewController, root: URL) async throws {
        let drive = "A1110FF6690", parent = drive + "!100", item = drive + "!106", name = "Generated Copy.bin"
        let path = "/v1.0/drives/" + drive, selected = path + "/items/" + item
        let endpoint = "https://generated.up.1drv.com/up/approved-copy?proof=generated-key"
        let media = "https://generated.files.1drv.com/approved-copy?proof=generated-key"
        let block = 5 << 20, bytes = Data(repeating: 65, count: (5 << 20) + 53)
        let folder = #"{"id":"\#(parent)","name":"root","folder":{},"root":{}}"#
        let row = """
            {"id":"\(item)","name":"\(name)","size":\(bytes.count),"eTag":"generated-item","cTag":"generated-content",
             "file":{"hashes":{"quickXorHash":"UIACFKAABShAAQpQNSJAgQhEIAI="}},"parentReference":{"id":"\(parent)","driveId":"\(drive)"}}
            """
        let steps = GeneratedWebDAVFolderCreates(), readback = GeneratedUploadRelease()
        let session = OneDriveSession(generatedRequest: { request, _ in
            guard let url = request.url else { throw Failure.invalid }
            if url.absoluteString == endpoint {
                let part = await steps.contains("first") ? block..<bytes.count : 0..<block
                guard request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Content-Range") == "bytes \(part.lowerBound)-\(part.upperBound - 1)/\(bytes.count)",
                      request.httpBody == bytes[part], await steps.record(part.lowerBound == 0 ? "first" : "last")
                else { throw Failure.invalid }
                if part.lowerBound == 0 {
                    let expires = Date().addingTimeInterval(600).formatted(.iso8601)
                    return (202, Data(#"{"expirationDateTime":"\#(expires)","nextExpectedRanges":["\#(block)-"]}"#.utf8), [:])
                }
                return (201, Data(row.utf8), [:])
            }
            if url.absoluteString == media {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
                      await steps.record("readback") else { throw Failure.invalid }
                try await readback.waitForRelease()
                return (200, bytes, [:])
            }
            if url.host == "login.microsoftonline.com" && request.httpMethod == "POST" {
                return (200, Data(#"{"token_type":"Bearer","scope":"Files.ReadWrite","expires_in":900,"access_token":"generated-microsoft-token"}"#.utf8), [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-microsoft-token"
            else { throw Failure.invalid }
            if request.httpMethod == "POST", url.path == path + "/items/\(parent):/\(name):/createUploadSession" {
                guard await steps.record("ticket") else { throw Failure.invalid }
                let expires = Date().addingTimeInterval(600).formatted(.iso8601)
                return (200, Data(#"{"uploadUrl":"\#(endpoint)","expirationDateTime":"\#(expires)"}"#.utf8), [:])
            }
            guard request.httpMethod == "GET" else { throw Failure.invalid }
            let visible = await steps.contains("last")
            switch url.path {
            case "/v1.0/me/drives": return (200, Data(#"{"value":[{"id":"\#(drive)","driveType":"personal"}]}"#.utf8), [:])
            case path + "/root": return (200, Data(folder.utf8), [:])
            case path + "/items/" + parent + "/children":
                return (200, Data("{\"value\":[\(visible ? row : "")]}".utf8), [:])
            case path + "/root:/" + name, selected: return visible ? (200, Data(row.utf8), [:]) : (404, Data(), [:])
            case selected + "/content" where visible: return (302, Data(), ["Location": media])
            default: throw Failure.invalid
            }
        })
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Open the OneDrive upload fixture")
        let tab = browser.activeID
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-large-upload-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.publicationHistoryForVerification = .init(stateDirectory: state)
        let input = root.appendingPathComponent("source/Generated Input.bin")
        try await Task.detached { try bytes.write(to: input, options: .withoutOverwriting) }.value
        let board = NSPasteboard.withUniqueName(), priorBoard = browser.transferPasteboard, priorPrompt = browser.operationNamePrompt
        browser.transferPasteboard = board
        defer {
            browser.transferPasteboard = priorBoard
            browser.operationNamePrompt = priorPrompt
            board.releaseGlobally()
        }
        try require(BrowserClipboard.write(nil, urls: [input], to: board), "Put the generated upload on its private clipboard")
        browser.focusBrowserContent()
        browser.operationNamePrompt = { _, _ in nil }
        owner.table.paste(nil)
        try await wait("Cancel the larger OneDrive copy") { !owner.isLoading }
        try require(await steps.names.isEmpty, "Cancelling submitted a OneDrive upload")
        browser.operationNamePrompt = { _, _ in name }
        owner.table.paste(nil)
        try await wait("Show OneDrive readback in the footer") {
            owner.isLoading && owner.uploadProgress?.completed == bytes.count && owner.notice == "Verifying the OneDrive copy…"
        }
        await readback.release()
        try await wait("Show the checked OneDrive copy") {
            !owner.isLoading && !owner.hasPublicationActivity && owner.page?.items.contains { $0.name == name } == true
        }
        try require(await steps.names == ["ticket", "first", "last", "readback"]
            && OperationAccessFixtureIO.matchesRegular(input, bytes: bytes), "The OneDrive copy changed the source or repeated a transfer")
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
    }

    static func verifyOneDriveThumbnail(in browser: BrowserViewController, root: URL) async throws {
        let drive = "A1110FF6690", rootID = "A1110FF6690!100", itemID = "A1110FF6690!102"
        let route = "/v1.0/drives/\(drive)", name = "Large Photo.png"
        let record = #"{"id":"\#(itemID)","name":"\#(name)","size":16777269,"eTag":"file-1","cTag":"data-1","file":{"hashes":{"quickXorHash":"AAAAAAA1qEENalCDL9SgBzWoQQ0="}},"parentReference":{"id":"\#(rootID)","driveId":"\#(drive)"}}"#
        let address = "https://generated.files.1drv.com/one-preview?proof=generated"
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC")
        else { throw Failure.invalid }
        let reads = GeneratedProviderBodyReads(), requests = GeneratedProviderBodyReads()
        let replies = ["/v1.0/me/drives": #"{"value":[{"id":"\#(drive)","driveType":"personal"}]}"#,
            route + "/root": #"{"id":"\#(rootID)","name":"root","folder":{},"root":{}}"#,
            route + "/items/\(rootID)/children": "{\"value\":[\(record)]}",
            route + "/items/\(itemID)": record]
        let session = OneDriveSession(generatedRequest: { request, limit in
            guard let url = request.url else { throw OneDriveFailure.changed }
            if url.host == "login.microsoftonline.com", url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return (200, Data(#"{"token_type":"Bearer","scope":"Files.Read","expires_in":900,"access_token":"generated-preview-token"}"#.utf8), [:])
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw OneDriveFailure.changed }
            if url.absoluteString == address {
                guard request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity", limit == 2 << 20 else {
                    throw OneDriveFailure.changed
                }
                await reads.record()
                return (200, png, [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-preview-token"
            else { throw OneDriveFailure.changed }
            if url.path == route + "/items/\(itemID)/thumbnails/0/large/content", url.query == nil, limit == 0 {
                await requests.record()
                return (302, Data(), ["Location": address])
            }
            guard let response = replies[url.path] else { throw OneDriveFailure.unexpectedReply }
            return (200, Data(response.utf8), [:])
        })
        let consent = try OneDriveConsent.generated()
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let localTab = browser.activeID
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Could not open the generated OneDrive tab")
        let tab = browser.activeID
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        try require(owner.canOpenSelection && !owner.canDownload, "The large image did not offer a standalone thumbnail")
        browser.openSelection(nil)
        try await wait("Display the read-only OneDrive thumbnail") { !owner.isLoading && owner.verifiedRasterWindow?.title == name }
        guard let window = owner.verifiedRasterWindow, let content = window.contentView else { throw Failure.invalid }
        try require(UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
            $0 == "Provider thumbnail · OneDrive · 4 × 3"
        }, "The derivative was not labeled as a provider thumbnail")
        let began = await requests.count
        let received = await reads.count
        try require(began == 1 && received == 1, "Preview requested more than the one selected derivative")
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("onedrive-thumbnail.png"))
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
        try require(browser.activeID == localTab && owner.verifiedRasterWindow == nil, "Closing the connected tab did not close its thumbnail")
    }

    static func verifyOneDriveMediaDetails(in browser: BrowserViewController, root: URL) async throws {
        let fixture = OneDriveMediaFixture()
        let session = OneDriveSession(generatedRequest: { request, limit in try await fixture.send(request, limit: limit) })
        let consent = try OneDriveConsent.generated()
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let localTab = browser.activeID
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Could not open OneDrive media fixture")
        let tab = browser.activeID
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-media-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.publicationHistoryForVerification = OneDrivePublicationHistory(stateDirectory: state)
        var alerts: [NSAlert] = []
        owner.mediaAlertForVerification = { alerts.append($0) }
        defer { owner.mediaAlertForVerification = nil }

        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        guard let item = owner.table.contextMenuProvider?()?.item(withTitle: "Media Details…"), let command = item.action
        else { throw Failure.missingButton }
        let readsBeforeSelection = await fixture.mediaReads
        try require(owner.canCheckMediaDetails && browser.statusContextButton.title == "Media Details…"
            && browser.statusContextButton.actionHandler != nil
            && !browser.statusContextMetrics.stringValue.contains("640 × 480 px")
            && readsBeforeSelection == 0, "Show media details in the active footer without loading them yet")
        try require(NSApp.sendAction(command, to: item.target, from: item), "Run the selected file's media metadata action")
        try await wait("Present the selected OneDrive image details") { alerts.count == 1 && !owner.isLoading }
        try require(alerts.first?.messageText == "OneDrive Media Details"
            && alerts.first?.informativeText.contains("640 × 480 px") == true
            && alerts.first?.informativeText.contains("Taken") == true
            && browser.statusContextMetrics.stringValue == "640 × 480 px", "Show the checked dimensions in the details and footer")
        owner.listing.selectSourceIndices([])
        try require(!browser.statusContextMetrics.stringValue.contains("640 × 480 px"), "Retire the media summary when the selection clears")
        owner.listing.selectSourceIndex(0)
        try require(!browser.statusContextMetrics.stringValue.contains("640 × 480 px"), "Reselection does not revive the previous report")
        await fixture.retireAfterNextMediaResponse()
        try require(NSApp.sendAction(command, to: item.target, from: item), "Repeat through the selected file menu")
        try await wait("Suppress the retired OneDrive media file") {
            !owner.isLoading && owner.notice == OneDriveFailure.changed.userMessage
        }
        try require(await fixture.mediaReads == 2 && alerts.count == 1
            && !browser.statusContextMetrics.stringValue.contains("640 × 480 px"), "Retired media details reached the view")
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
        try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession, "Media read did not release the OneDrive session")
    }

    static func verifyOneDriveChecksum(in browser: BrowserViewController, root: URL) async throws {
        let fixture = OneDriveMediaFixture(checksums: true)
        let session = OneDriveSession(generatedRequest: { request, limit in try await fixture.send(request, limit: limit) })
        let consent = try OneDriveConsent.generated()
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let localTab = browser.activeID
        try require(ApplicationOneDrive.shared.installGenerated(session, page: page, in: browser), "Open the OneDrive checksum fixture")
        let tab = browser.activeID
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-checksum-state", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.publicationHistoryForVerification = OneDrivePublicationHistory(stateDirectory: state)
        let source = root.appendingPathComponent("Checksum source.txt")
        try Data("abc".utf8).write(to: source)
        var local: URL?
        var chooserCount = 0
        var alerts: [NSAlert] = []
        owner.checksumFileForVerification = { chooserCount += 1; return local }
        owner.checksumAlertForVerification = { alerts.append($0) }
        defer { owner.checksumFileForVerification = nil; owner.checksumAlertForVerification = nil }

        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.compareOneDriveChecksum(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              let context = owner.table.contextMenuProvider?()?.item(withTitle: "Compare OneDrive Checksum…"),
              let contextAction = context.action else { throw Failure.missingButton }
        try require(browser.statusContextButton.title == "Compare Checksum…" && browser.validateMenuItem(item),
            "Offer the selected OneDrive checksum in the native footer and menus")
        try require(NSApp.sendAction(action, to: item.target, from: item), "Open the local comparison chooser")
        try await wait("Cancel the checksum chooser") { chooserCount == 1 && !owner.isLoading }
        try require(await fixture.itemReads == 0 && alerts.isEmpty, "Cancel left the OneDrive item untouched")

        local = source
        try require(NSApp.sendAction(contextAction, to: context.target, from: context), "Compare the generated local file")
        try await wait("Show the checked file's OneDrive checksum result") { alerts.count == 1 && !owner.isLoading }
        try require(alerts[0].messageText == "Checksums match" && alerts[0].informativeText.contains("QuickXor and SHA-1")
            && browser.statusContextMetrics.stringValue == "Checksums match", "Use the same checksum result in the dialog and footer")
        owner.listing.selectSourceIndices([])
        try require(browser.statusContextMetrics.isHidden && !owner.canCompareChecksum,
            "Retire the checksum with its selected OneDrive row")

        owner.listing.selectSourceIndex(0)
        await fixture.retireAfterNextItemResponse()
        try require(NSApp.sendAction(contextAction, to: context.target, from: context), "Recheck the remote item around the next comparison")
        try await wait("Suppress stale OneDrive checksum results") {
            !owner.isLoading && owner.notice == OneDriveFailure.changed.userMessage
        }
        try require(await fixture.itemReads == 4 && alerts.count == 1 && Data(contentsOf: source) == Data("abc".utf8),
            "Only selected metadata was read and the local file stayed unchanged")
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
        try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession, "Release the closed OneDrive checksum tab")
    }

    private actor OneDriveMediaFixture {
        private(set) var mediaReads = 0
        private(set) var itemReads = 0
        private let checksums: Bool
        private var retireOnMediaRead = false
        private var retireOnItemRead = false
        private var revision = 1

        init(checksums: Bool = false) { self.checksums = checksums }

        func retireAfterNextMediaResponse() { retireOnMediaRead = true }
        func retireAfterNextItemResponse() { retireOnItemRead = true }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard let url = request.url else { throw Failure.invalid }
            if url.host == "login.microsoftonline.com", url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST" {
                return (200, Data(#"{"token_type":"Bearer","scope":"Files.Read","expires_in":900,"access_token":"generated-media-token"}"#.utf8), [:])
            }
            guard url.host == "graph.microsoft.com", request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-media-token" else { throw Failure.invalid }
            let drive = "A1100FF6690", rootID = drive + "!100", fileID = drive + "!101"
            let route = "/v1.0/drives/\(drive)"
            let row = if checksums {
                #"{"id":"\#(fileID)","name":"Generated.txt","file":{"mimeType":"text/plain","hashes":{"quickXorHash":"YRDDGAAAAAAAAAAAAwAAAAAAAAA=","sha1Hash":"a9993e364706816aba3e25717850c26c9cd0d89d"}},"size":3,"parentReference":{"id":"\#(rootID)","driveId":"\#(drive)"},"eTag":"observed-\#(revision)","cTag":"contents-\#(revision)"}"#
            } else {
                #"{"id":"\#(fileID)","name":"Generated.png","file":{"mimeType":"image/png"},"size":16,"parentReference":{"id":"\#(rootID)","driveId":"\#(drive)"},"eTag":"observed-\#(revision)"}"#
            }
            let reply: String
            switch url.path {
            case "/v1.0/me/drives": reply = #"{"value":[{"id":"\#(drive)","driveType":"personal"}]}"#
            case route + "/root": reply = #"{"id":"\#(rootID)","name":"root","folder":{},"root":{}}"#
            case route + "/items/" + rootID + "/children": reply = "{\"value\":[\(row)]}"
            case route + "/items/" + fileID:
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "$select" })?.value
                guard fields?.contains("location") == false, limit == 64 << 10 else { throw Failure.invalid }
                if fields?.hasSuffix(",image,photo") == true {
                    mediaReads += 1
                    reply = String(row.dropLast()) + #","image":{"width":640,"height":480},"photo":{"takenDateTime":"2026-11-23T19:30:25Z"}}"#
                    if retireOnMediaRead { revision += 1; retireOnMediaRead = false }
                } else {
                    itemReads += 1
                    reply = row
                    if retireOnItemRead { revision += 1; retireOnItemRead = false }
                }
            default: throw Failure.invalid
            }
            return (200, Data(reply.utf8), [:])
        }
    }

    static func verifyOneDriveBrowser(in browser: BrowserViewController, root: URL,
        onlyFolderRename: Bool = false, onlyFolderTrash: Bool = false, onlySharing: Bool = false,
        onlyLargeDownload: Bool = false, earlier: Bool = false, onlyVersionRestore: Bool = false,
        onlyVersionReport: Bool = false, onlyDraftReplacement: Bool = false) async throws {
        try require(CloudConnectionChooser.newConnectionRoutes(in: browser).contains(.oneDrive) == ApplicationOneDrive.available,
            "OneDrive appeared without a configured Development client")
        let panel = try await ApplicationOneDrive.shared.verifyConnectionSurface(settings: browser.settings,
            capture: root.appendingPathComponent("connection.png"))
        try require(panel, "OneDrive sign-in did not expose native browser approval")
        let personal = "A1110FF6690"
        let rootItem = "\(personal)!100"
        let reports = "\(personal)!101"
        let checkedFile = "\(personal)!103"
        let createdID = "\(personal)!104"
        let uploadedID = "\(personal)!105"
        let nestedCreatedID = "\(personal)!106"
        let draftID = "\(personal)!107"
        let duplicateID = "\(personal)!108"
        let draftName = "Draft from Editor.txt"
        let duplicateName = "Next Copy.txt"
        let nestedRename = "Reviewed Copy.txt"
        let route = "/v1.0/drives/\(personal)"
        let rootChildren = "\(route)/items/\(rootItem)/children"
        let reportFolder = "\(route)/items/\(reports)"
        let noteRoute = "\(route)/items/\(personal)!102"
        let media = "\(route)/items/\(checkedFile)/content"
        let versionsRoute = "\(route)/items/\(checkedFile)/versions"
        let contentAddress = "https://generated.files.1drv.com/approved-content?proof=generated-key"
        let earlierAddress = "https://generated.files.1drv.com/quoted-version?proof=generated-key"
        let uploadAddress = "https://generated.up.1drv.com/up/approved-copy?proof=generated-key"
        let uploadRoute = "\(route)/items/\(rootItem):/Copy.txt:/createUploadSession"
        let draftAddress = "https://generated.up.1drv.com/up/approved-draft?proof=generated-key"
        let draftRoute = "\(route)/items/\(rootItem):/\(draftName):/createUploadSession"
        let duplicateAddress = "https://generated.up.1drv.com/up/approved-duplicate?proof=generated-key"
        let duplicateRoute = "\(reportFolder):/\(duplicateName):/createUploadSession"
        let replacementName = "Next Edited Copy.txt"
        let replacementAddress = "https://generated.up.1drv.com/up/checked-replacement?proof=generated-key"
        let replacementRoute = "\(reportFolder):/\(replacementName):/createUploadSession"
        let replacementBytes = Data("Edited text for the generated OneDrive file\n".utf8)
        let contents = if onlyLargeDownload { Data(repeating: 106, count: (64 << 20) + 53) }
            else if onlyVersionRestore { Data(repeating: 0xFF, count: (64 << 10) + 23) }
            else { Data("Generated OneDrive note\n".utf8) }
        let quickXor = onlyLargeDownload ? "V4961KMe9ahHPepRunrUpx71qEc=" : "ZiX1M8koW8DWm5glGcET3FAGIsg="
        let earlierContents = if earlier { Data(repeating: 101, count: (64 << 20) + 67) }
            else if onlyVersionRestore { Data(repeating: 0xFE, count: (64 << 10) + 11) }
            else { Data("An earlier OneDrive note\n".utf8) }
        let currentVersion = #"{"id":"4.0","size":\#(contents.count),"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let earlierVersion = #"{"id":"3.0","size":\#(earlierContents.count),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let listedEarlierVersion = earlierVersion.dropLast() + #","lastModifiedBy":{"user":{"displayName":"Example Editor","id":"omitted"}}}"#
        let baseFolder = """
            {"id":"\(reports)","name":"Reports","folder":{},"parentReference":{"id":"\(rootItem)","driveId":"\(personal)"}}
            """
        let folder = onlyFolderRename || onlyFolderTrash
            ? baseFolder.replacingOccurrences(of: #""folder":{}"#,
                with: #""folder":{"childCount":1},"eTag":"\"folder-one\"","cTag":"inventory-one""#)
            : onlySharing ? baseFolder.replacingOccurrences(of: #""folder":{}"#, with: #""folder":{"childCount":1}"#)
            : baseFolder
        let renamedFolder = folder.replacingOccurrences(of: "Reports", with: "Planning")
            .replacingOccurrences(of: "folder-one", with: "folder-two")
        let file = """
            {"id":"\(personal)!102","name":"Note.txt","file":{},"size":12,"eTag":"note-one",
             "parentReference":{"id":"\(rootItem)","driveId":"\(personal)"}}
            """
        let selectedName = onlyVersionRestore ? "Next.bin" : "Next.txt"
        let selectedTag = onlyVersionRestore || onlyDraftReplacement ? #"\"item-1\""# : "item-1"
        let nested = """
            {"id":"\(checkedFile)","name":"\(selectedName)","size":\(contents.count),"eTag":"\(selectedTag)","cTag":"data-1",
             "file":{"hashes":{"quickXorHash":"\(quickXor)"}},
             "parentReference":{"id":"\(reports)","driveId":"\(personal)"}}
            """
        let created = """
            {"id":"\(createdID)","name":"Created","folder":{},"parentReference":{"id":"\(rootItem)","driveId":"\(personal)"}}
            """
        let nestedCreated = """
            {"id":"\(nestedCreatedID)","name":"Nested Folder","folder":{},"parentReference":{"id":"\(reports)","driveId":"\(personal)"}}
            """
        let uploaded = nested.replacingOccurrences(of: checkedFile, with: uploadedID)
            .replacingOccurrences(of: "Next.txt", with: "Copy.txt").replacingOccurrences(of: "\"id\":\"\(reports)\"", with: "\"id\":\"\(rootItem)\"")
            .replacingOccurrences(of: selectedTag, with: #"\"upload-item-1\""#)
        let renamed = uploaded.replacingOccurrences(of: "Copy.txt", with: "Renamed.txt")
            .replacingOccurrences(of: "upload-item-1", with: "upload-item-2")
        let draftFile = uploaded.replacingOccurrences(of: "Copy.txt", with: draftName)
            .replacingOccurrences(of: uploadedID, with: draftID)
        let duplicate = nested.replacingOccurrences(of: checkedFile, with: duplicateID)
            .replacingOccurrences(of: "Next.txt", with: duplicateName)
            .replacingOccurrences(of: selectedTag, with: #"\"duplicate-item-1\""#)
        let renamedDuplicate = duplicate.replacingOccurrences(of: duplicateName, with: nestedRename)
            .replacingOccurrences(of: "duplicate-item-1", with: "duplicate-item-2")
        let writes = GeneratedWebDAVFolderCreates()
        let trashSubmission = "trashed-copy"
        let nestedTrashSubmission = "trashed-nested-copy"
        let folderTrashSubmission = "trashed-folder"
        let listingReads = GeneratedProviderBodyReads()
        let contentReads = GeneratedProviderBodyReads(), downloadReadback = GeneratedUploadRelease()
        let historicalReads = GeneratedProviderBodyReads()
        let sharingReads = GeneratedProviderBodyReads(), browserAddressReads = GeneratedProviderBodyReads()
        let aliasReads = GeneratedProviderBodyReads()
        let uploads = [uploadAddress: ("Copy.txt", uploaded), draftAddress: (draftName, draftFile),
                       duplicateAddress: (duplicateName, duplicate)]
        let tickets = [uploadRoute: ("Copy.txt", uploadAddress), draftRoute: (draftName, draftAddress),
                       duplicateRoute: (duplicateName, duplicateAddress)]
        let replies: [String: String] = [
            "/v1.0/me/drives": #"{"value":[{"id":"\#(personal)","driveType":"personal","owner":{"user":{"displayName":"Generated Account"}},"quota":{"used":2500,"total":10000}}]}"#,
            route: #"{"id":"\#(personal)","driveType":"personal","quota":{"total":10000,"used":9950,"remaining":50,"deleted":420,"state":"critical"}}"#,
            "\(route)/root": #"{"id":"\#(rootItem)","name":"root","folder":{},"root":{}}"#,
            reportFolder: folder,
            "\(route)/items/\(checkedFile)": nested,
            "\(route)/items/\(createdID)": created,
            "\(route)/items/\(createdID)/children": #"{"value":[]}"#,
            "\(route)/items/\(uploadedID)": uploaded,
            "\(route)/items/\(nestedCreatedID)": nestedCreated,
            "\(route)/items/\(nestedCreatedID)/children": #"{"value":[]}"#,
            versionsRoute: "{\"value\":[\(currentVersion),\(listedEarlierVersion)]}",
            versionsRoute + "/current": currentVersion,
            versionsRoute + "/3.0": earlierVersion,
        ]
        let transport: @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String]) = { request, _ in
            guard let url = request.url else { throw OneDriveFailure.changed }
            if url.host == "login.microsoftonline.com" && url.path == "/consumers/oauth2/v2.0/token", request.httpMethod == "POST",
               request.value(forHTTPHeaderField: "Authorization") == nil {
                let grant = onlyLargeDownload ? "Files.Read" : "Files.ReadWrite"
                return (200, Data(#"{"token_type":"Bearer","scope":"\#(grant)","expires_in":900,"access_token":"generated-microsoft-token"}"#.utf8), [:])
            }
            if url.absoluteString == contentAddress || url.absoluteString == earlierAddress {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw OneDriveFailure.changed }
                if url.absoluteString == contentAddress { await contentReads.record() }
                else { await historicalReads.record() }
                return (200, url.absoluteString == contentAddress ? contents : earlierContents, [:])
            }
            if onlyDraftReplacement && url.absoluteString == replacementAddress {
                guard request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(replacementBytes.count - 1)/\(replacementBytes.count)",
                      request.httpBody == replacementBytes, await writes.record(replacementName) else { throw OneDriveFailure.changed }
                return (503, Data(), [:])
            }
            if let (name, output) = uploads[url.absoluteString] {
                guard request.httpMethod == "PUT", request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(contents.count - 1)/\(contents.count)",
                      request.httpBody == contents, await writes.record(name) else { throw OneDriveFailure.changed }
                return (201, Data(output.utf8), [:])
            }
            guard url.host == "graph.microsoft.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-microsoft-token" else {
                throw OneDriveFailure.changed
            }
            if onlyFolderRename, request.httpMethod == "PATCH", url.path == reportFolder {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"folder-one\"", url.query == nil,
                      let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: String],
                      fields == ["name": "Planning"], await writes.record("Planning") else { throw OneDriveFailure.changed }
                return (200, Data(renamedFolder.utf8), [:])
            }
            if onlyFolderRename, request.httpMethod == "DELETE" {
                _ = await writes.record(folderTrashSubmission)
                throw OneDriveFailure.changed
            }
            if onlyFolderTrash, request.httpMethod == "DELETE", url.path == reportFolder {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"folder-one\"",
                      request.value(forHTTPHeaderField: "Prefer") == nil, url.query == nil, request.httpBody == nil,
                      await writes.record(folderTrashSubmission) else { throw OneDriveFailure.changed }
                return (204, Data(), [:])
            }
            if request.httpMethod == "POST", url.path == rootChildren || url.path == reportFolder + "/children" {
                let inReports = url.path != rootChildren
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let name = fields["name"] as? String, fields["@microsoft.graph.conflictBehavior"] as? String == "fail",
                      (fields["folder"] as? [String: Any])?.isEmpty == true,
                      (inReports ? name == "Nested Folder" : ["Created", "Unconfirmed"].contains(name)),
                      await writes.record(name) else { throw OneDriveFailure.changed }
                if inReports { return (201, Data(nestedCreated.utf8), [:]) }
                return name == "Created" ? (201, Data(created.utf8), [:]) : (503, Data(), [:])
            }
            if onlyDraftReplacement && request.httpMethod == "POST" && url.path == replacementRoute {
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let item = fields["item"] as? [String: Any], item["name"] as? String == replacementName,
                      item["fileSize"] as? Int == replacementBytes.count, item["@microsoft.graph.conflictBehavior"] as? String == "fail"
                else { throw OneDriveFailure.changed }
                let expiry = Date().addingTimeInterval(600).formatted(.iso8601)
                let reply = #"{"uploadUrl":"\#(replacementAddress)","expirationDateTime":"\#(expiry)","nextExpectedRanges":["0-"]}"#
                return (200, Data(reply.utf8), [:])
            }
            if onlyDraftReplacement && request.httpMethod == "DELETE" {
                _ = await writes.record("unexpected original retirement")
                throw OneDriveFailure.changed
            }
            if request.httpMethod == "POST", let (name, address) = tickets[url.path] {
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let item = fields["item"] as? [String: Any], item["name"] as? String == name,
                      item["fileSize"] as? Int == contents.count, item["@microsoft.graph.conflictBehavior"] as? String == "fail"
                else { throw OneDriveFailure.changed }
                let expiration = Date().addingTimeInterval(600).formatted(.iso8601)
                let reply = #"{"uploadUrl":"\#(address)","expirationDateTime":"\#(expiration)","nextExpectedRanges":["0-"]}"#
                return (200, Data(reply.utf8), [:])
            }
            if request.httpMethod == "PATCH", url.path == route + "/items/" + uploadedID {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"upload-item-1\"", url.query == nil,
                      let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: String],
                      fields == ["name": "Renamed.txt"], await writes.record("Renamed.txt") else { throw OneDriveFailure.changed }
                return (200, Data(renamed.utf8), [:])
            }
            if request.httpMethod == "PATCH", url.path == route + "/items/" + duplicateID {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"duplicate-item-1\"", url.query == nil,
                      let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: String],
                      fields == ["name": nestedRename], await writes.contains(duplicateName), await writes.record(nestedRename)
                else { throw OneDriveFailure.changed }
                return (200, Data(renamedDuplicate.utf8), [:])
            }
            if request.httpMethod == "DELETE", url.path == route + "/items/" + uploadedID {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"upload-item-2\"",
                      request.value(forHTTPHeaderField: "Prefer") == nil, url.query == nil, request.httpBody == nil,
                      await writes.contains("Renamed.txt"), await writes.record(trashSubmission) else { throw OneDriveFailure.changed }
                return (204, Data(), [:])
            }
            if request.httpMethod == "DELETE", url.path == route + "/items/" + duplicateID {
                guard request.value(forHTTPHeaderField: "If-Match") == "\"duplicate-item-2\"",
                      request.value(forHTTPHeaderField: "Prefer") == nil, url.query == nil, request.httpBody == nil,
                      await writes.contains(nestedRename), await writes.record(nestedTrashSubmission)
                else { throw OneDriveFailure.changed }
                return (204, Data(), [:])
            }
            guard request.httpMethod == "GET" else { throw OneDriveFailure.changed }
            if onlySharing, url.path.hasPrefix("/v1.0/me/drive/special/") {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "$select" }?.value
                guard fields?.hasSuffix(",specialFolder") == true else { throw OneDriveFailure.changed }
                await aliasReads.record()
                if url.lastPathComponent == "photos" { return (404, Data(), [:]) }
                guard url.lastPathComponent == "documents" else { throw OneDriveFailure.changed }
                let named = folder.trimmingCharacters(in: .whitespacesAndNewlines).dropLast() + #", "specialFolder":{"name":"documents"}}"#
                return (200, Data(named.utf8), [:])
            }
            if onlySharing, url.path == noteRoute + "/permissions" {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                let projection = "id,roles,inheritedFrom,expirationDateTime,hasPassword"
                let next = "https://graph.microsoft.com\(noteRoute)/permissions?$select=\(projection)&$skiptoken=generated%2Bnext"
                if url.absoluteString == next {
                    await sharingReads.record()
                    return (200, Data(#"{"@odata.nextLink":"https://graph.microsoft.com/v1.0/unused","value":[{"id":"four","roles":["read"]}]}"#.utf8), [:])
                }
                guard fields == [URLQueryItem(name: "$select", value: projection)] else {
                    throw OneDriveFailure.changed
                }
                await sharingReads.record()
                let body = """
                    {"@odata.nextLink":"\(next)",
                     "value":[{"id":"one","roles":["write","read"],"expirationDateTime":"2027-01-01T12:00:00Z","hasPassword":true},
                              {"id":"two","roles":["read"],"inheritedFrom":{},"expirationDateTime":"0001-01-01T00:00:00Z"},
                              {"id":"three","roles":["generated-other"],"shareId":"generated-sensitive-control"}]}
                    """
                return (200, Data(body.utf8), [:])
            }
            if onlySharing, url.path == noteRoute {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "$select" })?.value
                if fields?.hasSuffix(",webUrl") == true {
                    await browserAddressReads.record()
                    let count = await browserAddressReads.count
                    let address = switch count {
                    case 1, 6, 7: "https://onedrive.live.com/?id=\(personal)!102&cid=\(personal)"
                    case 2: "https://onedrive.live.com.example.test/?id=\(personal)!102"
                    case 3: "https://onedrive.live.com/?id=\(personal)!102&authkey=generated-control"
                    case 4: "https://onedrive.live.com/?id=\(personal)!105"
                    case 5: "https://onedrive.live.com/?id=\(personal)!102"
                    default: throw OneDriveFailure.unexpectedReply
                    }
                    let observed = count == 5 ? file.replacingOccurrences(of: "note-one", with: "changed") : file
                    let body = observed.trimmingCharacters(in: .whitespacesAndNewlines).dropLast() + ",\"webUrl\":\"\(address)\"}"
                    return (200, Data(body.utf8), [:])
                }
                let stale = await sharingReads.count > 2
                return (200, Data((stale ? file.replacingOccurrences(of: "note-one", with: "note-two") : file).utf8), [:])
            }
            let hasRenamed = await writes.contains("Renamed.txt")
            let hasNestedRename = await writes.contains(nestedRename)
            let isTrashed = await writes.contains(trashSubmission)
            let isNestedTrashed = await writes.contains(nestedTrashSubmission)
            if onlyFolderRename {
                let moved = await writes.contains("Planning")
                if url.path == reportFolder { return (200, Data((moved ? renamedFolder : folder).utf8), [:]) }
                if url.path == route + "/root:/Reports" { return moved ? (404, Data(), [:]) : (200, Data(folder.utf8), [:]) }
                if url.path == route + "/root:/Planning" { return moved ? (200, Data(renamedFolder.utf8), [:]) : (404, Data(), [:]) }
                if url.path == rootChildren {
                    return (200, Data("{\"value\":[\(moved ? renamedFolder : folder),\(file)]}".utf8), [:])
                }
            }
            if onlyFolderTrash {
                let trashed = await writes.contains(folderTrashSubmission)
                if [reportFolder, route + "/root:/Reports"].contains(url.path) {
                    return trashed ? (404, Data(), [:]) : (200, Data(folder.utf8), [:])
                }
                if url.path == rootChildren {
                    let members = trashed ? file : folder + "," + file
                    return (200, Data("{\"value\":[\(members)]}".utf8), [:])
                }
            }
            if url.path == rootChildren {
                await listingReads.record()
                let newItem = await writes.contains("Created") ? "," + created : ""
                let newFile = await writes.contains("Copy.txt") && !isTrashed ? "," + (hasRenamed ? renamed : uploaded) : ""
                let newDraft = await writes.contains(draftName) ? "," + draftFile : ""
                return (200, Data("{\"value\":[\(folder),\(file)\(newItem)\(newFile)\(newDraft)]}".utf8), [:])
            }
            if onlyDraftReplacement {
                if url.path == reportFolder + ":/Next.txt" { return (200, Data(nested.utf8), [:]) }
                if url.path == reportFolder + ":/" + replacementName { return (404, Data(), [:]) }
                if url.path == reportFolder + "/children", await writes.contains(replacementName) {
                    return (503, Data(), [:])
                }
            }
            if url.path == reportFolder + "/children" {
                await listingReads.record()
                let created = await writes.contains("Nested Folder") ? "," + nestedCreated : ""
                let copied = await writes.contains(duplicateName) && !isNestedTrashed
                    ? "," + (hasNestedRename ? renamedDuplicate : duplicate) : ""
                return (200, Data("{\"value\":[\(nested)\(created)\(copied)]}".utf8), [:])
            }
            if url.path == reportFolder + ":/Nested Folder" {
                return await writes.contains("Nested Folder") ? (200, Data(nestedCreated.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == route + "/root:/Created" {
                return await writes.contains("Created") ? (200, Data(created.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == route + "/root:/Unconfirmed" { return (404, Data(), [:]) }
            if url.path == route + "/root:/Copy.txt" {
                return await writes.contains("Copy.txt") && !hasRenamed ? (200, Data(uploaded.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == route + "/root:/Renamed.txt" {
                return hasRenamed && !isTrashed ? (200, Data(renamed.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == route + "/items/" + uploadedID, hasRenamed {
                return isTrashed ? (404, Data(), [:]) : (200, Data(renamed.utf8), [:])
            }
            if url.path == route + "/root:/" + draftName || url.path == route + "/items/" + draftID {
                return await writes.contains(draftName) ? (200, Data(draftFile.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == reportFolder + ":/" + duplicateName {
                return await writes.contains(duplicateName) && !hasNestedRename ? (200, Data(duplicate.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == reportFolder + ":/" + nestedRename {
                return hasNestedRename && !isNestedTrashed ? (200, Data(renamedDuplicate.utf8), [:]) : (404, Data(), [:])
            }
            if url.path == route + "/items/" + duplicateID {
                return await writes.contains(duplicateName) && !isNestedTrashed
                    ? (200, Data((hasNestedRename ? renamedDuplicate : duplicate).utf8), [:]) : (404, Data(), [:])
            }
            if [media, route + "/items/\(uploadedID)/content", route + "/items/\(draftID)/content",
                route + "/items/\(duplicateID)/content"].contains(url.path) {
                return (302, Data(), ["Location": contentAddress])
            }
            if url.path == versionsRoute + "/3.0/content" { return (302, Data(), ["Location": earlierAddress]) }
            if onlyLargeDownload, url.path == route + "/items/" + checkedFile, await contentReads.count > 0 {
                try await downloadReadback.waitForRelease()
            }
            if earlier, url.path == versionsRoute + "/3.0", await historicalReads.count > 0 {
                try await downloadReadback.waitForRelease()
            }
            guard let reply = replies[url.path] else { throw OneDriveFailure.unexpectedReply }
            return (200, Data(reply.utf8), [:])
        }
        let session = OneDriveSession(generatedRequest: transport)
        let consent = try OneDriveConsent.generated(allowingChanges: !onlyLargeDownload)
        let initial = try await session.connect(consent.consent, callback: consent.callback, nickname: "  Family archives  ")
        let localTab = browser.activeID
        try require(ApplicationOneDrive.shared.installGenerated(session, page: initial, in: browser), "The OneDrive tab did not open")
        let tab = browser.activeID
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        try require(browser.tabs[browser.activeIndex].displayName == "Family archives"
            && browser.cloudStorageLocationRows.contains { $0.location == .oneDrive(initial.folder) && $0.title == "Family archives" },
            "The connected OneDrive tab and Network Storage row did not adopt the nickname")
        try require(browser.isRemoteLocation && browser.location.directoryURL == nil && browser.activeFileView === owner.table
            && owner.table.numberOfRows == 2 && browser.statusContext.stringValue == "OneDrive · Connected as Generated Account · Personal drive"
            && browser.statusStorage.usage == .init(used: 2500, limit: 10000),
            "The OneDrive page did not reach the native browser")
        if onlyVersionReport {
            try await verifyOneDriveStorage(in: browser, owner: owner)
            let recycleBin = "Recycle Bin · " + FileSizeText.string(420)
            try require(browser.statusContextMetrics.stringValue == recycleBin, "Show the reported Recycle Bin bytes beside quota")
            guard let folderIndex = initial.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(folderIndex)
            browser.openSelection(nil)
            try await wait("Open the generated OneDrive Reports folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            var received = false
            owner.versionChoiceForVerification = { history, view in
                received = history.versions.first?.modifiedBy == "Example Editor"
                    && history.versions.count == 1 && find("Compare to Current", in: view) != nil
                return nil
            }
            defer { owner.versionChoiceForVerification = nil }
            try require(browser.statusContextMetrics.isHidden, "Hide account-only facts when a file is selected")
            browser.showOneDriveVersionHistory(nil)
            try await wait("Show the native reported versions") { !owner.isLoading && received }
            try require(browser.statusContextMetrics.stringValue == "1 earlier version shown"
                && browser.statusContextButton.title == "Version History…", "Pin the version count beside the selected file")
            owner.listing.selectSourceIndices([])
            try require(browser.statusContextMetrics.stringValue == recycleBin, "Restore the quota detail for an unselected folder")
            let counts = await (contentReads.count, historicalReads.count, writes.names)
            try require(counts == (0, 0, []), "Cancel the version sheet without reading or writing contents")
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            try require(browser.activeID == localTab, "Return from the closed OneDrive tab")
            return
        }
        if onlyVersionRestore {
            let state = root.appendingPathComponent("onedrive-restore-state", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            let history = OneDrivePublicationHistory(stateDirectory: state)
            owner.publicationHistoryForVerification = history
            guard let folderIndex = initial.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(folderIndex)
            browser.openSelection(nil)
            try await wait("Open the binary file’s OneDrive folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            guard let item = owner.table.contextMenuProvider?()?.item(withTitle: "Restore Earlier OneDrive Version…"),
                  let action = item.action else { throw Failure.missingButton }
            var eligible = false
            func hasRestore(_ view: NSView) -> Bool {
                if let button = view as? NSButton, button.title == "Restore Version" { return button.isEnabled }
                return view.subviews.contains { hasRestore($0) }
            }
            owner.versionRestoreChoiceForVerification = { report, view in
                eligible = report.fileName == selectedName && !report.canCompare && report.canRestore
                    && report.versions.count == 1 && report.versions.first?.byteCount == Int64(earlierContents.count)
                    && hasRestore(view)
                return nil
            }
            try require(NSApp.sendAction(action, to: item.target, from: item), "Open OneDrive version restore review")
            try await wait("Cancel the stored version restore") { !owner.isLoading }
            guard let page = owner.page else { throw Failure.invalid }
            let records = try await session.pendingPublications(in: page, history: history)
            let counts = await (contentReads.count, historicalReads.count, writes.names)
            try require(eligible && records.isEmpty && counts.0 == 0 && counts.1 == 0 && counts.2.isEmpty,
                "A binary version could not be reviewed, or Cancel read or changed its contents")
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession, "The OneDrive restore session did not drain")
            return
        }
        if onlyLargeDownload {
            guard let index = initial.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            browser.openSelection(nil)
            try await wait("Open the large OneDrive file’s parent") { owner.page?.folder.name == "Reports" && !owner.isLoading }
            try await verifyLargeOneDriveDownload(owner, in: browser, root: root, bytes: earlier ? earlierContents : contents,
                reads: earlier ? historicalReads : contentReads, readback: downloadReadback, earlier: earlier)
            let otherReads = earlier ? contentReads : historicalReads
            try require(await otherReads.count == 0, "OneDrive read an unselected revision")
            try require(await writes.names.isEmpty, "OneDrive received a provider write during a read-only download")
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession, "The OneDrive download session did not drain")
            return
        }
        if onlyFolderTrash {
            let state = root.appendingPathComponent("onedrive-folder-trash-state", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            let history = OneDrivePublicationHistory(stateDirectory: state)
            owner.publicationHistoryForVerification = history
            guard let index = initial.items.firstIndex(where: { $0.isFolder && $0.name == "Reports" })
            else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            try await verifyProviderTrash(in: browser, table: owner.table, title: "Move to OneDrive Recycle Bin…",
                submitted: { await writes.contains(folderTrashSubmission) }, idle: { !owner.isLoading },
                absent: { owner.page?.items.contains(where: { $0.name == "Reports" }) == false })
            guard let latest = owner.page else { throw Failure.invalid }
            let pending = try await session.pendingPublications(in: latest, history: history)
            let counts = await (writes.names, contentReads.count, historicalReads.count)
            try require(latest.items.map(\.name) == ["Note.txt"] && pending.isEmpty
                && counts.0 == [folderTrashSubmission] && counts.1 == 0 && counts.2 == 0,
                "OneDrive folder recycling submitted another write, opened a body or retained a confirmed review")
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession,
                "The OneDrive folder Trash session did not drain")
            return
        }
        if onlySharing {
            let state = root.appendingPathComponent("onedrive-sharing-state", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.publicationHistoryForVerification = .init(stateDirectory: state)
            guard let selectedFolder = initial.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(selectedFolder)
            guard let info = owner.table.contextMenuProvider?()?.item(withTitle: "Get Info"), let inspect = info.action
            else { throw Failure.missingButton }
            try require(browser.statusContextMetrics.stringValue.contains("1 item in folder")
                && NSApp.sendAction(inspect, to: info.target, from: info), "Show the checked OneDrive child count")
            try await wait("Show OneDrive folder info") { browser.viewIfLoaded?.window?.attachedSheet != nil }
            guard let properties = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
                  let close = find("Done", in: properties) else { throw Failure.missingButton }
            let infoText = UIVerification.viewTree(from: properties).compactMap { ($0 as? NSTextField)?.stringValue }
            try require(infoText.contains(where: { $0.contains("1 item in folder (reported by OneDrive)") }),
                "Folder Properties lost the reported direct-child count")
            close.performClick(nil)
            try await wait("Return to the OneDrive folder") { browser.viewIfLoaded?.window?.attachedSheet == nil }
            owner.table.deselectAll(nil)
            try require(!browser.statusContextMetrics.stringValue.contains("item in folder"), "Folder metrics leaked to the next selection")
            let aliasAction = #selector(BrowserViewController.openSpecialFolderInOneDrive(_:))
            var menu = BrowserMenus.menu(.go, target: browser).item(withTitle: "OneDrive Folders")?.submenu
            guard let documents = menu?.item(withTitle: "Documents"), documents.action == aliasAction,
                  browser.validateMenuItem(documents) else { throw Failure.missingButton }
            try require(NSApp.sendAction(aliasAction, to: browser, from: documents), "Open Documents through its native OneDrive alias")
            try await wait("Open the checked alias in its existing tab") {
                !owner.isLoading && owner.page?.folder.name == "Reports" && owner.page?.items.map(\.name) == ["Next.txt"]
            }
            try require(browser.activeID == tab && browser.tabs[browser.activeIndex].canGoBack
                && owner.page?.path.map(\.name) == ["OneDrive", "Reports"], "Use the existing account and the provider’s actual name")
            browser.goBack(nil)
            try await wait("Return to the previous checked OneDrive folder") { !owner.isLoading && owner.page?.folder.isRoot == true }
            let recovered = owner.page?.id
            menu = BrowserMenus.menu(.go, target: browser).item(withTitle: "OneDrive Folders")?.submenu
            guard let missing = menu?.item(withTitle: "Photos"), missing.action == aliasAction else { throw Failure.missingButton }
            try require(NSApp.sendAction(aliasAction, to: browser, from: missing), "Check the missing OneDrive folder")
            try await wait("Keep the current folder when the alias is missing") {
                !owner.isLoading && owner.notice == OneDriveFailure.specialFolderUnavailable.userMessage
            }
            let aliasCounts = await (aliasReads.count, contentReads.count, writes.names)
            try require(owner.page?.id == recovered && aliasCounts.0 == 3 && aliasCounts.1 == 0 && aliasCounts.2.isEmpty,
                "The alias read changed the current page, read a body, or sent a write")
            guard let note = initial.items.firstIndex(where: { $0.name == "Note.txt" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(note)
            browser.focusBrowserContent()
            let open = #selector(BrowserViewController.openOneDriveInBrowser(_:))
            guard let link = BrowserMenus.commandItem(open, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(link) else { throw Failure.missingButton }
            var opened: [URL] = []
            owner.browserAddressForVerification = { opened.append($0) }
            try require(NSApp.sendAction(open, to: browser, from: link), "Request one checked browser address")
            try await wait("Hand off the selected OneDrive address") { !owner.isLoading && opened.count == 1 }
            let address = opened.first.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            try require(address?.scheme == "https" && address?.host == "onedrive.live.com" && address?.queryItems == [
                .init(name: "cid", value: personal), .init(name: "id", value: "\(personal)!102")
            ], "The browser handoff was not bound to the selected Microsoft item")
            for failure in [OneDriveFailure.unverifiedBrowserAddress, .unverifiedBrowserAddress, .unverifiedBrowserAddress, .changed] {
                try require(NSApp.sendAction(open, to: browser, from: link), "Request a generated refusal control")
                try await wait("Refuse the unchecked OneDrive link") { !owner.isLoading && owner.notice == failure.userMessage }
            }
            let requests = await browserAddressReads.count
            try require(opened.count == 1 && requests == 5, "A forbidden link reached the browser")
            let privateBoard = NSPasteboard(name: .init("Traverse.OneDrive.Generated.\(UUID().uuidString)"))
            let previousBoard = browser.transferPasteboard, previousWriter = browser.clipboardWriter
            browser.transferPasteboard = privateBoard
            browser.clipboardWriter = { BrowserClipboard.publish($0, urls: $1, to: privateBoard) }
            defer {
                browser.transferPasteboard = previousBoard
                browser.clipboardWriter = previousWriter
                privateBoard.releaseGlobally()
            }
            guard let copy = owner.table.contextMenuProvider?()?.item(withTitle: "Copy OneDrive Link"), let copyAction = copy.action else {
                throw Failure.missingButton
            }
            try require(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Copy the checked provider address")
            try await wait("Copy the checked link without opening the browser") {
                !owner.isLoading && owner.notice == "Copied the OneDrive link."
            }
            try require(opened.count == 1 && privateBoard.string(forType: .string) == opened[0].absoluteString,
                "Copy failed to use the same checked address as Open in OneDrive")
            try require(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Check clipboard change during link read")
            try require(BrowserClipboard.write("New clipboard item", urls: [], to: privateBoard), "Change the generated clipboard")
            try await wait("Retain the newer clipboard item") {
                !owner.isLoading && owner.notice?.contains("clipboard changed") == true
            }
            try require(privateBoard.string(forType: .string) == "New clipboard item", "An old provider result replaced the clipboard")
            let action = #selector(BrowserViewController.showOneDriveSharing(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  browser.validateMenuItem(item) else { throw Failure.missingButton }
            try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the metadata-only sharing action")
            try await wait("Show selected OneDrive sharing") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView.map { find("Done", in: $0) != nil } == true
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView, let done = find("Done", in: view)
            else { throw Failure.missingButton }
            let text = UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
            try require(text.contains("Sharing for Note.txt") && text.contains("4 visible sharing entries")
                && text.contains("1 reported as inherited") && text.contains("Some sharing entries could not be checked.")
                && text.contains("1 with an expiration date") && text.contains("1 reported as password-protected")
                && text.contains("Earliest reported expiration")
                && browser.statusContextMetrics.stringValue.contains("Earliest reported sharing expiry")
                && !text.contains("generated-sensitive-control"), "Report both checked pages without exposing a token or following an unrelated address")
            done.performClick(nil)
            try await wait("Return to the checked OneDrive folder") { browser.viewIfLoaded?.window?.attachedSheet == nil && !owner.isLoading }
            try require(NSApp.sendAction(action, to: browser, from: item), "Dispatch the changed-item check")
            try await wait("Refuse a permission result for a changed item") { !owner.isLoading && owner.notice == OneDriveFailure.changed.userMessage }
            let counts = await (sharingReads.count, contentReads.count, historicalReads.count)
            try require(browser.viewIfLoaded?.window?.attachedSheet == nil && counts.0 == 3 && counts.1 == 0 && counts.2 == 0
                && !browser.statusContextMetrics.stringValue.contains("Earliest reported sharing expiry"),
                "The stale read showed a sheet, opened content, or issued more permission requests")
            return
        }
        if onlyFolderRename {
            let state = root.appendingPathComponent("onedrive-folder-rename-activity", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.publicationHistoryForVerification = .init(stateDirectory: state)
            owner.listing.selectSourceIndex(0)
            browser.focusBrowserContent()
            try await verifyOneDriveRename(in: browser, owner: owner, writes: writes, from: "Reports", to: "Planning", expected: ["Planning"])
            try require(await contentReads.count == 0, "Renaming a folder downloaded a child")
            browser.openSelection(nil)
            try await wait("Open the provider-verified renamed folder") { !owner.isLoading && owner.page?.folder.name == "Planning" }
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession, "OneDrive folder rename did not drain")
            return
        }
        try require(browser.commandEnabled(#selector(BrowserViewController.focusFilter(_:))) && browser.filterField.isEnabled,
            "A loaded OneDrive folder could not filter its names")
        browser.setRemoteLoadedQuery("NOTE")
        try require(owner.table.numberOfRows == 1 && owner.page?.id == initial.id
            && browser.status.stringValue.contains("1 of 2 loaded items shown"), "OneDrive name filtering replaced the loaded page")
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.editTextInTraverse(_:))),
            "The visible OneDrive row acquired the action of a filtered-out item")
        browser.setRemoteLoadedQuery("")
        try require(owner.table.numberOfRows == 2 && owner.table.selectedRow == 1,
            "Clearing the OneDrive name filter failed to preserve the exact selected row")
        try await verifyOneDriveStorage(in: browser, owner: owner)
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("OneDrive checked child") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        try require(owner.table.numberOfRows == 1 && browser.breadcrumbLocations.count == 2
            && browser.commandEnabled(#selector(BrowserViewController.goUp(_:))) && owner.page?.canCreateFolder == true
            && owner.storageStatus?.remaining == 50 && browser.statusStorage.usage?.reportedAvailable == 50,
            "OneDrive child lost its checked route, inherited quota display or lacked checked folder admission")
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.downloadOneDriveSelection(_:))),
            "The checksummed OneDrive file did not admit a download")
        browser.openSelection(nil)
        try await wait("OneDrive checked text snapshot") { owner.verifiedSnapshotContents?.encoded == contents && !owner.isLoading }
        guard let draftPage = owner.page, let original = draftPage.items.first(where: { $0.name == "Next.txt" }),
              let staleRead = owner.draftOriginalReader(original, in: draftPage.folder) else { throw Failure.invalid }
        let draftOrigin = OneDriveDraftOrigin(tab: owner, folder: draftPage.folder, original: original, offersPublishing: true)
        let originalComparison = draftOrigin.originalComparison()
        let replacement: EditorConnectedDraft.OriginalSave?
        if onlyDraftReplacement {
            let state = root.appendingPathComponent("onedrive-draft-replacement", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.publicationHistoryForVerification = .init(stateDirectory: state)
            try require(draftPage.canReplaceTextDraft(original) && owner.canPublishDraft(in: draftPage.folder),
                "The OneDrive fixture needs a checked revision and owned private activity")
            replacement = draftOrigin.editorDraft.originalSave
            try require(replacement?.isAvailable() == true && replacement?.title == "Replace OneDrive File…",
                "The checked Development draft did not offer an explicit replacement review")
        } else {
            replacement = nil
        }
        let checkedOriginal = try await originalComparison.read()
        try require(checkedOriginal.encoded == contents && !owner.isLoading, "The OneDrive draft could not read the same original")
        owner.refresh()
        try await wait("OneDrive original folder relisting") { !owner.isLoading && owner.page?.id != draftPage.id }
        if let replacement {
            try require(!replacement.isAvailable(), "The replacement action adopted a new listing for the old editor capture")
        }
        do {
            _ = try await staleRead()
            throw Failure.invalid
        } catch OneDriveFailure.changed {}
        let refreshedOriginal = try await originalComparison.read()
        try require(refreshedOriginal.encoded == contents && originalComparison.isAvailable(),
            "OneDrive did not admit the same checked original from the new listing")
        if onlyDraftReplacement {
            try require(await writes.names.isEmpty, "Checking and retiring the replacement action wrote to OneDrive")
            guard let currentPage = owner.page, let currentItem = currentPage.items.first(where: { $0.name == original.name }),
                  let window = browser.viewIfLoaded?.window, let history = owner.publicationHistoryForVerification else {
                throw Failure.invalid
            }
            let fresh = OneDriveDraftOrigin(tab: owner, folder: currentPage.folder, original: currentItem, offersPublishing: true).editorDraft
            guard let save = fresh.originalSave else { throw Failure.invalid }
            let edited = try TextDocumentValue.original(replacementBytes)
            func submit(_ title: String, contents: TextDocumentValue) async throws -> String? {
                let task = Task { try await save.save(contents, window, { true }) }
                do {
                    try await wait("Show the checked OneDrive replacement") { window.attachedSheet != nil }
                    guard let button = find(title, in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
                    button.performClick(nil)
                    return try await task.value
                } catch {
                    task.cancel()
                    _ = await task.result
                    throw error
                }
            }
            let cancelled = try await submit("Cancel", contents: edited), cancelledWrites = await writes.names
            try require(cancelled == nil && cancelledWrites.isEmpty && save.isAvailable(),
                "Cancel should leave the checked draft available and send no provider change")
            let unchanged = try await submit("Replace File", contents: refreshedOriginal)
            let unchangedWrites = await writes.names
            try require(unchanged == "Your draft already matches the OneDrive file." && unchangedWrites.isEmpty
                && owner.page?.id == currentPage.id && save.isAvailable(),
                "An unchanged draft should use no provider mutation and remain available")
            let result = try await submit("Replace File", contents: edited)
            let records = try await session.pendingPublications(in: currentPage, history: history)
            try require(result?.contains("Check the edited copy in OneDrive Activity") == true
                && owner.page?.id == currentPage.id && owner.canReplaceDraft(currentItem, in: currentPage.folder)
                && !save.isAvailable() && fresh.publication?.isAvailable() == true
                && records.map(\.name) == [replacementName],
                "Retain the temporary copy receipt and retire the original action even if listing fails")
            do {
                _ = try await save.save(edited, window, { true })
                throw Failure.invalid
            } catch OneDriveFailure.changed {}
            try require(await writes.names == [replacementName], "The old draft resubmitted or requested retirement of the original")
            browser.closeTab(id: tab)
            await ApplicationOneDrive.shared.closeAndDrain()
            return
        }
        guard let freshIndex = owner.page?.items.firstIndex(where: { $0.name == original.name }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(freshIndex)
        try await verifyProviderLocalDraft(in: browser, root: root, contents: contents) { !owner.isLoading }
        guard let noteName = owner.page?.items.first?.name else { throw Failure.invalid }
        try await verifyProviderCopyToLocalPane(in: browser, root: root, name: noteName, contents: contents) { !owner.isLoading }
        try await verifySingleCloudFileDrop(in: browser, listing: owner.listing, source: owner.localFileDrag, root: root,
            provider: "OneDrive", sourceIndex: 0, name: noteName, bytes: contents, readCount: { await contentReads.count }, settled: { !owner.isLoading }) {
                owner.notice
            }
        browser.selectTab(localTab)
        try require(browser.activeID == localTab && browser.cloudStorageLocationRows.contains { $0.location == .oneDrive(initial.folder) }
            && browser.focusCloudStorageLocation(.oneDrive(initial.folder)) && browser.activeID == tab,
            "Locations did not switch to the existing OneDrive tab")
        try await wait("OneDrive Locations preserves the current folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        browser.goBack(nil)
        try await wait("OneDrive Back") { owner.page?.folder.isRoot == true && !owner.isLoading }
        browser.goForward(nil)
        try await wait("OneDrive Forward") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        browser.goUp(nil)
        try await wait("OneDrive Up") { owner.page?.folder.isRoot == true && !owner.isLoading }
        try await verifyOneDriveFolderCreate(in: browser, owner: owner, root: root, session: session, writes: writes)
        try require(owner.storageStatus?.remaining == 50 && browser.statusStorage.usage?.reportedAvailable == 50,
            "Refreshing the OneDrive folder cleared the last checked account report")
        try await verifyOneDriveUpload(in: browser, owner: owner, root: root, contents: contents, writes: writes)
        try await verifyOneDriveRename(in: browser, owner: owner, writes: writes)
        try await verifyOneDriveNestedFolder(in: browser, owner: owner, writes: writes)
        guard let note = owner.page?.items.firstIndex(where: { $0.name == "Next.txt" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: note), byExtendingSelection: false)
        var choseEarlier = false
        owner.versionChoiceForVerification = { report, _ in
            guard report.fileName == "Next.txt", report.canCompare, report.versions.count == 1,
                  let saved = report.versions.first, saved.canReadText else { return nil }
            choseEarlier = true
            return .init(id: saved.id, action: .compare)
        }
        defer { owner.versionChoiceForVerification = nil }
        let versionCommand = #selector(BrowserViewController.showOneDriveVersionHistory(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let versionItem = BrowserMenus.commandItem(versionCommand, in: fileMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(versionItem) && NSApp.sendAction(versionCommand, to: browser, from: versionItem),
            "OneDrive Version History did not bind to the checked file")
        try await wait("OneDrive saved and current comparison") {
            !owner.isLoading && owner.verifiedVersionComparison?.changes.isEmpty == false
        }
        try require(choseEarlier && owner.notice?.contains("saved and current") == true,
            "OneDrive did not present a comparison of the chosen earlier version")
        owner.versionChoiceForVerification = { report, view in
            guard let version = report.versions.first, version.canDownload else { return nil }
            return choosesCloudVersionDownload(version.id, in: view)
        }
        try await verifyCloudVersionDownload(in: browser, root: root, action: versionCommand, bytes: earlierContents, reads: historicalReads,
            page: { owner.page?.id }, settled: { !owner.isLoading }, status: { owner.notice }) {
                owner.versionDownloadDestinationForVerification = $0
            }
        guard let visitedReports = owner.page?.folder else { throw Failure.invalid }
        browser.goUp(nil)
        try await wait("OneDrive root before Trash") { owner.page?.folder.isRoot == true && !owner.isLoading }
        guard let trashIndex = owner.page?.items.firstIndex(where: { $0.name == "Renamed.txt" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: trashIndex), byExtendingSelection: false)
        try await verifyProviderTrash(in: browser, table: owner.table, title: "Move to OneDrive Recycle Bin…",
            submitted: { await writes.contains(trashSubmission) },
            idle: { !owner.isLoading }, absent: { owner.page?.items.contains(where: { $0.name == "Renamed.txt" }) == false })
        try require(owner.page?.items.contains(where: { $0.name == "Note.txt" }) == true,
            "OneDrive deleted an unselected file")
        try await verifyOneDriveDraftPublication(in: browser, owner: owner, contents: contents, name: draftName,
            differentFolder: visitedReports, writes: writes)
        try await verifyOneDriveNameSearch(in: browser, owner: owner, listingReads: listingReads)
        owner.listing.selectSourceIndex(0)
        try require(!owner.canDuplicateSelectedFile, "A OneDrive search row had Duplicate authority")
        browser.openSelection(nil)
        try await wait("OneDrive containing folder for Duplicate") {
            !owner.isLoading && owner.page?.folder.name == "Reports" && owner.listing.selectedSourceIndex != nil
        }
        try await verifyOneDriveDuplicate(in: browser, owner: owner, reads: contentReads, writes: writes, name: duplicateName)
        try await verifyOneDriveNestedRename(in: browser, owner: owner, reads: contentReads, writes: writes,
            original: duplicateName, newName: nestedRename)
        let readsBeforeNestedTrash = await contentReads.count
        try await verifyProviderTrash(in: browser, table: owner.table, title: "Move to OneDrive Recycle Bin…",
            submitted: { await writes.contains(nestedTrashSubmission) }, idle: { !owner.isLoading },
            absent: { owner.page?.items.contains(where: { $0.name == nestedRename }) == false })
        let readsAfterNestedTrash = await contentReads.count
        try require(owner.page?.folder == visitedReports && owner.page?.items.contains(where: { $0.name == "Next.txt" }) == true
            && readsAfterNestedTrash == readsBeforeNestedTrash, "Nested OneDrive Trash changed the folder, another file or read file data")
        let captured = try WorkspaceSession.capture(browser.tabs, activeID: tab)
        try require(captured.tabs.count == browser.tabs.count - 1, "A live OneDrive route escaped into workspace restore data")
        let tabsBeforeReconnect = browser.tabs.count
        ApplicationOneDrive.shared.disconnect(owner)
        try require(!owner.isConnected && owner.page == nil && owner.table.numberOfRows == 0,
            "OneDrive exposed stale rows after disconnect")
        guard let heldVisit = OneDriveReconnectVisit(from: browser) else { throw Failure.invalid }
        let reconnectPanel = try await ApplicationOneDrive.shared.verifyConnectionSurface(settings: browser.settings,
            capture: root.appendingPathComponent("reconnect-connection.png"), replacing: heldVisit)
        try require(reconnectPanel, "OneDrive didn't offer a native reconnect form")
        let nextConsent = try OneDriveConsent.generated(allowingChanges: true)
        let nextSession = OneDriveSession(generatedRequest: transport)
        let nextPage = try await nextSession.connect(nextConsent.consent, callback: nextConsent.callback, matching: heldVisit.identity)
        browser.selectTab(localTab)
        try require(!ApplicationOneDrive.shared.installGenerated(nextSession, page: nextPage, in: browser, replacing: heldVisit),
            "OneDrive reconnected in another tab")
        browser.selectTab(tab)
        guard let currentVisit = OneDriveReconnectVisit(from: browser) else { throw Failure.invalid }
        try require(ApplicationOneDrive.shared.installGenerated(nextSession, page: nextPage, in: browser, replacing: currentVisit)
            && browser.activeID == tab && browser.tabs.count == tabsBeforeReconnect
            && browser.currentOneDriveTab?.page?.folder == nextPage.folder && !browser.tabs[browser.activeIndex].canGoBack
            && browser.tabs[browser.activeIndex].displayName == "Family archives",
            "OneDrive did not reopen the same account at its new root in the original tab")
        browser.closeTab(id: tab)
        await ApplicationOneDrive.shared.closeAndDrain()
        try require(browser.activeID == localTab && !ApplicationOneDrive.shared.hasManagedSession,
            "Closing OneDrive did not release its connection")
    }

    private static func verifyOneDriveDuplicate(in browser: BrowserViewController, owner: OneDriveTabController,
        reads: GeneratedProviderBodyReads, writes: GeneratedWebDAVFolderCreates, name: String) async throws {
        let command = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        try require(item.title == "Duplicate…" && browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: "Duplicate…") != nil,
            "OneDrive Duplicate was missing from a checked file")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let before = await reads.count, earlierWrites = await writes.names
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "OneDrive Duplicate did not dispatch")
        try await wait("OneDrive Duplicate Cancel") { !owner.isLoading }
        let afterCancel = await reads.count, cancelledWrites = await writes.names
        try require(afterCancel == before && cancelledWrites == earlierWrites, "Cancelling Duplicate read or published cloud data")
        browser.operationNamePrompt = { title, suggested in title == "Duplicate in OneDrive" && suggested == name ? name : nil }
        browser.duplicateSelection(nil)
        try await wait("OneDrive exact Duplicate") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == name }) == true
        }
        let afterCopy = await reads.count, newWrites = await writes.names
        try require(afterCopy == before + 2 && newWrites == earlierWrites + [name]
            && owner.page?.items.contains(where: { $0.name == "Next.txt" }) == true && owner.notice == "Duplicated in OneDrive.",
            "Duplicate did not independently read the copy or preserve the checked original")
    }

    private static func verifyOneDriveNestedRename(in browser: BrowserViewController, owner: OneDriveTabController,
        reads: GeneratedProviderBodyReads, writes: GeneratedWebDAVFolderCreates, original: String, newName: String) async throws {
        guard let page = owner.page, let index = page.items.firstIndex(where: { $0.name == original }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(index)
        let action = #selector(BrowserViewController.renameSelection(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: fileMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && owner.table.contextMenuProvider?()?.item(withTitle: "Rename…") != nil,
            "The nested OneDrive file did not offer its checked rename")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let before = await reads.count, earlierWrites = await writes.names
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Could not dispatch a nested OneDrive rename")
        try await wait("Cancel the nested OneDrive rename") { !owner.isLoading }
        try require(await writes.names == earlierWrites, "A cancelled nested rename made a provider change")
        browser.operationNamePrompt = { title, initial in title == "Rename in OneDrive" && initial == original ? newName : nil }
        browser.renameSelection(nil)
        try await wait("Verify the nested OneDrive rename") { !owner.isLoading && owner.notice == "Renamed in OneDrive." }
        let after = await reads.count, changed = await writes.names
        guard let current = owner.page, let selected = owner.listing.selectedSourceIndex, current.items.indices.contains(selected)
        else { throw Failure.invalid }
        try require(current.folder == page.folder && current.items[selected].name == newName
            && current.items.contains(where: { $0.name == "Next.txt" })
            && !current.items.contains(where: { $0.name == original })
            && before == after && changed == earlierWrites + [newName], "Nested rename changed bytes or another item")
    }

    private static func verifyOneDriveNameSearch(in browser: BrowserViewController, owner: OneDriveTabController,
                                                  listingReads: GeneratedProviderBodyReads) async throws {
        let action = #selector(BrowserViewController.findNamesInOneDrive(_:))
        let menu = BrowserMenus.menu(.go, target: browser)
        try require(menu.item(withTitle: "Find by Name in OneDrive…")?.action == action && browser.commandEnabled(action),
            "OneDrive did not expose its filename search")
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let before = await listingReads.count
        browser.operationNamePrompt = { _, _ in nil }
        browser.findNamesInOneDrive(nil)
        try await wait("OneDrive name search Cancel") { !owner.isLoading }
        try require(await listingReads.count == before, "Cancelling OneDrive name search visited a folder")
        browser.operationNamePrompt = { _, _ in "nEXT.txt" }
        browser.findNamesInOneDrive(nil)
        try await wait("OneDrive name search results") { owner.page?.folder.nameSearch == "nEXT.txt" && !owner.isLoading }
        try require(owner.page?.items.map(\.name) == ["Next.txt"] && !owner.canCreateFolder && !owner.canFindNames
            && browser.statusContextButton.title == "Back to Folder", "OneDrive name search did not isolate checked metadata results")
        owner.listing.selectSourceIndex(0)
        try require(owner.table.contextMenuProvider?()?.item(withTitle: "Show in Folder") != nil && !owner.canDownload
            && !owner.canEditLocalCopy && !owner.canMoveSelectedItemToTrash,
            "A OneDrive search row took on file authority")
        browser.openSelection(nil)
        try await wait("OneDrive checked containing folder") {
            owner.page?.folder.name == "Reports" && !owner.isLoading && owner.table.numberOfSelectedRows == 1
        }
        guard let selected = owner.listing.selectedSourceIndex, let page = owner.page, page.items.indices.contains(selected) else {
            throw Failure.invalid
        }
        try require(owner.canDownload && page.items[selected].name == "Next.txt",
            "OneDrive did not select the same item in its fresh folder")
        browser.goBack(nil)
        try await wait("Back to OneDrive search") { owner.page?.folder.nameSearch == "nEXT.txt" && !owner.isLoading }
    }

    static func verifyOneDriveCreateText(in browser: BrowserViewController, root: URL) async throws {
        let drive = "A1110FF6690", name = "Blank Text.txt"
        let drivePath = "/v1.0/drives/\(drive)", rootID = "\(drive)!100", itemID = "\(drive)!102"
        let rootPath = drivePath + "/root", parentPath = drivePath + "/items/" + rootID
        let itemPath = drivePath + "/items/" + itemID, mediaAddress = "https://generated.files.1drv.com/checked-empty?token=fixture"
        let rootItem = #"{"id":"\#(rootID)","name":"root","folder":{},"root":{}}"#
        let zeroHash = Data(count: 20).base64EncodedString()
        let file = """
            {"id":"\(itemID)","name":"\(name)","size":0,"eTag":"empty-item","cTag":"empty-data",
             "file":{"hashes":{"quickXorHash":"\(zeroHash)"}},"parentReference":{"id":"\(rootID)","driveId":"\(drive)"}}
            """
        let writes = GeneratedWebDAVFolderCreates(), checks = GeneratedProviderBodyReads()
        let session = OneDriveSession(generatedRequest: { request, limit in
            guard let url = request.url else { throw OneDriveFailure.changed }
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            if url.host == "login.microsoftonline.com", request.httpMethod == "POST", bearer == nil {
                return (200, Data(#"{"token_type":"Bearer","scope":"Files.ReadWrite","expires_in":900,"access_token":"generated-token"}"#.utf8), [:])
            }
            if url.absoluteString == mediaAddress, request.httpMethod == "GET", bearer == nil, limit == 0 {
                await checks.record()
                return (200, Data(), ["Content-Length": "0"])
            }
            guard url.host == "graph.microsoft.com", bearer == "Bearer generated-token" else { throw OneDriveFailure.changed }
            if request.httpMethod == "PUT", url.path == parentPath + ":/" + name + ":/content" {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                guard query == [URLQueryItem(name: "@microsoft.graph.conflictBehavior", value: "fail")],
                      request.value(forHTTPHeaderField: "If-None-Match") == "*", request.httpBody == Data(),
                      await writes.record(name) else { throw OneDriveFailure.changed }
                return (201, Data(file.utf8), [:])
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw OneDriveFailure.changed }
            let published = await writes.contains(name)
            switch url.path {
            case "/v1.0/me/drives":
                return (200, Data(#"{"value":[{"id":"\#(drive)","driveType":"personal"}]}"#.utf8), [:])
            case rootPath: return (200, Data(rootItem.utf8), [:])
            case parentPath + "/children": return (200, Data("{\"value\":[\(published ? file : "")]}".utf8), [:])
            case rootPath + ":/" + name, itemPath: return published ? (200, Data(file.utf8), [:]) : (404, Data(), [:])
            case itemPath + "/content" where published: return (302, Data(), ["Location": mediaAddress])
            default: throw OneDriveFailure.unexpectedReply
            }
        })
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let initial = try await session.connect(consent.consent, callback: consent.callback)
        try require(ApplicationOneDrive.shared.installGenerated(session, page: initial, in: browser), "Install the generated OneDrive tab")
        guard let owner = browser.currentOneDriveTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("onedrive-empty-text-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = OneDrivePublicationHistory(stateDirectory: state)
        owner.publicationHistoryForVerification = history
        let previousPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previousPrompt }
        let action = #selector(BrowserViewController.createTextFile(_:))
        browser.focusBrowserContent()
        try require(browser.commandEnabled(action), "OneDrive omitted the native New File command")
        browser.operationNamePrompt = { _, _ in nil }
        browser.createTextFile(nil)
        try await wait("Cancel the new OneDrive text file") { !owner.isLoading }
        try require(await writes.names.isEmpty && owner.page?.items.isEmpty == true, "Cancel created a OneDrive file")
        browser.operationNamePrompt = { _, _ in name }
        browser.createTextFile(nil)
        try await wait("Create and refresh the checked text file") { !owner.isLoading && owner.page?.items.first?.name == name }
        guard let page = owner.page, let row = page.items.first else { throw Failure.invalid }
        let counts = await (writes: writes.names, zeroReads: checks.count)
        let review = try await session.pendingPublications(in: page, history: history)
        try require(counts.writes == [name] && counts.zeroReads == 1 && row.canReadText && review.isEmpty,
            "The OneDrive command did not verify a single readable empty file and retire its Activity")
    }

    private static func verifyOneDriveStorage(in browser: BrowserViewController, owner: OneDriveTabController) async throws {
        guard let item = owner.table.contextMenuProvider?()?.item(withTitle: "Check OneDrive Storage"), let action = item.action else {
            throw Failure.invalid
        }
        try require(browser.statusContextButton.title == "Check Storage" && owner.storageStatus == nil
            && NSApp.sendAction(action, to: item.target, from: item), "The OneDrive footer had no explicit storage action")
        try await wait("OneDrive storage") { owner.storageStatus?.remaining == 50 && !owner.isLoading }
        let available = "\(FileSizeText.unsigned(50)) available"
        try require(browser.statusStorage.usage?.fraction != nil && !browser.statusStorage.isHidden
            && browser.statusContext.stringValue.contains("Almost full")
            && browser.statusStorage.toolTip?.hasSuffix(available) == true
            && browser.connectionIndicator.displayedDetailsForVerification.contains("Last checked Microsoft storage · Almost full")
            && browser.connectionIndicator.displayedDetailsForVerification.contains("Recycle Bin uses \(FileSizeText.string(420))"),
            "OneDrive footer should label Microsoft's reported quota and Recycle Bin usage")
    }

    private static func verifyOneDriveFolderCreate(in browser: BrowserViewController, owner: OneDriveTabController, root: URL,
        session: OneDriveSession, writes: GeneratedWebDAVFolderCreates) async throws {
        let receiptRoot = root.appendingPathComponent("onedrive-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: receiptRoot).prepare()
        let history = OneDrivePublicationHistory(stateDirectory: receiptRoot)
        owner.publicationHistoryForVerification = history
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))), "OneDrive root omitted the native New Folder command")
        browser.operationNamePrompt = { _, _ in "Created" }
        browser.createFolder(nil)
        try await wait("OneDrive folder created") { !owner.isLoading && owner.page?.items.last?.name == "Created" }
        browser.operationNamePrompt = { _, _ in "Unconfirmed" }
        browser.createFolder(nil)
        try await wait("OneDrive folder Activity") { !owner.isLoading && owner.hasPublicationActivity }
        guard let current = owner.page else { throw Failure.invalid }
        let local = try await session.pendingPublications(in: current, history: history)
        try require(local.map(\.name) == ["Unconfirmed"] && browser.statusContextButton.title == "Review…",
            "OneDrive did not retain the unknown folder result in the active footer")
        try require(await writes.names == ["Created", "Unconfirmed"], "OneDrive exceeded its generated folder requests")
        let inaccessible = root.appendingPathComponent("not-a-private-activity-directory")
        try await Task.detached { try Data([0]).write(to: inaccessible, options: .withoutOverwriting) }.value
        owner.publicationHistoryForVerification = OneDrivePublicationHistory(stateDirectory: inaccessible)
        try await wait("OneDrive private Activity unavailable") {
            owner.activityUnavailable && browser.statusContextButton.title == "Check Again"
        }
        try require(browser.statusContext.stringValue.contains("Activity unavailable") && owner.hasPublicationActivity,
            "An unavailable store hid the existing OneDrive review")
        owner.publicationHistoryForVerification = history
        try await wait("OneDrive private Activity recovered") {
            !owner.activityUnavailable && owner.hasPublicationActivity && browser.statusContextButton.title == "Review…"
        }
        try require(await writes.names == ["Created", "Unconfirmed"], "Checking local Activity submitted a OneDrive request")
    }

    private static func verifyOneDriveUpload(in browser: BrowserViewController, owner: OneDriveTabController, root: URL,
                                              contents: Data, writes: GeneratedWebDAVFolderCreates) async throws {
        let local = root.appendingPathComponent("source").appendingPathComponent("OneDrive Upload.txt")
        try await Task.detached { try contents.write(to: local, options: .withoutOverwriting) }.value
        let board = NSPasteboard.withUniqueName()
        let previous = browser.transferPasteboard
        let namePrompt = browser.operationNamePrompt
        defer {
            browser.transferPasteboard = previous
            browser.operationNamePrompt = namePrompt
            board.releaseGlobally()
        }
        browser.transferPasteboard = board
        browser.operationNamePrompt = { _, _ in "Copy.txt" }
        try require(BrowserClipboard.write(nil, urls: [local], to: board), "Could not place a generated upload on the private clipboard")
        let paste = #selector(BrowserViewController.pasteFileURLs(_:))
        browser.clipboardState.feedback = .init(intent: .move, urls: [local], changeCount: board.changeCount)
        try require(!browser.commandEnabled(paste), "OneDrive accepted Move from its clipboard")
        browser.clipboardState.clear()
        try require(browser.commandEnabled(paste), "OneDrive omitted local Copy from its clipboard")
        guard let tableOwner = owner.table.dataSource else { throw Failure.invalid }
        let dragBoard = NSPasteboard.withUniqueName()
        defer { dragBoard.releaseGlobally() }
        try require(dragBoard.writeObjects([local as NSURL]), "Could not offer the generated file to OneDrive")
        let move = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 824, allowed: .move)
        let copy = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 825, allowed: .copy)
        try require(tableOwner.tableView?(owner.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on) == [],
            "OneDrive accepted a Move-only drop")
        try require(tableOwner.tableView?(owner.table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
            && tableOwner.tableView?(owner.table, acceptDrop: copy, row: -1, dropOperation: .on) == true,
            "OneDrive did not admit the generated Copy drop")
        try await wait("OneDrive checked file drop") { !owner.isLoading && owner.page?.items.last?.name == "Copy.txt" }
        try require(tableOwner.tableView?(owner.table, acceptDrop: copy, row: -1, dropOperation: .on) == false,
            "The same OneDrive drop was admitted twice")
        let retained = try await Task.detached { try Data(contentsOf: local) }.value
        let submitted = await writes.names
        try require(retained == contents && submitted == ["Created", "Unconfirmed", "Copy.txt"],
            "Uploading a copy changed the local file or submitted more than one body")
    }

    private static func verifyOneDriveRename(in browser: BrowserViewController, owner: OneDriveTabController,
                                             writes: GeneratedWebDAVFolderCreates, from original: String = "Copy.txt",
                                             to name: String = "Renamed.txt",
                                             expected: [String] = ["Created", "Unconfirmed", "Copy.txt", "Renamed.txt"]) async throws {
        guard let index = owner.page?.items.firstIndex(where: { $0.name == original }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        let action = #selector(BrowserViewController.renameSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The OneDrive item did not offer Rename")
        try await wait("OneDrive cancelled rename") { !owner.isLoading }
        try require(await writes.contains(name) == false, "A cancelled OneDrive name review submitted a write")
        browser.operationNamePrompt = { _, opening in opening == original ? name : nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "The OneDrive File menu did not submit Rename")
        try await wait("OneDrive checked rename") {
            guard !owner.isLoading, let selected = owner.listing.selectedSourceIndex, let items = owner.page?.items,
                  items.indices.contains(selected) else { return false }
            return items[selected].name == name
        }
        try require(await writes.names == expected,
            "OneDrive did not issue exactly one conditional rename")
    }

    private static func verifyOneDriveNestedFolder(in browser: BrowserViewController, owner: OneDriveTabController,
                                                   writes: GeneratedWebDAVFolderCreates) async throws {
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("OneDrive nested actions") {
            owner.page?.folder.name == "Reports" && !owner.isLoading && owner.hasPublicationActivity
        }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.uploadOneDriveFile(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:))),
            "OneDrive nested folder actions exceeded or missed checked admission")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in "Nested Folder" }
        browser.createFolder(nil)
        try await wait("OneDrive nested folder created") {
            !owner.isLoading && owner.page?.folder.name == "Reports" && owner.page?.items.last?.name == "Nested Folder"
        }
        try require(await writes.names == ["Created", "Unconfirmed", "Copy.txt", "Renamed.txt", "Nested Folder"],
            "OneDrive did not create one folder in the exact nested destination")
    }

    static func verifyProviderTrash(in browser: BrowserViewController, table: RemoteFileTableView, title: String,
                                            submitted: () async -> Bool, idle: @MainActor () -> Bool,
                                            absent: @MainActor () -> Bool) async throws {
        let action = #selector(BrowserViewController.trashSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        try require(browser.validateMenuItem(item) && item.title == title && table.contextMenuProvider?()?.item(withTitle: title) != nil,
            "The provider did not offer its scoped Trash actions")
        let previous = browser.operationTrashPrompt
        defer { browser.operationTrashPrompt = previous }
        browser.operationTrashPrompt = { _ in false }
        try require(NSApp.sendAction(action, to: browser, from: item), "The provider did not dispatch its Trash review")
        try await wait("Cancel provider Trash", idle)
        try require(await !submitted() && !absent(), "Cancelling provider Trash submitted a change")
        browser.operationTrashPrompt = { _ in true }
        try require(NSApp.sendAction(action, to: browser, from: item), "The provider did not dispatch confirmed Trash")
        try await wait("Verify provider Trash") { idle() && absent() }
        try require(await submitted(), "The provider did not submit the checked Trash request")
    }

    private static func verifyOneDriveDraftPublication(in browser: BrowserViewController, owner: OneDriveTabController,
        contents: Data, name: String, differentFolder: OneDriveFolderLocation, writes: GeneratedWebDAVFolderCreates) async throws {
        guard let page = owner.page, let item = page.items.first(where: { $0.name == "Note.txt" }) else { throw Failure.invalid }
        let origin = OneDriveDraftOrigin(tab: owner, folder: page.folder, original: item, offersPublishing: true)
        let window = NativeTextEditorWindow(displayName: "Generated draft", installChrome: { _ in })
        defer { window.window?.close() }
        window.configureConnectedDraft(.oneDrive, folderName: origin.folderName)
        try require(origin.isAvailable && !window.cloudDraftButton.isHidden && window.cloudDraftButton.title == "Publish to OneDrive…",
            "The checked OneDrive draft lost its native publication action")
        let draft = try TextDocumentValue.original(contents)
        do {
            _ = try await owner.publishDraft(draft, named: name, in: differentFolder, confirming: { true })
            throw Failure.invalid
        } catch OneDriveFailure.changed {}
        try require(await !writes.contains(name), "A draft reached a different OneDrive folder")
        let result = try await owner.publishDraft(draft, named: name, in: page.folder, confirming: { true })
        try require(result == .created && browser.status.stringValue == "Draft copy published to OneDrive."
            && owner.page?.items.contains { $0.name == name } == true
            && owner.page?.items.contains { $0.name == "Note.txt" } == true,
            "The immutable editor capture was not verified as a separate OneDrive file")
    }
}
#endif
