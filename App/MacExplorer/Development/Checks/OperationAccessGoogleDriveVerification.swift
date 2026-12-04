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
    static func generatedPickerDriveTab(_ fixture: DriveFixture) async throws -> GoogleDriveBrowserTabController {
        let session = GoogleDriveSession(generatedTransport: { request, limit in try await fixture.response(request, limit) })
        let picker = try GoogleDriveDesktopPicker(clientID: "001-generated.apps.googleusercontent.com", port: 49153, selection: .folder)
        guard var callback = URLComponents(url: picker.redirectURL, resolvingAgainstBaseURL: false),
              let state = URLComponents(url: picker.authorizationURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" }) else { throw Failure.invalid }
        callback.queryItems = [state, .init(name: "code", value: "generated"),
            .init(name: "scope", value: GoogleDriveDesktopPicker.scope), .init(name: "picked_file_ids", value: "root_fixture")]
        guard let returned = callback.url else { throw Failure.invalid }
        let selected = try await session.selectFolder(picker, callback: picker.parseCallback(returned))
        let root = try await session.beginBrowser(from: selected)
        return GoogleDriveBrowserTabController(root: root, session: session)
    }

    static func verifyDriveVersionDraft(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data("Generated retained Google Drive text.\n".utf8)
        let fixture = DriveFixture(savedVersionBytes: bytes)
        let tab = try await generatedPickerDriveTab(fixture)
        let editor = ApplicationLocalTextEditors.shared
        let output = root.appendingPathComponent("Earlier Drive Draft.txt")
        let state = root.appendingPathComponent("state", isDirectory: true)
        let originalEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        defer {
            editor.previewCopyDestinationForVerification = nil
            tab.chooseVersionForVerification = nil
            browser.recoverableFileOperations = originalEngine
        }
        try require(browser.installGoogleDriveTab(tab), "Open the generated Drive version folder")
        let tabID = browser.activeID
        defer { browser.closeTab(id: tabID) }
        try await wait("Open the checked Drive version view") { tab.page?.browserPath == [tab.root] && !tab.busy }
        guard let page = tab.page, let index = page.items.firstIndex(where: { $0.id == "text_fixture" }) else {
            throw Failure.invalid
        }
        tab.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.showDriveVersions(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        var choosesDraft = false, sheetCount = 0, localChoices = 0
        tab.chooseVersionForVerification = { report, view in
            guard report.versions.contains(where: { $0.id == "revision_saved" && $0.canViewText && $0.isRetained }),
                  find("Edit a Local Copy…", in: view) != nil, find("Open Version", in: view) != nil else { return nil }
            sheetCount += 1
            return choosesDraft ? .editLocalCopy("revision_saved") : nil
        }
        editor.previewCopyDestinationForVerification = { _, _ in
            localChoices += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }

        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Open the native version choice")
        try await wait("Cancel before reading a revision") { !tab.checking && sheetCount == 1 }
        try require(await fixture.fileMediaReads == 0 && localChoices == 0, "Cancelling opened or read a draft")
        choosesDraft = true
        await fixture.corruptNextSavedVersion()
        try require(NSApp.sendAction(action, to: browser, from: command), "Check a mismatched earlier revision")
        try await wait("Refuse changed revision bytes") { !tab.checking && sheetCount == 2 }
        try require(await fixture.fileMediaReads == 1 && localChoices == 0, "Changed historical bytes reached the local chooser")
        try require(NSApp.sendAction(action, to: browser, from: command), "Choose a local draft from the earlier revision")
        try await wait("Save only the selected historical bytes") { !tab.checking && sheetCount == 3 }
        let status = tab.actionStatus ?? "No status."
        try require(localChoices == 1, "An earlier revision did not reach the local chooser. \(status)")
        let matches = await Task.detached { OperationAccessFixtureIO.matchesRegular(output, bytes: bytes) }.value
        try require(matches && status.contains("Saved a local copy."), "The local copy did not contain the earlier bytes. \(status)")
        let counts = await (fixture.fileMediaReads, fixture.createWrites, fixture.starWrites)
        try require(counts == (2, 0, 0) && tab.page?.id == page.id,
            "Opening the historical draft changed the Drive page or performed an unexpected provider request")
    }

    static func verifyDriveVersionDownload(in browser: BrowserViewController, root: URL) async throws {
        let bytes = Data(repeating: 93, count: (16 << 20) + 33)
        let fixture = DriveFixture(savedVersionBytes: bytes)
        let tab = try await generatedPickerDriveTab(fixture)
        let history = root.appendingPathComponent("drive-version-download-history")
        let state = root.appendingPathComponent("drive-version-download-state")
        try await PrivateStateDirectory(directory: state).prepare()
        let priorEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
            activity: ApplicationFileActivity.beginOperation, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        try require(browser.installGoogleDriveTab(tab), "The generated Drive folder did not open")
        let tabID = browser.activeID
        defer {
            tab.chooseVersionForVerification = nil
            tab.versionDownloadDestinationForVerification = nil
            tab.versionDownloadStagingForVerification = nil
            browser.closeTab(id: tabID)
            browser.recoverableFileOperations = priorEngine
        }
        try await wait { tab.page?.browserPath == [tab.root] && !tab.busy }
        guard let page = tab.page, let index = page.items.firstIndex(where: { $0.id == "text_fixture" }) else { throw Failure.invalid }
        tab.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        browser.focusBrowserContent()
        tab.versionDownloadStagingForVerification = state
        tab.chooseVersionForVerification = { report, view in
            guard report.versions.filter(\.canDownload).map(\.id) == ["revision_saved"],
                  !report.versions.contains(where: \.canViewText), hasVersionDownloadButton(view) else { return nil }
            return .download("revision_saved")
        }
        let action = #selector(BrowserViewController.showDriveVersions(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
        var choices = 0
        tab.versionDownloadDestinationForVerification = { choices += 1; return nil }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command), "Open Drive Version History")
        try await wait("Cancel the earlier Google Drive version before media") { !tab.checking && choices == 1 }
        try require(await fixture.fileMediaReads == 0, "Cancelling read a Google Drive version body")

        let output = root.appendingPathComponent("Earlier Drive File.txt")
        tab.versionDownloadDestinationForVerification = { choices += 1; return output }
        await fixture.corruptNextSavedVersion()
        try require(NSApp.sendAction(action, to: browser, from: command), "Check corrupted earlier Drive media")
        try await wait("Refuse the changed revision body") { !tab.checking && choices == 2 }
        try require(await fixture.fileMediaReads == 1 && !FileManager.default.fileExists(atPath: output.path),
            "Drive published earlier bytes with a mismatched checksum")

        try require(NSApp.sendAction(action, to: browser, from: command), "Download the checked Drive version")
        try await wait("Save the exact earlier Drive version") { !tab.checking && tab.actionStatus == "Downloaded the earlier version." }
        let match = await Task.detached { OperationAccessFixtureIO.matchesRegular(output, bytes: bytes) }.value
        let mark = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        let staging = state.appendingPathComponent("google-drive-download-staging")
        let names = try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted()
        try require(match && mark?.isEmpty == false && choices == 3 && tab.page?.id == page.id
            && names == [".record-lock", ".traverse-drive-download-v1"], "The earlier Drive copy lost its verified bytes or mark")
        let reads = await fixture.fileMediaReads, writes = await fixture.createWrites + fixture.starWrites
        try require(reads == 2 && writes == 0, "Downloading the saved version made an unexpected provider request")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let records = try await cold.inspectExistingHistory().records
        guard records.count == 1, let record = records.first else { throw Failure.invalid }
        let undone = await cold.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path),
            "Cold Undo did not remove the separate historical Drive copy")
    }

    static func verifyDriveVersionCopy(in browser: BrowserViewController, root: URL) async throws {
        let fixture = DriveVersionCopyFixture()
        let session = GoogleDriveSession(generatedTransport: { request, limit in try await fixture.send(request, limit: limit) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let folder = try await session.beginBrowser(from: account)
        let state = root.appendingPathComponent("drive-earlier-copy-state")
        try await PrivateStateDirectory(directory: state).prepare()
        let history = GoogleDriveCopyHistory(stateDirectory: state)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(folder, session: session, in: browser) {
            try await wait("Show the stored My Drive file") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let tab = browser.currentGoogleDriveTab, let page = tab.page else { throw Failure.invalid }
            tab.reviewHistoryForVerification = history
            defer {
                tab.chooseEarlierCopyVersionForVerification = nil
                tab.uploadNameForVerification = nil
                tab.reviewHistoryForVerification = nil
            }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.copyEarlierDriveVersion(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            var chooses = false, offered = 0
            tab.chooseEarlierCopyVersionForVerification = { report, view in
                guard report.versions.filter({ report.canCopyAsNewFile($0.id) }).map(\.id) == ["retained"],
                      find("Choose Version", in: view)?.isEnabled == true else { return nil }
                offered += 1
                return chooses ? "retained" : nil
            }
            tab.uploadNameForVerification = "Earlier Notes.txt"
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Offer a new copy of a retained version")
            try await wait("Cancel without version data") { !tab.checking && offered == 1 }
            let before = await (fixture.mediaReads, fixture.writes)
            try require(before.0 == 0 && before.1 == 0, "Cancel accessed the old bytes or attempted upload")
            chooses = true

            tab.uploadNameForVerification = "Occupied.txt"
            try require(NSApp.sendAction(action, to: browser, from: item), "Check the occupied destination first")
            try await wait("Refuse the occupied new name before reading the version") {
                !tab.checking && tab.actionStatus == GoogleDriveFailure.copyNameTaken.userMessage
            }
            let occupied = await (fixture.mediaReads, fixture.writes)
            try require(occupied.0 == 0 && occupied.1 == 0, "An occupied name accessed the old bytes or attempted upload")

            tab.uploadNameForVerification = "Earlier Notes.txt"
            await fixture.corruptNextVersion()
            try require(NSApp.sendAction(action, to: browser, from: item), "Check modified earlier version bytes")
            try await wait("Refuse a mismatch against Google's checksum") { !tab.checking && tab.actionStatus == GoogleDriveFailure.changed.userMessage }
            let changed = await (fixture.mediaReads, fixture.writes)
            try require(changed.0 == 1 && changed.1 == 0, "The checksum mismatch attempted a publication")

            try require(NSApp.sendAction(action, to: browser, from: item), "Publish the checked earlier version by a reserved ID")
            try await wait("Show that the earlier copy needs review after an unreadable reply") {
                !tab.checking && tab.actionStatus?.contains("could not verify Earlier Notes.txt") == true
            }
            let coldHistory = GoogleDriveCopyHistory(stateDirectory: state)
            let records = try await session.copyReviews(in: page, history: coldHistory)
            guard records.count == 1, let record = records.first else { throw Failure.invalid }
            let settled = try await session.verifyCopy(record, in: page, history: coldHistory)
            guard case .created(let id, let name, false) = settled else { throw Failure.invalid }
            let network = await (fixture.mediaReads, fixture.writes, fixture.copyReads)
            let remaining = try await session.copyReviews(in: page, history: coldHistory)
            try require(id == "earlier_copy_fixture" && name == "Earlier Notes.txt" && network == (2, 1, 1) && remaining.isEmpty,
                "Cold readback should resolve the exact earlier bytes without replay")
        }
    }

    private actor DriveVersionCopyFixture {
        private let source = DriveVersionRetentionFixture(currentBytes: OperationAccessRecoveryVerification.driveFixtureBody)
        private let folder = "root_fixture"
        private let id = "earlier_copy_fixture"
        private let sourcePath = "/drive/v3/files/retention_fixture/revisions/retained"
        private let bytes = OperationAccessRecoveryVerification.driveFixtureHistoryBody
        private var failedFirstReadback = false
        private var corrupt = false
        private var created: [String: Any]?
        private(set) var mediaReads = 0, writes = 0, copyReads = 0

        func corruptNextVersion() { corrupt = true }

        func send(_ request: URLRequest, limit: Int) async throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.host != "www.googleapis.com" { return try await source.send(request, limit: limit) }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { throw Failure.invalid }
            if request.httpMethod == "POST" {
                guard url.path == "/upload/drive/v3/files", writes == 0 && mediaReads == 2 else { throw Failure.invalid }
                var item = try DriveFixture.checkedMultipartUpload(request, id: id, parent: folder, name: "Earlier Notes.txt", bytes: bytes)
                item["shared"] = false
                created = item
                writes += 1
                throw GoogleDriveFailure.serviceUnavailable
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw Failure.invalid }
            if url.path == sourcePath, query == [.init(name: "alt", value: "media")] {
                guard limit == bytes.count else { throw Failure.invalid }
                mediaReads += 1
                guard corrupt else { return bytes }
                corrupt = false
                var changed = bytes
                changed[0] ^= 1
                return changed
            }
            if url.path == "/drive/v3/files/generateIds" {
                guard mediaReads == 2, writes == 0 else { throw Failure.invalid }
                return try JSONSerialization.data(withJSONObject: ["space": "drive", "ids": [id]])
            }
            if url.path == "/drive/v3/files/" + id, let created {
                if !failedFirstReadback {
                    failedFirstReadback = true
                    throw GoogleDriveFailure.serviceUnavailable
                }
                if query == [.init(name: "alt", value: "media")] {
                    guard limit == bytes.count else { throw Failure.invalid }
                    copyReads += 1
                    return bytes
                }
                return try JSONSerialization.data(withJSONObject: created)
            }
            if url.path == "/drive/v3/files", let predicate = query.first(where: { $0.name == "q" })?.value {
                if predicate == "'root_fixture' in parents and trashed = false and name = 'Earlier Notes.txt'" {
                    return try JSONSerialization.data(withJSONObject: ["files": [created].compactMap { $0 }])
                }
                if predicate == "'root_fixture' in parents and trashed = false and name = 'Occupied.txt'" {
                    return Data(#"{"files":[{"id":"occupied_fixture","name":"Occupied.txt","mimeType":"text/plain","parents":["root_fixture"],"trashed":false}]}"#.utf8)
                }
            }
            return try await source.send(request, limit: limit)
        }
    }

    static func verifyDriveVersionRetention(in browser: BrowserViewController) async throws {
        let fixture = DriveVersionRetentionFixture()
        let session = GoogleDriveSession(generatedTransport: { try await fixture.send($0, limit: $1) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(root, session: session, in: browser) {
            try await wait("Show the checked Drive file") { browser.currentGoogleDriveTab?.page != nil }
            guard let tab = browser.currentGoogleDriveTab, let page = tab.page else { throw Failure.invalid }
            defer {
                tab.chooseVersionForVerification = nil
                tab.confirmVersionRetentionForVerification = nil
            }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.showDriveVersions(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else { throw Failure.missingButton }
            var revision = "retain_first", checks = 0, confirms = 0, accepts = false
            tab.chooseVersionForVerification = { report, view in
                let controls = UIVerification.viewTree(from: view)
                guard report.versions.first(where: \.isCurrent)?.canKeepForever == false,
                      let row = report.versions.firstIndex(where: {
                          $0.id == revision && $0.canKeepForever && $0.modifiedBy == "Example Editor"
                      }),
                      let table = controls.compactMap({ $0 as? NSTableView }).first else { return nil }
                table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
                guard find("Keep Forever…", in: view)?.isEnabled == true, find("Open Version", in: view)?.isEnabled == false else { return nil }
                checks += 1
                return .keepForever(revision)
            }
            tab.confirmVersionRetentionForVerification = { alert in
                guard alert.messageText == "Keep this version on Google Drive?", alert.informativeText.contains("toward storage"),
                      alert.buttons.map(\.title) == ["Keep Forever", "Cancel"] else { return false }
                confirms += 1
                return accepts
            }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item), "Open Drive history")
            try await wait("Cancel without a Google Drive update") { !tab.checking && confirms == 1 }
            try require(await fixture.writes.isEmpty && browser.statusContextMetrics.stringValue.contains("4 versions shown · 1 marked Keep Forever"),
                "Cancelling changed version retention or discarded the checked counts")

            accepts = true
            try require(NSApp.sendAction(action, to: browser, from: item), "Apply the reviewed retention to one earlier version")
            try await wait("Read back the exact retention setting") { !tab.checking && tab.actionStatus == "Google Drive will keep this version." }
            try require(browser.statusContextMetrics.stringValue.contains("4 versions shown · 2 marked Keep Forever"),
                "The footer did not reflect the confirmed retention")
            revision = "retain_second"
            try require(NSApp.sendAction(action, to: browser, from: item), "Observe a lost retention reply")
            try await wait("Preserve an uncertain retention result") {
                !tab.checking && tab.actionStatus == "Retention couldn’t be confirmed. Open Version History to check."
            }
            try require(browser.statusContextMetrics.stringValue.contains("4 versions shown")
                && !browser.statusContextMetrics.stringValue.contains("Keep Forever"), "An uncertain change left a retained version count")
            let latest = try await session.versionHistory(id: "retention_fixture", in: page)
            let retained = latest.versions.filter(\.isRetained).map(\.id)
            let writes = await fixture.writes
            try require(checks == 3 && confirms == 3 && tab.page?.id == page.id && latest.versions.allSatisfy { !$0.canKeepForever }
                && Set(retained) == ["retain_first", "retain_second", "retained"] && writes == ["retain_first", "retain_second"],
                "Refresh did not settle the stored retention or resubmitted an earlier request")
            tab.table.deselectAll(nil)
            try require(!browser.statusContextMetrics.stringValue.contains("versions shown"), "Drive history count survived deselection")
        }
    }

    static func verifyDriveFolderColor(in browser: BrowserViewController) async throws {
        let fixture = DriveFolderColorFixture()
        let session = GoogleDriveSession(generatedTransport: { try await fixture.send($0, limit: $1) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(root, session: session, in: browser) {
            try await wait("Show the generated My Drive folder") { browser.currentGoogleDriveTab?.page != nil }
            guard let tab = browser.currentGoogleDriveTab, let page = tab.page,
                  let column = tab.table.tableColumn(withIdentifier: .init("name")) else { throw Failure.invalid }
            func cell() -> NSTableCellView? { tab.tableView(tab.table, viewFor: column, row: 0) as? NSTableCellView }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            guard let item = tab.table.contextMenuProvider?()?.item(withTitle: "Folder Color…"), let action = item.action,
                  item.isEnabled else { throw Failure.missingButton }
            let first = cell()
            try require(first?.toolTip?.contains("#4285F4") == true && first?.imageView?.contentTintColor != nil
                && browser.statusContextButton.title == "Folder Color…", "Drive’s reported folder color or action was missing")
            var reviews = 0, choose = false
            tab.chooseFolderColorForVerification = { report, view in
                guard report.currentColor.hex == "#4285f4", report.palette.map(\.hex) == ["#4285f4", "#d93025"],
                      find("Apply Color", in: view)?.isEnabled == true else { return nil }
                reviews += 1
                return choose ? report.palette.last : nil
            }
            defer { tab.chooseFolderColorForVerification = nil }
            try require(NSApp.sendAction(action, to: item.target, from: item), "Open the Drive palette")
            try await wait("Cancel the native color review") { !tab.checking && reviews == 1 }
            try require(await fixture.writes.isEmpty, "Cancel sent a folder update")

            let stale = try await session.inspectFolderColors(id: "color_fixture", in: page)
            guard let requested = stale.palette.last else { throw Failure.invalid }
            await fixture.advanceVersion()
            do {
                _ = try await session.changeFolderColor(requested, from: stale, in: page) { true }
                try require(false, "A stale Drive color review was accepted")
            } catch GoogleDriveFailure.changed {}
            try require(await fixture.writes.isEmpty, "A stale review sent an update")
            browser.refresh(nil)
            try await wait("Refresh the exact Drive folder") { !tab.checking && tab.page?.id != page.id }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)

            choose = true
            try require(NSApp.sendAction(action, to: item.target, from: item), "Apply the checked native palette choice")
            try await wait("Read back the folder color after a lost reply") {
                !tab.checking && tab.actionStatus == "Google Drive shows the new folder color."
            }
            try require(await fixture.writes == ["#d93025"] && reviews == 2 && tab.selected?.id == "color_fixture"
                && tab.selected?.folderColor?.hex == "#d93025" && cell()?.toolTip?.contains("#D93025") == true,
                "Drive lost the selected folder, drew stale color, or repeated a write")
        }
    }

    static func verifyDriveSharingDetails(in browser: BrowserViewController) async throws {
        let fixture = DriveSharingFixture()
        let session = GoogleDriveSession(generatedTransport: { request, maximum in try await fixture.send(request, limit: maximum) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: session, in: browser) {
            try await wait("Show the generated My Drive item") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let owner = browser.currentGoogleDriveTab, let page = owner.page else { throw Failure.invalid }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            guard let command = owner.table.contextMenuProvider?()?.item(withTitle: "Sharing Details…"), let action = command.action else {
                throw Failure.missingButton
            }
            @MainActor func sheetView() -> NSView? { browser.viewIfLoaded?.window?.attachedSheet?.contentView }
            @MainActor func labels(in view: NSView) -> String {
                UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
            }
            @MainActor func reportBody(in view: NSView) -> NSTextView? {
                UIVerification.viewTree(from: view).compactMap { $0 as? NSTextView }.first { !$0.isEditable }
            }
            @MainActor func openSharing() async throws -> NSView {
                try require(NSApp.sendAction(action, to: command.target, from: command), "Open Drive Sharing")
                try await wait("Show the native sharing sheet") { find("Access Requests…", in: sheetView()) != nil }
                guard let view = sheetView() else { throw Failure.missingButton }
                return view
            }
            try require(await fixture.permissionReads == 0 && browser.statusContextButton.title == "Sharing Details…",
                "Offer an explicit read-only checked Drive report")
            let first = try await openSharing()
            let display = reportBody(in: first)
            let body = display?.string ?? ""
            try require(labels(in: first).contains("Google Drive Sharing") && display?.isEditable == false
                && body.contains("Example Workspace") && body.contains("Inherited")
                && body.contains("Anyone with the link") && body.contains("Viewer")
                && labels(in: first).contains("part of the sharing list"),
                "Keep the exact role, scope and partial-list status visible")
            guard let close = find("Done", in: first) else { throw Failure.missingButton }
            close.performClick(nil)
            try await wait("Close Sharing without requesting access") { !owner.checking && sheetView() == nil }
            try require(await fixture.accessRequestReads == 0, "Closing Sharing loaded access requests")
            let second = try await openSharing()
            guard let check = find("Access Requests…", in: second) else { throw Failure.missingButton }
            check.performClick(nil)
            try await wait("Show pending access requests") {
                sheetView().map { labels(in: $0).contains("Google Drive Access Requests") } == true
            }
            guard let visible = sheetView(), let done = find("Done", in: visible) else { throw Failure.missingButton }
            let requestText = reportBody(in: visible)
            try require(find("Access Requests…", in: visible) == nil
                && requestText?.isEditable == false && requestText?.isAutomaticLinkDetectionEnabled == false
                && requestText?.string.contains("sample@example.test") == true
                && requestText?.string.contains("Viewer in Published View") == true
                && browser.statusContextMetrics.stringValue == "1 access request shown",
                "Show the read-only request from the exact selected item and its partial count")
            done.performClick(nil)
            try await wait("Close Access Requests") { !owner.checking && sheetView() == nil }
            owner.table.deselectAll(nil)
            try require(browser.statusContextMetrics.isHidden, "A different selection kept Drive access requests")
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            await fixture.changeVersionOnNextAccessRequest()
            let third = try await openSharing()
            guard let recheck = find("Access Requests…", in: third) else { throw Failure.missingButton }
            recheck.performClick(nil)
            try await wait("Refuse a changed item before showing requests") {
                !owner.checking && owner.actionStatus == GoogleDriveFailure.changed.userMessage
            }
            try require(await fixture.accessRequestReads == 2 && sheetView() == nil && owner.page?.id == page.id
                && browser.statusContextMetrics.isHidden, "The changed item published a stale access request report")
        }
    }

    static func verifyDriveComments(in browser: BrowserViewController) async throws {
        let fixture = DriveSharingFixture()
        let session = GoogleDriveSession(generatedTransport: { request, limit in try await fixture.send(request, limit: limit) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: session, in: browser) {
            try await wait("Show the generated Drive document") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let owner = browser.currentGoogleDriveTab else { throw Failure.invalid }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            let selector = #selector(BrowserViewController.showDriveComments(_:))
            guard let item = BrowserMenus.commandItem(selector, in: BrowserMenus.menu(.file, target: browser)),
                owner.table.contextMenuProvider?()?.item(withTitle: "Comments…") != nil else { throw Failure.missingButton }
            var alerts: [NSAlert] = []
            owner.commentsAlertForVerification = { alerts.append($0) }
            defer { owner.commentsAlertForVerification = nil }
            try require(await fixture.commentReads == 0 && browser.validateMenuItem(item)
                && browser.statusContextButton.title == "Sharing Details…"
                && NSApp.sendAction(selector, to: item.target, from: item), "Offer the selected document’s comments without preloading")
            try await wait("Show reported Google Drive comments") { !owner.checking && alerts.count == 1 }
            let text = (alerts.first?.accessoryView as? NSScrollView)?.documentView as? NSTextView
            try require(alerts.first?.messageText == "Google Drive Comments" && alerts.first?.buttons.map(\.title) == ["Done"]
                && text?.isEditable == false && text?.isAutomaticLinkDetectionEnabled == false
                && text?.string.contains("Generated Author · Open") == true && text?.string.contains("<b>Plain words</b>") == true
                && text?.string.contains("Generated Author · Resolved") == true
                && browser.statusContextMetrics.stringValue == "2 comments shown"
                && !browser.statusContextMetrics.isHidden
                && browser.statusContextMetrics.contentCompressionResistancePriority(for: .horizontal)
                    > browser.statusContext.contentCompressionResistancePriority(for: .horizontal)
                && browser.statusContextButton.title == "Comments…", "Display the exact read-only text and selected count")
            owner.table.deselectAll(nil)
            try require(!owner.canReadComments && browser.statusContextMetrics.isHidden,
                "Retire the comment report when the selected row is cleared")
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            await fixture.changeVersionOnNextRead()
            try require(NSApp.sendAction(selector, to: item.target, from: item), "Recheck the displayed document before showing new comments")
            try await wait("Refuse a changed Google Drive document") {
                !owner.checking && owner.actionStatus == GoogleDriveFailure.changed.userMessage
            }
            try require(await fixture.commentReads == 2 && alerts.count == 1, "Suppress the report after an observed document change")
        }
    }

    static func verifyDriveMediaProperties(in browser: BrowserViewController) async throws {
        let reads = GeneratedProviderBodyReads()
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            guard let url = request.url else { throw Failure.invalid }
            let listing = "/drive/v3/files"
            let file = listing + "/media_fixture"
            if [listing, file].contains(url.path) {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                guard request.httpMethod == "GET", request.httpBody == nil, url.host == "www.googleapis.com",
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      !query.contains(where: { $0.name == "alt" }) else { throw Failure.invalid }
                let row = #"{"id":"media_fixture","name":"Generated Video.mp4","mimeType":"video/mp4","version":"1","parents":["root_fixture"],"trashed":false,"size":"4096"}"#
                if url.path == listing {
                    guard query.contains(.init(name: "q", value: "'root_fixture' in parents and trashed = false")) else { throw Failure.invalid }
                    return Data("{\"files\":[\(row)]}".utf8)
                }
                let fields = query.first(where: { $0.name == "fields" })?.value ?? ""
                guard fields.contains("videoMediaMetadata(width,height,durationMillis)"), !fields.contains("location"),
                      query.count == 1, limit == 32 << 10 else { throw Failure.invalid }
                await reads.record()
                let versioned = await reads.count == 1 ? row : row.replacingOccurrences(of: #""version":"1""#, with: #""version":"2""#)
                let metadata = #","videoMediaMetadata":{"width":3840,"height":2160,"durationMillis":"139000"},"imageMediaMetadata":false}"#
                return Data((versioned.dropLast() + metadata).utf8)
            }
            return try sharedDriveResponse(request, limit)
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: session, in: browser) {
            try await wait("Show the generated video row") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let owner = browser.currentGoogleDriveTab else { throw Failure.invalid }
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            let initialReads = await reads.count
            try require(browser.statusContextMetrics.isHidden && initialReads == 0, "Do not request media facts by selecting a row")
            browser.showProperties(nil)
            try await wait("Show provider media properties") { !owner.checking && browser.listedItemPropertiesController?.window != nil }
            guard let controller = browser.listedItemPropertiesController, case .drive(let properties) = controller.selection else {
                throw Failure.invalid
            }
            try require(properties.media?.dimensions?.width == 3840 && properties.media?.dimensions?.height == 2160
                && properties.media?.durationMilliseconds == 139_000 && properties.media?.cameraMake == nil
                && browser.statusContextMetrics.stringValue.contains("3840 × 2160")
                && browser.statusContextMetrics.stringValue.contains("2:19"), "Keep the reported media facts in Properties and the footer")
            controller.close()
            owner.table.deselectAll(nil)
            try require(browser.statusContextMetrics.isHidden, "Retire media facts when selection changes")
            owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            browser.showProperties(nil)
            try await wait("Withhold media from a different revision") { !owner.checking && browser.listedItemPropertiesController?.window != nil }
            guard let replacement = browser.listedItemPropertiesController, case .drive(let later) = replacement.selection else {
                throw Failure.invalid
            }
            try require(later.media == nil && browser.statusContextMetrics.isHidden, "The listing changed before the new media observation")
            try require(await reads.count == 2, "Request only the two selected metadata reports")
            replacement.close()
        }
    }

    static func verifyDriveFileShortcut(in browser: BrowserViewController) async throws {
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            guard let url = request.url else { throw Failure.invalid }
            let route = "/drive/v3/files"
            let target = """
                {"id":"shown_target","name":"Target.txt","mimeType":"text/plain","version":"3","size":"16","trashed":false,
                 "ownedByMe":true,"parents":["target_parent"]}
                """
            let shortcut = """
                {"id":"file_shortcut_fixture","name":"File Alias","mimeType":"application/vnd.google-apps.shortcut",
                 "version":"1","trashed":false,"parents":["root_fixture"],
                 "shortcutDetails":{"targetId":"shown_target","targetMimeType":"text/plain"}}
                """
            let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if [route, route + "/shown_target", route + "/file_shortcut_fixture", route + "/target_parent"].contains(url.path) {
                guard request.httpMethod == "GET", request.httpBody == nil, url.host == "www.googleapis.com",
                      request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil,
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      !fields.contains(where: { $0.name == "alt" }) else { throw Failure.invalid }
            }
            switch url.path {
            case route + "/file_shortcut_fixture": return Data(shortcut.utf8)
            case route + "/shown_target": return Data(target.utf8)
            case route + "/target_parent":
                return Data(#"{"id":"target_parent","name":"Target Folder","mimeType":"application/vnd.google-apps.folder","version":"2","trashed":false,"parents":["root_fixture"]}"#.utf8)
            case route:
                switch fields.first(where: { $0.name == "q" })?.value {
                case "'root_fixture' in parents and trashed = false":
                    return Data("{\"files\":[\(shortcut)]}".utf8)
                case "'target_parent' in parents and trashed = false and name contains 'Target.txt'":
                    let other = target.replacingOccurrences(of: "shown_target", with: "same_name")
                    return Data("{\"files\":[\(other),\(target)]}".utf8)
                default: throw Failure.invalid
                }
            default: return try sharedDriveResponse(request, limit)
            }
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: session, in: browser) {
            try await wait("Show the generated file shortcut") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let tab = browser.currentGoogleDriveTab else { throw Failure.invalid }
            let sourceTab = browser.activeID
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.focusBrowserContent()
            let action = #selector(BrowserViewController.showDriveFileShortcutTarget(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  tab.table.contextMenuProvider?()?.item(withTitle: "Show Shortcut Target in My Drive")?.isEnabled == true
            else { throw Failure.missingButton }
            try require(tab.canOpenSelection && browser.validateMenuItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                "Follow the selected file shortcut through the existing Drive browser")
            try await wait("Select the exact shortcut target in a new tab") {
                browser.activeID != sourceTab && browser.currentGoogleDriveTab?.page?.path == ["My Drive", "Target Folder"]
                    && browser.currentGoogleDriveTab?.selected?.id == "shown_target"
            }
            try require(browser.currentGoogleDriveTab?.page?.namePrefix == "Target.txt"
                && browser.currentGoogleDriveTab?.page?.items.count == 2, "A same-name sibling cannot stand in for the selected target")
        }
    }

    private actor DriveSharingFixture {
        private var version = 1
        private var change = false
        private var changesDuringAccessRequest = false
        private(set) var permissionReads = 0
        private(set) var commentReads = 0
        private(set) var accessRequestReads = 0

        func changeVersionOnNextRead() { change = true }
        func changeVersionOnNextAccessRequest() { changesDuringAccessRequest = true }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            let folder = "/drive/v3/files", file = folder + "/sharing_fixture", permissions = file + "/permissions"
            let comments = file + "/comments", requests = file + "/accessproposals"
            guard [folder, file, permissions, comments, requests].contains(url.path) else { return try sharedDriveResponse(request, limit) }
            guard request.httpMethod == "GET", request.httpBody == nil, url.host == "www.googleapis.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer generated"
            else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard !query.contains(where: { $0.name == "alt" || $0.name == "useDomainAdminAccess" }) else { throw Failure.invalid }
            let row = #"{"id":"sharing_fixture","name":"Generated Notes","mimeType":"application/vnd.google-apps.document","version":"\#(version)","parents":["root_fixture"],"trashed":false,"ownedByMe":true,"shared":true,"inheritedPermissionsDisabled":false,"capabilities":{"canShare":true}}"#
            switch url.path {
            case file:
                guard query.first(where: { $0.name == "fields" })?.value?.contains("inheritedPermissionsDisabled") == true else { throw Failure.invalid }
                return Data(row.utf8)
            case folder:
                guard query.contains(.init(name: "q", value: "'root_fixture' in parents and trashed = false")) else { throw Failure.invalid }
                return Data("{\"files\":[\(row)]}".utf8)
            case comments:
                guard query == [.init(name: "fields", value: "kind,comments(id,author(displayName),createdTime,resolved,deleted,content),nextPageToken"),
                               .init(name: "includeDeleted", value: "false"), .init(name: "pageSize", value: "24")],
                      limit == 64 << 10 else { throw Failure.invalid }
                commentReads += 1
                if change { version += 1; change = false }
                return Data(#"{"kind":"drive#commentList","comments":[{"id":"one","content":"<b>Plain words</b>","author":{"displayName":"Generated Author"},"resolved":false},{"id":"two","content":"Checked sample","author":{"displayName":"Generated Author"},"resolved":true}],"nextPageToken":"next"}"#.utf8)
            case requests:
                guard query == [
                    .init(name: "fields", value: "accessProposals(fileId,proposalId,requesterEmailAddress,recipientEmailAddress,rolesAndViews(role,view),createTime),nextPageToken"),
                    .init(name: "pageSize", value: "16")
                ], limit == 32 << 10 else { throw Failure.invalid }
                accessRequestReads += 1
                if changesDuringAccessRequest {
                    version += 1
                    changesDuringAccessRequest = false
                }
                return Data(#"{"accessProposals":[{"fileId":"sharing_fixture","proposalId":"sample_request","requesterEmailAddress":"sample@example.test","rolesAndViews":[{"role":"reader","view":"published"}]}],"nextPageToken":"next"}"#.utf8)
            default:
                guard query.contains(.init(name: "pageSize", value: "24")), !query.contains(where: { $0.name == "supportsAllDrives" }),
                      limit == 32 << 10 else { throw Failure.invalid }
                permissionReads += 1
                if change { version += 1; change = false }
                return Data(#"{"permissions":[{"id":"domain","type":"domain","role":"commenter","domain":"Example Workspace","allowFileDiscovery":true,"permissionDetails":[{"inherited":true}]},{"id":"shared","type":"anyone","role":"reader","allowFileDiscovery":false}],"nextPageToken":"next"}"#.utf8)
            }
        }
    }

    private actor DriveFolderColorFixture {
        private var version = 1
        private var color = "#4285F4"
        private(set) var writes: [String] = []

        func advanceVersion() { version += 1 }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let folderPath = "/drive/v3/files/color_fixture"
            let folderList = "/drive/v3/files"
            let palette = url.path == "/drive/v3/about"
                && query == [.init(name: "fields", value: "user(permissionId),folderColorPalette")]
            guard palette || [folderPath, folderList].contains(url.path) else { return try sharedDriveResponse(request, limit) }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                  !query.contains(where: { $0.name == "alt" }) else { throw Failure.invalid }
            if request.httpMethod == "PATCH" {
                guard url.path == folderPath, limit == 4_096,
                      query == [.init(name: "fields", value: "id,folderColorRgb")],
                      let body = request.httpBody, try JSONDecoder().decode([String: String].self, from: body) == ["folderColorRgb": "#d93025"],
                      writes.isEmpty else { throw Failure.invalid }
                color = "#d93025"
                version += 1
                writes.append(color)
                throw GoogleDriveFailure.serviceUnavailable
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw Failure.invalid }
            if palette {
                guard limit == 8 << 10 else { throw Failure.invalid }
                return Data(##"{"user":{"permissionId":"generated-account"},"folderColorPalette":["#4285F4","#d93025"]}"##.utf8)
            }
            guard query.contains(where: { $0.name == "fields" && $0.value?.contains("folderColorRgb") == true }) else {
                throw Failure.invalid
            }
            let row = #"{"id":"color_fixture","name":"Generated Project","mimeType":"application/vnd.google-apps.folder","version":"\#(version)","parents":["root_fixture"],"trashed":false,"ownedByMe":true,"shared":false,"folderColorRgb":"\#(color)","capabilities":{"canEdit":true,"canListChildren":true}}"#
            if url.path == folderPath { return Data(row.utf8) }
            guard query.contains(.init(name: "q", value: "'root_fixture' in parents and trashed = false")) else { throw Failure.invalid }
            return Data("{\"files\":[\(row)]}".utf8)
        }
    }

    actor DriveVersionRetentionFixture {
        private(set) var writes: [String] = []
        private let ids = ["retain_first", "retain_second", "retained", "head_now"]
        private let filePath = "/drive/v3/files/retention_fixture"
        private let currentBytes: Data
        private let reportsWorkspaceDocument: Bool

        init(currentBytes: Data = OperationAccessRecoveryVerification.driveFixtureHistoryBody, reportsWorkspaceDocument: Bool = false) {
            self.currentBytes = currentBytes
            self.reportsWorkspaceDocument = reportsWorkspaceDocument
        }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url else { throw Failure.invalid }
            let path = url.path
            if path == "/drive/v3/files" || path == filePath || path.hasPrefix(filePath + "/revisions") {
                guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      url.query != "alt=media" else { throw Failure.invalid }
                let bytes = OperationAccessRecoveryVerification.driveFixtureHistoryBody
                func row(_ id: String) -> [String: Any] {
                    ["id": id, "keepForever": id == "retained" || writes.contains(id), "mimeType": "text/plain",
                    "modifiedTime": "2026-11-22T11:00:00Z", "size": String(bytes.count),
                    "md5Checksum": Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()]
                }
                if path == filePath + "/revisions" {
                    guard request.httpMethod == "GET", request.httpBody == nil,
                          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                            .first(where: { $0.name == "fields" })?.value?.contains("lastModifyingUser(displayName)") == true
                    else { throw Failure.invalid }
                    return try JSONSerialization.data(withJSONObject: ["revisions": ids.map { id in
                        var revision = row(id)
                        revision["lastModifyingUser"] = ["displayName": "Example Editor"]
                        return revision
                    }])
                }
                if path.hasPrefix(filePath + "/revisions/") {
                    let revision = url.lastPathComponent
                    guard ids.contains(revision), limit == 4 << 10 else { throw Failure.invalid }
                    if request.httpMethod == "PATCH" {
                        guard ["retain_first", "retain_second"].contains(revision), !writes.contains(revision), let body = request.httpBody,
                              try JSONDecoder().decode([String: Bool].self, from: body) == ["keepForever": true] else { throw Failure.invalid }
                        writes.append(revision)
                        if revision == "retain_second" { throw GoogleDriveFailure.serviceUnavailable }
                    } else if request.httpMethod != "GET" || request.httpBody != nil { throw Failure.invalid }
                    return try JSONSerialization.data(withJSONObject: row(revision))
                }
                guard request.httpMethod == "GET", request.httpBody == nil else { throw Failure.invalid }
                let digest = SHA256.hash(data: currentBytes).map { String(format: "%02x", $0) }.joined()
                var file: [String: Any] = ["id": "retention_fixture", "name": "Written Notes.txt", "mimeType": "text/plain",
                    "version": String(writes.count + 1), "headRevisionId": "head_now", "parents": ["root_fixture"],
                    "trashed": false, "ownedByMe": true, "shared": false, "size": String(currentBytes.count), "sha256Checksum": digest,
                    "capabilities": ["canReadRevisions": true, "canDownload": true, "canModifyContent": true, "canCopy": true]]
                if reportsWorkspaceDocument {
                    file["name"] = "Workspace Draft"
                    file["mimeType"] = "application/vnd.google-apps.document"
                    file["headRevisionId"] = nil
                    file["size"] = nil
                    file["sha256Checksum"] = nil
                }
                return if path == filePath { try JSONSerialization.data(withJSONObject: file) }
                    else { try JSONSerialization.data(withJSONObject: ["files": [file]]) }
            }
            return try sharedDriveResponse(request, limit)
        }
    }

    static func verifyGoogleDriveBrowserTab(in browser: BrowserViewController, state receiptDirectory: URL) async throws {
        let returned = URL(string: "com.traverse.generated:/oauth2callback")!
        let deliveredOnMain = await withCheckedContinuation { continuation in
            let callback = NativeBrowserApproval.completionHandler { result in
                continuation.resume(returning: Thread.isMainThread && (try? result.get()) == returned)
            }
            DispatchQueue.global(qos: .utility).async { callback(returned, nil) }
        }
        try require(deliveredOnMain, "The system browser callback was not delivered to the main actor")
        let initial = browser.activeID
        let fixture = DriveFixture()
        let tab = try await generatedPickerDriveTab(fixture)
        let root = tab.root, session = tab.session
        try require(browser.installGoogleDriveTab(tab), "A checked Drive folder could not open as a native tab")
        let tabID = browser.activeID
        defer { browser.closeTab(id: tabID) }
        try await wait { tab.page?.browserPath == [root] && !tab.busy }
        try require(browser.location == .googleDrive(root) && browser.activeFileView === tab.table
            && !browser.googleDriveHost.isHidden && browser.folderScroll.isHidden && browser.location.directoryURL == nil
            && browser.googleDriveLocationRows.contains(where: { $0.location == .googleDrive(root) })
            && browser.statusContext.stringValue == "Google Drive · Selected folder"
            && tab.table.numberOfRows == 3 && browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
            && browser.connectionIndicator.phaseForVerification == .connected && browser.connectionIndicator.contextAction != nil
            && browser.connectionIndicator.displayedDetailsForVerification.contains("Read and add new items")
            && !browser.commandEnabled(#selector(BrowserViewController.trashSelection(_:))),
            "Drive failed to use the browser table, footer, or Locations, or exposed a local operation")
        let oldNavigationStyle = browser.settings.navigationStyle, oldContentGlass = browser.settings.glassFileContent
        browser.settings.navigationStyle = .glass
        browser.settings.glassFileContent = true
        browser.updateMaterialSurfaces()
        if browser.contentSurface?.isUsingOpaqueSurface == false {
            guard let scroll = tab.table.enclosingScrollView else { throw Failure.invalid }
            try require(!scroll.drawsBackground && !scroll.contentView.drawsBackground
                && tab.table.backgroundColor.alphaComponent == 0 && !tab.table.usesAlternatingRowBackgroundColors
                && (tab.table.headerView as? FileTableHeaderView)?.usesGlass == true,
                "The Drive listing covers the selected Glass content material")
        }
        browser.settings.glassFileContent = false
        browser.updateMaterialSurfaces()
        try require(tab.table.enclosingScrollView?.drawsBackground == true && tab.table.backgroundColor.alphaComponent == 1,
            "Turning content Glass off did not restore solid Drive rows")
        browser.settings.navigationStyle = oldNavigationStyle
        browser.settings.glassFileContent = oldContentGlass
        browser.updateMaterialSurfaces()
        let tabPresentation = browser.tabStrip.presentationForVerification(id: tabID)
        try require(tabPresentation?.image?.isTemplate == false
            && tabPresentation?.tooltip?.contains("Google Drive") == true
            && tabPresentation?.accessibility?.contains("Google Drive") == true,
            "The Google Drive tab did not preserve its provider mark and accessible name")
        let writableMenu = tab.table.contextMenuProvider?()?.items.filter(\.isEnabled).map(\.title) ?? []
        try require(["Find by Name…", "New Folder…", "New File…", "Upload Files…", "Upload Folder…", "Review Drive Activity…", "Disconnect Google Drive"].allSatisfy(writableMenu.contains)
            && browser.commandEnabled(#selector(BrowserViewController.uploadDriveFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.chooseFolderSearch(_:))),
            "Writable Drive folder does not expose its new-item actions")
        try await verifyDriveFolderDropReview(in: browser, tab: tab, fixture: fixture, root: receiptDirectory.deletingLastPathComponent())
        let saved = try WorkspaceSession.capture(browser.tabs, activeID: tabID)
        try require(saved.tabs.count == browser.tabs.count - 1, "A live Drive route escaped into workspace restore data")
        guard let rootPage = tab.page, let textRow = rootPage.items.firstIndex(where: { $0.id == "text_fixture" }),
              let folderRow = rootPage.items.firstIndex(where: { $0.id == "child_fixture" }),
              let sheetRow = rootPage.items.firstIndex(where: { $0.id == "sheet_fixture" }) else { throw Failure.invalid }
        tab.table.selectRowIndexes(.init(integer: textRow), byExtendingSelection: false)
        let columns = tab.table.tableColumns
        let modified = (tab.tableView(tab.table, viewFor: columns.first { $0.identifier.rawValue == "modified" }, row: textRow)
            as? NSTableCellView)?.textField?.stringValue
        try require(columns.map(\.identifier.rawValue) == ["name", "modified", "kind", "size"]
            && modified == rootPage.items[textRow].modifiedAt?.formatted(date: .abbreviated, time: .shortened)
            && modified != nil && modified != "—"
            && browser.status.stringValue.contains("TXT file")
            && browser.status.stringValue.contains(FileSizeText.string(Int64(driveFixtureBody.count))),
            "Drive did not present the checked modification date, file kind and selected size")
        try require(browser.commandEnabled(#selector(BrowserViewController.focusFilter(_:))) && browser.filterField.isEnabled
            && browser.filterField.placeholderString == "Filter this Drive page", "The native filter is unavailable in Drive")
        browser.setRemoteLoadedQuery("sAmPle")
        try require(tab.table.numberOfRows == 1 && tab.selected?.id == "text_fixture" && tab.page?.id == rootPage.id
            && browser.status.stringValue.contains("1 of 3 shown"), "Filtering used another Drive page or lost the selected file")
        browser.setRemoteLoadedQuery("")
        try require(tab.table.numberOfRows == 3 && tab.selected?.id == "text_fixture", "Removing the Drive filter did not restore the page")
        let fileActions = tab.table.contextMenuProvider?()?.items.filter(\.isEnabled).map(\.title) ?? []
        try require(["Download…", "Edit a Local Copy…", "Copy Drive Link", "Duplicate…"].allSatisfy(fileActions.contains)
            && browser.commandEnabled(#selector(BrowserViewController.copyPath(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.duplicateSelection(_:))),
            "Eligible Drive file is missing its checked native file actions")
        let originalClipboard = browser.transferPasteboard, originalWriter = browser.clipboardWriter
        let privateClipboard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = privateClipboard
        browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: privateClipboard) }
        defer {
            browser.clipboardWriter = originalWriter
            browser.transferPasteboard = originalClipboard
            privateClipboard.releaseGlobally()
        }
        browser.copyPath(nil)
        try await wait { !tab.checking && tab.actionStatus == "Copied the Google Drive link." }
        try require(privateClipboard.string(forType: .string) == "https://drive.google.com/file/d/text_fixture/view",
            "Copy Drive Link did not publish the checked item URL")
        let localCopy = receiptDirectory.deletingLastPathComponent().appendingPathComponent("source/Generated.txt")
        try require(BrowserClipboard.write(nil, urls: [localCopy], to: privateClipboard), "Generated local Copy could not be placed on its private clipboard")
        browser.clipboardState.feedback = .init(intent: .move, urls: [localCopy], changeCount: privateClipboard.changeCount)
        try require(!browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:)))
            && browser.captureLocalCopyOffer(upTo: GoogleDriveNewItems.maximumUploadCount) == nil,
            "Drive Paste adopted an app-owned Move")
        browser.clipboardState.clear()
        guard let localOffer = browser.captureLocalCopyOffer(upTo: GoogleDriveNewItems.maximumUploadCount) else {
            throw Failure.missingButton
        }
        try require(localOffer.urls == [localCopy] && localOffer.isCurrent
            && browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Paste Local Files…")?.isEnabled == true,
            "The writable Drive pane did not accept the generated local Copy offer")
        tab.table.paste(nil)
        try require(tab.checking, "Native Drive Paste failed to start checking the copied file")
        try require(BrowserClipboard.write(nil, urls: [localCopy], to: privateClipboard) && !localOffer.isCurrent,
            "An equal URL on a newer clipboard revision preserved the old Copy offer")
        try await wait { !tab.checking && tab.actionStatus == BrowserLocalCopyOffer.changedMessage }
        try require(await fixture.createWrites == 0, "Changed clipboard sent a Google Drive publication")
        privateClipboard.clearContents()
        try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Properties…")?.isEnabled == true,
            "The Drive selection is missing its normal Properties command")
        browser.showProperties(nil)
        try await wait("Drive Properties opens") { !tab.checking && browser.listedItemPropertiesController?.window != nil }
        guard let properties = browser.listedItemPropertiesController,
              case .drive(let propertiesObservation) = properties.selection else {
            throw Failure.invalid
        }
        let fileMediaReads = await fixture.fileMediaReads
        let reportedDigest = SHA256.hash(data: driveFixtureBody).map { String(format: "%02x", $0) }.joined()
        try require(properties.window?.isVisible == !browser.isControlledVerification && propertiesObservation.item.name == "Sample.txt"
            && propertiesObservation.item.byteCount == driveFixtureBody.count && propertiesObservation.createdAt != nil
            && propertiesObservation.mediaType == "text/plain" && propertiesObservation.canDownload == true
            && propertiesObservation.reportedSHA256 == reportedDigest && !propertiesObservation.item.canDownloadFile
            && propertiesObservation.containingFolder == rootPage.path && fileMediaReads == 0
            && propertiesObservation.item.driveQuotaBytes == 8_192 && propertiesObservation.item.hasReadOnlyContent,
            "Drive Properties did not show the selected metadata without reading the file body")
        properties.close()
        try require(browser.status.stringValue.contains(FileSizeText.unsigned(8_192) + " in Drive storage")
            && browser.status.stringValue.contains("Content locked") && browser.statusContextButton.title == "Version History…",
            "The selected Drive file lost its reported storage or version history in the footer")
        browser.showStatusContext("Google Drive", progress: .init(completed: 1_048_576, total: 8_388_608))
        try require(!browser.statusContextProgress.isHidden && browser.statusContextProgress.style == .bar
            && browser.statusContextProgress.doubleValue / browser.statusContextProgress.maxValue == 0.125,
            "The shared footer did not present determinate transfer progress")
        browser.renderGoogleDriveStatus()
        try require(browser.statusContextProgress.isHidden, "Drive’s idle footer retained a transfer progress bar")
        guard let host = browser.view.window, let selectedOriginal = tab.selected,
              let draftOrigin = await tab.draftOrigin(on: rootPage, original: selectedOriginal),
              let driveOriginal = draftOrigin.originalComparison(),
              let draftDestination = tab.draftDestination(in: host, isConnected: { true }) else { throw Failure.invalid }
        try require(draftOrigin.tab === tab && draftOrigin.folder == root
            && draftDestination.page.id == rootPage.id && draftDestination.isCurrent(),
            "Local draft did not retain its current writable Drive folder")
        let beforeOriginalCheck = await fixture.fileMediaReads
        try require(driveOriginal.reference == .googleDrive(folder: root.id, item: selectedOriginal.id)
            && driveOriginal.isAvailable() && beforeOriginalCheck == fileMediaReads,
            "The draft's original identity accessed contents before an explicit comparison")
        let originalText = try await driveOriginal.read()
        try require(originalText.encoded == driveFixtureBody, "The draft compared with a different original")
        browser.openSelection(nil)
        try await wait("Drive current text snapshot opens") { tab.selectedSnapshotForVerification?.capturedContents != nil && !tab.checking }
        guard let textView = tab.selectedSnapshotForVerification else { throw Failure.invalid }
        try require(textView.capturedContents?.encoded == driveFixtureBody && !textView.window.surface.textView.isEditable,
            "The native Drive tab did not present the checked read-only text")
        var versionReport: GoogleDriveVersionHistory?
        tab.chooseVersionForVerification = { report, _ in
            versionReport = report
            return report.versions.first(where: \.canViewText).map { .open($0.id) }
        }
        try require(browser.commandEnabled(#selector(BrowserViewController.showDriveVersions(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Version History…")?.isEnabled == true,
            "A Drive file with history access did not expose its native command")
        browser.showDriveVersions(nil)
        try await wait("Drive historical text snapshot opens") { !tab.checking && tab.historicalSnapshotForVerification?.capturedContents != nil }
        tab.chooseVersionForVerification = nil
        guard let savedVersion = tab.historicalSnapshotForVerification, let versionReport else { throw Failure.invalid }
        try require(versionReport.hasMoreResults && versionReport.versions.count == 3
            && versionReport.versions.filter(\.canViewText).map(\.id) == ["revision_saved"]
            && versionReport.versions.first(where: \.isCurrent)?.id == "revision_now"
            && savedVersion.capturedContents?.encoded == driveFixtureHistoryBody
            && !savedVersion.window.surface.textView.isEditable && textView.capturedContents?.encoded == driveFixtureBody,
            "Version History did not keep the historical and current read-only text distinct")
        tab.chooseVersionForVerification = { report, _ in
            report.canCompareCurrentText ? report.versions.first(where: \.canViewText).map { .compare($0.id) } : nil
        }
        browser.showDriveVersions(nil)
        try await wait("Drive version comparison opens") { !tab.checking && tab.versionComparisonForVerification?.planForVerification != nil }
        tab.chooseVersionForVerification = nil
        guard let review = tab.versionComparisonForVerification, let plan = review.planForVerification else { throw Failure.invalid }
        try require(plan.before.encoded == driveFixtureHistoryBody && plan.current.encoded == driveFixtureBody
            && !plan.changes.isEmpty && !review.beforeSurface.textView.isEditable && !review.currentSurface.textView.isEditable,
            "Version History did not open the exact saved and current bytes in the read-only diff")
        await fixture.changeHeadAfterCurrentMedia()
        do {
            _ = try await session.compareTextVersion(id: "revision_saved", from: versionReport, in: rootPage)
            throw UIVerification.Failure(message: "A changed current Drive head was delivered with the saved version")
        } catch GoogleDriveFailure.changed {}
        await fixture.restoreVersionHead()
        try require(review.planForVerification?.current.encoded == driveFixtureBody,
            "Refusing a changed current head damaged the open comparison")
        let beforeHeldVersion = await fixture.fileMediaReads
        do {
            _ = try await session.readTextVersion(id: "revision_old", from: versionReport, in: rootPage)
            throw UIVerification.Failure(message: "An unretained Drive version exposed its body")
        } catch GoogleDriveFailure.unsupportedItem {}
        try require(await fixture.fileMediaReads == beforeHeldVersion, "A held version reached Drive's media endpoint")
        await fixture.dropRevisionRetentionAfterNextMedia()
        do {
            _ = try await session.readTextVersion(id: "revision_saved", from: versionReport, in: rootPage)
            throw UIVerification.Failure(message: "A Drive version that lost retention was presented")
        } catch GoogleDriveFailure.changed {}
        try require(savedVersion.capturedContents?.encoded == driveFixtureHistoryBody,
            "Rejecting a new version read changed the existing read-only snapshot")
        guard let compare = tab.table.contextMenuProvider?()?.item(withTitle: "Compare with Latest…"),
              let comparisonAction = compare.action else { throw Failure.invalid }
        try require(compare.isEnabled && NSApp.sendAction(comparisonAction, to: compare.target, from: compare),
            "The checked Drive snapshot could not compare with the selected file")
        try await wait { !tab.checking && tab.actionStatus == "The selected file still matches the open snapshot." }
        try require(textView.capturedContents?.encoded == driveFixtureBody, "Drive comparison changed the open snapshot")
        guard let star = tab.table.contextMenuProvider?()?.item(withTitle: "Star in Google Drive"), let starAction = star.action else {
            throw Failure.invalid
        }
        try require(star.isEnabled && NSApp.sendAction(starAction, to: star.target, from: star),
            "The current Drive row could not submit its star change")
        try require(!browser.statusContextButton.isHidden && browser.statusContextButton.title == "Stop"
            && browser.statusContextButton.accessibilityLabel() == "Stop the current Google Drive activity",
            "An active Drive request did not expose a keyboard-accessible footer action")
        browser.cycleBrowserFocus(backward: false, startingAt: tab.table)
        try require(browser.view.window?.firstResponder === browser.statusContextButton,
            "Keyboard focus skipped the cloud activity action")
        browser.focusBrowserContent()
        try await wait { !tab.checking && tab.actionStatus == "Starred in Google Drive." }
        let starredCell = tab.tableView(tab.table, viewFor: columns.first { $0.identifier.rawValue == "name" }, row: textRow)
        let starWrites = await fixture.starWrites
        try require(tab.selected?.id == "text_fixture" && tab.selected?.starred == true && tab.page?.number == rootPage.number
            && browser.location == .googleDrive(root) && starredCell?.accessibilityLabel() == "Sample.txt, starred" && starWrites == 1
            && tab.table.contextMenuProvider?()?.item(withTitle: "Remove Star")?.isEnabled == true
            && browser.statusContextButton.title == "Version History…" && browser.statusContextButton.actionHandler != nil,
            "The star was not verified in the current selection, accessible row and native menu")
        guard let starredFilter = tab.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items"),
              let filterAction = starredFilter.action else { throw Failure.invalid }
        try require(starredFilter.state == .off && NSApp.sendAction(filterAction, to: starredFilter.target, from: starredFilter),
            "The checked Drive folder filter could not be enabled")
        try await wait { !tab.checking && tab.page?.starredOnly == true }
        try require(tab.table.numberOfRows == 1 && tab.selected?.id == "text_fixture"
            && browser.statusContext.stringValue == "Google Drive · Selected folder"
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))), "The starred view leaked unstarred rows or add actions")
        let filteredPage = tab.page?.id
        browser.refresh(nil)
        try await wait { !tab.checking && tab.page?.id != filteredPage && tab.page?.starredOnly == true }
        guard let enabledFilter = tab.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items") else { throw Failure.invalid }
        try require(enabledFilter.state == .on && NSApp.sendAction(filterAction, to: enabledFilter.target, from: enabledFilter),
            "The starred view did not persist on refresh or offer an exit")
        try await wait { !tab.checking && tab.page?.starredOnly == false }
        try require(tab.table.numberOfRows == 3 && browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "Leaving the starred view did not restore the full writable folder")
        tab.table.selectRowIndexes(.init(integer: sheetRow), byExtendingSelection: false)
        let sheetActions = tab.table.contextMenuProvider?()?.items.filter(\.isEnabled).map(\.title) ?? []
        try require(tab.selected?.textRepresentation == .googleSheetsCSV && sheetActions.contains("Preview PDF")
            && sheetActions.contains("Export PDF Copy…")
            && sheetActions.contains("Export Excel Copy…") && !sheetActions.contains("Export Word Copy…")
            && sheetActions.contains("Edit First Sheet as CSV…") && !sheetActions.contains("Edit a Local Copy…"),
            "The Google Sheet did not distinguish its first-sheet CSV copy, preview and PDF or Excel exports")
        browser.openSelection(nil)
        try await wait {
            guard let snapshot = tab.selectedSnapshotForVerification else { return false }
            return !tab.checking && snapshot.window.surface.presentedGeneration == snapshot.window.surface.generation
        }
        guard let sheet = tab.selectedSnapshotForVerification else { throw Failure.invalid }
        try require(sheet.capturedContents?.encoded == driveFixtureCSV && !sheet.window.surface.textView.isEditable
            && sheet.window.surface.textView.indentationLanguage == .csv && sheet.window.surface.documentPreview?.0 == .csv,
            "The native Google Sheet snapshot did not open the read-only first sheet table")
        tab.table.selectRowIndexes(.init(integer: folderRow), byExtendingSelection: false)
        let originalPage = tab.page?.id
        try require(browser.commandEnabled(#selector(BrowserViewController.openDriveFolderInNewTab(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab")?.isEnabled == true,
            "Selected Drive folder did not appear in the File and native context menus")
        browser.openDriveFolderInNewTab(nil)
        try await wait { browser.activeID != tabID && browser.currentGoogleDriveTab?.page?.canGoUp == true && !tab.checking }
        let newTab = browser.activeID
        try require(browser.currentGoogleDriveTab?.root.browserID != root.browserID && tab.page?.id == originalPage
            && tab.selected?.id == "child_fixture" && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
            "Opening a separate Drive tab changed the original page or granted writes to a read-only folder")
        browser.closeTab(id: newTab)
        try await wait { browser.activeID == tabID && !tab.checking && tab.page?.browserPath == [root] }
        tab.table.selectRowIndexes(.init(integer: folderRow), byExtendingSelection: false)
        browser.openSelection(nil)
        try await wait { tab.page?.browserPath.count == 2 && !tab.busy }
        let child = browser.location
        guard let childPage = tab.page else { throw Failure.invalid }
        let readOnlyOrigin = await tab.draftOrigin(on: childPage)
        guard case .myDrive(let heldFolder) = draftOrigin.destination else { throw Failure.invalid }
        let rememberedDraftFolder = try await session.observePublicationDestination(heldFolder)
        try require(browser.breadcrumbLocations.count == 2 && browser.tabs[browser.activeIndex].canGoBack
            && tab.table.numberOfRows == 1 && browser.statusContext.stringValue == "Google Drive · Selected folder"
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))) && !draftDestination.isCurrent()
            && !browser.commandEnabled(#selector(BrowserViewController.uploadDriveFolder(_:)))
            && readOnlyOrigin == nil && tab.draftDestination(in: host, isConnected: { true }) == nil
            && tab.page?.id == childPage.id && rememberedDraftFolder.folderPath == rootPage.path && !driveOriginal.isAvailable(),
            "Opening a read-only Drive child lost tab history or retained write commands")
        do {
            _ = try await driveOriginal.read()
            throw Failure.invalid
        } catch EditorComparisonLoadFailure.unavailable { }
        browser.goBack(nil)
        try await wait { tab.page?.browserPath == [root] && !tab.busy }
        try require(tab.draftDestination(in: host, isConnected: { true })?.page.browserPath.last == draftOrigin.folder
            && tab.draftDestination(in: host, isConnected: { false })?.isCurrent() == false && driveOriginal.isAvailable(),
            "Returning to the original folder lost its current-page target or admitted a closed connection")
        browser.goForward(nil)
        try await wait { browser.location == child && tab.page?.browserPath.count == 2 && !tab.busy }
        browser.goBack(nil)
        try await wait { tab.page?.browserPath == [root] && !tab.checking }
        guard let origin = tab.page else { throw Failure.invalid }
        let report = try await session.findNamesInFolderTree(startingWith: "Generated", in: origin)
        guard let match = report.matches.first(where: { $0.id == "reveal_fixture" }) else { throw Failure.invalid }
        try require(report.foldersChecked == 2 && !report.isIncomplete && tab.revealNameMatchForVerification(match),
            "A checked descendant match could not use the native folder handoff")
        try await wait { !tab.checking && tab.selected?.id == "reveal_fixture" }
        try require(browser.location == child && browser.breadcrumbLocations.count == 2 && tab.page?.namePrefix == match.name
            && browser.tabs[browser.activeIndex].canGoBack && tab.table.numberOfRows == 1,
            "The exact Drive search result was not selected in its native containing folder")
        browser.goBack(nil)
        try await wait { tab.page?.browserPath == [root] && !tab.checking }
        try await Task.detached {
            try FileManager().createDirectory(at: receiptDirectory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }.value
        let history = GoogleDriveCopyHistory(stateDirectory: receiptDirectory)
        tab.reviewHistoryForVerification = history
        try require(tab.createFolderForVerification(named: "Generated Child", history: history),
            "The generated browser could not start checked folder creation")
        try await wait { !tab.checking }
        try require(tab.selected?.id == "published_fixture_0"
            && tab.page?.items.filter({ $0.name == "Generated Child" }).count == 2
            && tab.actionStatus?.hasPrefix("Verified Generated Child in Google Drive.") == true,
            "The browser selected a same-name sibling rather than the verified creation")
        browser.setRemoteLoadedQuery("sample")
        tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(tab.selected?.id == "text_fixture" && tab.createFolderForVerification(named: "Hidden by Filter", history: history),
            "The generated browser could not create a folder while filtering")
        try await wait { !tab.checking }
        let createWrites = await fixture.createWrites
        try require(tab.actionStatus?.hasSuffix("The item is outside the current page or filter.") == true
            && tab.table.numberOfRows == 1 && tab.selected?.id == "text_fixture" && createWrites == 2,
            "A hidden creation cleared the filter, selected a different item, or submitted twice")
        try await verifyDriveBatchDownload(in: browser, tab: tab, fixture: fixture,
            root: receiptDirectory.deletingLastPathComponent())
        try await verifyDriveDrop(in: browser, tab: tab, fixture: fixture,
            root: receiptDirectory.deletingLastPathComponent())
        try await wait { browser.activeID == tabID && !tab.checking && tab.page?.browserPath == [root] }
        await fixture.failVerificationOfNextCreatedFolder()
        try require(tab.createFolderForVerification(named: "Review this generated folder", history: history),
            "The generated uncertain publication did not start")
        try await wait { !tab.checking }
        let reviewRecords = try await history.pendingCopies()
        try require(reviewRecords.count == 1 && tab.hasPendingPublicationReview
            && browser.statusContext.stringValue.hasSuffix("· Activity needs review")
            && browser.statusContextButton.title == "Review…" && browser.statusContextButton.actionHandler != nil,
            "The actual uncertain Drive result did not leave a scoped footer action")
        browser.refresh(nil)
        try await wait { !tab.checking && tab.page?.browserPath == [root] }
        try require(browser.statusContextButton.title == "Review…", "Refreshing the same Drive folder hid its review action")
        browser.navigate(to: child)
        try await wait { !tab.checking && tab.page?.browserPath.count == 2 }
        try require(browser.statusContextButton.isHidden && !tab.hasPendingPublicationReview,
            "A different Drive folder inherited the first folder's Review action")
        let beforeReturn = await fixture.createWrites
        browser.goBack(nil)
        try await wait { !tab.checking && tab.page?.browserPath == [root] && tab.hasPendingPublicationReview }
        try require(browser.statusContextButton.title == "Review…" && browser.statusContextButton.actionHandler != nil,
            "Returning to the exact Drive folder did not restore its private Review record")
        try require(await fixture.createWrites == beforeReturn, "Restoring a Drive activity record submitted another upload")
        let shownPage = tab.page?.id, shownNames = tab.page?.items.map(\.name)
        await fixture.limitNextFolderListing()
        browser.refresh(nil)
        try await wait { !tab.checking && tab.failure?.contains("37 seconds") == true }
        try require(tab.page?.id == shownPage && tab.page?.items.map(\.name) == shownNames
            && browser.statusContext.stringValue.contains("Listing needs refresh")
            && browser.statusContextButton.title == "Refresh" && browser.statusContextButton.actionHandler != nil,
            "A limited Drive listing did not preserve its rows and offer a scoped Refresh")
        browser.refresh(nil)
        try await wait { !tab.checking && tab.failure == nil && tab.page?.id != shownPage && tab.hasPendingPublicationReview }
        let writesAfterRefresh = await fixture.createWrites
        try require(browser.statusContextButton.title == "Review…" && writesAfterRefresh == beforeReturn,
                    "Drive Refresh did not settle or repeated a previously submitted write")
        await session.disconnect()
        await tab.connectionDidClose().value
        try require(browser.googleDriveLocationRows.isEmpty && browser.statusContext.stringValue == "Google Drive · Disconnected"
            && browser.connectionIndicator.phaseForVerification == .disconnected
            && browser.statusContextButton.title == "Connect…" && browser.statusContextButton.actionHandler != nil
            && GoogleDriveReconnectVisit(from: browser) == nil
            && tab.table.numberOfRows == 0 && textView.closed && savedVersion.closed && browser.tabs.contains(where: { $0.id == initial })
            && tab.draftDestination(in: host, isConnected: { true }) == nil,
            "Disconnect retained visible Drive rows or affected the existing browser tab")
        browser.closeTab(id: tabID)
        try await verifyGoogleAccountReconnect(in: browser, retaining: initial)
    }

    private static func verifyGoogleAccountReconnect(in browser: BrowserViewController, retaining local: UUID) async throws {
        let firstSession = GoogleDriveSession(generatedTransport: { request, limit in try sharedDriveResponse(request, limit) })
        let (firstConsent, firstReply) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let first = try await firstSession.connectAccount(firstConsent, callback: firstReply, clientSecret: nil,
            nickname: "Generated Studio Drive")
        let firstRoot = try await firstSession.beginBrowser(from: first)
        let disconnected = GoogleDriveBrowserTabController(root: firstRoot, session: firstSession, reconnectIdentity: first.reconnectIdentity)
        try require(browser.installGoogleDriveTab(disconnected, nickname: first.accountNickname)
            && browser.tabs[browser.activeIndex].displayName == "Generated Studio Drive",
            "The generated account did not open under its connection name")
        let tabID = browser.activeID
        defer { browser.closeTab(id: tabID) }
        try await wait { disconnected.page?.showsAccountDrive == true && !disconnected.checking }
        await firstSession.disconnect()
        await disconnected.connectionDidClose().value
        try require(browser.statusContextButton.title == "Reconnect…" && disconnected.table.numberOfRows == 0,
            "The disconnected account lost its reconnect action or retained old rows")
        guard let stale = GoogleDriveReconnectVisit(from: browser) else { throw Failure.invalid }
        browser.selectTab(local)
        try require(!stale.isCurrent(in: browser), "A disconnected Drive visit survived switching to a local tab")
        browser.selectTab(tabID)
        let freshSession = GoogleDriveSession(generatedTransport: { request, limit in try sharedDriveResponse(request, limit) })
        let (consent, response) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let connected = try await freshSession.connectAccount(consent, callback: response, clientSecret: nil, matching: stale.identity)
        let newRoot = try await freshSession.beginBrowser(from: connected)
        let reconnectedTab = GoogleDriveBrowserTabController(root: newRoot, session: freshSession, reconnectIdentity: connected.reconnectIdentity)
        let tabCount = browser.tabs.count, oldVisit = browser.sessionID
        try require(!browser.installGoogleDriveTab(reconnectedTab, replacing: stale), "A stale reconnect replaced a later visit")
        guard let current = GoogleDriveReconnectVisit(from: browser) else { throw Failure.invalid }
        let unbound = GoogleDriveBrowserTabController(root: newRoot, session: freshSession)
        try require(!browser.installGoogleDriveTab(unbound, replacing: current), "An unbound Drive browser replaced an account tab")
        try require(browser.installGoogleDriveTab(reconnectedTab, replacing: current), "The checked reconnect did not replace its disconnected tab")
        try await wait { reconnectedTab.page?.showsAccountDrive == true && !reconnectedTab.checking }
        try require(browser.activeID == tabID && browser.tabs.count == tabCount && browser.sessionID != oldVisit
            && browser.location == .googleDrive(newRoot) && browser.currentGoogleDriveTab === reconnectedTab
            && !browser.tabs[browser.activeIndex].canGoBack && !browser.tabs[browser.activeIndex].canGoForward
            && browser.tabs[browser.activeIndex].displayName == "Generated Studio Drive"
            && browser.tabs.contains(where: { $0.id == local }), "Reconnect retained an old account route or created a duplicate tab")
        await freshSession.disconnect()
        await reconnectedTab.connectionDidClose().value
    }

    nonisolated static let driveFixtureBody = Data("A checked Drive text fixture.\n".utf8)
    private nonisolated static let driveFixtureHistoryBody = Data("Earlier checked Drive text 🧭.\n".utf8)
    private nonisolated static let driveFixtureCSV = Data("Label,Value\r\nGenerated,=1+1\r\n".utf8)
    private nonisolated static let sharedWorkspaceFixture = Data("# Generated shared guide\n\nA checked preview.\n".utf8)
    nonisolated static let secondDriveFixtureBody = Data("Another checked Drive text fixture.\n".utf8)
    private nonisolated static let sharedDraftCopyBody = Data([0xEF, 0xBB, 0xBF]) + Data("A revised team café draft.\r\n".utf8)

    static func verifySharedDriveTrash(in browser: BrowserViewController, under authority: URL) async throws {
        let trashReads = GeneratedProviderBodyReads()
        let writes = GeneratedProviderBodyReads()
        let custody = authority.appendingPathComponent("shared-trash-history", isDirectory: true)
        try await Task.detached {
            try FileManager.default.createDirectory(at: custody, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }.value
        let history = GoogleDriveTrashHistory(stateDirectory: custody)
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            guard let url = request.url else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path == "/drive/v3/drives/team_fixture" {
                guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      query.contains(.init(name: "useDomainAdminAccess", value: "false")) else { throw Failure.invalid }
                return Data(#"{"id":"team_fixture","name":"Generated Team","hidden":false,"capabilities":{"canListChildren":true,"canAddChildren":true}}"#.utf8)
            }
            let saved = await writes.count > 0
            let row = #"{"id":"old_team_file","name":"Earlier File.txt","mimeType":"text/plain","size":"12","driveId":"team_fixture","parents":["team_project_fixture"],"headRevisionId":"old_revision","version":"\#(saved ? 8 : 7)","trashed":\#(!saved),"explicitlyTrashed":\#(!saved),"trashedTime":"2026-11-27T09:00:00Z","capabilities":{"canUntrash":\#(!saved)}}"#
            if url.path == "/drive/v3/files/old_team_file" {
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      query.contains(.init(name: "supportsAllDrives", value: "true")),
                      !query.contains(where: { $0.name == "alt" }) else { throw Failure.invalid }
                if request.httpMethod == "PATCH" {
                    guard limit == 4_096, let body = request.httpBody,
                          try JSONDecoder().decode([String: Bool].self, from: body) == ["trashed": false] else {
                        throw Failure.invalid
                    }
                    await writes.record()
                    return Data(#"{"id":"old_team_file","trashed":false}"#.utf8)
                }
                guard request.httpMethod == "GET", limit == 32 << 10, request.httpBody == nil else { throw Failure.invalid }
                return Data(row.utf8)
            }
            if url.path == "/drive/v3/files", let filter = query.first(where: { $0.name == "q" })?.value,
               ["trashed = true", "'team_project_fixture' in parents and trashed = true"].contains(filter) {
                guard request.httpMethod == "GET", request.httpBody == nil, limit == 128 << 10,
                      query.contains(.init(name: "driveId", value: "team_fixture")),
                      query.contains(.init(name: "corpora", value: "drive")),
                      query.contains(.init(name: "supportsAllDrives", value: "true")),
                      query.contains(.init(name: "includeItemsFromAllDrives", value: "true")) else { throw Failure.invalid }
                await trashReads.record()
                let folder = #"{"id":"old_team_folder","name":"Earlier Folder","mimeType":"application/vnd.google-apps.folder","driveId":"team_fixture","parents":["team_project_fixture"],"trashed":true,"explicitlyTrashed":false}"#
                return Data("{\"files\":[\(saved ? "" : row + ",")\(folder)]}".utf8)
            }
            if url.path == "/drive/v3/files", query.contains(where: { $0.name == "q" && $0.value?.contains("name = 'Earlier File.txt'") == true }) {
                guard request.httpMethod == "GET", request.httpBody == nil,
                      query.contains(.init(name: "q", value: "'team_project_fixture' in parents and trashed = false and name = 'Earlier File.txt'")),
                      query.contains(.init(name: "driveId", value: "team_fixture")) else { throw Failure.invalid }
                return Data(#"{"files":[]}"#.utf8)
            }
            guard !query.contains(.init(name: "alt", value: "media")), url.lastPathComponent != "export",
                  request.httpMethod == "GET" || url.path == "/token" else { throw Failure.invalid }
            return try sharedDriveResponse(request, limit)
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(root, session: session, in: browser) {
            let command = #selector(BrowserViewController.showGoogleSharedDriveTrash(_:))
            let openCatalog = #selector(BrowserViewController.openGoogleSharedDrives(_:))
            try await wait("Current Google Drive account") { browser.commandEnabled(openCatalog) }
            try require(!browser.commandEnabled(command), "My Drive offered another drive’s Trash")
            browser.openGoogleSharedDrives(nil)
            try await wait("Shared Drives list") { browser.currentGoogleDriveTab?.page?.path == ["Shared Drives"] }
            guard let tab = browser.currentGoogleDriveTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
            try require(!browser.commandEnabled(command), "The drive catalog offered Trash without a chosen drive")
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.openSelection(nil)
            try await wait("Reached the exact Shared Drive") { !tab.checking && tab.page?.path == ["Shared Drives", "Generated Team"] }
            guard let rootPage = tab.page, let folder = rootPage.items.firstIndex(where: { $0.id == "team_project_fixture" })
            else { throw Failure.invalid }
            tab.trashHistoryForVerification = history
            let rootMenu = BrowserMenus.menu(.go, target: browser)
            guard let rootTrash = BrowserMenus.commandItem(command, in: rootMenu), rootTrash.title == "Trash in This Shared Drive…"
            else { throw Failure.missingButton }
            browser.focusBrowserContent()
            try require(NSApp.sendAction(command, to: browser, from: rootTrash), "Open the drive-wide Trash report")
            try await wait("Drive-wide Trash report") { window.attachedSheet?.contentView.map { find("Done", in: $0) != nil } == true }
            guard let driveReport = window.attachedSheet?.contentView, let done = find("Done", in: driveReport)
            else { throw Failure.missingButton }
            try require(find("Review Restore…", in: driveReport) == nil, "The root offered Restore for a subfolder's file")
            done.performClick(nil)
            try await wait("Return to the exact Shared Drive") { window.attachedSheet == nil && !tab.checking }
            tab.table.selectRowIndexes(.init(integer: folder), byExtendingSelection: false)
            try require(tab.selected?.id == "team_project_fixture", "Select the exact original project folder")
            browser.openSelection(nil)
            try await wait("Enter the original project folder") { !tab.checking && tab.page?.path.last == "Team Project" }
            let go = BrowserMenus.menu(.go, target: browser)
            guard let page = tab.page, let item = BrowserMenus.commandItem(command, in: go), item.title == "Trash in This Folder…"
            else { throw Failure.missingButton }
            browser.focusBrowserContent()
            try require(browser.validateMenuItem(item) && NSApp.sendAction(command, to: browser, from: item), "Open current Shared Drive folder Trash")
            try await wait("Shared Drive Trash sheet") { window.attachedSheet?.contentView.map { find("Done", in: $0) != nil } == true }
            guard let view = window.attachedSheet?.contentView, let restore = find("Review Restore…", in: view),
                  let listing = UIVerification.viewTree(from: view).first(where: { $0 is CloudFileListingView }) as? CloudFileListingView
            else { throw Failure.missingButton }
            try require(listing.table.numberOfRows == 2 && listing.table.tableColumn(withIdentifier: .init("modified"))?.title == "Date Trashed"
                && !restore.isEnabled && find("Download…", in: view) == nil,
                "Shared Drive Trash omitted its metadata or offered Restore without a selected file")
            listing.selectSourceIndex(1)
            try require(!restore.isEnabled, "An inherited Trash entry acquired Restore")
            listing.selectSourceIndex(0)
            try require(restore.isEnabled, "The checked file in its original Shared Drive folder did not offer Restore")
            restore.performClick(nil)
            try await wait("Cancel the generated Restore confirmation") { window.attachedSheet == nil && !tab.checking }
            let cancelledWrites = await writes.count
            try require(tab.page?.id == page.id && cancelledWrites == 0, "Cancel submitted Restore or left the visible drive")

            tab.acceptsTrashChangeForVerification = true
            try require(NSApp.sendAction(command, to: browser, from: item), "Reopen the same Shared Drive Trash")
            try await wait("Reopened Shared Drive Trash") { window.attachedSheet?.contentView.map { find("Review Restore…", in: $0) != nil } == true }
            guard let second = window.attachedSheet?.contentView, let button = find("Review Restore…", in: second),
                  let rows = UIVerification.viewTree(from: second).compactMap({ $0 as? CloudFileListingView }).first else {
                throw Failure.missingButton
            }
            rows.selectSourceIndex(0)
            button.performClick(nil)
            try await wait("Verify one selected restore") {
                !tab.checking && tab.actionStatus?.contains("in its original folder.") == true
            }
            guard let updated = tab.page else { throw Failure.invalid }
            let listingRequests = await trashReads.count, submissions = await writes.count
            try require(updated.path == page.path && listingRequests == 3 && submissions == 1,
                "Restore made extra requests or changed the displayed Shared Drive")
            try require(try await session.accountTrashActivity(in: updated, history: history).isEmpty,
                "A verified Shared Drive Restore left an active record")
        }
    }

    static func verifyDriveWorkspaceHistory(in browser: BrowserViewController, checksPDFExport: Bool = false) async throws {
        let reads = GeneratedProviderBodyReads()
        let exports = GeneratedProviderBodyReads()
        let document = "/drive/v3/files/team_doc_fixture"
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            guard let url = request.url, request.httpMethod == "GET" || url.path == "/token" else { throw Failure.invalid }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard !query.contains(where: { $0.name == "alt" }), !url.path.hasSuffix("/export") else { throw Failure.invalid }
            if url.path == document + "/revisions" {
                guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      query.contains(.init(name: "pageSize", value: "24")), limit == 32 << 10,
                      query.contains(.init(name: "fields",
                        value: "nextPageToken,revisions(id,mimeType,modifiedTime,published,publishAuto,publishedOutsideDomain,lastModifyingUser(displayName))"))
                else { throw Failure.invalid }
                await reads.record()
                switch query.first(where: { $0.name == "pageToken" })?.value {
                case nil:
                    return Data(#"{"revisions":[{"id":"first_old","modifiedTime":"2026-06-01T12:00:00Z","published":false,"lastModifyingUser":{"displayName":"Bad\u202Ename","emailAddress":"omit@example.test"}}],"nextPageToken":"second"}"#.utf8)
                case "second":
                    return Data(#"{"revisions":[{"id":"second_new","modifiedTime":"2026-06-03T12:00:00Z","published":true,"publishAuto":true,"publishedOutsideDomain":true,"lastModifyingUser":{"displayName":"Example Editor"}}],"nextPageToken":"third"}"#.utf8)
                case "third":
                    return Data(#"{"revisions":[{"id":"third_middle","modifiedTime":"2026-06-02T12:00:00Z"}],"nextPageToken":"outside_preview"}"#.utf8)
                default: throw Failure.invalid
                }
            }
            if url.path == document + "/revisions/second_new" {
                guard checksPDFExport, url.host == "www.googleapis.com", request.httpMethod == "GET",
                      request.httpBody == nil, request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
                      query == [.init(name: "fields", value: "id,mimeType,modifiedTime,exportLinks")],
                      limit == 24 << 10 else { throw Failure.invalid }
                await exports.record()
                let id = await exports.count == 1 ? "team_doc_fixture" : "foreign_file"
                return Data(#"{"id":"second_new","mimeType":"application/vnd.google-apps.document","modifiedTime":"2026-06-03T12:00:00Z","exportLinks":{"application/pdf":"https://docs.google.com/feeds/download/documents/export/Export?id=\#(id)&revision=second_new&exportFormat=pdf"}}"#.utf8)
            }
            if !checksPDFExport, url.path == document, await reads.count >= 6 {
                return Data(#"{"id":"team_doc_fixture","name":"Team Guide","mimeType":"application/vnd.google-apps.document","version":"4","trashed":false,"driveId":"team_fixture","parents":["team_fixture"],"capabilities":{"canReadRevisions":true}}"#.utf8)
            }
            return try sharedDriveResponse(request, limit)
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(root, session: session, in: browser) {
            let command = #selector(BrowserViewController.openGoogleSharedDrives(_:))
            try await wait("Drive account root") { browser.commandEnabled(command) }
            browser.openGoogleSharedDrives(nil)
            try await wait("Shared Drives catalog") { browser.currentGoogleDriveTab?.page?.isSharedDriveBrowser == true }
            guard let tab = browser.currentGoogleDriveTab else { throw Failure.invalid }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            browser.openSelection(nil)
            try await wait("Open the generated team drive") { !tab.checking && tab.page?.canGoUp == true }
            guard let index = tab.page?.items.firstIndex(where: { $0.id == "team_doc_fixture" }) else { throw Failure.invalid }
            tab.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
            var alert: NSAlert?
            tab.workspaceHistoryAlertForVerification = { alert = $0 }
            let versionAction = #selector(BrowserViewController.showDriveVersions(_:))
            let initialReads = await reads.count
            try require(tab.selected?.id == "team_doc_fixture" && initialReads == 0
                && browser.commandEnabled(versionAction) && browser.statusContextButton.title == "Version History…",
                "The team's selected Google Doc did not offer explicit version history")
            browser.showDriveVersions(nil)
            try await wait("Reported Workspace version history") { !tab.checking && alert != nil }
            let text = (alert?.accessoryView as? NSScrollView)?.documentView as? NSTextView
            try require(await reads.count == 3 && alert?.messageText == "Google Workspace Version History"
                && alert?.buttons.map(\.title) == ["Done", "Export a Version as PDF…"] && alert?.informativeText.contains("part of") == true
                && text?.isEditable == false && text?.isAutomaticLinkDetectionEnabled == false
                && text?.string.components(separatedBy: "\n\n").first?.contains("Published outside organization · Automatically republishes") == true
                && text?.string.components(separatedBy: "\n\n").last?.hasSuffix("Not published") == true
                && text?.string.contains("Example Editor") == true && text?.string.contains("omit@example.test") == false
                && text?.string.contains("Bad") == false
                && browser.statusContextMetrics.stringValue == "3 versions shown · Partial history", "The bounded publishing report or footer was missing")
            if checksPDFExport {
                var chooserCount = 0
                var addresses: [URL] = []
                tab.workspacePDFChoiceForVerification = { history, view in
                    guard history.versions.first?.modifiedBy == "Example Editor", find("Open PDF in Browser", in: view) != nil else { return nil }
                    chooserCount += 1
                    return chooserCount == 1 ? nil : history.versions.first?.id
                }
                tab.workspacePDFLaunchForVerification = { addresses.append($0); return true }
                defer {
                    tab.workspacePDFChoiceForVerification = nil
                    tab.workspacePDFLaunchForVerification = nil
                    tab.workspaceHistoryAlertForVerification = nil
                }
                browser.showDriveVersions(nil)
                try await wait("Cancel the selected Workspace PDF export") { !tab.checking && chooserCount == 1 }
                try require(await exports.count == 0 && addresses.isEmpty, "Cancel must issue no revision export request")
                browser.showDriveVersions(nil)
                try await wait("Hand the exact checked version PDF to the browser") { !tab.checking && addresses.count == 1 }
                try require(addresses.first?.absoluteString
                    == "https://docs.google.com/feeds/download/documents/export/Export?id=team_doc_fixture&revision=second_new&exportFormat=pdf",
                    "Hand off only the exact checked version link")
                browser.showDriveVersions(nil)
                try await wait("Refuse a revision link for another document") {
                    !tab.checking && tab.actionStatus == GoogleDriveFailure.workspaceVersionPDFUnavailable.userMessage
                }
                try require(addresses.count == 1 && chooserCount == 3, "Do not open a different document’s link")
                try require(await exports.count == 2, "Request only the two deliberately chosen version links")
                return
            }
            alert = nil
            browser.showDriveVersions(nil)
            try await wait("Changed Workspace version history retires") {
                !tab.checking && tab.actionStatus == GoogleDriveFailure.changed.userMessage
            }
            try require(await reads.count == 6 && alert == nil && browser.statusContextMetrics.isHidden,
                "A replaced Workspace observation continued to show its history")
            tab.workspaceHistoryAlertForVerification = nil
        }
    }

    static func verifySharedDriveBrowser(in browser: BrowserViewController, root fixture: URL,
                                                 trashOnly: Bool = false, starredOnly: Bool = false,
                                                 folderTrash: Bool = false) async throws {
        let creation = SharedDriveFolderFixture(startsInTrash: !trashOnly, folderTrash: folderTrash)
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            if let result = try await creation.response(request, limit: limit) { return result }
            return try sharedDriveResponse(request, limit)
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(root, session: session, in: browser) {
            try await wait("Drive account root") { browser.currentGoogleDriveTab?.page?.showsAccountDrive == true }
            if trashOnly {
                let state = fixture.appendingPathComponent("drive-trash-history", isDirectory: true)
                try await Task.detached {
                    try FileManager().createDirectory(at: state, withIntermediateDirectories: false,
                        attributes: [.posixPermissions: 0o700])
                }.value
                try await verifyDriveTrash(in: browser, session: session, provider: creation,
                    state: state, movesFile: true, folder: folderTrash)
                return
            }
            if !starredOnly { try await verifyGoogleDriveRename(in: browser, session: session, provider: creation, root: fixture) }
            let source = browser.activeID
            if !starredOnly { try await verifyGoogleDriveRecent(in: browser, source: source) }
            let openStarred = #selector(BrowserViewController.openGoogleStarred(_:))
            try require(browser.commandEnabled(openStarred), "A connected account did not offer Starred")
            let starredMenu = BrowserMenus.menu(.go, target: browser)
            guard let starredItem = starredMenu.item(withTitle: "Starred in Google Drive"), starredItem.action == openStarred,
                  NSApp.sendAction(openStarred, to: starredItem.target, from: starredItem) else { throw Failure.invalid }
            try await wait("Starred collection listing") { browser.currentGoogleDriveTab?.page?.isStarredCollection == true }
            guard let starred = browser.currentGoogleDriveTab else { throw Failure.invalid }
            let starredTab = browser.activeID
            try require(starredTab != source && starred.table.numberOfRows == 1 && browser.activeFileView === starred.table
                && browser.statusContext.stringValue.hasSuffix(" · Starred"),
                "Starred did not open in its own read-only native Drive tab")
            starred.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let selectedStar = starred.table.contextMenuProvider?()
            try require(starred.selected?.name == "Starred Sample.txt" && selectedStar?.item(withTitle: "Open")?.isEnabled == true
                && selectedStar?.item(withTitle: "Remove Star")?.isEnabled == true && selectedStar?.item(withTitle: "Download…") == nil
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "Starred omitted Remove Star or granted other write or export actions")
            if starredOnly {
                guard let show = selectedStar?.item(withTitle: "Show in My Drive"), show.isEnabled,
                      let action = show.action, NSApp.sendAction(action, to: show.target, from: show) else {
                    throw UIVerification.Failure(message: "Starred omitted the checked My Drive location action")
                }
                try await wait("Selected file in the My Drive tab") {
                    browser.activeID != starredTab && browser.currentGoogleDriveTab?.page?.path == ["My Drive"]
                        && browser.currentGoogleDriveTab?.selected?.id == "starred_fixture"
                }
                try require(browser.tabs.contains(where: { $0.id == starredTab }) && !starred.checking,
                    "Showing a My Drive location changed the origin collection")
                browser.closeTab(id: browser.activeID)
                browser.selectTab(starredTab)
                try await wait("Starred after showing the selected location") { browser.activeID == starredTab && !starred.checking }
                starred.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            }
            browser.openSelection(nil)
            try await wait("Starred read-only snapshot") { !starred.checking && starred.selectedSnapshotForVerification != nil }
            try require(starred.selectedSnapshotForVerification?.capturedContents?.encoded == driveFixtureBody
                && starred.selectedSnapshotForVerification?.window.surface.textView.isEditable == false,
                "Starred text did not open as a checked read-only snapshot")
            browser.selectTab(source)
            try await wait("My Drive after Starred snapshot") { browser.commandEnabled(openStarred) }
            browser.openGoogleStarred(nil)
            try await wait("Return to existing Starred tab") { browser.activeID == starredTab && !starred.checking }
            starred.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            guard let remove = starred.table.contextMenuProvider?()?.item(withTitle: "Remove Star"),
                  let action = remove.action, NSApp.sendAction(action, to: remove.target, from: remove) else { throw Failure.invalid }
            try await wait("Starred removal settlement") { !starred.checking }
            let attempts = await creation.starRemovals
            try require(attempts == 1 && starred.table.numberOfRows == 0 && starred.actionStatus == "Removed from Starred in Google Drive.",
                "The Starred tab did not reconcile the selected removal exactly once (requests: \(attempts), rows: \(starred.table.numberOfRows), status: \(starred.actionStatus ?? "none"))")
            browser.closeTab(id: starredTab)
            if starredOnly { return }
            browser.selectTab(source)
            try await wait { browser.commandEnabled(#selector(BrowserViewController.openSharedDriveItems(_:))) }
            try require(browser.commandEnabled(#selector(BrowserViewController.openSharedDriveItems(_:))),
                "A connected account did not offer the Shared with Me command")
            browser.openSharedDriveItems(nil)
            try await wait { browser.currentGoogleDriveTab?.page?.isSharedWithMe == true }
            guard let tab = browser.currentGoogleDriveTab else { throw Failure.invalid }
            try require(browser.activeID != source && browser.tabs.contains(where: { $0.id == source })
                && browser.activeFileView === tab.table && tab.table.numberOfRows == 1
                && tab.table.tableColumn(withIdentifier: .init("modified"))?.title == "Date Shared"
                && browser.statusContext.stringValue.hasSuffix(" · Shared with Me")
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "Shared items did not open in their own native read-only Drive tab")
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let menu = tab.table.contextMenuProvider?()
            try require(tab.selected?.name == "Shared Sample.txt" && tab.selected?.sharedWithMeAt != nil
                && menu?.item(withTitle: "Open")?.isEnabled == true
                && menu?.item(withTitle: "Edit a Local Copy…") == nil && menu?.item(withTitle: "Only Starred Items") == nil
                && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:))),
                "Shared text lost its Open action or acquired an ordinary folder command")
            browser.openSelection(nil)
            try await wait { !tab.checking && tab.selectedSnapshotForVerification != nil }
            let snapshot = tab.selectedSnapshotForVerification
            try require(snapshot?.capturedContents?.encoded == driveFixtureBody && snapshot?.window.surface.textView.isEditable == false,
                "The selected shared text did not use the read-only native snapshot")

            let sharedItemsTab = browser.activeID
            browser.selectTab(source)
            let openCatalog = #selector(BrowserViewController.openGoogleSharedDrives(_:))
            try await wait { browser.commandEnabled(openCatalog) }
            let go = BrowserMenus.menu(.go, target: browser)
            guard let item = go.item(withTitle: "Shared Drives in Google Drive"), item.action == openCatalog else {
                throw UIVerification.Failure(message: "The native Go menu omitted the Shared Drives catalog")
            }
            try require(NSApp.sendAction(openCatalog, to: item.target, from: item), "The native Go item did not dispatch")
            try await wait { browser.currentGoogleDriveTab?.page?.isSharedDriveBrowser == true }
            guard let catalog = browser.currentGoogleDriveTab else { throw Failure.invalid }
            try require(browser.activeID != source && browser.activeID != sharedItemsTab && browser.activeFileView === catalog.table
                && catalog.table.numberOfRows == 1 && browser.statusContext.stringValue.hasSuffix(" · Shared Drives"),
                "Shared Drives should have a separate native table and read-only footer")
            try require(catalog.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items") == nil,
                "The Shared Drives catalog offered a folder filter")
            catalog.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            try require(catalog.table.contextMenuProvider?()?.item(withTitle: "Open Folder")?.isEnabled == true
                && !browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.copyPath(_:)))
                && !browser.commandEnabled(#selector(BrowserViewController.chooseFolderSearch(_:))),
                "A browseable Shared Drive could not be opened")
            let catalogTab = browser.activeID, catalogPage = catalog.page?.id
            try require(browser.commandEnabled(#selector(BrowserViewController.openDriveFolderInNewTab(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Open Folder in New Tab")?.isEnabled == true,
                "Shared Drive was missing its native New Tab action")
            browser.openDriveFolderInNewTab(nil)
            try await wait { browser.activeID != catalogTab && browser.currentGoogleDriveTab?.page?.canGoUp == true && !catalog.checking }
            let separateID = browser.activeID
            guard let separate = browser.currentGoogleDriveTab else { throw Failure.invalid }
            try require(separate.root.browserID != catalog.root.browserID && separate.page?.path == ["Shared Drives", "Generated Team"]
                && catalog.page?.id == catalogPage && catalog.selected?.id == "team_fixture"
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "The separate Shared Drive tab displaced its original view or offered writes")
            browser.goUp(nil)
            try await wait { separate.page?.path == ["Shared Drives"] && !separate.checking }
            browser.closeTab(id: separateID)
            try await wait { browser.activeID == catalogTab && catalog.selected?.id == "team_fixture" && !catalog.checking }
            browser.openSelection(nil)
            try await wait { catalog.page?.path == ["Shared Drives", "Generated Team"] }
            try require(catalog.table.numberOfRows == 4 && browser.statusContext.stringValue.hasSuffix(" · Generated Team"),
                "The Shared Drive did not show its own checked file metadata and current scope")
            try require(browser.commandEnabled(#selector(BrowserViewController.chooseFolderSearch(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Find by Name…")?.isEnabled == true,
                "The Shared Drive folder did not expose its name search")
            guard let starFilter = catalog.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items"),
                  let toggleStar = starFilter.action, NSApp.sendAction(toggleStar, to: starFilter.target, from: starFilter) else {
                throw Failure.invalid
            }
            try await wait("Only show starred items in the current Shared Drive folder") {
                !catalog.checking && catalog.page?.starredOnly == true
            }
            try require(catalog.page?.items.map(\.id) == ["team_note_fixture"]
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items")?.state == .on
                && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "The Shared Drive filter lost its exact item or offered a write")
            guard let onlyStars = catalog.table.contextMenuProvider?()?.item(withTitle: "Only Starred Items"),
                  NSApp.sendAction(toggleStar, to: onlyStars.target, from: onlyStars) else { throw Failure.invalid }
            try await wait("Clear Shared Drive stars") { !catalog.checking && catalog.page?.starredOnly == false && catalog.table.numberOfRows == 4 }
            catalog.chooseNamePrefixForVerification = { "Team G" }
            browser.chooseFolderSearch(nil)
            try await wait { !catalog.checking && catalog.page?.namePrefix == "Team G" }
            catalog.chooseNamePrefixForVerification = nil
            try require(catalog.page?.items.map(\.id) == ["team_doc_fixture"]
                && browser.statusContext.stringValue.hasSuffix(" · Generated Team · Name Search")
                && browser.statusContextButton.title == "Clear Search" && !browser.statusContextButton.isHidden,
                "The Shared Drive search lost its scoped rows or footer")
            guard let clear = catalog.table.contextMenuProvider?()?.item(withTitle: "Clear Name Search"), let action = clear.action,
                  NSApp.sendAction(action, to: clear.target, from: clear) else { throw Failure.invalid }
            try await wait { !catalog.checking && catalog.page?.namePrefix == nil && catalog.table.numberOfRows == 4 }
            catalog.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let held: [Selector] = [#selector(BrowserViewController.createFolder(_:)), #selector(BrowserViewController.uploadDriveFiles(_:))]
            guard let readOnlyPage = catalog.page, let ownerWindow = browser.view.window else { throw Failure.invalid }
            let readOnlyDraft = await catalog.draftOrigin(on: readOnlyPage)
            try require(catalog.selected?.name == "Team Sample.txt" && held.allSatisfy { !browser.commandEnabled($0) }
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Download…")?.isEnabled == true
                && browser.commandEnabled(#selector(BrowserViewController.downloadDriveSelection(_:)))
                && catalog.copyReviewPage?.id == readOnlyPage.id && readOnlyDraft == nil
                && catalog.draftDestination(in: ownerWindow, isConnected: { true }) == nil,
                "The read-only folder should allow Download and Activity review without granting a draft destination")
            do {
                let rename = #selector(BrowserViewController.renameSelection(_:))
                catalog.renameHistoryForVerification = .init(stateDirectory: fixture.appendingPathComponent("drive-rename-state"))
                defer { catalog.renameHistoryForVerification = nil; browser.renderGoogleDriveStatus() }
                browser.renderGoogleDriveStatus()
                try require(browser.commandEnabled(rename) && browser.statusContext.stringValue.hasSuffix(" · Generated Team")
                    && catalog.table.contextMenuProvider?()?.item(withTitle: "Rename…")?.isEnabled == true,
                    "Shared Drive Rename did not follow the selected file's permission")
                let previousWrites = await creation.renameWrites
                browser.renameSelection(nil)
                try await wait("Cancel the Shared Drive name review") { !catalog.checking }
                let unchangedWrites = await creation.renameWrites
                try require(unchangedWrites == previousWrites && catalog.selected?.id == "team_note_fixture" && catalog.actionStatus == nil,
                    "Cancelling Shared Drive Rename sent a write or changed selection")
            }
            let linkMenu = catalog.table.contextMenuProvider?()
            try require(linkMenu?.item(withTitle: "Open in Browser")?.isEnabled == true
                && linkMenu?.item(withTitle: "Copy Drive Link")?.isEnabled == true
                && browser.commandEnabled(#selector(BrowserViewController.copyPath(_:))),
                "Shared Drive link commands were missing from the selected file")
            do {
                let board = NSPasteboard.withUniqueName()
                let priorBoard = browser.transferPasteboard, priorWriter = browser.clipboardWriter
                browser.transferPasteboard = board
                browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: board) }
                defer {
                    browser.clipboardWriter = priorWriter
                    browser.transferPasteboard = priorBoard
                    board.releaseGlobally()
                }
                browser.copyPath(nil)
                try await wait { !catalog.checking && catalog.actionStatus == "Copied the Google Drive link." }
                try require(board.string(forType: .string) == "https://drive.google.com/file/d/team_note_fixture/view",
                    "Shared Drive copied a link outside the selected file")
            }
            try require(browser.commandEnabled(#selector(BrowserViewController.showProperties(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Properties…")?.isEnabled == true,
                "Shared Drive file properties were missing from their native routes")
            browser.showProperties(nil)
            try await wait { !catalog.checking && browser.listedItemPropertiesController?.window != nil }
            guard let properties = browser.listedItemPropertiesController, case .drive(let selected) = properties.selection else {
                throw Failure.invalid
            }
            try require(selected.sharedDriveName == "Generated Team" && selected.item.name == "Team Sample.txt"
                && selected.item.byteCount == driveFixtureBody.count && selected.createdAt != nil && selected.ownedByAccount == nil
                && selected.canAddChildren == nil && !selected.item.canDownloadFile,
                "Shared Drive Properties lost the checked item or granted a file action")
            properties.close()
            let sharedMenu = catalog.table.contextMenuProvider?()
            try require(sharedMenu?.item(withTitle: "Open Snapshot")?.isEnabled == true && sharedMenu?.item(withTitle: "Edit a Local Copy…") == nil
                && browser.commandEnabled(#selector(BrowserViewController.openSelection(_:))),
                "Shared Drive text was missing its read-only command or offered editing")
            browser.openSelection(nil)
            try await wait { !catalog.checking && catalog.selectedSnapshotForVerification?.capturedContents != nil }
            guard let opened = catalog.selectedSnapshotForVerification else { throw Failure.invalid }
            try require(opened.capturedContents?.encoded == driveFixtureBody && !opened.window.surface.textView.isEditable,
                "Shared Drive text did not use the checked read-only native editor surface")
            let versions = #selector(BrowserViewController.showDriveVersions(_:))
            try require(browser.commandEnabled(versions)
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Version History…")?.isEnabled == true,
                "A Shared Drive member with revision access could not open Version History")
            catalog.chooseVersionForVerification = { report, _ in
                report.canCompareCurrentText ? report.versions.first(where: \.canViewText).map { .compare($0.id) } : nil
            }
            browser.showDriveVersions(nil)
            try await wait { !catalog.checking && catalog.versionComparisonForVerification?.planForVerification != nil }
            catalog.chooseVersionForVerification = nil
            guard let comparison = catalog.versionComparisonForVerification, let plan = comparison.planForVerification else {
                throw Failure.invalid
            }
            try require(plan.before.encoded == driveFixtureHistoryBody && plan.current.encoded == driveFixtureBody
                && !plan.changes.isEmpty && !comparison.beforeSurface.textView.isEditable && !comparison.currentSurface.textView.isEditable,
                "Shared Drive history did not keep the two checked versions distinct and read-only")
            guard let guide = catalog.page?.items.firstIndex(where: { $0.id == "team_doc_fixture" }) else { throw Failure.invalid }
            catalog.table.selectRowIndexes(.init(integer: guide), byExtendingSelection: false)
            let guideMenu = catalog.table.contextMenuProvider?()
            try require(guideMenu?.item(withTitle: "Open Snapshot")?.isEnabled == true
                && guideMenu?.item(withTitle: "Preview PDF")?.isEnabled == true
                && guideMenu?.item(withTitle: "Export PDF Copy…")?.isEnabled == true
                && guideMenu?.item(withTitle: "Edit a Local Copy…") == nil
                && !browser.commandEnabled(#selector(BrowserViewController.downloadDriveSelection(_:))),
                "The shared Google Doc did not offer its read-only snapshot and PDF choices")
            browser.openSelection(nil)
            try await wait {
                guard let snapshot = catalog.selectedSnapshotForVerification else { return false }
                return !catalog.checking && snapshot.window.surface.presentedGeneration == snapshot.window.surface.generation
            }
            guard let document = catalog.selectedSnapshotForVerification else { throw Failure.invalid }
            try require(document.capturedContents?.encoded == sharedWorkspaceFixture && !document.window.surface.textView.isEditable
                && document.window.surface.textView.indentationLanguage == .markdown,
                "The shared Google Doc did not open its checked, read-only Markdown representation")
            try await verifySharedDriveDownloadGroup(in: browser, tab: catalog, root: fixture)
            try await verifySharedDriveDownloadDrop(in: browser, tab: catalog, root: fixture)
            try await verifySharedDriveDownloadDrop(in: browser, tab: catalog, root: fixture, group: true)
            try await verifySharedDrivePaneComparisons(in: browser, tab: catalog, account: account, root: fixture)
            guard let team = catalog.page else { throw Failure.invalid }
            let tree = try await session.findNamesInFolderTree(startingWith: "Nested", in: team)
            guard let match = tree.matches.first, tree.matches.count == 1, tree.foldersChecked == 2,
                  match.containingFolder == ["Team Project"], catalog.revealNameMatchForVerification(match) else {
                throw UIVerification.Failure(message: "Shared Drive tree search did not find the checked descendant")
            }
            try await wait("Reveal the Shared Drive search match") { !catalog.checking && catalog.selected?.id == "team_nested_note_fixture" }
            try require(catalog.page?.path == team.path + ["Team Project"] && catalog.page?.canAddChildren == false,
                "Shared Drive search did not reveal the selected match in its own folder")
            if catalog.page?.namePrefix != nil {
                guard let clear = catalog.table.contextMenuProvider?()?.item(withTitle: "Clear Name Search"), let action = clear.action,
                      NSApp.sendAction(action, to: clear.target, from: clear) else { throw Failure.invalid }
                try await wait("Clear the Shared Drive folder's name search") { !catalog.checking && catalog.page?.namePrefix == nil }
            }
            let historyDirectory = fixture.appendingPathComponent("shared-drive-folder-history", isDirectory: true)
            try await Task.detached {
                try FileManager().createDirectory(at: historyDirectory, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }.value
            let history = GoogleDriveCopyHistory(stateDirectory: historyDirectory)
            catalog.reviewHistoryForVerification = history
            defer { catalog.reviewHistoryForVerification = nil }
            try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "New Folder…")?.isEnabled == true
                && !browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Upload Files…") == nil
                && browser.statusContext.stringValue.hasSuffix(" · Generated Team"),
                "An eligible Shared Drive folder did not expose the exact native creation capability")
            try require(catalog.createFolderForVerification(named: "Generated Folder", history: history),
                "Could not start the checked Shared Drive creation")
            try await wait("Select the verified Shared Drive folder") { !catalog.checking && catalog.selected?.id == "created_team_fixture" }
            let posts = await creation.posts
            try require(posts == 1 && catalog.selected?.name == "Generated Folder"
                && catalog.actionStatus?.contains("Generated Folder") == true,
                "One verified Shared Drive folder did not appear selected with its result")
            try require(try await history.pendingCopies().isEmpty, "A confirmed folder left an active local receipt")
            try require(catalog.createFolderForVerification(named: "Unconfirmed Folder", history: history),
                "Could not start the generated folder with an unconfirmed response")
            try await wait("Retain the local Shared Drive activity") { !catalog.checking && catalog.hasPendingPublicationReview }
            let broken = fixture.appendingPathComponent("unavailable-rename-records", isDirectory: true)
            try await Task.detached {
                try FileManager().createDirectory(at: broken, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try Data().write(to: broken.appendingPathComponent("google-drive-rename-records"), options: .withoutOverwriting)
            }.value
            var presentation: (titles: [String], notice: String?)?
            catalog.renameHistoryForVerification = .init(stateDirectory: broken)
            catalog.observeActivityReviewForVerification = { presentation = ($0, $1) }
            browser.reviewDriveActivity(nil)
            try await wait("Keep folder activity visible through a rename-store failure") { !catalog.checking && presentation != nil }
            try require(presentation?.titles.contains("Unconfirmed Folder · Folder") == true
                && presentation?.notice == "Couldn’t read local rename records." && catalog.hasPendingPublicationReview,
                "An unavailable rename store hid an existing folder receipt or lost its own availability message")
            catalog.observeActivityReviewForVerification = nil
            catalog.renameHistoryForVerification = nil
            browser.goUp(nil)
            try await wait { !catalog.checking && catalog.page?.path == team.path }
            browser.goUp(nil)
            try await wait("Restore Shared Drive activity in the catalog") {
                catalog.page?.path == ["Shared Drives"] && !catalog.checking && catalog.hasPendingPublicationReview
            }
            catalog.table.deselectAll(nil)
            guard let review = catalog.table.contextMenuProvider?()?.item(withTitle: "Review Drive Activity…"),
                  let action = review.action, review.isEnabled, browser.statusContextButton.title == "Review…",
                  NSApp.sendAction(action, to: review.target, from: review) else {
                throw UIVerification.Failure(message: "The Shared Drives catalog did not expose account-local activity")
            }
            try await wait { !catalog.checking && catalog.hasPendingPublicationReview }
            let finalPosts = await creation.posts
            let remainingRecords = try await history.pendingCopies()
            try require(finalPosts == 2 && remainingRecords.count == 1,
                "Reviewing account activity sent another creation request or lost the pending record")
            try require(browser.tabs.contains { $0.id == source } && browser.tabs.contains { $0.id == sharedItemsTab },
                "Browsing Shared Drives displaced another account view")

            await creation.enableRootUpload()
            guard let drive = catalog.page?.items.firstIndex(where: { $0.id == "team_fixture" }) else { throw Failure.invalid }
            catalog.table.selectRowIndexes(.init(integer: drive), byExtendingSelection: false)
            browser.openSelection(nil)
            try await wait("Open the writable Shared Drive root") { !catalog.checking && catalog.page?.canUploadFileToSharedDrive == true }
            guard let copySource = catalog.page?.items.firstIndex(where: { $0.id == "team_note_fixture" }) else { throw Failure.invalid }
            catalog.table.selectRowIndexes(.init(integer: copySource), byExtendingSelection: false)
            let copyMenu = catalog.table.contextMenuProvider?()
            try require(browser.commandEnabled(#selector(BrowserViewController.duplicateSelection(_:)))
                && copyMenu?.item(withTitle: "Duplicate…")?.isEnabled == true
                && copyMenu?.item(withTitle: "Copy to Other Drive Pane…") == nil,
                "Shared Drive Duplicate needs the same-folder File and context commands")
            try await verifySharedDrivePaneCopyAdmission(in: browser, tab: catalog, fixture: fixture)
            catalog.table.deselectAll(nil)
            let upload = #selector(BrowserViewController.uploadDriveFiles(_:))
            let uploadFolder = #selector(BrowserViewController.uploadDriveFolder(_:))
            let newText = #selector(BrowserViewController.createTextFile(_:))
            let fileMenu = BrowserMenus.menu(.file, target: browser)
            let contextMenu = catalog.table.contextMenuProvider?()
            try require(browser.commandEnabled(upload)
                && BrowserMenus.commandItem(upload, in: fileMenu)?.title == "Upload Files to Shared Drive…"
                && contextMenu?.item(withTitle: "Upload Files…")?.isEnabled == true,
                "The Shared Drive root did not offer Upload Files")
            try require(browser.commandEnabled(uploadFolder)
                && BrowserMenus.commandItem(uploadFolder, in: fileMenu)?.title == "Upload Folder to Shared Drive…"
                && contextMenu?.item(withTitle: "Upload Folder…")?.isEnabled == true,
                "The Shared Drive root did not offer Upload Folder")
            try require(browser.commandEnabled(newText)
                && contextMenu?.item(withTitle: "New File…")?.isEnabled == true,
                "The Shared Drive root did not offer New File")
            try require(browser.statusContext.stringValue.components(separatedBy: " · ").contains("Generated Team"),
                "The writable Shared Drive root lost its context in the footer")
            let uploadURL = fixture.appendingPathComponent("Generated Shared Data.bin")
            let dropURL = fixture.appendingPathComponent("Dropped Shared Data.bin")
            let groupURLs = ["Generated Batch A.bin", "Generated Batch B.bin"].map { fixture.appendingPathComponent($0) }
            try await Task.detached {
                for url in [uploadURL, dropURL] + groupURLs {
                    try secondDriveFixtureBody.write(to: url, options: .withoutOverwriting)
                }
            }.value
            let board = NSPasteboard.withUniqueName(), dragBoard = NSPasteboard.withUniqueName()
            let priorBoard = browser.transferPasteboard
            browser.transferPasteboard = board
            defer {
                catalog.uploadNameForVerification = nil
                catalog.newItemNameForVerification = nil
                browser.transferPasteboard = priorBoard
                board.releaseGlobally()
                dragBoard.releaseGlobally()
            }
            board.clearContents()
            let excess = [uploadURL, dropURL] + groupURLs + [fixture.appendingPathComponent("Overflow.bin")]
            try require(board.writeObjects(excess.map { $0 as NSURL }), "Could not offer an excess of local URLs")
            browser.pasteFileURLs(nil)
            let beforePublication = await creation.uploads
            try require(!catalog.checking && beforePublication == 0
                && catalog.actionStatus == "Copy up to four different local files to upload here.",
                "Shared Drive Paste should refuse more than four files before submission")
            board.clearContents()
            try require(board.writeObjects([uploadURL as NSURL]), "Could not offer the generated local clipboard file")
            catalog.uploadNameForVerification = uploadURL.lastPathComponent
            try require(browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:)))
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Paste Local Files…")?.isEnabled == true,
                "Shared Drive offered no checked native Paste command")
            browser.pasteFileURLs(nil)
            try await wait("Reveal the pasted upload") { !catalog.checking && catalog.selected?.id == "uploaded_team_fixture" }

            catalog.uploadNameForVerification = dropURL.lastPathComponent
            dragBoard.clearContents()
            try require(dragBoard.writeObjects([dropURL as NSURL]), "Could not offer the generated local drop URL")
            let move = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 900, allowed: .move)
            let copy = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 901, allowed: .copy)
            try require(catalog.tableView(catalog.table, validateDrop: move, proposedRow: -1, proposedDropOperation: .on).isEmpty
                && catalog.tableView(catalog.table, validateDrop: copy, proposedRow: -1, proposedDropOperation: .on) == .copy
                && catalog.tableView(catalog.table, acceptDrop: copy, row: -1, dropOperation: .on),
                "The Shared Drive accepted a Move or refused the checked Copy drop")
            try await wait("Reveal the dropped upload") { !catalog.checking && catalog.selected?.id == "dropped_team_fixture" }
            try require(!catalog.tableView(catalog.table, acceptDrop: copy, row: -1, dropOperation: .on),
                "A completed Shared Drive drop could replay")
            let uploads = await creation.uploads
            let recordsAfterUpload = try await history.pendingCopies()
            try require(uploads == 2 && catalog.actionStatus == "Verified Dropped Shared Data.bin in Google Drive."
                && recordsAfterUpload.map(\.id) == remainingRecords.map(\.id), "Paste and Drop did not verify once or changed another activity record")

            catalog.newItemNameForVerification = "Generated Team Text.txt"
            guard let command = BrowserMenus.commandItem(newText, in: fileMenu),
                  browser.validateMenuItem(command),
                  catalog.table.contextMenuProvider?()?.item(withTitle: "New File…")?.isEnabled == true,
                  NSApp.sendAction(newText, to: browser, from: command)
            else { throw UIVerification.Failure(message: "Shared Drive root omitted the native New Text File command") }
            try await wait("Reveal the verified empty Shared Drive file") { !catalog.checking && catalog.selected?.id == "text_team_fixture" }
            let afterText = await creation.uploads
            let afterTextRecords = try await history.pendingCopies()
            try require(afterText == 3 && catalog.actionStatus == "Verified Generated Team Text.txt in Google Drive."
                && afterTextRecords.map(\.id) == remainingRecords.map(\.id),
                "The Shared Drive text file did not verify once or changed another activity record")

            guard let project = catalog.page?.items.firstIndex(where: { $0.id == "team_project_fixture" }) else { throw Failure.invalid }
            catalog.table.selectRowIndexes(.init(integer: project), byExtendingSelection: false)
            browser.openSelection(nil)
            try await wait("Open the writable Shared Drive subfolder") {
                !catalog.checking && catalog.page?.path.last == "Team Project" && catalog.page?.canUploadFileToSharedDrive == true
            }
            catalog.table.deselectAll(nil)
            try require(browser.commandEnabled(upload) && browser.commandEnabled(newText)
                && catalog.table.contextMenuProvider?()?.item(withTitle: "Paste Local Files…")?.isEnabled == true
                && browser.statusContext.stringValue.components(separatedBy: " · ").contains("Generated Team"),
                "The checked subfolder did not receive the same native controls")
            catalog.uploadNameForVerification = "Nested Team Data.bin"
            browser.pasteFileURLs(nil)
            try await wait("Reveal the upload in the original subfolder") { !catalog.checking && catalog.selected?.id == "nested_upload_fixture" }

            catalog.newItemNameForVerification = "Nested Team Text.txt"
            let nestedMenu = BrowserMenus.menu(.file, target: browser)
            guard let nestedCommand = BrowserMenus.commandItem(newText, in: nestedMenu), browser.validateMenuItem(nestedCommand),
                  NSApp.sendAction(newText, to: browser, from: nestedCommand) else { throw Failure.invalid }
            try await wait("Reveal the empty text file in the original subfolder") {
                !catalog.checking && catalog.selected?.id == "nested_text_fixture"
            }
            try require(await creation.uploads == 5 && catalog.page?.path.last == "Team Project"
                && catalog.actionStatus == "Verified Nested Team Text.txt in Google Drive.",
                "Subfolder operations did not verify once at the checked destination")
            try require(try await history.pendingCopies().map(\.id) == remainingRecords.map(\.id),
                "Subfolder publication changed an unrelated pending receipt")

            let group = fixture.appendingPathComponent("Dropped Team Folder", isDirectory: true)
            try await Task.detached {
                try FileManager().createDirectory(at: group, withIntermediateDirectories: false)
                try secondDriveFixtureBody.write(to: group.appendingPathComponent("Uploaded Child.bin"), options: .withoutOverwriting)
            }.value
            catalog.uploadNameForVerification = group.lastPathComponent
            dragBoard.clearContents()
            try require(dragBoard.writeObjects([group as NSURL]), "Could not offer the generated folder")
            let folderDrop = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 902, allowed: .copy)
            try require(catalog.tableView(catalog.table, validateDrop: folderDrop, proposedRow: -1, proposedDropOperation: .on) == .copy
                && catalog.tableView(catalog.table, acceptDrop: folderDrop, row: -1, dropOperation: .on),
                "The checked Shared Drive pane refused a local flat-folder drop")
            try await wait("Reveal the uploaded folder in the checked Shared Drive location") {
                !catalog.checking && catalog.selected?.id == "group_team_fixture"
            }
            try require(await creation.uploads == 6 && catalog.actionStatus == "Verified 1 of 1 files in Dropped Team Folder."
                && !catalog.tableView(catalog.table, acceptDrop: folderDrop, row: -1, dropOperation: .on),
                "The native drop did not verify one child or accepted a replay")
            do {
                catalog.renameHistoryForVerification = .init(stateDirectory: historyDirectory)
                defer { catalog.renameHistoryForVerification = nil; catalog.renameNameForVerification = nil }
                let rename = #selector(BrowserViewController.renameSelection(_:))
                let menu = BrowserMenus.menu(.file, target: browser)
                guard let command = BrowserMenus.commandItem(rename, in: menu), browser.validateMenuItem(command),
                      catalog.table.contextMenuProvider?()?.item(withTitle: "Rename…")?.isEnabled == true,
                      NSApp.sendAction(rename, to: browser, from: command) else {
                    throw UIVerification.Failure(message: "The checked folder has no native Rename command")
                }
                try await wait("Cancel the reviewed folder name") { !catalog.checking }
                try require(await creation.folderRenames == 0, "Cancelling a folder rename sent a provider update")
                catalog.renameNameForVerification = "Reviewed Team Folder"
                try require(NSApp.sendAction(rename, to: browser, from: command), "The File menu did not enter the folder rename")
                try await wait("Finish the reviewed folder rename") { !catalog.checking }
                let renamedFolders = await creation.folderRenames
                try require(renamedFolders == 1 && catalog.selected?.id == "group_team_fixture" && catalog.selected?.name == "Reviewed Team Folder",
                    "The native Rename did not verify and reveal the same folder ID. \(catalog.actionStatus ?? "No status.")")
            }
            browser.openSelection(nil)
            try await wait("Open the checked uploaded Shared Drive folder") {
                !catalog.checking && catalog.page?.path.last == "Reviewed Team Folder"
                    && catalog.page?.items.map(\.id) == ["group_child_fixture"]
            }
            try require(try await history.pendingCopies().map(\.id) == remainingRecords.map(\.id),
                "Uploading a folder changed an unrelated pending receipt")

            browser.goUp(nil)
            try await wait { !catalog.checking && catalog.page?.path.last == "Team Project" }
            browser.goUp(nil)
            try await wait { !catalog.checking && catalog.page?.path.last == "Generated Team" }
            guard let rootPage = catalog.page, let host = browser.view.window,
                  let original = rootPage.items.first(where: { $0.id == "team_note_fixture" }),
                  let origin = await catalog.draftOrigin(on: rootPage, original: original),
                  case .sharedDrive(let destination) = origin.destination,
                  var target = catalog.draftDestination(in: host, matching: destination, isConnected: { true }) else {
                throw UIVerification.Failure(message: "The checked Shared Drive draft has no native destination")
            }
            try require(origin.originalComparison()?.isAvailable() == true,
                "The local Shared Drive draft lost its checked read-only original")
            target.nameReviewForVerification = ("Published Team Draft.txt", history)
            let draft = try TextDocumentValue.original(sharedDraftCopyBody)
            guard let publication = try await GoogleDriveNewItems.publishDraft(draft, suggestedName: "Published Team Draft.txt",
                to: target, history: history), case .created("draft_team_fixture", _, false) = publication else {
                throw UIVerification.Failure(message: "The native Shared Drive draft did not publish a verified new file")
            }
            catalog.presentEditorPublication(publication, in: destination)
            try await wait("Reveal the shared draft copy") { !catalog.checking && catalog.selected?.id == "draft_team_fixture" }
            let afterDraftRecords = try await history.pendingCopies().map(\.id)
            try require(await creation.uploads == 7 && catalog.page?.items.contains(where: { $0.id == original.id }) == true
                && afterDraftRecords == remainingRecords.map(\.id),
                "Publishing a draft reused the original ID or changed unrelated activity")
            dragBoard.clearContents()
            try require(dragBoard.writeObjects(groupURLs.map { $0 as NSURL }), "Could not offer two local generated files")
            let batchDrop = FixtureDraggingInfo(board: dragBoard, source: nil, sequence: 903, allowed: .copy)
            try require(catalog.tableView(catalog.table, validateDrop: batchDrop, proposedRow: -1, proposedDropOperation: .on) == .copy
                && catalog.tableView(catalog.table, acceptDrop: batchDrop, row: -1, dropOperation: .on),
                "The native Shared Drive pane refused a bounded Copy drop")
            try await wait("Reveal both checked Shared Drive batch uploads") {
                !catalog.checking && catalog.table.selectedRowIndexes.count == 2
                    && catalog.actionStatus == "2 files verified in Google Drive."
            }
            try require(await creation.uploads == 9
                && !catalog.tableView(catalog.table, acceptDrop: batchDrop, row: -1, dropOperation: .on),
                "The checked batch submitted twice or could replay the same drop")
            try require(try await history.pendingCopies().map(\.id) == remainingRecords.map(\.id),
                "The two-file upload changed unrelated receipt history")
            browser.goUp(nil)
            try await wait { !catalog.checking && catalog.page?.browserPath.count == 1 }
            try require(!target.isCurrent() && catalog.draftDestination(in: host, matching: destination, isConnected: { true }) == nil,
                "Leaving the bound Shared Drive folder kept the editor's write target active")

            browser.selectTab(source)
            try await verifyDriveTrash(in: browser, session: session, provider: creation,
                state: historyDirectory, movesFile: false)
        }
    }

    static func verifyDrivePaneMove(in browser: BrowserViewController, root: URL) async throws {
        let fixture = DrivePaneMoveFixture()
        let session = GoogleDriveSession(generatedTransport: { request, limit in try await fixture.send(request, limit: limit) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let start = try await session.beginBrowser(from: account)
        let state = root.appendingPathComponent("drive-move-history", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }.value
        let history = GoogleDriveMoveHistory(stateDirectory: state)
        let localTab = browser.activeID
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(start, session: session, in: browser) {
            try await wait("Load the current My Drive pane") { browser.currentGoogleDriveTab?.page?.showsAccountDrive == true }
            let retainedTab = browser.activeID, tabCount = browser.tabs.count
            browser.selectTab(localTab)
            try require(!browser.isGoogleDriveLocation, "The Go command check needs the local browser pane")
            browser.openGoogleDrive(nil)
            try await wait("Return to the existing connected Drive tab from Go") {
                browser.activeID == retainedTab && browser.currentGoogleDriveTab?.checking == false
            }
            try require(browser.tabs.count == tabCount, "Go made a duplicate connected Drive tab")
            guard let origin = browser.currentGoogleDriveTab, let initial = origin.page, let workspace = browser.workspace else {
                throw Failure.invalid
            }
            guard let checkStorage = origin.table.contextMenuProvider?()?.item(withTitle: "Check Storage"),
                  checkStorage.isEnabled, let checkAction = checkStorage.action else { throw Failure.missingButton }
            try require(browser.statusContextButton.title == "Check Storage" && origin.checkedAccountStorageText == nil
                && !browser.statusContextButton.isHidden, "The current My Drive page did not expose a manual storage check")
            try require(NSApp.sendAction(checkAction, to: checkStorage.target, from: checkStorage), "The storage menu did not dispatch its action")
            try await wait("Show the checked account usage alongside the native folder") {
                !origin.checking && origin.checkedAccountStorageText != nil
            }
            let expectedStorage = "\(FileSizeText.unsigned(2_097_152)) of \(FileSizeText.unsigned(1_073_741_824)) used"
            try require(origin.page?.id == initial.id && origin.checkedAccountStorageText == expectedStorage
                && browser.statusStorage.usage == .init(used: 2_097_152, limit: 1_073_741_824)
                && browser.statusContext.stringValue.contains("Connected as Generated Account")
                && browser.statusContextButton.title == "Check Storage",
                "The checked measurement replaced the folder or lost the contextual action")
            let storageDetails = browser.connectionIndicator.displayedDetailsForVerification
            try require(storageDetails.contains("In Drive · " + FileSizeText.unsigned(1_048_576))
                && storageDetails.contains("In Drive Trash · " + FileSizeText.unsigned(524_288)),
                "Google Drive and Trash figures did not remain separate in connection details")
            try require(await fixture.storageChecks == 1, "The manual action made more than one storage request")
            let originalTab = browser.activeID
            guard let shortcutRow = initial.items.firstIndex(where: { $0.id == "folder_shortcut_fixture" }) else {
                throw Failure.invalid
            }
            origin.table.selectRowIndexes(.init(integer: shortcutRow), byExtendingSelection: false)
            guard let shortcut = origin.table.contextMenuProvider?()?.item(withTitle: "Open Shortcut Target in New Tab"),
                  let follow = shortcut.action, shortcut.isEnabled, origin.canOpenSelection,
                  NSApp.sendAction(follow, to: shortcut.target, from: shortcut) else { throw Failure.missingButton }
            try await wait("Open the checked My Drive shortcut in a separate native tab") {
                browser.activeID != originalTab && browser.currentGoogleDriveTab?.page?.path == ["My Drive", "Receiving Folder"]
            }
            try require(await fixture.shortcutReads == 2 && browser.currentGoogleDriveTab?.checkedAccountStorageText == nil,
                "The shortcut skipped a target check or borrowed a manual storage result from another tab")
            browser.closeTab(id: browser.activeID)
            try await wait("Return to the retained shortcut source tab") {
                browser.activeID == originalTab && browser.currentGoogleDriveTab === origin && !origin.checking
            }
            guard let source = origin.page else { throw Failure.invalid }
            try require(await fixture.storageChecks == 1 && origin.checkedAccountStorageText == expectedStorage,
                "Returning to the same account tab lost or repeated its storage check")
            let target = try await session.openChildInSeparateBrowser(id: "move_destination_fixture", from: source)
            workspace.activate(browser, focus: false)
            try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source"))),
                "The generated Drive move needs two native panes")
            let peer = workspace.activeBrowser
            peer.permitsBackgroundVerification = true
            let tabBefore = peer.activeID
            defer {
                workspace.activate(peer, focus: false)
                _ = workspace.closeActivePane()
                if browser.tabs.contains(where: { $0.id == tabBefore }) { browser.closeTab(id: tabBefore) }
                workspace.activate(browser, focus: false)
            }
            try await wait { !peer.isLoading && peer.orderingTask == nil }
            try require(ApplicationGoogleDrive.shared.installDriveFolderTab(target, relatedTo: origin, from: browser, in: peer),
                "The exact receiving Google Drive folder did not open in its pane")
            try await wait("Load the checked receiving folder") { peer.currentGoogleDriveTab?.page?.path.last == "Receiving Folder" }
            guard let receiver = peer.currentGoogleDriveTab,
                  let row = origin.page?.items.firstIndex(where: { $0.id == "move_file_fixture" }) else { throw Failure.invalid }
            origin.moveHistoryForVerification = history
            receiver.moveHistoryForVerification = history
            origin.reviewHistoryForVerification = .init(stateDirectory: state)
            receiver.reviewHistoryForVerification = .init(stateDirectory: state)
            workspace.activate(browser, focus: false)
            origin.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
            let action = #selector(BrowserViewController.moveToOtherPane(_:))
            let menu = BrowserMenus.menu(.file, target: browser)
            guard let item = BrowserMenus.commandItem(action, in: menu), browser.validateMenuItem(item),
                  item.title == "Move to Other Drive Pane…",
                  origin.table.contextMenuProvider?()?.item(withTitle: item.title)?.isEnabled == true,
                  NSApp.sendAction(action, to: browser, from: item) else { throw Failure.invalid }
            try await wait("Cancel the reviewed pane move") { !origin.checking }
            try require(await fixture.moves == 0, "Cancelling the pane move submitted a provider request")
            origin.acceptsMoveForVerification = true
            try require(NSApp.sendAction(action, to: browser, from: item), "The File menu did not dispatch the pane move")
            try await wait("Reveal the same Drive file ID in the receiving pane") {
                !origin.checking && !receiver.checking && receiver.selected?.id == "move_file_fixture"
                    && origin.actionStatus?.contains("in the receiving folder") == true
            }
            try require(origin.page?.items.contains(where: { $0.id == "move_file_fixture" }) == false
                && receiver.page?.items.map(\.id) == ["move_file_fixture"], "The native move treated the selected file as a new copy")
            try require(origin.checkedAccountStorageText == expectedStorage && receiver.checkedAccountStorageText == nil,
                "Refreshing the two Drive panes lost or shared the prior account check")
            try require(await fixture.moves == 1, "Moving the selected Drive file made multiple parent updates")
            guard let final = receiver.page else { throw Failure.invalid }
            try require(try await session.accountMoveActivity(in: final, history: history).isEmpty, "A verified pane move retained an unnecessary receipt")

            guard let folderRow = origin.page?.items.firstIndex(where: { $0.id == "move_folder_fixture" }) else { throw Failure.invalid }
            origin.table.selectRowIndexes(.init(integer: folderRow), byExtendingSelection: false)
            let folderMenu = BrowserMenus.menu(.file, target: browser)
            guard let folderCommand = BrowserMenus.commandItem(action, in: folderMenu), browser.validateMenuItem(folderCommand),
                  folderCommand.title == "Move Folder to Other Drive Pane…",
                  origin.table.contextMenuProvider?()?.item(withTitle: folderCommand.title)?.isEnabled == true,
                  NSApp.sendAction(action, to: browser, from: folderCommand) else { throw Failure.invalid }
            try await wait("Refresh the same checked folder in the receiving pane") {
                !origin.checking && !receiver.checking && receiver.selected?.id == "move_folder_fixture"
            }
            let folderResult = await (fixture.folderMoves, fixture.folderInventories, fixture.memberReads)
            try require(folderResult == (1, 6, 12) && receiver.selected?.isFolder == true
                && origin.page?.items.contains(where: { $0.id == "move_folder_fixture" }) == false
                && receiver.page?.items.contains(where: { $0.id == "move_file_fixture" }) == true,
                "The folder move must verify both file revisions, update its parent once, and keep the previously moved file")
        }
    }

    private actor DrivePaneMoveFixture {
        private(set) var moves = 0
        private(set) var folderMoves = 0
        private(set) var folderInventories = 0
        private(set) var memberReads = 0
        private(set) var storageChecks = 0
        private(set) var shortcutReads = 0

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url, url.scheme == "https" else { throw Failure.invalid }
            if url.host == "oauth2.googleapis.com" { return try OperationAccessRecoveryVerification.sharedDriveResponse(request, limit) }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else {
                throw Failure.invalid
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "PATCH" {
                guard request.httpBody == nil,
                      Set(query) == Set([.init(name: "addParents", value: "move_destination_fixture"),
                        .init(name: "removeParents", value: "move_root_fixture"), .init(name: "fields", value: "id,parents,version")]) else { throw Failure.invalid }
                switch url.path {
                case "/drive/v3/files/move_file_fixture" where moves == 0:
                    moves += 1
                    return try JSONSerialization.data(withJSONObject: file)
                case "/drive/v3/files/move_folder_fixture" where folderMoves == 0 && folderInventories == 4:
                    folderMoves += 1
                    return try JSONSerialization.data(withJSONObject: movedFolder)
                default: throw Failure.invalid
                }
            }
            guard request.httpMethod == "GET", !query.contains(where: { $0.name == "alt" }) else { throw Failure.invalid }
            if url.lastPathComponent == "permissions" {
                guard ["move_root_fixture", "move_destination_fixture", "move_file_fixture", "move_folder_fixture",
                       "move_member_one", "move_member_two"]
                    .contains(url.deletingLastPathComponent().lastPathComponent)
                else { throw Failure.invalid }
                return Data(#"{"permissions":[{"id":"move_owner_fixture","type":"user","role":"owner"}]}"#.utf8)
            }
            switch url.path {
            case "/drive/v3/about":
                if query == [.init(name: "fields", value: "user(permissionId),storageQuota(usage,limit,usageInDrive,usageInDriveTrash)")] {
                    guard limit == 16 << 10, request.httpBody == nil else { throw Failure.invalid }
                    storageChecks += 1
                    return Data(#"{"user":{"permissionId":"move_owner_fixture"},"storageQuota":{"usage":"2097152","limit":"1073741824","usageInDrive":"1048576","usageInDriveTrash":"524288"}}"#.utf8)
                }
                return Data(#"{"user":{"permissionId":"move_owner_fixture","displayName":"Generated Account"}}"#.utf8)
            case "/drive/v3/files/root", "/drive/v3/files/move_root_fixture":
                return try JSONSerialization.data(withJSONObject: folder(isRoot: true))
            case "/drive/v3/files/move_destination_fixture": return try JSONSerialization.data(withJSONObject: folder(isRoot: false))
            case "/drive/v3/files/move_file_fixture": return try JSONSerialization.data(withJSONObject: file)
            case "/drive/v3/files/move_folder_fixture": return try JSONSerialization.data(withJSONObject: movedFolder)
            case "/drive/v3/files/move_member_one", "/drive/v3/files/move_member_two":
                memberReads += 1
                return try JSONSerialization.data(withJSONObject: ["id": url.lastPathComponent, "name": url.lastPathComponent + ".txt",
                    "mimeType": "text/plain", "version": "1", "trashed": false, "shared": false, "ownedByMe": true,
                    "parents": ["move_folder_fixture"], "headRevisionId": "member_revision"])
            case "/drive/v3/files/folder_shortcut_fixture":
                guard request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil,
                      query.first(where: { $0.name == "fields" })?.value?.contains("shortcutDetails(targetId,targetMimeType)") == true
                else { throw Failure.invalid }
                shortcutReads += 1
                return try JSONSerialization.data(withJSONObject: shortcut)
            case "/drive/v3/files":
                let rows: [[String: Any]] = switch query.first(where: { $0.name == "q" })?.value {
                case "'move_root_fixture' in parents and trashed = false":
                    [folder(isRoot: false), shortcut] + (moves == 0 ? [file] : []) + (folderMoves == 0 ? [movedFolder] : [])
                case "'move_destination_fixture' in parents and trashed = false":
                    (moves == 0 ? [] : [file]) + (folderMoves == 0 ? [] : [movedFolder])
                case "'move_destination_fixture' in parents and trashed = false and name = 'Generated Move.txt'",
                     "'move_destination_fixture' in parents and trashed = false and name = 'Checked Folder'": []
                case "'move_folder_fixture' in parents":
                    try countFolderInventory(query)
                default: throw Failure.invalid
                }
                return try JSONSerialization.data(withJSONObject: ["files": rows])
            default: throw Failure.invalid
            }
        }

        private func countFolderInventory(_ query: [URLQueryItem]) throws -> [[String: Any]] {
            guard query.contains(.init(name: "pageSize", value: "9")),
                  query.contains(.init(name: "fields", value: "nextPageToken,incompleteSearch,files(id)")) else { throw Failure.invalid }
            folderInventories += 1
            return [["id": "move_member_two"], ["id": "move_member_one"]]
        }

        private func folder(isRoot: Bool) -> [String: Any] {
            var item: [String: Any] = ["id": isRoot ? "move_root_fixture" : "move_destination_fixture",
                "name": isRoot ? "My Drive" : "Receiving Folder", "mimeType": "application/vnd.google-apps.folder",
                "version": "1", "trashed": false, "shared": false, "ownedByMe": true, "inheritedPermissionsDisabled": false,
                "capabilities": ["canAddChildren": true, "canRemoveChildren": true]]
            if !isRoot { item["parents"] = ["move_root_fixture"] }
            return item
        }

        private var file: [String: Any] {
            ["id": "move_file_fixture", "name": "Generated Move.txt", "mimeType": "text/plain", "size": "21",
             "version": String(6 + moves), "headRevisionId": "move_head_fixture", "ownedByMe": true, "trashed": false, "shared": false,
             "parents": [moves == 0 ? "move_root_fixture" : "move_destination_fixture"], "capabilities": ["canMoveItemWithinDrive": true]]
        }

        private var movedFolder: [String: Any] {
            ["id": "move_folder_fixture", "name": "Checked Folder", "mimeType": "application/vnd.google-apps.folder",
             "version": String(1 + folderMoves), "trashed": false, "ownedByMe": true, "shared": false,
             "parents": [folderMoves == 0 ? "move_root_fixture" : "move_destination_fixture"], "inheritedPermissionsDisabled": false,
             "capabilities": ["canListChildren": true, "canMoveItemWithinDrive": true]]
        }

        private var shortcut: [String: Any] {
            ["id": "folder_shortcut_fixture", "name": "Receiving Shortcut", "mimeType": "application/vnd.google-apps.shortcut",
             "version": "1", "trashed": false, "parents": ["move_root_fixture"],
             "shortcutDetails": ["targetId": "move_destination_fixture", "targetMimeType": "application/vnd.google-apps.folder"]]
        }
    }

    private static func verifyDriveTrash(in browser: BrowserViewController, session: GoogleDriveSession,
                                         provider: SharedDriveFolderFixture, state: URL, movesFile: Bool,
                                         folder: Bool = false) async throws {
        let source = browser.activeID
        let history = GoogleDriveCopyHistory(stateDirectory: state)
        let previousCopyIDs = try await history.pendingCopies().map(\.id)
        let trashHistory = GoogleDriveTrashHistory(stateDirectory: state)
        let newText = #selector(BrowserViewController.createTextFile(_:))
        let upload = #selector(BrowserViewController.uploadDriveFiles(_:))
        let openTrash = #selector(BrowserViewController.openGoogleDriveTrash(_:))
        try await wait("Return to the loaded My Drive tab for the Trash command") { browser.commandEnabled(openTrash) }
        if movesFile {
            try await verifyDriveTrashMove(in: browser, session: session, provider: provider, history: history, trashHistory: trashHistory)
        }
        let trashMenu = BrowserMenus.menu(.go, target: browser)
        guard let openCommand = trashMenu.item(withTitle: "Trash in Google Drive"), openCommand.action == openTrash,
              NSApp.sendAction(openTrash, to: openCommand.target, from: openCommand) else { throw Failure.invalid }
        try await wait("Open the separate Drive Trash tab") { browser.currentGoogleDriveTab?.page?.isTrash == true }
        guard let trash = browser.currentGoogleDriveTab else { throw Failure.invalid }
        trash.trashHistoryForVerification = trashHistory
        trash.reviewHistoryForVerification = history
        let trashID = browser.activeID, count = browser.tabs.count
        trash.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        try require(browser.activeFileView === trash.table && trash.table.numberOfRows == 1
            && trash.selected?.id == "owned_trash_fixture" && trash.selected?.isFolder == folder
            && browser.statusContext.stringValue.hasSuffix(" · Trash")
            && !trash.canOpenSelection && !trash.canShowProperties && !trash.canDownloadSelection
            && !browser.commandEnabled(newText) && !browser.commandEnabled(upload)
            && trash.table.contextMenuProvider?()?.item(withTitle: "Restore…")?.isEnabled == true,
            "Drive Trash acquired a file body or ordinary publication action")
        browser.selectTab(source)
        try await wait("Wait for My Drive before requesting its existing Trash tab") { browser.commandEnabled(openTrash) }
        browser.openGoogleDriveTrash(nil)
        try await wait("Return to the original Trash tab") { browser.activeID == trashID }
        try require(browser.tabs.count == count && browser.currentGoogleDriveTab === trash,
            "Opening the same collection duplicated or replaced its native tab")
        try await wait("The existing Trash is ready after switching") { !trash.checking && trash.page?.isTrash == true && trash.table.numberOfRows == 1 }
        trash.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let restore = #selector(BrowserViewController.restoreGoogleDriveSelection(_:))
        let actions = BrowserMenus.menu(.file, target: browser)
        let title = folder ? "Restore Google Drive Folder…" : "Restore Google Drive File…"
        guard let restoreCommand = actions.item(withTitle: title), browser.validateMenuItem(restoreCommand),
              NSApp.sendAction(restore, to: browser, from: restoreCommand) else { throw Failure.invalid }
        try await wait("Cancel the generated restore confirmation") { !trash.checking }
        try require(await provider.restores == 0, "Cancelling Restore sent a mutation")

        trash.acceptsTrashChangeForVerification = true
        try require(NSApp.sendAction(restore, to: browser, from: restoreCommand), "The File menu did not dispatch Restore")
        try await wait("Retain a Restore record after lost readback") { !trash.checking && trash.actionStatus?.contains("restore result is uncertain") == true }
        guard let uncertainPage = trash.page,
              let pending = try await session.accountTrashActivity(in: uncertainPage, history: trashHistory).first?.review,
              pending.isFolder == folder else { throw Failure.invalid }
        browser.refresh(nil)
        try await wait("The restored item leaves Trash while the record stays") { !trash.checking && trash.page?.items.isEmpty == true && trash.hasPendingPublicationReview }
        trash.activityReviewForVerification = pending.id
        trash.reviewPublications()
        try await wait("Verify the same restored ID from the empty Trash") { !trash.checking && trash.actionStatus?.contains("in its original folder") == true }
        guard let finishedPage = trash.page else { throw Failure.invalid }
        try require(await provider.restores == 1, "Restore review submitted a second request")
        try require(try await session.accountTrashActivity(in: finishedPage, history: trashHistory).isEmpty,
            "Verified Restore retained a needless record")
        try require(try await history.pendingCopies().map(\.id) == previousCopyIDs,
            "Restore review changed a different Drive record")
        if folder {
            try require(await provider.trashFolderReads == 0, "Folder Trash or Restore examined its contents")
            browser.selectTab(source)
            try await wait("Restore the My Drive visit") {
                browser.currentGoogleDriveTab?.page?.showsAccountDrive == true && browser.currentGoogleDriveTab?.checking == false
            }
            browser.refresh(nil)
            try await wait("The restored folder appears by the same ID") {
                guard let owner = browser.currentGoogleDriveTab, !owner.checking else { return false }
                return owner.page?.items.contains { $0.id == "owned_trash_fixture" && $0.isFolder } == true
            }
            guard let owner = browser.currentGoogleDriveTab,
                  let row = owner.page?.items.firstIndex(where: { $0.id == "owned_trash_fixture" }) else { throw Failure.invalid }
            owner.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
            browser.focusBrowserContent()
            let open = #selector(BrowserViewController.openSelection(_:))
            try require(owner.canOpenSelection && NSApp.sendAction(open, to: browser, from: nil),
                "The restored folder could not be opened from My Drive")
            try await wait("Reopen the restored folder") { !owner.checking }
            let folderReads = await provider.trashFolderReads
            try require(owner.page?.items.map(\.id) == ["retained_trash_child"] && folderReads == 1,
                "The restored folder did not list its original child (status: \(owner.actionStatus ?? "none"))")
        }
    }

    private static func verifyDriveTrashMove(in browser: BrowserViewController, session: GoogleDriveSession,
                                             provider: SharedDriveFolderFixture, history: GoogleDriveCopyHistory,
                                             trashHistory: GoogleDriveTrashHistory) async throws {
        guard let tab = browser.currentGoogleDriveTab, let row = tab.page?.items.firstIndex(where: { $0.id == "owned_trash_fixture" })
        else { throw Failure.invalid }
        tab.trashHistoryForVerification = trashHistory
        tab.reviewHistoryForVerification = history
        tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        let move = #selector(BrowserViewController.trashSelection(_:))
        let file = BrowserMenus.menu(.file, target: browser)
        guard let command = BrowserMenus.commandItem(move, in: file), browser.validateMenuItem(command),
              command.title == "Move to Google Drive Trash…",
              tab.table.contextMenuProvider?()?.item(withTitle: command.title)?.isEnabled == true,
              NSApp.sendAction(move, to: browser, from: command) else { throw Failure.invalid }
        try await wait("Cancel the move confirmation") { !tab.checking }
        try require(await provider.movesToTrash == 0, "Cancelling Drive Trash sent a request")

        tab.acceptsTrashChangeForVerification = true
        try require(NSApp.sendAction(move, to: browser, from: command), "The File menu did not dispatch the checked Drive Trash action")
        try await wait("Keep a Drive Trash record after lost readback") {
            !tab.checking && tab.actionStatus?.contains("move to Trash result is uncertain") == true
        }
        browser.refresh(nil)
        try await wait("The file leaves My Drive while its record remains") {
            !tab.checking && tab.page?.items.contains(where: { $0.id == "owned_trash_fixture" }) == false
                && tab.hasPendingPublicationReview
        }
        guard let page = tab.page,
              let pending = try await session.accountTrashActivity(in: page, history: trashHistory).first,
              pending.canVerify, pending.review.action == .moveToTrash else { throw Failure.invalid }
        tab.activityReviewForVerification = pending.review.id
        tab.reviewPublications()
        try await wait("Verify the same moved ID from My Drive") {
            !tab.checking && tab.actionStatus?.contains("in Trash.") == true
        }
        try require(await provider.movesToTrash == 1, "Review Drive Activity repeated the move to Trash")
        guard let checked = tab.page else { throw Failure.invalid }
        try require(try await session.accountTrashActivity(in: checked, history: trashHistory).isEmpty,
            "Verified Drive Trash retained a needless record")
    }

    private static func verifyGoogleDriveRename(in browser: BrowserViewController, session: GoogleDriveSession,
                                                provider: SharedDriveFolderFixture, root: URL) async throws {
        guard let tab = browser.currentGoogleDriveTab, let index = tab.page?.items.firstIndex(where: { $0.id == "account_rename_fixture" })
        else { throw Failure.invalid }
        let state = root.appendingPathComponent("drive-rename-state", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }.value
        let history = GoogleDriveRenameHistory(stateDirectory: state)
        tab.renameHistoryForVerification = history
        tab.reviewHistoryForVerification = .init(stateDirectory: state)
        tab.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        let action = #selector(BrowserViewController.renameSelection(_:))
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(command), tab.table.contextMenuProvider?()?.item(withTitle: "Rename…")?.isEnabled == true,
              NSApp.sendAction(action, to: browser, from: command) else { throw Failure.invalid }
        try await wait { !tab.checking }
        try require(await provider.renameWrites.isEmpty, "Cancelling the generated Drive name review sent a write")

        tab.renameNameForVerification = "Native Renamed.txt"
        try require(NSApp.sendAction(action, to: browser, from: command), "File Rename did not dispatch to the Drive tab")
        try await wait { !tab.checking && tab.selected?.name == "Native Renamed.txt" }
        try require(tab.selected?.id == "account_rename_fixture" && tab.actionStatus?.contains("Google Drive shows the name") == true,
                    "Drive Rename did not refresh and reselect the same item")

        await provider.deferNextRenameReadback()
        tab.renameNameForVerification = "Native Needs Review.txt"
        tab.table.onNameClickRename?()
        try await wait { !tab.checking && tab.hasPendingPublicationReview && browser.statusContextButton.title == "Review…" }
        guard let current = tab.page, let activity = try await session.accountRenameActivity(in: current, history: history).first,
              activity.isInCurrentFolder else { throw Failure.invalid }
        await provider.restoreRenameReadback()
        tab.activityReviewForVerification = activity.review.id
        browser.reviewDriveActivity(nil)
        try await wait { !tab.checking && !tab.hasPendingPublicationReview && tab.selected?.name == "Native Needs Review.txt" }
        tab.renameNameForVerification = nil
        tab.activityReviewForVerification = nil
        let writes = await provider.renameWrites
        try require(writes == ["Native Renamed.txt", "Native Needs Review.txt"] && tab.selected?.id == "account_rename_fixture",
                    "Activity review repeated a rename or selected a different Drive item")
    }

    private static func verifySharedDrivePaneCopyAdmission(in browser: BrowserViewController,
        tab: GoogleDriveBrowserTabController, fixture: URL) async throws {
        guard let workspace = browser.workspace, let page = tab.page else { throw Failure.invalid }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(fixture)), "Could not open a receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        defer {
            workspace.activate(peer, focus: false)
            _ = workspace.closeActivePane()
            workspace.activate(browser, focus: false)
        }
        let destination = try await tab.session.openChildInSeparateBrowser(id: "team_project_fixture", from: page)
        guard let location = destination.browserPath.last else { throw Failure.invalid }
        guard ApplicationGoogleDrive.shared.installDriveFolderTab(destination, relatedTo: tab, from: browser, in: peer) else {
            await tab.session.closeBrowser(location.browserID)
            throw Failure.invalid
        }
        try await wait("Open another writable folder on the same Shared Drive") {
            peer.currentGoogleDriveTab?.page?.id == destination.id && peer.currentGoogleDriveTab?.checking == false
        }
        workspace.activate(browser, focus: false)
        let command = #selector(BrowserViewController.copyDriveItemToOtherPane(_:))
        try require(tab.selected?.id == "team_note_fixture" && browser.commandEnabled(command)
            && tab.table.contextMenuProvider?()?.item(withTitle: "Copy to Other Drive Pane…")?.isEnabled == true,
            "A current folder on the same Shared Drive did not offer pane Copy")
        peer.navigate(to: .directory(fixture))
        try require(!browser.commandEnabled(command), "Pane Copy survived the receiver leaving the Shared Drive")
    }

    private static func verifySharedDrivePaneComparisons(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                                        account: GoogleDriveFolderPage, root: URL) async throws {
        guard let workspace = browser.workspace,
              let row = tab.page?.items.firstIndex(where: { $0.id == "team_note_fixture" }) else { throw Failure.invalid }
        let folder = root.appendingPathComponent("Shared Drive Comparison", isDirectory: true)
        let file = folder.appendingPathComponent("Team Local.txt")
        let bytes = Data("The local copy of the project notes.\n".utf8)
        try await Task.detached {
            try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
            try bytes.write(to: file, options: .withoutOverwriting)
        }.value
        workspace.activate(browser, focus: false)
        tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(folder)), "Could not open local comparison pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        defer {
            workspace.activate(peer, focus: false)
            _ = workspace.closeActivePane()
            workspace.activate(browser, focus: false)
        }
        try await wait { !peer.isLoading && peer.orderingTask == nil && peer.rowsByURL[file] != nil }
        try require(!workspace.canPerformDividerAction(.compareText), "One Drive selection enabled a two-file comparison")
        peer.setFileSelection([file])
        workspace.activate(browser, focus: false)
        try require(browser.commandEnabled(#selector(BrowserViewController.compareTextFiles(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Compare Text with Other Pane…")?.isEnabled == true
            && workspace.canPerformDividerAction(.compareText), "Could not compare the selected Shared Drive and local text")
        browser.compareTextFiles(nil)
        guard let review = workspace.textComparisonWindow else { throw Failure.invalid }
        do {
            try await wait { !review.preparing && review.planForVerification != nil }
            guard let plan = review.planForVerification else { throw Failure.invalid }
            try require(plan.before.encoded == driveFixtureBody && plan.current.encoded == bytes
                && !review.beforeSurface.textView.isEditable && !review.currentSurface.textView.isEditable,
                "The native diff lost pane order, exact contents or its read-only surfaces")
            try await Task.detached {
                try FileManager().moveItem(at: file, to: folder.appendingPathComponent("Displaced.txt"))
                try bytes.write(to: file, options: .withoutOverwriting)
            }.value
            review.refresh()
            try await wait { !review.preparing && review.status.contains("previous snapshot") }
            try require(review.planForVerification?.snapshot == plan.snapshot,
                "Refresh adopted a replacement instead of retaining the verified diff")
        } catch { await review.closeAndDrain(); throw error }
        await review.closeAndDrain()

        let root = try await tab.session.beginBrowser(from: account)
        let pass = try await tab.session.browse(root)
        guard ApplicationGoogleDrive.shared.installDriveFolderTab(pass, relatedTo: tab, from: browser, in: peer) else {
            await tab.session.closeBrowser(root.browserID)
            throw Failure.invalid
        }
        let remote = peer.activeID
        defer { peer.closeTab(id: remote) }
        try await wait { peer.currentGoogleDriveTab?.page?.id == pass.id }
        guard let personal = peer.currentGoogleDriveTab,
              let sharedRow = tab.page?.items.firstIndex(where: { $0.id == "team_second_fixture" }),
              let personalRow = personal.page?.items.firstIndex(where: { $0.id == "text_fixture" }) else { throw Failure.invalid }
        tab.table.selectRowIndexes(.init(integer: sharedRow), byExtendingSelection: false)
        personal.table.selectRowIndexes(.init(integer: personalRow), byExtendingSelection: false)
        workspace.activate(browser, focus: false)
        try require(workspace.performDividerAction(.compareText), "The browser did not compare My Drive and Shared Drive selections")
        guard let remoteReview = workspace.textComparisonWindow else { throw Failure.invalid }
        do {
            try await wait { !remoteReview.preparing && remoteReview.planForVerification != nil }
            let plan = remoteReview.planForVerification
            try require(plan?.before.encoded == secondDriveFixtureBody && plan?.current.encoded == driveFixtureBody
                && !remoteReview.beforeSurface.textView.isEditable && !remoteReview.currentSurface.textView.isEditable,
                "The native two-Drive diff lost its checked content")
            personal.table.deselectAll(nil)
            remoteReview.refresh()
            try await wait { !remoteReview.preparing && remoteReview.status.contains("previous snapshot") }
            try require(remoteReview.planForVerification?.snapshot == plan?.snapshot,
                "A later Drive selection replaced the captured comparison")
        } catch { await remoteReview.closeAndDrain(); throw error }
        await remoteReview.closeAndDrain()
    }

    static func verifyDriveCrossAccountFolderCopy(in browser: BrowserViewController, root: URL) async throws {
        let origin = DriveAccountFolderFixture(account: "work", containsOriginal: true)
        let destination = DriveAccountFolderFixture(account: "personal", containsOriginal: false)
        func connect(_ fixture: DriveAccountFolderFixture, named name: String) async throws
            -> (GoogleDriveSession, GoogleDriveFolderPage, GoogleDriveFolderLocation) {
            let session = GoogleDriveSession(generatedTransport: { try await fixture.send($0, limit: $1) })
            let (consent, reply) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
            let account = try await session.connectAccount(consent, callback: reply, clientSecret: nil, nickname: name)
            return (session, account, try await session.beginBrowser(from: account))
        }
        let (sourceSession, _, sourceRoot) = try await connect(origin, named: "Work Drive")
        let (receiverSession, receiverAccount, receiverRoot) = try await connect(destination, named: "Personal Drive")
        let state = root.appendingPathComponent("drive-two-account-folder-history", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = GoogleDriveCopyHistory(stateDirectory: state)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(sourceRoot, session: sourceSession, in: browser) {
            try await wait("Open the generated Work Drive") { browser.currentGoogleDriveTab?.page?.items.count == 1 }
            guard let source = browser.currentGoogleDriveTab, let workspace = browser.workspace else { throw Failure.invalid }
            workspace.activate(browser, focus: false)
            try require(workspace.splitActive(at: .trailing, showing: .directory(root.appendingPathComponent("source"))),
                "Separate Drive accounts require two panes")
            let peer = workspace.activeBrowser
            peer.permitsBackgroundVerification = true
            defer {
                workspace.activate(peer, focus: false)
                _ = workspace.closeActivePane()
                workspace.activate(browser, focus: false)
            }
            let receiver = GoogleDriveBrowserTabController(root: receiverRoot, session: receiverSession,
                reconnectIdentity: receiverAccount.reconnectIdentity)
            source.reviewHistoryForVerification = history
            source.uploadNameForVerification = "Copied Folder"
            receiver.reviewHistoryForVerification = history
            try require(peer.installGoogleDriveTab(receiver, nickname: receiverAccount.accountNickname), "Open the receiving account")
            try await wait("Open the generated Personal Drive") { receiver.page?.canReceiveConnectedCopy == true && !receiver.checking }
            workspace.activate(browser, focus: true)
            source.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            let command = #selector(BrowserViewController.copyDriveItemToOtherPane(_:))
            guard let menu = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
                throw Failure.missingButton
            }
            try require(browser.validateMenuItem(menu) && NSApp.sendAction(command, to: browser, from: menu),
                "The selected folder could not dispatch Copy to the other account")
            try await wait("Show the checked new folder in Personal Drive") {
                !source.checking && !receiver.checking && receiver.selected?.id == "received_folder"
            }
            let writes = await (origin.writes, destination.writes)
            let pending = try await history.pendingCopies()
            try require(writes == (0, 1) && source.selected?.id == "source_folder"
                && receiver.selected?.name == "Copied Folder" && pending.isEmpty,
                "Cross-account Copy changed the source, sent more than one write, or left an unsettled record")
        }
        await receiverSession.disconnect()
    }

    private actor DriveAccountFolderFixture {
        let account: String
        let containsOriginal: Bool
        private var received: [String: Any]?
        private(set) var writes = 0

        init(account: String, containsOriginal: Bool) {
            self.account = account
            self.containsOriginal = containsOriginal
        }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url, url.scheme == "https" else { throw Failure.invalid }
            let token = "generated-" + account
            if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
                return try JSONSerialization.data(withJSONObject: ["access_token": token, "token_type": "Bearer",
                    "scope": GoogleDriveAccountConsent.scope, "expires_in": 120])
            }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token,
                  limit <= (128 << 10) else { throw Failure.invalid }
            let rootID = "root_" + account
            let parent: [String: Any] = ["id": rootID, "name": "My Drive", "mimeType": "application/vnd.google-apps.folder",
                "version": "1", "trashed": false, "ownedByMe": true, "capabilities": ["canAddChildren": true]]
            let original: [String: Any] = ["id": "source_folder", "name": "Original Folder", "mimeType": "application/vnd.google-apps.folder",
                "version": "1", "trashed": false, "ownedByMe": true, "shared": false, "parents": [rootID],
                "capabilities": ["canListChildren": true], "isAppAuthorized": true]
            if request.httpMethod == "POST", !containsOriginal, url.path == "/drive/v3/files", writes == 0,
               let bytes = request.httpBody, var body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
               body["id"] as? String == "received_folder", body["name"] as? String == "Copied Folder",
               body["mimeType"] as? String == "application/vnd.google-apps.folder", body["parents"] as? [String] == [rootID],
               let marker = (body["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: marker) != nil {
                writes += 1
                body["version"] = "1"
                body["trashed"] = false
                body["ownedByMe"] = true
                body["isAppAuthorized"] = true
                body["capabilities"] = ["canAddChildren": true, "canListChildren": true]
                received = body
                return Data(#"{"id":"received_folder"}"#.utf8)
            }
            guard request.httpMethod == "GET", request.httpBody == nil else { throw Failure.invalid }
            let reply: [String: Any]
            switch url.path {
            case "/drive/v3/about": reply = ["user": ["permissionId": account]]
            case "/drive/v3/files/root", "/drive/v3/files/" + rootID: reply = parent
            case "/drive/v3/files/source_folder" where containsOriginal: reply = original
            case "/drive/v3/files/generateIds" where !containsOriginal: reply = ["ids": ["received_folder"], "space": "drive"]
            case "/drive/v3/files/received_folder" where received != nil: reply = received ?? [:]
            case "/drive/v3/files":
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
                switch query {
                case "'\(rootID)' in parents and trashed = false":
                    reply = ["files": containsOriginal ? [original] : [received].compactMap { $0 }]
                case "'source_folder' in parents and trashed = false" where containsOriginal,
                     "'received_folder' in parents and trashed = false" where !containsOriginal,
                     "'\(rootID)' in parents and trashed = false and name = 'Copied Folder'" where !containsOriginal:
                    reply = ["files": []]
                default: throw Failure.invalid
                }
            default: throw Failure.invalid
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
    }

    static func verifyDriveFolderDownload(in browser: BrowserViewController, root: URL, paneCopy: Bool) async throws {
        if !paneCopy {
            let receipt = UUID()
            func status(_ status: FileOperationStatus, record: UUID? = nil, settled: Bool = false) -> String {
                CloudDownloadPresentation.status(for: .init(result: .init(
                    items: [.init(source: nil, destination: nil, status: status, recoveryURLs: [])],
                    cancellationRequested: status == .cancelled), recordID: record, transferIsSettled: settled),
                    completed: "Folder downloaded.")
            }
            try require(status(.succeeded, record: receipt) == "Folder downloaded."
                && status(.cancelled, record: receipt, settled: true) == "Transfer stopped."
                && status(.failed(.conflict), record: receipt, settled: true) == FileOperationFailure.conflict.userMessage
                && status(.failed(.destinationChanged)) == "The destination changed. Choose a local location again."
                && status(.failed(.recoveryUncertain)).contains("Check the destination")
                && !status(.failed(.recoveryUncertain)).contains("Operation Recovery")
                && status(.failed(.recoveryUncertain), record: receipt).contains("Operation Recovery"),
                "Cloud transfer feedback did not distinguish a settled or unrecorded refusal from a pending local review")
        }
        let reads = GeneratedProviderBodyReads()
        let session = GoogleDriveSession(generatedTransport: { request, limit in
            if let url = request.url, url.host == "www.googleapis.com", request.httpMethod == "GET",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
               url.lastPathComponent == "team_nested_note_fixture" {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                if query.contains(.init(name: "alt", value: "media")) {
                    guard query.contains(.init(name: "supportsAllDrives", value: "true")), limit == driveFixtureBody.count else {
                        throw Failure.invalid
                    }
                    await reads.record()
                    return driveFixtureBody
                }
            }
            let response = try sharedDriveResponse(request, limit)
            let url = request.url
            let query = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            if url?.lastPathComponent == "team_nested_note_fixture"
                || url?.path == "/drive/v3/files" && query.contains(.init(name: "q", value: "'team_project_fixture' in parents and trashed = false")) {
                let hash = SHA256.hash(data: driveFixtureBody).map { String(format: "%02x", $0) }.joined()
                let row = #"{"id":"team_nested_note_fixture","name":"Nested Notes.txt","mimeType":"text/plain","version":"1","trashed":false,"driveId":"team_fixture","parents":["team_project_fixture"],"size":"\#(driveFixtureBody.count)","sha256Checksum":"\#(hash)","capabilities":{"canDownload":true}}"#
                return Data((url?.path == "/drive/v3/files" ? "{\"files\":[\(row)]}" : row).utf8)
            }
            return response
        })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let origin = try await session.beginBrowser(from: account)
        let history = root.appendingPathComponent("drive-folder-download-history")
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(origin, session: session, in: browser) {
            let open = #selector(BrowserViewController.openGoogleSharedDrives(_:))
            try await wait("Load the generated account") { browser.commandEnabled(open) }
            try require(NSApp.sendAction(open, to: browser, from: nil), "Open Shared Drives")
            try await wait("Load the generated Shared Drives catalog") { browser.currentGoogleDriveTab?.page?.isSharedDriveBrowser == true }
            guard let tab = browser.currentGoogleDriveTab else { throw Failure.invalid }
            tab.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
            try require(!tab.canDownloadFolder, "The Shared Drives catalog offered a folder download")
            tab.activateSelection()
            try await wait("Load the checked Shared Drive") { tab.page?.items.contains(where: { $0.id == "team_project_fixture" }) == true }
            guard let page = tab.page, let index = page.items.firstIndex(where: { $0.id == "team_project_fixture" }) else { throw Failure.invalid }
            tab.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
            let prior = browser.recoverableFileOperations
            browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: history,
                activity: ApplicationFileActivity.beginOperation, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            defer { browser.recoverableFileOperations = prior; tab.folderCopyDestinationForVerification = nil }
            if paneCopy {
                try await verifyCloudFolderPaneCopy(in: browser, root: root, history: history, table: tab.table, name: page.items[index].name,
                    files: [("Nested Notes.txt", driveFixtureBody)], selectionIsCurrent: { tab.page?.id == page.id },
                    settled: { !tab.checking }, status: { tab.actionStatus }, readCount: { await reads.count },
                    beginDrop: { peer in
                        try beginVerifiedCloudFolderDrop(from: tab.table, to: peer,
                            marker: { tab.tableView(tab.table, pasteboardWriterForRow: index) },
                            register: { tab.beginDownloadDragForVerification(board: $0, sequence: $1) })
                    })
                return
            }
            let action = #selector(BrowserViewController.downloadDriveFolderSelection(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
                  let row = tab.table.contextMenuProvider?()?.item(withTitle: "Download Folder…"), row.isEnabled else {
                throw Failure.missingButton
            }
            var choices = 0
            tab.folderCopyDestinationForVerification = { choices += 1; return nil }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Check a selected Shared Drive folder through the File menu")
            try await wait("Cancel the local destination") { choices == 1 && tab.canDownloadFolder }
            try require(await reads.count == 0, "Cancel read a provider body")
            let target = root.appendingPathComponent("Downloaded Drive Folder", isDirectory: true)
            guard let rowAction = row.action else { throw Failure.missingButton }
            let occupied = root.appendingPathComponent("Occupied Drive Folder", isDirectory: true)
            try await Task.detached { try FileManager().createDirectory(at: occupied, withIntermediateDirectories: false) }.value
            tab.folderCopyDestinationForVerification = { choices += 1; return occupied }
            try require(NSApp.sendAction(rowAction, to: row.target, from: row), "Refuse the occupied local folder through the checked row")
            try await wait("Report the name conflict without starting Recovery") {
                tab.actionStatus == FileOperationFailure.conflict.userMessage && tab.canDownloadFolder
            }
            try require(await reads.count == 0 && choices == 2, "The blocked folder download read a provider body")
            tab.folderCopyDestinationForVerification = { choices += 1; return target }
            try require(NSApp.sendAction(rowAction, to: row.target, from: row), "Download through the checked folder row")
            try await wait("Finish the verified Drive folder") { tab.actionStatus == "Folder downloaded from Google Drive." && tab.canDownloadFolder }
            let file = target.appendingPathComponent("Nested Notes.txt")
            let actual = await Task.detached { OperationAccessFixtureIO.readRegular(file, maximum: driveFixtureBody.count) }.value
            try require(await reads.count == 1 && choices == 3 && actual == driveFixtureBody && tab.page?.id == page.id,
                "The app published different data or changed the origin visit")
            for output in [target, file] {
                let marked = try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
                try require(marked, "The Drive folder lost a required local mark")
            }
            await browser.recoveryInspectionTask?.value
            let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            let records = try await cold.inspectExistingHistory().records
            guard records.count == 1, let receipt = records.first, receipt.canUndo else { throw Failure.invalid }
            let undo = await cold.undo(recordID: receipt.id)
            try require(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: target.path),
                "Cold Undo did not retire the verified local Drive folder")
        }
    }

    private static func verifySharedDriveDownloadGroup(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                                       root: URL) async throws {
        let target = root.appendingPathComponent("Shared Drive Batch", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("shared-drive-batch-history"),
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        try await Task.detached { try FileManager().createDirectory(at: target, withIntermediateDirectories: false) }.value
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        tab.chooseDownloadFolderForVerification = { target }
        defer { browser.recoverableFileOperations = prior; tab.chooseDownloadFolderForVerification = nil }
        guard let entries = tab.page?.items else { throw Failure.invalid }
        let mixture = IndexSet(entries.indices.filter { ["team_note_fixture", "team_doc_fixture"].contains(entries[$0].id) })
        tab.table.selectRowIndexes(mixture, byExtendingSelection: false)
        try require(mixture.count == 2 && !browser.commandEnabled(#selector(BrowserViewController.downloadDriveSelection(_:))),
            "A Shared Drive group included a native Workspace export as a stored file")
        let selection = IndexSet(entries.indices.filter { ["team_note_fixture", "team_second_fixture"].contains(entries[$0].id) })
        tab.table.selectRowIndexes(selection, byExtendingSelection: false)
        try require(selection.count == 2 && browser.commandEnabled(#selector(BrowserViewController.downloadDriveSelection(_:)))
            && tab.table.contextMenuProvider?()?.item(withTitle: "Download Files…")?.isEnabled == true,
            "Selected Shared Drive files did not expose their checked batch action")
        browser.downloadDriveSelection(nil)
        try await wait { !tab.checking }
        let group = browser.operationHistory.downloadBatch
        try require(group?.completed == 2 && group?.items.allSatisfy { $0.outcome?.recordID != nil } == true
            && browser.statusContextProgress.isHidden && tab.actionStatus == "2 files downloaded.",
            "Shared Drive batch did not retain two completed local results: \(tab.actionStatus ?? "no status")")
        let checked = try await Task.detached {
            for (name, body) in [("Team Sample.txt", driveFixtureBody), ("Team Second.txt", secondDriveFixtureBody)] {
                let file = target.appendingPathComponent(name)
                guard OperationAccessFixtureIO.readRegular(file, maximum: 1024) == body,
                      try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil else { return false }
            }
            return true
        }.value
        try require(checked, "Shared Drive batch installed unexpected bytes or lacked the native mark")
    }

    private static func verifySharedDriveDownloadDrop(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                                      root: URL, group: Bool = false) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let target = root.appendingPathComponent(group ? "Shared Drive Group Drop" : "Shared Drive Drop", isDirectory: true)
        let history = root.appendingPathComponent(group ? "shared-drive-group-drop-history" : "shared-drive-drop-history")
        let engine = RecoverableFileOperations(journalDirectory: history,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        try await Task.detached { try FileManager().createDirectory(at: target, withIntermediateDirectories: false) }.value
        let prior = browser.recoverableFileOperations, sourceTab = browser.activeID
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = prior }
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(target)), "Could not open the Shared Drive receiving pane")
        let receiver = workspace.activeBrowser
        let receiverTab = receiver.activeID
        receiver.permitsBackgroundVerification = true
        receiver.dragDrop.permitsVerification = true
        receiver.recoverableFileOperations = engine
        defer {
            workspace.activate(receiver, focus: false)
            _ = workspace.closeActivePane()
            if browser.tabs.contains(where: { $0.id == receiverTab }) { browser.closeTab(id: receiverTab) }
            browser.selectTab(sourceTab)
        }
        try await wait { !receiver.isLoading && receiver.orderingTask == nil }
        workspace.activate(browser, focus: false)
        receiver.dragDrop.selectionDidChange()
        try await wait { receiver.dragDrop.hasPreparedDestinationForVerification(target) }
        let ids = group ? ["team_note_fixture", "team_second_fixture"] : ["team_note_fixture"]
        guard let entries = tab.page?.items else { throw Failure.invalid }
        let rows = IndexSet(entries.indices.filter { ids.contains(entries[$0].id) })
        try require(rows.count == ids.count, "The generated receiving-pane download lost its source rows")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drag(sequence: Int) throws -> FixtureDraggingInfo {
            tab.table.selectRowIndexes(rows, byExtendingSelection: false)
            board.clearContents()
            let marks = rows.compactMap { tab.tableView(tab.table, pasteboardWriterForRow: $0) }
            guard marks.count == rows.count, board.writeObjects(marks),
                  tab.beginDownloadDragForVerification(board: board, sequence: sequence) else { throw Failure.invalid }
            return FixtureDraggingInfo(board: board, source: tab.table, sequence: sequence, allowed: .copy)
        }
        if group, let first = rows.first {
            let stale = try drag(sequence: 901)
            tab.table.selectRowIndexes(.init(integer: first), byExtendingSelection: false)
            try require(!receiver.dragDrop.acceptDrop(stale, row: -1, operation: .on) && !tab.checking,
                "A changed Drive selection retained its old group drop")
        }
        let copied = try drag(sequence: 902)
        try require(receiver.dragDrop.acceptDrop(copied, row: -1, operation: .on)
            && !receiver.dragDrop.acceptDrop(copied, row: -1, operation: .on), "Shared Drive drag was refused or replayable")
        try await wait { !tab.checking }
        let expected = group ? [("Team Sample.txt", driveFixtureBody), ("Team Second.txt", secondDriveFixtureBody)]
            : [("Team Sample.txt", driveFixtureBody)]
        let marked = try await Task.detached {
            for (name, body) in expected {
                let output = target.appendingPathComponent(name)
                guard OperationAccessFixtureIO.readRegular(output, maximum: 1024) == body,
                      try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil else { return false }
            }
            return true
        }.value
        let summary = group ? "2 files downloaded." : "Downloaded to Shared Drive Drop."
        try require(marked && workspace.activeBrowser === receiver && tab.actionStatus == summary,
            "The Shared Drive drop did not create the exact quarantined copies in the receiving pane")
        if group {
            let batch = browser.operationHistory.downloadBatch
            try require(batch?.completed == 2 && batch?.items.allSatisfy { $0.outcome?.recordID != nil } == true
                && browser.operationPresentationID == nil,
                "The Drive group did not retain one result per file or retire its progress")
        }
    }

    private actor SharedDriveFolderFixture {
        private var created: [String: Any]?
        private var uploaded: [String: [String: Any]] = [:]
        private(set) var posts = 0
        private(set) var uploads = 0
        private var rootUploadEnabled = false
        private var renameName = "Work Notes.txt", renameVersion = 1, canReadRename = true
        private var holdNextRename = false
        private(set) var renameWrites: [String] = []
        private(set) var restores = 0
        private(set) var movesToTrash = 0
        private(set) var starRemovals = 0
        private var trashReadbackUnavailable = false
        private var fileIsTrashed: Bool
        private let folderTrash: Bool
        private(set) var trashFolderReads = 0
        private let ids = ["created_team_fixture", "unconfirmed_team_fixture"]
        private let names = ["Generated Folder", "Unconfirmed Folder"]
        private let uploadIDs = ["uploaded_team_fixture", "dropped_team_fixture", "text_team_fixture", "nested_upload_fixture",
                                 "nested_text_fixture", "group_child_fixture", "draft_team_fixture", "batch_a_fixture", "batch_b_fixture"]
        private let uploadNames = ["Generated Shared Data.bin", "Dropped Shared Data.bin", "Generated Team Text.txt", "Nested Team Data.bin",
                                   "Nested Team Text.txt", "Uploaded Child.bin", "Published Team Draft.txt", "Generated Batch A.bin",
                                   "Generated Batch B.bin"]
        private var groupFolder: [String: Any]?
        private(set) var folderRenames = 0
        init(startsInTrash: Bool, folderTrash: Bool = false) {
            fileIsTrashed = startsInTrash
            self.folderTrash = folderTrash
        }
        func enableRootUpload() { rootUploadEnabled = true }
        func deferNextRenameReadback() { holdNextRename = true }
        func restoreRenameReadback() { canReadRename = true }
        func response(_ request: URLRequest, limit: Int) throws -> Data? {
            guard let url = request.url, url.scheme == "https", url.host == "www.googleapis.com",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { return nil }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path == "/drive/v3/files/starred_fixture" {
                if request.httpMethod == "PATCH" {
                    guard starRemovals == 0, query == [.init(name: "fields", value: "id,starred")], let body = request.httpBody,
                          try JSONDecoder().decode([String: Bool].self, from: body) == ["starred": false] else { throw Failure.invalid }
                    starRemovals += 1
                    throw GoogleDriveFailure.serviceUnavailable
                }
                if starRemovals == 1, request.httpMethod == "GET" {
                    return Data(#"{"id":"starred_fixture","name":"Starred Sample.txt","mimeType":"text/plain","version":"4","starred":false,"trashed":false}"#.utf8)
                }
            }
            if starRemovals == 1, url.path == "/drive/v3/files", request.httpMethod == "GET",
               query.contains(.init(name: "q", value: "starred = true and trashed = false")) {
                return Data(#"{"files":[]}"#.utf8)
            }
            if url.path == "/drive/v3/files/owned_trash_fixture" {
                guard query.allSatisfy({ $0.name == "fields" }) else { throw Failure.invalid }
                if request.httpMethod == "PATCH" {
                    guard let body = request.httpBody else { throw Failure.invalid }
                    let update = try JSONDecoder().decode([String: Bool].self, from: body)
                    guard update.count == 1, let requested = update["trashed"], requested != fileIsTrashed else { throw Failure.invalid }
                    if requested { movesToTrash += 1 } else { restores += 1 }
                    fileIsTrashed = requested
                    trashReadbackUnavailable = true
                    throw GoogleDriveFailure.serviceUnavailable
                }
                guard request.httpMethod == "GET" else { throw Failure.invalid }
                if trashReadbackUnavailable { trashReadbackUnavailable = false; throw GoogleDriveFailure.serviceUnavailable }
                return try JSONSerialization.data(withJSONObject: trashRow)
            }
            if url.path == "/drive/v3/files/account_rename_fixture" {
                guard query.allSatisfy({ $0.name == "fields" }) else { throw Failure.invalid }
                if request.httpMethod == "PATCH" {
                    guard let bytes = request.httpBody, let answer = try? JSONDecoder().decode([String: String].self, from: bytes),
                          answer.count == 1, let proposed = answer["name"], ["Native Renamed.txt", "Native Needs Review.txt"].contains(proposed)
                    else { throw Failure.invalid }
                    renameWrites.append(proposed)
                    renameName = proposed
                    renameVersion += 1
                    if holdNextRename { holdNextRename = false; canReadRename = false; throw GoogleDriveFailure.serviceUnavailable }
                } else if request.httpMethod != "GET" { throw Failure.invalid }
                guard canReadRename else { throw GoogleDriveFailure.serviceUnavailable }
                return try JSONSerialization.data(withJSONObject: renameRow)
            }
            if url.path == "/drive/v3/files", request.httpMethod == "GET", let predicate = query.first(where: { $0.name == "q" })?.value {
                let root = "'root_fixture' in parents and trashed = false"
                if predicate == "'me' in owners and trashed = true" {
                    guard query.contains(.init(name: "corpora", value: "user")),
                          query.first(where: { $0.name == "fields" })?.value?.contains("explicitlyTrashed") == true else { throw Failure.invalid }
                    return try JSONSerialization.data(withJSONObject: ["files": fileIsTrashed ? [trashRow] : []])
                }
                if predicate == root + " and name = '\(trashItemName)'" { return Data(#"{"files":[]}"#.utf8) }
                if folderTrash, !fileIsTrashed, predicate == "'owned_trash_fixture' in parents and trashed = false" {
                    trashFolderReads += 1
                    return Data(#"{"files":[{"id":"retained_trash_child","name":"Keep.txt","mimeType":"text/plain","size":"4","version":"1","trashed":false,"parents":["owned_trash_fixture"]}]}"#.utf8)
                }
                if predicate == root {
                    let data = try OperationAccessRecoveryVerification.driveFixtureResponse(request, limit, starred: false)
                    guard var listing = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let files = listing["files"] as? [[String: Any]] else { throw Failure.invalid }
                    listing["files"] = files + [renameRow] + (fileIsTrashed ? [] : [trashRow])
                    return try JSONSerialization.data(withJSONObject: listing)
                }
                if ["Native Renamed.txt", "Native Needs Review.txt"].contains(where: { predicate == root + " and name = '\($0)'" }) {
                    return Data(#"{"files":[]}"#.utf8)
                }
            }
            if rootUploadEnabled, url.path == "/drive/v3/drives/team_fixture", request.httpMethod == "GET" {
                return Data(#"{"id":"team_fixture","name":"Generated Team","hidden":false,"capabilities":{"canListChildren":true,"canAddChildren":true,"canDownload":true}}"#.utf8)
            }
            if url.path == "/drive/v3/files/generateIds", request.httpMethod == "GET" {
                if rootUploadEnabled, posts == ids.count, uploadIDs.indices.contains(uploads) {
                    let id = uploads == 5 && groupFolder == nil ? "group_team_fixture" : uploadIDs[uploads]
                    return try JSONSerialization.data(withJSONObject: ["ids": [id], "space": "drive"])
                }
                guard ids.indices.contains(posts), query.contains(.init(name: "count", value: "1")) else { throw Failure.invalid }
                return try JSONSerialization.data(withJSONObject: ["ids": [ids[posts]], "space": "drive"])
            }
            if url.path == "/drive/v3/files", request.httpMethod == "POST" {
                let publishingGroup = rootUploadEnabled && posts == ids.count && uploads == 5 && groupFolder == nil
                guard publishingGroup || ids.indices.contains(posts) else { throw Failure.invalid }
                let id = publishingGroup ? "group_team_fixture" : ids[posts]
                let name = publishingGroup ? "Dropped Team Folder" : names[posts]
                guard query.contains(.init(name: "supportsAllDrives", value: "true")),
                      let bytes = request.httpBody, var file = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      file["id"] as? String == id, file["name"] as? String == name,
                      file["mimeType"] as? String == "application/vnd.google-apps.folder",
                      file["parents"] as? [String] == ["team_project_fixture"],
                      let marker = (file["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: marker) != nil
                else { throw Failure.invalid }
                file["driveId"] = "team_fixture"; file["trashed"] = false; file["version"] = "1"
                if publishingGroup {
                    file["capabilities"] = ["canListChildren": true, "canAddChildren": true, "canRename": true]
                    groupFolder = file
                    return try JSONSerialization.data(withJSONObject: ["id": id])
                }
                posts += 1
                if posts == 2 { throw GoogleDriveFailure.serviceUnavailable }
                created = file
                return Data(#"{"id":"created_team_fixture"}"#.utf8)
            }
            if url.path == "/drive/v3/files/unconfirmed_team_fixture", request.httpMethod == "GET" {
                throw GoogleDriveFailure.serviceUnavailable
            }
            if url.path == "/drive/v3/files/created_team_fixture", request.httpMethod == "GET" {
                guard let created, query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
                return try JSONSerialization.data(withJSONObject: created)
            }
            if url.path == "/drive/v3/files/group_team_fixture" {
                guard var folder = groupFolder, query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
                if request.httpMethod == "PATCH" {
                    guard folderRenames == 0, let bytes = request.httpBody,
                          Set(query) == Set([.init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: "id,name,version")]),
                          try JSONDecoder().decode([String: String].self, from: bytes) == ["name": "Reviewed Team Folder"] else {
                        throw Failure.invalid
                    }
                    folder["name"] = "Reviewed Team Folder"
                    folder["version"] = "2"
                    groupFolder = folder
                    folderRenames += 1
                } else if request.httpMethod != "GET" { throw Failure.invalid }
                return try JSONSerialization.data(withJSONObject: folder)
            }
            if rootUploadEnabled, url.path == "/upload/drive/v3/files", request.httpMethod == "POST" {
                let text = uploads == 2 || uploads == 4 || uploads == 6
                let parent = if uploads == 5 { "group_team_fixture" }
                    else { uploads < 3 || uploads >= 6 ? "team_fixture" : "team_project_fixture" }
                let mime = text ? "text/plain" : "application/octet-stream"
                let media = if uploads == 6 { sharedDraftCopyBody } else { text ? Data() : secondDriveFixtureBody }
                guard uploadIDs.indices.contains(uploads), query.contains(.init(name: "supportsAllDrives", value: "true")),
                      query.contains(.init(name: "uploadType", value: "multipart")),
                      let header = request.value(forHTTPHeaderField: "Content-Type"),
                      let boundary = header.components(separatedBy: "boundary=").last,
                      let body = request.httpBody, let delimiter = body.range(of: Data("\r\n\r\n".utf8)),
                      let end = body[delimiter.upperBound...].range(of: Data("\r\n--\(boundary)\r\n".utf8)),
                      var file = try JSONSerialization.jsonObject(with: body[delimiter.upperBound..<end.lowerBound]) as? [String: Any],
                      file["parents"] as? [String] == [parent], file["id"] as? String == uploadIDs[uploads],
                      file["name"] as? String == uploadNames[uploads], file["mimeType"] as? String == mime,
                      let marker = (file["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: marker) != nil
                else { throw Failure.invalid }
                let mediaType = text ? "text/plain; charset=UTF-8" : mime
                var part = Data("Content-Type: \(mediaType)\r\n\r\n".utf8)
                part.append(media); part.append(Data("\r\n--\(boundary)--\r\n".utf8))
                guard body[end.upperBound...] == part else { throw Failure.invalid }
                file["driveId"] = "team_fixture"; file["trashed"] = false; file["version"] = "1"
                file["size"] = String(media.count); file["capabilities"] = ["canDownload": true]
                let id = uploadIDs[uploads]
                uploaded[id] = file
                uploads += 1
                return try JSONSerialization.data(withJSONObject: ["id": id])
            }
            if url.path.hasPrefix("/drive/v3/files/"), request.httpMethod == "GET", let found = uploaded[url.lastPathComponent] {
                guard query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
                if query.contains(.init(name: "alt", value: "media")) {
                    if url.lastPathComponent == "draft_team_fixture" { return sharedDraftCopyBody }
                    return found["mimeType"] as? String == "text/plain" ? Data() : secondDriveFixtureBody
                }
                return try JSONSerialization.data(withJSONObject: found)
            }
            if url.path == "/drive/v3/files", request.httpMethod == "GET",
               query.contains(.init(name: "driveId", value: "team_fixture")),
               query.contains(.init(name: "supportsAllDrives", value: "true")) {
                let availableFolders = ["team_fixture", "team_project_fixture", "group_team_fixture"]
                for folder in availableFolders {
                    let children = "'\(folder)' in parents and trashed = false"
                    let proposed = switch folder {
                    case "team_fixture": Array(uploadNames.prefix(3)) + uploadNames.dropFirst(6)
                    case "team_project_fixture": names + Array(uploadNames[3...4]) + ["Dropped Team Folder", "Reviewed Team Folder"]
                    default: ["Uploaded Child.bin"]
                    }
                    if proposed.contains(where: { query.contains(.init(name: "q", value: children + " and name = '\($0)'")) }) {
                        return Data(#"{"files":[]}"#.utf8)
                    }
                    if query.contains(.init(name: "q", value: children)) {
                        let addedFiles = uploadIDs.compactMap { uploaded[$0] }.filter { $0["parents"] as? [String] == [folder] }
                        if folder == "team_project_fixture", let created {
                            return try JSONSerialization.data(withJSONObject: ["files": [created] + [groupFolder].compactMap { $0 } + addedFiles])
                        }
                        if folder == "group_team_fixture", groupFolder != nil {
                            return try JSONSerialization.data(withJSONObject: ["files": addedFiles])
                        }
                        if !addedFiles.isEmpty {
                            let regular = try OperationAccessRecoveryVerification.sharedDriveResponse(request, 0)
                            guard let existing = try JSONSerialization.jsonObject(with: regular) as? [String: Any],
                                  let files = existing["files"] as? [[String: Any]] else { throw Failure.invalid }
                            return try JSONSerialization.data(withJSONObject: ["files": files + addedFiles])
                        }
                    }
                }
            }
            return nil
        }

        private var renameRow: [String: Any] {
            ["id": "account_rename_fixture", "name": renameName, "mimeType": "text/plain", "version": String(renameVersion),
             "parents": ["root_fixture"], "headRevisionId": "rename_head_fixture", "ownedByMe": true, "trashed": false,
             "capabilities": ["canRename": true]]
        }

        private var trashItemName: String { folderTrash ? "Generated Old Folder" : "Generated Old Notes.txt" }
        private var trashRow: [String: Any] {
            var row: [String: Any] = ["id": "owned_trash_fixture", "name": trashItemName, "ownedByMe": true, "shared": false,
                "trashed": fileIsTrashed, "explicitlyTrashed": fileIsTrashed,
                "parents": ["root_fixture"], "version": String(3 + movesToTrash + restores),
                "capabilities": ["canUntrash": true, "canTrash": true, "canListChildren": true, "canAddChildren": true]]
            row["mimeType"] = folderTrash ? "application/vnd.google-apps.folder" : "text/plain"
            if !folderTrash {
                row["size"] = "32"
                row["headRevisionId"] = "trash_head_fixture"
            }
            return row
        }
    }

    nonisolated static func sharedDriveResponse(_ request: URLRequest, _ limit: Int) throws -> Data {
        guard let url = request.url, url.scheme == "https" else { throw Failure.invalid }
        if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
            return Data("{\"access_token\":\"generated\",\"token_type\":\"Bearer\",\"scope\":\"\(GoogleDriveAccountConsent.scope)\",\"expires_in\":120}".utf8)
        }
        guard url.host == "www.googleapis.com", request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { throw Failure.invalid }
        if url.path == "/drive/v3/files/root" || url.path == "/drive/v3/files/root_fixture" {
            return Data(#"{"id":"root_fixture","name":"My Drive","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"ownedByMe":true,"capabilities":{"canAddChildren":true}}"#.utf8)
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let team = #"{"id":"team_fixture","name":"Generated Team","hidden":false,"capabilities":{"canListChildren":true}}"#
        if url.path == "/drive/v3/drives" {
            guard query.contains(.init(name: "q", value: "hidden = false")) else { throw Failure.invalid }
            return Data("{\"drives\":[\(team)]}".utf8)
        }
        if url.path == "/drive/v3/drives/team_fixture" { return Data(team.utf8) }
        let digest = SHA256.hash(data: driveFixtureBody).map { String(format: "%02x", $0) }.joined()
        let teamNote = #"{"id":"team_note_fixture","name":"Team Sample.txt","mimeType":"text/plain","size":"\#(driveFixtureBody.count)","sha256Checksum":"\#(digest)","version":"2","headRevisionId":"revision_now","trashed":false,"driveId":"team_fixture","starred":true,"parents":["team_fixture"],"createdTime":"2026-11-23T16:00:00Z","webViewLink":"https://drive.google.com/file/d/team_note_fixture/view?authuser=1","capabilities":{"canCopy":true,"canDownload":true,"canReadRevisions":true,"canRename":true}}"#
        let teamDoc = #"{"id":"team_doc_fixture","name":"Team Guide","mimeType":"application/vnd.google-apps.document","version":"3","trashed":false,"driveId":"team_fixture","parents":["team_fixture"],"capabilities":{"canDownload":true,"canReadRevisions":true}}"#
        let secondDigest = SHA256.hash(data: secondDriveFixtureBody).map { String(format: "%02x", $0) }.joined()
        let second = #"{"id":"team_second_fixture","name":"Team Second.txt","mimeType":"text/plain","size":"\#(secondDriveFixtureBody.count)","sha256Checksum":"\#(secondDigest)","version":"7","trashed":false,"driveId":"team_fixture","parents":["team_fixture"],"capabilities":{"canDownload":true}}"#
        let project = #"{"id":"team_project_fixture","name":"Team Project","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"driveId":"team_fixture","parents":["team_fixture"],"capabilities":{"canListChildren":true,"canAddChildren":true}}"#
        let nested = #"{"id":"team_nested_note_fixture","name":"Nested Notes.txt","mimeType":"text/plain","version":"1","trashed":false,"driveId":"team_fixture","parents":["team_project_fixture"],"size":"0"}"#
        if let revisions = try driveFixtureRevisionResponse(url, fileID: "team_note_fixture", limit: limit) { return revisions }
        if url.path == "/drive/v3/files/team_note_fixture" || url.path == "/drive/v3/files/team_second_fixture" {
            let isSecond = url.lastPathComponent == "team_second_fixture"
            guard query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
            if query.contains(.init(name: "alt", value: "media")) {
                let body = isSecond ? secondDriveFixtureBody : driveFixtureBody
                guard limit == body.count, !query.contains(where: { $0.name == "fields" }) else { throw Failure.invalid }
                return body
            }
            guard query.contains(where: { $0.name == "fields" && $0.value?.contains("version") == true }) else { throw Failure.invalid }
            return Data((isSecond ? second : teamNote).utf8)
        }
        if url.path == "/drive/v3/files/team_doc_fixture" {
            guard query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
            return Data(teamDoc.utf8)
        }
        if url.path == "/drive/v3/files/team_project_fixture" || url.path == "/drive/v3/files/team_nested_note_fixture" {
            guard query.contains(.init(name: "supportsAllDrives", value: "true")) else { throw Failure.invalid }
            return Data((url.lastPathComponent == "team_project_fixture" ? project : nested).utf8)
        }
        if url.path == "/drive/v3/files/team_doc_fixture/export" {
            guard query == [.init(name: "mimeType", value: "text/markdown")], limit == GoogleDriveSession.maximumTextBytes else { throw Failure.invalid }
            return sharedWorkspaceFixture
        }
        if url.path == "/drive/v3/files", query.contains(.init(name: "corpora", value: "drive")) {
            guard query.contains(.init(name: "driveId", value: "team_fixture")) else { throw Failure.invalid }
            if query.contains(.init(name: "q", value: "'team_fixture' in parents and trashed = false and starred = true")) {
                guard query.contains(where: { $0.name == "fields" && $0.value?.contains(",starred") == true }) else { throw Failure.invalid }
                return Data("{\"files\":[\(teamNote)]}".utf8)
            }
            let term = " and (mimeType = 'application/vnd.google-apps.folder' or (name contains 'Nested'))"
            if query.contains(.init(name: "q", value: "'team_fixture' in parents and trashed = false" + term)) {
                return Data("{\"files\":[\(project)]}".utf8)
            }
            if query.contains(.init(name: "q", value: "'team_project_fixture' in parents and trashed = false" + term))
                || query.contains(.init(name: "q", value: "'team_project_fixture' in parents and trashed = false and name contains 'Nested Notes.txt'"))
                || query.contains(.init(name: "q", value: "'team_project_fixture' in parents and trashed = false")) {
                return Data("{\"files\":[\(nested)]}".utf8)
            }
            if query.contains(.init(name: "q", value: "'team_fixture' in parents and trashed = false and name contains 'Team G'")) {
                return Data("{\"files\":[\(teamDoc)]}".utf8)
            }
            guard query.contains(.init(name: "q", value: "'team_fixture' in parents and trashed = false")) else { throw Failure.invalid }
            return Data("{\"files\":[\(teamNote),\(teamDoc),\(second),\(project)]}".utf8)
        }
        let shared = #"{"id":"shared_fixture","name":"Shared Sample.txt","mimeType":"text/plain","version":"2","trashed":false,"ownedByMe":false,"sharedWithMeTime":"2026-11-23T11:00:00.250Z","size":"\#(driveFixtureBody.count)","capabilities":{"canDownload":true}}"#
        if url.path == "/drive/v3/files/shared_fixture" {
            if url.query == "alt=media" {
                guard driveFixtureBody.count == limit else { throw Failure.invalid }
                return driveFixtureBody
            }
            return Data(shared.utf8)
        }
        if url.path == "/drive/v3/files", URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(.init(name: "q", value: "sharedWithMe = true and trashed = false")) == true {
            return Data("{\"files\":[\(shared)]}".utf8)
        }
        let starred = #"{"id":"starred_fixture","name":"Starred Sample.txt","mimeType":"text/plain","version":"3","trashed":false,"starred":true,"ownedByMe":true,"parents":["root_fixture"],"size":"\#(driveFixtureBody.count)","capabilities":{"canDownload":true}}"#
        if url.path == "/drive/v3/files/starred_fixture" {
            if url.query == "alt=media" {
                guard driveFixtureBody.count == limit else { throw Failure.invalid }
                return driveFixtureBody
            }
            guard query.contains(where: { $0.name == "fields" && $0.value?.contains("starred") == true }) else { throw Failure.invalid }
            return Data(starred.utf8)
        }
        if url.path == "/drive/v3/files", query.contains(.init(name: "q", value: "starred = true and trashed = false")) {
            guard query.contains(.init(name: "corpora", value: "user")) else { throw Failure.invalid }
            return Data("{\"files\":[\(starred)]}".utf8)
        }
        if url.path == "/drive/v3/files", query.contains(.init(name: "q", value: "'root_fixture' in parents and trashed = false and name contains 'Starred Sample.txt'")) {
            return Data("{\"files\":[\(starred)]}".utf8)
        }
        let recent = #"{"id":"recent_fixture","name":"Recent Sample.txt","mimeType":"text/plain","version":"3","trashed":false,"viewedByMeTime":"2026-11-24T12:00:00Z","size":"\#(driveFixtureBody.count)","capabilities":{"canDownload":true}}"#
        if url.path == "/drive/v3/files/recent_fixture" {
            if url.query == "alt=media" {
                guard driveFixtureBody.count == limit else { throw Failure.invalid }
                return driveFixtureBody
            }
            guard query.contains(where: { $0.name == "fields" && $0.value?.contains("driveId,viewedByMeTime") == true })
            else { throw Failure.invalid }
            return Data(recent.utf8)
        }
        if url.path == "/drive/v3/files", query.contains(where: { $0.name == "q" && $0.value?.contains("viewedByMeTime > ") == true }) {
            guard query.contains(.init(name: "orderBy", value: "viewedByMeTime desc,name_natural")),
                  query.contains(.init(name: "corpora", value: "user")) else { throw Failure.invalid }
            return Data("{\"files\":[\(recent)]}".utf8)
        }
        return try driveFixtureResponse(request, limit, starred: false)
    }

    private static func verifyGoogleDriveRecent(in browser: BrowserViewController, source: UUID) async throws {
        let command = #selector(BrowserViewController.openGoogleRecent(_:))
        let go = BrowserMenus.menu(.go, target: browser)
        guard let item = go.item(withTitle: "Recently Viewed in Google Drive"), item.action == command else { throw Failure.invalid }
        try require(browser.commandEnabled(command) && NSApp.sendAction(command, to: item.target, from: item),
            "The Google Drive account did not offer Recently Viewed")
        try await wait("Show Recently Viewed in Google Drive") { browser.currentGoogleDriveTab?.page?.isRecentCollection == true }
        guard let owner = browser.currentGoogleDriveTab else { throw Failure.invalid }
        let tab = browser.activeID
        owner.table.selectRowIndexes(.init(integer: 0), byExtendingSelection: false)
        let menu = owner.table.contextMenuProvider?()
        try require(tab != source && owner.table.tableColumn(withIdentifier: .init("modified"))?.title == "Date Viewed"
            && owner.selected?.name == "Recent Sample.txt" && owner.selected?.lastViewedAt != nil
            && browser.statusContext.stringValue.hasSuffix(" · Recently Viewed")
            && menu?.item(withTitle: "Download…") == nil && menu?.item(withTitle: "Rename…") == nil,
            "A Recently Viewed row lost its date, browser tab or read-only scope")
        browser.openSelection(nil)
        try await wait("Open a Recently Viewed text snapshot") { !owner.checking && owner.selectedSnapshotForVerification != nil }
        try require(owner.selectedSnapshotForVerification?.capturedContents?.encoded == driveFixtureBody
            && owner.selectedSnapshotForVerification?.window.surface.textView.isEditable == false,
            "Recently Viewed displayed the wrong bytes or gave the snapshot edit authority")
        browser.selectTab(source)
        try await wait { browser.commandEnabled(command) }
        browser.openGoogleRecent(nil)
        try await wait("Focus the existing Recently Viewed tab") { browser.activeID == tab }
        browser.closeTab(id: tab)
        browser.selectTab(source)
        try await wait { browser.commandEnabled(#selector(BrowserViewController.openGoogleStarred(_:))) }
    }

    private static func verifyDriveBatchDownload(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                                fixture: DriveFixture, root: URL) async throws {
        let prior = browser.recoverableFileOperations
        browser.recoverableFileOperations = .init(journalDirectory: root.appendingPathComponent("drive-download-journal"),
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        defer { browser.recoverableFileOperations = prior }
        let destination = root.appendingPathComponent("Drive Batch Destination", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
        }.value
        await fixture.enableSecondDownload()
        browser.setRemoteLoadedQuery("")
        let previous = tab.page?.id
        browser.refresh(nil)
        try await wait { !tab.checking && tab.page?.id != previous }
        guard let entries = tab.page?.items else { throw Failure.invalid }
        let selected = IndexSet(entries.indices.filter { ["text_fixture", "second_download_fixture"].contains(entries[$0].id) })
        try require(selected.count == 2, "The generated Drive downloads were not listed")
        tab.table.selectRowIndexes(selected, byExtendingSelection: false)
        let downloads = tab.table.contextMenuProvider?()?.item(withTitle: "Download Files…")
        try require(downloads?.isEnabled == true && browser.commandEnabled(#selector(BrowserViewController.downloadDriveSelection(_:))),
            "The native selection did not offer both Drive download routes")
        tab.chooseDownloadFolderForVerification = { destination }
        defer { tab.chooseDownloadFolderForVerification = nil }
        browser.downloadDriveSelection(nil)
        try await wait { !tab.checking }
        let batch = browser.operationHistory.downloadBatch
        try require(batch?.completed == 2 && batch?.items.allSatisfy { $0.outcome?.recordID != nil } == true
            && !browser.operationResultsButton.isHidden && tab.actionStatus == "2 files downloaded.",
            "Drive download fixture did not report two recorded outcomes: \(tab.actionStatus ?? "no footer status")")
        let checked = try await Task.detached {
            for (name, bytes) in [("Sample.txt", driveFixtureBody), ("Second.txt", secondDriveFixtureBody)] {
                let file = destination.appendingPathComponent(name)
                guard try Data(contentsOf: file) == bytes,
                      try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil else { return false }
            }
            return true
        }.value
        try require(checked, "A generated Drive output did not retain checked bytes and quarantine")
    }

    private static func verifyDriveDrop(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                        fixture: DriveFixture, root: URL) async throws {
        guard let workspace = browser.workspace, let page = tab.page,
              let row = page.items.firstIndex(where: { $0.id == "text_fixture" }),
              let other = page.items.firstIndex(where: { $0.id == "second_download_fixture" }) else {
            throw UIVerification.Failure(message: "The generated Drive source has no workspace or expected rows")
        }
        let sourceTab = browser.activeID, prior = browser.recoverableFileOperations
        let target = root.appendingPathComponent("Drive Drop Destination", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("drive-drop-journal"),
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        try await Task.detached { try FileManager().createDirectory(at: target, withIntermediateDirectories: false) }.value
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = prior }
        workspace.activate(browser, focus: false)
        let copyCommand = #selector(BrowserViewController.copyToOtherPane(_:))
        tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        try require(!browser.commandEnabled(copyCommand), "Drive offered a file copy without a local receiving pane")
        try require(workspace.splitActive(at: .trailing, showing: .directory(target)), "Could not open the Drive drop test pane")
        let receiver = workspace.activeBrowser
        let receiverTab = receiver.activeID
        receiver.permitsBackgroundVerification = true
        receiver.dragDrop.permitsVerification = true
        receiver.recoverableFileOperations = engine
        defer {
            if workspace.browsers[receiver.paneID] === receiver {
                workspace.activate(receiver, focus: false)
                _ = workspace.closeActivePane()
            }
            if browser.tabs.contains(where: { $0.id == receiverTab }) { browser.closeTab(id: receiverTab) }
            browser.selectTab(sourceTab)
        }
        try await wait { !receiver.isLoading && receiver.orderingTask == nil }
        workspace.activate(browser, focus: false)
        receiver.dragDrop.selectionDidChange()
        try await wait { receiver.dragDrop.hasPreparedDestinationForVerification(target) }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func prepare(_ sequence: Int) throws -> FixtureDraggingInfo {
            tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
            guard let mark = tab.tableView(tab.table, pasteboardWriterForRow: row) else {
                throw UIVerification.Failure(message: "The generated Drive selection did not supply a drag writer")
            }
            board.clearContents()
            guard board.writeObjects([mark]), tab.beginDownloadDragForVerification(board: board, sequence: sequence) else {
                throw UIVerification.Failure(message: "The generated Drive drag did not bind its source and sequence")
            }
            return FixtureDraggingInfo(board: board, source: tab.table, sequence: sequence, allowed: .copy)
        }
        let before = await fixture.fileMediaReads
        let stale = try prepare(811)
        tab.table.selectRowIndexes(.init(integer: other), byExtendingSelection: false)
        tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        try require(!receiver.dragDrop.acceptDrop(stale, row: -1, operation: .on), "A stale Drive selection still published")
        let copied = try prepare(812)
        let foreign = FixtureDraggingInfo(board: board, source: nil, sequence: 812, allowed: .copy)
        try require(!receiver.dragDrop.acceptDrop(foreign, row: -1, operation: .on), "A pasteboard marker minted Drive authority")
        let deniedReads = await fixture.fileMediaReads
        let heldBody = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { heldBody.continuation.finish() }
        await fixture.holdNextMediaRead(on: heldBody.stream)
        try require(deniedReads == before && receiver.dragDrop.validateDrop(copied, row: -1, operation: .on) == .copy
            && receiver.dragDrop.acceptDrop(copied, row: -1, operation: .on)
            && !receiver.dragDrop.acceptDrop(copied, row: -1, operation: .on), "A checked Drive gesture was refused or could replay")
        try await wait {
            let reads = await fixture.fileMediaReads
            return reads == before + 1 && workspace.activeBrowser === receiver && workspace.operationBrowser === browser
                && workspace.operationButton.presentation?.phaseTitle == "Download"
        }
        receiver.cancelFileOperation(nil)
        try require(browser.operationStopRequested, "Stop in the local pane did not cancel the Drive download")
        heldBody.continuation.finish()
        try await wait { !tab.checking && workspace.operationButton.presentation == nil }
        let output = target.appendingPathComponent("Sample.txt")
        let cancelledOutput = await Task.detached { FileManager().fileExists(atPath: output.path) }.value
        try require(!cancelledOutput, "Stopping the checked Drive download published a file")

        workspace.activate(browser, focus: false)
        let freshDrop = try prepare(813)
        try require(receiver.dragDrop.acceptDrop(freshDrop, row: -1, operation: .on), "A new Drive drag after Stop was not admitted")
        try await wait { !tab.checking }
        let received = await fixture.fileMediaReads
        let marked = try await Task.detached {
            guard OperationAccessFixtureIO.readRegular(output, maximum: 1024) == driveFixtureBody else { return false }
            return try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        }.value
        try require(received == before + 2 && marked && workspace.activeBrowser === receiver
            && tab.actionStatus == "Downloaded to Drive Drop Destination.",
            "Drive drop did not create one verified file in the receiving pane: \(tab.actionStatus ?? "no footer status")")

        workspace.activate(browser, focus: false)
        tab.table.selectRowIndexes(.init(integer: other), byExtendingSelection: false)
        guard let menu = NSApp.mainMenu, let copy = BrowserMenus.commandItem(copyCommand, in: menu) else {
            throw UIVerification.Failure(message: "The native File menu did not expose the pane Copy command")
        }
        try require(browser.validateMenuItem(copy) && copy.title == "Copy to Local Pane…"
            && NSApp.sendAction(copyCommand, to: browser, from: copy), "The File menu did not dispatch the checked Drive copy")
        try await wait { !tab.checking }
        let afterCopy = await fixture.fileMediaReads
        let menuOutput = target.appendingPathComponent("Second.txt")
        let menuMarked = try await Task.detached {
            guard OperationAccessFixtureIO.readRegular(menuOutput, maximum: 1024) == secondDriveFixtureBody else { return false }
            return try menuOutput.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        }.value
        try require(afterCopy == received + 1 && menuMarked && tab.actionStatus == "Downloaded to Drive Drop Destination.",
            "The File menu copy did not publish exactly one verified and marked local file")

        workspace.activate(browser, focus: false)
        guard let childRow = tab.page?.items.firstIndex(where: { $0.id == "child_fixture" }) else { throw Failure.invalid }
        tab.table.selectRowIndexes(.init(integer: childRow), byExtendingSelection: false)
        guard let openPeer = tab.table.contextMenuProvider?()?.item(withTitle: "Open Folder in Other Pane"),
              let openAction = openPeer.action else { throw Failure.invalid }
        try require(NSApp.sendAction(openAction, to: openPeer.target, from: openPeer), "The Drive pane menu could not dispatch")
        try await wait { workspace.activeBrowser === receiver && receiver.currentGoogleDriveTab?.page?.canGoUp == true }
        guard let separate = receiver.currentGoogleDriveTab else { throw Failure.invalid }
        let driveTab = receiver.activeID
        try require(browser.activeID == sourceTab && tab.page?.browserPath == page.browserPath
            && receiver.tabs.contains(where: { $0.id == receiverTab }), "Opening a Drive folder discarded an existing pane visit")
        tab.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        try require(tab.table.contextMenuProvider?()?.item(withTitle: "Copy to Other Drive Pane…") == nil,
            "A read-only receiving pane offered Drive Copy")
        try require(!browser.commandEnabled(#selector(BrowserViewController.copyDriveItemToOtherPane(_:))),
            "The File menu offered Drive Copy to a read-only receiving pane")
        try require(!browser.commandEnabled(copyCommand), "The File menu treated the receiving Drive as a local pane")
        receiver.goUp(nil)
        try await wait { !separate.checking && separate.page?.canAddChildren == true }
        try await verifyDrivePaneCopyReview(in: browser, source: tab, receiver: separate, fixture: fixture)
        workspace.activate(receiver, focus: false)
        receiver.goBack(nil)
        try await wait { !separate.checking && separate.page?.canGoUp == true }
        try require(workspace.closeActivePane() && browser.googleDriveTabs[driveTab] === separate && separate.isConnected,
            "Closing the pane discarded the separate checked Drive connection")
        browser.selectTab(driveTab)
        try await wait { browser.currentGoogleDriveTab === separate && separate.page?.canGoUp == true && !separate.checking }
        browser.closeTab(id: driveTab)
        browser.selectTab(sourceTab)
    }

    private static func verifyDriveFolderDropReview(in browser: BrowserViewController, tab: GoogleDriveBrowserTabController,
                                                   fixture: DriveFixture, root: URL) async throws {
        guard let workspace = browser.workspace, let window = browser.view.window else { throw Failure.invalid }
        let originalFrame = window.frame
        defer { window.setFrame(originalFrame, display: false) }
        try await bringGeneratedDriveWindowForward(window)
        let folder = root.appendingPathComponent("Generated Upload Review", isDirectory: true)
        try await Task.detached {
            try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("Generated folder review.\n".utf8).write(to: folder.appendingPathComponent("Generated child.txt"), options: .withoutOverwriting)
        }.value
        window.setContentSize(.init(width: 1200, height: 740))
        try require(workspace.splitActive(at: .trailing, showing: .directory(folder)),
            "Could not put an ordinary local folder beside Google Drive")
        let peer = workspace.activeBrowser
        defer { _ = workspace.closeLastTab(in: peer) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects([folder as NSURL]), "Could not offer the private folder URL")
        let drop = FixtureDraggingInfo(board: board, source: nil, sequence: 814, allowed: .copy)
        let before = await fixture.createWrites
        try require(!browser.isActiveCommandPane
            && tab.tableView(tab.table, validateDrop: drop, proposedRow: -1, proposedDropOperation: .on) == .copy
            && tab.tableView(tab.table, acceptDrop: drop, row: -1, dropOperation: .on)
            && workspace.activeBrowser === browser,
            "A folder drop did not activate and admit the checked inactive Google Drive pane")
        try await wait { window.attachedSheet != nil }
        guard let view = window.attachedSheet?.contentView, let upload = find("Upload Folder", in: view), let cancel = find("Cancel", in: view)
        else { throw UIVerification.Failure(message: "A checked folder drop did not present its upload review") }
        let text = UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        try require(upload.isEnabled && text.contains("Generated Upload Review") && text.contains("Generated child.txt"),
            "Drive upload review did not show the proposed folder and its checked child")
        try require(await fixture.createWrites == before, "Drive created the folder before confirmation")
        cancel.performClick(nil)
        try await wait { window.attachedSheet == nil && !tab.checking }
        try require(await fixture.createWrites == before, "Cancel submitted the Drive folder upload")
    }

    private static func verifyDrivePaneCopyReview(in browser: BrowserViewController, source: GoogleDriveBrowserTabController,
                                                 receiver: GoogleDriveBrowserTabController, fixture: DriveFixture) async throws {
        guard let workspace = browser.workspace, let window = browser.view.window else { throw Failure.invalid }
        let originalFrame = window.frame
        defer { window.setFrame(originalFrame, display: false) }
        try await bringGeneratedDriveWindowForward(window)
        workspace.activate(browser, focus: true)
        guard source.table.contextMenuProvider?()?.item(withTitle: "Copy to Other Drive Pane…")?.isEnabled == true,
              source.table.selectedRow >= 0 else { throw Failure.invalid }
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        let priorReads = await fixture.fileMediaReads
        guard let menuItem = fileMenu.item(withTitle: "Copy to Other Drive Pane…"), let action = menuItem.action else { throw Failure.invalid }
        try require(browser.commandEnabled(action) && NSApp.sendAction(action, to: menuItem.target, from: menuItem),
            "The keyboard-accessible File menu did not dispatch the pane Copy")
        try await wait { window.attachedSheet?.isKeyWindow == true }
        guard let cancel = find("Cancel", in: window.attachedSheet?.contentView) else { throw Failure.invalid }
        cancel.performClick(nil)
        try await wait { window.attachedSheet == nil && !source.checking }
        try require(await fixture.fileMediaReads == priorReads, "Cancelling File menu Copy opened the source body")
        let row = source.table.selectedRow, board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drag(_ sequence: Int) throws -> FixtureDraggingInfo {
            board.clearContents()
            guard let marker = source.tableView(source.table, pasteboardWriterForRow: row), board.writeObjects([marker]),
                  source.beginDownloadDragForVerification(board: board, sequence: sequence) else { throw Failure.invalid }
            return FixtureDraggingInfo(board: board, source: source.table, sequence: sequence, allowed: .copy)
        }
        let stale = try drag(815)
        source.table.deselectAll(nil)
        source.table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        try require(!receiver.tableView(receiver.table, acceptDrop: stale, row: -1, dropOperation: .on),
            "A stale Drive row admitted Copy to the other pane")
        let current = try drag(816)
        let forged = FixtureDraggingInfo(board: board, source: nil, sequence: 816, allowed: .copy)
        let cut = FixtureDraggingInfo(board: board, source: source.table, sequence: 816, allowed: .move)
        try require(!receiver.tableView(receiver.table, acceptDrop: forged, row: -1, dropOperation: .on)
            && !receiver.tableView(receiver.table, acceptDrop: cut, row: -1, dropOperation: .on)
            && receiver.tableView(receiver.table, validateDrop: current, proposedRow: -1, proposedDropOperation: .on) == .copy
            && receiver.tableView(receiver.table, acceptDrop: current, row: -1, dropOperation: .on)
            && !receiver.tableView(receiver.table, acceptDrop: current, row: -1, dropOperation: .on),
            "The current Drive pane Copy did not dispatch once, or accepted a forged or Move offer")
        try await wait { window.attachedSheet?.isKeyWindow == true }
        guard let view = window.attachedSheet?.contentView, let submit = find("Create Copy", in: view) else { throw Failure.invalid }
        let text = UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        try require(text.contains("Sample copy.txt") && text.contains("Generated Drive"),
            "Drive pane review omitted the proposed copy name or destination")
        try require(await fixture.fileMediaReads == priorReads, "Drive read the file before pane copy confirmation")
        await fixture.enablePaneCopy()
        submit.performClick(nil)
        try await wait { window.attachedSheet == nil && !source.checking && !receiver.checking && receiver.selected?.id == "pane_copy_fixture" }
        try require(await fixture.paneCopyVerified && source.selected?.id == "text_fixture" && workspace.activeBrowser === browser,
            "Pane Copy did not preserve source focus, exact bytes, and the verified receiving row")
    }

    static func verifyDriveChildFolderDrop(in browser: BrowserViewController, under root: URL) async throws {
        let fixture = DriveFixture(writableChild: true)
        let session = GoogleDriveSession(generatedTransport: { request, limit in try await fixture.response(request, limit) })
        let (consent, callback) = try GoogleDriveAccountConsent.generatedForBrowserVerification()
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let location = try await session.beginBrowser(from: account)
        let state = root.appendingPathComponent("child-drop-history", isDirectory: true)
        let file = root.appendingPathComponent("Local Draft.txt")
        let localFolder = root.appendingPathComponent("Local Folder", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        try await Task.detached {
            try driveFixtureBody.write(to: file, options: .withoutOverwriting)
            try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: false)
            try driveFixtureBody.write(to: localFolder.appendingPathComponent("Leaf.txt"), options: .withoutOverwriting)
        }.value
        let history = GoogleDriveCopyHistory(stateDirectory: state)
        try await ApplicationGoogleDrive.shared.withGeneratedAccountTab(location, session: session, in: browser) {
            try await wait("Open a generated My Drive folder") { browser.currentGoogleDriveTab?.page?.showsAccountDrive == true }
            guard let tab = browser.currentGoogleDriveTab, let page = tab.page,
                  let row = page.items.firstIndex(where: { $0.id == "child_fixture" }) else { throw Failure.invalid }
            tab.uploadNameForVerification = "Inside.txt"
            tab.reviewHistoryForVerification = history
            let tabID = browser.activeID, tabCount = browser.tabs.count
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try require(board.writeObjects([file as NSURL]), "Offer the generated local file")
            @MainActor func drop(_ sequence: Int) -> FixtureDraggingInfo {
                .init(board: board, source: nil, sequence: sequence, allowed: .copy)
            }
            func target(_ drop: FixtureDraggingInfo) -> Bool {
                tab.tableView(tab.table, validateDrop: drop, proposedRow: row, proposedDropOperation: .on) == .copy
            }
            func accept(_ drop: FixtureDraggingInfo) -> Bool {
                tab.tableView(tab.table, acceptDrop: drop, row: row, dropOperation: .on)
            }
            let stale = drop(831)
            try require(target(stale) && !tab.tableView(tab.table, acceptDrop: stale, row: -1, dropOperation: .on),
                "A folder-row drop was retargeted into the current folder")
            try require(target(stale) && !tab.tableView(tab.table, acceptDrop: drop(830), row: -1, dropOperation: .on),
                "A replacement drag reused the folder-row proposal as a background drop")
            let first = drop(832)
            try require(!accept(first) && target(first) && accept(first), "Admit the exact checked Drive row once")
            try await wait("Verify the upload in its child folder") {
                !tab.checking && tab.actionStatus == "Verified Inside.txt in Generated Child."
            }
            try require(await fixture.childUploadWrites == 1 && browser.activeID == tabID && browser.tabs.count == tabCount
                && tab.page?.id == page.id && !accept(first), "The upload escaped its folder, changed the open tab or accepted a replay")
            let occupied = drop(833)
            try require(target(occupied) && accept(occupied), "Review an occupied child name")
            try await wait("Refuse the existing name") { !tab.checking }
            let writesAfterConflict = await fixture.childUploadWrites
            try require(tab.actionStatus == GoogleDriveFailure.copyNameTaken.userMessage && writesAfterConflict == 1,
                "The occupied-name path submitted an upload")

            board.clearContents()
            try require(board.writeObjects([localFolder as NSURL]), "Offer one generated local folder to the same receiving row")
            tab.uploadNameForVerification = "Nested Documents"
            let folderDrop = drop(834)
            try require(target(folderDrop) && accept(folderDrop), "Admit the folder into the exact checked Drive row")
            try await wait("Verify the dropped folder and file") {
                !tab.checking && tab.actionStatus == "Verified 1 of 1 files in Nested Documents."
            }
            try require(await fixture.childUploadWrites == 3 && tab.page?.id == page.id && browser.activeID == tabID,
                "The dropped folder escaped its destination or navigated the current tab")
            let occupiedFolder = drop(835)
            try require(target(occupiedFolder) && accept(occupiedFolder), "Check the already occupied folder name")
            try await wait("Refuse the occupied folder name") { !tab.checking && tab.actionStatus == GoogleDriveFailure.copyNameTaken.userMessage }
            try require(await fixture.childUploadWrites == 3, "An occupied folder was submitted again")

            await fixture.moveChildAway()
            let moved = drop(836)
            try require(target(moved) && accept(moved), "Check the displayed folder after a provider move")
            try await wait("Retire the moved receiving folder") { !tab.checking }
            let writesAfterMove = await fixture.childUploadWrites, pending = try await history.pendingCopies()
            try require(writesAfterMove == 3 && tab.page?.id == page.id && pending.isEmpty,
                "The moved folder retained upload authority or a new record")
            let original = try await Task.detached { try Data(contentsOf: file) }.value
            try require(original == driveFixtureBody, "The original local file changed")
        }
    }

    private static func bringGeneratedDriveWindowForward(_ window: NSWindow) async throws {
        guard let frame = NSScreen.main?.visibleFrame else { throw Failure.invalid }
        window.setFrameOrigin(.init(x: frame.minX + 20, y: frame.minY + 28))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await wait { window.isVisible && window.isKeyWindow }
    }

    actor DriveFixture {
        private let writableChild: Bool
        private let savedVersionBytes: Data?
        private var corruptSavedVersion = false
        private var childIsMoved = false
        private var childUpload: [String: Any]?
        private var droppedChildFolder: [String: Any]?
        private var droppedFolderFile: [String: Any]?
        private var childIDsIssued = 0
        private(set) var childUploadWrites = 0
        private var starred = false
        private var created: [[String: Any]] = []
        private var secondDownload = false
        private var limitsNextListing = false
        private var failNextCreatedFolder = false
        private var unconfirmedFolderID: String?
        private var unretainRevisionAfterBody = false
        private var revisionNoLongerRetained = false
        private var changeHeadOnCurrentRead = false
        private var headChanged = false
        private var heldMedia: AsyncStream<Void>?
        private var expectsPaneCopy = false
        private var paneCopy: [String: Any]?
        private(set) var paneCopyVerified = false
        private(set) var starWrites = 0
        private(set) var fileMediaReads = 0
        private(set) var requestCount = 0
        var createWrites: Int { created.count }
        init(writableChild: Bool = false, savedVersionBytes: Data? = nil) {
            self.writableChild = writableChild
            self.savedVersionBytes = savedVersionBytes
        }
        func corruptNextSavedVersion() { corruptSavedVersion = true }
        func moveChildAway() { childIsMoved = true }
        func enableSecondDownload() { secondDownload = true }
        func limitNextFolderListing() { limitsNextListing = true }
        func failVerificationOfNextCreatedFolder() { failNextCreatedFolder = true }
        func dropRevisionRetentionAfterNextMedia() { unretainRevisionAfterBody = true }
        func changeHeadAfterCurrentMedia() { changeHeadOnCurrentRead = true }
        func restoreVersionHead() { changeHeadOnCurrentRead = false; headChanged = false }
        func holdNextMediaRead(on stream: AsyncStream<Void>) { heldMedia = stream }
        func enablePaneCopy() { expectsPaneCopy = true }
        func response(_ request: URLRequest, _ limit: Int) async throws -> Data {
            requestCount += 1
            if writableChild, let result = try replyToChildUpload(request, limit: limit) { return result }
            if limitsNextListing, request.httpMethod == "GET", request.url?.path == "/drive/v3/files" {
                limitsNextListing = false
                throw GoogleDriveFailure.rateLimitedFor(seconds: 37)
            }
            if request.url?.query == "alt=media" {
                fileMediaReads += 1
                if unretainRevisionAfterBody, request.url?.path == "/drive/v3/files/text_fixture/revisions/revision_saved" {
                    unretainRevisionAfterBody = false
                    revisionNoLongerRetained = true
                }
                if changeHeadOnCurrentRead, request.url?.path == "/drive/v3/files/text_fixture" { headChanged = true }
                if let heldMedia {
                    self.heldMedia = nil
                    for await _ in heldMedia { break }
                }
            }
            if revisionNoLongerRetained, request.url?.path == "/drive/v3/files/text_fixture/revisions/revision_saved",
               request.url?.query != "alt=media" {
                return Data(#"{"id":"revision_saved","mimeType":"text/plain","keepForever":false}"#.utf8)
            }
            if let savedVersionBytes, let url = request.url, url.scheme == "https", url.host == "www.googleapis.com",
               request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated",
               var reply = try OperationAccessRecoveryVerification.driveFixtureRevisionResponse(url, fileID: "text_fixture",
                    limit: limit, bytes: savedVersionBytes) {
                if url.query == "alt=media", corruptSavedVersion {
                    corruptSavedVersion = false
                    reply[0] ^= 1
                }
                return reply
            }
            if request.httpMethod == "PATCH" {
                guard request.url?.host == "www.googleapis.com", request.url?.path == "/drive/v3/files/text_fixture",
                      request.value(forHTTPHeaderField: "Authorization") == "Bearer generated", limit == 4_096,
                      let data = request.httpBody, try JSONDecoder().decode([String: Bool].self, from: data) == ["starred": true] else {
                    throw Failure.invalid
                }
                starWrites += 1
                starred = true
                return Data(#"{"id":"text_fixture","starred":true}"#.utf8)
            }
            let second = secondDownload ? Self.secondDownloadRow : nil
            if let url = request.url, url.host == "www.googleapis.com",
               request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" {
                let id = "published_fixture_\(created.count)"
                if request.httpMethod == "GET", url.path == "/drive/v3/files/generateIds" {
                    return try JSONSerialization.data(withJSONObject: ["ids": [expectsPaneCopy ? "pane_copy_fixture" : id], "space": "drive"])
                }
                if request.httpMethod == "POST", url.path == "/upload/drive/v3/files", expectsPaneCopy {
                    expectsPaneCopy = false
                    try recordPaneCopy(request)
                    return Data(#"{"id":"pane_copy_fixture"}"#.utf8)
                }
                if request.httpMethod == "GET", url.path == "/drive/v3/files/pane_copy_fixture", let paneCopy {
                    if url.query == "alt=media" {
                        let bytes = OperationAccessRecoveryVerification.driveFixtureBody
                        guard limit == bytes.count else { throw Failure.invalid }
                        paneCopyVerified = true
                        return bytes
                    }
                    return try JSONSerialization.data(withJSONObject: paneCopy)
                }
                if request.httpMethod == "POST", url.path == "/drive/v3/files" {
                    guard created.count < 3, let body = request.httpBody,
                          var item = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                          item["id"] as? String == id, item["name"] as? String != nil,
                          item["parents"] as? [String] == ["root_fixture"],
                          item["mimeType"] as? String == "application/vnd.google-apps.folder",
                          let marker = (item["appProperties"] as? [String: String])?["traverseDraftCopy"],
                          UUID(uuidString: marker) != nil else { throw Failure.invalid }
                    item["version"] = "1"
                    item["ownedByMe"] = true
                    item["trashed"] = false
                    item["isAppAuthorized"] = true
                    created.append(item)
                    if failNextCreatedFolder {
                        failNextCreatedFolder = false
                        unconfirmedFolderID = id
                    }
                    return try JSONSerialization.data(withJSONObject: ["id": id])
                }
                if let unconfirmedFolderID, request.httpMethod == "GET", url.path == "/drive/v3/files/" + unconfirmedFolderID {
                    throw GoogleDriveFailure.serviceUnavailable
                }
                if request.httpMethod == "GET", let item = created.first(where: {
                    ($0["id"] as? String).map { url.path == "/drive/v3/files/" + $0 } == true
                }) {
                    return try JSONSerialization.data(withJSONObject: item)
                }
                if let second, request.httpMethod == "GET", url.path == "/drive/v3/files/second_download_fixture" {
                    if url.query == "alt=media" {
                        guard limit == OperationAccessRecoveryVerification.secondDriveFixtureBody.count else { throw Failure.invalid }
                        return OperationAccessRecoveryVerification.secondDriveFixtureBody
                    }
                    return try JSONSerialization.data(withJSONObject: second)
                }
            }
            let existing = try OperationAccessRecoveryVerification.driveFixtureResponse(request, limit, starred: starred)
            if headChanged, request.url?.path == "/drive/v3/files/text_fixture", request.url?.query != "alt=media",
               var metadata = try JSONSerialization.jsonObject(with: existing) as? [String: Any] {
                metadata["headRevisionId"] = "revision_replaced"
                return try JSONSerialization.data(withJSONObject: metadata)
            }
            if !created.isEmpty || second != nil || paneCopy != nil, let url = request.url, url.path == "/drive/v3/files",
               URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value
                == "'root_fixture' in parents and trashed = false",
               let list = try JSONSerialization.jsonObject(with: existing) as? [String: [[String: Any]]], let files = list["files"] {
                return try JSONSerialization.data(withJSONObject: ["files": files + created + [second, paneCopy].compactMap { $0 }])
            }
            return existing
        }

        private func recordPaneCopy(_ request: URLRequest) throws {
            guard paneCopy == nil else { throw Failure.invalid }
            paneCopy = try Self.checkedMultipartUpload(request, id: "pane_copy_fixture", parent: "root_fixture", name: "Sample copy.txt")
        }

        fileprivate static func checkedMultipartUpload(_ request: URLRequest, id: String, parent: String, name: String,
                                                       bytes: Data = OperationAccessRecoveryVerification.driveFixtureBody) throws -> [String: Any] {
            guard request.url?.query?.contains("uploadType=multipart") == true,
                  let contentType = request.value(forHTTPHeaderField: "Content-Type"),
                  let boundary = contentType.components(separatedBy: "boundary=").last, let data = request.httpBody,
                  let head = data.range(of: Data("\r\n\r\n".utf8)),
                  let middle = data.range(of: Data("\r\n--\(boundary)\r\n".utf8), in: head.upperBound..<data.endIndex),
                  var declared = try JSONSerialization.jsonObject(with: data[head.upperBound..<middle.lowerBound]) as? [String: Any],
                  declared["id"] as? String == id, declared["parents"] as? [String] == [parent],
                  declared["name"] as? String == name, declared["mimeType"] as? String == "application/octet-stream",
                  let mark = (declared["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: mark) != nil
            else { throw Failure.invalid }
            var expected = Data("Content-Type: application/octet-stream\r\n\r\n".utf8)
            expected.append(bytes)
            expected.append(Data("\r\n--\(boundary)--\r\n".utf8))
            guard data[middle.upperBound...] == expected else { throw Failure.invalid }
            declared["version"] = "1"
            declared["ownedByMe"] = true
            declared["trashed"] = false
            declared["isAppAuthorized"] = true
            declared["size"] = String(bytes.count)
            declared["capabilities"] = ["canDownload": true]
            return declared
        }

        private func replyToChildUpload(_ request: URLRequest, limit: Int) throws -> Data? {
            guard let url = request.url else { throw Failure.invalid }
            if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
                return Data("{\"access_token\":\"generated\",\"token_type\":\"Bearer\",\"scope\":\"\(GoogleDriveAccountConsent.scope)\",\"expires_in\":120}".utf8)
            }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated"
            else { throw Failure.invalid }
            let path = url.path
            if request.httpMethod == "POST", path == "/drive/v3/files" {
                childUploadWrites += 1
                guard droppedChildFolder == nil, !childIsMoved, let body = request.httpBody,
                      var metadata = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      metadata["id"] as? String == "uploaded_folder_fixture", metadata["parents"] as? [String] == ["child_fixture"],
                      metadata["name"] as? String == "Nested Documents", metadata["mimeType"] as? String == "application/vnd.google-apps.folder",
                      let marker = (metadata["appProperties"] as? [String: String])?["traverseDraftCopy"], UUID(uuidString: marker) != nil
                else { throw Failure.invalid }
                metadata["version"] = "1"
                metadata["ownedByMe"] = true
                metadata["trashed"] = false
                metadata["isAppAuthorized"] = true
                metadata["capabilities"] = ["canAddChildren": true]
                droppedChildFolder = metadata
                return Data(#"{"id":"uploaded_folder_fixture"}"#.utf8)
            }
            if request.httpMethod == "POST", path == "/upload/drive/v3/files" {
                childUploadWrites += 1
                guard !childIsMoved else { throw Failure.invalid }
                if childUpload == nil {
                    childUpload = try Self.checkedMultipartUpload(request, id: "uploaded_child_fixture", parent: "child_fixture", name: "Inside.txt")
                    return Data(#"{"id":"uploaded_child_fixture"}"#.utf8)
                }
                guard droppedChildFolder != nil, droppedFolderFile == nil else { throw Failure.invalid }
                droppedFolderFile = try Self.checkedMultipartUpload(request, id: "uploaded_folder_file", parent: "uploaded_folder_fixture", name: "Leaf.txt")
                return Data(#"{"id":"uploaded_folder_file"}"#.utf8)
            }
            guard request.httpMethod == "GET" else { return nil }
            if path == "/drive/v3/files/root" {
                return Data(#"{"id":"root_fixture","name":"Generated Drive","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"ownedByMe":true,"capabilities":{"canAddChildren":true}}"#.utf8)
            }
            if path == "/drive/v3/files/child_fixture" {
                let parent = childIsMoved ? "different_folder" : "root_fixture"
                return Data(#"{"id":"child_fixture","name":"Generated Child","mimeType":"application/vnd.google-apps.folder","version":"1","parents":["\#(parent)"],"trashed":false,"ownedByMe":true,"capabilities":{"canAddChildren":true}}"#.utf8)
            }
            if path == "/drive/v3/files/generateIds" {
                let IDs = ["uploaded_child_fixture", "uploaded_folder_fixture", "uploaded_folder_file"]
                guard IDs.indices.contains(childIDsIssued) else { throw Failure.invalid }
                let id = IDs[childIDsIssued]
                childIDsIssued += 1
                return try JSONSerialization.data(withJSONObject: ["ids": [id], "space": "drive"])
            }
            if path == "/drive/v3/files/uploaded_folder_fixture", let droppedChildFolder {
                return try JSONSerialization.data(withJSONObject: droppedChildFolder)
            }
            let upload = path == "/drive/v3/files/uploaded_child_fixture" ? childUpload
                : path == "/drive/v3/files/uploaded_folder_file" ? droppedFolderFile : nil
            if let upload {
                if url.query == "alt=media" {
                    guard limit == OperationAccessRecoveryVerification.driveFixtureBody.count else { throw Failure.invalid }
                    return OperationAccessRecoveryVerification.driveFixtureBody
                }
                return try JSONSerialization.data(withJSONObject: upload)
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value
            if path == "/drive/v3/files" {
                let list: [[String: Any]]
                switch query {
                case "'child_fixture' in parents and trashed = false and name = 'Inside.txt'": list = [childUpload].compactMap { $0 }
                case "'child_fixture' in parents and trashed = false and name = 'Nested Documents'": list = [droppedChildFolder].compactMap { $0 }
                case "'uploaded_folder_fixture' in parents and trashed = false and name = 'Leaf.txt'": list = [droppedFolderFile].compactMap { $0 }
                default: return nil
                }
                return try JSONSerialization.data(withJSONObject: ["files": list])
            }
            return nil
        }

        private static var secondDownloadRow: [String: Any] {
            let bytes = OperationAccessRecoveryVerification.secondDriveFixtureBody
            let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return ["id": "second_download_fixture", "name": "Second.txt", "mimeType": "text/plain", "version": "1",
                "parents": ["root_fixture"], "isAppAuthorized": true, "trashed": false, "capabilities": ["canDownload": true],
                "size": String(bytes.count), "sha256Checksum": sha]
        }
    }

    private nonisolated static func driveFixtureRevisionResponse(_ url: URL, fileID: String, limit: Int,
                                                               bytes: Data = driveFixtureHistoryBody) throws -> Data? {
        let revisionPath = "/drive/v3/files/\(fileID)/revisions"
        guard url.path == revisionPath || url.path == revisionPath + "/revision_saved" else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard !query.contains(where: { $0.name == "supportsAllDrives" }) else { throw Failure.invalid }
        let checksum = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let retained: [String: Any] = ["id": "revision_saved", "mimeType": "text/plain", "keepForever": true,
            "modifiedTime": "2026-11-22T11:00:00Z", "size": String(bytes.count), "md5Checksum": checksum]
        if url.path == revisionPath {
            let unretained: [String: Any] = ["id": "revision_old", "mimeType": "text/plain", "keepForever": false]
            let current: [String: Any] = ["id": "revision_now", "mimeType": "text/plain", "keepForever": false]
            return try JSONSerialization.data(withJSONObject: ["revisions": [unretained, retained, current], "nextPageToken": "generated-next"])
        }
        if query == [.init(name: "alt", value: "media")] {
            guard limit == bytes.count else { throw Failure.invalid }
            return bytes
        }
        return try JSONSerialization.data(withJSONObject: retained)
    }

    private nonisolated static func driveFixtureResponse(_ request: URLRequest, _ limit: Int, starred: Bool) throws -> Data {
        guard let url = request.url, url.scheme == "https", limit <= 128 << 10 else { throw Failure.invalid }
        if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
            return Data("{\"access_token\":\"generated\",\"token_type\":\"Bearer\",\"scope\":\"\(GoogleDriveDesktopPicker.scope)\",\"expires_in\":120}".utf8)
        }
        guard url.host == "www.googleapis.com", (request.httpMethod ?? "GET") == "GET",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer generated" else { throw Failure.invalid }
        if let revisions = try driveFixtureRevisionResponse(url, fileID: "text_fixture", limit: limit) { return revisions }
        if url.query == "alt=media" {
            guard url.path == "/drive/v3/files/text_fixture", limit == driveFixtureBody.count else { throw Failure.invalid }
            return driveFixtureBody
        }
        if url.path == "/drive/v3/files/sheet_fixture/export" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            guard query == [.init(name: "mimeType", value: "text/csv")], limit == GoogleDriveSession.maximumTextBytes else {
                throw Failure.invalid
            }
            return driveFixtureCSV
        }
        let child = #"{"id":"child_fixture","name":"Generated Child","mimeType":"application/vnd.google-apps.folder","version":"1","parents":["root_fixture"],"isAppAuthorized":true,"trashed":false}"#
        let sheet = #"{"id":"sheet_fixture","name":"Generated Sheet","mimeType":"application/vnd.google-apps.spreadsheet","version":"1","parents":["root_fixture"],"isAppAuthorized":true,"trashed":false,"capabilities":{"canDownload":true}}"#
        let revealed = #"{"id":"reveal_fixture","name":"Generated Deep Note.txt","mimeType":"text/plain","version":"1","parents":["child_fixture"],"isAppAuthorized":true,"trashed":false}"#
        let sha = SHA256.hash(data: driveFixtureBody).map { String(format: "%02x", $0) }.joined()
        let text = #"{"id":"text_fixture","name":"Sample.txt","mimeType":"text/plain","version":"1","headRevisionId":"revision_now","createdTime":"2026-11-23T11:00:00.250Z","modifiedTime":"2026-11-23T12:00:00.250Z","parents":["root_fixture"],"isAppAuthorized":true,"trashed":false,"starred":\#(starred),"capabilities":{"canDownload":true,"canCopy":true,"canReadRevisions":true},"size":"\#(driveFixtureBody.count)","quotaBytesUsed":"8192","contentRestrictions":[{"readOnly":true}],"sha256Checksum":"\#(sha)","webViewLink":"https://drive.google.com/file/d/text_fixture/view"}"#
        let json = switch url.path {
        case "/drive/v3/about": #"{"user":{"permissionId":"generated-account"}}"#
        case "/drive/v3/files/root_fixture": #"{"id":"root_fixture","name":"Generated Drive","mimeType":"application/vnd.google-apps.folder","version":"1","isAppAuthorized":true,"trashed":false,"ownedByMe":true,"capabilities":{"canAddChildren":true}}"#
        case "/drive/v3/files/child_fixture": child
        case "/drive/v3/files/text_fixture": text
        case "/drive/v3/files/sheet_fixture": sheet
        case "/drive/v3/files/reveal_fixture": revealed
        case "/drive/v3/files":
            switch URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value {
            case "'root_fixture' in parents and trashed = false", "'root_fixture' in parents and trashed = false and starred = true",
                "'root_fixture' in parents and trashed = false and (mimeType = 'application/vnd.google-apps.folder' or (name contains 'Generated'))":
                "{\"files\":[\(child),\(text),\(sheet)]}"
            case "'child_fixture' in parents and trashed = false", "'child_fixture' in parents and trashed = false and name contains 'Generated Deep Note.txt'",
                "'child_fixture' in parents and trashed = false and (mimeType = 'application/vnd.google-apps.folder' or (name contains 'Generated'))":
                "{\"files\":[\(revealed)]}"
            default: throw Failure.invalid
            }
        default: throw Failure.invalid
        }
        return Data(json.utf8)
    }
}
#endif
