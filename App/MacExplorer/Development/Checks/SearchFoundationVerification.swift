#if DEBUG
import AppKit
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import FileMemory
@_spi(ApplicationOwnership) import LocalStorage
import Search

/// Generated native fixtures only. The real index lifecycle check is explicitly
/// scoped to the owned fixture; it never issues a Mac-wide/personal-file query.
@MainActor
enum SearchFoundationVerification {
    static func run(in testRoot: URL) async throws -> [String] {
        guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"],
              testRoot.standardizedFileURL == URL(fileURLWithPath: declared, isDirectory: true).standardizedFileURL,
              testRoot.standardizedFileURL == testRoot.resolvingSymlinksInPath().standardizedFileURL,
              testRoot.pathComponents.contains(".build") else {
            throw UIVerification.Failure(message: "Search verification requires its explicit unredirected fixture root.")
        }
        let owned = testRoot.appendingPathComponent("search-native-\(UUID().uuidString)", isDirectory: true)
        let named = owned.appendingPathComponent("nested/FILE_SENTINEL_713842-Café.txt")
        let bodyOnly = owned.appendingPathComponent("ordinary.txt")
        let literal = owned.appendingPathComponent("literal*?.txt")
        let nextFolder = owned.appendingPathComponent("next-folder", isDirectory: true)
        let openReady = owned.appendingPathComponent("open-ready.txt")
        let openReplaced = owned.appendingPathComponent("open-replaced.txt")
        let openMissing = owned.appendingPathComponent("open-missing.txt")
        let openChanged = owned.appendingPathComponent("open-changed.txt")
        let openAlias = owned.appendingPathComponent("open-alias.txt")
        let openSpecial = owned.appendingPathComponent("open-special")
        let recordedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let openBody = "Generated Open candidate\n"
        try await Task.detached {
            let manager = FileManager()
            try manager.createDirectory(at: owned, withIntermediateDirectories: false)
            try manager.createDirectory(at: named.deletingLastPathComponent(), withIntermediateDirectories: false)
            try manager.createDirectory(at: nextFolder, withIntermediateDirectories: false)
            try Data("mac-explorer-native-search-fixture-v1".utf8).write(to: owned.appendingPathComponent(".fixture-owner"), options: .withoutOverwriting)
            try Data("Generated body\n".utf8).write(to: named, options: .withoutOverwriting)
            try Data("BODY_SENTINEL_947168\n".utf8).write(to: bodyOnly, options: .withoutOverwriting)
            try Data("Literal wildcard filename\n".utf8).write(to: literal, options: .withoutOverwriting)
            try Data("Next folder\n".utf8).write(to: nextFolder.appendingPathComponent("next.txt"), options: .withoutOverwriting)
            for index in 0..<100 {
                try Data("Generated scroll fixture\n".utf8).write(to: owned.appendingPathComponent("ordinary-scroll-\(index).txt"), options: .withoutOverwriting)
            }
            for url in [openReady, openReplaced, openMissing, openChanged] {
                try Data(openBody.utf8).write(to: url, options: .withoutOverwriting)
            }
            try FileManager().setAttributes([.creationDate: recordedDate, .modificationDate: recordedDate], ofItemAtPath: openReady.path)
            let aliasData = try openReady.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(aliasData, to: openAlias)
            guard mkfifo(openSpecial.path, 0o600) == 0 else { throw UIVerification.Failure(message: "Could not create owned special-file Open fixture") }
        }.value

        let settings = BrowserSettings(persist: false)
        settings.autoRefreshFolders = false
        let windowController = BrowserWindowController(settings: settings)
        let browser = windowController.browser
        browser.folderAccess = FolderAccessController(stateDirectory: nil)
        guard await browser.folderAccess.acceptChosenFolder(owned) != nil else {
            throw UIVerification.Failure(message: "Could not admit the generated Search folder for checked editor access")
        }
        browser.pinsController = BrowserPinsController(stateDirectory: nil)
        browser.permitsBackgroundVerification = true
        let privatePasteboard = NSPasteboard.withUniqueName()
        browser.transferPasteboard = privatePasteboard
        var copiedURLs: [URL] = []
        var copiedText: String?
        browser.clipboardWriter = { text, urls in copiedText = text; copiedURLs = urls; return .failed }
        defer { privatePasteboard.releaseGlobally() }
        _ = browser.view
        guard let window = windowController.window else { throw UIVerification.Failure(message: "Search verification has no controlled native window") }
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 900, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        defer { window.close() }
        browser.tabs[browser.activeIndex].navigate(to: .directory(owned))
        browser.loadLocation()
        defer { browser.metadataSearch.cancel(restoreFolder: false); browser.suspendBrowser() }
        try await settled(browser)
        let search = browser.metadataSearch
        try require(browser.canModifyCurrentFolder, "Controlled ordinary fixture could not establish baseline command admission")
        search.show()
        search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "FILE_SENTINEL_713842"
        try require(!search.isShowingResults && !search.hasActiveSession,
                    "Showing/typing in the search strip issued a query")
        try require(search.queryField.maximumRecents == 0 && search.queryField.recentsAutosaveName == nil
                    && search.queryField.searchMenuTemplate != nil,
                    "Search enabled query-history persistence or omitted its discoverable native scope menu")
        browser.tabs[browser.activeIndex].filter = "ordinary"
        browser.requestOrdering()
        try await settled(browser)
        browser.renderFilePresentation(selection: [bodyOnly])
        browser.view.layoutSubtreeIfNeeded()
        browser.restoreFileScrollOffset(400)
        browser.restoringScroll = false
        browser.saveViewState()
        let originalState = browser.tabs[browser.activeIndex].state
        try require(originalState.scrollOffset > 100, "Owned folder fixture did not establish a meaningful previous scroll offset")
        search.submit()
        try await finished(browser)
        try require(browser.displayedEntries.map(\.url) == [named] && search.isShowingResults,
                    "Recursive native search lost its generated nested filename or reused the loaded-name filter")
        guard let parentColumn = browser.table.tableColumns.first(where: { $0.identifier.rawValue == "searchParent" }),
              let parentCell = browser.tableView(browser.table, viewFor: parentColumn, row: 0) as? NSTableCellView else {
            throw UIVerification.Failure(message: "Search omitted its native containing-folder column")
        }
        try require(!parentColumn.isHidden && parentCell.textField?.stringValue == named.deletingLastPathComponent().path,
                    "Search containing-folder cell reported the base folder instead of the result's actual parent")
        try require(browser.status.stringValue.contains("selected exclusions") && browser.status.toolTip?.contains("hidden items excluded") == true,
                    "Search conflated its intentional hidden-file policy with an unread location")
        try require(browser.currentScrollOffset < 1, "Search inherited the ordinary folder's previous scroll position")
        try require(!browser.canModifyCurrentFolder, "Search result rows were admitted to ambiguous folder mutations")
        try require(browser.tabs[browser.activeIndex].state == originalState
                    && browser.tabs[browser.activeIndex].filter == "ordinary",
                    "Search rewrote the ordinary folder's selection or filter")
        browser.setFileSelection([named])
        browser.fileSelectionDidChange()
        try require(browser.orderedSelectedURLs == [named] && search.resultViewState.selection == [named]
                    && browser.tabs[browser.activeIndex].state == originalState,
                    "Native search selection leaked into the ordinary folder visit")
        browser.copyFileURLs(nil)
        try require(copiedURLs == [named], "Search result Copy lost its selected observed reference")
        browser.copyPath(nil)
        try require(copiedText == named.path, "Search result Copy Path used the base folder instead of the selected result")

        search.queryField.stringValue = "BODY_SENTINEL_947168"
        search.submit()
        try await finished(browser)
        try require(browser.rawEntries.isEmpty && search.coverage?.completion == .completed,
                    "Native metadata search matched generated file-body text")
        try require(browser.overlayTitle.stringValue != "This folder is empty",
                    "Search absence was presented as an empty ordinary folder")

        search.queryField.stringValue = "cafe"
        search.kindPopup.selectItem(at: 1)
        search.datePopup.selectItem(at: 2)
        search.minimumSizeField.stringValue = "1"
        search.maximumSizeField.stringValue = "128"
        search.submit()
        try await finished(browser)
        try require(browser.displayedEntries.map(\.url) == [named], "Native type/date/size or Unicode filename filters failed")
        search.kindPopup.selectItem(at: 0)
        search.datePopup.selectItem(at: 0)
        search.minimumSizeField.stringValue = ""
        search.maximumSizeField.stringValue = ""
        search.queryField.stringValue = "*?"
        search.submit()
        try await finished(browser)
        try require(browser.displayedEntries.map(\.url) == [literal], "Native filename search treated wildcard text as executable query syntax")

        search.queryField.stringValue = "open-"
        search.submit()
        try await finished(browser)
        let openCandidates = Dictionary(uniqueKeysWithValues: browser.displayedEntries.map { ($0.url, $0) })
        guard let readyEntry = openCandidates[openReady], let replacedEntry = openCandidates[openReplaced],
              let missingEntry = openCandidates[openMissing], let changedEntry = openCandidates[openChanged],
              let aliasEntry = openCandidates[openAlias], let specialEntry = openCandidates[openSpecial] else {
            throw UIVerification.Failure(message: "Native search omitted owned Open-validation candidates")
        }
        let openReader = SearchResultOpenReader()
        try require(await openReader.validate(readyEntry) == .ready, "Fresh generated search result was not eligible for observed Open")
        let aliasValidation = await openReader.validate(aliasEntry)
        let specialValidation = await openReader.validate(specialEntry)
        try require(aliasValidation == .unsupported && specialValidation == .unsupported,
                    "Search Open admitted a Finder alias or special file")
        var openCount = 0
        var checkedOpen: LocalTextOpenSelection?
        var checkedFolder: FolderAccessLease?
        search.resultOpenHandler = { entry, observed, access in
            openCount += 1
            checkedOpen = observed.textSelection
            checkedFolder = access.leaseCovering(entry.url.deletingLastPathComponent())
        }
        browser.setFileSelection([openReady])
        browser.fileSelectionDidChange()
        browser.openSelection(nil)
        try await waitUntil { !search.isValidatingResultOpen }
        try require(openCount == 1, "Fresh search-result Open lost its active browser/selection context")
        guard let checkedOpen else {
            throw UIVerification.Failure(message: "Native Search Open lost the checked editor selection")
        }
        try require(checkedFolder?.url == owned, "The checked Search handoff lost its selected folder lease")
        let engine = RecoverableFileOperations(journalDirectory: owned.appendingPathComponent(".search-editor-history"),
            activity: { try ApplicationFileActivity.gate.begin() })
        let opened = try await engine.readLocalTextDocument(at: openReady, matching: checkedOpen)
        try require(opened.token.matchesSelectedObject(checkedOpen), "The checked editor selection did not match its saved source")
        try await Task.detached {
            let manager = FileManager()
            try manager.removeItem(at: openReplaced)
            try manager.createSymbolicLink(at: openReplaced, withDestinationURL: openReady)
            try manager.removeItem(at: openMissing)
            try Data("Generated replacement with deliberately different length\n".utf8).write(to: openChanged, options: .atomic)
        }.value
        try require(await openReader.validate(replacedEntry) == .unsupported, "Search Open followed a result replaced by a symbolic link")
        try require(await openReader.validate(missingEntry) == .missing, "Missing search result was admitted to Open")
        try require(await openReader.validate(changedEntry) == .changed, "Changed result size/mtime was admitted to Open")
        browser.setFileSelection([openReplaced])
        browser.fileSelectionDidChange()
        browser.openSelection(nil)
        try await waitUntil { !search.isValidatingResultOpen }
        try require(openCount == 1, "Stale result replacement reached the native Open handoff")

        try await Task.detached {
            try FileManager().moveItem(at: openReady, to: owned.appendingPathComponent("retained candidate.txt"))
            try Data(openBody.utf8).write(to: openReady, options: .withoutOverwriting)
            try FileManager().setAttributes([.creationDate: recordedDate, .modificationDate: recordedDate], ofItemAtPath: openReady.path)
        }.value
        do {
            _ = try await engine.readLocalTextDocument(at: openReady, matching: checkedOpen)
            throw UIVerification.Failure(message: "The retained Search Open selection adopted a replacement during editor handoff")
        } catch FileOperationFailure.sourceChanged {}
        let stale = await openReader.observe(readyEntry)
        let staleQuickLook = try await browser.fileSystem.prepareQuickLookSelection([readyEntry])
        try require(stale.validation == .changed && stale.textSelection == nil
                    && staleQuickLook.changedItemCount == 1 && staleQuickLook.panelURLs.isEmpty,
                    "A replaced search result reached Open or the Quick Look panel")
        guard case .metadataOnly = try await browser.fileSystem.prepareInlinePreview(readyEntry, asSourceText: true) else {
            throw UIVerification.Failure(message: "A replaced search result reached the text preview")
        }
        search.submit(); try await finished(browser)
        guard let renewed = browser.displayedEntries.first(where: { $0.url == openReady }),
              renewed.byteCount == readyEntry.byteCount, renewed.modifiedAt == readyEntry.modifiedAt,
              renewed.createdAt == readyEntry.createdAt,
              await openReader.validate(renewed) == .ready,
              try await browser.fileSystem.prepareQuickLookSelection([renewed]).panelURLs == [openReady],
              case .sourceText(let document, _, _) = try await browser.fileSystem.prepareInlinePreview(renewed, asSourceText: true),
              document.text == openBody else {
            throw UIVerification.Failure(message: "Running Search again did not bind Open, Preview and Quick Look to the current file")
        }
        guard let freshOpen = await openReader.observe(renewed).textSelection else {
            throw UIVerification.Failure(message: "The fresh Search Open lost its checked editor selection")
        }
        try require(!opened.token.matchesSelectedObject(freshOpen), "A different selected file matched an already-open editor source")

        do {
            let previousEngine = browser.recoverableFileOperations
            let previousHandler = search.resultOpenHandler
            defer {
                browser.recoverableFileOperations = previousEngine
                search.resultOpenHandler = previousHandler
            }
            browser.recoverableFileOperations = engine
            let edited = Set([openReady, openChanged])
            var admittedEdits: [URL] = []
            search.resultOpenHandler = { entry, observation, access in
                if observation.textSelection?.url == entry.url, access.leaseCovering(entry.url.deletingLastPathComponent())?.url == owned {
                    admittedEdits.append(entry.url)
                }
            }
            browser.setFileSelection(edited); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            try require(browser.canEditTextInTraverse, "The two-file Search Edit command was unavailable in the generated view")
            browser.editTextInTraverse(nil)
            try await waitUntil { !search.isValidatingResultOpen }
            try require(admittedEdits == browser.orderedSelectedURLs && Set(admittedEdits) == edited,
                        "Search Edit did not check both selected files in order")
            guard let staleEdit = admittedEdits.last else { throw UIVerification.Failure(message: "Missing generated stale-edit candidate") }
            try await Task.detached { try Data("Changed batch candidate\n".utf8).write(to: staleEdit, options: .atomic) }.value
            admittedEdits.removeAll()
            browser.editTextInTraverse(nil)
            try await waitUntil { !search.isValidatingResultOpen }
            try require(admittedEdits.isEmpty && browser.status.stringValue.contains(SearchOpenValidation.changed.userMessage),
                        "Search Edit dispatched part of a batch after another selected file changed")
        }

        search.cancel()
        try await settled(browser)
        try require(!search.isShowingResults && search.view.isHidden
                    && browser.status.toolTip == nil
                    && browser.tabs[browser.activeIndex].filter == "ordinary"
                    && browser.tabs[browser.activeIndex].state == originalState,
                    "Closing search did not restore the ordinary folder visit")
        var checks = [
            "Native search is explicit-submit only; recursive nested filename results reuse the active surface and reject body-only sentinels",
            "Search has separate selection/filter state, guarded read-only result mutations, private fixture Copy/Copy Path, literal Unicode/wildcard matching and visible type/date/size filters",
            "Close search restores the ordinary folder visit without persisting a query or result list"
        ]
        checks.append("Search Open revalidates metadata off-main, admits a fresh fixture through an owned hook and refuses alias/FIFO/link replacement, missing path and changed size/mtime without launching another app")
        checks.append("An equal-size, equal-date replacement of a generated search result is refused by Open, Preview and Quick Look until a new search observes it")
        checks.append("The checked Search Open selection survives the editor handoff and a different file cannot reuse the existing saved source.")
        checks.append("Explicit Search Edit checks both files and carries their folder grant before dispatch, and refuses the selected batch when a result has changed.")

        // Execute a real MDQuery against this UUID fixture only. `.build` may be
        // Spotlight-excluded: zero indexed matches is an honest accepted outcome.
        search.show()
        search.scopePopup.selectItem(at: 1)
        search.indexedFixtureScope = try SearchScope(root: owned)
        search.queryField.stringValue = "FILE_SENTINEL_713842"
        search.submit()
        try await finished(browser, timeout: 25)
        guard let indexedCoverage = search.coverage else { throw UIVerification.Failure(message: "Fixture index query omitted terminal coverage") }
        try require(indexedCoverage.source == .spotlightIndex && indexedCoverage.requestedRoots == [owned],
                    "Native index qualification escaped its owned fixture scope")
        try require(indexedCoverage.completion == .completed || indexedCoverage.completion == .resultLimit,
                    "Fixture-only MDQuery did not finish its asynchronous gathering lifecycle")
        try require(indexedCoverage.indexedCoverageUnverified && !indexedCoverage.isComplete,
                    "Index completion was presented as complete filesystem coverage")
        try require(browser.rawEntries.allSatisfy { $0.url.path.hasPrefix(owned.path + "/") },
                    "Fixture-only index query exposed an out-of-scope path")
        checks.append("Real asynchronous MDQuery completed in the native app with an explicit owned fixture scope; \(browser.rawEntries.count) indexed matches, filesystem/index coverage remains unverified")
        search.indexedFixtureScope = nil

        search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "FILE_SENTINEL_713842"
        search.submit()
        browser.navigate(to: .directory(nextFolder))
        try await settled(browser)
        try await Task.sleep(for: .milliseconds(100))
        try require(!search.isShowingResults && !search.hasActiveSession
                    && browser.displayedEntries.map(\.name) == ["next.txt"],
                    "Navigation allowed a cancelled search to overwrite the next folder")
        checks.append("Native navigation cancels search generation and rejects late result publication into the next folder")

        browser.navigate(to: .directory(owned))
        try await settled(browser)
        search.show()
        search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "open-ready"
        search.submit()
        try await finished(browser)
        browser.setFileSelection([openReady])
        browser.fileSelectionDidChange()
        var validationStarted = false
        var releaseValidation = false
        search.beforeResultOpenValidation = {
            validationStarted = true
            while !releaseValidation && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        }
        browser.openSelection(nil)
        try await waitUntil { validationStarted }
        browser.navigate(to: .directory(nextFolder))
        releaseValidation = true
        search.beforeResultOpenValidation = nil
        try await settled(browser)
        try await Task.sleep(for: .milliseconds(100))
        try require(openCount == 1 && !search.isValidatingResultOpen && browser.displayedEntries.map(\.name) == ["next.txt"],
                    "A pending search Open survived stale navigation context")
        checks.append("Search Open abandons an in-flight generated validation when browser visit/navigation generation changes")

        browser.navigate(to: .directory(owned))
        try await settled(browser)
        search.show()
        search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "open-ready"
        search.submit()
        try await finished(browser)
        browser.setFileSelection([openReady])
        browser.fileSelectionDidChange()
        let focusVisit = browser.sessionID
        let focusTab = browser.activeID
        var focusValidationStarted = false
        var focusBarrier: CheckedContinuation<Void, Never>?
        defer { focusBarrier?.resume(); focusBarrier = nil; search.beforeResultOpenValidation = nil }
        search.beforeResultOpenValidation = {
            focusValidationStarted = true
            // Deliberately retain this controlled barrier after cancellation,
            // representing a worker that returns only after focus is readmitted.
            await withCheckedContinuation { focusBarrier = $0 }
        }
        browser.openSelection(nil)
        try await waitUntil { focusValidationStarted }
        windowController.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        try require(browser.hasFileCommandFocus && browser.isActiveCommandPane && browser.sessionID == focusVisit
                    && browser.activeID == focusTab && browser.orderedSelectedURLs == [openReady],
                    "Controlled focus return did not retain the intended unchanged browser context")
        focusBarrier?.resume()
        focusBarrier = nil
        search.beforeResultOpenValidation = nil
        try await Task.sleep(for: .milliseconds(100))
        try require(openCount == 1 && !search.isValidatingResultOpen && search.isShowingResults,
                    "A pending search Open regained authority after key-window focus returned")
        browser.openSelection(nil)
        try await waitUntil { !search.isValidatingResultOpen }
        try require(openCount == 2, "Focus loss permanently disabled a fresh explicit search Open")
        checks.append("Controlled real window-controller resignation invalidates delayed search Open even with unchanged visit/selection and readmitted command focus; a fresh explicit Open still succeeds")
        let duplicate = nextFolder.appendingPathComponent(named.lastPathComponent)
        try await Task.detached { try Data("Generated duplicate filename\n".utf8).write(to: duplicate, options: .withoutOverwriting) }.value
        search.queryField.stringValue = "FILE_SENTINEL_713842"
        search.submit(); try await finished(browser)
        try require(Set(browser.displayedEntries.map(\.url)) == [named, duplicate], "Duplicate-name search lost one parent location")
        for row in browser.displayedEntries.indices {
            let cell = browser.tableView(browser.table, viewFor: parentColumn, row: row) as? NSTableCellView
            try require(cell?.textField?.stringValue == browser.displayedEntries[row].url.deletingLastPathComponent().path,
                        "Duplicate result displayed another item's parent")
        }
        browser.setFileSelection([named, duplicate]); browser.fileSelectionDidChange()
        try require(!browser.commandEnabled(#selector(BrowserViewController.openContainingFolder(_:))),
                    "Search admitted a single containing folder for results in different parents")
        browser.openContainingFolder(nil)
        try require(search.isShowingResults && browser.selectedURLs == [named, duplicate],
                    "The refused command changed the visible result selection")
        browser.setFileSelection([duplicate]); browser.fileSelectionDidChange()
        try require(browser.commandEnabled(#selector(BrowserViewController.openContainingFolder(_:))), "Search omitted Open Containing Folder admission")
        browser.openContainingFolder(nil); try await settled(browser)
        try require(!search.isShowingResults && browser.location.directoryURL == nextFolder && parentColumn.isHidden
            && browser.selectedURLs == [duplicate], "Open Containing Folder did not return to ordinary browsing and select the result")
        let peer = nextFolder.appendingPathComponent("Other FILE_SENTINEL_713842.txt")
        try await Task.detached { try Data("Generated peer filename\n".utf8).write(to: peer, options: .withoutOverwriting) }.value
        browser.navigate(to: .directory(owned)); try await settled(browser)
        search.show(); search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "FILE_SENTINEL_713842"
        search.submit(); try await finished(browser)
        try require(Set(browser.displayedEntries.map(\.url)) == [named, duplicate, peer], "Search lost the same-folder peer")
        browser.setFileSelection([duplicate, peer]); browser.fileSelectionDidChange()
        try require(browser.commandEnabled(#selector(BrowserViewController.openContainingFolder(_:))),
                    "Search omitted Open Containing Folder for a same-folder selection")
        browser.openContainingFolder(nil); try await settled(browser)
        try require(!search.isShowingResults && browser.location.directoryURL == nextFolder && parentColumn.isHidden
                    && browser.selectedURLs == [duplicate, peer], "Fresh containing-folder navigation did not keep both results selected")
        checks.append("Open Containing Folder refreshes the parent and restores selected results from one folder. Mixed-parent selections remain in search.")

        let cloud = owned.appendingPathComponent("CloudStorage/Generated Provider", isDirectory: true)
        let cloudMatch = cloud.appendingPathComponent("Nested/Provider Name.json")
        let cloudPeer = cloud.appendingPathComponent("Nested/Second Provider Name.bin")
        let cloudSeparate = cloud.appendingPathComponent("Other/Provider Name.bin")
        let cloudFolder = cloud.appendingPathComponent("Nested/Shared Folder", isDirectory: true)
        let availabilityGroup = (0...FilePropertiesReport.maximumCloudRequestItems).map {
            cloudFolder.appendingPathComponent("Availability \($0).txt")
        }
        let otherProvider = owned.appendingPathComponent("CloudStorage/Other Provider/Provider Name.bin")
        let redirected = owned.appendingPathComponent("redirected-saved-parent", isDirectory: true)
        try await Task.detached {
            for file in [cloudMatch, cloudPeer, cloudSeparate, otherProvider] {
                try FileManager().createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("Generated search metadata fixture\n".utf8).write(to: file, options: .withoutOverwriting)
            }
            try FileManager().createDirectory(at: cloudFolder, withIntermediateDirectories: false)
            for file in availabilityGroup { try Data().write(to: file, options: .withoutOverwriting) }
            try FileManager().createSymbolicLink(at: redirected, withDestinationURL: cloudMatch.deletingLastPathComponent())
        }.value
        let savedReader = PrivateNameEntryReader()
        let savedEntry = try await savedReader.read(cloudMatch)
        try require(savedEntry.url == cloudMatch && savedEntry.kind == .file && savedEntry.hasListedFileIdentity,
                    "Saved Names could not bind the ordinary resident generated file")
        do {
            _ = try await savedReader.read(redirected.appendingPathComponent(cloudMatch.lastPathComponent))
            throw UIVerification.Failure(message: "Saved Names inspected a redirected parent")
        } catch RememberedReferenceFailure.unavailable {}
        browser.navigate(to: .directory(cloud)); try await settled(browser)
        search.show(); search.scopePopup.selectItem(at: 0)
        search.queryField.stringValue = "Provider Name"
        search.submit(); try await finished(browser)
        try require(search.coverage?.root?.path == cloud.path
                    && browser.status.stringValue.hasPrefix("Cloud folder + available subfolders")
                    && Set(browser.displayedEntries.map(\.url)) == [cloudMatch, cloudPeer, cloudSeparate]
                    && !browser.canModifyCurrentFolder,
                    "Cloud filename search escaped its opened folder or exposed file mutation")
        guard let row = browser.rowsByURL[cloudMatch], let workspace = browser.workspace else {
            throw UIVerification.Failure(message: "Cloud search did not publish its generated result")
        }
        let listed = browser.displayedEntries[row]
        let checked = await SearchResultOpenReader().observe(listed, inKnownCloudFolder: true)
        try require(checked.validation == .ready && checked.textSelection == nil,
                    "Resident cloud search could not check Open or gained original Editor authority")
        for selection in [Set([cloudMatch]), Set([cloudMatch, cloudPeer])] {
            browser.setFileSelection(selection); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            let resident = BrowserMenus.fileContextMenu(target: browser)
            try require(resident.item(withTitle: "Cloud Availability…")?.action == #selector(BrowserViewController.showDownloadOptions(_:)),
                        "Resident cloud results could not reach their availability report")
        }
        browser.setFileSelection([cloudMatch]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        workspace.setPreviewEnabled(true)
        try await waitUntil { workspace.preview.state == .previewing && workspace.preview.keyboardFocusTarget is NSTextView }
        guard let source = workspace.preview.keyboardFocusTarget as? NSTextView,
              let scroll = source.enclosingScrollView, let window = source.window, window.makeFirstResponder(source) else {
            throw UIVerification.Failure(message: "The resident cloud preview text could not take native focus")
        }
        let find = #selector(BrowserViewController.focusFilter(_:))
        let filter = BrowserMenus.item("Focus Filter or Search", find, target: browser)
        try require(browser.validateMenuItem(filter) && filter.title == "Find in Preview"
            && browser.canPerformFromInlinePreview(.filter), "The native browser shortcut did not reach the focused Preview")
        try require(NSApp.sendAction(find, to: browser, from: filter), "The browser's native Find command could not be sent")
        try await waitUntil { scroll.isFindBarVisible }
        try require(search.isShowingResults && browser.selectedURLs == [cloudMatch], "Find in Preview changed the current search or selection")
        workspace.setPreviewEnabled(false); browser.focusBrowserContent()
        _ = browser.validateMenuItem(filter)
        try require(filter.title == "Focus Filter or Search" && !browser.canPerformFromInlinePreview(.filter),
                    "A dismissed Preview retained text search authority")
        // Simulate the online-only metadata a provider returns without asking
        // the real filesystem to create or hydrate a placeholder.
        func presentOnlineCloudResult() async throws -> FileEntry {
            guard let row = browser.rowsByURL[cloudMatch], browser.displayedEntries.indices.contains(row),
                  let raw = browser.rawEntries.firstIndex(where: { $0.url == cloudMatch }) else {
                throw UIVerification.Failure(message: "Missing generated cloud result before availability check")
            }
            let current = browser.displayedEntries[row]
            let online = try await Task.detached {
                try InlinePreviewVerification.generatedRow(at: current.url, onlineOnly: true, matching: current)
            }.value
            search.savedNames.rememberFilename([online])
            browser.rawEntries[raw] = online
            browser.displayedEntries[row] = online
            browser.renderFilePresentation(selection: [cloudMatch]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            return online
        }
        let online = try await presentOnlineCloudResult()
        browser.openSelection(nil)
        try await waitUntil {
            workspace.preview.isEnabled && workspace.preview.state == .metadataOnly
                && workspace.preview.contextNameForVerification == online.name
        }
        try require(search.isShowingResults && browser.selectedURLs == [cloudMatch] && workspace.preview.renderedURL == nil,
                    "Opening an online-only cloud result left Search or admitted the file body")
        try require(browser.statusContext.stringValue.hasSuffix("Selected item · Online only"),
                    "The footer did not show the selected file’s checked availability")
        workspace.setPreviewEnabled(false)
        browser.focusBrowserContent()
        let cloudShortcut = browser.cloudAvailabilityShortcut
        try require(cloudShortcut.acceptsFirstResponder && cloudShortcut.toolTip == "Show Download Options",
                    "An online-only selection did not offer its keyboard-reachable toolbar action")
        try require(browser.statusContextButton.title == "Download Options…"
            && browser.statusContextButton.accessibilityLabel() == "Show Download Options",
            "The online-only selection did not expose a direct footer action")
        cloudShortcut.performClick(nil)
        try await waitUntil { workspace.preview.isEnabled && workspace.preview.contextNameForVerification == online.name }
        try require(search.isShowingResults && browser.selectedURLs == [cloudMatch] && workspace.preview.renderedURL == nil,
                    "The cloud footer action left Search, changed the selection, or opened its file body")
        workspace.setPreviewEnabled(false)
        browser.setFileSelection([cloudMatch, cloudPeer]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let sameFolder = BrowserMenus.fileContextMenu(target: browser)
        try require(sameFolder.item(withTitle: "Show Download Options…") != nil
                    && !cloudShortcut.isHidden && cloudShortcut.toolTip == "Show Download Options…",
                    "A same-folder selection with one online-only file lacked its group Download Options")
        browser.setFileSelection([cloudMatch, cloudSeparate]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let otherFolder = BrowserMenus.fileContextMenu(target: browser)
        try require(otherFolder.item(withTitle: "Show Download Options…") == nil
                    && otherFolder.item(withTitle: "Cloud Availability…") == nil && cloudShortcut.isHidden,
                    "Download Options admitted mixed-parent selection")

        func checkAvailableResult(body: String) async throws {
            workspace.setPreviewEnabled(true)
            try await waitUntil { workspace.preview.state == .metadataOnly && workspace.preview.keyboardFocusTargets.count == 2 }
            guard let check = UIVerification.viewTree(from: workspace.preview.view).compactMap({ $0 as? NSButton })
                .first(where: { $0.accessibilityIdentifier() == "preview-check-availability" && !$0.isHidden }) else {
                throw UIVerification.Failure(message: "The generated search result lost Check Availability")
            }
            try await Task.detached {
                let handle = try FileHandle(forWritingTo: cloudMatch)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data(body.utf8))
            }.value
            check.performClick(nil)
            try await waitUntil { workspace.preview.state == .previewing && browser.orderingTask == nil }
        }
        browser.setFileSelection([cloudMatch]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let checkingVisit = browser.sessionID
        let readyText = "{\"status\":\"Generated available version\"}\n"
        try await checkAvailableResult(body: readyText)
        let refreshed = browser.rowsByURL[cloudMatch].map { browser.displayedEntries[$0] }
        try require(refreshed?.isDataless == false && refreshed?.byteCount == Int64(readyText.utf8.count)
            && refreshed == search.savedNames.filenameEntries[cloudMatch]
            && browser.sessionID == checkingVisit && browser.selectedURLs == [cloudMatch] && search.isShowingResults
            && !workspace.preview.canEditSource(from: browser), "Checking availability failed to refresh the same filename result in place")
        try require(browser.statusContext.stringValue.hasSuffix("Selected item · Available on this Mac"),
                    "The footer did not reflect the checked resident result")
        workspace.setPreviewEnabled(false)
        try require(browser.statusContext.stringValue == "Cloud folder",
                    "The selected file’s checked availability outlived its Preview session")
        search.maximumSizeField.stringValue = String(readyText.utf8.count)
        search.submit(); try await finished(browser)
        let filteredOnline = try await presentOnlineCloudResult()
        try await checkAvailableResult(body: readyText + String(repeating: " ", count: 32))
        try require(browser.rowsByURL[cloudMatch].map { browser.displayedEntries[$0] } == filteredOnline
            && browser.status.stringValue.contains("Run Search again"),
            "Availability changed the submitted size filter without a fresh search")
        workspace.setPreviewEnabled(false)
        search.maximumSizeField.stringValue = ""
        browser.navigate(to: .directory(cloudFolder.deletingLastPathComponent())); try await settled(browser)
        for selection in [Set([cloudFolder]), Set([cloudFolder, cloudMatch])] {
            browser.setFileSelection(selection); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            let menu = BrowserMenus.fileContextMenu(target: browser)
            try require(menu.item(withTitle: "Cloud Availability…")?.action == #selector(BrowserViewController.showDownloadOptions(_:))
                && menu.item(withTitle: "Show Download Options") == nil,
                "Folder cloud status took the file-download route or was unavailable")
        }
        browser.setFileSelection([]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let folderMenu = BrowserMenus.fileContextMenu(target: browser)
        try require(folderMenu.item(withTitle: "Cloud Folder Availability…")?.action == #selector(BrowserViewController.showDownloadOptions(_:))
            && folderMenu.item(withTitle: "Show Download Options") == nil
            && cloudShortcut.acceptsFirstResponder && cloudShortcut.toolTip == "Cloud Folder Availability…",
            "The cloud folder background omitted the shallow Properties action from the menu or keyboard-reachable footer")
        browser.navigate(to: .directory(cloudFolder)); try await settled(browser)
        guard let onlineURL = availabilityGroup.first, let onlineRow = browser.rowsByURL[onlineURL] else {
            throw UIVerification.Failure(message: "Missing generated wide cloud selection")
        }
        browser.displayedEntries[onlineRow] = .init(url: onlineURL, name: onlineURL.lastPathComponent, kind: .file, isDataless: true)
        browser.setFileSelection(Set(availabilityGroup)); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let large = BrowserMenus.fileContextMenu(target: browser)
        try require(large.item(withTitle: "Cloud Availability…") != nil && large.item(withTitle: "Show Download Options…") == nil
            && cloudShortcut.toolTip == "Cloud Availability…", "Large cloud selection offered requests or lost its availability report")
        browser.setFileSelection([onlineURL]); browser.fileSelectionDidChange()
        try require(browser.statusContext.stringValue.contains("Selected item online only"),
            "Cloud footer omitted the selected online-only item")
        browser.navigate(to: .directory(owned)); try await settled(browser)
        browser.setFileSelection([]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Folder Availability…") == nil && cloudShortcut.isHidden,
            "An ordinary folder acquired a cloud availability action from its previous location")
        let chosenFolder = try await browser.fileSystem.observeChosenCloudFolder(owned)
        let locations = browser.sidebarRoots.first { $0.title == "Locations" }
        let setup = locations.flatMap { browser.outline.onSidebarLayoutMenu?($0, nil) }
        try require(setup?.item(withTitle: "Open Cloud Folder…")?.action == #selector(BrowserViewController.openCloudFolder(_:))
            && locations?.children?.allSatisfy { $0.title != "Cloud Folder…" && $0.title != "Connect Cloud Storage…" } == true,
            "Cloud setup should be in the Locations header menu")
        browser.navigate(to: .directory(owned), fromCloudChooser: true, cloudFolderObservation: chosenFolder)
        try await settled(browser)
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Folder Availability…") != nil
            && BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Review iCloud Copies…") == nil
            && BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Review iCloud Renames…") == nil
            && BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Review iCloud Moves…") == nil
            && BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Copy Local Files to iCloud…") == nil
            && browser.chosenICloudTextFolder == nil
            && !cloudShortcut.isHidden && cloudShortcut.toolTip == "Cloud Folder Availability…"
            && browser.statusContextButton.title == "Availability…"
            && browser.statusContextButton.accessibilityLabel() == "Cloud Folder Availability…"
            && browser.statusContext.stringValue.hasPrefix("Cloud folder")
            && workspace.footerHeight?.constant == browser.statusFooterHeight(showsOperation: false),
            "The explicit cloud chooser did not expose folder availability, or it gained iCloud write authority without native confirmation")
        browser.refresh(nil); try await settled(browser)
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Folder Availability…") != nil,
            "Refreshing the chosen folder lost its availability action")
        do {
            try require(workspace.splitActive(at: .bottom), "Could not split the generated chosen folder")
            let availabilityPane = workspace.activeBrowser
            availabilityPane.permitsBackgroundVerification = true
            try await settled(availabilityPane)
            availabilityPane.focusBrowserContent()
            try require(availabilityPane !== browser && availabilityPane.location.directoryURL == owned
                && availabilityPane.cloudAvailabilityFolder?.observation == chosenFolder
                && availabilityPane.chosenICloudTextFolder == nil
                && BrowserMenus.fileContextMenu(target: availabilityPane).item(withTitle: "Cloud Folder Availability…") != nil
                && !availabilityPane.commandEnabled(#selector(BrowserViewController.createFolder(_:))),
                "Splitting the chosen folder lost availability or acquired iCloud write admission")
            availabilityPane.navigate(to: .directory(owned)); try await settled(availabilityPane)
            try require(availabilityPane.cloudAvailabilityFolder == nil && browser.cloudAvailabilityFolder?.observation == chosenFolder,
                "An ordinary navigation in the new pane changed the original pane's cloud visit")
            try require(workspace.closeActivePane() && workspace.activeBrowser === browser,
                "Closing the second cloud pane did not restore the original")
        }
        let selected = owned.appendingPathComponent("ordinary.txt")
        try require(browser.rowsByURL[selected] != nil, "The custom location had no generated file to inspect")
        browser.setFileSelection([selected]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let chosenMenu = BrowserMenus.fileContextMenu(target: browser)
        try require(chosenMenu.item(withTitle: "Cloud Availability…")?.action == #selector(BrowserViewController.showDownloadOptions(_:))
            && chosenMenu.item(withTitle: "Show Download Options") == nil && cloudShortcut.toolTip == "Cloud Availability…"
            && browser.statusContextButton.accessibilityLabel() == "Cloud Availability…",
            "A selected file in the custom cloud location lost its status-only action or gained download options")
        try require(chosenMenu.item(withTitle: "Rename…") == nil && browser.iCloudRenameSelection == nil
            && !browser.commandEnabled(#selector(BrowserViewController.renameSelection(_:))),
            "A chosen custom sync folder offered an ordinary or native iCloud Rename route")
        try require(!browser.commandEnabled(#selector(BrowserViewController.trashSelection(_:))),
            "A chosen custom sync folder offered ordinary Trash")
        let priorTrashPrompt = browser.operationTrashPrompt
        browser.operationTrashPrompt = { _ in false }
        browser.trashSelection(nil)
        browser.operationTrashPrompt = priorTrashPrompt
        try require(browser.operationPreparationTask == nil && browser.operationTask == nil
            && browser.status.stringValue == FileOperationFailure.cloudOperationUnsupported.userMessage,
            "Ordinary Trash did not refuse the chosen cloud item before preparing a job")
        let priorEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(
            journalDirectory: owned.appendingPathComponent(".generated-copy-history", isDirectory: true))
        defer { browser.recoverableFileOperations = priorEngine }
        _ = BrowserClipboard.publish(nil, urls: [selected], to: privatePasteboard)
        try require(browser.canAdmitTransfer && privatePasteboard.availableType(from: [.fileURL]) != nil
            && !browser.commandEnabled(#selector(BrowserViewController.pasteFileURLs(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.pasteWithOptions(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.moveCopiedFiles(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.cutFileURLs(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && !browser.commandEnabled(#selector(BrowserViewController.newFolderWithSelection(_:)))
            && !browser.canDuplicateSelection && browser.iCloudCopyPeers.isEmpty,
            "A chosen custom sync folder exposed an ordinary mutation command")
        let queueBeforeCloudPaste = browser.operationCoordinator.transfers.state.waiting
        browser.pasteWithOptions(nil)
        try require(browser.operationPreparationTask == nil && browser.operationTask == nil
            && browser.operationCoordinator.transfers.state.waiting == queueBeforeCloudPaste
            && browser.status.stringValue == FileOperationFailure.cloudOperationUnsupported.userMessage,
            "Ordinary Paste with Options did not refuse the chosen folder before queueing")
        let previousPublisher = browser.clipboardWriter
        browser.clipboardWriter = { text, urls in BrowserClipboard.publish(text, urls: urls, to: privatePasteboard) }
        browser.copyFileURLs(nil)
        browser.clipboardWriter = previousPublisher
        try require(browser.transferFeedback?.requiresFinder == true
            && browser.clipboardState.copyRequiresFinder(changeCount: privatePasteboard.changeCount),
            "Cloud file references lost their Finder destination")
        workspace.setPreviewEnabled(true)
        try await waitUntil { workspace.preview.state == .previewing }
        let previewSubviews = UIVerification.viewTree(from: workspace.preview.view)
        let text = previewSubviews.compactMap { $0 as? NSTextView }.first
        let actions = previewSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        let offersCopy = actions.contains { $0.accessibilityIdentifier() == "preview-edit-local-copy" }
        let verifiedText = text?.string == "BODY_SENTINEL_947168\n" && text?.isEditable == false
        try require(verifiedText
            && workspace.preview.renderedURL == nil && browser.usesCloudTextPreview(selected)
            && offersCopy == browser.offersChosenCloudLocalCopy
            && !actions.contains { button in
                ["preview-edit-source", "preview-icloud-download"].contains(button.accessibilityIdentifier())
            }, "Chosen cloud Preview had expected read-only text \(verifiedText), copy action \(offersCopy), and copy admission \(browser.offersChosenCloudLocalCopy)")
        workspace.setPreviewEnabled(false)
        do {
            let resultFolder = owned.appendingPathComponent("Search Destination/Available Child", isDirectory: true)
            let result = resultFolder.appendingPathComponent("Chosen Result.txt")
            let body = Data("Generated search result\n".utf8)
            try FileManager().createDirectory(at: resultFolder, withIntermediateDirectories: true)
            try body.write(to: result, options: .withoutOverwriting)
            func submitChosenSearch() async throws {
                search.show(scopeIndex: 0, copyFilter: false)
                search.sources = .files
                search.kindPopup.selectItem(at: 0)
                search.queryField.stringValue = "Chosen Result"
                search.submit()
                try await waitUntil {
                    search.showsChosenCloudResults && !browser.isLoading && browser.rowsByURL[result] != nil
                }
                browser.setFileSelection([result]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            }
            try await submitChosenSearch()
            workspace.setPreviewEnabled(true)
            try await waitUntil { workspace.preview.state == .metadataOnly && workspace.preview.contextNameForVerification == result.lastPathComponent }
            try require(!browser.canEditTextInTraverse && !browser.canQuickLook && !browser.canOpenSelectedFileInDefaultApp
                && !browser.canOpenWithSelection && workspace.preview.renderedURL == nil,
                "A chosen cloud filename result reached a body or original-edit action")
            try require(browser.statusContextButton.title == "Show in Folder" && !browser.statusContextButton.isHidden,
                "A chosen cloud filename result lost its Show in Folder action when opening Preview")
            workspace.setPreviewEnabled(false)
            browser.focusBrowserContent()
            let parked = owned.appendingPathComponent(".retained-cloud-result")
            try FileManager().moveItem(at: result, to: parked)
            try body.write(to: result, options: .withoutOverwriting)
            browser.openSelection(nil)
            try await waitUntil { !search.isValidatingResultOpen }
            try require(search.showsChosenCloudResults && browser.location.directoryURL == owned && browser.selectedURLs == [result],
                "An equal-byte replacement inherited the selected filename result")
            try await submitChosenSearch()
            browser.openSelection(nil)
            try await waitUntil { browser.location.directoryURL?.path == resultFolder.path && !browser.isLoading && browser.selectedURLs == [result] }
            try require(browser.cloudAvailabilityFolder?.observation?.rootURL == owned && !search.isShowingResults
                && browser.usesCloudTextPreview(result) && browser.chosenICloudTextFolder == nil,
                "The native result did not reveal the exact file inside the original chosen tree")
            browser.goBack(nil)
            try await waitUntil { browser.location.directoryURL == owned && !browser.isLoading }
            try await settled(browser)
            try require(browser.cloudAvailabilityFolder?.observation == chosenFolder,
                "Back from a chosen cloud result lost the selected root")
        }
        let nested = owned.appendingPathComponent("Nested Workspace", isDirectory: true)
        let nestedFile = nested.appendingPathComponent("Nested.txt")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("Generated nested preview\n".utf8).write(to: nestedFile, options: .withoutOverwriting)
        browser.refresh(nil); try await settled(browser)
        browser.setFileSelection([nested]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let parked = owned.appendingPathComponent(".previous-nested", isDirectory: true)
        try FileManager.default.moveItem(at: nested, to: parked)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data("Generated replacement preview\n".utf8).write(to: nestedFile, options: .withoutOverwriting)
        browser.openSelection(nil)
        try require(browser.cloudFolderNavigation != nil, "The stale child did not reach checked cloud navigation")
        try await waitUntil { browser.cloudFolderNavigation == nil }
        try require(browser.location.directoryURL == owned, "A replaced child inherited the previous row's cloud context")
        browser.refresh(nil); try await settled(browser)
        browser.setFileSelection([nested]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        browser.openSelection(nil)
        try await waitUntil { browser.location.directoryURL == nested && !browser.isLoading }
        try await settled(browser)
        try require(browser.statusContext.stringValue.hasPrefix("Cloud folder") && browser.usesCloudTextPreview(nestedFile),
            "Opening a child discarded the selected cloud visit")
        browser.goBack(nil)
        try await waitUntil { browser.location.directoryURL == owned && !browser.isLoading }
        try await settled(browser)
        try require(browser.cloudAvailabilityFolder?.observation == chosenFolder && browser.usesCloudTextPreview(selected),
            "Back did not verify and restore the exact cloud root")
        browser.goForward(nil)
        try await waitUntil { browser.location.directoryURL == nested && !browser.isLoading }
        try await settled(browser)
        try require(browser.usesCloudTextPreview(nestedFile) && browser.chosenICloudTextFolder == nil,
            "Forward did not restore the checked child with its original read-only scope")
        browser.goUp(nil)
        try await waitUntil { browser.location.directoryURL == owned && !browser.isLoading }
        try await settled(browser)
        try require(browser.usesCloudTextPreview(selected), "Go Up lost the exact selected root")
        let previouslyChecked = owned.appendingPathComponent(".checked-nested", isDirectory: true)
        try FileManager.default.moveItem(at: nested, to: previouslyChecked)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        browser.goBack(nil)
        try require(browser.cloudFolderNavigation != nil, "The previously checked child did not require history verification")
        try await waitUntil { browser.cloudFolderNavigation == nil }
        try require(browser.location.directoryURL == owned && browser.usesCloudTextPreview(selected),
            "A replacement at the same history path entered under the old cloud choice")
        browser.navigate(to: .directory(owned)); try await settled(browser)
        browser.setFileSelection([selected]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Availability…") == nil && cloudShortcut.isHidden
                    && !browser.usesCloudTextPreview(selected) && !browser.statusContext.stringValue.hasPrefix("Cloud folder"),
                    "Ordinary navigation to the same URL retained the chosen cloud visit")
        if let feedback = browser.transferFeedback { _ = browser.clipboardState.dismiss(feedbackID: feedback.id) }
        browser.pasteFileURLs(nil)
        try require(browser.operationPreparationTask == nil && browser.operationTask == nil
            && browser.operationCoordinator.transfers.state.waiting == queueBeforeCloudPaste
            && browser.status.stringValue == FileOperationFailure.cloudOperationUnsupported.userMessage,
            "Closing the cloud visit let the same clipboard references start an ordinary transfer")
        privatePasteboard.clearContents()
        browser.navigate(to: .directory(owned), fromCloudChooser: true, cloudFolderObservation: chosenFolder)
        try await settled(browser)
        browser.navigate(to: .directory(cloudFolder)); try await settled(browser)
        browser.goBack(nil); try await settled(browser)
        try require(browser.location.directoryURL == owned && browser.cloudAvailabilityFolder == nil,
            "Returning after leaving the chooser episode recovered a retired scope")
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Folder Availability…") == nil && cloudShortcut.isHidden,
            "Leaving the explicit cloud visit failed to retire its availability action")
        browser.setFileSelection([selected]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try require(BrowserMenus.fileContextMenu(target: browser).item(withTitle: "Cloud Availability…") == nil && cloudShortcut.isHidden,
                    "A new ordinary visit inherited the previous custom cloud item action")
        try await verifyListedTextComparison(browser, in: owned)
        checks.append("Search stays inside the opened cloud folder. The resident check issues no editor grant, and opening an online-only file goes to Download Options in place.")
        checks.append("Cloud controls check larger same-folder selections, offer Download Options for small groups with online-only files, and withhold the group action for mixed parents.")
        checks.append("The selection's status bar cloud shortcut reaches the same Download Options and stays hidden for a mixed-parent or empty selection.")
        checks.append("A checked cloud search result updates in place when it still matches, or calls for a new search if its changed size fails the submitted filter.")
        checks.append("One or several resident cloud results in a single folder expose the shared Cloud Availability report.")
        checks.append("A cloud folder and a same-parent file/folder selection reach the common Cloud Availability report.")
        checks.append("The current cloud folder offers the shallow availability report from its background menu.")
        checks.append("An explicit cloud choice outside recognized paths offers folder availability through Refresh, and navigating away retires the shortcut.")
        checks.append("A chosen custom cloud folder search stays metadata-only until a checked result opens its folder. A replaced row is refused.")
        checks.append("The custom cloud file status survives Refresh, and an ordinary visit retires it even at the same URL.")
        checks.append("Ordinary file mutations are held in an explicit cloud folder. Copied references keep their Finder handoff after navigation.")
        checks.append("A checked resident cloud file uses read-only Preview. Development offers a new local copy without original Edit. Ordinary navigation restores regular routing.")
        checks.append("Opening a checked child and returning with Go Up preserve the cloud visit. A replaced child requires a refreshed selection.")
        checks.append("The browser's keyboard command opens the native Find bar when a resident cloud text Preview has focus.")
        checks.append("The footer follows the checked file from online-only to resident and retires the caption when Preview closes.")
        checks.append("The Saved Names metadata reader accepts a resident file and refuses a redirected parent.")
        checks.append("The browser compares the listed text files, refreshes an in-place change, and keeps the prior comparison after replacement.")
        return checks
    }

    private static func verifyListedTextComparison(_ browser: BrowserViewController, in root: URL) async throws {
        let left = root.appendingPathComponent("Compare Left.txt"), right = root.appendingPathComponent("Compare Right.txt")
        let first = Data("Left baseline\n".utf8), second = Data("Right baseline\n".utf8)
        try await Task.detached {
            try first.write(to: left, options: .withoutOverwriting)
            try second.write(to: right, options: .withoutOverwriting)
        }.value
        browser.refresh(nil)
        try await waitUntil {
            !browser.isLoading && !browser.isBackgroundRefreshing && browser.orderingTask == nil
                && browser.rowsByURL[left] != nil && browser.rowsByURL[right] != nil
        }
        browser.setFileSelection([left, right]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let action = #selector(BrowserViewController.compareTextFiles(_:))
        guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.menu(.file, target: browser)),
              browser.validateMenuItem(item), NSApp.sendAction(action, to: browser, from: item),
              let comparison = browser.workspace?.textComparisonWindow else {
            throw UIVerification.Failure(message: "The listed files did not open the native Compare Text Files command")
        }
        do {
            try await waitUntil { !comparison.hasWorkForVerification && comparison.planForVerification != nil }
            try require(comparison.planForVerification?.before.encoded == first && comparison.planForVerification?.current.encoded == second,
                        "The comparison did not use the exact listed files in display order")
            let updated = Data("Left in-place change\n".utf8)
            try await Task.detached {
                let file = try FileHandle(forWritingTo: left)
                try file.truncate(atOffset: 0)
                try file.write(contentsOf: updated)
                try file.close()
            }.value
            comparison.refresh()
            try await waitUntil { !comparison.hasWorkForVerification && comparison.planForVerification?.before.encoded == updated }
            let snapshot = comparison.planForVerification?.snapshot
            try await Task.detached {
                try FileManager().moveItem(at: right, to: right.appendingPathExtension("displaced"))
                try second.write(to: right, options: .withoutOverwriting)
            }.value
            comparison.refresh()
            try await waitUntil { !comparison.hasWorkForVerification && comparison.status.contains("previous snapshot") }
            try require(comparison.planForVerification?.snapshot == snapshot && browser.selectedURLs == [left, right],
                        "Refresh adopted another file or changed the browser selection")
        } catch {
            await comparison.closeAndDrain()
            throw error
        }
        await comparison.closeAndDrain()
    }

    private static func finished(_ browser: BrowserViewController, timeout: TimeInterval = 10) async throws {
        try await waitUntil(timeout: timeout) {
            !browser.isLoading && browser.orderingTask == nil && browser.metadataSearch.coverage != nil
        }
    }
    private static func settled(_ browser: BrowserViewController) async throws {
        try await waitUntil { !browser.isLoading && browser.orderingTask == nil }
    }
    private static func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw UIVerification.Failure(message: "Native search fixture did not settle before its deadline")
    }
    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw UIVerification.Failure(message: message) }
    }
}
#endif
