#if DEBUG
import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

@MainActor enum WebDAVRootFileVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        let draftName = "Edited WebDAV.rs"
        let localContents = Data("Local WebDAV upload.\n".utf8)
        let editedContents = Data("fn changed() {\n    println!(\"Edited in Traverse.\");\n}\n".utf8)
        let fixture = GeneratedWebDAVRootFiles(expected: [FilenamePrompt.newFileDefaultName: Data(),
            "Local.txt": localContents, draftName: editedContents])
        let endpoint = try WebDAVServer(address: "https://webdav.example.test/checked/")
        let session = WebDAVSession(generatedRequest: { try await fixture.send($0, statuses: $1, limit: $2) })
        let page = try await session.connectStandard(to: endpoint, username: "generated", appCredential: "application-token",
            allowingRootFolderCreation: true, allowingRootFileCreation: true)
        let local = browser.activeID
        try UIVerification.require(ApplicationWebDAV.shared.installGenerated(session, page: page, in: browser),
            "Open the explicitly opted-in WebDAV root")
        let tab = browser.activeID
        guard let owner = browser.currentWebDAVTab, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let state = root.appendingPathComponent("webdav-file-activity", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = WebDAVFileCopyHistory.standardRoot(stateDirectory: state)
        owner.fileCopyHistoryForVerification = history
        owner.folderHistoryForVerification = WebDAVFolderHistory(stateDirectory: state)
        let localFile = root.appendingPathComponent("source/Local.txt")
        try await Task.detached { try localContents.write(to: localFile, options: .withoutOverwriting) }.value
        owner.uploadSourceForVerification = localFile
        let previousPrompt = browser.operationNamePrompt
        browser.operationNamePrompt = nil
        defer { browser.operationNamePrompt = previousPrompt }
        window.makeKey()
        browser.focusBrowserContent()
        let create = #selector(BrowserViewController.createTextFile(_:))
        let upload = #selector(BrowserViewController.uploadWebDAVFileCopy(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let createItem = BrowserMenus.commandItem(create, in: menu), let uploadItem = BrowserMenus.commandItem(upload, in: menu)
        else { throw Failure.missingButton }
        try UIVerification.require(browser.validateMenuItem(createItem) && browser.validateMenuItem(uploadItem)
            && owner.canReceiveLocalPaneFiles(1) && !owner.canReceiveLocalPaneFiles(2),
            "Show native New File and a checked single-file upload")

        func submit(_ selector: Selector, _ item: NSMenuItem, button: String, answer: String) async throws {
            try UIVerification.require(NSApp.sendAction(selector, to: browser, from: item), "Send the native WebDAV command")
            try await UIVerification.waitUntil("Open the WebDAV name review") { find(button, in: window.attachedSheet?.contentView) != nil }
            guard let choice = find(answer, in: window.attachedSheet?.contentView) else { throw Failure.missingButton }
            choice.performClick(nil)
            try await UIVerification.waitUntil("Settle the WebDAV command") { !owner.isLoading && window.attachedSheet == nil }
        }
        try await submit(create, createItem, button: "Create File", answer: "Cancel")
        try UIVerification.require(await fixture.writes.isEmpty, "Cancelling New File submitted a request")
        try await submit(create, createItem, button: "Create File", answer: "Create File")
        try UIVerification.require(owner.page?.items.contains { $0.name == FilenamePrompt.newFileDefaultName && $0.byteCount == 0 } == true,
            "The empty object was not verified in the visible root")
        try await submit(upload, uploadItem, button: "Upload Copy", answer: "Upload Copy")
        try UIVerification.require(owner.page?.items.contains { $0.name == localFile.lastPathComponent && $0.byteCount == Int64(localContents.count) } == true,
            "The local upload did not verify")

        let editors = ApplicationLocalTextEditors.shared
        let draftFile = root.appendingPathComponent("Generated Local WebDAV Draft")
        let previousEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("editor-history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        editors.previewCopyDestinationForVerification = { _, _ in
            .init(directory: root, name: draftFile.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previousEngine
        }
        window.makeKey()
        browser.focusBrowserContent()
        let edit = #selector(BrowserViewController.editTextInTraverse(_:))
        guard let index = owner.page?.items.firstIndex(where: { $0.name == FilenamePrompt.newFileDefaultName }),
              let command = BrowserMenus.commandItem(edit, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        owner.listing.selectSourceIndex(index)
        try UIVerification.require(browser.validateMenuItem(command) && NSApp.sendAction(edit, to: browser, from: command),
            "Open the selected WebDAV text as an editable local copy")
        try await UIVerification.waitUntil("Settle the checked original and local draft") { !owner.isLoading }
        try UIVerification.require(owner.actionStatus?.contains("Saved a local copy.") == true,
            "The local WebDAV draft did not save: \(owner.actionStatus ?? "no result")")
        try await UIVerification.waitUntil("Open the local WebDAV draft") { editors.documentForVerification(at: draftFile)?.window.surface.textView.isEditable == true }
        guard let document = editors.documentForVerification(at: draftFile), let editor = document.window.window else { throw Failure.invalid }
        try UIVerification.require(document.window.onSaveConnectedOriginal == nil && document.window.cloudDraftButton.title == "Publish to WebDAV…",
            "The draft did not offer only a distinct new WebDAV copy")
        editor.setFrameOrigin(.init(x: -12000, y: -12000))
        editor.makeKeyAndOrderFront(nil)
        try await UIVerification.waitUntil("Generated WebDAV editor is ready") {
            editor.isKeyWindow && document.canCaptureCurrentText && document.window.editableBufferIdentity != nil
        }
        let text = document.window.surface.textView
        text.insertText(String(decoding: editedContents, as: UTF8.self), replacementRange: .init(location: 0, length: text.string.utf16.count))
        try await UIVerification.waitUntil("Recognize Rust in the extensionless draft") {
            document.canCaptureCurrentText && document.window.cloudDraftButton.isEnabled
                && editor.contentView.map { content in
                    UIVerification.viewTree(from: content).contains {
                        ($0 as? NSPopUpButton)?.titleOfSelectedItem == "Rust"
                    }
                } == true
        }
        document.window.cloudDraftButton.performClick(nil)
        try await UIVerification.waitUntil("Review the edited WebDAV filename") { find("Publish Copy", in: editor.attachedSheet?.contentView) != nil }
        guard let content = editor.attachedSheet?.contentView, let approve = find("Publish Copy", in: content),
              let field = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTextField }).first(where: \.isEditable)
        else { throw Failure.missingButton }
        try UIVerification.require(field.stringValue == FilenamePrompt.newFileDefaultName + " Copy.rs",
            "Suggest the detected extension while leaving the name editable")
        field.stringValue = draftName
        field.delegate?.controlTextDidChange?(.init(name: NSControl.textDidChangeNotification, object: field))
        approve.performClick(nil)
        try await UIVerification.waitUntil("Read back the edited WebDAV copy") {
            !document.hasPendingFileWork && !owner.isLoading && owner.page?.items.contains { $0.name == draftName } == true
        }
        document.save()
        try await UIVerification.waitUntil("Preserve ordinary local Save") { !document.isDirty && !document.hasPendingSave }
        let sourceBytes = await Task.detached { OperationAccessFixtureIO.readRegular(localFile, maximum: localContents.count) }.value
        let localDraft = await Task.detached { OperationAccessFixtureIO.readRegular(draftFile, maximum: editedContents.count) }.value
        let (writes, reads, blank) = await (fixture.writes, fixture.readbacks, fixture.contents(FilenamePrompt.newFileDefaultName))
        let expected = [FilenamePrompt.newFileDefaultName, localFile.lastPathComponent, draftName]
        guard let refreshed = owner.page else { throw Failure.invalid }
        let retained = try await session.pendingFileCopies(in: refreshed, history: history)
        try UIVerification.require(writes == expected && Set(reads) == Set(expected) && retained.isEmpty
            && sourceBytes == localContents && localDraft == editedContents && blank == Data(),
            "A creation, readback, local source or original did not match")
        editor.performClose(nil)
        try await UIVerification.waitUntil("Close the generated WebDAV editor") { document.isClosed }
        browser.closeTab(id: tab)
        await ApplicationWebDAV.shared.closeAndDrain()
        try UIVerification.require(browser.activeID == local && !ApplicationWebDAV.shared.hasManagedSession, "Drain the WebDAV browser")
    }

    private actor GeneratedWebDAVRootFiles {
        private let expected: [String: Data]
        private var files: [String: Data] = [:]
        private(set) var writes: [String] = []
        private(set) var readbacks: [String] = []
        func contents(_ name: String) -> Data? { files[name] }

        init(expected: [String: Data]) { self.expected = expected }

        func send(_ request: URLRequest, statuses: Set<Int>, limit: Int) throws -> (Int, Data, String?, String?) {
            let root = "/checked/"
            guard let url = request.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.host == "webdav.example.test", parts.query == nil, parts.fragment == nil,
                  parts.percentEncodedPath.hasPrefix(root),
                  request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated:application-token".utf8).base64EncodedString()
            else { throw WebDAVFailure.differentServer }
            let encodedName = String(parts.percentEncodedPath.dropFirst(root.count))
            guard let name = encodedName.removingPercentEncoding, !name.contains("/") else { throw WebDAVFailure.changed }
            func tag(_ bytes: Data) -> String { "\"verified-\(bytes.count)\"" }
            if request.httpMethod == "PUT" {
                guard files[name] == nil, let bytes = expected[name], request.httpBody == bytes, statuses.isEmpty, limit == 0,
                      request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      request.value(forHTTPHeaderField: "If-Match") == nil else { throw WebDAVFailure.changed }
                files[name] = bytes
                writes.append(name)
                return (201, Data(), tag(bytes), nil)
            }
            if request.httpMethod == "GET" {
                guard let bytes = files[name], limit == bytes.count, statuses == [200],
                      request.value(forHTTPHeaderField: "If-Match") == tag(bytes) else { throw WebDAVFailure.changed }
                readbacks.append(name)
                return (200, bytes, tag(bytes), nil)
            }
            guard request.httpMethod == "PROPFIND", statuses == [207],
                  let body = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }) else { throw WebDAVFailure.changed }
            let collection = "<d:resourcetype><d:collection/></d:resourcetype>"
            let principal = "<d:current-user-principal><d:href>/principals/test/</d:href></d:current-user-principal>"
            func row(_ href: String, _ properties: String) -> String {
                "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop>"
                    + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            func file(_ href: String, bytes: Data) -> String {
                row(href, "<d:resourcetype/><d:getcontentlength>\(bytes.count)</d:getcontentlength><d:getetag>\(tag(bytes))</d:getetag>")
            }
            let rows: String
            switch (name, request.value(forHTTPHeaderField: "Depth")) {
            case ("", "0") where body.contains("<d:resource-id/>"):
                rows = row(root, collection + principal
                    + "<d:resource-id><d:href>urn:uuid:7ca3b4b1-b31e-45c5-b959-2090ca158612</d:href></d:resource-id>"
                    + "<d:current-user-privilege-set><d:privilege><d:bind/></d:privilege></d:current-user-privilege-set>")
            case ("", "0"):
                rows = row(root, principal)
            case ("", "1"):
                rows = row(root, collection) + files.keys.sorted().map { name in
                    file(root + name.replacingOccurrences(of: " ", with: "%20"), bytes: files[name] ?? Data())
                }.joined()
            case (_, "0"):
                guard let bytes = files[name] else { return (404, Data(), nil, nil) }
                rows = file(parts.percentEncodedPath, bytes: bytes)
            default: throw WebDAVFailure.changed
            }
            return (207, Data("<d:multistatus xmlns:d=\"DAV:\">\(rows)</d:multistatus>".utf8), nil, nil)
        }
    }

    private static func find(_ title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        return UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }.first(where: { $0.title == title })
    }

    private enum Failure: Error { case invalid, missingButton }
}
#endif
