#if DEBUG && !TRAVERSE_NETWORK_QUALIFICATION
import AppKit
import Darwin
import Carbon
import ExplorerCore
@_spi(Qualification) import LocalStorage
@_spi(Qualification) import NetworkStorage
import FileOperations
import StorageAnalysis

@MainActor extension UIVerification {
    static func legacyFocusedWorkflow(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let focusedModes = context.admitted.admission.focusedModes
        let state = context.admitted.state
        let before = context.before
        func argument(_ key: String) throws -> String { try legacyArgument(key, in: args) }
            if !focusedModes.isEmpty {
                guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else {
                    throw Failure(message: "Focused workflow fixture root is not configured")
                }
                if args.contains("--check-git") {
                    state.checks += try await WorkspaceNavigationVerification.run(in: URL(fileURLWithPath: declared),
                        gitOnly: true, gitIndexOnly: args.contains("--git-index-only"), gitCommitOnly: args.contains("--git-commit-only")).checks
                } else if args.contains("--check-analysis") {
                    if ProcessInfo.processInfo.environment["MAC_EXPLORER_ANALYSIS_SCALE_ONLY"] == "1" {
                        state.checks += try await StorageAnalysisScaleVerification.run(coordinator: .shared, output: output)
                    } else {
                        state.checks += try await StorageAnalysisVerification.run(browser: browser, fixture: root, output: output,
                            interactive: !args.contains("--offscreen"))
                    }
                } else if args.contains("--check-address") {
                    state.checks += try await AddressCompletionVerification.run(in: URL(fileURLWithPath: declared), output: output,
                        interactive: !args.contains("--offscreen"))
                } else if args.contains("--check-drag-tracking") {
                    state.checks += try await verifyDragTrackingPreparation(browser, fixture: root, output: output, interactive: !args.contains("--offscreen"))
                } else if args.contains("--check-tabs") {
                    state.checks += try await verifyTabManagement(browser, fixture: root, output: output)
                    state.checks += try await verifyTabStripInteractions(browser, fixture: root, output: output)
                } else if args.contains("--check-queue") {
                    state.checks += try await QueueWorkflowVerification.run(in: URL(fileURLWithPath: declared), output: output)
                    state.checks += try await CopyPreviewActivationVerification.run(in: URL(fileURLWithPath: declared), output: output)
                    state.checks += try await DriveLifecycleVerification.run(in: URL(fileURLWithPath: declared))
                } else if args.contains("--check-polish") {
                    state.checks += try await verifyDailyPolish(browser, fixture: root, output: output)
                } else if args.contains("--qualify-search-index") {
                    state.checks += try await SearchIndexLiveVerification.run(receiptURL: URL(fileURLWithPath: try argument("--qualify-search-index")), output: output)
                } else if args.contains("--profile-rename") {
                    state.checks += try await RenameWorkflowVerification.profile(in: URL(fileURLWithPath: declared), output: output)
                } else {
                    state.checks += try await RenameWorkflowVerification.run(in: URL(fileURLWithPath: declared), output: output)
                }
                try requireControlledWindowsHidden("focused workflow checks")
                try require(before == (try await Task.detached { try fixtureSnapshot(root) }.value), "Focused checks changed original listing fixture")
                let gitMode = args.contains("--git-index-only") ? "git-index" : args.contains("--git-commit-only") ? "git-whole-commit" : "git-review"
                let mode = args.contains("--check-git") ? gitMode : args.contains("--check-analysis") ? "storage-analysis" : args.contains("--check-address") ? "address-completion" : args.contains("--check-drag-tracking") ? "drag-tracking-regression" : args.contains("--check-queue") ? "queue-regression" : args.contains("--check-tabs") ? "tabs-regression" : args.contains("--check-polish") ? "daily-polish-regression" : args.contains("--qualify-search-index") ? "live-search-index" : args.contains("--profile-rename") ? "rename-profile" : "rename-regression"
                let report: [String: Any] = ["passed": true, "mode": mode, "checks": state.checks,
                    "notExercised": ["Owner physical pointer/keyboard delivery", "Personal-file mutation"]]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacySidebarMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let output = context.admitted.fixture.output
            if args.contains("--check-sidebar") {
                if args.contains("--layout-matrix") { try await verifyLayoutMatrix(browser, output: output) }
                else {
                    try await verifySidebarLayout(browser, output: output)
                    try verifyStandaloneSidebar()
                }
                try JSONSerialization.data(withJSONObject: ["passed": true, "mode": "sidebar-native-geometry",
                    "standaloneToggleAndWorkspaceAdoption": !args.contains("--layout-matrix")], options: [.prettyPrinted])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .atomic)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyPresentationMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
            if args.contains("--check-presentation") {
                try await verifyPresentation(browser, fixture: root, output: output)
                let report: [String: Any] = ["passed": true, "mode": "presentation-regression", "checks": ["Numeric zero-byte size, proportional breadcrumb, Copy Path selection, view-control/context icons, header columns and versioned preferences"]]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("ui-verification.json"), options: .atomic)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyChromeMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
            if args.contains("--check-chrome") {
                let checks = try await verifyChrome(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyChrome")
                let report: [String: Any] = ["passed": true, "mode": "chrome-regression", "checks": checks]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacySubstantialMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let args = context.admitted.args
        let isSubstantial = args.contains("--check-substantial")
        let isPreview = args.contains("--check-preview")
        let isSearch = args.contains("--check-search")
        guard isSubstantial || isPreview || isSearch else { return false }
        guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else {
            throw Failure(message: "The generated workflow fixture root is unavailable.")
        }
        let testRoot = URL(fileURLWithPath: declared, isDirectory: true)
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let state = context.admitted.state
        let offscreen = args.contains("--offscreen")
        if isSubstantial {
            if let count = context.admitted.fixture.metadata?["plainFileCount"] as? Int, count >= 100_000 {
                try await verifyLargeDirectoryResponse(context.admitted.windowController.browser, root: root, count: count, output: output)
                state.checks.append("The browser stays responsive while listing and sorting a large folder, then retires a partial listing on navigation")
            }
            state.checks += try await SnapshotIntegrityVerification.run(in: testRoot)
            state.checks += try await WorkspacePersistenceVerification.run(in: testRoot)
            state.checks += try await BehaviorPinsVerification.run(in: testRoot)
            state.checks += try await BrowserShortcutVerification.run(context.admitted.windowController.browser,
                fixture: root, output: output, interactive: !offscreen)
        }
        if isSubstantial || isPreview {
            state.checks += try await InlinePreviewVerification.run(in: testRoot, renderKnownFixtures: !offscreen,
                evidence: isPreview ? output : nil)
        }
        if isSubstantial {
            state.checks += try await WorkspaceNavigationVerification.run(in: testRoot).checks
            state.checks += try await WorkspaceTransferVerification.run(in: testRoot)
        }
        if isSubstantial || isSearch { state.checks += try await SearchFoundationVerification.run(in: testRoot) }
        let family = isSearch ? "search" : isPreview ? "preview" : "substantial"
        try requireControlledWindowsHidden(family + " workflows")
        try require(context.before == (try await Task.detached { try fixtureSnapshot(root) }.value),
                    "Verification changed original listing fixture")
        var limits = ["Personal-file or Mac-wide index query", "New protected-folder consent", "Native preview of personal files",
                      "WindowServer material transmission", "Physical edge drag by a human"]
        if offscreen { limits.append("Native address editing in an ordered window") }
        let report: [String: Any] = ["passed": true, "mode": family + (offscreen ? "-controlled" : "-foreground"),
            "checks": state.checks, "notExercised": limits]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
        NSApplication.shared.terminate(nil)
        return true
    }

    private static func verifyLargeDirectoryResponse(_ browser: BrowserViewController, root: URL, count: Int, output: URL) async throws {
        @MainActor final class Heartbeat {
            private var previous = ProcessInfo.processInfo.systemUptime
            private(set) var longestGap = 0.0
            private(set) var ticks = 0

            func sample() {
                let now = ProcessInfo.processInfo.systemUptime
                longestGap = max(longestGap, now - previous)
                previous = now
                ticks += 1
            }
        }
        let heartbeat = Heartbeat()
        let timer = Timer(timeInterval: 0.016, repeats: true) { _ in
            MainActor.assumeIsolated { heartbeat.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        try await waitUntil("Large-directory heartbeat started") { heartbeat.ticks > 0 }

        let first = root.appendingPathComponent("Item 000000.txt")
        let last = root.appendingPathComponent(String(format: "Item %06d.txt", count - 1))
        let listingBegan = ProcessInfo.processInfo.systemUptime
        browser.navigate(to: .directory(root))
        try await settled(browser)
        guard browser.rawEntries.count >= count, let firstRow = browser.rowsByURL[first], let lastRow = browser.rowsByURL[last] else {
            throw Failure(message: "The complete large directory did not reach the displayed listing")
        }
        let listingTime = ProcessInfo.processInfo.systemUptime - listingBegan
        let sortBegan = ProcessInfo.processInfo.systemUptime
        browser.toggleAscending(nil)
        try await settled(browser)
        guard let reversedFirst = browser.rowsByURL[first], let reversedLast = browser.rowsByURL[last],
              (firstRow < lastRow) != (reversedFirst < reversedLast) else {
            throw Failure(message: "The large directory did not apply the sort change")
        }
        let sortTime = ProcessInfo.processInfo.systemUptime - sortBegan
        browser.toggleAscending(nil)
        try await settled(browser)

        browser.loadLocation()
        try await waitUntil("An active large-directory listing can be interrupted") {
            browser.isLoading && !browser.rawEntries.isEmpty
        }
        let small = root.appendingPathComponent("Folder A", isDirectory: true)
        let navigationBegan = ProcessInfo.processInfo.systemUptime
        browser.navigate(to: .directory(small))
        try await settled(browser)
        try require(browser.location == .directory(small) && browser.displayedEntries.count == 1 && browser.rowsByURL[first] == nil,
                    "An abandoned large-directory listing leaked rows into the next visit")
        let navigationTime = ProcessInfo.processInfo.systemUptime - navigationBegan
        try await Task.sleep(for: .milliseconds(40))
        let longestGap = heartbeat.longestGap * 1000
        let passed = heartbeat.ticks >= 10 && longestGap < 400
        let report: [String: Any] = ["passed": passed, "fixtureFiles": count, "heartbeatSamples": heartbeat.ticks,
            "longestMainRunLoopGapMilliseconds": longestGap, "completeListingMilliseconds": listingTime * 1000,
            "sortChangeMilliseconds": sortTime * 1000, "navigationAfterCancelMilliseconds": navigationTime * 1000]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("large-directory-responsiveness.json"), options: .withoutOverwriting)
        try require(passed, "The large directory stalled the main run loop for \(Int(longestGap)) ms (\(heartbeat.ticks) samples)")
    }

    static func legacyWorkspaceMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let state = context.admitted.state
        let before = context.before
            if args.contains("--check-workspace") {
                guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else {
                    throw Failure(message: "Workspace fixture root is not configured")
                }
                let testRoot = URL(fileURLWithPath: declared, isDirectory: true)
                try await settled(browser)
                state.checks += try await SessionVerification.run(in: testRoot)
                fputs("Workspace session checks passed.\n", stderr)
                state.checks += try await RememberedReferenceVerification.run(in: testRoot)
                state.checks.append(try FolderReopenVerification.verifyScopeRecorderRefusal(fixture: root))
                fputs("Remembered reference checks passed.\n", stderr)
                state.checks += try await verifyDirectoryRefresh(browser, in: testRoot)
                fputs("Directory refresh checks passed.\n", stderr)
                state.checks += try await verifyMaterialAreas(browser, fixture: root, output: output)
                try require(before == (try await Task.detached { try fixtureSnapshot(root) }.value), "Workspace checks changed the listing fixture")
                let report: [String: Any] = ["passed": true, "mode": "workspace-regression", "checks": state.checks,
                    "notExercised": ["Protected-folder denial/retry", "Cross-process session restore", "Changed system accessibility options", "WindowServer material transmission"]
                        + (args.contains("--offscreen") ? ["Native address-editor refresh deferral: hidden browser rejects address editing"] : [])]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyEverydayMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let windowController = context.admitted.windowController
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let state = context.admitted.state
        let before = context.before
            if args.contains("--check-everyday") {
                guard let declared = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else {
                    throw Failure(message: "Everyday workflow fixture root is not configured")
                }
                let offscreen = args.contains("--offscreen")
                browser.permitsBackgroundVerification = offscreen
                defer { browser.permitsBackgroundVerification = false }
                if !offscreen {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                    windowController.window?.makeKeyAndOrderFront(nil)
                    try await waitUntil("Everyday workflow activation") {
                        NSApplication.shared.isActive && NSApplication.shared.keyWindow === windowController.window
                    }
                }
                try await settled(browser)
                state.checks += try IncomingFolderVerification.servicePayloads(folder: root.appendingPathComponent("Folder A"))
                state.checks += try await verifyDragDropWorkflows(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyDragDropWorkflows")
                state.checks += try await verifyOperationResults(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyOperationResults")
                state.checks += try await verifyOpenAndShareWorkflows(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyOpenAndShareWorkflows")
                state.checks += try await verifyTransferContinuation(browser, in: URL(fileURLWithPath: declared), output: output, interactive: !offscreen)
                try requireControlledWindowsHidden("verifyTransferContinuation")
                state.checks += try await verifyDestinationDropWorkflows(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyDestinationDropWorkflows")
                state.checks += try await verifyTabManagement(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyTabManagement")
                state.checks += try await verifyTabStripInteractions(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyTabStripInteractions")
                state.checks += try await verifyContentPresentationRouting(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyContentPresentationRouting")
                state.checks += try await verifyIconsInteractions(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyIconsInteractions")
                state.checks += try await verifyIconsCommands(browser, fixture: root, output: output)
                try requireControlledWindowsHidden("verifyIconsCommands")
                try requireControlledWindowsHidden("everyday workflows")
                try require(before == (try await Task.detached { try fixtureSnapshot(root) }.value), "Everyday checks changed original listing fixture")
                let report: [String: Any] = ["passed": true, "mode": offscreen ? "everyday-controlled" : "everyday-foreground",
                    "checks": state.checks, "notExercised": ["Actual Finder drag", "External application handoff", "Native sharing picker and delivery"]]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyOffscreenMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let windowController = context.admitted.windowController
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let metadata = context.admitted.fixture.metadata
        let requestsRecovery = context.admitted.admission.requestsRecovery
        let before = context.before
            if args.contains("--offscreen") {
                if args.contains("--qualify-trash-fixture") || requestsRecovery {
                    _ = try await InteractiveQualification.run(window: windowController.window!, fixtureRoot: root, evidenceRoot: output)
                }
                try await runOffscreen(windowController, fixture: root, metadata: metadata ?? [:], output: output, before: before)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

}
#endif
