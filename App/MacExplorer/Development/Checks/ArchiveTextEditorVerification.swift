#if DEBUG
import AppKit
import CryptoKit
import CoreServices
import ExplorerCore
import FileOperations
import LocalStorage

/// One complete ordinary editor flow within the existing generated preferences
/// check. It uses the real browser/ZIP reader/producer/journal and no new target.
@MainActor enum ArchiveTextEditorVerification {
    struct Failure: Error { let stage: String }
    static func need(_ value: Bool, _ stage: String) throws { if !value { throw Failure(stage: stage) } }
    static func wait(_ stage: String, seconds: Double = 10, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !ready() { try need(.now < deadline, stage); try await Task.sleep(for: .milliseconds(10)) }
    }
    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
    private struct ColdTAR: Codable, Sendable {
        let gzip: Bool
        var bzip2: Bool? = nil
        var xz: Bool? = nil
        let creation, firstSave: UUID
        let createdDigest, savedDigest, firstInputDigest, secondInputDigest: Data
        var inputMarks: [ArchiveCreationMarkState]? = nil
    }
    private static func hash(_ url: URL) async throws -> Data {
        try await Task.detached { Data(SHA256.hash(data: try Data(contentsOf: url))) }.value
    }
    private static func marks(_ urls: [URL]) async throws -> [ArchiveCreationMarkState] {
        try await Task.detached { try urls.map(ArchiveCreationMarkState.observe) }.value
    }
    static func coldTAR(root: URL) async throws -> [String] {
        let gzip = ProcessInfo.processInfo.arguments.contains("--gzip-tar-editor")
        let bzip2 = ProcessInfo.processInfo.arguments.contains("--bzip2-tar-editor")
        let xz = ProcessInfo.processInfo.arguments.contains("--xz-tar-editor")
        let marked = ProcessInfo.processInfo.arguments.contains("--marked-archive-editor")
        let packet = try await Task.detached {
            try JSONDecoder().decode(ColdTAR.self, from: Data(contentsOf: root.appendingPathComponent("evidence/tar-editor-cold-pending.json")))
        }.value
        try need(packet.gzip == gzip && (packet.bzip2 ?? false) == bzip2 && (packet.xz ?? false) == xz
            && (packet.inputMarks != nil) == marked
            && [gzip, bzip2, xz].filter { $0 }.count <= 1 && packet.creation != packet.firstSave, "tar-cold-exact-profile")
        let parent = root.appendingPathComponent("source/Generated Documents")
        let source = parent.appendingPathComponent("Editor Archive." + (xz ? "txz" : bzip2 ? "tbz" : gzip ? "tar.gz" : "tar"))
        let engine = ApplicationOperationCoordinator.shared.engine(at: root.appendingPathComponent("state/history"))
        try await ApplicationOperationCoordinator.shared.prepareOperationState(for: engine)
        try need(try await hash(source) == packet.savedDigest, "tar-cold-current-bytes")
        if marked { try need(try await marks([source]).allSatisfy(\.publiclyMarked), "tar-cold-current-protection") }
        let history = try await engine.inspectExistingHistory()
        try need(history.records.contains { $0.id == packet.firstSave && $0.canUndo }, "tar-cold-first-save-missing-undo")
        let restored = await engine.undo(recordID: packet.firstSave)
        let restoredDigest = try await hash(source)
        try need(restored.result.disposition == .succeeded && restoredDigest == packet.createdDigest,
            "tar-cold-first-save-undo")
        if marked { try need(try await marks([source]).allSatisfy(\.publiclyMarked), "tar-cold-restored-protection") }
        let removed = await engine.undo(recordID: packet.creation)
        let exists = await Task.detached { FileManager().fileExists(atPath: source.path) }.value
        try need(removed.result.disposition == .succeeded && !exists, "tar-cold-create-undo")
        let inputs = [parent.appendingPathComponent("Generated.json"), parent.appendingPathComponent("Other.json")]
        let firstDigest = try await hash(inputs[0])
        let secondDigest = try await hash(inputs[1])
        try need(firstDigest == packet.firstInputDigest && secondDigest == packet.secondInputDigest, "tar-cold-original-inputs")
        if let originalMarks = packet.inputMarks {
            try need(try await marks(inputs) == originalMarks, "tar-cold-original-input-protection")
        }
        return ["A separate native app process Undoes the first text Save to exact earlier archive bytes, then Undoes archive creation with its generated inputs intact"]
    }
    private static func sheetButton(_ title: String, in window: NSWindow?) -> NSButton? {
        window?.attachedSheet?.contentView.flatMap { views($0).compactMap { $0 as? NSButton }.first { $0.title == title } }
    }
    private static func confirm(_ title: String, in window: NSWindow?) async throws {
        try await wait("archive-editor-sheet-" + title) { sheetButton(title, in: window) != nil }
        sheetButton(title, in: window)?.performClick(nil)
    }
    private static func close(_ doc: ArchiveTextDocumentController) async throws {
        doc.requestClose()
        if doc.isDirty || doc.needsReview {
            try await confirm(doc.needsReview ? "Close and Discard Visible Text" : "Don’t Save", in: doc.window.window)
        }
        try await wait("archive-editor-close-drain") { doc.isClosed }
    }
    private static func edit(_ text: String, in doc: ArchiveTextDocumentController) {
        doc.show()
        let view = doc.window.surface.textView
        view.insertText(text, replacementRange: .init(location: 0, length: view.string.utf16.count))
        view.breakUndoCoalescing()
    }
    private static func undoInVisibleTAR(_ browser: BrowserViewController, record: UUID, source: URL, member: String,
                                         before: Int, after: Int) async throws {
        guard let window = browser.view.window, let archive = browser.currentArchive, archive.source == source else {
            throw Failure(stage: "tar-editor-undo-browser")
        }
        let originalTab = browser.activeID
        func shownSize() -> UInt64? {
            guard browser.currentArchive === archive, archive.hasRenderedCurrentRowsForVerification else { return nil }
            return archive.tarModelForVerification?.items.first { $0.path == member }?.logicalBytes
        }
        window.makeKeyAndOrderFront(nil)
        browser.focusBrowserContent()
        browser.inspectOperationRecovery()
        try await wait("tar-editor-undo-newer-member-visible") {
            window.isKeyWindow && shownSize() == UInt64(before)
                && browser.recoveryRecords.first?.id == record && browser.canUndoFileOperation
        }
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = menu.item(withTitle: "Undo File Operation"), let action = item.action,
              browser.validateMenuItem(item), NSApp.sendAction(action, to: browser, from: item) else {
            throw Failure(stage: "tar-editor-undo-menu-command")
        }
        try await wait("tar-editor-undo-refreshes-existing-tab") {
            browser.operationTask == nil && browser.lastRecoveryRecordID == record
                && browser.lastOperationResult?.disposition == .succeeded
                && browser.activeID == originalTab && shownSize() == UInt64(after)
        }
    }

    static func prepareTARIfNeeded(_ source: URL, browser: BrowserViewController) async throws {
        guard TARBrowserModel.isCompressed(source) else { return }
        try await wait("tar-editor-preparation-page") {
            browser.currentArchive?.source == source && (browser.currentArchive?.hasRenderedCurrentRowsForVerification == true
                || browser.currentArchive?.tarModelForVerification?.canPrepareCompressed == true)
        }
        if CompressedArchiveOpenFeature.available {
            try need(browser.currentArchive?.tarModelForVerification?.canPrepareCompressed != true,
                "deliberate-compressed-open-still-required-prepare")
        } else if browser.currentArchive?.tarModelForVerification?.canPrepareCompressed == true {
            browser.currentArchive?.tarModelForVerification?.prepareCompressed()
        }
        try await wait("tar-editor-prepared-page") { browser.currentArchive?.hasRenderedCurrentRowsForVerification == true }
    }
    private static func acceptedNativeClose(_ settings: BrowserSettings, root: URL) async throws {
        let native = NativeTextEditorWindow(displayName: "Generated accepted close", installChrome: {
            ToolWindowChrome.install(in: $0, settings: settings)
        })
        var acknowledgements = 0
        defer { if acknowledgements == 0 { native.finishClose() } }
        native.didClose = { acknowledgements += 1 }
        // Exercise a drained feature's synchronous close inside AppKit's user
        // close callback, rather than only calling the document owner directly.
        native.shouldClose = { [weak native] in native?.finishClose(); return false }
        native.showWindow(nil); native.window?.makeKeyAndOrderFront(nil)
        native.window?.performClose(nil)
        try need(acknowledgements == 1 && native.window?.isVisible == false,
            "accepted-close-inside-perform-close-must-acknowledge-once")
        let originalMotion = settings.motion
        defer { settings.motion = originalMotion }
        let systemReduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var timings: [[String: Any]] = []
        func expose(_ held: NativeTextEditorWindow) async throws {
            held.showWindow(nil); held.window?.makeKeyAndOrderFront(nil)
            try await wait("accepted-close-foreground-presentation") {
                held.window.map { $0.isKeyWindow && $0.isVisible && $0.isOnActiveSpace
                    && $0.occlusionState.contains(.visible) } == true
            }
        }
        for mode in BrowserMotionMode.allCases {
            settings.motion = .init(mode: mode)
            let held = NativeTextEditorWindow(displayName: "Generated close · " + mode.rawValue,
                installChrome: { ToolWindowChrome.install(in: $0, settings: settings) })
            guard let window = held.window else { throw Failure(stage: "accepted-close-missing-window") }
            var closed = 0, ownerRequests = 0, textAtClose = false
            defer { if closed == 0 { held.finishClose() }; held.surface.clearPrivatePresentation() }
            held.surface.textView.string = "Generated retained close text"
            held.surface.textView.isEditable = true
            held.retainPresentationDuringClose = true
            held.didClose = { [weak held] in closed += 1; textAtClose = held?.surface.textView.string == "Generated retained close text" }
            held.shouldClose = { ownerRequests += 1; return false }
            try await expose(held)
            let began = ContinuousClock.now
            let preparation = Task { await held.prepareAcceptedClose() }
            if mode != .off && !systemReduced {
                try await wait("accepted-close-live-gate") { ToolWindowCloseMotion.isClosing(window) }
                try need(!held.surface.textView.isEditable && window.ignoresMouseEvents && closed == 0,
                    "accepted-close-must-hold-input-and-native-lifetime")
                window.performClose(nil)
                try need(closed == 0 && ownerRequests == 0, "accepted-fade-reentrant-close-bypassed-owner")
            }
            try need(await preparation.value, "accepted-close-fade-did-not-complete")
            let elapsed = began.duration(to: .now)
            try need(closed == 0 && window.isVisible && !held.surface.textView.isEditable
                && held.surface.textView.string == "Generated retained close text", "accepted-close-released-presentation-early")
            // AppKit may finish an animator early after occlusion or a
            // presentation change. Record wall time; ownership and actual
            // native acknowledgement above/below remain strict assertions.
            window.performClose(nil)
            try need(closed == 0 && ownerRequests == 0, "prepared-close-reentrant-close-bypassed-owner")
            held.finishClose()
            try need(closed == 1 && textAtClose && !window.isVisible
                && !ToolWindowCloseMotion.isClosing(window) && !window.ignoresMouseEvents && window.alphaValue == 1,
                "accepted-close-native-acknowledgement-or-registry-drain")
            timings.append(["mode": mode.rawValue, "elapsed": String(describing: elapsed), "nativeAcknowledgements": closed])
        }
        // A visual abort owns no document decision. It restores the very same
        // window and editability; a later close must be independently admitted.
        if !systemReduced {
            for reason in ["show", "task-cancel", "preference", "unrelated-effect"] {
                settings.motion = .init(mode: .full)
                let held = NativeTextEditorWindow(displayName: "Generated close · " + reason,
                    installChrome: { ToolWindowChrome.install(in: $0, settings: settings) })
                guard let window = held.window else { throw Failure(stage: "accepted-abort-missing-window") }
                defer { held.finishClose() }
                held.surface.textView.isEditable = false
                try await expose(held)
                var closed = 0; held.didClose = { closed += 1 }
                let preparation = Task { await held.prepareAcceptedClose() }
                try await wait("accepted-abort-live-gate") { ToolWindowCloseMotion.isClosing(window) }
                switch reason {
                case "show": window.makeKeyAndOrderFront(nil)
                case "task-cancel": preparation.cancel()
                case "unrelated-effect": settings.motion.charts.toggle()
                default: settings.motion.mode = .off
                }
                let completed = await preparation.value
                if reason == "preference" || reason == "unrelated-effect" {
                    try need(completed, "accepted-live-preference-change-lost-close")
                    held.cancelAcceptedClosePreparation()
                } else { try need(!completed, "accepted-visual-abort-reported-complete") }
                try need(closed == 0 && window.isVisible && window.alphaValue == 1 && !window.ignoresMouseEvents
                    && !held.surface.textView.isEditable && !ToolWindowCloseMotion.isClosing(window),
                    "accepted-visual-abort-did-not-restore-prior-presentation")
            }
        }
        settings.motion = .init(mode: .full, windowClosing: false)
        let quiet = NativeTextEditorWindow(displayName: "Generated closing preference off",
            installChrome: { ToolWindowChrome.install(in: $0, settings: settings) })
        defer { quiet.finishClose() }
        quiet.showWindow(nil)
        try need(await quiet.prepareAcceptedClose(), "disabled-close-effect-was-refused")
        try need(quiet.window.map { !ToolWindowCloseMotion.isClosing($0) } == true,
            "disabled-close-effect-started-a-fade")
        quiet.cancelAcceptedClosePreparation()
        let report: [String: Any] = ["passed": true, "systemReduceMotion": systemReduced, "timings": timings,
            "systemAccessibilitySettingsChanged": false, "fileOperations": 0, "minimumWallDurationPromised": false,
            "notExercised": systemReduced ? ["Visible animated/abort paths while system Reduce Motion is enabled"] : ["Changing system Reduce Motion"]]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("evidence/editor-close-motion.json"), options: .atomic)
    }
    private static func createFile(source: URL, browser: BrowserViewController,
                                   cold: RecoverableFileOperations, root: URL, tar: Bool = false) async throws -> String {
        let before = try await Task.detached { try Data(contentsOf: source) }.value
        browser.setFileSelection([source]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        browser.openSelection(nil)
        if tar { try await prepareTARIfNeeded(source, browser: browser) }
        try await wait("zip-new-file-current-page") { browser.currentArchive?.hasRenderedCurrentRowsForVerification == true }
        try need(browser.canCreateTextFile, "zip-new-file-command-enabled")
        browser.createTextFile(nil)
        try await wait("zip-new-file-cancel-review") { ApplicationArchiveCreation.shared.controller != nil }
        await ApplicationArchiveCreation.shared.closeAndDrain()
        let afterCancel = try await Task.detached { try Data(contentsOf: source) }.value
        try need(before == afterCancel, "zip-new-file-cancel-changed-archive")
        browser.createTextFile(nil)
        try await wait("zip-new-file-review") { ApplicationArchiveCreation.shared.controller != nil }
        guard let creation = ApplicationArchiveCreation.shared.controller,
              let archive = browser.currentArchive else { throw Failure(stage: "archive-new-file-review-missing") }
        creation.model.memberName = "Created.json"
        try await wait("zip-new-file-plan") { !creation.model.isPreparing && !creation.model.previewIsPendingForVerification }
        try need(creation.model.isMemberNewFile && creation.model.canCreate
            && creation.model.summary?.files == 3, "zip-new-file-plan: " + creation.model.notice)
        if !ProcessInfo.processInfo.arguments.contains("--offscreen"), CGPreflightScreenCaptureAccess(), let window = creation.window {
            try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/zip-create-file.png"))
        }
        creation.model.create()
        let editors = ApplicationLocalTextEditors.shared
        try await wait("zip-new-file-created-editor") {
            !creation.model.isRunning && creation.model.outcome?.result.disposition == .succeeded
                && editors.archiveDocumentForVerification(source: source, path: "Created.json") != nil
        }
        guard let doc = editors.archiveDocumentForVerification(source: source, path: "Created.json") else {
            throw Failure(stage: "zip-new-file-auto-editor-missing")
        }
        let rowReady: Bool
        if tar, let model = archive.tarModelForVerification {
            rowReady = model.items.contains { $0.name == "Created.json" && $0.logicalBytes == 0 } && model.selection.count == 1
        } else if let model = archive.zipModelForVerification {
            rowReady = model.visibleItems.contains { $0.name == "Created.json" && $0.logicalBytes == 0 } && model.selection.count == 1
        } else { rowReady = false }
        try need(doc.opened?.contents.text.isEmpty == true && rowReady, "archive-new-file-fresh-row-and-empty-text")
        edit("{\"created\":true}\n", in: doc); doc.window.saveButton.performClick(nil)
        try await wait("zip-new-file-editor-save") { !doc.isBusy && !doc.isDirty && doc.latestRecordID != nil }
        guard let saved = doc.latestRecordID else { throw Failure(stage: "zip-new-file-save-record") }
        try await close(doc)
        await browser.recoveryInspectionTask?.value
        let editUndo = await cold.undo(recordID: saved)
        try need(editUndo.result.disposition == .succeeded, "zip-new-file-editor-undo")
        creation.model.undo()
        try await wait("zip-new-file-create-undo") { !creation.model.isRunning && creation.model.undoOutcome != nil }
        let restored = try await Task.detached { try Data(contentsOf: source) }.value
        try need(creation.model.undoOutcome?.result.disposition == .succeeded && restored == before,
            "zip-new-file-original-exact-after-undo")
        await ApplicationArchiveCreation.shared.closeAndDrain()
        browser.navigate(to: .directory(source.deletingLastPathComponent()))
        try await wait("zip-new-file-return-browser") { !browser.isLoading && browser.rowsByURL[source] != nil }
        return "File → Create File inside the ordinary archive cancels without change, creates a fresh empty member, selects its live row and opens the native editor automatically; Save, cold Save Undo and creation Undo restore the exact original archive"
    }
    private static func extractFile(source: URL, member: URL, expected: Data,
                                    browser: BrowserViewController, root: URL) async throws -> String {
        let before = try await Task.detached { (try Data(contentsOf: source), try Data(contentsOf: member)) }.value
        browser.setFileSelection([source]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        browser.openSelection(nil)
        try await wait("zip-direct-extract-page") { browser.currentArchive?.hasRenderedCurrentRowsForVerification == true }
        guard let model = browser.currentArchive?.zipModelForVerification,
              let item = model.visibleItems.first(where: { $0.name == member.lastPathComponent }) else {
            throw Failure(stage: "zip-direct-extract-member")
        }
        model.selection = [item.id]
        model.reviewExtraction([item.id])
        try await wait("zip-direct-extract-review") { ApplicationArchiveExtraction.shared.controller != nil }
        guard let controller = ApplicationArchiveExtraction.shared.controller else { throw Failure(stage: "zip-direct-extract-review-missing") }
        let review = controller.model
        try await wait("zip-direct-extract-collision") { !review.isPreparing && review.notice.contains("already exists") }
        try need(review.isFileExtraction && review.name == member.lastPathComponent && !review.canExtract,
            "zip-direct-extract-occupied-name-refuses")
        review.name = "Extracted.json"
        do { try await wait("zip-direct-extract-plan") { review.canExtract } }
        catch { throw Failure(stage: "zip-direct-extract-plan: " + review.notice) }
        let destination = source.deletingLastPathComponent().appendingPathComponent("Extracted.json")
        try need(review.plan?.destination == destination && review.plan?.files == 1 && review.plan?.folders == 0,
            "zip-direct-extract-no-wrapper")
        if !ProcessInfo.processInfo.arguments.contains("--offscreen"), CGPreflightScreenCaptureAccess(), let window = controller.window {
            try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/zip-extract-file.png"))
        }
        review.extract()
        try await wait("zip-direct-extract-publication") { !review.isRunning && review.outcome != nil }
        try need(review.outcome?.result.disposition == .succeeded, "zip-direct-extract-result: " + review.notice)
        let received = try await Task.detached { try Data(contentsOf: destination) }.value
        try need(received == expected, "zip-direct-extract-exact-body")
        review.openFolder()
        try await wait("zip-direct-extract-reveal") { !browser.isLoading && browser.rowsByURL[destination] != nil }
        try need(browser.selectedURLs == [destination], "zip-direct-extract-reveal-selected-file")
        review.undo()
        try await wait("zip-direct-extract-undo") { !review.isRunning && review.undoOutcome != nil }
        let after = try await Task.detached {
            (try Data(contentsOf: source), try Data(contentsOf: member), FileManager().fileExists(atPath: destination.path))
        }.value
        try need(review.undoOutcome?.result.disposition == .succeeded && before.0 == after.0 && before.1 == after.1 && !after.2,
            "zip-direct-extract-undo-preserves-source-and-clash")
        await ApplicationArchiveExtraction.shared.closeAndDrain()
        return "One selected ZIP file uses the same Extract review, refuses its occupied sibling name, publishes exact bytes directly without a wrapper folder, reveals the selected output and Undoes only that verified file"
    }
    private static func interruptedRestore(source: URL, browser: BrowserViewController,
                                           engine: RecoverableFileOperations, root: URL,
                                           checkpoint: GeneratedZIPRetainedCheckpoint) async throws -> [String] {
        let before = try await Task.detached { try Data(contentsOf: source) }.value
        browser.setFileSelection([source]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        browser.openSelection(nil)
        try await wait("archive-editor-recovery-inline-open") {
            browser.currentArchive?.hasRenderedCurrentRowsForVerification == true
        }
        guard let archive = browser.currentArchive?.zipModelForVerification,
              archive.createFolderInZIP(updateOriginal: true) else {
            throw Failure(stage: "archive-editor-recovery-new-folder-command")
        }
        try await wait("archive-editor-recovery-review") { ApplicationArchiveCreation.shared.controller != nil }
        guard let creation = ApplicationArchiveCreation.shared.controller else {
            throw Failure(stage: "archive-editor-recovery-review-missing")
        }
        creation.model.memberName = "Generated Recovery Folder"
        try await wait("archive-editor-recovery-preparation") {
            !creation.model.isPreparing && !creation.model.previewIsPendingForVerification
        }
        try need(creation.model.canCreate, "archive-editor-recovery-plan: " + creation.model.notice)
        try need(checkpoint.armNextUpdate(), "archive-editor-recovery-checkpoint-already-armed")
        creation.model.create()
        try await wait("archive-editor-recovery-checkpoint") {
            creation.model.outcome != nil && !creation.model.isRunning && browser.operationTask == nil
        }
        guard let outcome = creation.model.outcome, let id = outcome.recordID else {
            throw Failure(stage: "archive-editor-recovery-record-missing")
        }
        let originalAbsent = await Task.detached { !FileManager.default.fileExists(atPath: source.path) }.value
        let record = try await engine.recoveryRecords().records.first { $0.id == id }
        try need(checkpoint.hasStopped && originalAbsent
            && outcome.result.disposition != .succeeded && record?.canRestoreOriginalZIP == true
            && record?.canRecover == false, "archive-editor-recovery-safe-first-step")
        creation.model.viewResults()
        try await wait("archive-editor-recovery-selection") {
            browser.recoveryWindow?.selectedRecordID == id && browser.operationCoordinator.inspectionCount == 0
        }
        guard let recovery = browser.recoveryWindow, let window = recovery.window,
              let button = window.contentView.flatMap({ views($0).compactMap { $0 as? NSButton }
                  .first { $0.title == "Restore Original ZIP" && !$0.isHidden && $0.isEnabled } }) else {
            throw Failure(stage: "archive-editor-recovery-restore-button")
        }
        if !ProcessInfo.processInfo.arguments.contains("--offscreen"), CGPreflightScreenCaptureAccess() {
            try await GlassVerification.captureOwnedWindow(window,
                to: root.appendingPathComponent("evidence/editor-zip-restore.png"))
        }
        button.performClick(nil)
        try await confirm("Cancel", in: window)
        try await wait("archive-editor-recovery-cancel-sheet") { window.attachedSheet == nil }
        let stillAbsent = await Task.detached { !FileManager.default.fileExists(atPath: source.path) }.value
        try need(stillAbsent && browser.operationTask == nil, "archive-editor-recovery-cancel-keeps-original-retained")
        button.performClick(nil)
        try await confirm("Restore Original ZIP", in: window)
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let present = await Task.detached { FileManager.default.fileExists(atPath: source.path) }.value
            if present && browser.operationTask == nil && window.attachedSheet == nil
                && ApplicationFileActivity.gate.activeCount == 0 { break }
            try need(.now < deadline, "archive-editor-recovery-restore-drain")
            try await Task.sleep(for: .milliseconds(10))
        }
        let restored = try await Task.detached { try Data(contentsOf: source) }.value
        let final = try await engine.recoveryRecords().records.first { $0.id == id }
        try need(restored == before && final?.state == "undone"
            && final?.canRestoreOriginalZIP == false, "archive-editor-recovery-restores-exact-original")
        recovery.close()
        await ApplicationArchiveCreation.shared.closeAndDrain()
        browser.navigate(to: .directory(source.deletingLastPathComponent()))
        try await wait("archive-editor-recovery-return-listing") {
            !browser.isLoading && browser.rowsByURL[source] != nil
        }
        return ["The selected native ZIP update stops after its durably qualified original move; the real Restore Original ZIP confirmation cancels without mutation, then restores the exact original through the ordinary browser owner"]
    }
    static func check(root: URL, browser: BrowserViewController, sources: [URL],
                      zipRecoveryCheckpoint: GeneratedZIPRetainedCheckpoint?) async throws -> [String] {
        guard let engine = browser.recoverableFileOperations, sources.count == 2,
              sources.allSatisfy({ $0.path.hasPrefix(root.appendingPathComponent("source").path + "/") }),
              let parent = sources.first?.deletingLastPathComponent() else { throw Failure(stage: "archive-editor-generated-scope") }
        let tar = ProcessInfo.processInfo.arguments.contains("--tar-editor")
        let gzip = ProcessInfo.processInfo.arguments.contains("--gzip-tar-editor")
        let bzip2 = ProcessInfo.processInfo.arguments.contains("--bzip2-tar-editor")
        let xz = ProcessInfo.processInfo.arguments.contains("--xz-tar-editor")
        let marked = tar && ProcessInfo.processInfo.arguments.contains("--marked-archive-editor")
        let format = xz ? "TAR.xz" : bzip2 ? "TAR.bz2" : gzip ? "TAR.gz" : tar ? "TAR" : "ZIP"
        let suffix = xz ? "txz" : bzip2 ? "tbz" : gzip ? "tar.gz" : tar ? "tar" : "zip"
        if gzip || bzip2 || xz { ApplicationCompressedArchives.shared.cacheDirectoryForVerification = root.appendingPathComponent("cache") }
        let settings = browser.settings, previous = browser.settings.editorPreferences
        let previousMotion = settings.motion
        defer { settings.updateEditorPreferences(previous); settings.motion = previousMotion }
        settings.motion = .init(mode: .full, windowClosing: true)
        try await acceptedNativeClose(settings, root: root)
        var document: ArchiveTextDocumentController?
        do {
            let coordinator = ApplicationOperationCoordinator.shared
            try await coordinator.prepareOperationState(for: engine)
            if marked {
                try await Task.detached {
                    for url in sources {
                        var values = URLResourceValues()
                        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated archive input",
                            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                            kLSQuarantineTimeStampKey as String: Date()]
                        var target = URL(fileURLWithPath: url.path); try target.setResourceValues(values)
                    }
                }.value
            }
            let inputMarks = marked ? try await marks(sources) : nil
            if let inputMarks { try need(inputMarks.allSatisfy(\.publiclyMarked), "tar-editor-marked-inputs") }
            let observed = try await engine.observeSelection(sources)
            let plan: ArchiveCreationPlan
            if tar { plan = try await engine.prepareTARCreation(sources: sources, parent: parent,
                name: "Editor Archive." + suffix, compression: xz ? .xz : bzip2 ? .bzip2Balanced : gzip ? .gzipBalanced : .none,
                observing: observed) }
            else { plan = try await engine.prepareZIPCreation(sources: sources, parent: parent, name: "Editor Archive.zip", observing: observed) }
            let created = await engine.performArchiveCreation(plan)
            try need(created.result.disposition == .succeeded,
                "archive-editor-generated-create: \(created.result.disposition), \(created.result.items.map(\.status))")
            let source = parent.appendingPathComponent("Editor Archive." + suffix)
            if marked { try need(try await marks([source]).allSatisfy(\.publiclyMarked), "tar-editor-created-protection") }
            let originalBytes = try await Task.detached { try Data(contentsOf: source) }.value
            var native = previous; try native.setTarget(.traverse, forExtension: "json")
            settings.updateEditorPreferences(native)
            browser.navigate(to: .directory(parent))
            try await wait("archive-editor-generated-zip-listing") { browser.rowsByURL[source] != nil && !browser.isLoading }
            browser.setFileSelection([source]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            browser.openSelection(nil)
            if tar { try await prepareTARIfNeeded(source, browser: browser) }
            try await wait("archive-editor-inline-page") { browser.currentArchive?.hasRenderedCurrentRowsForVerification == true }
            let itemPath: String
            if tar {
                guard let model = browser.currentArchive?.tarModelForVerification,
                      let item = model.items.first(where: { $0.name == sources[0].lastPathComponent }) else {
                    throw Failure(stage: "archive-editor-real-tar-row-missing")
                }
                model.selection = [item.id]; itemPath = item.path
                try need(model.canEditSelectedText, "archive-editor-tar-row-command-not-admitted")
                model.openSelection()
            } else {
                guard let model = browser.currentArchive?.zipModelForVerification,
                      let item = model.visibleItems.first(where: { $0.name == sources[0].lastPathComponent }) else {
                    throw Failure(stage: "archive-editor-real-zip-row-missing")
                }
                model.selection = [item.id]; itemPath = item.path
                try need(model.canEditSelectedText, "archive-editor-zip-row-command-not-admitted")
                model.openSelection([item.id])
            }
            let editors = ApplicationLocalTextEditors.shared
            try await wait("archive-editor-open-owner") { editors.archiveDocumentForVerification(source: source, path: itemPath) != nil }
            guard let doc = editors.archiveDocumentForVerification(source: source, path: itemPath) else { throw Failure(stage: "archive-editor-native-window-missing") }
            document = doc
            if xz {
                try need(doc.opened?.allowsOriginalUpdate == true && !doc.window.saveAsButton.isHidden
                    && doc.window.saveAsButton.title == "Save TAR.xz Copy…"
                    && browser.currentArchive?.isReadOnly == false, "tar-xz-original-and-copy-controls")
            }
            let originalText = try unwrap(doc.opened?.contents.text, "archive-editor-opened-text")
            let first = "{\"generated\":\"first archive edit\"}\n", second = "{\"generated\":\"second archive edit\"}\n"
            let firstEncoded = first.replacingOccurrences(of: "\n", with: "\r\n")
            let secondEncoded = second.replacingOccurrences(of: "\n", with: "\r\n")
            let bom = doc.opened?.contents.format.bom == true ? Data([0xef, 0xbb, 0xbf]) : Data()
            edit(first, in: doc)
            try await wait("archive-editor-unsaved-status") { doc.isDirty && doc.window.navigationStatus == "Edited · " + format }
            doc.window.surface.textView.undoManager?.undo()
            try await wait("archive-editor-undo-clears-unsaved-status") {
                !doc.isDirty && doc.window.navigationStatus == "Ready · " + format
                    && doc.window.surface.textView.string == originalText
            }
            edit(first, in: doc)
            doc.window.surface.chooseLineEnding(.crlf)
            doc.window.saveButton.performClick(nil)
            try await wait("archive-editor-first-save") { !doc.isBusy && !doc.isDirty && doc.latestRecordID != nil }
            try need(doc.opened?.contents.text == first && doc.opened?.contents.encoded == bom + Data(firstEncoded.utf8)
                && !doc.needsReview, "archive-editor-first-save-not-rebound")
            let firstRecord = try unwrap(doc.latestRecordID, "archive-editor-first-record")
            let firstBytes = try await Task.detached { try Data(contentsOf: source) }.value
            if marked { try need(try await marks([source]).allSatisfy(\.publiclyMarked), "tar-editor-first-save-protection") }
            edit(second, in: doc); doc.window.saveButton.performClick(nil)
            try await wait("archive-editor-second-save") { !doc.isBusy && !doc.isDirty && doc.opened?.contents.text == second }
            try need(doc.opened?.contents.encoded == bom + Data(secondEncoded.utf8), "archive-editor-next-save-line-endings")
            guard let secondRecord = doc.latestRecordID else { throw Failure(stage: "archive-editor-second-record-missing") }
            // The visible editor retains its newer binding across the inverse.
            // Its next Save must still refuse a changed archive.
            let nativeZIPUpdate = ProcessInfo.processInfo.arguments.contains("--native-original-update")
            let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("state/history"),
                protecting: [root.appendingPathComponent("state")],
                authoredZIPMetadataPolicy: nativeZIPUpdate ? .nativeCreate : .exactSource,
                authoredZIPOriginalUpdateNativePolicy: nativeZIPUpdate ? .qualifiedNativeStage : .held,
                authoredTAROriginalUpdatePolicy: tar ? .developmentNativeStage : .held,
                authoredTARGzipOriginalUpdatePolicy: gzip ? .developmentNativeStage : .held,
                authoredTARBzip2OriginalUpdatePolicy: bzip2 ? .developmentNativeStage : .held,
                authoredTARXZOriginalUpdatePolicy: xz ? .developmentNativeStage : .held)
            await browser.recoveryInspectionTask?.value
            if xz {
                try await undoInVisibleTAR(browser, record: secondRecord, source: source, member: itemPath,
                    before: bom.count + secondEncoded.utf8.count, after: bom.count + firstEncoded.utf8.count)
            } else {
                let restored = await cold.undo(recordID: secondRecord)
                try need(restored.result.disposition == .succeeded,
                    "archive-editor-cold-undo: \(restored.result.disposition), \(restored.result.items.map(\.status))")
            }
            let afterUndo = try await Task.detached { try Data(contentsOf: source) }.value
            try need(afterUndo == firstBytes, "archive-editor-save-undo-bytes-changed")
            doc.show()
            let refused = "{\"generated\":\"keep this unsaved draft\"}\n"
            edit(refused, in: doc); doc.window.saveButton.performClick(nil)
            try await wait("archive-editor-conflict-drain") { !doc.isBusy }
            let afterRefusal = try await Task.detached { try Data(contentsOf: source) }.value
            try need(doc.isDirty && doc.window.surface.textView.string == refused && afterRefusal == firstBytes
                && doc.latestRecordID == secondRecord, "archive-editor-changed-zip-was-not-preserved")
            doc.reload(); try await confirm("Reload", in: doc.window.window)
            try await wait("archive-editor-reload") { !doc.isBusy && !doc.isDirty && doc.window.surface.textView.string == first }
            doc.show(); doc.window.saveAsButton.performClick(nil)
            try await wait("archive-copy-format-sheet") { doc.window.window?.attachedSheet != nil }
            let copyPrompt = doc.window.window?.attachedSheet?.contentView.map(views) ?? []
            try need(copyPrompt.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Save an edited " + format + " copy" },
                "archive-copy-prompt-shows-wrong-format")
            try await confirm("Save Copy", in: doc.window.window)
            let copy = parent.appendingPathComponent("Editor Archive-edited." + suffix)
            try await wait("archive-editor-copy-follow") { !doc.isBusy && !doc.isDirty && doc.opened?.archiveURL == copy }
            guard let copyRecord = doc.latestRecordID else { throw Failure(stage: "archive-editor-copy-record-missing") }
            let afterCopy = try await Task.detached { try Data(contentsOf: source) }.value
            try need(afterCopy == firstBytes && doc.opened?.contents.text == first, "archive-editor-copy-changed-original")
            if marked { try need(try await marks([source, copy]).allSatisfy(\.publiclyMarked), "tar-editor-copy-protection") }
            if CGPreflightScreenCaptureAccess(), !ProcessInfo.processInfo.arguments.contains("--offscreen"), let window = doc.window.window {
                try await GlassVerification.captureOwnedWindow(window, to: root.appendingPathComponent("evidence/editor-" + suffix + ".png"))
            }
            // Concurrent Close/Quit must join one native close, not reopen a
            // removed document after its preparation worker drains.
            try need(doc.window.window is ToolMotionWindow && settings.motion.allows(.windowClosing),
                "archive-editor-full-close-policy")
            let closeText = "{\"generated\":\"saved by the accepted Close\"}\n"
            let beforeCloseSave = try await Task.detached { try Data(contentsOf: copy) }.value
            edit(closeText, in: doc)
            try await wait("archive-editor-close-dirty-ready") { doc.isDirty && !doc.isBusy }
            doc.window.window?.performClose(nil)
            let cancelledQuit = Task { await doc.closeForTermination() }
            try await confirm("Cancel", in: doc.window.window)
            try need(!(await cancelledQuit.value) && !doc.isClosed && doc.window.surface.textView.string == closeText,
                "archive-editor-cancelled-close-lost-draft")
            let afterCancel = try await Task.detached { try Data(contentsOf: copy) }.value
            try need(afterCancel == beforeCloseSave, "archive-editor-close-cancel-wrote-file")
            doc.window.window?.performClose(nil)
            let firstQuit = Task { await doc.closeForTermination() }
            let secondQuit = Task { await doc.closeForTermination() }
            try await confirm("Save", in: doc.window.window)
            let firstClosed = await firstQuit.value, secondClosed = await secondQuit.value
            try need(firstClosed && secondClosed, "archive-editor-chosen-save-quit-did-not-join")
            try await wait("archive-editor-owner-release") { doc.isClosed && editors.documentCount == 0 }
            try need(doc.opened == nil, "archive-editor-closed-document-releases-selection")
            guard let closingSave = doc.latestRecordID, closingSave != copyRecord else {
                throw Failure(stage: "archive-editor-close-save-record-missing")
            }
            document = nil
            await browser.recoveryInspectionTask?.value
            let undoClosingSave = await cold.undo(recordID: closingSave)
            let afterClosingUndo = try await Task.detached { try Data(contentsOf: copy) }.value
            try need(undoClosingSave.result.disposition == .succeeded && afterClosingUndo == beforeCloseSave,
                "archive-editor-close-save-undo-not-exact")
            let removedCopy = await cold.undo(recordID: copyRecord)
            let copyExists = await Task.detached { FileManager().fileExists(atPath: copy.path) }.value
            let finalOriginal = try await Task.detached { try Data(contentsOf: source) }.value
            try need(removedCopy.result.disposition == .succeeded && !copyExists && finalOriginal == firstBytes
                && originalBytes != firstBytes, "archive-editor-copy-undo-not-exact")
            browser.navigate(to: .directory(parent))
            try await wait("archive-editor-return-local-listing") {
                browser.location.directoryURL == parent && !browser.isLoading && browser.rowsByURL[sources[0]] != nil
            }
            var checks = ["Ordinary \(format) row Open uses the common native editor. Save twice retains changed CRLF bytes, and archive Undo restores the exact prior archive.",
                "Changed \(format) Save refuses without touching the archive or draft; explicit Reload, archive Copy-follow, dirty Close Cancel, chosen Save/joined Quit and exact inverses complete through existing owners with Full closing motion enabled",
                "A drained feature's accepted close acknowledges native willClose exactly once inside performClose without a deferred fade or implicit AppKit animation"]
            if tar {
                checks.append("\(format) shares native editor preferences, Save/Reload, metadata-preserving copy, and independent v\(xz ? 21 : bzip2 ? 20 : gzip ? 19 : 18) original-update/cold Undo admission")
                checks.append(try await createFile(source: source, browser: browser, cold: cold, root: root, tar: true))
                checks += try await TARMemberVerification.check(source: source, browser: browser, cold: cold, root: root)
                if gzip || bzip2 || xz {
                    await ArchiveTabCatalogPool.shared.closeAndDrain()
                    await ApplicationArchiveExtraction.shared.closeAndDrain()
                    await ApplicationArchiveCreation.shared.closeAndDrain()
                    try need(await ApplicationCompressedArchives.shared.closeAndDrain(), "tar-editor-shutdown-prepared-copies")
                    withExtendedLifetime(doc) {}
                    checks.append("After the closed editor and archive reviews join, the ordinary shutdown owner retires every prepared compressed archive")
                }
                let packet = ColdTAR(gzip: gzip, bzip2: bzip2, xz: xz,
                    creation: try unwrap(created.recordID, "tar-cold-create-record"), firstSave: firstRecord,
                    createdDigest: Data(SHA256.hash(data: originalBytes)), savedDigest: Data(SHA256.hash(data: firstBytes)),
                    firstInputDigest: try await hash(sources[0]), secondInputDigest: try await hash(sources[1]), inputMarks: inputMarks)
                try await Task.detached {
                    try JSONEncoder().encode(packet).write(to: root.appendingPathComponent("evidence/tar-editor-cold-pending.json"), options: .withoutOverwriting)
                }.value
            } else if let zipRecoveryCheckpoint {
                checks += try await interruptedRestore(source: source, browser: browser, engine: engine, root: root,
                    checkpoint: zipRecoveryCheckpoint)
            } else {
                checks.append(try await createFile(source: source, browser: browser, cold: cold, root: root))
                checks.append(try await extractFile(source: source, member: sources[0],
                    expected: bom + Data(firstEncoded.utf8), browser: browser, root: root))
            }
            return checks
        } catch {
            if let document, !document.isClosed {
                document.stop()
                try? await wait("archive-editor-failure-worker-drain") { !document.isBusy }
                try? await close(document)
            }
            browser.recoveryWindow?.close()
            await ApplicationArchiveCreation.shared.closeAndDrain()
            await ApplicationArchiveExtraction.shared.closeAndDrain()
            throw error
        }
    }

    private static func unwrap<T>(_ value: T?, _ stage: String) throws -> T {
        guard let value else { throw Failure(stage: stage) }; return value
    }
}
#endif
