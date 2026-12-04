#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CryptoKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

@MainActor enum ScalewayFileVerification {
    enum Journey { case upload, groupedUpload, editor }

    static func run(in browser: BrowserViewController, root: URL, journey: Journey) async throws {
        let project = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        let contents = Data("One generated Scaleway upload.\n".utf8)
        let fixture = GeneratedScalewayUpload(project: project, contents: contents, emptyName: FilenamePrompt.newFileDefaultName)
        let initialSession = S3BucketSession(allowingScalewaySingleFileCreation: true,
            generatedRequest: { try await fixture.send($0, limit: $1) })
        let target = try S3BucketTarget(endpoint: "", bucket: "generated-scaleway-bucket",
            prefix: "Reviewed", region: "fr-par", service: .scaleway)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let initialPage = try await initialSession.connectScaleway(to: target, using: key, projectID: project, permittingFileCreation: true)
        let vault = GeneratedCloudLoginKeychain().objectStorageVault(for: .scaleway)
        let shortcut = try await initialSession.rememberConnection(initialPage, in: vault, nickname: "Generated Scaleway Project")
        await initialSession.disconnect()
        let session = S3BucketSession(allowingScalewaySingleFileCreation: true,
            generatedRequest: { try await fixture.send($0, limit: $1) })
        let page = try await session.connectSaved(shortcut, from: vault, allowingScalewayProject: true)
        let local = browser.activeID
        try require(ApplicationS3Bucket.shared.installGenerated(session, page: page, in: browser, shortcut: shortcut),
            "Open the remembered scoped Scaleway fixture")
        guard let owner = browser.currentS3BucketTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        try require(owner.savedShortcut == shortcut && page.reconnectIdentity.scalewayProjectID == project,
            "Keep the selected project and shortcut in the browser")
        let tab = browser.activeID
        let file = root.appendingPathComponent("source/Scaleway.txt")
        try await Task.detached { try contents.write(to: file, options: .withoutOverwriting) }.value
        let state = root.appendingPathComponent("scaleway-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = S3UploadHistory(stateDirectory: state)
        owner.uploadHistoryForVerification = history
        if journey == .groupedUpload {
            try await verifyGroupedLocalUploads(in: browser, owner: owner, window: window, root: root, fixture: fixture)
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        if journey == .editor {
            try await verifyScalewayDraft(in: browser, owner: owner, window: window, root: root, session: session)
            let (writes, reads) = await (fixture.extraWrites, fixture.extraReadbacks)
            try require(writes == [.edited] && reads == writes && !owner.hasUploadActivity,
                "Verify only the edited Scaleway copy and retain the original")
            browser.closeTab(id: tab)
            await ApplicationS3Bucket.shared.closeAndDrain()
            return
        }
        owner.localUploadsForVerification = [file]
        let previousPrompt = browser.operationNamePrompt
        browser.operationNamePrompt = nil
        defer { browser.operationNamePrompt = previousPrompt }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadS3File(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        let newFile = #selector(BrowserViewController.createTextFile(_:))
        guard let command = BrowserMenus.commandItem(action, in: menu),
              let create = BrowserMenus.commandItem(newFile, in: menu) else { throw Failure.missingButton }
        try require(command.title == "Upload to Scaleway…", "Use the short Scaleway upload command")
        try require(browser.validateMenuItem(command) && !owner.canUploadFile
            && !owner.canImportLocalCopies && !owner.canUploadLocalFolder && !owner.canCreateFolder
            && owner.canCreateTextFile && browser.validateMenuItem(create),
            "Show the checked Scaleway file commands without enabling general S3 writes")
        try require(browser.statusContext.stringValue.contains("Reviewed/"), "Show the checked prefix")

        try require(NSApp.sendAction(newFile, to: browser, from: create), "Dispatch the native Scaleway New File command")
        try await wait("Open the native Scaleway New File review") { find("Create File", in: window.attachedSheet?.contentView) != nil }
        guard let createFile = find("Create File", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        createFile.performClick(nil)
        try await wait("Verify the empty Scaleway object") {
            !owner.isLoading && owner.page?.items.contains { $0.name == FilenamePrompt.newFileDefaultName && $0.byteCount == 0 } == true
        }
        let (emptyWrites, emptyReads) = await (fixture.emptyWrites, fixture.emptyReads)
        try require(emptyWrites == 1 && emptyReads == 1 && !owner.hasUploadActivity, "Check the published empty object by version once")
        try await verifyScalewayAdditionalCopies(in: browser, owner: owner, window: window, source: file, fixture: fixture)
        browser.operationNamePrompt = nil
        guard let initialIndex = owner.page?.items.firstIndex(where: { $0.name == GeneratedScalewayUpload.historyName }) else {
            throw Failure.invalid
        }
        owner.listing.selectSourceIndex(initialIndex)
        let versionsAction = #selector(BrowserViewController.showS3VersionHistory(_:))
        let versionsMenu = BrowserMenus.menu(.file, target: browser)
        guard let versions = BrowserMenus.commandItem(versionsAction, in: versionsMenu) else { throw Failure.missingButton }
        owner.versionChoiceForVerification = { report, _ in
            guard report.canCompareCurrentText, let row = report.entries.first(where: \.canReadText) else { return nil }
            return .init(id: row.id, action: .compare)
        }
        defer { owner.versionChoiceForVerification = nil; owner.versionCopyChoiceForVerification = nil }
        try require(browser.validateMenuItem(versions) && NSApp.sendAction(versionsAction, to: browser, from: versions),
            "Open Scaleway Version History for the selected name")
        try await wait("Settle the Scaleway version comparison") { !owner.isLoading }
        try require(owner.notice == "Opened the saved and current Scaleway versions.",
            "The generated Scaleway comparison did not open: \(owner.notice ?? "no result")")
        try await wait("Build the earlier-to-current Scaleway comparison") { owner.verifiedComparison?.changes.isEmpty == false }
        let copyAction = #selector(BrowserViewController.copyEarlierS3Version(_:))
        let copyMenu = BrowserMenus.menu(.file, target: browser)
        guard let copy = BrowserMenus.commandItem(copyAction, in: copyMenu) else { throw Failure.missingButton }
        owner.versionCopyChoiceForVerification = { report, _ in report.entries.first(where: \.canCopyToNewObject)?.id }
        browser.operationNamePrompt = { _, _ in GeneratedScalewayUpload.recoveredName }
        try require(browser.validateMenuItem(copy) && NSApp.sendAction(copyAction, to: browser, from: copy),
            "Dispatch the checked Scaleway earlier-version copy")
        try await wait("Read back the separate Scaleway object") {
            !owner.isLoading && owner.page?.items.contains { $0.name == GeneratedScalewayUpload.recoveredName } == true
        }
        let (historyReads, recoveredWrites) = await (fixture.historyReads, fixture.recoveredWrites)
        try require(historyReads == 2 && recoveredWrites == 1 && !owner.hasUploadActivity
            && owner.page?.items.contains { $0.name == GeneratedScalewayUpload.historyName && $0.byteCount == Int64(GeneratedScalewayUpload.current.count) } == true
            && owner.page?.items.contains { $0.name == FilenamePrompt.newFileDefaultName && $0.byteCount == 0 } == true,
            "The earlier version copy did not preserve the original and retire its verified write")
        browser.operationNamePrompt = nil

        func choose(_ title: String) async throws {
            try require(NSApp.sendAction(action, to: browser, from: command), "Dispatch the Scaleway Upload File command")
            try await wait("Open the native Scaleway name review") {
                find("Upload File", in: window.attachedSheet?.contentView) != nil
            }
            guard let button = find(title, in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
            button.performClick(nil)
        }

        try await choose("Cancel")
        try await wait("Finish the cancelled Scaleway upload") { !owner.isLoading }
        try require(await fixture.puts == 0, "Cancel sent a provider request")
        try await choose("Upload File")
        try await wait("Show the in-progress Scaleway upload") {
            owner.notice == "Uploading and verifying in Scaleway…" && browser.statusContextButton.title == "Stop"
                && !browser.statusContextProgress.isHidden
        }
        await fixture.release.release()
        try await wait("Show the unconfirmed Scaleway upload") {
            !owner.isLoading && owner.hasUploadActivity && browser.statusContextButton.title == "Review…"
        }
        try require(await fixture.puts == 1, "The actual upload action submitted more than one conditional PUT")

        ApplicationS3Bucket.shared.disconnect(owner)
        guard let visit = S3ReconnectVisit(from: browser) else { throw Failure.invalid }
        let readOnly = S3BucketSession(allowingServerChanges: false, generatedRequest: { try await fixture.send($0, limit: $1) })
        let reopened = try await readOnly.connectScaleway(to: target, using: key, projectID: project, matching: visit.identity)
        try require(ApplicationS3Bucket.shared.installGenerated(readOnly, page: reopened, in: browser, replacing: visit),
            "Replace the exact disconnected project with an Activity-only connection")
        guard let cold = browser.currentS3BucketTab else { throw Failure.invalid }
        cold.uploadHistoryForVerification = history
        let review = #selector(BrowserViewController.reviewS3Uploads(_:))
        let readOnlyMenu = BrowserMenus.menu(.file, target: browser)
        guard let activity = BrowserMenus.commandItem(review, in: readOnlyMenu) else { throw Failure.missingButton }
        try require(browser.activeID == tab && !cold.canChooseUploadFile && activity.title == "Scaleway Upload Activity…"
            && !cold.canCreateTextFile && BrowserMenus.commandItem(action, in: readOnlyMenu) == nil && browser.validateMenuItem(activity),
            "Keep Activity and withhold writes after read-only reconnect")
        try require(NSApp.sendAction(review, to: browser, from: activity), "Dispatch Scaleway Upload Activity")
        try await wait("Open Scaleway Upload Activity") {
            find("Check Uploaded File", in: window.attachedSheet?.contentView) != nil
        }
        guard let check = find("Check Uploaded File", in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        check.performClick(nil)
        try await wait("Verify the recorded numbered version after reconnect") {
            !cold.isLoading && cold.notice == "The current Scaleway version matches the local upload record."
        }
        let localBytes = await Task.detached { OperationAccessFixtureIO.readRegular(file, maximum: contents.count) }.value
        let reads = await fixture.versionReads, puts = await fixture.puts
        try require(reads == 1 && puts == 1 && localBytes == contents, "Verify the version without replay and preserve the source")
        browser.closeTab(id: tab)
        await ApplicationS3Bucket.shared.closeAndDrain()
        try require(browser.activeID == local && !ApplicationS3Bucket.shared.hasManagedSession, "Drain the Scaleway session")
        let retained = try await vault.savedShortcuts()
        try require(retained == [shortcut], "Keep the saved project after the tab closes")
    }

    private static func verifyGroupedLocalUploads(in browser: BrowserViewController, owner: S3BucketTabController,
        window: NSWindow, root: URL, fixture: GeneratedScalewayUpload) async throws {
        let names: [GeneratedScalewayUpload.ExtraCopy] = [.groupFirst, .groupSecond]
        let files = names.map { root.appendingPathComponent("source/" + $0.rawValue) }
        try await Task.detached {
            for (index, file) in files.enumerated() {
                try GeneratedScalewayUpload.groupBody(for: names[index]).write(to: file, options: .withoutOverwriting)
            }
        }.value
        let previousPrompt = browser.operationNamePrompt
        browser.operationNamePrompt = nil
        owner.localUploadsForVerification = files
        defer {
            browser.operationNamePrompt = previousPrompt
            owner.localUploadsForVerification = nil
        }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.uploadS3File(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        try require(item.title == "Upload to Scaleway…" && browser.validateMenuItem(item) && owner.canReceiveLocalPaneFiles(2),
            "Admit a checked two-file Scaleway upload from the File menu and local panes")
        try await approveUpload("Cancel", command: item, in: browser, window: window)
        try await wait("Drain the cancelled Scaleway group review") { !owner.isLoading }
        try require(await fixture.extraWrites.isEmpty, "Cancelling a group review issued a Scaleway write")
        try await approveUpload("Upload", command: item, in: browser, window: window)
        try await wait("Verify both Scaleway group uploads") {
            !owner.isLoading && owner.notice == "Verified 2 of 2 uploads."
                && names.allSatisfy { name in owner.page?.items.contains { $0.name == name.rawValue } == true }
        }
        let (writes, readbacks) = await (fixture.extraWrites, fixture.extraReadbacks)
        try require(writes == Set(names) && readbacks == writes && !owner.hasUploadActivity,
            "Both uploads should be checked by version and have no pending record")
        try require(NSApp.sendAction(action, to: browser, from: item), "Submit the same local offer again")
        try await wait("Refuse existing keys without a second review") {
            !owner.isLoading && owner.notice == S3Failure.nameInUse.userMessage
        }
        let finalWrites = await fixture.extraWrites
        try require(window.attachedSheet == nil && !owner.hasUploadActivity && finalWrites == writes,
            "Known occupied keys should not show a review or issue a write")
    }

    private static func approveUpload(_ button: String, command: NSMenuItem, in browser: BrowserViewController,
                                      window: NSWindow) async throws {
        try require(NSApp.sendAction(#selector(BrowserViewController.uploadS3File(_:)), to: browser, from: command),
            "Open one native Scaleway group review")
        try await wait("Open the native two-file review") { find("Upload", in: window.attachedSheet?.contentView) != nil }
        guard let choice = find(button, in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
        choice.performClick(nil)
    }

    private static func verifyScalewayAdditionalCopies(in browser: BrowserViewController, owner: S3BucketTabController,
        window: NSWindow, source: URL, fixture: GeneratedScalewayUpload) async throws {
        let action = #selector(BrowserViewController.duplicateSelection(_:))
        guard let index = owner.page?.items.firstIndex(where: { $0.name == GeneratedScalewayUpload.historyName }) else {
            throw Failure.invalid
        }
        owner.listing.selectSourceIndex(index)
        browser.focusBrowserContent()
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        browser.operationNamePrompt = { _, _ in nil }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "Open the checked Scaleway Duplicate")
        try await wait("Cancel the Scaleway Duplicate") { !owner.isLoading }
        try require(await fixture.extraWrites.isEmpty, "Cancel sent a Scaleway Duplicate")
        browser.operationNamePrompt = { _, _ in GeneratedScalewayUpload.ExtraCopy.duplicate.rawValue }
        try require(NSApp.sendAction(action, to: browser, from: command), "Dispatch one Scaleway Duplicate")
        try await wait("Read back the Scaleway Duplicate") {
            !owner.isLoading && owner.page?.items.contains { $0.name == GeneratedScalewayUpload.ExtraCopy.duplicate.rawValue } == true
        }
        guard let workspace = browser.workspace else { throw Failure.invalid }
        window.makeKey()
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(source.deletingLastPathComponent())),
            "Open a local source pane beside Scaleway")
        let local = workspace.activeBrowser
        local.permitsBackgroundVerification = true
        defer {
            local.closeTab(id: local.activeID)
            workspace.activate(browser, focus: false)
        }
        try await wait("List the local file beside the checked Scaleway prefix") { !local.isLoading && local.rowsByURL[source] != nil }
        local.renderFilePresentation(selection: [source])
        let copy = #selector(BrowserViewController.copyToOtherPane(_:))
        guard let item = BrowserMenus.commandItem(copy, in: BrowserMenus.menu(.file, target: local)) else { throw Failure.missingButton }
        let expected = GeneratedScalewayUpload.ExtraCopy.localPane.rawValue
        browser.operationNamePrompt = { title, _ in title == "Upload File to Scaleway" ? expected : nil }
        let clipboard = local.transferPasteboard.changeCount
        try require(local.validateMenuItem(item) && NSApp.sendAction(copy, to: local, from: item),
            "Copy to the checked Scaleway pane through the File menu")
        try await wait("Verify the local file in the Scaleway pane") {
            !owner.isLoading && owner.page?.items.contains { $0.name == expected } == true
        }
        let writes = await fixture.extraWrites
        let readbacks = await fixture.extraReadbacks
        try require(writes == [.duplicate, .localPane] && readbacks == writes
            && local.transferPasteboard.changeCount == clipboard && !owner.hasUploadActivity,
            "Scaleway did not settle exactly one checked Duplicate and pane upload")
    }

    private static func verifyScalewayDraft(in browser: BrowserViewController, owner: S3BucketTabController,
        window: NSWindow, root: URL, session: S3BucketSession) async throws {
        let editors = ApplicationLocalTextEditors.shared
        let file = root.appendingPathComponent("Generated Scaleway Draft.txt")
        let state = root.appendingPathComponent("scaleway-activity", isDirectory: true)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("editor-history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: root, name: file.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previous
        }
        window.makeKey()
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let page = owner.page, let index = page.items.firstIndex(where: { $0.name == GeneratedScalewayUpload.historyName }) else {
            throw Failure.invalid
        }
        let original = try await session.readEditorDraft(page.items[index], in: page)
        owner.listing.selectSourceIndex(index)
        guard let command = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        try require(browser.validateMenuItem(command) && NSApp.sendAction(action, to: browser, from: command),
            "Open a checked Scaleway draft in Traverse’s editor")
        try await wait("Settle the Scaleway draft read and local write") { !owner.isLoading }
        try require(owner.notice?.contains("Saved a local copy.") == true,
            "The generated Scaleway draft was not saved: \(owner.notice ?? "no result")")
        try await wait("Open the generated local draft") {
            editors.documentForVerification(at: file)?.window.surface.textView.isEditable == true && !owner.isLoading
        }
        guard let document = editors.documentForVerification(at: file), let draftWindow = document.window.window
        else { throw Failure.missingButton }
        let publish = document.window.cloudDraftButton
        try require(document.window.onSaveConnectedOriginal == nil && publish.title.hasPrefix("Publish to Scaleway"),
            "The Scaleway draft did not offer only a distinct checked copy")
        draftWindow.setFrameOrigin(.init(x: -12000, y: -12000))
        let text = document.window.surface.textView
        let contents = String(decoding: GeneratedScalewayUpload.edited, as: UTF8.self)
        try require(Data(text.string.utf8) == original.contents.encoded, "Check the editor text against the selected source")
        text.insertText(contents, replacementRange: .init(location: 0, length: text.string.utf16.count))
        try await wait("Offer edited-copy publication for the current buffer") {
            document.canCaptureCurrentText && document.window.canPublishConnectedDraft?() == true
        }
        guard let capture = document.captureCurrentText(), let identity = capture.editor else { throw Failure.invalid }
        let edited = try TextDocumentValue.edited(capture.text, format: capture.format)
        let name = GeneratedScalewayUpload.ExtraCopy.edited.rawValue
        // This generated pass owns the text buffer and checked App publisher.
        // The native action sheet separately depends on macOS keyboard focus.
        let outcome = try await owner.publishDraft(edited, named: name, of: original) {
            !document.isClosed && document.currentURL == file && document.window.editableBufferIdentity == identity
        }
        try require(outcome == .created && owner.page?.items.contains { $0.name == name } == true,
            "Verify the checked App publication of the actual local editor buffer")
        document.save()
        try await wait("Save the local draft separately") { !document.isDirty && !document.hasPendingSave }
        let local = await Task.detached { OperationAccessFixtureIO.readRegular(file, maximum: 512) }.value
        try require(local == GeneratedScalewayUpload.edited, "Traverse lost the ordinary local Save")
        draftWindow.performClose(nil)
        try await wait("Close the generated editor") { document.isClosed }
    }

    private actor GeneratedScalewayUpload {
        enum ExtraCopy: String, CaseIterable, Sendable {
            case groupFirst = "GroupFirst.txt", groupSecond = "GroupSecond.txt"
            case duplicate = "DuplicateScaleway.txt", edited = "EditedScaleway.txt", localPane = "LocalPaneScaleway.txt"
        }
        static let historyName = "ScalewayHistory.txt"
        static let current = Data("Generated current version.\n".utf8)
        static let recoveredName = "EarlierScaleway.txt"
        static let earlier = Data("Generated earlier version.\n".utf8)
        static let edited = Data("Verified editor copy on Scaleway.\n".utf8)
        static let priorVersion = "generated+prior/0="
        static let priorTag = #""generated-prior""#
        let project: UUID
        let contents: Data
        let release = OperationAccessRecoveryVerification.GeneratedUploadRelease()
        let tag = "\"generated-scaleway-tag\""
        let version = "generated+version/1="
        private var marker: String?
        let emptyName: String
        private var emptyMarker: String?
        private(set) var puts = 0
        private(set) var versionReads = 0
        private(set) var emptyWrites = 0
        private(set) var emptyReads = 0
        private(set) var historyReads = 0
        private(set) var recoveredWrites = 0
        private var recoveredMarker: String?
        private var extraMarkers: [ExtraCopy: String] = [:]
        private(set) var extraWrites: Set<ExtraCopy> = []
        private(set) var extraReadbacks: Set<ExtraCopy> = []

        init(project: UUID, contents: Data, emptyName: String) {
            self.project = project
            self.contents = contents
            self.emptyName = emptyName
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data, [String: String]) {
            guard let url = request.url, let route = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  route.host == "s3.fr-par.scw.cloud", route.scheme == "https",
                  let auth = request.value(forHTTPHeaderField: "Authorization"),
                  auth.contains("Credential=generated-key@\(project.uuidString.lowercased())/"),
                  request.value(forHTTPHeaderField: "x-amz-expected-bucket-owner") == nil
            else { throw S3Failure.unexpectedReply }
            let query = route.queryItems ?? []
            if let name = ExtraCopy.allCases.first(where: { route.percentEncodedPath == "/generated-scaleway-bucket/Reviewed/" + $0.rawValue }) {
                return try extraCopy(name, request: request, query: query, limit: limit)
            }
            switch (request.httpMethod, route.percentEncodedPath) {
            case ("GET", "/"):
                return xml("""
                    <ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Buckets>
                    <Bucket><Name>generated-scaleway-bucket</Name></Bucket></Buckets></ListAllMyBucketsResult>
                    """)
            case ("GET", "/generated-scaleway-bucket") where query.contains(.init(name: "versioning", value: "")):
                return xml("""
                    <VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>
                    """)
            case ("GET", "/generated-scaleway-bucket") where query.contains(.init(name: "versions", value: "")):
                guard query.contains(.init(name: "prefix", value: "Reviewed/" + Self.historyName))
                else { throw S3Failure.changed }
                let key = "Reviewed%2F" + Self.historyName
                func row(_ id: String, size: Int, tag: String, current: Bool) -> String {
                    """
                    <Version><Key>\(key)</Key><VersionId>\(id)</VersionId><IsLatest>\(current)</IsLatest>
                    <LastModified>2026-12-01T01:00:00Z</LastModified><ETag>\(tag)</ETag><Size>\(size)</Size>
                    <StorageClass>STANDARD</StorageClass></Version>
                    """
                }
                return xml("""
                    <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-scaleway-bucket</Name>
                    <Prefix>\(key)</Prefix><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
                    \(row(version, size: Self.current.count, tag: tag, current: true))
                    \(row(Self.priorVersion, size: Self.earlier.count, tag: Self.priorTag, current: false))
                    </ListVersionsResult>
                    """)
            case ("GET", "/generated-scaleway-bucket") where query.contains(.init(name: "prefix", value: "Reviewed/")):
                let row = marker == nil ? ""
                    : "<Contents><Key>Reviewed%2FScaleway.txt</Key><Size>\(contents.count)</Size><ETag>\(tag)</ETag></Contents>"
                let empty = emptyMarker == nil ? ""
                    : "<Contents><Key>Reviewed%2F\(emptyName)</Key><Size>0</Size><ETag>\(tag)</ETag></Contents>"
                let recovered = recoveredMarker == nil ? ""
                    : "<Contents><Key>Reviewed%2F\(Self.recoveredName)</Key><Size>\(Self.earlier.count)</Size><ETag>\(tag)</ETag></Contents>"
                let versions = "<Contents><Key>Reviewed%2F\(Self.historyName)</Key><Size>\(Self.current.count)</Size><ETag>\(tag)</ETag></Contents>"
                let copies = ExtraCopy.allCases.filter { extraMarkers[$0] != nil }.map {
                    "<Contents><Key>Reviewed%2F\($0.rawValue)</Key><Size>\(data(for: $0).count)</Size><ETag>\(tag)</ETag></Contents>"
                }.joined()
                return xml("""
                    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>generated-scaleway-bucket</Name>
                    <Prefix>Reviewed%2F</Prefix><Delimiter>%2F</Delimiter><EncodingType>url</EncodingType>
                    <IsTruncated>false</IsTruncated>\(row)\(empty)\(recovered)\(versions)\(copies)</ListBucketResult>
                    """)
            case ("PUT", "/generated-scaleway-bucket/Reviewed/Scaleway.txt"):
                guard puts == 0, query.isEmpty, limit == 0, request.httpBody == contents,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*", auth.contains("if-none-match"),
                      request.value(forHTTPHeaderField: "If-Match") == nil,
                      let publication = request.value(forHTTPHeaderField: "x-amz-meta-traverse-publication"),
                      UUID(uuidString: publication) != nil else { throw S3Failure.unexpectedReply }
                puts += 1
                marker = publication
                try await release.waitForRelease()
                throw S3Failure.unavailable
            case ("HEAD", "/generated-scaleway-bucket/Reviewed/Scaleway.txt"),
                 ("GET", "/generated-scaleway-bucket/Reviewed/Scaleway.txt"):
                guard let marker else { return (404, Data(), [:]) }
                let headers = ["ETag": tag, "Content-Length": String(contents.count), "x-amz-version-id": version,
                    "x-amz-meta-traverse-publication": marker]
                if request.httpMethod == "HEAD", query.isEmpty, limit == 0 { return (200, Data(), headers) }
                guard request.httpMethod == "GET", route.percentEncodedQuery == "versionId=generated%2Bversion%2F1%3D",
                      request.value(forHTTPHeaderField: "If-Match") == tag, limit == contents.count else { throw S3Failure.unexpectedReply }
                versionReads += 1
                return (200, contents, headers)
            case ("PUT", "/generated-scaleway-bucket/Reviewed/" + emptyName):
                guard emptyWrites == 0, query.isEmpty, limit == 0, request.httpBody == Data(),
                      request.value(forHTTPHeaderField: "If-None-Match") == "*", auth.contains("if-none-match"),
                      request.value(forHTTPHeaderField: "Content-Type") == "text/plain; charset=utf-8",
                      let publication = request.value(forHTTPHeaderField: "x-amz-meta-traverse-publication"),
                      UUID(uuidString: publication) != nil else { throw S3Failure.unexpectedReply }
                emptyWrites += 1
                emptyMarker = publication
                return (200, Data(), ["ETag": tag, "x-amz-version-id": version])
            case ("HEAD", "/generated-scaleway-bucket/Reviewed/" + Self.historyName),
                 ("GET", "/generated-scaleway-bucket/Reviewed/" + Self.historyName):
                let old = query == [.init(name: "versionId", value: Self.priorVersion)]
                let get = request.httpMethod == "GET"
                let tag = old ? Self.priorTag : self.tag
                let version = old ? Self.priorVersion : self.version
                let data = old ? Self.earlier : Self.current
                guard (query.isEmpty || query == [.init(name: "versionId", value: version)]),
                      request.value(forHTTPHeaderField: "If-Match") == tag, limit == (get ? data.count : 0)
                else { throw S3Failure.changed }
                if get, old { historyReads += 1 }
                return (200, get ? data : Data(), ["ETag": tag, "Content-Length": String(data.count),
                    "x-amz-version-id": version])
            case ("HEAD", "/generated-scaleway-bucket/Reviewed/" + emptyName),
                 ("GET", "/generated-scaleway-bucket/Reviewed/" + emptyName):
                guard limit == 0, let emptyMarker else { throw S3Failure.unexpectedReply }
                if request.httpMethod == "GET" {
                    guard query == [.init(name: "versionId", value: version)], request.value(forHTTPHeaderField: "If-Match") == tag
                    else { throw S3Failure.unexpectedReply }
                    emptyReads += 1
                } else if !query.isEmpty { throw S3Failure.unexpectedReply }
                return (200, Data(), ["ETag": tag, "Content-Length": "0", "x-amz-version-id": version,
                    "x-amz-meta-traverse-publication": emptyMarker])
            case ("PUT", "/generated-scaleway-bucket/Reviewed/" + Self.recoveredName):
                guard recoveredWrites == 0, query.isEmpty, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      auth.contains("if-none-match"), request.httpBody == Self.earlier,
                      let value = request.value(forHTTPHeaderField: "x-amz-meta-traverse-publication"), UUID(uuidString: value) != nil
                else { throw S3Failure.changed }
                recoveredWrites += 1
                recoveredMarker = value
                return (200, Data(), ["ETag": tag, "x-amz-version-id": version])
            case ("HEAD", "/generated-scaleway-bucket/Reviewed/" + Self.recoveredName),
                 ("GET", "/generated-scaleway-bucket/Reviewed/" + Self.recoveredName):
                guard let recoveredMarker else { return (404, Data(), [:]) }
                let headers = ["ETag": tag, "Content-Length": String(Self.earlier.count), "x-amz-version-id": version,
                    "x-amz-meta-traverse-publication": recoveredMarker]
                if request.httpMethod == "HEAD", query.isEmpty, limit == 0 { return (200, Data(), headers) }
                guard request.httpMethod == "GET", query == [.init(name: "versionId", value: version)],
                      request.value(forHTTPHeaderField: "If-Match") == tag, limit == Self.earlier.count else { throw S3Failure.changed }
                return (200, Self.earlier, headers)
            default:
                throw S3Failure.unexpectedReply
            }
        }

        nonisolated static func groupBody(for copy: ExtraCopy) -> Data { Data("Generated \(copy.rawValue) bytes.\n".utf8) }

        private func data(for copy: ExtraCopy) -> Data {
            switch copy {
            case .duplicate: Self.current
            case .edited: Self.edited
            case .localPane: contents
            case .groupFirst, .groupSecond: Self.groupBody(for: copy)
            }
        }

        private func extraCopy(_ copy: ExtraCopy, request: URLRequest, query: [URLQueryItem], limit: Int)
            throws -> (Int, Data, [String: String]) {
            let data = data(for: copy)
            if request.httpMethod == "PUT" {
                guard query.isEmpty, limit == 0, request.httpBody == data,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      let marker = request.value(forHTTPHeaderField: "x-amz-meta-traverse-publication"), UUID(uuidString: marker) != nil,
                      extraWrites.insert(copy).inserted else { throw S3Failure.unexpectedReply }
                extraMarkers[copy] = marker
                return (200, Data(), ["ETag": tag, "x-amz-version-id": version])
            }
            guard let marker = extraMarkers[copy] else { return (404, Data(), [:]) }
            let headers = ["ETag": tag, "Content-Length": String(data.count), "x-amz-version-id": version,
                "x-amz-meta-traverse-publication": marker]
            if request.httpMethod == "HEAD", query.isEmpty, limit == 0 { return (200, Data(), headers) }
            guard request.httpMethod == "GET", query == [.init(name: "versionId", value: version)], limit == data.count,
                  request.value(forHTTPHeaderField: "If-Match") == tag,
                  extraReadbacks.insert(copy).inserted else { throw S3Failure.unexpectedReply }
            return (200, data, headers)
        }

        private func xml(_ body: String) -> (Int, Data, [String: String]) { (200, Data(body.utf8), [:]) }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        try UIVerification.require(condition, message)
    }

    private static func wait(_ stage: String, _ condition: () -> Bool) async throws {
        try await UIVerification.waitUntil(stage, condition: condition)
    }

    private static func find(_ title: String, in root: NSView?) -> NSButton? {
        guard let root else { return nil }
        return UIVerification.viewTree(from: root).compactMap { $0 as? NSButton }.first { $0.title == title }
    }

    private enum Failure: Error { case invalid, missingButton }
}
#endif
