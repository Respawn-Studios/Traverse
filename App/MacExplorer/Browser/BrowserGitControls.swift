import AppKit
import GitStorage
import ExplorerCore
import LocalStorage
import SwiftUI

@MainActor final class BrowserGitControls {
    private enum WorktreePlacement: Sendable { case here, tab, pane }
    private enum WorkingFileSource: Sendable { case disk, editor }
    private struct Visit: Equatable {
        let tab: UUID
        let session: UUID
        let directory: URL
    }

    private weak var browser: BrowserViewController?
    private var requested: Visit?
    private var work: Task<Void, Never>?
    private let selectionRequest = GitReviewRequest()
    private let indexRequest = GitReviewRequest()
    private var indexObservation: BrowserNotificationObservation?
    private var indexSummaryOwner: GitRepositoryLocation?
    private var indexRead: UUID?
    private var attemptedIndexRead = false
    private var indexSummary: GitIndexSummary?
    private weak var indexMenuStatus: NSMenuItem?
    private(set) var checkout: GitCheckoutObservation?
    private var writeWindow: GitCommitAndBranchWindowController?
    func retainWriteWindow(_ controller: GitCommitAndBranchWindowController) {
        writeWindow = controller
        if let win = controller.window {
            nonisolated(unsafe) var closeToken: NSObjectProtocol?
            closeToken = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self, weak controller] _ in
                if let token = closeToken {
                    NotificationCenter.default.removeObserver(token)
                    closeToken = nil
                }
                Task { @MainActor [weak self, weak controller] in
                    if let self, let controller, self.writeWindow === controller {
                        self.writeWindow = nil
                    }
                }
            }
        }
    }
    private var pendingLabel: (root: URL, head: GitWorktree.Head)?
    var refreshingHead: GitWorktree.Head? { pendingLabel?.head }
    var refreshingRepositoryName: String? { pendingLabel?.root.lastPathComponent }
    var repository: GitRepositoryLocation? { checkout?.location }
    private lazy var badges = GitViewportBadges(request: { [weak self] in self?.badgeRequest() },
        delivered: { [weak self] changed, _ in self?.browser?.redrawGitBadges(changed) })

    init(browser: BrowserViewController) {
        self.browser = browser
        indexObservation = BrowserNotificationObservation(name: GitViewportBadges.indexChanged) { [weak self] event in
            guard let edited = event.object as? GitRepositoryLocation else { return }
            MainActor.assumeIsolated {
                guard let self, let repository = self.repository, repository.isSameRepository(as: edited),
                      self.wantsIndexSummary(for: repository) else { return }
                self.clearIndexSummary()
                self.browser?.updateGitButton()
            }
        }
    }
    isolated deinit { work?.cancel() }

    var isAvailable: Bool {
        guard let browser else { return false }
        return browser.settings.showsGitControls && !browser.isBrowserSuspended && !browser.isOfflineCurrentFolder
            && !browser.metadataSearch.isShowingResults && repository != nil && requested == visit(browser)
    }

    func update(refreshingCheckout: Bool = false) {
        let next = browser.flatMap(visit)
        guard requested != next else {
            if refreshingCheckout { startIfIdle(refreshingIndex: true) }
            updateBadges()
            return
        }
        if let current = requested, let next, current.tab == next.tab {
            let label = checkout.flatMap { observation in
                observation.head.map { (root: observation.location.root, head: $0) }
            } ?? pendingLabel
            // A remembered label only reserves the footer while discovery runs.
            // Nested checkouts and changed roots must still complete discovery.
            pendingLabel = label.flatMap {
                next.directory.pathComponents.starts(with: $0.root.pathComponents,
                    by: { $0.utf8.elementsEqual($1.utf8) }) ? $0 : nil
            }
        } else {
            pendingLabel = nil
            indexSummaryOwner = nil
        }
        requested = next
        checkout = nil
        clearIndexSummary()
        badges.invalidate(clear: true)
        browser?.updateGitButton()
        work?.cancel()
        selectionRequest.stop()
        startIfIdle()
    }

    func cancel() {
        requested = nil
        checkout = nil
        pendingLabel = nil
        indexSummaryOwner = nil
        clearIndexSummary()
        work?.cancel()
        selectionRequest.stop()
        badges.invalidate(clear: true)
        browser?.updateGitButton()
    }

    private func visit(_ browser: BrowserViewController) -> Visit? {
        guard browser.settings.showsGitControls, !browser.isBrowserSuspended, !browser.isReadOnlyFileSession,
              !browser.isOfflineCurrentFolder, !browser.metadataSearch.isShowingResults,
              let directory = browser.location.directoryURL, directory.isFileURL else { return nil }
        return .init(tab: browser.activeID, session: browser.sessionID, directory: directory)
    }

    private func startIfIdle(refreshingIndex: Bool = false) {
        guard work == nil, let request = requested, let browser else { return }
        let access = browser.folderAccess
        let fileSystem = browser.fileSystem
        work = Task { [weak self] in
            let found = try? await GitReviewAccess.discover(in: request.directory, fileSystem: fileSystem, access: access)
            guard let self else { return }
            work = nil
            if requested != request {
                startIfIdle()
                return
            }
            guard !Task.isCancelled, let browser = self.browser, visit(browser) == request else { return }
            pendingLabel = nil
            let changed = checkout?.head != found?.head || checkout?.location != found?.location
            if changed {
                badges.invalidate(clear: false)
                clearIndexSummary()
            }
            checkout = found
            if let owner = indexSummaryOwner, found?.location.isSameRepository(as: owner) != true {
                indexSummaryOwner = nil
            }
            if refreshingIndex, !changed, let repository, wantsIndexSummary(for: repository) {
                requestIndexSummary()
            }
            browser.updateGitButton()
            updateBadges()
        }
    }

    func badge(for entry: FileEntry) -> GitStatusBadge? {
        guard entry.kind == .file, browser?.settings.showsGitFileBadges == true, isAvailable else { return nil }
        return badges.badge(for: entry.url)
    }

    func badgePreferenceChanged() {
        badges.invalidate(clear: true)
        updateBadges()
    }

    var hasIndexConflicts: Bool { (indexSummary?.conflicts ?? 0) > 0 }
    var stagedPathCount: Int { indexSummary?.stagedPaths ?? 0 }

    var indexSummaryTitle: String? {
        indexSummary.map { value in
            if value.conflicts == 0 { return "\(value.stagedPaths) staged" }
            let conflict = value.conflicts == 1 ? "conflict" : "conflicts"
            return "\(value.stagedPaths) staged · \(value.conflicts) \(conflict)"
        }
    }

    /// Opening the footer requests a fresh count for this tab and checkout.
    func refreshIndexSummary() {
        guard isAvailable, browser?.isActiveCommandPane == true, let repository else {
            indexMenuStatus?.title = "Git index unavailable"
            return
        }
        indexSummaryOwner = repository
        requestIndexSummary()
    }

    private func wantsIndexSummary(for repository: GitRepositoryLocation) -> Bool {
        indexSummaryOwner?.isSameRepository(as: repository) == true
            || browser?.isActiveCommandPane == true && browser?.settings.showsGitIndexCounts == true
    }

    func updateIndexSummaryAvailability() {
        guard isAvailable, let repository else { return }
        if wantsIndexSummary(for: repository) {
            if !attemptedIndexRead { requestIndexSummary() }
        } else if attemptedIndexRead { clearIndexSummary() }
    }

    private func requestIndexSummary() {
        attemptedIndexRead = true
        indexRead = UUID()
        indexMenuStatus?.title = "Checking Git index…"
        startIndexReadIfIdle()
    }

    private func startIndexReadIfIdle() {
        guard !indexRequest.isRunning, let ticket = indexRead, let original = requested,
              isAvailable, let browser, let repository,
              wantsIndexSummary(for: repository) else { return }
        guard let access = GitReviewAccess(location: repository, fileSystem: browser.fileSystem, access: browser.folderAccess) else {
            indexRead = nil
            indexMenuStatus?.title = "Git index unavailable"
            return
        }
        let waitsForNavigation = indexSummaryOwner?.isSameRepository(as: repository) != true
        indexRequest.start({
            if waitsForNavigation { try await Task.sleep(for: .milliseconds(200)) }
            return try await access.indexSummary()
        }, accept: { [weak self] result in
            guard let self else { return }
            defer { startIndexReadIfIdle() }
            guard indexRead == ticket else { return }
            indexRead = nil
            guard requested == original, isAvailable, let browser = self.browser else { return }
            if case .failure(is CancellationError) = result {
                indexMenuStatus?.title = "Git index changed"
                return
            }
            indexSummary = try? result.get()
            indexMenuStatus?.title = indexSummaryTitle.map { $0 + " in Git index" } ?? "Git index unavailable"
            browser.updateGitButton()
        })
    }

    func addIndexStatus(to menu: NSMenu, refreshing: Bool) {
        let count = indexSummaryTitle.map { $0 + " in Git index" }
        guard refreshing || count != nil else { return }
        let item = NSMenuItem.sectionHeader(title: refreshing ? "Checking Git index…" : count ?? "Git index unavailable")
        menu.addItem(item)
        if refreshing { indexMenuStatus = item }
    }

    private func clearIndexSummary() {
        indexRequest.stop()
        indexRead = nil
        attemptedIndexRead = false
        indexSummary = nil
        indexMenuStatus?.title = "Git index changed"
    }

    var isChoosing: Bool { selectionRequest.isRunning }

    func goToRepositoryRoot(in parent: NSWindow) {
        guard let browser, browser.canGoToGitRepositoryRoot, let original = requested, let repository else { return }
        let fileSystem = browser.fileSystem
        let access = browser.folderAccess
        selectionRequest.start({
            guard let current = try await GitReviewAccess.discover(in: original.directory, fileSystem: fileSystem, access: access),
                  current.location.isSameRepository(as: repository) else { throw GitInspectionFailure.changed }
            return current.location.root
        }, accept: { [weak self, weak parent] result in
            guard let self, let parent, let browser = self.browser, requested == original, isAvailable,
                  browser.canVisitGitCheckout, browser.viewIfLoaded?.window === parent,
                  parent.isKeyWindow, parent.attachedSheet == nil else { return }
            switch result {
            case .success(let root): browser.navigate(to: .directory(root))
            case .failure(let error) where !(error is CancellationError):
                browser.status.stringValue = GitReviewAccess.message(for: error)
            default: break
            }
        })
    }

    func compareLocalBranch(using access: GitReviewAccess, in parent: NSWindow) {
        guard !isChoosing, let browser, let original = requested else { return }
        let reading = "Reading local branches…"
        let prior = browser.status.stringValue
        browser.status.stringValue = reading

        func restoreReadingStatus(_ owner: BrowserGitControls) {
            guard owner.requested == original, let browser = owner.browser,
                  browser.status.stringValue == reading else { return }
            browser.status.stringValue = prior
        }

        func currentBrowser(_ owner: BrowserGitControls, in window: NSWindow) -> BrowserViewController? {
            guard owner.requested == original, owner.isAvailable, let browser = owner.browser,
                  browser.isActiveCommandPane, browser.viewIfLoaded?.window === window,
                  browser.workspace?.isClosing == false else { return nil }
            return browser
        }

        selectionRequest.start({ [weak self, weak parent] () async throws -> GitRevisionOption? in
            guard let self, let parent else { throw CancellationError() }
            let references = try await access.comparisonBranches()
            restoreReadingStatus(self)
            try Task.checkCancellation()
            guard parent.isKeyWindow, let browser = currentBrowser(self, in: parent) else { throw CancellationError() }
            let branches = references.map(GitRevisionOption.reference)
            guard !branches.isEmpty else {
                browser.status.stringValue = "No other local branches are available in this repository."
                return nil
            }
            let sheet = NativeChoiceSheet<GitRevisionOption>(title: "Compare With Local Branch") { finish in
                GitRevisionChoices(selected: nil, choices: branches, submitTitle: "Compare Branch",
                    showsCancel: true, searchesBranchesOnly: true, onSelection: { finish($0) }, dismiss: { finish(nil) })
            }
            let selected = await sheet.choose(in: parent)
            guard parent.isKeyWindow || sheet.isReturningKeyFocus else { throw CancellationError() }
            return selected
        }, accept: { [weak self, weak parent] result in
            guard let self else { return }
            restoreReadingStatus(self)
            guard let parent, let browser = currentBrowser(self, in: parent) else { return }
            switch result {
            case .success(let branch?):
                browser.workspace?.presentGitComparison(access: access, parent: parent, settings: browser.settings,
                    comparingBranch: branch)
            case .failure(let error) where !(error is CancellationError):
                browser.status.stringValue = GitReviewAccess.message(for: error)
            default: break
            }
        })
    }

    func editIndex(_ action: GitIndexEditAction, file: (url: URL, path: GitSnapshotPath),
                   using access: GitReviewAccess, in parent: NSWindow) {
        guard !isChoosing, let browser else { return }
        let originalVisit = requested
        let prior = browser.status.stringValue
        browser.status.stringValue = "Checking the Git index…"

        @MainActor func isCurrent(_ owner: BrowserGitControls, _ window: NSWindow) -> Bool {
            guard let browser = owner.browser, let selected = browser.selectedGitFile else { return false }
            return owner.requested == originalVisit && selected.path == file.path && selected.url == file.url
                && browser.viewIfLoaded?.window === window && window.isKeyWindow
                && browser.workspace?.isClosing == false && !ApplicationFileActivity.gate.isClosed
        }

        selectionRequest.start(preservesOutcome: true, { [weak self, weak parent] in
            guard let self, let parent else { throw CancellationError() }
            await badges.pauseAndDrain()
            defer { badges.resume() }
            try Task.checkCancellation()
            let source = ApplicationLocalTextEditors.shared.reviewSource(for: file.url)
            return try await GitIndexEditFlow.run(action, path: file.path, using: access, in: parent,
                hasUnsavedEdits: source.hasDraft, isCurrent: { isCurrent(self, parent) })
        }, accept: { [weak self, weak parent] result in
            guard let self, let parent, requested == originalVisit, let browser = self.browser,
                  browser.viewIfLoaded?.window === parent else { return }
            switch result {
            case .success(let outcome):
                browser.status.stringValue = outcome.notice(for: action) ?? prior
            case .failure(is CancellationError):
                browser.status.stringValue = prior
            case .failure(let error):
                browser.status.stringValue = GitIndexEditFlow.message(for: error)
            }
        })
    }

    func browseWorktrees(using access: GitReviewAccess, in parent: NSWindow, opensHere: Bool = false) {
        guard !isChoosing, let browser else { return }
        let originalVisit = requested
        let status = browser.status.stringValue
        let reading = "Reading Git worktrees…"
        browser.status.stringValue = reading

        func currentBrowser(_ owner: BrowserGitControls, _ window: NSWindow) -> BrowserViewController? {
            guard owner.requested == originalVisit, owner.isAvailable, let browser = owner.browser,
                  browser.canVisitGitCheckout, opensHere || browser.canOpenBrowserTab,
                  browser.viewIfLoaded?.window === window, window.isKeyWindow else { return nil }
            return browser
        }

        selectionRequest.start({ [weak self, weak parent] () async throws -> (url: URL, placement: WorktreePlacement, atRoot: Bool)? in
            guard let self, let parent else { throw CancellationError() }
            defer {
                if requested == originalVisit, self.browser?.status.stringValue == reading { self.browser?.status.stringValue = status }
            }
            let listing = try await access.worktrees()
            guard let browser = currentBrowser(self, parent) else { throw CancellationError() }
            let openTab = GitWorktreeSheet<WorktreePlacement>.Action(title: "Open in Tab", destination: .tab,
                identifier: "git-worktree-tab", enabled: browser.canOpenBrowserTab)
            let openHere = GitWorktreeSheet<WorktreePlacement>.Action(title: "Open Here", destination: .here,
                identifier: "git-worktree-here")
            let openPane = GitWorktreeSheet<WorktreePlacement>.Action(title: "Open in Pane", destination: .pane,
                identifier: "git-worktree-pane", enabled: browser.worktreeSplitEdge != nil)
            guard let choice = await GitWorktreeSheet<WorktreePlacement>.choose(listing,
                title: opensHere ? "Switch Git Checkout" : "Browse Git Worktrees",
                matchingFolder: GitSnapshotPath(access.location.relativeFolder),
                primary: opensHere ? openHere : openTab, alternate: opensHere ? openTab : openPane,
                showsBranchesFirst: opensHere, in: parent) else { return nil }
            let url = try await access.verifiedURL(for: choice.worktree, matching: choice.folder)
            return (url, choice.destination, choice.folder != nil && url == choice.worktree.url)
        }, accept: { [weak self, weak parent] result in
            guard let self, let parent, let browser = currentBrowser(self, parent) else { return }
            switch result {
            case .success(let choice?):
                switch choice.placement {
                case .here:
                    browser.navigate(to: .directory(choice.url))
                case .tab:
                    guard browser.canOpenBrowserTab else { return }
                    if let open = browser.tabs.first(where: { $0.location.directoryURL?.path.utf8.elementsEqual(choice.url.path.utf8) == true }) {
                        browser.selectTab(open.id)
                    } else { browser.openNewTab(at: .directory(choice.url)) }
                case .pane:
                    guard let edge = browser.worktreeSplitEdge,
                          browser.workspace?.splitActive(at: edge, showing: .directory(choice.url)) == true else {
                        browser.status.stringValue = "Make room for another pane or open the worktree in a tab."
                        return
                    }
                }
                if choice.atRoot { browser.status.stringValue = "Matching folder unavailable. Opened the checkout root." }
            case .failure(let error) where !(error is CancellationError):
                browser.status.stringValue = GitReviewAccess.message(for: error)
            default: break
            }
        })
    }

    func compareFile(path: GitSnapshotPath, workingFile: URL? = nil, using access: GitReviewAccess, in parent: NSWindow) {
        guard !isChoosing, let browser else { return }
        let originalVisit = requested
        let previousStatus = browser.status.stringValue
        let opening = "Opening Git revisions…"
        let captureEditor = workingFile.flatMap { ApplicationLocalTextEditors.shared.capturedEditorSource(for: $0) }
        browser.status.stringValue = opening

        func isCurrent(_ owner: BrowserGitControls, _ window: NSWindow) -> Bool {
            guard let browser = owner.browser, let selection = browser.selectedGitFile else { return false }
            return owner.requested == originalVisit && browser.viewIfLoaded?.window === window && window.isKeyWindow
                && selection.path == path && (workingFile == nil || workingFile == selection.url)
        }

        selectionRequest.start({ [weak self, weak parent] () async throws -> EditorComparisonWindow.Source? in
            guard let self, let parent else { throw CancellationError() }
            await badges.pauseAndDrain()
            defer {
                badges.resume()
                if self.browser?.status.stringValue == opening { self.browser?.status.stringValue = previousStatus }
            }
            try Task.checkCancellation()
            let catalog = try await access.catalog()
            guard isCurrent(self, parent) else { throw CancellationError() }
            let options = GitRevisionOption.choices(catalog)
            if let workingFile {
                return try await compareWorkingFile(workingFile, path: path, captureEditor: captureEditor,
                    choices: options, using: access, in: parent)
            }
            guard let choice = await GitFileRevisionPair.choose(filename: path.display, choices: options, in: parent) else { return nil }
            try Task.checkCancellation()
            return try await choice.resolve(path: path, using: access)
        }, accept: { [weak self, weak parent] result in
            guard let self, let parent, isCurrent(self, parent), let browser = self.browser,
                  let workspace = browser.workspace, !workspace.isClosing else { return }
            switch result {
            case .success(let comparison?):
                workspace.presentTextComparison(relativeTo: parent, settings: browser.settings, labels: comparison.labels,
                                                capture: comparison.read)
            case .failure(let error) where !(error is CancellationError):
                browser.status.stringValue = GitReviewAccess.message(for: error)
            default: break
            }
        })
    }

    private func compareWorkingFile(_ file: URL, path: GitSnapshotPath, captureEditor: (@MainActor () -> EditorComparisonCapture.Side?)?,
                                    choices: [GitRevisionOption], using access: GitReviewAccess, in parent: NSWindow)
        async throws -> EditorComparisonWindow.Source? {
        let sheet = GitFileRevisionSheet<WorkingFileSource>(filename: path.display, choices: choices,
            primary: .init(title: "Compare On-Disk File", intent: .disk),
            alternate: captureEditor.map { _ in .init(title: "Compare Open Editor", intent: .editor) })
        guard let choice = await sheet.choose(in: parent) else { return nil }
        try Task.checkCancellation()
        let version = try await access.version(path: path, at: choice.revision.revision)
        guard let source = version.editorTextSource else {
            throw EditorComparisonLoadFailure.unavailable("This revision contains a folder, symbolic link or submodule at this path.")
        }
        let editor = choice.intent == .editor
        let local = ApplicationLocalTextEditors.shared.reviewSource(for: file)
        let labels = EditorComparisonWindow.Labels(title: "Git Text Diff", source: path.display,
            left: choice.revision.title + " · " + source.label,
            right: editor ? "Editor Buffer · " + file.lastPathComponent : local.label(.disk),
            detail: editor ? "Refresh captures the same editor and keeps the revision pinned."
                : "Refresh rereads the file on disk and keeps the revision pinned.",
            refresh: editor ? "Refresh Editor" : "Refresh On-Disk File")
        return .init(labels: labels, read: {
            let current: EditorComparisonCapture.Side
            if editor {
                guard let text = captureEditor?() else {
                    throw EditorComparisonLoadFailure.unavailable("The original editor moved, closed or is busy. Open a new comparison to use another editor.")
                }
                current = text
            } else {
                current = try await local.read(.disk, through: access)
            }
            return .init(left: try await access.committedSide(source.member), right: current)
        })
    }

    func updateBadges(windowBecameKey: Bool = false) {
        if windowBecameKey { badges.invalidate(clear: false) }
        badges.update()
    }

    private func badgeRequest() -> GitViewportBadges.Request? {
        guard let browser, browser.settings.showsGitFileBadges, isAvailable, let repository, !browser.isLoading,
              browser.viewIfLoaded?.window?.isKeyWindow == true else { return nil }
        let urls = browser.visibleFileEntries.lazy
            .filter { $0.kind == .file && repository.filePath(for: $0.url) != nil }
            .prefix(GitViewportBadges.maximumVisibleFiles).map(\.url)
        guard !urls.isEmpty, let access = GitReviewAccess(location: repository,
            fileSystem: browser.fileSystem, access: browser.folderAccess) else { return nil }
        return .init(access: access, urls: Array(urls), generation: browser.filePresentationID, inspectWorkingBytes: false)
    }
}

@MainActor extension BrowserViewController {
    func redrawGitBadges(_ urls: Set<URL>) {
        guard !urls.isEmpty, isViewLoaded, !isRemoteLocation, !isArchiveLocation, !showsComputerVolumes else { return }
        if usesFileIcons {
            iconBrowser.refreshGitBadges(at: urls)
        } else if let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "name" }) {
            for url in urls {
                guard let row = rowsByURL[url], displayedEntries.indices.contains(row),
                      let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? FileNameCellView else { continue }
                let entry = displayedEntries[row]
                decorateFilenameCell(cell, for: entry, opening: fileOpeningAppearance(entry), cut: cutURLs.contains(url))
            }
        }
    }

    fileprivate var selectedGitFile: (url: URL, path: GitSnapshotPath)? {
        guard gitControls.isAvailable, hasFileCommandFocus, !isLoading, view.window?.attachedSheet == nil,
              selectedItemCount == 1, let url = orderedSelectedURLs(upTo: 1).first,
              let row = rowsByURL[url], displayedEntries.indices.contains(row), displayedEntries[row].kind == .file,
              let path = gitControls.repository?.filePath(for: url) else { return nil }
        return (url, path)
    }

    var canShowGitFileHistory: Bool { selectedGitFile != nil }
    var canCompareSelectedGitFile: Bool { canShowGitFileHistory && !gitControls.isChoosing }
    var canEditSelectedGitIndex: Bool {
        canCompareSelectedGitFile && isActiveCommandPane && !hasExclusiveBrowserOperation
            && workspace?.isClosing == false && !ApplicationFileActivity.gate.isClosed
    }

    fileprivate var canVisitGitCheckout: Bool {
        isActiveCommandPane && !hasExclusiveBrowserOperation && cutPreparationTask == nil
            && workspace?.isClosing == false && !ApplicationFileActivity.gate.isClosed
    }

    fileprivate var worktreeSplitEdge: PaneDropEdge? {
        [.trailing, .bottom].first { workspace?.canSplitActive(at: $0) == true }
    }

    var canBrowseGitWorktrees: Bool {
        gitControls.isAvailable && canVisitGitCheckout && canOpenBrowserTab && !gitControls.isChoosing
    }

    fileprivate var canGoToGitRepositoryRoot: Bool {
        gitControls.isAvailable && gitControls.repository?.relativeFolder.isEmpty == false
            && canVisitGitCheckout && !gitControls.isChoosing && viewIfLoaded?.window?.attachedSheet == nil
    }

    @objc func browseGitWorktrees(_ sender: Any?) {
        guard canBrowseGitWorktrees, let access = gitReviewAccess, let parent = view.window, parent.isKeyWindow else { return }
        gitControls.browseWorktrees(using: access, in: parent)
    }

    fileprivate var gitReviewAccess: GitReviewAccess? {
        guard gitControls.isAvailable, isActiveCommandPane, let repository = gitControls.repository else { return nil }
        return GitReviewAccess(location: repository, fileSystem: fileSystem, access: folderAccess)
    }

    func canCompareGitCheckout(with peer: BrowserViewController) -> Bool {
        guard gitControls.isAvailable, peer.gitControls.isAvailable, !isLoading, !peer.isLoading,
              let parent = viewIfLoaded?.window, parent.attachedSheet == nil, parent === peer.viewIfLoaded?.window,
              let first = gitControls.checkout, first.head != nil,
              let second = peer.gitControls.checkout, second.head != nil else { return false }
        return first.location.canCompareCheckedOutRevisions(with: second.location)
    }

    @discardableResult func compareGitCheckout(with peer: BrowserViewController) -> Bool {
        guard canCompareGitCheckout(with: peer), let first = gitControls.repository, let second = peer.gitControls.repository,
              let parent = viewIfLoaded?.window, let workspace, !workspace.isClosing,
              let left = GitReviewAccess(location: first, fileSystem: fileSystem, access: folderAccess),
              let right = GitReviewAccess(location: second, fileSystem: peer.fileSystem, access: peer.folderAccess) else { return false }
        workspace.presentGitComparison(access: left, parent: parent, settings: settings, pairedWith: right)
        return true
    }

    func updateGitButton() {
        // Git discovery and ordinary navigation validation also affect the
        // actions beside a split, even while the pointer remains still.
        defer {
            updateLocalStatusContext()
            workspace?.refreshPaneDividerControls()
        }
        guard let button = navigationButtons.first(where: { $0.1 == #selector(showGitMenu(_:)) })?.0 else { return }
        gitControls.updateIndexSummaryAvailability()
        button.isEnabled = commandEnabled(#selector(showGitMenu(_:)))
        let head = gitControls.checkout?.head?.displayName
        button.toolTip = head.map { "Git Tools · " + $0 } ?? "Git Tools"
        let repository = gitControls.repository?.root.lastPathComponent
        let description = [repository, head].compactMap { $0 }
        button.setAccessibilityValue(description.joined(separator: ", "))
        let refreshingHead = gitControls.refreshingHead?.displayName
        let hideFooter = !gitControls.isAvailable && refreshingHead == nil
        let restoreFocus = hideFooter && isActiveCommandPane && viewIfLoaded?.window?.firstResponder === gitFooterButton
        gitFooterButton.isHidden = hideFooter
        gitFooterButton.isEnabled = button.isEnabled
        if restoreFocus { focusBrowserContent() }
        let summary = gitControls.indexSummaryTitle
        gitFooterButton.title = head ?? refreshingHead ?? "Git"
        gitIndexStatus.stringValue = summary ?? ""
        gitIndexStatus.isHidden = hideFooter || summary == nil
        if gitControls.hasIndexConflicts {
            gitFooterButton.contentTintColor = InterfaceStatusTone.error.nativeColor
            gitIndexStatus.textColor = InterfaceStatusTone.error.nativeTextColor
        } else if gitControls.stagedPathCount > 0 {
            gitFooterButton.contentTintColor = InterfaceAccent.nativeColor
            gitIndexStatus.textColor = InterfaceStatusTone.success.nativeTextColor
        } else {
            gitFooterButton.contentTintColor = nil
            gitIndexStatus.textColor = .secondaryLabelColor
        }
        let footerDetails = description + (summary.map { ["Last index check: " + $0] } ?? [])
        gitFooterButton.toolTip = refreshingHead == nil ? footerDetails.joined(separator: " · ") : "Rechecking Git checkout…"
        gitFooterButton.setAccessibilityValue(refreshingHead.map { "\($0), rechecking" } ?? footerDetails.joined(separator: ", "))
        addressLayout?.updateCommandVisibility()
    }

    @objc func showGitMenu(_ sender: NSButton) {
        guard gitControls.isAvailable, isActiveCommandPane, let parent = view.window, parent.attachedSheet == nil else { return }
        let footer = sender === gitFooterButton
        let menu = gitToolsMenu(refreshingIndex: footer, showsCheckoutHeader: !footer)
        if footer { gitControls.refreshIndexSummary() }
        let y: CGFloat
        if footer {
            // The native menu's top-left point is one menu height above the
            // footer control. AppKit still clamps it to the active screen.
            let offset = menu.size.height + 4
            y = sender.isFlipped ? sender.bounds.minY - offset : sender.bounds.maxY + offset
        } else { y = sender.bounds.minY }
        menu.popUp(positioning: nil, at: .init(x: sender.bounds.minX, y: y), in: sender)
    }

    func gitToolsMenu(refreshingIndex: Bool = false, showsCheckoutHeader: Bool = true) -> NSMenu {
        let menu = NSMenu(title: "Git")
        menu.autoenablesItems = false
        if showsCheckoutHeader, let head = gitControls.checkout?.head { menu.addItem(.sectionHeader(title: head.displayName)) }
        if showsCheckoutHeader || gitControls.indexSummaryTitle == nil {
            gitControls.addIndexStatus(to: menu, refreshing: refreshingIndex)
        }
        let commitAndBranches = BrowserMenus.item("Commit & Branches…", #selector(openGitCommitAndBranches(_:)), target: self)
        commitAndBranches.isEnabled = gitControls.repository != nil
        menu.addItem(commitAndBranches)
        let checkout = BrowserMenus.item("Switch Checkout…", #selector(switchGitCheckout(_:)), target: self)
        checkout.isEnabled = gitReviewAccess != nil && canVisitGitCheckout && !gitControls.isChoosing
        menu.addItem(checkout)
        if gitControls.repository?.relativeFolder.isEmpty == false {
            let root = BrowserMenus.item("Go to Repository Root", #selector(goToGitRepositoryRoot(_:)), target: self)
            root.isEnabled = canGoToGitRepositoryRoot
            menu.addItem(root)
        }
        menu.addItem(.separator())
        let branch = BrowserMenus.item("Compare With Local Branch…", #selector(compareWithLocalGitBranch(_:)), target: self)
        branch.isEnabled = gitReviewAccess != nil && !gitControls.isChoosing
        menu.addItem(branch)
        BrowserMenus.gitReviewItems(target: self).filter(validateMenuItem).forEach(menu.addItem)
        return menu
    }

    @objc private func openGitCommitAndBranches(_ sender: Any?) {
        guard let root = gitControls.repository?.root else { return }
        let controller = GitCommitAndBranchWindowController(repositoryRoot: root, settings: settings) { [weak self] in
            self?.gitControls.update(refreshingCheckout: true)
            self?.refresh(nil)
        }
        if let parent = viewIfLoaded?.window {
            ToolWindowChrome.position(controller.window!, relativeTo: parent)
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        gitControls.retainWriteWindow(controller)
    }

    @objc private func goToGitRepositoryRoot(_ sender: Any?) {
        guard let parent = viewIfLoaded?.window, parent.isKeyWindow else { return }
        gitControls.goToRepositoryRoot(in: parent)
    }

    @objc func switchGitCheckout(_ sender: Any?) {
        guard canVisitGitCheckout, let access = gitReviewAccess, let parent = view.window,
              parent.isKeyWindow, parent.attachedSheet == nil else { return }
        gitControls.browseWorktrees(using: access, in: parent, opensHere: true)
    }

    @objc func compareWithLocalGitBranch(_ sender: Any?) {
        guard let access = gitReviewAccess, let parent = view.window, parent.isKeyWindow,
              parent.attachedSheet == nil else { return }
        gitControls.compareLocalBranch(using: access, in: parent)
    }

    @objc func compareGitRevisions(_ sender: Any?) {
        showGitComparison(.revisions)
    }

    @objc func compareGitWorkingFolder(_ sender: Any?) {
        showGitComparison(.working)
    }

    @objc func reviewStagedChanges(_ sender: Any?) {
        showGitComparison(.index)
    }

    @objc func showGitFolderHistory(_ sender: Any?) {
        showGitComparison(.folderHistory)
    }

    private func showGitComparison(_ mode: GitComparisonModel.Mode) {
        guard let access = gitReviewAccess, let parent = view.window, parent.attachedSheet == nil,
              let workspace, !workspace.isClosing else { return }
        workspace.presentGitComparison(access: access, parent: parent, settings: settings, mode: mode)
    }

    @objc func showGitFileHistory(_ sender: Any?) {
        guard let selected = selectedGitFile, let access = gitReviewAccess, let parent = view.window,
              let workspace, !workspace.isClosing else { return }
        let (url, path) = selected
        workspace.presentGitFileHistory(access: access, parent: parent, settings: settings, path: path,
                                        local: ApplicationLocalTextEditors.shared.reviewSource(for: url))
    }

    @objc func compareSelectedGitFileRevisions(_ sender: Any?) {
        guard canCompareSelectedGitFile, let selected = selectedGitFile, let access = gitReviewAccess,
              let parent = view.window, parent.isKeyWindow, workspace?.isClosing == false else { return }
        gitControls.compareFile(path: selected.path, using: access, in: parent)
    }

    @objc func compareSelectedGitWorkingFile(_ sender: Any?) {
        guard canCompareSelectedGitFile, let selected = selectedGitFile, let access = gitReviewAccess,
              let parent = view.window, parent.isKeyWindow, workspace?.isClosing == false else { return }
        gitControls.compareFile(path: selected.path, workingFile: selected.url, using: access, in: parent)
    }

    @objc func stageSelectedGitFile(_ sender: Any?) { editSelectedGitIndex(.stageSavedFile) }
    @objc func unstageSelectedGitFile(_ sender: Any?) { editSelectedGitIndex(.unstage) }

    private func editSelectedGitIndex(_ action: GitIndexEditAction) {
        guard canEditSelectedGitIndex, let file = selectedGitFile, let access = gitReviewAccess,
              let parent = view.window, parent.isKeyWindow else { return }
        gitControls.editIndex(action, file: file, using: access, in: parent)
    }
}
