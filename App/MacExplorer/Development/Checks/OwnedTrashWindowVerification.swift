#if DEBUG
import AppKit
import Combine
@testable import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// Trash UI checks in the existing native runner. Filesystem actions use
/// only their generated fixture and local adapter.
@MainActor
enum OwnedTrashWindowVerification {
    static func verifyRestoreCheckAfterReopen(in browser: BrowserViewController, fixture root: URL) async throws {
        let state = root.appendingPathComponent("trash-restore-check-state", isDirectory: true)
        let returned = root.appendingPathComponent("trash-restore-check-returned", isDirectory: true)
        let source = root.appendingPathComponent("source/Restore Check.txt")
        let other = root.appendingPathComponent("source/Still Retained.txt")
        let payload = Data("Generated restore outcome.\n".utf8)
        try await Task.detached {
            for folder in [state, returned] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            for item in [source, other] { try payload.write(to: item, options: .withoutOverwriting) }
        }.value
        let journal = state.appendingPathComponent("operation-recovery", isDirectory: true)
        let adapter = LocalFileOperations(trash: { input in
            guard input == source || input == other else { throw FileOperationFailure.invalidRequest }
            let output = returned.appendingPathComponent(input.lastPathComponent)
            try FileManager().moveItem(at: input, to: output)
            return output
        })
        let noTrash = LocalFileOperations(trash: { _ in throw FileOperationFailure.invalidRequest })
        let policy = NativeTrashMutationPolicy.regularFilesOnly
        let writer = RecoverableFileOperations(journalDirectory: journal, hooks: RecoveryHooks(), legacy: adapter,
            nativeTrashPolicy: policy)
        let moved = await writer.perform(.trash(sources: [source, other]))
        let seeded = try await writer.inspectOwnedTrash()
        guard moved.result.disposition == .succeeded, let id = moved.recordID,
              let entry = seeded.groups.first(where: { $0.id == id })?.entries.first(where: { $0.originalURL == source }) else {
            throw UIVerification.Failure(message: "The generated Trash group could not be seeded.")
        }
        let interrupted = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure }), legacy: noTrash,
            nativeTrashPolicy: policy)
        let plan = try await interrupted.prepareOwnedTrashRestore(recordID: id, entryID: entry.id)
        let uncertain = await interrupted.restoreOwnedTrashEntry(plan)
        let pending = try await interrupted.inspectOwnedTrash()
        try UIVerification.require(uncertain.result.items.first?.status == .failed(.recoveryUncertain)
            && pending.groups.first(where: { $0.id == id })?.canCheckRestoreOutcome == true,
            "The generated restore must be visible with an unresolved outcome.")

        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var hooks = RecoveryHooks()
        hooks.journalHooks.beforeSaveCommit = {
            entered.signal()
            guard release.wait(timeout: .now() + 15) == .success else { throw FileOperationFailure.ioFailure }
        }
        let checker = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, legacy: noTrash,
            activity: ApplicationFileActivity.beginOperation, nativeTrashPolicy: policy)
        let originalEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = checker
        defer {
            release.signal()
            browser.ownedTrash.close()
            browser.recoverableFileOperations = originalEngine
        }
        browser.ownedTrash.show(visible: false)
        func shownGroup() -> OwnedTrashWindow? {
            NSApp.windows.compactMap { $0.windowController as? OwnedTrashWindow }
                .first { $0.isOpen && !$0.isBusy && $0.selectedGroupID == id }
        }
        try await UIVerification.waitUntil("Recorded Trash lists the pending restore") { shownGroup() != nil }
        guard let tool = shownGroup(), let content = tool.window?.contentView,
              let check = button("owned-trash-check-restore", in: content), let action = check.action,
              let status = descendants(content).compactMap({ $0 as? NSTextField }).first(where: {
                  $0.accessibilityIdentifier() == "owned-trash-status"
              }) else { throw UIVerification.Failure(message: "The selected Trash group did not offer Check Restore Outcome.") }
        try UIVerification.require(check.isEnabled && NSApp.sendAction(action, to: check.target, from: check),
            "The Check Restore Outcome button did not dispatch.")
        try await UIVerification.waitUntil("Hold the real restore check at the private journal write") {
            entered.wait(timeout: .now()) == .success
        }
        try UIVerification.require(tool.isBusy && browser.operationCoordinator.inspectionCount > 0,
            "The worker did not retain the check while its result was pending.")
        browser.ownedTrash.close()
        try await UIVerification.waitUntil("Close the Recorded Trash list") { !tool.isOpen }
        browser.ownedTrash.show(visible: false)
        try UIVerification.require(tool.isOpen && tool.isBusy && status.stringValue.contains("still finishing"),
            "The reopened Trash list did not wait for the original check.")
        release.signal()
        try await UIVerification.waitUntil("The reopened Trash list reads fresh history after the held result drains") {
            tool.isOpen && !tool.isBusy && tool.selectedGroupID == id
                && browser.operationCoordinator.inspectionCount == 0
        }
        try UIVerification.require(status.stringValue.contains("Sizes and names were recorded")
            && !status.stringValue.contains("The recorded item is in its original folder."),
            "The original restore result was shown on the reopened presentation.")
        let fresh = try await checker.inspectOwnedTrash()
        let group = fresh.groups.first(where: { $0.id == id })
        try UIVerification.require(group?.canCheckRestoreOutcome == false
            && group?.entries.first(where: { $0.id == entry.id })?.state == .restored,
            "The private check did not verify the exact recorded entry.")
        let bytesKept = try await Task.detached {
            try Data(contentsOf: source) == payload
                && Data(contentsOf: returned.appendingPathComponent(other.lastPathComponent)) == payload
        }.value
        try UIVerification.require(bytesKept, "The check touched a generated restored or retained file.")
    }

    static func verifyIndicatorChangeDelivery() async throws {
        let older = Data(#"{"metric":"File size","items":[2,20,200],"megabytes":[4,40,400]}"#.utf8)
        var preferences = try JSONDecoder().decode(TrashIndicatorPreferences.self, from: older)
        try UIVerification.require(preferences.isValid && preferences.thresholds == [4_000_000, 40_000_000, 400_000_000],
            "An existing Trash indicator profile did not keep its size settings.")
        preferences.metric = .files
        try UIVerification.require(preferences.thresholds == [1, 10, 50] && preferences.items == [2, 20, 200],
            "The new file-count thresholds were not independent of item count.")
        preferences.files = [3, 30, 300]
        let roundTrip = try JSONDecoder().decode(TrashIndicatorPreferences.self, from: JSONEncoder().encode(preferences))
        try UIVerification.require(roundTrip == preferences && roundTrip.thresholds == [3, 30, 300],
            "File-count thresholds were lost when saving Trash settings.")
        // The preference is turned off before the first refresh. This exercises
        // the App's event queue without opening the user's Trash.
        let indicator = TrashIndicator()
        var disabled = TrashIndicatorPreferences()
        disabled.metric = .off
        indicator.refresh(disabled)
        var notifications = 0
        let subscription = indicator.contentsChanges.sink { notifications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<12 { indicator.noteContentsChanged(disabled) }
        let deadline = ContinuousClock.now + .seconds(2)
        while notifications == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        indicator.noteContentsChanged(disabled)
        await indicator.closeAndDrain()
        try UIVerification.require(notifications == 1 && indicator.status == .off,
            "A burst of Home Trash changes was duplicated or delivered after shutdown")
    }

    static func verifyOpenHomeWatch(fixture root: URL) async throws {
        let fixture = root.appendingPathComponent("home-trash-watch-test", isDirectory: true)
        try await Task.detached { try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false) }.value
        let indicator = TrashIndicator()
        indicator.homeMonitorDirectoryForVerification = fixture
        var preferences = TrashIndicatorPreferences()
        preferences.metric = .off
        indicator.refresh(preferences)
        try UIVerification.require(indicator.homeObservationForVerification == nil, "A disabled indicator began watching a closed list.")
        let first = UUID(), second = UUID()
        indicator.setHomeListingVisible(true, owner: first)
        guard let watcher = indicator.homeObservationForVerification, await watcher.waitUntilStarted() else {
            await indicator.closeAndDrain()
            throw UIVerification.Failure(message: "An open list did not start the generated directory observation.")
        }
        indicator.setHomeListingVisible(true, owner: second)
        indicator.setHomeListingVisible(false, owner: first)
        var events = 0
        let subscription = indicator.contentsChanges.sink { events += 1 }
        defer { subscription.cancel() }
        do {
            try UIVerification.require(indicator.homeObservationForVerification === watcher, "Closing one list stopped the shared watch.")
            try await Task.detached {
                try Data().write(to: fixture.appendingPathComponent("External Change.txt"), options: .withoutOverwriting)
            }.value
            try await UIVerification.waitUntil("Deliver a generated trash directory change") { events > 0 }

            var activeWatcher = watcher
            for reopenDuringBackoff in [false, true] {
                let name = reopenDuringBackoff ? "closed-home-trash-watch" : "prior-home-trash-watch"
                let displaced = fixture.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
                let beforeReplacement = events
                let restartLimit = ContinuousClock.now + .seconds(9)
                try await Task.detached {
                    try FileManager.default.moveItem(at: fixture, to: displaced)
                    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
                }.value
                if reopenDuringBackoff {
                    try await UIVerification.waitUntil("Retire the invalidated Home Trash watch") {
                        indicator.homeObservationForVerification == nil || ContinuousClock.now >= restartLimit
                    }
                    try UIVerification.require(indicator.homeObservationForVerification == nil,
                        "The monitor did not enter backoff before the last listing closed.")
                    indicator.setHomeListingVisible(false, owner: second)
                    indicator.setHomeListingVisible(true, owner: first)
                    try UIVerification.require(indicator.homeObservationForVerification == nil && indicator.status == .off,
                        "Reopening the list escaped the watch backoff or activated the fill indicator.")
                }
                try await UIVerification.waitUntil("Watch the recreated Home Trash after invalidation") {
                    if ContinuousClock.now >= restartLimit { return true }
                    guard let current = indicator.homeObservationForVerification else { return false }
                    return current !== activeWatcher
                }
                guard let replacement = indicator.homeObservationForVerification, replacement !== activeWatcher,
                      await replacement.waitUntilStarted() else {
                    throw UIVerification.Failure(message: "The replacement watch did not start for the open listing.")
                }
                activeWatcher = replacement
                try await UIVerification.waitUntil("Deliver invalidation and the replacement watch refresh") {
                    events >= beforeReplacement + 2 || ContinuousClock.now >= restartLimit
                }
                try UIVerification.require(events >= beforeReplacement + 2, "The new watch did not refresh its open listing.")
                let beforeWrite = events
                try await Task.detached {
                    try Data().write(to: fixture.appendingPathComponent("After Replacement.txt"), options: .withoutOverwriting)
                }.value
                try await UIVerification.waitUntil("Deliver a change from the replacement watch") { events > beforeWrite }
            }
            indicator.setHomeListingVisible(false, owner: first)
            await activeWatcher.waitUntilStopped()
            try UIVerification.require(indicator.homeObservationForVerification == nil && indicator.status == .off,
                "The final close retained an observation or enabled the disabled fill indicator.")
            await indicator.closeAndDrain()
        } catch {
            await indicator.closeAndDrain()
            throw error
        }
    }

    static func verifyHomeAccessReview() async throws {
        guard TrashIndicator.isAvailable else { return }
        let tool = OwnedTrashWindow(settings: BrowserSettings(persist: false), startsAtHome: true)
        defer { tool.close() }
        guard let window = tool.window, let content = window.contentView else {
            throw UIVerification.Failure(message: "Home Trash did not create its native window.")
        }
        var settingsOpens = 0
        tool.onReviewHomeAccess = { settingsOpens += 1; return true }
        func showsAccessAction() -> Bool {
            content.layoutSubtreeIfNeeded()
            return UIVerification.ownedAccessibilityButtons(in: content).contains { $0.name == "Full Disk Access…" }
        }
        tool.showHomeContents(nil, message: "Access denied.", reviewAccess: true)
        try await Task.sleep(for: .milliseconds(80))
        try UIVerification.require(showsAccessAction() && settingsOpens == 0, "The denied listing did not offer an explicit permission action.")
        tool.beginHomeRefresh()
        try await Task.sleep(for: .milliseconds(80))
        try UIVerification.require(!showsAccessAction(), "A fresh check retained the old permission action.")
        tool.showHomeContents(.init(items: [], isComplete: true), message: "Home Trash is empty.")
        try await Task.sleep(for: .milliseconds(80))
        try UIVerification.require(!showsAccessAction(), "An accessible empty Trash showed a permission action.")
        tool.windowWillClose(.init(name: NSWindow.willCloseNotification, object: window))
        try UIVerification.require(tool.isShowingHome && !tool.isOpen && settingsOpens == 0,
            "Closing discarded the chosen location or opened Settings.")
    }

    static func verifyRecordedGroupFilter(fixture: URL) throws {
        let tool = OwnedTrashWindow(settings: BrowserSettings(persist: false))
        defer { tool.close() }
        func group(_ folder: String, _ name: String) -> OwnedTrashGroupPresentation {
            let url = fixture.appendingPathComponent(folder).appendingPathComponent(name)
            let item = OwnedTrashItemPresentation(id: 0, originalURL: url, isDirectory: false,
                recordedByteCount: 10, stateTitle: "Moved to Trash", isRetained: true)
            return .init(id: UUID(), createdAt: .now, entries: [item], canRestore: true, canRestoreSelected: true,
                canCheckRestore: false, canDelete: true, needsReview: false, explanation: "Generated recorded item.",
                canOpenOriginalFolder: true)
        }
        let first = group("Former Archive", "Budget.txt"), second = group("Former Library", "Guide.txt")
        let added = group("Older Reports", "History.txt")
        var actions: [UUID] = []
        var alternateRestores: [UUID] = []
        var originalFolders: [UUID] = []
        var revealed: [UUID] = []
        tool.onRestore = { id, _ in actions.append(id) }
        tool.onRestoreAs = { id, entry in if entry == 0 { alternateRestores.append(id) } }
        tool.onOpenOriginalFolder = { id, item in if item == 0 { originalFolders.append(id) } }
        tool.onRevealTrashedItem = { id, item in if item == 0 { revealed.append(id) } }
        tool.update([first, second], message: "", hasMore: true, busy: false)
        guard let content = tool.window?.contentView,
              let filter = descendants(content).compactMap({ $0 as? NSSearchField }).first(where: {
                  $0.accessibilityIdentifier() == "recorded-trash-filter"
              }), let action = filter.action,
              let table = descendants(content).compactMap({ $0 as? NSTableView }).first(where: {
                  $0.accessibilityLabel() == "Groups moved to Trash using Traverse"
              }), let items = descendants(content).compactMap({ $0 as? NSTableView }).first(where: {
                  $0.accessibilityLabel() == "Items in the selected Trash group"
              }), let restore = button("owned-trash-restore-group", in: content),
              let restoreAs = button("owned-trash-restore-as", in: content),
              let originalFolder = button("owned-trash-original-folder", in: content),
              let reveal = button("owned-trash-reveal-item", in: content)
        else { throw UIVerification.Failure(message: "The recorded Trash filter or group table is missing.") }
        func query(_ value: String) {
            filter.stringValue = value
            NSApp.sendAction(action, to: filter.target, from: filter)
        }
        query("FORMER LIBRARY")
        restore.performClick(nil)
        restoreAs.performClick(nil)
        originalFolder.performClick(nil)
        reveal.performClick(nil)
        try UIVerification.require(table.numberOfRows == 1 && tool.selectedGroupID == nil && actions.isEmpty
            && alternateRestores.isEmpty && !restoreAs.isEnabled
            && originalFolders.isEmpty && !originalFolder.isEnabled && !restore.isEnabled && revealed.isEmpty && !reveal.isEnabled,
            "A filtered Trash action substituted the only matching group.")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        restore.performClick(nil)
        restoreAs.performClick(nil)
        originalFolder.performClick(nil)
        reveal.performClick(nil)
        try UIVerification.require(actions == [second.id] && originalFolders == [second.id]
            && alternateRestores == [second.id] && revealed == [second.id],
            "The visible Trash group sent a different recorded ID.")
        tool.showRecordedLocationCheck(true, location: .trashedItem)
        try UIVerification.require(!originalFolder.isEnabled && !reveal.isEnabled && restore.isEnabled, "A location check blocked unrelated Trash actions.")
        tool.showRecordedLocationCheck(false)
        tool.update([added, second, first], message: "", hasMore: true, busy: false)
        try UIVerification.require(table.numberOfRows == 1 && tool.selectedGroupID == second.id,
            "A refresh or pagination replaced the filter selection.")
        query("no matching item")
        try UIVerification.require(table.numberOfRows == 0 && tool.selectedGroupID == nil && !restore.isEnabled,
            "A filter with no match retained a hidden Restore target.")
        query("")
        try UIVerification.require(table.numberOfRows == 3 && tool.selectedGroupID == nil,
            "Clearing the Trash filter changed which group could be restored.")
        query("Budget.txt")
        try UIVerification.require(table.numberOfRows == 1, "The group filter ignored the recorded item name.")
        tool.showRecordedItem(groupID: added.id, entryID: 0)
        try UIVerification.require(filter.stringValue.isEmpty && table.numberOfRows == 3 && tool.selectedGroupID == added.id
            && items.selectedRow == 0 && actions == [second.id] && alternateRestores == [second.id],
            "Opening a matched Trash record did not select the exact item or changed files on arrival.")
        tool.setBusy(true, locksSelection: true)
        try UIVerification.require(!filter.isEnabled && !restore.isEnabled && !restoreAs.isEnabled,
            "An active Trash action allowed a selection change.")
    }

    static func run(root: URL, settings: BrowserSettings, parent: NSWindow?, recording: Bool) async throws -> [[String: Any]] {
        let previousSize = settings.interfaceSize, previousAppearance = settings.appearance
        let previousMotion = settings.motion, previousStyle = settings.navigationStyle
        settings.interfaceSize = .init(100); settings.appearance = .dark
        settings.motion.mode = .full; settings.navigationStyle = .glass
        let tool = OwnedTrashWindow(settings: settings)
        defer {
            tool.close(); settings.interfaceSize = previousSize; settings.appearance = previousAppearance
            settings.motion = previousMotion; settings.navigationStyle = previousStyle
        }
        let first = UUID(), second = UUID(), folder = root.appendingPathComponent("source/Generated Trash Display", isDirectory: true)
        let entries: [OwnedTrashItemPresentation] = [
            .init(id: 0, originalURL: folder.appendingPathComponent("Generated.txt"), isDirectory: false,
                recordedByteCount: 46, stateTitle: "Moved to Trash", isRetained: true),
            .init(id: 1, originalURL: folder.appendingPathComponent("Generated Folder"), isDirectory: true,
                recordedByteCount: nil, stateTitle: "Moved to Trash", isRetained: true)
        ]
        let ready = OwnedTrashGroupPresentation(id: first, createdAt: Date(timeIntervalSince1970: 1_793_800_000),
            entries: entries, canRestore: true, canRestoreSelected: true, canCheckRestore: false,
            canDelete: true, needsReview: false, explanation: "Restore returns items to their original folders.")
        let review = OwnedTrashGroupPresentation(id: second, createdAt: Date(timeIntervalSince1970: 1_793_799_000),
            entries: entries.map { .init(id: $0.id, originalURL: $0.originalURL, isDirectory: $0.isDirectory,
                recordedByteCount: $0.recordedByteCount, stateTitle: "Needs review", isRetained: false) },
            canRestore: false, canRestoreSelected: false, canCheckRestore: true, canDelete: false,
            needsReview: true, explanation: "Check the location of one previously selected item.")
        var restored: [UUID] = [], removed: [UUID] = [], checked: [UUID] = [], clips: [[String: Any]] = []
        var individual: [(UUID, Int)] = []
        tool.onRestore = { group, item in
            if let item { individual.append((group, item)) } else { restored.append(group) }
        }
        tool.onDelete = { removed.append($0) }; tool.onCheckRestore = { checked.append($0) }
        tool.update([ready, review], message: "Generated recorded metadata only.", hasMore: true, busy: false)
        tool.present(relativeTo: parent)
        guard let window = tool.window, let content = window.contentView else { throw UIVerification.Failure(message: "Missing generated Trash window") }
        window.title = "Traverse Trash · generated review"
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(180))
        let views = descendants(content)
        guard let groups = views.compactMap({ $0 as? NSTableView }).first(where: { $0.headerView == nil }),
              let items = views.compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityLabel() == "Items in the selected Trash group" }),
              let restore = button("owned-trash-restore-group", in: content),
              let remove = button("owned-trash-delete-group", in: content),
              let restoreOne = button("owned-trash-restore-item", in: content) else {
            throw UIVerification.Failure(message: "Missing generated Trash controls")
        }
        try UIVerification.require(tool.selectedGroupID == first && restore.isEnabled && remove.isEnabled,
            "Initial Trash group did not expose its actual actions")
        try UIVerification.require(TrashIndicatorPreferences().metric == .items
            && Set(TrashIndicator.images.compactMap(\.tiffRepresentation)).count == 4,
            "Trash lost its default count or distinct fullness levels")
        if TrashIndicator.isAvailable {
            let homeFirst = OwnedTrashWindow(settings: settings, startsAtHome: true)
            try UIVerification.require(homeFirst.isShowingHome, "Opening the Home Trash first selected recorded results")
            homeFirst.close()
            guard let sections = views.compactMap({ $0 as? NSSegmentedControl }).first(where: {
                $0.accessibilityIdentifier() == "trash-content-source"
            }), let action = sections.action else { throw UIVerification.Failure(message: "Missing Trash content switch") }
            var homeSelections: [Bool] = []
            tool.onHomeSectionChanged = { showing in
                homeSelections.append(showing)
                if showing {
                    let old = Date(timeIntervalSince1970: 1_793_800_000)
                    let older = NativeTrashContents.Item(name: "Generated older item", kind: .file, byteCount: 32,
                        modifiedAt: old, addedAt: old)
                    let recent = NativeTrashContents.Item(name: "Generated recently moved item", kind: .directory, byteCount: nil,
                        modifiedAt: old, addedAt: old.addingTimeInterval(86_400))
                    tool.showHomeContents(.init(items: [older, recent], isComplete: true), message: "2 items")
                } else { tool.showHomeContents(nil, message: "") }
            }
            sections.selectedSegment = 1
            NSApp.sendAction(action, to: sections.target, from: sections)
            try UIVerification.require(tool.isShowingHome && restore.isHiddenOrHasHiddenAncestor && remove.isHiddenOrHasHiddenAncestor,
                "Home Trash exposed a recorded mutation control")
            var explicitRefreshes = 0
            tool.onRefresh = { explicitRefreshes += 1 }
            guard let filter = descendants(content).compactMap({ $0 as? NSSearchField }).first(where: {
                $0.accessibilityIdentifier() == "home-trash-filter"
            }), let filterAction = filter.action, !filter.isHiddenOrHasHiddenAncestor else {
                throw UIVerification.Failure(message: "Missing Home Trash filter")
            }
            func filteredRows() -> Int? {
                descendants(content).compactMap { $0 as? NSTableView }.first {
                    !$0.isHiddenOrHasHiddenAncestor && $0.tableColumns.count == 5
                }?.numberOfRows
            }
            for (text, count) in [("RECENTLY", 1), ("no matching name", 0), ("", 2)] {
                filter.stringValue = text
                NSApp.sendAction(filterAction, to: filter.target, from: filter)
                try await Task.sleep(for: .milliseconds(120))
                try UIVerification.require(filteredRows() == count && explicitRefreshes == 0,
                    "Home Trash name filtering did not narrow and restore the existing rows locally")
            }
            let refresh = views.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Refresh Home Trash" }
            refresh?.performClick(nil)
            try UIVerification.require(explicitRefreshes == 1, "Home Trash's Refresh did not ask the owner for new observations")
            var homeActivations = 0
            tool.onHomeActivated = { homeActivations += 1 }
            let activation = Notification(name: NSWindow.didBecomeKeyNotification, object: window)
            tool.windowDidBecomeKey(activation)
            tool.beginHomeRefresh()
            refresh?.performClick(nil)
            try UIVerification.require(homeActivations == 1 && refresh?.isEnabled == false && explicitRefreshes == 1,
                "The Home Trash activation lost its refresh owner or dispatched duplicate work")
            tool.deferHomeRefresh()
            try UIVerification.require(refresh?.isEnabled == true, "A deferred observation blocked explicit Home Trash Refresh")
            restore.performClick(nil); restoreOne.performClick(nil); remove.performClick(nil)
            try UIVerification.require(restored.isEmpty && removed.isEmpty && individual.isEmpty,
                "A Home Trash row borrowed recorded mutation authority")
            if CGPreflightScreenCaptureAccess() {
                try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/home-trash.png"))
            }
            sections.selectedSegment = 0
            NSApp.sendAction(action, to: sections.target, from: sections)
            tool.windowDidBecomeKey(activation)
            tool.onHomeSectionChanged = nil
            try UIVerification.require(homeSelections == [true, false] && homeActivations == 1
                && tool.selectedGroupID == first && !tool.isShowingHome && filter.isHiddenOrHasHiddenAncestor,
                "Returning from Home Trash lost the recorded group")
        }
        restore.performClick(nil); remove.performClick(nil)
        try UIVerification.require(restored == [first] && removed == [first], "Whole-group actions lost their exact IDs")
        try UIVerification.require(!restoreOne.isEnabled, "No selection enabled individual Trash Restore")
        items.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        try UIVerification.require(restoreOne.isEnabled, "An eligible selection omitted individual Trash Restore")
        restoreOne.performClick(nil)
        try UIVerification.require(individual.count == 1 && individual.first?.0 == first && individual.first?.1 == entries[1].id,
            "Individual Trash Restore substituted the selected item or group")
        let consent = OwnedTrashDeletionReview.make(originalURLs: entries.map(\.originalURL))
        var consentResponse: NSApplication.ModalResponse?
        consent.beginSheetModal(for: window) { consentResponse = $0 }
        try await Task.sleep(for: .milliseconds(100))
        guard let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: consent.window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else {
            throw UIVerification.Failure(message: "Missing generated Return event")
        }
        let handled = consent.window.performKeyEquivalent(with: enter)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while consentResponse == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if consent.window.sheetParent === window { window.endSheet(consent.window, returnCode: .alertSecondButtonReturn) }
        try UIVerification.require(handled && consentResponse == .alertSecondButtonReturn,
            "Return selected permanent deletion instead of Cancel")
        if recording, CGPreflightScreenCaptureAccess() {
            let movie = try await NativeMotionRecorder.record(window: window, root: root,
                label: "owned-trash-group-selection", sampling: .diagnostic(for: window)) {
                groups.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            }
            clips.append(DevelopmentMotionVerification.clip("owned-trash-group-selection", report: movie, field: nil, window: window))
        } else { groups.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false) }
        try UIVerification.require(tool.selectedGroupID == second && !restore.isEnabled && !remove.isEnabled,
            "Review-only Trash group enabled a mutation")
        guard let check = button("owned-trash-check-restore", in: content), check.isEnabled else {
            throw UIVerification.Failure(message: "Unconfirmed Trash restore omitted its location check")
        }
        check.performClick(nil)
        try UIVerification.require(checked == [second], "Restore outcome check substituted the recorded group")
        restore.performClick(nil); remove.performClick(nil)
        try UIVerification.require(restored == [first] && removed == [first], "Disabled Trash action dispatched")
        groups.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tool.setBusy(true, message: "Generated worker is still finishing.", locksSelection: true)
        try UIVerification.require(!restore.isEnabled && !restoreOne.isEnabled && !remove.isEnabled && !groups.isEnabled && !items.isEnabled
            && groups.delegate?.tableView?(groups, shouldSelectRow: 1) == false,
            "Busy Trash group exposed a second mutation or different visible group")
        tool.update([review, ready], message: "Generated refresh preserves selection.", hasMore: false, busy: false)
        try UIVerification.require(tool.selectedGroupID == first && restore.isEnabled,
            "Trash metadata refresh substituted a different group")
        try await Task.sleep(for: .milliseconds(320))
        if CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/owned-trash-normal.png"))
        }
        if recording, CGPreflightScreenCaptureAccess() {
            let movie = try await NativeMotionRecorder.record(window: window, root: root,
                label: "owned-trash-interface-size", sampling: .diagnostic(for: window)) {
                settings.interfaceSize = .init(150); settings.appearance = .light
            }
            clips.append(DevelopmentMotionVerification.clip("owned-trash-interface-size", report: movie, field: nil, window: window))
        } else { settings.interfaceSize = .init(150); settings.appearance = .light }
        try await Task.sleep(for: .milliseconds(350))
        window.contentView?.layoutSubtreeIfNeeded()
        try UIVerification.require(window.styleMask.contains(.resizable) && window.isOpaque
            && tool.selectedGroupID == first && restore.isEnabled,
            "Enlarged Trash layout lost its state or native window behavior")
        let itemTables = descendants(window.contentView!).compactMap { $0 as? NSTableView }.filter {
            $0.accessibilityLabel() == "Items in the selected Trash group"
        }
        guard itemTables.count == 1, let table = itemTables.first,
              let name = table.tableColumn(withIdentifier: .init("name")),
              let state = table.tableColumn(withIdentifier: .init("status")),
              let viewport = table.enclosingScrollView?.contentView else {
            throw UIVerification.Failure(message: "Missing enlarged Trash column layout")
        }
        try UIVerification.require(name.width >= 180 * InterfaceMetrics.scale - 1
            && state.width >= 140 * InterfaceMetrics.scale - 1
            && table.rect(ofColumn: table.column(withIdentifier: state.identifier)).maxX <= viewport.bounds.maxX + 1,
            "Enlarged Trash hid its essential Name/Status columns")
        if CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/owned-trash-large.png"))
        }
        tool.update([], message: "Generated unavailable history.", hasMore: false, busy: false,
            emptyTitle: "Recorded items unavailable", offersHistoryReview: true)
        try UIVerification.require(tool.selectedGroupID == nil && !restore.isEnabled && !remove.isEnabled,
            "Unavailable Trash history retained action authority")
        let frame = window.frame
        tool.close(); try UIVerification.require(!tool.isOpen && tool.selectedGroupID == nil, "Trash close retained selection")
        tool.update([ready], message: "Generated reopen.", hasMore: false, busy: false)
        tool.present(relativeTo: parent)
        try UIVerification.require(window.frame == frame && tool.selectedGroupID == first,
            "Reopening an existing Trash window reset its user frame")
        return clips
    }
    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    private static func button(_ id: String, in content: NSView) -> NSButton? {
        descendants(content).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == id }
    }
}
#endif
