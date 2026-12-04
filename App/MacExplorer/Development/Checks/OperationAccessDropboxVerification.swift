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
    static func verifyDropboxNestedSave(in browser: BrowserViewController, root: URL, onlyRename: Bool = false,
                                               renamingFolder: Bool = false, personal: Bool = false, personalFolder: Bool = false) async throws {
        if personal {
            try require(try await ApplicationDropbox.shared.verifyConnectionSurface(settings: browser.settings,
                capture: root.appendingPathComponent("dropbox-personal-save.png"), access: .personalDropbox),
                "Personal Dropbox text editing requires a separate opt-in")
        }
        let checksLargeDraft = !personal && !onlyRename && !renamingFolder
        let original = checksLargeDraft ? Data(String(repeating: "Generated Dropbox original.\n", count: 3_600).utf8)
            : Data("Generated Dropbox original.\n".utf8)
        let editedBytes = checksLargeDraft ? Data(String(repeating: "Reviewed Dropbox edit.\n", count: 6_400).utf8)
            : Data("Reviewed Dropbox edit.\n".utf8)
        let followUp = Data("Second reviewed Dropbox edit.\n".utf8)
        let wire = GeneratedDropboxDraftSave(renamingFolder: renamingFolder, personal: personal, personalFolder: personalFolder,
            initial: original, edited: editedBytes, followUp: checksLargeDraft ? followUp : nil)
        let session = DropboxSession(generatedRequest: { request, limit in try await wire.send(request, limit: limit) })
        let grant = try DropboxConsent.generated(allowingNewItems: !personal, access: personal ? .personalDropbox : .appFolder,
            allowingPersonalTextUpdates: personal)
        let top = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: top, in: browser), "Open the generated Dropbox draft folder")
        let tab = browser.activeID
        guard let owner = browser.currentDropboxTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        owner.publicationHistoryForVerification = .init(stateDirectory: root.appendingPathComponent("state", isDirectory: true))
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        if renamingFolder {
            try require(!browser.commandEnabled(#selector(BrowserViewController.trashSelection(_:))),
                "The Dropbox folder acquired a Deleted Files command")
            try await verifyDropboxRename(in: browser, owner: owner, from: "Notes", to: "Reviewed Notes", folderReview: true) {
                await wire.renames.contains($0)
            }
            try require(await wire.renames == ["Reviewed Notes"], "The checked Dropbox folder rename submitted more than one request")
            try require(await wire.downloads == 0, "The Dropbox folder rename read file data")
            try require(await wire.folderListings == 0, "The rename inspected the folder’s children before submission")
            owner.activateSelection()
            try await wait("Open the renamed Dropbox folder and see its existing file") {
                !owner.isLoading && owner.page?.folder.name == "Reviewed Notes" && owner.page?.items.first?.name == "Draft.txt"
            }
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            try require(!ApplicationDropbox.shared.hasManagedSession, "Dropbox folder rename did not drain")
            return
        }
        if personal {
            try require(owner.page?.folder.isRoot == true && owner.canReviewActivity && !owner.canAddFiles && !owner.canCreateFolder
                && browser.statusContext.stringValue.contains("Personal") && !browser.statusContext.stringValue.contains("Read-only"),
                "Approving Personal Dropbox text edits changed another permission")
        }
        if !personal || personalFolder {
            owner.activateSelection()
            try await wait("Open the reviewed Dropbox subfolder") { !owner.isLoading && owner.page?.folder.name == "Notes" }
        }
        if personalFolder {
            try require(owner.page?.canSaveOriginalText == true && !owner.canAddFiles && !owner.canCreateFolder,
                "The Personal Dropbox folder acquired an unrelated write command")
        }
        guard let page = owner.page, let row = page.items.first else { throw Failure.invalid }
        owner.listing.selectSourceIndex(0)
        if onlyRename {
            try require(!browser.commandEnabled(#selector(BrowserViewController.trashSelection(_:))),
                "The nested rename acquired a Deleted Files command")
            try await verifyDropboxRename(in: browser, owner: owner, from: "Draft.txt", to: "Reviewed.txt") {
                await wire.renames.contains($0)
            }
            try require(await wire.renames == ["Reviewed.txt"], "The nested rename submitted more than one request")
            try require(await wire.downloads == 0, "The checked rename read file data")
            try require(await wire.uploads.isEmpty, "The checked rename uploaded a revision")
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            try require(!ApplicationDropbox.shared.hasManagedSession, "Dropbox nested rename did not drain")
            return
        }
        try require(!checksLargeDraft || !row.canReadText && row.canReadDraftText,
            "Large Dropbox drafts changed the passive preview limit")
        try await verifyProviderLocalDraft(in: browser, root: root, contents: original) { !owner.isLoading }
        let observed = try await session.readTextForLocalDraft(row, in: page)
        let origin = DropboxDraftOrigin(tab: owner, folder: page.folder, original: row, origin: observed.origin)
        try require(origin.isAvailable, "The checked nested Dropbox draft did not offer a save")
        let edited = try TextDocumentValue.original(editedBytes)

        func review(_ button: String, current: Bool, remembering: Bool = false, contents: TextDocumentValue? = nil) async throws
            -> Result<String?, Error> {
            var stillCurrent = true
            let task = Task { try await origin.save(contents ?? edited, from: window, whileCurrent: { stillCurrent }) }
            do {
                try await wait("Display Dropbox's original-save confirmation") { window.attachedSheet != nil }
                let view = window.attachedSheet?.contentView
                guard let button = find(button, in: view), let remember = find("Skip this confirmation for this draft", in: view),
                      remember.state == .off else { throw Failure.missingButton }
                if remembering { remember.state = .on }
                stillCurrent = current
                button.performClick(nil)
                return await task.result
            } catch {
                task.cancel()
                _ = await task.result
                throw error
            }
        }

        func saveWithoutAnotherSheet(_ contents: TextDocumentValue) async throws -> String? {
            var finished = false
            let task = Task {
                defer { finished = true }
                return try await origin.save(contents, from: window, whileCurrent: { true })
            }
            do {
                try await wait("Finish the checked Dropbox save without reopening confirmation") { finished || window.attachedSheet != nil }
                try require(finished && window.attachedSheet == nil, "The verified draft asked for the same confirmation")
                return try await task.value
            } catch {
                task.cancel()
                _ = await task.result
                throw error
            }
        }

        let cancelled = try await review("Cancel", current: true, remembering: checksLargeDraft).get()
        let afterCancel = await wire.uploads
        try require(cancelled == nil && afterCancel.isEmpty, "Cancelling the Dropbox review uploaded a revision")
        let stale = try await review("Save Changes", current: false)
        guard case .failure(let error) = stale, (error as? DropboxFailure) == .changed else {
            throw Failure.invalid
        }
        try require(await wire.uploads.isEmpty, "A changed editor buffer still uploaded")
        if personalFolder {
            await wire.setFolderSharing(true)
            let shared = try await review("Save Changes", current: true)
            guard case .failure(let error) = shared, (error as? DropboxFailure) == .changed else { throw Failure.invalid }
            try require(await wire.uploads.isEmpty, "A changed folder share still allowed the personal draft to upload")
            await wire.setFolderSharing(false)
        }
        let notice = try await review("Save Changes", current: true, remembering: checksLargeDraft).get()
        let uploaded = await wire.uploads
        try require(notice?.hasPrefix("Saved the captured text to Dropbox.") == true && uploaded == ["0123456789abcdef"]
            && origin.isAvailable, "The exact reviewed Dropbox draft failed to save or rebind")
        let comparison = origin.originalComparison()
        try require(try await comparison.read().encoded == edited.encoded, "The original comparison lost its checked saved revision")
        let repeatNotice = if checksLargeDraft { try await saveWithoutAnotherSheet(edited) }
            else { try await review("Save Changes", current: true).get() }
        let afterRepeat = await wire.uploads
        try require(repeatNotice == "The Dropbox file already matches this draft." && afterRepeat == uploaded,
            "An unchanged captured draft uploaded a second revision")
        if checksLargeDraft {
            let second = try TextDocumentValue.original(followUp)
            let next = try await saveWithoutAnotherSheet(second)
            let submitted = await wire.uploads
            let currentText = try await comparison.read()
            try require(next?.hasPrefix("Saved the captured text to Dropbox.") == true
                && submitted == ["0123456789abcdef", "1123456789abcdef"] && currentText.encoded == followUp,
                "The remembered confirmation did not keep the second save bound to the newly verified Dropbox revision")
            let priorVisit = browser.locationVisitID
            browser.goUp(nil)
            try await wait("Leave the Dropbox draft's originating visit") { !owner.isLoading && owner.page?.folder.isRoot == true }
            owner.listing.selectSourceIndex(0)
            owner.activateSelection()
            try await wait("Return to the exact Dropbox file in a new visit") {
                !owner.isLoading && owner.page?.folder.name == "Notes" && browser.locationVisitID != priorVisit && origin.isAvailable
            }
            let reviewedAgain = try await review("Cancel", current: true, contents: second).get()
            let uploadsAfterReopening = await wire.uploads
            try require(reviewedAgain == nil && uploadsAfterReopening == submitted,
                "A new Dropbox folder visit inherited the earlier confirmation")
            try JSONSerialization.data(withJSONObject: ["conditionalSaves": 2, "revisitedFolderAskedAgain": true])
                .write(to: root.appendingPathComponent("evidence/dropbox-draft-confirmation.json"), options: .withoutOverwriting)
        }
        await wire.replaceExternally()
        let previous = owner.page?.id
        owner.refresh()
        try await wait("Retire the stale Dropbox save after refresh") {
            !owner.isLoading && owner.page?.id != previous && !origin.isAvailable && comparison.isAvailable()
        }
        browser.closeTab(id: tab)
        await ApplicationDropbox.shared.closeAndDrain()
    }

    private actor GeneratedDropboxDraftSave {
        private let renamingFolder: Bool
        private let personal: Bool
        private let personalFolder: Bool
        private var sharesFolder = false
        private var folderName = "Notes"
        private var folder: [String: Any] {
            var result: [String: Any] = [".tag": "folder", "name": folderName, "id": "id:notes", "path_lower": "/" + folderName.lowercased()]
            if sharesFolder { result["sharing_info"] = ["shared_folder_id": "123", "read_only": false] }
            return result
        }
        private var contents: Data
        private let edited: Data
        private let followUp: Data?
        private var revision = "0123456789abcdef"
        private var filename = "Draft.txt"
        private(set) var uploads: [String] = []
        private(set) var downloads = 0
        private(set) var folderListings = 0
        private(set) var renames: [String] = []

        init(renamingFolder: Bool, personal: Bool, personalFolder: Bool, initial: Data, edited: Data, followUp: Data?) {
            self.renamingFolder = renamingFolder
            self.personal = personal
            self.personalFolder = personalFolder
            contents = initial
            self.edited = edited
            self.followUp = followUp
        }

        func setFolderSharing(_ shared: Bool) { sharesFolder = shared }

        func replaceExternally() {
            contents = Data("Another generated revision.\n".utf8)
            revision = "2123456789abcdef"
        }

        private func digest(_ body: Data) -> String {
            SHA256.hash(data: Data(SHA256.hash(data: body))).map { String(format: "%02x", $0) }.joined()
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, String?) {
            guard let url = request.url, request.httpMethod == "POST", limit >= 0 else { throw Failure.invalid }
            func reply(_ value: [String: Any]) throws -> (Int, Data, String?) {
                let bytes = try JSONSerialization.data(withJSONObject: value)
                guard bytes.count <= limit else { throw Failure.invalid }
                return (200, bytes, nil)
            }
            func row(tagged: Bool = true) -> [String: Any] {
                var file: [String: Any] = ["id": "id:draft", "name": filename,
                    "path_lower": (personal && !personalFolder ? "" : "/" + folderName.lowercased()) + "/" + filename.lowercased(),
                    "size": contents.count, "rev": revision, "content_hash": digest(contents), "has_explicit_shared_members": false]
                if tagged { file[".tag"] = "file" }
                return file
            }
            switch (url.host(), url.path()) {
            case ("api.dropboxapi.com", "/oauth2/token"):
                return try reply(["access_token": "generated-bearer", "token_type": "bearer", "expires_in": 3600,
                    "account_id": "dbid:generated", "scope": "account_info.read files.metadata.read files.content.read files.content.write"])
            case ("api.dropboxapi.com", "/2/users/get_current_account"):
                if personal {
                    return try reply(["account_id": "dbid:generated", "disabled": false,
                        "is_paired": false, "account_type": [".tag": "basic"],
                        "root_info": [".tag": "user", "root_namespace_id": "1842", "home_namespace_id": "1842"]])
                }
                return try reply(["account_id": "dbid:generated", "disabled": false])
            default: break
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-bearer" else { throw Failure.invalid }
            guard request.value(forHTTPHeaderField: "Dropbox-API-Path-Root") ==
                (personal ? #"{".tag":"root","root":"1842"}"# : nil) else { throw Failure.invalid }
            let argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg").map { Data($0.utf8) } ?? request.httpBody
            guard let argument, let fields = try JSONSerialization.jsonObject(with: argument) as? [String: Any] else { throw Failure.invalid }
            if url.host() == "api.dropboxapi.com", url.path() == "/2/files/move_v2" {
                guard renames.isEmpty, fields.count == 4,
                      fields["from_path"] as? String == (renamingFolder ? "id:notes" : "id:draft"),
                      fields["to_path"] as? String == (renamingFolder ? "/Reviewed Notes" : "id:notes/Reviewed.txt"),
                      fields["autorename"] as? Bool == false,
                      fields["allow_ownership_transfer"] as? Bool == false else { throw Failure.invalid }
                if renamingFolder {
                    folderName = "Reviewed Notes"
                    renames.append(folderName)
                    return try reply(["metadata": folder])
                }
                filename = "Reviewed.txt"
                renames.append(filename)
                return try reply(["metadata": row()])
            }
            guard let path = fields["path"] as? String else { throw Failure.invalid }
            switch (url.host(), url.path()) {
            case ("api.dropboxapi.com", "/2/files/list_folder"):
                if personal && !personalFolder {
                    guard path.isEmpty else { throw Failure.invalid }
                    return try reply(["entries": [row()], "has_more": false, "cursor": "complete"])
                }
                guard path.isEmpty || path == "id:notes" else { throw Failure.invalid }
                if !path.isEmpty { folderListings += 1 }
                return try reply(["entries": path.isEmpty ? [folder] : [row()], "has_more": false, "cursor": "complete"])
            case ("api.dropboxapi.com", "/2/files/get_metadata"):
                if personal && !personalFolder {
                    guard path == "id:draft" || path == "/" + filename else { throw Failure.invalid }
                    return try reply(row())
                }
                if personalFolder && path == "/" + folderName.lowercased() { return try reply(folder) }
                if path == "id:notes" { return try reply(folder) }
                if renamingFolder {
                    if path == "/" + folderName { return try reply(folder) }
                    guard ["/Notes", "/Reviewed Notes"].contains(path) else { throw Failure.invalid }
                    return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
                }
                if path == "id:draft" || path == "/notes/" + filename || path == "id:notes/" + filename { return try reply(row()) }
                guard ["id:notes/Reviewed.txt", "id:notes/Draft.txt"].contains(path) else { throw Failure.invalid }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            case ("content.dropboxapi.com", "/2/files/download"):
                guard path == "rev:" + revision, limit == contents.count else { throw Failure.invalid }
                downloads += 1
                return (200, contents, String(decoding: try JSONSerialization.data(withJSONObject: row(tagged: false)), as: UTF8.self))
            case ("content.dropboxapi.com", "/2/files/upload"):
                let expected = uploads.isEmpty ? edited : uploads.count == 1 ? followUp : nil
                guard path == "id:draft", let body = request.httpBody, body == expected,
                      fields["mode"] as? [String: String] == [".tag": "update", "update": revision],
                      fields["strict_conflict"] as? Bool == true, fields["autorename"] as? Bool == false,
                      fields["content_hash"] as? String == digest(body) else { throw Failure.invalid }
                uploads.append(revision)
                contents = body
                revision = uploads.count == 1 ? "1123456789abcdef" : "3123456789abcdef"
                return try reply(row(tagged: false))
            default: throw Failure.invalid
            }
        }
    }

    static func verifyDropboxFolderDownload(in browser: BrowserViewController, root: URL, paneCopy: Bool) async throws {
        let history = root.appendingPathComponent("Dropbox Folder Recovery", isDirectory: true)
        let state = root.appendingPathComponent("Dropbox Activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let requestFixture = GeneratedDropboxFolderDownload()
        let session = DropboxSession(generatedRequest: { request, _ in try await requestFixture.send(request) })
        let grant = try DropboxConsent.generated()
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open Dropbox folder fixture")
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        owner.publicationHistoryForVerification = DropboxPublicationHistory(stateDirectory: state)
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
                files: [("Draft.txt", GeneratedDropboxFolderDownload.contents)], selectionIsCurrent: { owner.page?.id == page.id },
                settled: { !owner.isLoading }, status: { owner.actionStatus }, readCount: { await requestFixture.bodyReads },
                beginDrop: { peer in
                    try beginVerifiedCloudFolderDrop(from: owner.table, to: peer,
                        marker: { owner.listing.fileDragWriter?(owner.table.selectedRow) },
                        register: { owner.localFileDrag.beginForVerification(board: $0, sequence: $1) })
                })
            await ApplicationDropbox.shared.closeAndDrain()
            return
        }
        let menu = BrowserMenus.menu(.file, target: browser), action = #selector(BrowserViewController.downloadDropboxFolderSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let visit = browser.locationVisitID
        var choices = 0
        owner.folderDownloadDestinationForVerification = { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Open Dropbox folder destination")
        try await wait("Cancel Dropbox folder destination") { !owner.isLoading && choices == 1 }
        try require(await requestFixture.bodyReads == 0, "The cancelled Dropbox picker read a file")

        let output = root.appendingPathComponent("Received Reports", isDirectory: true)
        owner.folderDownloadDestinationForVerification = { choices += 1; return output }
        try require(NSApp.sendAction(action, to: browser, from: command), "Download the reviewed Dropbox folder")
        try await wait("Publish Dropbox folder") { !owner.isLoading && owner.actionStatus == "Folder downloaded from Dropbox." }
        let child = output.appendingPathComponent("Draft.txt")
        for url in [output, child] {
            try require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                "The Dropbox folder copy lost its publication mark")
        }
        let expected = GeneratedDropboxFolderDownload.contents
        let bytes = await Task.detached { OperationAccessFixtureIO.readRegular(child, maximum: expected.count) }.value
        try require(bytes == expected && choices == 2 && visit == browser.locationVisitID && owner.page?.id == page.id,
            "Dropbox download changed the visit or output bytes")
        try require(await requestFixture.bodyReads == 1, "Dropbox did not read exactly one file revision")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let only = records.first, only.canUndo else { throw Failure.invalid }
        let undone = await cold.undo(recordID: only.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the Dropbox copy")
        await ApplicationDropbox.shared.closeAndDrain()
    }

    actor GeneratedDropboxFolderDownload {
        static let contents = Data("One checked Dropbox revision.\n".utf8)
        private let filename: String
        private(set) var bodyReads = 0
        private var includesNestedFolder = false
        private var sharesFileAfterRead = false
        private var fileShared = false

        init(filename: String = "Draft.txt") { self.filename = filename }

        func showNestedFolder(_ visible: Bool) { includesNestedFolder = visible }
        func shareAfterNextRead() { sharesFileAfterRead = true }

        func send(_ request: URLRequest) throws -> (Int, Data, String?) {
            let endpoint = request.url?.path
            if endpoint == "/oauth2/token" {
                return (200, Data(#"{"access_token":"generated-token","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token" else { throw Failure.invalid }
            if endpoint == "/2/users/get_current_account" {
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false}"#.utf8), nil)
            }
            let data = request.value(forHTTPHeaderField: "Dropbox-API-Arg").map { Data($0.utf8) } ?? request.httpBody ?? Data()
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = fields["path"] as? String else { throw Failure.invalid }
            let hash = SHA256.hash(data: Data(SHA256.hash(data: Self.contents))).map { String(format: "%02x", $0) }.joined()
            let folder = [".tag": "folder", "name": "Reports", "id": "id:reports", "path_lower": "/reports"]
            let file: [String: Any] = [".tag": "file", "name": filename, "id": "id:draft", "path_lower": "/reports/" + filename.lowercased(),
                "size": Self.contents.count, "rev": "0123456789abcdef", "content_hash": hash, "has_explicit_shared_members": fileShared]
            func reply(_ json: Any) throws -> (Int, Data, String?) { (200, try JSONSerialization.data(withJSONObject: json), nil) }
            switch (endpoint, path) {
            case ("/2/files/list_folder", ""): return try reply(["entries": [folder], "cursor": "end", "has_more": false])
            case ("/2/files/list_folder", "id:reports"):
                guard fields["include_has_explicit_shared_members"] as? Bool == true,
                      fields["include_mounted_folders"] as? Bool == true else { throw Failure.invalid }
                var rows = [file]
                if includesNestedFolder {
                    rows.append([".tag": "folder", "name": "Nested", "id": "id:nested", "path_lower": "/reports/nested"])
                }
                return try reply(["entries": rows, "cursor": "end", "has_more": false])
            case ("/2/files/get_metadata", "id:reports"): return try reply(folder)
            case ("/2/files/get_metadata", "id:draft"):
                guard fields["include_has_explicit_shared_members"] as? Bool == true else { throw Failure.invalid }
                return try reply(file)
            case ("/2/files/download", "rev:0123456789abcdef"):
                bodyReads += 1
                var metadata = file
                metadata.removeValue(forKey: ".tag")
                if sharesFileAfterRead {
                    sharesFileAfterRead = false
                    fileShared = true
                }
                let header = String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
                return (200, Self.contents, header)
            default: throw Failure.invalid
            }
        }
    }

    static func verifyDropboxFolderUpload(in browser: BrowserViewController, root: URL) async throws {
        let local = root.appendingPathComponent("Dropbox Local Folder", isDirectory: true)
        let state = root.appendingPathComponent("dropbox-folder-activity", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        let source = local.appendingPathComponent("A.txt")
        try GeneratedDropboxFolderUpload.contents.write(to: source, options: .withoutOverwriting)
        try Data().write(to: local.appendingPathComponent("B.txt"), options: .withoutOverwriting)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = DropboxPublicationHistory(stateDirectory: state)
        let fixture = GeneratedDropboxFolderUpload()
        let session = DropboxSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open Dropbox folder upload fixture")
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        owner.publicationHistoryForVerification = history
        owner.uploadFolderForVerification = local
        browser.focusBrowserContent()
        let menu = BrowserMenus.menu(.file, target: browser), action = #selector(BrowserViewController.uploadDropboxFolder(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(command),
              owner.table.contextMenuProvider?()?.item(withTitle: command.title) != nil else { throw Failure.missingButton }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(action, to: browser, from: command), "Cancel Dropbox Upload Folder")
        try await wait("Finish cancelling Dropbox Upload Folder") { !owner.isLoading }
        try require(await fixture.submissions.isEmpty, "Cancel wrote to Dropbox")

        for name in ["Finished", "Interrupted"] {
            browser.operationNamePrompt = { title, initial in
                title == "Upload Folder to Dropbox" && initial == "Dropbox Local Folder" ? name : nil
            }
            if name == "Finished" {
                try await verifyReviewedLocalFolderDrop(local, into: browser, listing: owner.listing) {
                    !owner.isLoading && owner.page?.items.contains(where: { $0.name == name && $0.isFolder }) == true
                }
                try require(owner.actionStatus == "Uploaded “Finished” to Dropbox.", "Dropbox did not report the two verified files")
            } else {
                try require(NSApp.sendAction(action, to: browser, from: command), "Submit reviewed Dropbox folder")
                try await wait("Show result of Dropbox Upload Folder") {
                    !owner.isLoading && owner.page?.items.contains(where: { $0.name == name && $0.isFolder }) == true
                }
                try require(owner.hasPublicationActivity && owner.actionStatus?.contains("Folder created.") == true,
                    "Dropbox did not retain partial progress for review")
            }
        }
        let expected = ["/Finished", "id:finished/A.txt", "id:finished/B.txt", "/Interrupted", "id:interrupted/A.txt", "id:interrupted/B.txt"]
        try require(await fixture.submissions == expected, "Dropbox did not submit exactly the reviewed folder and children once")
        try require(OperationAccessFixtureIO.readRegular(source, maximum: 4096) == GeneratedDropboxFolderUpload.contents,
            "Dropbox folder upload changed its local source")
        let cold = DropboxSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let fresh = try DropboxConsent.generated(allowingNewItems: true)
        let coldPage = try await cold.connect(fresh.consent, callback: fresh.callback)
        let pending = try await cold.pendingPublications(in: coldPage, history: DropboxPublicationHistory(stateDirectory: state))
        guard let child = pending.first, pending.count == 1, child.title == "B.txt in Interrupted" else { throw Failure.invalid }
        let observed = try await cold.checkPublication(child, in: coldPage, history: history)
        let finalSubmissions = await fixture.submissions
        try require(observed == .requestedShapeVisible && finalSubmissions == expected,
            "Dropbox could not verify the interrupted child without another write")
        await cold.disconnect()
        await ApplicationDropbox.shared.closeAndDrain()
    }

    static func verifyDropboxFolderRowUpload(in browser: BrowserViewController, root: URL) async throws {
        let source = root.appendingPathComponent("Row Source.txt")
        let state = root.appendingPathComponent("dropbox-folder-row-activity", isDirectory: true)
        try await Task.detached { try GeneratedDropboxFolderUpload.contents.write(to: source, options: .withoutOverwriting) }.value
        try await PrivateStateDirectory(directory: state).prepare()
        let history = DropboxPublicationHistory(stateDirectory: state)
        let fixture = GeneratedDropboxFolderUpload(seededReceivingFolder: true)
        let session = DropboxSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open checked Dropbox folder rows")
        guard let owner = browser.currentDropboxTab,
              let row = (0..<owner.table.numberOfRows).first(where: {
                  owner.listing.sourceIndex(for: $0).map { page.items[$0].name == "Receiver" } == true
              }) else { throw Failure.invalid }
        owner.publicationHistoryForVerification = history
        browser.focusBrowserContent()
        let originalPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = originalPrompt }
        browser.operationNamePrompt = { title, name in title == "Upload to Dropbox" && name == "Row Source.txt" ? "A.txt" : nil }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects([source as NSURL]), "Offer the one local file")
        @MainActor func drop(_ sequence: Int) -> FixtureDraggingInfo {
            .init(board: board, source: nil, sequence: sequence, allowed: .copy)
        }
        func target(_ drop: FixtureDraggingInfo) -> Bool {
            owner.listing.tableView(owner.table, validateDrop: drop, proposedRow: row, proposedDropOperation: .on) == .copy
        }
        func accept(_ drop: FixtureDraggingInfo, row destination: Int) -> Bool {
            owner.listing.tableView(owner.table, acceptDrop: drop, row: destination, dropOperation: .on)
        }
        let changed = drop(991)
        try require(target(changed) && !accept(drop(992), row: -1), "A different drop retargeted to the Dropbox root")
        let first = drop(993)
        try require(!accept(first, row: row) && target(first) && accept(first, row: row), "Admit the reviewed receiver once")
        try await wait("Verify the copy in the Dropbox receiver") {
            !owner.isLoading && owner.actionStatus == "Copy uploaded to “Receiver” in Dropbox."
        }
        try require(owner.page?.id == page.id && !accept(first, row: row), "The copy navigated or replayed the original tab")
        let occupied = drop(994)
        try require(target(occupied) && accept(occupied, row: row), "Check the occupied filename")
        try await wait("Reject the occupied Dropbox name") { !owner.isLoading && owner.actionStatus == DropboxFailure.nameInUse.userMessage }
        await fixture.moveReceiver()
        let moved = drop(995)
        try require(target(moved) && accept(moved, row: row), "Recheck the Dropbox receiver after a provider move")
        try await wait("Retire the moved Dropbox folder") { !owner.isLoading && owner.actionStatus == DropboxFailure.changed.userMessage }
        let writes = await fixture.submissions
        let pending = try await session.pendingPublications(in: page, history: history)
        try require(writes == ["id:receiver/A.txt"] && pending.isEmpty && owner.page?.id == page.id,
            "A refused row drop submitted another request, changed the page or left a record")
        try require(OperationAccessFixtureIO.readRegular(source, maximum: 4096) == GeneratedDropboxFolderUpload.contents,
            "The folder-row drop changed its local source")
        await ApplicationDropbox.shared.closeAndDrain()
    }

    static func verifyDropboxFolderDuplicate(in browser: BrowserViewController, root: URL) async throws {
        let state = root.appendingPathComponent("dropbox-duplicate-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = DropboxPublicationHistory(stateDirectory: state)
        let fixture = GeneratedDropboxFolderUpload(seededSourceFolder: true)
        let session = DropboxSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let grant = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open Dropbox folder duplicate fixture")
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        owner.publicationHistoryForVerification = history
        let tab = browser.activeID
        let menu = BrowserMenus.menu(.file, target: browser), action = #selector(BrowserViewController.duplicateSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu) else { throw Failure.missingButton }
        func selectOriginal() throws {
            guard let index = owner.page?.items.firstIndex(where: { $0.name == "Original" }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(command)
                && owner.table.contextMenuProvider?()?.item(withTitle: "Duplicate Folder…") != nil,
                "The normal Duplicate command missed an eligible Dropbox folder")
        }
        let prior = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prior }
        var offered = false
        browser.operationNamePrompt = { title, name in
            offered = title == "Duplicate Folder in Dropbox" && name == "Original Copy"
            return nil
        }
        try selectOriginal()
        try require(NSApp.sendAction(action, to: browser, from: command), "Review the exact Dropbox source")
        try await wait("Cancel a Dropbox folder copy") { !owner.isLoading }
        let cancelled = await (fixture.submissions, fixture.sourceReads)
        try require(offered && cancelled == ([], 0), "Cancel read a source file or wrote to Dropbox")

        for name in ["Finished", "Finished", "Interrupted"] {
            try selectOriginal()
            let occupied = owner.page?.items.contains(where: { $0.name == name }) == true
            browser.operationNamePrompt = { _, _ in name }
            try require(NSApp.sendAction(action, to: browser, from: command), "Submit a reviewed Dropbox duplicate")
            try await wait("Settle the Dropbox folder duplicate") { !owner.isLoading }
            try require(browser.activeID == tab && owner.page?.folder.isRoot == true
                && owner.page?.items.contains(where: { $0.name == "Original" }) == true
                && owner.page?.items.contains(where: { $0.name == name }) == true,
                "Duplication changed the current folder or missed the new sibling")
            if occupied {
                let count = await fixture.sourceReads
                try require(owner.actionStatus == DropboxFailure.nameInUse.userMessage && count == 2,
                    "The occupied name admitted more source reads")
            } else if name == "Finished" {
                try require(owner.actionStatus == "Duplicated “Finished” in Dropbox.", "The verified duplicate result was missing")
            } else {
                try require(owner.hasPublicationActivity && owner.actionStatus?.contains("Verified 1 of 2 items") == true,
                    "The unconfirmed child needs a visible review")
            }
        }

        try selectOriginal()
        browser.operationNamePrompt = { _, _ in await fixture.changeOriginalRevision(); return "Changed" }
        try require(NSApp.sendAction(action, to: browser, from: command), "Check a changed Dropbox source")
        try await wait("Refuse the modified source before publication") { !owner.isLoading }
        let expected = ["/Finished", "id:finished/A.txt", "id:finished/B.txt", "/Interrupted", "id:interrupted/A.txt", "id:interrupted/B.txt"]
        let settled = await (fixture.submissions, fixture.sourceReads)
        try require(owner.actionStatus == DropboxFailure.changed.userMessage && settled == (expected, 4),
            "A new revision published another copy or read a different file")

        let cold = DropboxSession(generatedRequest: { request, _ in try await fixture.send(request) })
        let fresh = try DropboxConsent.generated(allowingNewItems: true)
        let coldPage = try await cold.connect(fresh.consent, callback: fresh.callback)
        let reopened = DropboxPublicationHistory(stateDirectory: state)
        let retained = try await cold.pendingPublications(in: coldPage, history: reopened)
        guard retained.count == 1, let record = retained.first, record.title == "B.txt in Interrupted" else { throw Failure.invalid }
        let result = try await cold.checkPublication(record, in: coldPage, history: reopened)
        let finalSubmissions = await fixture.submissions
        try require(result == .requestedShapeVisible && finalSubmissions == expected,
            "Review the exact child from a new session without sending another write")
        await cold.disconnect()
        await ApplicationDropbox.shared.closeAndDrain()
    }

    actor GeneratedDropboxFolderUpload {
        static let contents = Data("A generated Dropbox folder upload.\n".utf8)
        private(set) var submissions: [String] = []
        private(set) var sourceReads = 0
        private var folders: [String: [String: String]] = [:]
        private var children: [String: [String: [String: String]]] = [:]
        private let expectedFiles: [String: Data]

        init(expectedFiles: [String: Data] = ["A.txt": GeneratedDropboxFolderUpload.contents, "B.txt": Data()],
             seededReceivingFolder: Bool = false, seededSourceFolder: Bool = false) {
            self.expectedFiles = expectedFiles
            if seededReceivingFolder {
                folders["/Receiver"] = [".tag": "folder", "name": "Receiver", "id": "id:receiver", "path_lower": "/receiver"]
                children["id:receiver"] = [:]
            }
            if seededSourceFolder {
                folders["/Original"] = [".tag": "folder", "name": "Original", "id": "id:original", "path_lower": "/original"]
                children["id:original"] = Dictionary(uniqueKeysWithValues: expectedFiles.keys.sorted().enumerated().compactMap { index, name in
                    guard let bytes = expectedFiles[name] else { return nil }
                    let row = [".tag": "file", "name": name, "id": "id:original-\(index)", "path_lower": "/original/" + name.lowercased(),
                        "size": String(bytes.count), "rev": String(format: "%016x", index + 1), "content_hash": Self.digest(bytes)]
                    return (name, row)
                })
            }
        }

        private static func digest(_ bytes: Data) -> String {
            SHA256.hash(data: bytes.isEmpty ? Data() : Data(SHA256.hash(data: bytes))).map { String(format: "%02x", $0) }.joined()
        }

        func changeOriginalRevision() { children["id:original"]?["A.txt"]?["rev"] = "abcdef0123456789" }

        func moveReceiver() {
            folders["/Receiver"]?["path_lower"] = "/elsewhere/receiver"
        }

        func send(_ request: URLRequest) throws -> (Int, Data, String?) {
            let endpoint = request.url?.path
            if endpoint == "/oauth2/token" {
                return (200, Data(#"{"access_token":"generated-token","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read files.content.write","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token" else { throw Failure.invalid }
            if endpoint == "/2/users/get_current_account" {
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false}"#.utf8), nil)
            }
            let data = request.value(forHTTPHeaderField: "Dropbox-API-Arg").map { Data($0.utf8) } ?? request.httpBody ?? Data()
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = fields["path"] as? String else { throw Failure.invalid }
            func fileRow(_ values: [String: String]) -> [String: Any] {
                var row: [String: Any] = values
                row["size"] = values["size"].flatMap(Int.init)
                if values["id"]?.hasPrefix("id:original-") == true { row["has_explicit_shared_members"] = false }
                return row
            }
            func reply(_ json: Any) throws -> (Int, Data, String?) {
                (200, try JSONSerialization.data(withJSONObject: json), nil)
            }
            switch endpoint {
            case "/2/files/list_folder":
                let entries: [[String: Any]] = if path.isEmpty { folders.values.sorted { ($0["name"] ?? "") < ($1["name"] ?? "") } }
                    else { (children[path] ?? [:]).values.map(fileRow) }
                return try reply(["entries": entries, "cursor": "complete", "has_more": false])
            case "/2/files/get_metadata":
                if let folder = folders.values.first(where: { $0["id"] == path || $0["path_lower"] == path.lowercased() }) {
                    return try reply(folder)
                }
                for (id, files) in children {
                    if let file = files.values.first(where: { $0["id"] == path || id + "/" + ($0["name"] ?? "") == path }) {
                        return try reply(fileRow(file))
                    }
                }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            case "/2/files/create_folder_v2":
                guard ["/Finished", "/Interrupted"].contains(path), folders[path] == nil,
                      fields["autorename"] as? Bool == false else { throw Failure.invalid }
                let name = String(path.dropFirst()), id = "id:" + name.lowercased()
                let folder = [".tag": "folder", "name": name, "id": id, "path_lower": path.lowercased()]
                folders[path] = folder
                children[id] = [:]
                submissions.append(path)
                return try reply(["metadata": folder])
            case "/2/files/download":
                guard let file = children["id:original"]?.values.first(where: { path == "rev:" + ($0["rev"] ?? "") }),
                      let name = file["name"], let bytes = expectedFiles[name] else { throw Failure.invalid }
                sourceReads += 1
                let (_, body, _) = try reply(fileRow(file))
                return (200, bytes, String(decoding: body, as: UTF8.self))
            case "/2/files/upload":
                let parts = path.split(separator: "/").map(String.init)
                guard parts.count == 2, let folder = folders.values.first(where: { $0["id"] == parts[0] }),
                      let parentPath = folder["path_lower"], let expected = expectedFiles[parts[1]],
                      children[parts[0]]?[parts[1]] == nil, let bytes = request.httpBody,
                      bytes == expected,
                      (fields["mode"] as? [String: String])?[".tag"] == "add",
                      fields["strict_conflict"] as? Bool == true, fields["autorename"] as? Bool == false else { throw Failure.invalid }
                let digest = Self.digest(bytes)
                guard fields["content_hash"] as? String == digest else { throw Failure.invalid }
                let name = parts[1], file = [".tag": "file", "name": name, "id": parts[0] + "-" + name.prefix(1).lowercased(),
                    "path_lower": parentPath + "/" + name.lowercased(), "size": String(bytes.count),
                    "rev": "0123456789abcdef", "content_hash": digest]
                children[parts[0]]?[name] = file
                submissions.append(path)
                if path == "id:interrupted/B.txt" { return (503, Data(), nil) }
                return try reply(fileRow(file))
            default: throw Failure.invalid
            }
        }
    }

    private static func verifyEarlierDropboxCopy(_ owner: DropboxTabController, in browser: BrowserViewController,
        reads: GeneratedProviderBodyReads, submissions: GeneratedWebDAVFolderCreates) async throws {
        guard let selected = owner.page?.items.firstIndex(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(selected)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.copyEarlierDropboxVersion(_:))
        let file = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: file),
              owner.table.contextMenuProvider?()?.item(withTitle: "Copy Earlier Dropbox Version…") != nil
        else { throw Failure.missingButton }
        let restore = #selector(BrowserViewController.restoreEarlierDropboxVersion(_:))
        guard let restoreItem = BrowserMenus.commandItem(restore, in: file), browser.validateMenuItem(restoreItem),
              owner.table.contextMenuProvider?()?.item(withTitle: restoreItem.title) != nil else { throw Failure.missingButton }
        let previousPrompt = browser.operationNamePrompt
        defer {
            browser.operationNamePrompt = previousPrompt
            owner.versionCopyChoiceForVerification = nil
        }
        var inspections = 0, confirm = false
        owner.versionCopyChoiceForVerification = { history, view in
            guard history.versions.count == 1, let version = history.versions.first, version.canCopyToNewFile,
                  find("Choose Version", in: view) != nil, find("Cancel", in: view) != nil else { return nil }
            inspections += 1
            return confirm ? version.id : nil
        }
        browser.operationNamePrompt = { title, name in
            title == "Copy Earlier Dropbox Version" && name == "Verified (earlier version).txt" ? "Earlier.txt" : nil
        }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The File command did not open the version copy review")
        try await wait("Cancel the earlier Dropbox version copy") { inspections == 1 && !owner.isLoading }
        let checkedBefore = await reads.count, writtenBefore = await submissions.contains("Earlier.txt")
        try require(checkedBefore == 0 && !writtenBefore, "Cancel fetched or uploaded an earlier revision")
        confirm = true
        try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
            "The File command did not dispatch the reviewed copy")
        try await wait("Complete the exact earlier Dropbox copy") {
            inspections == 2 && !owner.isLoading && owner.actionStatus == "Copied the earlier version in Dropbox."
                && owner.page?.items.contains(where: { $0.name == "Earlier.txt" }) == true
                && owner.page?.items.contains(where: { $0.name == "Verified.txt" }) == true
        }
        let checked = await reads.count, written = await submissions.contains("Earlier.txt")
        try require(checked == 1 && written, "The earlier copy did not settle once with the pinned revision payload")
    }

    static func verifyDropboxPersonal(in browser: BrowserViewController, root: URL) async throws {
        let panel = try await ApplicationDropbox.shared.verifyConnectionSurface(settings: browser.settings,
            capture: root.appendingPathComponent("dropbox-personal-connection.png"), access: .personalDropbox)
        try require(panel, "The personal Dropbox chooser makes the read-only grant explicit")
        let folder = #"{".tag":"folder","id":"id:photos","name":"Photos","path_lower":"/photos"}"#
        let child = #"{".tag":"file","id":"id:fixture","name":"A.txt","path_lower":"/photos/a.txt","size":0,"rev":"0123456789abcdef","content_hash":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#
        let bytes = Data(repeating: 81, count: (16 << 20) + 37)
        let largeMetadata = #"{"id":"id:large","name":"Large.txt","path_lower":"/photos/large.txt","size":\#(bytes.count),"rev":"1123456789abcdef","content_hash":"0890b2ae2492933e3c808f71542f9d596c401453fb5b1a25e92ee5120b64e986"}"#
        let large = #"{".tag":"file","# + largeMetadata.dropFirst()
        let largeReads = GeneratedProviderBodyReads(), readback = GeneratedUploadRelease()
        let olderBytes = Data(repeating: 82, count: bytes.count)
        let olderMetadata = #"{"id":"id:large","name":"Large.txt","path_lower":"/photos/large.txt","size":\#(olderBytes.count),"rev":"2123456789abcdef","server_modified":"2026-11-24T10:00:00Z","content_hash":"e981911efb7c597aa035e4a88d523e222148634c43d98d61685b70d5616454be"}"#
        let olderReads = GeneratedProviderBodyReads(), olderReadback = GeneratedUploadRelease()
        let scope = #"{".tag":"root","root":"1842"}"#
        let session = DropboxSession(generatedRequest: { request, limit in
            let media = request.url?.path == "/2/files/download"
            guard request.url?.host == (media ? "content.dropboxapi.com" : "api.dropboxapi.com"),
                  request.httpMethod == "POST" else { throw Failure.invalid }
            let pathRoot = request.value(forHTTPHeaderField: "Dropbox-API-Path-Root")
            switch request.url?.path {
            case "/oauth2/token":
                guard pathRoot == nil, request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.invalid }
                return (200, Data(#"{"access_token":"generated-personal","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            case "/2/users/get_current_account":
                guard pathRoot == nil else { throw Failure.invalid }
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false,"team":null,"is_paired":false,"account_type":{".tag":"basic"},"root_info":{".tag":"user","root_namespace_id":"1842","home_namespace_id":"1842"}}"#.utf8), nil)
            case "/2/users/get_space_usage":
                guard pathRoot == nil, request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-personal"
                else { throw Failure.invalid }
                return (200, Data(#"{"used":128,"allocation":{".tag":"individual","allocated":512}}"#.utf8), nil)
            case "/2/files/list_folder":
                guard pathRoot == scope, let data = request.httpBody,
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let path = body["path"] as? String, ["", "id:photos"].contains(path) else { throw Failure.invalid }
                let listed = path.isEmpty ? folder : child + "," + large
                return (200, Data(#"{"entries":[\#(listed)],"cursor":"done","has_more":false}"#.utf8), nil)
            case "/2/files/get_metadata":
                guard pathRoot == scope, let data = request.httpBody,
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalid }
                if body["path"] as? String == "id:large" {
                    if await largeReads.count > 0 { try await readback.waitForRelease() }
                    return (200, Data(large.utf8), nil)
                }
                return (200, Data(folder.utf8), nil)
            case "/2/files/list_revisions":
                guard pathRoot == scope, let data = request.httpBody,
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      body["path"] as? String == "id:large", (body["mode"] as? [String: String])?[".tag"] == "id"
                else { throw Failure.invalid }
                if await olderReads.count > 0 { try await olderReadback.waitForRelease() }
                return (200, Data(#"{"entries":[\#(largeMetadata),\#(olderMetadata)],"is_deleted":false,"has_more":false}"#.utf8), nil)
            case "/2/files/download":
                guard pathRoot == scope, limit == bytes.count, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-personal",
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      let argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg")
                else { throw Failure.invalid }
                if argument == #"{"path":"rev:2123456789abcdef"}"# {
                    await olderReads.record()
                    return (200, olderBytes, olderMetadata)
                }
                guard argument == #"{"path":"rev:1123456789abcdef"}"# else { throw Failure.invalid }
                await largeReads.record()
                return (200, bytes, largeMetadata)
            default: throw Failure.invalid
            }
        })
        let approval = try DropboxConsent.generated(access: .personalDropbox)
        let page = try await session.connect(approval.consent, callback: approval.callback, nickname: "Generated Dropbox")
        let local = browser.activeID
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open the personal Dropbox tab")
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        let tab = browser.activeID
        try await wait("Show the read-only Personal Dropbox context") {
            browser.statusContext.stringValue.contains("Personal") && !owner.isLoading
        }
        try require(!owner.canCreateItems && !owner.canCreateFiles && !owner.canReviewActivity,
            "Personal Dropbox received an App Folder write or activity action")
        try require(browser.statusContextButton.title == "Check Storage" && browser.statusContextButton.actionHandler != nil,
            "The Personal Dropbox footer omitted the account storage action")
        guard let checkStorage = owner.table.contextMenuProvider?()?.item(withTitle: "Check Dropbox Storage"),
              let checkAction = checkStorage.action else { throw Failure.missingButton }
        try require(NSApp.sendAction(checkAction, to: checkStorage.target, from: checkStorage), "Check Personal Dropbox storage")
        try await wait("Show Dropbox account storage without hiding the read-only connection") {
            owner.storageStatus == .personal(used: 128, allocated: 512) && !owner.isLoading
                && browser.statusContext.stringValue.contains("Personal · Read-only")
                && browser.statusStorage.usage == .init(used: 128, limit: 512)
        }
        owner.listing.selectSourceIndex(0)
        browser.focusBrowserContent()
        owner.activateSelection()
        try await wait("Open the checked personal home child") { !owner.isLoading && owner.page?.items.map(\.name) == ["A.txt", "Large.txt"] }
        try require(owner.page?.reconnectIdentity == page.reconnectIdentity && !owner.canCreateFiles,
            "Opening a personal folder changed its account or file access")
        try await verifyLargeDropboxDownload(owner, in: browser, root: root, bytes: bytes, reads: largeReads, readback: readback)
        try await verifyLargeDropboxDownload(owner, in: browser, root: root, bytes: olderBytes, reads: olderReads,
            readback: olderReadback, earlier: true)
        try require(await largeReads.count == 1, "Downloading the earlier version read the current file again")
        browser.closeTab(id: tab)
        await ApplicationDropbox.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationDropbox.shared.hasManagedSession, "Close the personal Dropbox session")
    }

    static func verifyDropboxPersonalFolder(in browser: BrowserViewController, root: URL) async throws {
        try require(try await ApplicationDropbox.shared.verifyConnectionSurface(settings: browser.settings,
            capture: root.appendingPathComponent("personal-dropbox-folder-consent.png"), access: .personalDropbox),
            "Personal folder creation is a separate unchecked option at sign-in")
        let scope = #"{".tag":"root","root":"1842"}"#
        let folder = #"{".tag":"folder","id":"id:created","name":"Created","path_lower":"/created"}"#
        let response = #"{"metadata":{"id":"id:created","name":"Created","path_lower":"/created"}}"#
        let writes = GeneratedProviderBodyReads()
        let session = DropboxSession(generatedRequest: { request, _ in
            guard request.httpMethod == "POST", request.url?.host == "api.dropboxapi.com" else { throw Failure.invalid }
            let pathRoot = request.value(forHTTPHeaderField: "Dropbox-API-Path-Root")
            switch request.url?.path {
            case "/oauth2/token":
                guard pathRoot == nil else { throw Failure.invalid }
                return (200, Data(#"{"access_token":"generated-personal","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read files.content.write","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            case "/2/users/get_current_account":
                guard pathRoot == nil else { throw Failure.invalid }
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false,"team":null,"is_paired":false,"account_type":{".tag":"basic"},"root_info":{".tag":"user","root_namespace_id":"1842","home_namespace_id":"1842"}}"#.utf8), nil)
            default: break
            }
            guard pathRoot == scope, request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-personal",
                  let data = request.httpBody, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = body["path"] as? String else { throw Failure.invalid }
            switch request.url?.path {
            case "/2/files/list_folder":
                guard path == "" || path == "id:created" else { throw Failure.invalid }
                let created = await writes.count == 1
                let visible = path.isEmpty && created ? folder : ""
                return (200, Data(#"{"entries":[\#(visible)],"cursor":"done","has_more":false}"#.utf8), nil)
            case "/2/files/get_metadata":
                guard ["/Created", "id:created"].contains(path) else { throw Failure.invalid }
                if await writes.count == 1 { return (200, Data(folder.utf8), nil) }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            case "/2/files/create_folder_v2":
                guard path == "/Created", body["autorename"] as? Bool == false, await writes.count == 0 else {
                    throw Failure.invalid
                }
                await writes.record()
                return (200, Data(response.utf8), nil)
            default: throw Failure.invalid
            }
        })
        let grant = try DropboxConsent.generated(access: .personalDropbox, allowingPersonalFolderCreation: true)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open checked Personal Dropbox")
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        let state = root.appendingPathComponent("personal-dropbox-folder-review", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.publicationHistoryForVerification = .init(stateDirectory: state)
        browser.focusBrowserContent()
        let command = #selector(BrowserViewController.createFolder(_:))
        guard let menu = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        try require(owner.canCreateFolder && !owner.canCreateFiles && !owner.canUploadLocalFolder && browser.validateMenuItem(menu)
            && browser.statusContext.stringValue.contains("New folders allowed"), "Only top-level folder creation is exposed")
        let prompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = prompt }
        browser.operationNamePrompt = { _, _ in nil }
        try require(NSApp.sendAction(command, to: browser, from: menu), "Offer the Personal Dropbox folder review")
        try await wait("Cancel new folder") { !owner.isLoading }
        try require(await writes.count == 0, "Cancel submitted a folder")
        browser.operationNamePrompt = { title, _ in title == "New Dropbox Folder" ? "Created" : nil }
        try require(NSApp.sendAction(command, to: browser, from: menu), "Create one reviewed folder")
        try await wait("Show the new Dropbox folder") { !owner.isLoading && owner.page?.items.map(\.name) == ["Created"] }
        try require(await writes.count == 1, "The app did not submit one folder creation")
        owner.listing.selectSourceIndex(0)
        owner.activateSelection()
        try await wait("Open the new folder") { !owner.isLoading && owner.page?.folder.name == "Created" }
        try require(!owner.canCreateFolder && !owner.canCreateFiles && !browser.validateMenuItem(menu),
            "Opening a nested folder did not grant a write")
        await ApplicationDropbox.shared.closeAndDrain()
    }

    static func verifyDropboxPersonalFile(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data("Generated Dropbox upload\n".utf8), name = "Added.txt", rev = "0123456789abcdef"
        let input = root.appendingPathComponent("source/Local.txt")
        try bytes.write(to: input, options: .withoutOverwriting)
        let hash = SHA256.hash(data: Data(SHA256.hash(data: bytes))).map { String(format: "%02x", $0) }.joined()
        let parent = "id:reports", target = "id:reports/Added.txt"
        let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
        let metadata = #""id":"id:added","name":"Added.txt","path_lower":"/reports/added.txt","size":\#(bytes.count),"rev":"\#(rev)","content_hash":"\#(hash)","has_explicit_shared_members":false"#
        let file = #"{".tag":"file",\#(metadata)}"#
        let writes = GeneratedProviderBodyReads(), reads = GeneratedProviderBodyReads()
        let session = DropboxSession(generatedRequest: { request, maximum in
            guard request.httpMethod == "POST" else { throw Failure.invalid }
            if request.url?.path == "/oauth2/token" {
                return (200, Data(#"{"access_token":"generated-personal","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read files.content.write","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            }
            if request.url?.path == "/2/users/get_current_account" {
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false,"team":null,"is_paired":false,"account_type":{".tag":"basic"},"root_info":{".tag":"user","root_namespace_id":"1842","home_namespace_id":"1842"}}"#.utf8), nil)
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-personal",
                  request.value(forHTTPHeaderField: "Dropbox-API-Path-Root") == #"{".tag":"root","root":"1842"}"# else { throw Failure.invalid }
            let argument = request.value(forHTTPHeaderField: "Dropbox-API-Arg").map { Data($0.utf8) } ?? request.httpBody
            guard let argument, let options = try JSONSerialization.jsonObject(with: argument) as? [String: Any],
                  let path = options["path"] as? String else { throw Failure.invalid }
            switch request.url?.path {
            case "/2/files/list_folder":
                guard path.isEmpty || path == parent else { throw Failure.invalid }
                let hasUpload = await writes.count == 1
                let current = path.isEmpty ? folder : hasUpload ? file : ""
                return (200, Data(#"{"entries":[\#(current)],"cursor":"done","has_more":false}"#.utf8), nil)
            case "/2/files/get_metadata":
                if path == parent { return (200, Data(folder.utf8), nil) }
                guard [target, "id:added"].contains(path) else { throw Failure.invalid }
                if await writes.count == 1 { return (200, Data(file.utf8), nil) }
                return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
            case "/2/files/upload":
                guard request.url?.host == "content.dropboxapi.com", path == target, request.httpBody == bytes,
                      (options["mode"] as? [String: String]) == [".tag": "add"], options["autorename"] as? Bool == false,
                      options["strict_conflict"] as? Bool == true, options["content_hash"] as? String == hash,
                      await writes.count == 0 else { throw Failure.invalid }
                await writes.record()
                return (200, Data("{\(metadata)}".utf8), nil)
            case "/2/files/download":
                guard request.url?.host == "content.dropboxapi.com", path == "rev:" + rev,
                      request.httpBody == nil, maximum == bytes.count, await writes.count == 1 else { throw Failure.invalid }
                await reads.record()
                return (200, bytes, "{\(metadata)}")
            default: throw Failure.invalid
            }
        })
        let grant = try DropboxConsent.generated(access: .personalDropbox, personalFileAccess: .personalFolders)
        let page = try await session.connect(grant.consent, callback: grant.callback)
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser), "Open file-approved Personal Dropbox")
        guard let owner = browser.currentDropboxTab, let table = owner.table.dataSource else { throw Failure.invalid }
        let state = root.appendingPathComponent("personal-dropbox-file-review", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        owner.publicationHistoryForVerification = .init(stateDirectory: state)
        browser.focusBrowserContent()
        owner.listing.selectSourceIndex(0)
        owner.activateSelection()
        try await wait("Open the checked personal folder") { !owner.isLoading && owner.page?.folder.name == "Reports" }
        let menu = BrowserMenus.menu(.file, target: browser)
        let upload = #selector(BrowserViewController.uploadDropboxFile(_:))
        try require(owner.canAddFiles && !owner.canCreateFiles && !owner.canCreateFolder && !owner.canReceivePaneCopy
            && BrowserMenus.commandItem(upload, in: menu)?.title == "Upload File to Dropbox…"
            && browser.commandEnabled(upload) && browser.statusContext.stringValue.contains("New files allowed"),
            "Personal upload adds new files without granting other App Folder writes")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects([input as NSURL]), "Offer one disposable file")
        let oldPrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = oldPrompt }
        browser.operationNamePrompt = { _, _ in nil }
        let canceled = FixtureDraggingInfo(board: board, source: nil, sequence: 1207, allowed: .copy)
        try require(table.tableView?(owner.table, acceptDrop: canceled, row: -1, dropOperation: .on) == true,
            "Present the new-name review for a local drag")
        try await wait("Cancel Personal Dropbox upload") { !owner.isLoading }
        try require(await writes.count == 0, "Cancel created no remote file")
        browser.operationNamePrompt = { title, _ in title == "Upload to Dropbox" ? name : nil }
        let accepted = FixtureDraggingInfo(board: board, source: nil, sequence: 1208, allowed: .copy)
        try require(table.tableView?(owner.table, validateDrop: accepted, proposedRow: -1, proposedDropOperation: .on) == .copy
            && table.tableView?(owner.table, acceptDrop: accepted, row: -1, dropOperation: .on) == true,
            "Offer one checked, new-name local Copy")
        try await wait("Refresh the Personal Dropbox upload") { !owner.isLoading && owner.page?.items.map(\.name) == [name] }
        let counts = await (writes.count, reads.count)
        let preserved = try Data(contentsOf: input) == bytes
        try require(counts == (1, 1) && preserved, "Read back only one file and retain the local original")
        await ApplicationDropbox.shared.closeAndDrain()
    }

    private static func verifyLargeDropboxDownload(_ owner: DropboxTabController, in browser: BrowserViewController, root: URL,
        bytes: Data, reads: GeneratedProviderBodyReads, readback: GeneratedUploadRelease, earlier: Bool = false) async throws {
        let state = root.appendingPathComponent("dropbox-staged-download", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent(earlier ? "dropbox-version-history" : "dropbox-staged-history", isDirectory: true)
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer {
            browser.recoverableFileOperations = prior
            owner.downloadDestinationForVerification = nil
            owner.downloadStagingForVerification = nil
            owner.versionChoiceForVerification = nil
            owner.versionDownloadDestinationForVerification = nil
            owner.publicationHistoryForVerification = nil
            Task { await readback.release() }
        }
        guard let index = owner.page?.items.firstIndex(where: { $0.name == "Large.txt" }) else { throw Failure.invalid }
        owner.listing.selectSourceIndex(index)
        browser.focusBrowserContent()
        let action = earlier ? #selector(BrowserViewController.showDropboxVersionHistory(_:))
            : #selector(BrowserViewController.downloadDropboxSelection(_:))
        if earlier {
            owner.publicationHistoryForVerification = DropboxPublicationHistory(stateDirectory: state)
            owner.versionChoiceForVerification = { report, view in
                guard !report.canCompare, let version = report.versions.first, version.requiresDownloadStaging,
                      !version.canReadText else { return nil }
                return choosesCloudVersionDownload(version.id, in: view)
            }
        } else {
            try require(!owner.canDownload, "The large Dropbox selection offered a download without staging")
        }
        owner.downloadStagingForVerification = state
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)), browser.validateMenuItem(item)
        else { throw Failure.missingButton }
        var choices = 0
        func setDestination(_ choose: @escaping () -> URL?) {
            if earlier { owner.versionDownloadDestinationForVerification = choose }
            else { owner.downloadDestinationForVerification = choose }
        }
        setDestination { choices += 1; return nil }
        try require(NSApp.sendAction(action, to: browser, from: item), "Open the Dropbox download chooser")
        try await wait("Cancel the Dropbox chooser") { !owner.isLoading }
        let readsAfterCancel = await reads.count
        try require(choices == 1 && readsAfterCancel == 0, "The Dropbox chooser did not cancel without a body read")
        let output = root.appendingPathComponent("Received Dropbox File.txt")
        setDestination { choices += 1; return output }
        try require(NSApp.sendAction(action, to: browser, from: item), "Choose a checked local Dropbox destination")
        try await wait("Show Dropbox byte progress during the final check") {
            owner.isLoading && owner.uploadProgress == .init(completed: bytes.count, total: bytes.count)
                && browser.status.stringValue.contains(earlier ? "Downloading the earlier Dropbox version" : "Downloading from Dropbox")
        }
        try require(!FileManager.default.fileExists(atPath: output.path), "Dropbox published before the final revision check")
        await readback.release()
        let settled = earlier ? "Downloaded the earlier version." : "Downloaded from Dropbox."
        try await wait("Save the checked Dropbox download") { !owner.isLoading && owner.actionStatus == settled }
        let saved = await Task.detached { OperationAccessFixtureIO.readRegular(output, maximum: bytes.count) }.value
        try require(saved == bytes && choices == 2 && !owner.canCreateFiles, "Dropbox changed the file data or the read-only scope")
        let isMarked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        try require(await reads.count == 1 && isMarked,
            "The Dropbox body read or public quarantine witness was incorrect")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the separate Dropbox output")
    }

    static func verifyDropboxDeletedEntries(in browser: BrowserViewController, root: URL, copying: Bool) async throws {
        let bytes = Data("An earlier Dropbox note\n".utf8)
        let reads = GeneratedProviderBodyReads()
        let submissions = GeneratedWebDAVFolderCreates()
        let digest = SHA256.hash(data: Data(SHA256.hash(data: bytes))).map { String(format: "%02x", $0) }.joined()
        let metadata = """
            {"id":"id:removed","name":"Removed.txt","path_lower":"/removed.txt","size":\(bytes.count),
             "server_modified":"2026-11-24T10:00:00Z","rev":"1123456789abcdef","content_hash":"\(digest)"}
            """
        let removed = #"{".tag":"deleted","name":"Removed.txt","path_lower":"/removed.txt"}"#
        let name = "Recovered.txt"
        let copied = (#"{".tag":"file","# + metadata.dropFirst())
            .replacingOccurrences(of: "id:removed", with: "id:recovered")
            .replacingOccurrences(of: "Removed.txt", with: name)
            .replacingOccurrences(of: "/removed.txt", with: "/recovered.txt")
        let session = DropboxSession(generatedRequest: { request, maximum in
            guard let url = request.url, request.httpMethod == "POST" else { throw DropboxFailure.unexpectedReply }
            let argument = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let reply: String
            switch url.path {
            case "/oauth2/token":
                let writes = copying ? " files.content.write" : ""
                reply = #"{"access_token":"generated-token","token_type":"bearer","expires_in":3600,"account_id":"dbid:generated","scope":"account_info.read files.metadata.read files.content.read\#(writes)"}"#
            case "/2/users/get_current_account":
                reply = #"{"account_id":"dbid:generated","disabled":false}"#
            case "/2/files/list_folder":
                guard argument?["path"] as? String == "", argument?["recursive"] as? Bool == false else { throw DropboxFailure.changed }
                var rows = argument?["include_deleted"] as? Bool == true ? [removed] : []
                if await submissions.contains(name) { rows.append(copied) }
                reply = #"{"entries":[\#(rows.joined(separator: ","))],"has_more":false,"cursor":"generated-end"}"#
            case "/2/files/get_metadata":
                switch argument?["path"] as? String {
                case "/removed.txt" where argument?["include_deleted"] as? Bool == true: reply = removed
                case "/Recovered.txt", "id:recovered":
                    guard copying else { throw DropboxFailure.changed }
                    guard await submissions.contains(name) else {
                        return (409, Data(#"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#.utf8), nil)
                    }
                    reply = copied
                default: throw DropboxFailure.changed
                }
            case "/2/files/list_revisions":
                guard argument?["path"] as? String == "/removed.txt", argument?["limit"] as? Int == 1,
                      argument?["mode"] as? [String: String] == [".tag": "path"] else { throw DropboxFailure.changed }
                reply = #"{"entries":[\#(metadata)],"is_deleted":true,"server_deleted":"2026-11-25T10:00:00Z"}"#
            case "/2/files/download":
                guard maximum >= bytes.count, let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let fields = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: String],
                      fields["path"] == "rev:1123456789abcdef" else { throw DropboxFailure.changed }
                await reads.record()
                return (200, bytes, metadata)
            case "/2/files/upload":
                guard copying, request.httpBody == bytes, let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let fields = try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any],
                      fields["path"] as? String == "/" + name, fields["content_hash"] as? String == digest,
                      fields["mode"] as? [String: String] == [".tag": "add"], fields["autorename"] as? Bool == false,
                      fields["strict_conflict"] as? Bool == true, await submissions.record(name) else { throw DropboxFailure.changed }
                reply = copied
            default: throw DropboxFailure.unexpectedReply
            }
            return (200, Data(reply.utf8), nil)
        })
        let auth = try DropboxConsent.generated(allowingNewItems: copying)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        try require(page.items.isEmpty && ApplicationDropbox.shared.installGenerated(session, page: page, in: browser),
            "The empty Dropbox folder did not open as a native tab")
        let tab = browser.activeID
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        owner.deletedEntryChoiceForVerification = { report, content in
            @MainActor func offersCheck(_ view: NSView) -> Bool {
                if let button = view as? NSButton, button.title == "Check Earlier Version…" { return button.isEnabled }
                return view.subviews.contains { offersCheck($0) }
            }
            guard !report.isIncomplete, report.items.count == 1, let item = report.items.first,
                  item.name == "Removed.txt", offersCheck(content) else { return nil }
            return item.id
        }
        defer { owner.deletedEntryChoiceForVerification = nil }
        let action = #selector(BrowserViewController.showDropboxDeletedEntries(_:))
        if copying {
            let state = root.appendingPathComponent("dropbox-deleted-copy-state", isDirectory: true)
            try await PrivateStateDirectory(directory: state).prepare()
            owner.publicationHistoryForVerification = DropboxPublicationHistory(stateDirectory: state)
            let previous = browser.operationNamePrompt
            defer {
                browser.operationNamePrompt = previous
                owner.deletedCopyDestinationForVerification = nil
                owner.publicationHistoryForVerification = nil
            }
            var choices = 0, confirm = false
            owner.deletedCopyDestinationForVerification = { view in
                @MainActor func hasOptions(_ view: NSView) -> Bool {
                    if let table = view as? NSTableView, table.numberOfRows == 2 { return true }
                    return view.subviews.contains { hasOptions($0) }
                }
                guard hasOptions(view), find("Continue…", in: view) != nil, find("Cancel", in: view) != nil else { return nil }
                choices += 1
                return confirm ? true : nil
            }
            browser.operationNamePrompt = { title, suggested in
                title == "Save a New Dropbox Copy" && suggested == "Removed (earlier version).txt" ? name : nil
            }
            let go = BrowserMenus.menu(.go, target: browser)
            guard let command = BrowserMenus.commandItem(action, in: go) else { throw Failure.missingButton }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
                "The Go command did not open checked deleted versions")
            try await wait("Cancel copy of a removed Dropbox version") { choices == 1 && !owner.isLoading }
            let readCount = await reads.count, published = await submissions.names
            try require(readCount == 0 && published.isEmpty, "Cancellation submitted a Dropbox copy")
            confirm = true
            try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
                "The Go command did not dispatch the checked new Dropbox copy")
            try await wait("Complete a new Dropbox copy of a removed version") {
                choices == 2 && !owner.isLoading && owner.actionStatus == "Copied the removed version in Dropbox."
                    && owner.page?.items.map(\.name) == [name]
            }
            let finalReads = await reads.count, finalSubmissions = await submissions.names
            try require(finalReads == 1 && finalSubmissions == [name], "The Dropbox copy did not use exactly one checked version read and add")
        } else {
            try await verifyCloudVersionDownload(in: browser, root: root, action: action, menuKind: .go, bytes: bytes, reads: reads,
                page: { owner.page?.id }, settled: { !owner.isLoading }, status: { owner.actionStatus }) {
                    owner.versionDownloadDestinationForVerification = $0
                }
        }
        browser.closeTab(id: tab)
        await ApplicationDropbox.shared.closeAndDrain()
    }

    static func verifyDropboxBrowser(in browser: BrowserViewController, root: URL, onlyEarlierCopy: Bool = false,
                                             onlyStagedUpload: Bool = false, onlyStoredRestore: Bool = false,
                                             onlyFileLock: Bool = false, onlyChecksum: Bool = false) async throws {
        if !onlyEarlierCopy, !onlyStagedUpload, !onlyStoredRestore, !onlyFileLock, !onlyChecksum {
            let routes = CloudConnectionChooser.newConnectionRoutes(in: browser)
            let hasDropbox = routes.contains { route in
                if case .dropbox = route { return true }
                return false
            }
            try require(hasDropbox == ApplicationDropbox.available,
                "The Dropbox entry point disagreed with Development configuration")
            let panel = try await ApplicationDropbox.shared.verifyConnectionSurface(settings: browser.settings,
                capture: root.appendingPathComponent("connection.png"))
            try require(panel, "Dropbox did not have a native browser-approval panel")
        }
        let folder = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
        let file = if onlyFileLock {
            """
            {".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":3,
            "rev":"0123456789abcdef","content_hash":"\(String(repeating: "a", count: 64))",
            "sharing_info":{"read_only":true,"parent_shared_folder_id":"private-folder"},
            "file_lock_info":
              {"is_lockholder":false,"lockholder_name":"Generated Editor","lockholder_account_id":"dbid:omit",
               "created":"2026-11-24T10:00:00Z"}}
            """
        } else { #"{".tag":"file","id":"id:note","name":"Note.txt","path_lower":"/note.txt","size":3}"# }
        let child = #"{".tag":"file","id":"id:figures","name":"Figures.txt","path_lower":"/reports/figures.txt","size":8}"#
        let bytes = onlyStoredRestore ? Data(repeating: 0xFD, count: 68 << 10) : Data("A checked Dropbox note\n".utf8)
        let olderBytes = onlyStoredRestore ? Data(repeating: 0xD0, count: 70 << 10) : Data("An earlier Dropbox note\n".utf8)
        let currentDigest = SHA256.hash(data: Data(SHA256.hash(data: bytes))).map { String(format: "%02x", $0) }.joined()
        let versionFile = onlyStoredRestore ? "Verified.bin" : "Verified.txt"
        let originalPath = "/" + versionFile.lowercased()
        let olderDigest = SHA256.hash(data: Data(SHA256.hash(data: olderBytes))).map { String(format: "%02x", $0) }.joined()
        let olderMetadata = """
            {"id":"id:verified","name":"\(versionFile)","path_lower":"\(originalPath)","size":\(olderBytes.count),
             "server_modified":"2026-11-24T10:00:00Z","rev":"1123456789abcdef","content_hash":"\(olderDigest)"}
            """
        let earlierName = "Earlier.txt"
        let earlierCopy = (#"{".tag":"file","# + olderMetadata.dropFirst())
            .replacingOccurrences(of: "id:verified", with: "id:earlier-copy")
            .replacingOccurrences(of: "Verified.txt", with: earlierName).replacingOccurrences(of: "/verified.txt", with: "/earlier.txt")
        let downloadMetadata = """
            {"id":"id:verified","name":"\(versionFile)","path_lower":"\(originalPath)","size":\(bytes.count),
             "rev":"0123456789abcdef","content_hash":"\(currentDigest)"}
            """
        let verified = #"{".tag":"file","# + downloadMetadata.dropFirst()
        let restoreSubmission = "updated-checked-binary"
        let restoredMetadata = olderMetadata.replacingOccurrences(of: "1123456789abcdef", with: "2123456789abcdef")
        let restored = #"{".tag":"file","# + restoredMetadata.dropFirst()
        let renamed = verified.replacingOccurrences(of: "Verified.txt", with: "Renamed.txt")
            .replacingOccurrences(of: "/verified.txt", with: "/renamed.txt")
        let duplicateName = "Renamed Copy.txt"
        let duplicated = renamed.replacingOccurrences(of: "id:verified", with: "id:duplicated")
            .replacingOccurrences(of: "Renamed.txt", with: duplicateName).replacingOccurrences(of: "/renamed.txt", with: "/renamed copy.txt")
        let uploaded = verified.replacingOccurrences(of: "id:verified", with: "id:uploaded")
            .replacingOccurrences(of: "Verified.txt", with: "Uploaded.txt").replacingOccurrences(of: "/verified.txt", with: "/uploaded.txt")
        let largeFirst = Data(repeating: 0x42, count: onlyStagedUpload ? DropboxUploadSelection.maximumBytes : 0)
        let largeTail = Data("Generated partial block".utf8)
        let largeBytes = largeFirst + largeTail
        let largeSHA = Data(SHA256.hash(data: largeBytes))
        let largeDigest = SHA256.hash(data: Data(SHA256.hash(data: largeFirst)) + Data(SHA256.hash(data: largeTail)))
            .map { String(format: "%02x", $0) }.joined()
        let largeName = "Large Upload.bin"
        let largeAsset = """
            {".tag":"file","id":"id:large","name":"\(largeName)","path_lower":"/large upload.bin","size":\(largeBytes.count),
             "rev":"0123456789abcdef","content_hash":"\(largeDigest)"}
            """
        let largeReadback = GeneratedUploadRelease()
        let createdFolder = #"{".tag":"folder","id":"id:generated-folder","name":"Created","path_lower":"/created"}"#
        let nestedFile = #"{".tag":"file","id":"id:nested","name":"Nested.txt","path_lower":"/reports/nested.txt","size":0,"rev":"0123456789abcdef","content_hash":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#
        let submissions = GeneratedWebDAVFolderCreates()
        let groupNames = ["Group First.txt", "Group Second.txt"]
        let groupID = ["id:group-first", "id:group-second"]
        let groupRevisions = ["a1123456789abcde", "a2123456789abcde"]
        let groupReads = GeneratedProviderBodyReads()
        let originalReads = GeneratedProviderBodyReads()
        let historicalReads = GeneratedProviderBodyReads()
        let nameSearches = GeneratedProviderBodyReads()
        let checksumMetadata = GeneratedProviderBodyReads()
        let checkedSharingMetadata = GeneratedProviderBodyReads()
        let interruptedDownload = GeneratedUploadRelease()
        let trashSubmission = "trashed-group-first"
        let groupRows = groupNames.enumerated().map { index, name in
            verified.replacingOccurrences(of: "Verified.txt", with: name)
                .replacingOccurrences(of: "/verified.txt", with: "/" + name.lowercased())
                .replacingOccurrences(of: "id:verified", with: groupID[index])
                .replacingOccurrences(of: "0123456789abcdef", with: groupRevisions[index])
        }
        let groupRelease = GeneratedUploadRelease()
        let transport: @Sendable (URLRequest, Int) async throws -> (Int, Data, String?) = { request, _ in
            let isMedia = request.url?.path == "/2/files/download" || request.url?.path == "/2/files/upload"
            guard request.url?.host == (isMedia ? "content.dropboxapi.com" : "api.dropboxapi.com"),
                  request.httpMethod == "POST" else {
                throw DropboxFailure.invalidConfiguration
            }
            switch request.url?.path {
            case "/oauth2/token":
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { throw DropboxFailure.invalidConfiguration }
                return (200, Data(#"{"access_token":"generated-token","token_type":"bearer","scope":"account_info.read files.metadata.read files.content.read files.content.write","expires_in":3600,"account_id":"dbid:fixture"}"#.utf8), nil)
            case "/2/users/get_current_account":
                return (200, Data(#"{"account_id":"dbid:fixture","disabled":false,"name":{"display_name":"Generated Account"}}"#.utf8), nil)
            case "/2/users/get_space_usage":
                guard request.httpBody == nil, request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token"
                else { throw DropboxFailure.changed }
                return (200, Data(#"{"used":123,"allocation":{".tag":"team","used":456,"allocated":1024}}"#.utf8), nil)
            case "/2/files/list_folder":
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token",
                      let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let path = fields["path"] as? String else { throw DropboxFailure.incompleteGrant }
                let added = await submissions.contains("Created") ? "," + createdFolder : ""
                let uploadedRow = await submissions.contains("Uploaded.txt") ? "," + uploaded : ""
                let largeRow = await submissions.contains(largeName) ? "," + largeAsset : ""
                let duplicateRow = await submissions.contains(duplicateName) ? "," + duplicated : ""
                let earlierRow = await submissions.contains(earlierName) ? "," + earlierCopy : ""
                let currentFile: String
                if await submissions.contains("Renamed.txt") { currentFile = renamed }
                else if onlyStoredRestore, await submissions.contains(restoreSubmission) { currentFile = restored }
                else { currentFile = verified }
                let nested = await submissions.contains("Nested.txt") ? "," + nestedFile : ""
                var addedGroup = ""
                let isTrashed = await submissions.contains(trashSubmission)
                for index in groupNames.indices where await submissions.contains(groupNames[index]) && (index != 0 || !isTrashed) {
                    addedGroup += "," + groupRows[index]
                }
                let rows: String = if path == "" {
                    folder + "," + file + "," + currentFile + added + uploadedRow + duplicateRow + earlierRow + addedGroup + largeRow
                }
                    else if path == "id:reports" { child + nested } else { "" }
                let document = "{\"entries\":[\(rows)],\"cursor\":\"generated-end\",\"has_more\":false}"
                return (200, Data(document.utf8), nil)
            case "/2/files/search_v2":
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token",
                      let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      fields["query"] as? String == "Figures", let options = fields["options"] as? [String: Any],
                      options["path"] as? String == "", options["filename_only"] as? Bool == true,
                      options["max_results"] as? Int == 40 else { throw DropboxFailure.changed }
                await nameSearches.record()
                let result = #"{"matches":[{"metadata":{".tag":"metadata","metadata":\#(child)}}],"has_more":false}"#
                return (200, Data(result.utf8), nil)
            case "/2/files/get_metadata":
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      let path = fields["path"] as? String else { throw DropboxFailure.changed }
                let didRename = await submissions.contains("Renamed.txt")
                let absent = #"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#
                let checksSharing = fields["include_has_explicit_shared_members"] as? Bool == true
                let currentFile: String
                if didRename { currentFile = renamed }
                else if onlyStoredRestore, await submissions.contains(restoreSubmission) { currentFile = restored }
                else { currentFile = verified }
                let checkedFile = checksSharing ? #"{"has_explicit_shared_members":false,"# + currentFile.dropFirst() : currentFile
                if let index = groupNames.firstIndex(where: { path == "/" + $0 }) ?? groupID.firstIndex(of: path) {
                    let isTrashed = await submissions.contains(trashSubmission)
                    guard await submissions.contains(groupNames[index]), index != 0 || !isTrashed else {
                        return (409, Data(absent.utf8), nil)
                    }
                    let row = groupRows[index]
                    let checked = checksSharing ? #"{"has_explicit_shared_members":false,"# + row.dropFirst() : row
                    return (200, Data(checked.utf8), nil)
                }
                switch path {
                case "id:reports", "/reports": return (200, Data(folder.utf8), nil)
                case "id:figures": return (200, Data(child.utf8), nil)
                case "id:note" where onlyFileLock:
                    guard checksSharing, fields.count == 2 else { throw DropboxFailure.unexpectedReply }
                    await checkedSharingMetadata.record()
                    let checked = #"{"has_explicit_shared_members":true,"# + file.dropFirst()
                    let row = await checkedSharingMetadata.count == 1 ? checked
                        : checked.replacingOccurrences(of: "0123456789abcdef", with: "1123456789abcdef")
                    return (200, Data(row.utf8), nil)
                case "id:verified":
                    if onlyChecksum {
                        await checksumMetadata.record()
                        if await checksumMetadata.count >= 4 {
                            return (200, Data(verified.replacingOccurrences(of: "0123456789abcdef", with: "1123456789abcdef").utf8), nil)
                        }
                    }
                    return (200, Data(checkedFile.utf8), nil)
                case "/Verified.bin" where onlyStoredRestore: return (200, Data(checkedFile.utf8), nil)
                case "/Verified.txt": return didRename ? (409, Data(absent.utf8), nil) : (200, Data(checkedFile.utf8), nil)
                case "/Renamed.txt": return didRename ? (200, Data(checkedFile.utf8), nil) : (409, Data(absent.utf8), nil)
                case "id:generated-folder":
                    guard await submissions.contains("Created") else { throw DropboxFailure.changed }
                    return (200, Data(createdFolder.utf8), nil)
                case "id:uploaded":
                    guard await submissions.contains("Uploaded.txt") else { throw DropboxFailure.changed }
                    return (200, Data(uploaded.utf8), nil)
                case "id:large", "/" + largeName:
                    guard onlyStagedUpload, await submissions.contains(largeName) else { return (409, Data(absent.utf8), nil) }
                    if path == "id:large" { try await largeReadback.waitForRelease() }
                    return (200, Data(largeAsset.utf8), nil)
                case "id:duplicated", "/" + duplicateName:
                    if await submissions.contains(duplicateName) { return (200, Data(duplicated.utf8), nil) }
                    return (409, Data(absent.utf8), nil)
                case "id:earlier-copy", "/" + earlierName:
                    guard onlyEarlierCopy else { throw DropboxFailure.changed }
                    if await submissions.contains(earlierName) { return (200, Data(earlierCopy.utf8), nil) }
                    return (409, Data(absent.utf8), nil)
                case "id:reports/Nested.txt", "id:nested":
                    if await submissions.contains("Nested.txt") { return (200, Data(nestedFile.utf8), nil) }
                    return (409, Data(absent.utf8), nil)
                case "/Created", "/Unconfirmed.txt", "/Uploaded.txt":
                    return (409, Data(absent.utf8), nil)
                default: throw DropboxFailure.changed
                }
            case "/2/files/delete_v2":
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token",
                      let body = request.httpBody,
                      let fields = try JSONSerialization.jsonObject(with: body) as? [String: String],
                      fields == ["path": groupID[0], "parent_rev": groupRevisions[0]],
                      await submissions.record(trashSubmission) else { throw DropboxFailure.changed }
                return (200, Data("{\"metadata\":\(groupRows[0])}".utf8), nil)
            case "/2/files/list_revisions":
                guard let body = request.httpBody, let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      fields["path"] as? String == "id:verified", fields["limit"] as? Int == 20,
                      fields["mode"] as? [String: String] == [".tag": "id"] else { throw DropboxFailure.changed }
                return (200, Data("{\"entries\":[\(downloadMetadata),\(olderMetadata)],\"has_more\":false,\"is_deleted\":false}".utf8), nil)
            case "/2/files/download":
                guard let text = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let argument = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
                else { throw DropboxFailure.changed }
                if let index = groupRevisions.firstIndex(where: { argument["path"] == "rev:" + $0 }) {
                    await groupReads.record()
                    if index == 1, await groupReads.count > 2 { try await interruptedDownload.waitForRelease() }
                    let row = groupRows[index].replacingOccurrences(of: #"".tag":"file","#, with: "")
                    return (200, bytes, row)
                }
                switch argument["path"] {
                case "rev:0123456789abcdef":
                    await originalReads.record()
                    let current = await submissions.contains("Renamed.txt")
                        ? renamed.replacingOccurrences(of: #"".tag":"file","#, with: "") : downloadMetadata
                    return (200, bytes, current)
                case "rev:1123456789abcdef":
                    await historicalReads.record()
                    return (200, olderBytes, olderMetadata)
                case "rev:2123456789abcdef" where onlyStoredRestore:
                    guard await submissions.contains(restoreSubmission) else { throw DropboxFailure.changed }
                    await originalReads.record()
                    return (200, olderBytes, restoredMetadata)
                default: throw DropboxFailure.changed
                }
            case "/2/files/create_folder_v2":
                guard let body = request.httpBody, let argument = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      argument["path"] as? String == "/Created", argument["autorename"] as? Bool == false,
                      await submissions.record("Created") else { throw DropboxFailure.changed }
                return (200, Data(("{\"metadata\":" + createdFolder + "}").utf8), nil)
            case "/2/files/move_v2":
                guard let body = request.httpBody, let argument = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      argument["from_path"] as? String == "id:verified", argument["to_path"] as? String == "/Renamed.txt",
                      argument["autorename"] as? Bool == false, argument["allow_ownership_transfer"] as? Bool == false,
                      await submissions.record("Renamed.txt") else { throw DropboxFailure.changed }
                return (200, Data(("{\"metadata\":" + renamed + "}").utf8), nil)
            case "/2/files/upload":
                guard let text = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                      let argument = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let path = argument["path"] as? String,
                      argument["strict_conflict"] as? Bool == true, argument["autorename"] as? Bool == false else {
                    throw DropboxFailure.changed
                }
                if onlyStoredRestore {
                    guard path == "id:verified", request.httpBody == olderBytes,
                          argument["mode"] as? [String: String] == [".tag": "update", "update": "0123456789abcdef"],
                          argument["content_hash"] as? String == olderDigest,
                          await submissions.record(restoreSubmission) else { throw DropboxFailure.changed }
                    return (200, Data(restoredMetadata.utf8), nil)
                }
                guard (argument["mode"] as? [String: String])?[".tag"] == "add" else { throw DropboxFailure.changed }
                if let index = groupNames.firstIndex(where: { path == "/" + $0 }), request.httpBody == bytes {
                    if index == 0 { try await groupRelease.waitForRelease() }
                    guard await submissions.record(groupNames[index]) else { throw DropboxFailure.changed }
                    let untagged = groupRows[index].replacingOccurrences(of: #"".tag":"file","#, with: "")
                    return (200, Data(untagged.utf8), nil)
                }
                if onlyStagedUpload, path == "/" + largeName {
                    guard request.httpBody == nil, let stream = request.httpBodyStream,
                          request.value(forHTTPHeaderField: "Content-Length") == String(largeBytes.count),
                          argument["content_hash"] as? String == largeDigest,
                          matchesStream(stream, count: largeBytes.count, digest: largeSHA),
                          await submissions.record(largeName) else { throw DropboxFailure.changed }
                    return (200, Data(largeAsset.utf8), nil)
                }
                if path == "/Unconfirmed.txt", request.httpBody == Data(), await submissions.record("Unconfirmed.txt") {
                    return (503, Data(), nil)
                }
                if path == "id:reports/Nested.txt", request.httpBody == Data(), await submissions.record("Nested.txt") {
                    return (200, Data(nestedFile.utf8), nil)
                }
                if path == "/Uploaded.txt", request.httpBody == bytes,
                   argument["content_hash"] as? String == "f814a036208e58bed2241c1de84dd8fdcdea54898b270f89e9a597fdd3c35b6a",
                   await submissions.record("Uploaded.txt") {
                    return (200, Data(uploaded.utf8), nil)
                }
                if path == "/" + duplicateName, request.httpBody == bytes, await submissions.record(duplicateName) {
                    return (200, Data(duplicated.utf8), nil)
                }
                if onlyEarlierCopy, path == "/" + earlierName, request.httpBody == olderBytes,
                   argument["content_hash"] as? String == olderDigest, await submissions.record(earlierName) {
                    return (200, Data(earlierCopy.utf8), nil)
                }
                throw DropboxFailure.changed
            default:
                throw DropboxFailure.unexpectedReply
            }
        }
        let session = DropboxSession(generatedRequest: transport)
        let auth = try DropboxConsent.generated(allowingNewItems: true)
        let page = try await session.connect(auth.consent, callback: auth.callback, nickname: "  Team copies ")
        let local = browser.activeID
        try require(ApplicationDropbox.shared.installGenerated(session, page: page, in: browser),
            "The checked Dropbox App Folder did not open in a native tab")
        let tab = browser.activeID
        guard let owner = browser.currentDropboxTab else { throw Failure.invalid }
        if onlyFileLock {
            guard let index = page.items.firstIndex(where: { $0.name == "Note.txt" }),
                  let other = page.items.firstIndex(where: { $0.name == versionFile }) else { throw Failure.invalid }
            var report: NSAlert?
            var sharingAlerts: [NSAlert] = []
            owner.propertiesAlertForVerification = { report = $0 }
            owner.sharingAlertForVerification = { sharingAlerts.append($0) }
            defer {
                owner.propertiesAlertForVerification = nil
                owner.sharingAlertForVerification = nil
            }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            try require(browser.statusContextMetrics.stringValue.contains("Locked by another account") && !owner.canRenameSelectedItem,
                "The selected lock was missing or changed write admission")
            browser.showProperties(nil)
            try require(report?.messageText == "Note.txt" && report?.informativeText.contains("Locked by Generated Editor") == true
                && report?.informativeText.contains("Lock created") == true
                && report?.informativeText.contains("Read-only shared folder") == true
                && report?.informativeText.contains("private-folder") == false && report?.informativeText.contains("dbid:") == false,
                "Dropbox Properties omitted the safe lock facts or exposed a provider identifier")
            try require(await checkedSharingMetadata.count == 0, "Passive Properties fetched direct Dropbox members")
            guard let command = owner.table.contextMenuProvider?()?.item(withTitle: "Sharing Status…"),
                  let action = command.action else { throw Failure.missingButton }
            try require(NSApp.sendAction(action, to: command.target, from: command), "Check direct sharing in Dropbox")
            try await wait("Show the checked sharing status") { !owner.isLoading && sharingAlerts.count == 1 }
            try require(sharingAlerts[0].messageText == "Dropbox Sharing Status"
                && sharingAlerts[0].informativeText.contains("Dropbox reports direct members.")
                && sharingAlerts[0].informativeText.contains("Read-only shared folder")
                && browser.statusContextMetrics.stringValue.contains("Directly shared"),
                "The check failed to separate direct members from inherited folder access")
            try require(NSApp.sendAction(action, to: command.target, from: command), "Recheck the same Dropbox item")
            try await wait("Refuse the changed Dropbox revision") {
                !owner.isLoading && owner.actionStatus == DropboxFailure.changed.userMessage
            }
            try require(await checkedSharingMetadata.count == 2 && sharingAlerts.count == 1
                && !browser.statusContextMetrics.stringValue.contains("Directly shared"),
                "The changed revision kept the checked Dropbox share status")
            owner.listing.selectSourceIndex(other)
            let counts = await (originalReads.count, historicalReads.count, submissions.names)
            try require(browser.statusContextMetrics.isHidden && counts.0 == 0 && counts.1 == 0 && counts.2.isEmpty,
                "The Dropbox lock escaped its selected file or opened content")
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            try require(browser.activeID == local, "Close the generated file lock tab")
            return
        }
        if onlyChecksum {
            guard let index = page.items.firstIndex(where: { $0.name == versionFile }) else { throw Failure.invalid }
            let localFile = root.appendingPathComponent("Dropbox checksum input.txt")
            try bytes.write(to: localFile, options: .withoutOverwriting)
            var picked: URL?, chooserCount = 0
            var alerts: [NSAlert] = []
            owner.checksumFileForVerification = { chooserCount += 1; return picked }
            owner.checksumAlertForVerification = { alerts.append($0) }
            defer { owner.checksumFileForVerification = nil; owner.checksumAlertForVerification = nil }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.compareDropboxChecksum(_:))
            guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  let contextual = owner.table.contextMenuProvider?()?.item(withTitle: "Compare Dropbox Checksum…"),
                  let contextualAction = contextual.action else { throw Failure.missingButton }
            try require(browser.commandEnabled(action) && NSApp.sendAction(action, to: browser, from: command),
                "Give checked Dropbox items the comparison command")
            try await wait("Cancel the Dropbox checksum chooser") { chooserCount == 1 && !owner.isLoading }
            try require(await checksumMetadata.count == 0 && alerts.isEmpty, "Cancel must issue no checksum metadata requests")
            picked = localFile
            try require(NSApp.sendAction(contextualAction, to: contextual.target, from: contextual), "Check Dropbox's reported content hash")
            try await wait("Present the selected Dropbox comparison") { alerts.count == 1 && !owner.isLoading }
            try require(alerts[0].messageText == "Checksum matches" && alerts[0].informativeText.contains(versionFile)
                && browser.statusContextMetrics.stringValue == "Checksum matches"
                && browser.statusContextButton.title == "Version History…", "Keep the exact selection's checksum and existing history action")
            owner.listing.selectSourceIndices([])
            try require(browser.statusContextMetrics.isHidden && !owner.canCompareChecksum, "Retire the old selection's Dropbox checksum")
            owner.listing.selectSourceIndex(index)
            try require(NSApp.sendAction(contextualAction, to: contextual.target, from: contextual), "Repeat against a changed revision")
            try await wait("Refuse a stale Dropbox comparison") {
                !owner.isLoading && owner.actionStatus == DropboxFailure.changed.userMessage
            }
            let counts = await (checksumMetadata.count, originalReads.count, historicalReads.count, submissions.names)
            try require(counts.0 == 4 && counts.1 == 0 && counts.2 == 0 && counts.3.isEmpty && alerts.count == 1
                && browser.statusContextMetrics.isHidden && OperationAccessFixtureIO.matchesRegular(localFile, bytes: bytes),
                "Use metadata only, keep the local file unchanged and refuse the changed Dropbox revision")
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            try require(browser.activeID == local, "Return to the original tab after checksum comparison")
            return
        }
        let receiptRoot = root.appendingPathComponent("dropbox-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: receiptRoot).prepare()
        let history = DropboxPublicationHistory(stateDirectory: receiptRoot)
        owner.publicationHistoryForVerification = history
        try require(browser.isRemoteLocation && browser.location.directoryURL == nil && browser.activeFileView === owner.table
            && owner.page?.id == page.id && owner.table.numberOfRows == 3,
            "The Dropbox tab did not own its displayed rows")
        if onlyStoredRestore {
            guard let index = page.items.firstIndex(where: { $0.name == versionFile }) else { throw Failure.invalid }
            owner.listing.selectSourceIndex(index)
            browser.focusBrowserContent()
            let title = "Restore Earlier Dropbox Version…"
            guard let menu = owner.table.contextMenuProvider?()?.item(withTitle: title), let command = menu.action
            else { throw Failure.missingButton }
            let footer = browser.statusContextButton.title
            var chose = 0
            owner.versionRestoreChoiceForVerification = { history, view in
                guard let version = history.versions.first, version.canRestore && !version.canReadText,
                      find("Restore Version", in: view)?.isEnabled == true else { return nil }
                chose += 1
                return chose == 1 ? nil : version.id
            }
            defer { owner.versionRestoreChoiceForVerification = nil }
            try require(footer == "Version History…" && NSApp.sendAction(command, to: menu.target, from: menu),
                "Offer version history and review the selected stored file")
            try await wait("Cancel binary version restore") { !owner.isLoading && chose == 1 }
            let cancelled = await (submissions.names, historicalReads.count, originalReads.count)
            try require(cancelled == ([], 0, 0), "Cancel received bytes or submitted an update")
            try require(NSApp.sendAction(command, to: menu.target, from: menu), "Confirm the historical Dropbox contents")
            try await wait("Verify the reconstructed current version") {
                !owner.isLoading && owner.actionStatus == "Restored the earlier contents as a new Dropbox revision."
                    && owner.page?.items.first(where: { $0.name == versionFile })?.byteCount == Int64(olderBytes.count)
            }
            let accepted = await (submissions.names, historicalReads.count, originalReads.count)
            try require(chose == 2 && accepted == ([restoreSubmission], 1, 1) && !owner.hasPublicationActivity,
                "Expected one conditional update and one checked readback")
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            try require(browser.activeID == local, "Closing the restored Dropbox view did not return to the local tab")
            return
        }
        if onlyStagedUpload {
            let input = root.appendingPathComponent("source").appendingPathComponent("Generated Large Input.bin")
            try await Task.detached { try largeBytes.write(to: input, options: .withoutOverwriting) }.value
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
            try await wait("Cancel the staged Dropbox copy") { !owner.isLoading }
            try require(await submissions.names.isEmpty, "Cancelling submitted a Dropbox upload")
            browser.operationNamePrompt = { _, _ in largeName }
            owner.table.paste(nil)
            try await wait("Check the uploaded Dropbox copy") {
                owner.isLoading && owner.uploadProgress?.completed == largeBytes.count
                    && owner.actionStatus == "Checking the uploaded Dropbox copy…"
            }
            await largeReadback.release()
            try await wait("Display the verified staged Dropbox copy") {
                !owner.isLoading && owner.page?.items.contains(where: { $0.name == largeName }) == true
            }
            try require(await submissions.names == [largeName] && !owner.hasPublicationActivity
                && OperationAccessFixtureIO.matchesRegular(input, bytes: largeBytes), "Verify one staged output and preserve the selected local file")
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            return
        }
        if onlyEarlierCopy {
            try await verifyEarlierDropboxCopy(owner, in: browser, reads: historicalReads, submissions: submissions)
            browser.closeTab(id: tab)
            await ApplicationDropbox.shared.closeAndDrain()
            return
        }
        try require(browser.tabs[browser.activeIndex].displayName == "Team copies"
            && browser.cloudStorageLocationRows.contains { $0.location == .dropbox(page.folder) && $0.title == "Team copies" },
            "The connected Dropbox tab was missing from Locations")
        try require(browser.statusContextButton.title == "Check Storage" && browser.statusContextButton.actionHandler != nil
            && owner.storageStatus == nil && browser.statusContext.stringValue.contains("Connected as Generated Account"),
            "The Dropbox footer showed unchecked facts or had no storage action")
        guard let check = owner.table.contextMenuProvider?()?.item(withTitle: "Check Dropbox Storage"),
              let action = check.action else { throw Failure.invalid }
        try require(NSApp.sendAction(action, to: check.target, from: check), "The Dropbox storage command did not dispatch")
        try await wait("Dropbox account storage") { !owner.isLoading && owner.storageStatus == .team(used: 456, allocated: 1024) }
        try require(browser.statusStorage.usage == .init(used: 456, limit: 1024, title: "Team storage"),
            "The Dropbox footer mislabeled team storage")
        owner.table.selectRowIndexes(.init(integer: 1), byExtendingSelection: false)
        let versions = #selector(BrowserViewController.showDropboxVersionHistory(_:))
        try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:)))
            && !browser.commandEnabled(versions),
            "An unversioned Dropbox file acquired a body read or original edit")
        owner.table.selectRowIndexes(.init(integer: 2), byExtendingSelection: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.openSelection(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.downloadDropboxSelection(_:))),
            "The checked Dropbox file had no text or download actions")
        browser.openSelection(nil)
        try await wait("Dropbox read-only snapshot") { owner.verifiedSnapshotContents?.encoded == bytes && !owner.isLoading }
        var choseOlderVersion = false
        owner.versionChoiceForVerification = { report, _ in
            guard report.fileName == "Verified.txt", report.canCompare, report.versions.count == 1,
                  let version = report.versions.first, version.canReadText else { return nil }
            choseOlderVersion = true
            return .init(id: version.id, action: .compare)
        }
        defer { owner.versionChoiceForVerification = nil }
        let historyMenu = BrowserMenus.menu(.file, target: browser)
        guard let versionItem = BrowserMenus.commandItem(versions, in: historyMenu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(versionItem) && NSApp.sendAction(versions, to: browser, from: versionItem),
            "Dropbox version history was unavailable in the File menu")
        try await wait("Dropbox saved and current comparison") {
            !owner.isLoading && owner.verifiedVersionComparison?.changes.isEmpty == false
        }
        try require(choseOlderVersion && owner.actionStatus?.contains("saved and current") == true
            && browser.statusContextMetrics.stringValue.contains("1 earlier version shown"),
            "Dropbox did not present the selected version report and comparison")
        let selectedVersionSource = owner.listing.selectedSourceIndices
        owner.listing.selectSourceIndices([])
        try require(!browser.statusContextMetrics.stringValue.contains("earlier version shown"), "Dropbox history survived deselection")
        owner.listing.selectSourceIndices(selectedVersionSource)
        try require(!browser.statusContextMetrics.stringValue.contains("earlier version shown"), "Dropbox history revived on reselection")
        owner.versionChoiceForVerification = { report, view in
            guard let version = report.versions.first, version.canDownload else { return nil }
            return choosesCloudVersionDownload(version.id, in: view)
        }
        try await verifyCloudVersionDownload(in: browser, root: root, action: versions, bytes: olderBytes, reads: historicalReads,
            page: { owner.page?.id }, settled: { !owner.isLoading }, status: { owner.actionStatus }) {
                owner.versionDownloadDestinationForVerification = $0
            }
        try await verifyProviderLocalDraft(in: browser, root: root, contents: bytes) { !owner.isLoading }
        guard let displayed = owner.page, let original = displayed.items.first(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        let originalComparison = DropboxDraftOrigin(tab: owner, folder: displayed.folder, original: original, origin: nil).originalComparison()
        try require(originalComparison.isAvailable() && originalComparison.name == original.name, "The Dropbox draft lost its checked original")
        let compared = try await originalComparison.read()
        try require(compared.encoded == bytes && !owner.isLoading, "The Dropbox draft comparison did not read its original")
        try await verifyProviderCopyToLocalPane(in: browser, root: root, name: "Verified.txt", contents: bytes) { !owner.isLoading }
        guard let dropIndex = owner.page?.items.firstIndex(where: { $0.name == "Verified.txt" }) else { throw Failure.invalid }
        try await verifySingleCloudFileDrop(in: browser, listing: owner.listing, source: owner.localFileDrag, root: root,
            provider: "Dropbox", sourceIndex: dropIndex, name: "Verified.txt", bytes: bytes, readCount: { await originalReads.count }, settled: { !owner.isLoading }) {
                owner.actionStatus
            }
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("Dropbox child folder") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        try require(!originalComparison.isAvailable(), "A different Dropbox folder retained original comparison authority")
        try require(browser.breadcrumbLocations.count == 2 && owner.page?.items.first?.name == "Figures.txt"
            && owner.storageStatus == .team(used: 456, allocated: 1024)
            && browser.statusStorage.usage == .init(used: 456, limit: 1024, title: "Team storage"),
            "The Dropbox child folder lost its checked path, rows or account storage")
        try require(!browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "A Dropbox child incorrectly obtained own-root write authority")
        browser.goBack(nil)
        try await wait("Dropbox Back") { owner.page?.folder.isRoot == true && !owner.isLoading }
        browser.goForward(nil)
        try await wait("Dropbox Forward") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        browser.goUp(nil)
        try await wait("Dropbox Up") { owner.page?.folder.isRoot == true && !owner.isLoading }
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.uploadDropboxFile(_:))),
            "The explicitly writable App Folder did not admit new items")
        let priorNamePrompt = browser.operationNamePrompt
        defer { browser.operationNamePrompt = priorNamePrompt }
        browser.operationNamePrompt = { _, _ in "Created" }
        browser.createFolder(nil)
        try await wait("Dropbox verified New Folder") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Created" }) == true
        }
        browser.operationNamePrompt = { _, _ in "Unconfirmed.txt" }
        browser.createTextFile(nil)
        try await wait("Dropbox unconfirmed publication") { owner.hasPublicationActivity && !owner.isLoading }
        let localInput = root.appendingPathComponent("source").appendingPathComponent("Upload Fixture.txt")
        try await Task.detached { try bytes.write(to: localInput, options: .withoutOverwriting) }.value
        let previousBoard = browser.transferPasteboard
        let board = NSPasteboard.withUniqueName()
        let dragBoard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = board
        defer {
            browser.transferPasteboard = previousBoard
            board.releaseGlobally()
            dragBoard.releaseGlobally()
        }
        browser.operationNamePrompt = { _, _ in "Uploaded.txt" }
        try require(BrowserClipboard.write(nil, urls: [localInput], to: board), "Could not place the local fixture on the private clipboard")
        browser.clipboardState.feedback = .init(intent: .move, urls: [localInput], changeCount: board.changeCount)
        try require(!browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:))), "Dropbox accepted a Move clipboard")
        browser.clipboardState.clear()
        try require(browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:))), "Dropbox did not offer local Paste")
        owner.table.paste(nil)
        try require(owner.isLoading && BrowserClipboard.write(nil, urls: [localInput], to: board),
            "Could not replace the clipboard while Dropbox Paste was starting")
        try await wait("Dropbox stale clipboard") { !owner.isLoading && owner.actionStatus == BrowserLocalCopyOffer.changedMessage }
        try require(await submissions.names == ["Created", "Unconfirmed.txt"], "Dropbox submitted after the clipboard changed")

        guard let source = owner.table.dataSource else { throw Failure.invalid }
        try require(dragBoard.writeObjects([localInput as NSURL]), "Could not offer a generated file to the Dropbox table")
        let move = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 815, allowed: .move)
        let copy = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 816, allowed: .copy)
        try require(source.tableView?(owner.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on) == [],
            "Dropbox accepted a Move-only drop")
        try require(source.tableView?(owner.table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
            && source.tableView?(owner.table, acceptDrop: copy, row: -1, dropOperation: .on) == true,
            "Dropbox did not admit the generated native Copy drop")
        try await wait("Dropbox checked local-file drop") {
            !owner.isLoading && owner.page?.items.contains(where: { $0.name == "Uploaded.txt" }) == true
        }
        try require(source.tableView?(owner.table, acceptDrop: copy, row: -1, dropOperation: .on) == false,
            "The same Dropbox drop was admitted twice")
        let localUnchanged = try await Task.detached { try Data(contentsOf: localInput) == bytes }.value
        try require(localUnchanged, "Uploading a generated file changed the local original")
        guard let reviewPage = owner.page else { throw Failure.invalid }
        let records = try await session.pendingPublications(in: reviewPage, history: history)
        let submitted = await submissions.names
        try require(records.map(\.name) == ["Unconfirmed.txt"] && submitted == ["Created", "Unconfirmed.txt", "Uploaded.txt"],
            "Dropbox lost the unconfirmed activity or resubmitted a request")
        try await verifyDropboxRename(in: browser, owner: owner) { await submissions.contains($0) }
        let groupFiles = groupNames.map { root.appendingPathComponent("source").appendingPathComponent($0) }
        try await Task.detached { for file in groupFiles { try bytes.write(to: file, options: .withoutOverwriting) } }.value
        browser.operationNamePrompt = { _, _ in nil }
        try require(BrowserClipboard.write(nil, urls: groupFiles, to: board), "Could not offer the generated file group")
        owner.table.paste(nil)
        try await wait("Cancel a Dropbox group review") { !owner.isLoading }
        try require(await !submissions.contains(groupNames[0]), "Cancelling an upload group submitted a write")
        browser.operationNamePrompt = { title, _ in title == "Upload Files" ? "Approved" : nil }
        owner.table.paste(nil)
        try await wait("Dropbox group footer progress") {
            owner.uploadProgress == .init(completed: 0, total: 2)
                && !browser.statusContextProgress.isHidden && browser.statusContextButton.title == "Stop"
        }
        await groupRelease.release()
        try await wait("Dropbox group publication") {
            !owner.isLoading && owner.actionStatus == "Verified 2 of 2 uploads."
                && groupNames.allSatisfy { name in owner.page?.items.contains(where: { $0.name == name }) == true }
        }
        let groupIntact = try await Task.detached {
            try groupFiles.allSatisfy { try Data(contentsOf: $0) == bytes }
        }.value
        try require(groupIntact && browser.statusContextProgress.isHidden,
            "Grouped Dropbox upload changed the originals or retained the progress bar")
        let groupRowsInTable = IndexSet((owner.page?.items ?? []).indices.filter { index in
            owner.page.map { groupNames.contains($0.items[index].name) } == true
        })
        try require(groupRowsInTable.count == 2, "The listed Dropbox group could not be selected")
        owner.table.selectRowIndexes(groupRowsInTable, byExtendingSelection: false)
        try await verifyProviderGroupDownload(in: browser, root: root, names: groupNames, contents: bytes,
            table: owner.table, reads: groupReads, idle: { !owner.isLoading },
            progress: { owner.uploadProgress }, stop: { owner.stop() }, release: interruptedDownload)
        guard let reports = owner.page?.items.firstIndex(where: { $0.name == "Reports" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: reports), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait("Dropbox nested write admission") { owner.page?.folder.name == "Reports" && !owner.isLoading }
        try require(!browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.uploadDropboxFile(_:)))
            && owner.hasPublicationActivity && owner.canReviewActivity,
            "The nested Dropbox file route did not preserve root-only folder creation or Activity")
        browser.operationNamePrompt = { _, _ in "Nested.txt" }
        browser.createTextFile(nil)
        try await wait("Dropbox verified nested file") {
            !owner.isLoading && owner.page?.folder.name == "Reports" && owner.page?.items.contains(where: { $0.name == "Nested.txt" }) == true
        }
        browser.goUp(nil)
        try await wait("Dropbox root before Trash") { owner.page?.folder.isRoot == true && !owner.isLoading }
        guard let trashIndex = owner.page?.items.firstIndex(where: { $0.name == groupNames[0] }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: trashIndex), byExtendingSelection: false)
        try await verifyProviderTrash(in: browser, table: owner.table, title: "Move to Dropbox Deleted Files…",
            submitted: { await submissions.contains(trashSubmission) },
            idle: { !owner.isLoading }, absent: { owner.page?.items.contains(where: { $0.name == groupNames[0] }) == false })
        try require(owner.page?.items.contains(where: { $0.name == groupNames[1] }) == true,
            "Dropbox deleted an unselected file")
        try await verifyDropboxDuplicate(in: browser, owner: owner, name: duplicateName, submissions: submissions, reads: originalReads)
        try await verifyDropboxNameSearch(in: browser, owner: owner, requests: nameSearches)
        let tabsBeforeReconnect = browser.tabs.count
        ApplicationDropbox.shared.disconnect(owner)
        try require(!owner.isConnected && owner.page == nil && owner.table.numberOfRows == 0,
            "Dropbox exposed stale rows after disconnect")
        guard let heldVisit = DropboxReconnectVisit(from: browser) else { throw Failure.invalid }
        let reconnectPanel = try await ApplicationDropbox.shared.verifyConnectionSurface(settings: browser.settings,
            capture: root.appendingPathComponent("reconnect-connection.png"), replacing: heldVisit)
        try require(reconnectPanel, "Dropbox didn’t offer a native reconnect form")
        let nextConsent = try DropboxConsent.generated(allowingNewItems: true)
        let nextSession = DropboxSession(generatedRequest: transport)
        let nextPage = try await nextSession.connect(nextConsent.consent, callback: nextConsent.callback, matching: heldVisit.identity)
        browser.selectTab(local)
        try require(!ApplicationDropbox.shared.installGenerated(nextSession, page: nextPage, in: browser, replacing: heldVisit),
            "Dropbox reconnected in another tab")
        browser.selectTab(tab)
        guard let currentVisit = DropboxReconnectVisit(from: browser) else { throw Failure.invalid }
        try require(ApplicationDropbox.shared.installGenerated(nextSession, page: nextPage, in: browser, replacing: currentVisit)
            && browser.activeID == tab && browser.tabs.count == tabsBeforeReconnect
            && browser.currentDropboxTab?.page?.folder == nextPage.folder && !browser.tabs[browser.activeIndex].canGoBack
            && browser.tabs[browser.activeIndex].displayName == "Team copies",
            "Dropbox did not reopen the same account at its new root in the original tab")
        browser.closeTab(id: tab)
        await ApplicationDropbox.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationDropbox.shared.hasManagedSession
            && !browser.focusCloudStorageLocation(.dropbox(page.folder)),
            "Closing the Dropbox tab did not drain its requests")
    }

    private static func verifyDropboxDuplicate(in browser: BrowserViewController, owner: DropboxTabController, name: String,
                                               submissions: GeneratedWebDAVFolderCreates, reads: GeneratedProviderBodyReads) async throws {
        guard let row = owner.page?.items.firstIndex(where: { $0.name == "Renamed.txt" }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        let command = #selector(BrowserViewController.duplicateSelection(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        let before = await reads.count
        browser.operationNamePrompt = { _, _ in nil }
        try require(item.title == "Duplicate…" && browser.validateMenuItem(item)
            && owner.table.contextMenuProvider?()?.item(withTitle: item.title) != nil
            && NSApp.sendAction(command, to: browser, from: item), "Dropbox Duplicate did not offer a file-name review")
        try await wait("Cancel Dropbox Duplicate") { !owner.isLoading }
        let afterCancel = await reads.count, cancelled = await !submissions.contains(name)
        try require(afterCancel == before && cancelled, "Cancelling Dropbox Duplicate read or submitted a body")
        browser.operationNamePrompt = { _, suggested in suggested == name ? name : nil }
        browser.duplicateSelection(nil)
        try await wait("Verified Dropbox Duplicate") { !owner.isLoading && owner.page?.items.contains { $0.name == name } == true }
        let after = await reads.count, didPublish = await submissions.contains(name)
        try require(after == before + 1 && didPublish && owner.page?.items.contains { $0.name == "Renamed.txt" } == true
            && owner.actionStatus == "Duplicated in Dropbox.", "Duplicate did not verify one new item and preserve its source")
    }

    private static func verifyDropboxRename(in browser: BrowserViewController, owner: DropboxTabController,
                                            from original: String = "Verified.txt", to name: String = "Renamed.txt",
                                            folderReview: Bool = false,
                                            submitted: (String) async -> Bool) async throws {
        guard let row = owner.page?.items.firstIndex(where: { $0.name == original }) else { throw Failure.invalid }
        owner.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        let rename = #selector(BrowserViewController.renameSelection(_:))
        try require(browser.commandEnabled(rename) && owner.table.contextMenuProvider?()?.item(withTitle: "Rename…") != nil,
            "The checked Dropbox file did not admit native Rename")
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        func review(_ replacement: String?) async throws {
            if !folderReview {
                browser.operationNamePrompt = { _, opening in opening == original ? replacement : nil }
                try require(NSApp.sendAction(rename, to: browser, from: nil), "Dropbox Rename did not dispatch")
                return
            }
            browser.operationNamePrompt = nil
            try require(NSApp.sendAction(rename, to: browser, from: nil), "Dropbox folder Rename did not dispatch")
            try await wait("Review the Dropbox folder rename") {
                browser.viewIfLoaded?.window?.attachedSheet?.contentView != nil
            }
            guard let view = browser.viewIfLoaded?.window?.attachedSheet?.contentView,
                  let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Folder name" }), field.stringValue == original,
                  let action = find(replacement == nil ? "Cancel" : "Rename", in: view) else { throw Failure.missingButton }
            if let replacement {
                field.stringValue = replacement
                field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
            }
            try require(action.isEnabled, "Dropbox refused the generated folder review")
            action.performClick(nil)
        }
        try await review(nil)
        try await wait("Dropbox Rename cancelled") { !owner.isLoading }
        try require(await !submitted(name), "Cancelling Dropbox Rename changed the remote name")
        try await review(name)
        try await wait("Dropbox Rename confirmed") {
            guard !owner.isLoading, let items = owner.page?.items, let selected = owner.listing.selectedSourceIndex,
                  items.indices.contains(selected) else { return false }
            return items[selected].name == name
        }
        try require(await submitted(name), "The checked Dropbox file did not submit Rename")
        try require(owner.actionStatus == "Renamed in Dropbox." && owner.page?.items.contains(where: { $0.name == original }) == false,
            "Dropbox left an old file name or omitted verified Rename feedback")
    }

    private static func verifyDropboxNameSearch(in browser: BrowserViewController, owner: DropboxTabController,
                                                requests: GeneratedProviderBodyReads) async throws {
        let menu = BrowserMenus.menu(.go, target: browser)
        let command = #selector(BrowserViewController.findNamesInDropbox(_:))
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.invalid }
        let previous = browser.operationNamePrompt
        defer { browser.operationNamePrompt = previous }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item),
            "The Dropbox folder did not offer provider name search")
        try await wait("Cancel Dropbox name search") { !owner.isLoading }
        try require(await requests.count == 0, "Cancelling Dropbox search sent a query")
        browser.operationNamePrompt = { title, _ in title == "Find by Name in Dropbox" ? "Figures" : nil }
        try require(NSApp.sendAction(command, to: browser, from: item), "The Dropbox search command did not dispatch")
        try await wait("Dropbox name results") { owner.page?.folder.nameSearch == "Figures" && !owner.isLoading }
        try require(owner.page?.items.map(\.name) == ["Figures.txt"] && browser.statusContextButton.title == "Back to Folder"
            && owner.table.tableColumn(withIdentifier: .init("location"))?.isHidden == false
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "Dropbox search results lost their folder locations or acquired a writer")
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(owner.table.contextMenuProvider?()?.item(withTitle: "Show in Folder") != nil && !owner.canDownload,
            "A search row did not expose its checked containing folder")
        browser.openSelection(nil)
        try await wait("Show Dropbox match in checked folder") {
            owner.page?.folder.name == "Reports" && owner.table.selectedRow >= 0 && !owner.isLoading
        }
        try require(owner.page?.items[owner.table.selectedRow].name == "Figures.txt",
            "Showing the checked containing folder selected another file")
        browser.goBack(nil)
        try await wait("Dropbox navigation restores its search") { owner.page?.folder.nameSearch == "Figures" && !owner.isLoading }
        try require(await requests.count == 2, "Dropbox search did not refresh through its original scope")
    }
}
#endif
