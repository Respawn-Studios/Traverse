import AppKit
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// One tool owner per browser. Passive history inspection, modal consent and
/// mutation retain their existing coordinator/access lifetimes independently.
@MainActor
final class BrowserOwnedTrash {
    private weak var browser: BrowserViewController?
    private weak var listedEngine: RecoverableFileOperations?
    private var tool: OwnedTrashWindow?
    private var groups: [OwnedTrashGroup] = []
    private var nextCursor: UUID?
    private var generation = UUID()
    private var inspection: Task<Void, Never>?
    private var homeInspection: Task<Void, Never>?
    private var homeReveal: Task<Void, Never>?
    private var recordedLocationLookup: Task<Void, Never>?
    private var homeGeneration = UUID()
    private let homeWatchID = UUID()
    private var reloadHomeAfterDrain = false
    private var nextAutomaticHomeCheck: ContinuousClock.Instant?
    private var deletionPreparation: Task<Void, Never>?
    private var restoreNamePrompt: Task<Void, Never>?
    private var actionPending = false
    private var metadataUsable = false
    private var failedGroupID: UUID?

    init(browser: BrowserViewController) { self.browser = browser }

    func show(visible: Bool = true) {
        guard OwnedTrashFeature.browseReady, let browser, !browser.isBrowserSuspended, !browser.isReadOnlyFileSession,
              browser.recoverableFileOperations != nil else { return }
        if tool == nil {
            let tool = OwnedTrashWindow(settings: browser.settings, startsAtHome: !browser.isVerificationSession)
            tool.onRefresh = { [weak self, weak tool] in
                guard let self, let tool else { return }
                self.browser?.refreshTrashIndicator(afterChange: true)
                if tool.isShowingHome { refreshHome() }
                else { refresh() }
            }
            tool.onOpenHomeTrash = { [weak self] in self?.openHomeTrashInFinder() ?? false }
            tool.onReviewHomeAccess = { [weak browser] in
                guard let browser, !browser.isBrowserSuspended, !browser.isVerificationSession else { return false }
                return browser.folderAccess.openFullDiskAccessSettings()
            }
            tool.onHomeItemAction = { [weak self] item, context, action in self?.actOnHomeItem(item, context: context, action: action) }
            tool.onHomeSectionChanged = { [weak self] showing in
                if showing { self?.refreshHome() }
                else {
                    self?.hideHome()
                    self?.refresh()
                }
            }
            tool.onHomeActivated = { [weak self] in
                guard let self, let next = nextAutomaticHomeCheck, ContinuousClock.now >= next else { return }
                refreshHome(keepingVisibleRows: true)
            }
            tool.onLoadMore = { [weak self] in self?.refresh(loadMore: true) }
            tool.onRestore = { [weak self] in self?.restore($0, entryID: $1) }
            tool.onRestoreAs = { [weak self] in self?.promptForRestoreName($0, entryID: $1) }
            tool.onCheckRestore = { [weak self] in self?.checkRestore(groupID: $0) }
            tool.onDelete = { [weak self] in self?.prepareDelete($0) }
            tool.onReview = { [weak self] in self?.review($0) }
            tool.onOpenOriginalFolder = { [weak self] in self?.openRecordedLocation($0, entryID: $1, location: .originalFolder) }
            tool.onRevealTrashedItem = { [weak self] in self?.openRecordedLocation($0, entryID: $1, location: .trashedItem) }
            tool.onClose = { [weak self] in self?.didClose() }
            self.tool = tool
        }
        browser.refreshTrashIndicator()
        updateHomeTrashStatus()
        tool?.present(relativeTo: browser.view.window, visible: visible)
        if tool?.isShowingHome == true { refreshHome(); return }
        if deletionPreparation != nil { return }
        if actionPending {
            tool?.setBusy(true, message: "The operation on this group is still finishing.", locksSelection: true)
            return
        }
        refresh()
    }
    @discardableResult func openHomeTrashInFinder() -> Bool {
        guard TrashIndicator.isAvailable, let browser, !browser.isVerificationSession, !browser.isBrowserSuspended else { return false }
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: URL.trashDirectory.path)
    }
    func updateHomeTrashStatus() {
        if let browser { tool?.showHomeTrashStatus(browser.operationCoordinator.trashIndicator.status) }
    }
    func close() {
        if tool?.isOpen == true { tool?.close() }
        else { didClose() }
    }
    private func didClose() {
        generation = UUID()
        hideHome()
        inspection?.cancel(); deletionPreparation?.cancel(); recordedLocationLookup?.cancel()
        restoreNamePrompt?.cancel()
        inspection = nil; deletionPreparation = nil
        groups = []; nextCursor = nil; listedEngine = nil; metadataUsable = false; failedGroupID = nil
        // A mutation belongs to browser.operationTask and continues to retain
        // its actual worker/access through completion, even if this tool closes.
    }
    private func hideHome() {
        browser?.operationCoordinator.trashIndicator.setHomeListingVisible(false, owner: homeWatchID)
        homeGeneration = UUID()
        reloadHomeAfterDrain = false
        nextAutomaticHomeCheck = nil
        homeInspection?.cancel()
        homeReveal?.cancel()
        tool?.showHomeContents(nil, message: "")
    }
    func homeContentsDidChange() {
        guard tool?.isOpen == true, tool?.isShowingHome == true else { return }
        homeGeneration = UUID()
        homeReveal?.cancel()
        if let homeInspection {
            reloadHomeAfterDrain = true
            homeInspection.cancel()
        } else { refreshHome(keepingVisibleRows: true) }
    }
    private func actOnHomeItem(_ item: NativeTrashContents.Item, context: OwnedTrashWindow.HomeRevealContext,
        action: OwnedTrashWindow.HomeItemAction) {
        guard homeReveal == nil, let browser, !browser.isVerificationSession, !browser.isBrowserSuspended,
              let tool, tool.acceptsHomeReveal(context), !actionPending else { return }
        let coordinator = browser.operationCoordinator
        guard let lease = coordinator.beginInspection() else {
            tool.setHomeRevealNotice("Finish the current file operation, then try again.")
            return
        }
        tool.setHomeRevealNotice(nil)
        let engine = browser.recoverableFileOperations
        homeReveal = Task { [weak self, weak tool, fileSystem = browser.fileSystem] in
            defer {
                coordinator.finishInspection(lease)
                self?.homeReveal = nil
            }
            guard let self, let tool else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.tool === tool && tool.acceptsHomeReveal(context)
                    && self.browser?.isBrowserSuspended == false
            }
            do {
                switch action {
                case .reveal:
                    let location = try await fileSystem.finderURL(forHomeTrashItem: item)
                    guard isCurrent() else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([location])
                case .findRecordedItem:
                    guard let engine else { throw FileOperationFailure.unavailable }
                    let selection = try await fileSystem.checkedHomeTrashLocation(for: item)
                    guard isCurrent(), self.browser?.recoverableFileOperations === engine else { return }
                    let match = try await engine.findRecentOwnedTrashItem(matching: selection)
                    guard isCurrent(), self.browser?.recoverableFileOperations === engine else { return }
                    guard let match else {
                        tool.setHomeRevealNotice("No matching item was found in recent Traverse Trash history.")
                        return
                    }
                    self.inspection?.cancel()
                    self.inspection = nil
                    self.generation = UUID()
                    self.groups = match.groups
                    self.nextCursor = match.nextCursor
                    self.listedEngine = engine
                    self.metadataUsable = true
                    self.hideHome()
                    self.render(message: "Found the selected item in Traverse Trash history.", busy: false)
                    tool.showRecordedItem(groupID: match.groupID, entryID: match.entryID)
                }
            } catch {
                guard isCurrent() else { return }
                let message = (error as? FileOperationFailure) == .sourceChanged || error is LocalStorageError
                    ? "That Home Trash item could not be checked. Refresh the list and try again."
                    : "Traverse couldn’t check its Trash history. Try again after the current operation finishes."
                tool.setHomeRevealNotice(message)
            }
        }
    }
    private func refreshHome(keepingVisibleRows: Bool = false) {
        guard TrashIndicator.isAvailable, let browser, !browser.isVerificationSession, !browser.isBrowserSuspended,
              let tool, tool.isOpen && tool.isShowingHome else { return }
        browser.operationCoordinator.trashIndicator.setHomeListingVisible(true, owner: homeWatchID)
        if homeInspection != nil {
            if homeInspection?.isCancelled == true { reloadHomeAfterDrain = true }
            return
        }
        let coordinator = browser.operationCoordinator
        guard let lease = coordinator.beginInspection() else {
            if keepingVisibleRows { tool.deferHomeRefresh() }
            else { tool.showHomeContents(nil, message: "Finish the current file operation, then refresh Home Trash.") }
            return
        }
        let expected = homeGeneration
        if keepingVisibleRows { tool.beginHomeRefresh() }
        else { tool.showHomeContents(nil, message: "Checking Home Trash…", loading: true) }
        homeInspection = Task { [weak self, weak tool, fileSystem = browser.fileSystem] in
            let observation: Result<NativeTrashContents, Error>
            do { observation = .success(try await fileSystem.readHomeTrashContents()) }
            catch { observation = .failure(error) }
            coordinator.finishInspection(lease)
            guard let self else { return }
            homeInspection = nil
            if !Task.isCancelled, homeGeneration == expected, self.tool === tool, tool?.isOpen == true,
               tool?.isShowingHome == true, self.browser?.isBrowserSuspended == false {
                switch observation {
                case .success(let contents):
                    let count = contents.items.count
                    let message = if !contents.isComplete { "Showing \(count.formatted()) observed items. Open in Finder to see more." }
                        else if count == 0 { "Home Trash is empty." }
                        else { "\(count.formatted()) \(count == 1 ? "item" : "items")" }
                    tool?.showHomeContents(contents, message: message)
                case .failure(let error):
                    let denied = (error as? FileOperationFailure) == .accessDenied
                        || FolderAccessDiagnostic.describe(error).kind == .deniedCauseUnknown
                    let message = denied ? "Access to Home Trash was denied. You can use Finder or review macOS privacy settings."
                        : "Home Trash could not be read. Try refreshing or opening it in Finder."
                    tool?.showHomeContents(nil, message: message, reviewAccess: denied)
                }
                nextAutomaticHomeCheck = .now + .seconds(3)
            }
            if reloadHomeAfterDrain {
                reloadHomeAfterDrain = false
                refreshHome(keepingVisibleRows: true)
            }
        }
    }
    private func current(_ expected: UUID, engine: RecoverableFileOperations) -> Bool {
        generation == expected && tool?.isOpen == true && browser?.isBrowserSuspended == false
            && browser?.recoverableFileOperations === engine
    }
    func refresh(loadMore: Bool = false, resultMessage: String? = nil) {
        guard OwnedTrashFeature.browseReady, !actionPending, let browser, !browser.isBrowserSuspended, tool?.isOpen == true,
              let engine = browser.recoverableFileOperations else { return }
        if listedEngine !== engine { groups = []; nextCursor = nil }
        let cursor = loadMore ? nextCursor : nil
        if loadMore && cursor == nil { return }
        guard let lease = browser.operationCoordinator.beginInspection() else {
            metadataUsable = false
            render(message: "Finish the current file operation, then Refresh to review Trash items.", busy: false)
            return
        }
        let coordinator = browser.operationCoordinator
        let trace = ApplicationDiagnostics.shared.begin(.browse)
        ApplicationDiagnostics.shared.event(.browse, .admitted, trace: trace, context: .init(.ownedTrashRead))
        inspection?.cancel()
        generation = UUID(); let expected = generation
        metadataUsable = false
        render(message: "Loading recorded items…", busy: true, emptyTitle: "Loading recorded items…")
        inspection = Task { [weak self] in
            var finished = false
            defer {
                coordinator.finishInspection(lease)
                if !finished { ApplicationDiagnostics.shared.event(.browse, .cancelled, trace: trace, context: .init(.ownedTrashRead)) }
            }
            do {
                let value = try await engine.inspectOwnedTrash(after: cursor)
                guard let self, !Task.isCancelled, self.current(expected, engine: engine) else { return }
                if loadMore {
                    let existing = Set(self.groups.map(\.id))
                    self.groups += value.groups.filter { !existing.contains($0.id) }
                } else { self.groups = value.groups }
                self.nextCursor = value.nextCursor
                self.listedEngine = engine
                let available: Bool
                switch value.readiness { case .available, .absent: available = true; default: available = false }
                self.metadataUsable = available
                finished = true
                ApplicationDiagnostics.shared.event(.browse, available ? .completed : .failed, trace: trace,
                    error: available ? nil : DiagnosticErrors.operation(FileOperationFailure.unavailable), context: .init(.ownedTrashRead))
                let message = resultMessage ?? (!available
                    ? "Recorded items could not be fully reviewed. Existing files and history have been kept."
                    : !value.refusedEntries.isEmpty ? "Some earlier records need review. Their items have been kept."
                    : "Sizes and names were recorded when these items were moved. They are checked again before an action.")
                self.render(message: message, busy: false,
                    emptyTitle: !available ? "Recorded items unavailable"
                        : value.refusedEntries.isEmpty ? "No recorded Trash items" : "Recorded items need review",
                    offersReview: !available || !value.refusedEntries.isEmpty)
                self.inspection = nil
            } catch {
                guard let self, !Task.isCancelled, self.current(expected, engine: engine) else { return }
                self.metadataUsable = false; self.listedEngine = nil
                finished = true
                ApplicationDiagnostics.shared.event(.browse, .failed, trace: trace, error: DiagnosticErrors.project(error),
                    context: .init(.ownedTrashRead), causes: DiagnosticErrors.causes(error))
                self.render(message: "Recorded items could not be read. Existing files and history have been kept.",
                    busy: false, emptyTitle: "Recorded items unavailable", offersReview: true)
                self.inspection = nil
            }
        }
    }
    private func render(message: String, busy: Bool, emptyTitle: String = "No recorded Trash items", offersReview: Bool = false) {
        tool?.update(groups.map { Self.presentation($0, actionsEnabled: metadataUsable) }, message: message, hasMore: nextCursor != nil,
            busy: busy, emptyTitle: emptyTitle, offersHistoryReview: offersReview || failedGroupID != nil)
    }
    private static func presentation(_ group: OwnedTrashGroup, actionsEnabled: Bool) -> OwnedTrashGroupPresentation {
        .init(id: group.id, createdAt: group.createdAt, entries: group.entries.map {
            .init(id: $0.id, originalURL: $0.originalURL, isDirectory: $0.isDirectory,
                recordedByteCount: $0.recordedByteCount, stateTitle: stateTitle($0), isRetained: $0.state == .retained)
        }, canRestore: actionsEnabled && OwnedTrashFeature.permitsRestore(group),
        canRestoreSelected: actionsEnabled && OwnedTrashFeature.singleItemRestoreAvailable && group.canRestoreSelectedEntry,
        canCheckRestore: actionsEnabled && OwnedTrashFeature.singleItemRestoreAvailable && group.canCheckRestoreOutcome,
        canDelete: actionsEnabled && OwnedTrashFeature.permitsDelete(group),
        needsReview: group.reviewRequired,
        explanation: group.canCheckRestoreOutcome
            ? "Traverse couldn’t confirm this item’s restore. Check Restore Outcome looks for the recorded item in both folders."
            : group.reviewRequired
                ? "This group needs review. The result of each item is shown above."
            : group.confirmedDeletionCount == group.entries.count
                ? "These recorded items were permanently deleted. This group can no longer be restored."
                : !group.canRestoreWholeGroup && !group.canDeleteWholeGroup
                    ? "This recorded group is for review only. Restore and permanent Delete are unavailable here."
                : "Restore returns items to their original folders and keeps any existing file in place.",
        canOpenOriginalFolder: actionsEnabled)
    }
    private static func stateTitle(_ entry: OwnedTrashEntry) -> String {
        switch entry.state {
        case .retained: "Moved to Trash"
        case .restored: entry.restoreDestinationURL.map { "Restored as \($0.lastPathComponent)" } ?? "Restored"
        case .restoreUnconfirmed: "Restore needs checking"
        case .deleteIntent, .uncertain: "Needs review"
        case .deleteConfirmed: "Permanently deleted"
        }
    }
    private func review(_ id: UUID?) {
        guard let browser, !browser.isBrowserSuspended else { return }
        if let failedGroupID, (id == nil || id == failedGroupID), browser.lastRecoveryRecordID == failedGroupID,
           browser.lastOperationResult != nil {
            browser.showLastOperationResult(nil)
            return
        }
        if let id { browser.openOperationRecovery(recordID: id) }
        else { browser.showOperationRecovery(nil) }
    }

    private func openRecordedLocation(_ id: UUID, entryID: Int, location: OwnedTrashWindow.RecordedLocation) {
        guard recordedLocationLookup == nil, !actionPending, metadataUsable, let browser, !browser.isBrowserSuspended,
              let tool, let engine = browser.recoverableFileOperations, engine === listedEngine,
              let entry = groups.first(where: { $0.id == id })?.entries.first(where: { $0.id == entryID })
        else { return }
        guard location == .originalFolder ? browser.canOpenBrowserTab : entry.state == .retained else { return }
        let url = location == .originalFolder ? entry.originalURL : entry.trashedURL
        let revision = tool.originalFolderSelectionRevision
        guard tool.acceptsRecordedLocation(group: id, entryID: entryID, revision: revision, location: location),
              let permit = browser.operationCoordinator.beginInspection() else { return }
        let coordinator = browser.operationCoordinator, expected = generation
        let roots = browser.chosenCloudRoots
        tool.showRecordedLocationCheck(true, location: location)
        recordedLocationLookup = Task { [weak self, weak browser, weak tool] in
            var message: String?
            defer {
                coordinator.finishInspection(permit)
                self?.recordedLocationLookup = nil
                tool?.showRecordedLocationCheck(false, location: location, message: message)
            }
            guard let self, let browser, let tool else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && current(expected, engine: engine) && self.tool === tool
                    && tool.acceptsRecordedLocation(group: id, entryID: entryID, revision: revision, location: location)
            }
            let access = await browser.accessLifetime(for: [url])
            defer { withExtendedLifetime(access) {} }
            guard isCurrent() else { return }
            let currentRoots = roots + browser.chosenCloudRoots
            let checked = if location == .originalFolder {
                try? await engine.checkedOriginalTrashFolder(recordID: id, entryID: entryID, expecting: url, excluding: currentRoots)
            } else {
                try? await engine.checkedRecordedTrashItem(recordID: id, entryID: entryID, expecting: url, excluding: currentRoots)
            }
            guard isCurrent() else { return }
            if let checked, !browser.ordinaryOperationRequiresFinder([checked]) {
                if location == .trashedItem {
                    NSWorkspace.shared.activateFileViewerSelecting([checked])
                    return
                }
                if browser.openNewTab(at: .directory(checked)) {
                    message = "The original folder opened in a new tab."
                    browser.viewIfLoaded?.window?.makeKeyAndOrderFront(nil)
                    return
                }
            }
            if location == .trashedItem {
                message = "Traverse couldn’t confirm the recorded Trash item. It may have been restored, emptied, or replaced."
            } else {
                message = "Traverse couldn’t verify and open the original folder. It may have moved or become unavailable."
            }
        }
    }
    private func promptForRestoreName(_ id: UUID, entryID: Int) {
        guard restoreNamePrompt == nil, !actionPending, metadataUsable,
              let browser, !browser.isBrowserSuspended, !browser.isReadOnlyFileSession, browser.canRunExclusiveFileCommand,
              let engine = browser.recoverableFileOperations, engine === listedEngine,
              let tool, !tool.isBusy, let window = tool.window, window.isKeyWindow, window.attachedSheet == nil,
              let group = groups.first(where: { $0.id == id }), OwnedTrashFeature.permitsRestore(group),
              OwnedTrashFeature.singleItemRestoreAvailable, group.canRestoreSelectedEntry,
              let entry = group.entries.first(where: { $0.id == entryID && $0.state == .retained }) else { return }
        let expected = generation, revision = tool.originalFolderSelectionRevision
        guard tool.stillShowsRestoreSelection(group: id, entryID: entryID, revision: revision) else { return }
        let original = entry.originalURL.lastPathComponent as NSString
        let stem = entry.isDirectory ? original as String : original.deletingPathExtension
        let ext = entry.isDirectory ? "" : original.pathExtension
        let suggested = stem + " Restored" + (ext.isEmpty ? "" : "." + ext)
        let initial = OwnedTrashRestorePlan.acceptsAlternateName(suggested, originalName: original as String) ? suggested : ""
        let sheet = NativeTextInputSheet(title: "Restore As…", confirmTitle: "Restore",
            message: "Choose a different name in the original folder. Existing items stay in place.",
            initial: initial, fieldLabel: "Name") { name in
            OwnedTrashRestorePlan.acceptsAlternateName(name, originalName: original as String) ? nil : "Enter a different, valid name."
        }
        actionPending = true
        tool.setBusy(true, locksSelection: true)
        restoreNamePrompt = Task { [weak self, weak tool] in
            let choice: String?
            if let self, self.current(expected, engine: engine), self.tool === tool, window.isKeyWindow,
               window.attachedSheet == nil, tool?.stillShowsRestoreSelection(group: id, entryID: entryID, revision: revision) == true {
                choice = await sheet.choose(in: window)
            } else { choice = nil }
            guard let self else { return }
            self.restoreNamePrompt = nil
            self.actionPending = false
            guard !Task.isCancelled, self.current(expected, engine: engine), let tool, self.tool === tool,
                  tool.stillShowsRestoreSelection(group: id, entryID: entryID, revision: revision), window.attachedSheet == nil else {
                if self.tool?.isOpen == true && self.tool?.isShowingHome == false { self.refresh() }
                return
            }
            tool.setBusy(false)
            if let choice { self.restore(id, entryID: entryID, alternateName: choice) }
        }
    }

    private func restore(_ id: UUID, entryID: Int?, alternateName: String? = nil) {
        guard !actionPending, metadataUsable, let browser, !browser.isBrowserSuspended, !browser.isReadOnlyFileSession,
              browser.view.window != nil, browser.view.window?.attachedSheet == nil,
              browser.canRunExclusiveFileCommand, browser.recoverableFileOperations === listedEngine,
              let group = groups.first(where: { $0.id == id }), OwnedTrashFeature.permitsRestore(group),
              (!GeneratedSandboxReview.ownedTrashRequested ||
                  GeneratedSandboxReview.ownedTrashGroupAllowed(group.entries.map(\.originalURL))),
              let record = group.recoveryRecord, alternateName == nil || entryID != nil else { return }
        if let entryID {
            guard OwnedTrashFeature.singleItemRestoreAvailable, group.canRestoreSelectedEntry,
                  group.entries.contains(where: { $0.id == entryID && $0.state == .retained }) else { return }
        }
        actionPending = true
        ApplicationDiagnostics.shared.event(.fileOperation, .requested, context: .init(.ownedTrashRestore))
        tool?.setBusy(true, message: entryID == nil ? "Checking and restoring this group…" : "Checking and restoring the selected item…",
                      locksSelection: true)
        browser.startRecoveryOperation(record, rollback: false, presentsResult: false,
            qaOwnedTrashOriginals: GeneratedSandboxReview.ownedTrashRequested ? group.entries.map(\.originalURL) : nil,
            ownedTrashEntryID: entryID, ownedTrashAlternateName: alternateName) { [weak self, weak browser] outcome in
            guard let self else { return }
            self.actionPending = false
            self.failedGroupID = outcome.result.items.contains { !$0.recoveryURLs.isEmpty } ? id : nil
            if let browser { Self.recordResult(outcome, browser: browser) }
            if OwnedTrashFeature.browseReady {
                let success = if alternateName != nil { "The item was restored under its new name in the original folder." }
                    else if entryID != nil { "The item was restored to its original folder." }
                    else { "The group was restored to its original folders." }
                let hasNameConflict = outcome.result.items.contains { $0.status == .failed(.conflict) }
                let message = hasNameConflict && group.canRestoreSelectedEntry && OwnedTrashFeature.singleItemRestoreAvailable
                    ? "That name is in use. Select the item and choose Restore As… to use a different name."
                    : Self.resultMessage(outcome.result, success: success)
                self.refresh(resultMessage: message)
            } else {
                self.metadataUsable = false
                self.render(message: "QA stopped after Restore. Review the recorded result and container count.", busy: false, offersReview: true)
            }
        }
        if browser.operationTask == nil && browser.operationPreparationTask == nil {
            actionPending = false
            metadataUsable = false
            render(message: "Finish the current file work, then refresh before restoring.", busy: false)
        }
    }

    private func checkRestore(groupID: UUID) {
        guard metadataUsable, let group = groups.first(where: { $0.id == groupID }),
              group.canCheckRestoreOutcome, let record = group.recoveryRecord else { return }
        checkRestore(record, fromTrash: true)
    }

    func checkRestore(_ record: OperationRecoveryRecord, fromTrash: Bool = false) {
        guard OwnedTrashFeature.singleItemRestoreAvailable, !actionPending,
              let entryID = record.selectedTrashRestoreEntryID,
              let browser, !browser.isBrowserSuspended, browser.canRunExclusiveFileCommand,
              let engine = browser.recoverableFileOperations,
              !fromTrash || engine === listedEngine, let permit = browser.operationCoordinator.beginInspection() else { return }
        actionPending = true
        let coordinator = browser.operationCoordinator, expected = generation
        let roots = browser.chosenCloudRoots
        let recovery = browser.recoveryWindow
        if fromTrash { tool?.setBusy(true, message: "Checking the recorded item…", locksSelection: true) }
        else { recovery?.showTrashRestoreCheck("Checking the recorded item…") }
        Task { [weak self, weak browser, weak recovery] in
            let message: String
            var didSettle = false
            do {
                let location = try await engine.checkOwnedTrashRestore(recordID: record.id, entryID: entryID,
                    chosenCloudRoots: roots + (browser?.chosenCloudRoots ?? []))
                didSettle = location != .unconfirmed
                message = switch location {
                case .restored: "The recorded item is in its original folder."
                case .stillInTrash: "The recorded item is still in Trash. You can choose Restore again."
                case .stillInTrashWithNameConflict: "The recorded item is still in Trash. That name is in use. Choose Restore As… to keep both items."
                case .unconfirmed: "Traverse couldn’t verify the item in either location. Both locations have been kept for review."
                }
            } catch {
                message = (error as? FileOperationFailure)?.userMessage ?? "The restore outcome could not be checked."
            }
            coordinator.finishInspection(permit)
            guard let self else { return }
            self.actionPending = false
            guard let browser, !browser.isBrowserSuspended, browser.recoverableFileOperations === engine else { return }
            if didSettle && self.failedGroupID == record.id { self.failedGroupID = nil }
            if self.tool?.isOpen == true, self.tool?.isShowingHome == false {
                // The reopened list waited for this check. Read it afresh and reserve
                // the result message for the presentation that started the check.
                self.refresh(resultMessage: self.current(expected, engine: engine) ? message : nil)
            }
            if recovery?.selectedRecordID == record.id { recovery?.showTrashRestoreCheck(message) }
            browser.inspectOperationRecovery()
        }
    }
    private func prepareDelete(_ id: UUID) {
        guard OwnedTrashFeature.canPermanentlyDelete, !actionPending, metadataUsable, deletionPreparation == nil, let browser,
              !browser.isBrowserSuspended, browser.canRunExclusiveFileCommand,
              let tool, tool.isOpen, let host = tool.window, host.attachedSheet == nil,
              let engine = browser.recoverableFileOperations,
              engine === listedEngine,
              let group = groups.first(where: { $0.id == id }), OwnedTrashFeature.permitsDelete(group),
              (!GeneratedSandboxReview.ownedTrashRequested ||
                  GeneratedSandboxReview.ownedTrashGroupAllowed(group.entries.map(\.originalURL))),
              let lease = browser.operationCoordinator.beginInspection() else { return }
        let coordinator = browser.operationCoordinator, expected = generation
        ApplicationDiagnostics.shared.event(.fileOperation, .requested, context: .init(.ownedTrashDelete))
        tool.setBusy(true, message: "Preparing the selected group…")
        deletionPreparation = Task { [weak self, weak host] in
            let plan: OwnedTrashDeletionPlan
            do { plan = try await engine.prepareOwnedTrashDeletion(recordID: id) }
            catch {
                coordinator.finishInspection(lease)
                guard let self, !Task.isCancelled, self.current(expected, engine: engine) else { return }
                self.deletionPreparation = nil
                self.metadataUsable = false; self.listedEngine = nil
                ApplicationDiagnostics.shared.event(.fileOperation, .failed, error: DiagnosticErrors.project(error),
                    context: .init(.ownedTrashDelete), causes: DiagnosticErrors.causes(error))
                self.render(message: (error as? FileOperationFailure)?.userMessage
                    ?? "This group could not be prepared. Its recorded items have been kept.", busy: false, offersReview: true)
                return
            }
            coordinator.finishInspection(lease)
            guard let self, let host, !Task.isCancelled, self.current(expected, engine: engine) else { return }
            guard !GeneratedSandboxReview.ownedTrashRequested ||
                  GeneratedSandboxReview.ownedTrashGroupAllowed(plan.entries.map(\.originalURL)) else {
                self.deletionPreparation = nil
                self.metadataUsable = false
                self.render(message: "This generated QA group differs from the admitted files. Nothing was deleted.", busy: false, offersReview: true)
                return
            }
            guard self.tool?.selectedGroupID == id else {
                self.deletionPreparation = nil
                self.tool?.setBusy(false, message: "The selected group changed. No item was changed.")
                return
            }
            let alert = OwnedTrashDeletionReview.make(originalURLs: plan.entries.map(\.originalURL))
            let response = await alert.beginSheetModal(for: host)
            guard !Task.isCancelled, self.current(expected, engine: engine) else { return }
            self.deletionPreparation = nil
            guard self.tool?.selectedGroupID == id else {
                self.render(message: "The selected group changed. No item was changed.", busy: false)
                return
            }
            guard response == .alertFirstButtonReturn else {
                ApplicationDiagnostics.shared.event(.fileOperation, .cancelled, context: .init(.ownedTrashDelete))
                self.render(message: "Permanent deletion cancelled. No item was changed.", busy: false)
                return
            }
            self.performDelete(plan, engine: engine)
        }
    }
    private func performDelete(_ plan: OwnedTrashDeletionPlan, engine: RecoverableFileOperations) {
        guard OwnedTrashFeature.canPermanentlyDelete, let browser, !browser.isBrowserSuspended, browser.recoverableFileOperations === engine,
              (!GeneratedSandboxReview.ownedTrashRequested ||
                  GeneratedSandboxReview.ownedTrashGroupAllowed(plan.entries.map(\.originalURL))),
              browser.canRunExclusiveFileCommand,
              browser.startOperationPresentation("Permanently deleting this Trash group…") else {
            metadataUsable = false
            render(message: "Another operation started. Refresh this group before trying again.", busy: false)
            return
        }
        actionPending = true
        tool?.setBusy(true, message: "Checking and permanently deleting this group…", locksSelection: true)
        let tab = browser.activeID, visit = browser.sessionID
        browser.operationTask = Task { [weak self, browser] in
            let lifetime = await browser.accessLifetime(for: plan.entries.flatMap { [$0.originalURL, $0.trashedURL] })
            defer { withExtendedLifetime(lifetime) {} }
            if GeneratedSandboxReview.ownedTrashRequested {
                guard await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "before"),
                      OwnedTrashFeature.canPermanentlyDelete else {
                    browser.finishOperationPresentation()
                    self?.actionPending = false
                    self?.metadataUsable = false
                    self?.render(message: "QA container accounting failed before Delete. Nothing was deleted.", busy: false, offersReview: true)
                    return
                }
            }
            let outcome = await engine.permanentlyDeleteOwnedTrash(plan, progress: browser.operationProgressSink)
            var qaCounted = true
            if GeneratedSandboxReview.ownedTrashRequested {
                qaCounted = await GeneratedSandboxReview.accountOwnedTrashContainer(phase: "after")
                if outcome.result.disposition != .succeeded {
                    GeneratedSandboxReview.stopOwnedTrashQualification()
                }
            }
            browser.completeRecoverablePresentation(outcome, initiatingTab: tab, visit: visit, presentsResult: false)
            browser.noteTrashContentsChanged()
            Self.recordResult(outcome, browser: browser)
            guard let self else { return }
            self.actionPending = false
            self.failedGroupID = outcome.result.disposition == .succeeded ? nil : plan.recordID
            if qaCounted && OwnedTrashFeature.runtimeReady {
                self.refresh(resultMessage: Self.resultMessage(outcome.result,
                    success: "The group was permanently deleted. It can no longer be restored."))
            } else {
                self.metadataUsable = false
                self.render(message: "QA stopped after Delete. Review the recorded result and container count.", busy: false, offersReview: true)
            }
        }
    }
    private static func resultMessage(_ result: FileOperationResult, success: String) -> String {
        if result.disposition == .succeeded { return success }
        for item in result.items {
            if case let .failed(failure) = item.status { return failure.userMessage }
        }
        return OperationResultDescription(result: result).summary
    }
    private static func recordResult(_ outcome: RecoverableOperationResult, browser: BrowserViewController) {
        ApplicationDiagnostics.shared.recordOperationResult(outcome.result, trace: browser.completedOperationDiagnosticTrace)
        browser.completedOperationDiagnosticTrace = nil
        browser.operationResultsButton.isHidden = false
        browser.operationResultsButton.isEnabled = browser.canInspectLastOperationResult
    }
}
