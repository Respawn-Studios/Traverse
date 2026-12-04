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
    static func legacyForegroundActivation(_ context: UILegacyWorkflowContext) async throws {
        let browser = context.admitted.windowController.browser
        let windowController = context.admitted.windowController
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            windowController.window?.makeKeyAndOrderFront(nil)
            try await waitUntil("Verification app activation") {
                NSApplication.shared.isActive && NSApplication.shared.keyWindow === windowController.window
            }
            try await settled(browser)
    }

    static func legacyPermissionRetryMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let before = context.before
            if args.contains("--qualify-permission-retry") {
                let report = try await PermissionRetryVerification.run(browser, fixture: root, output: output)
                try require(before == (try await Task.detached { try fixtureSnapshot(root) }.value), "Permission retry changed the listing fixture")
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyFolderReopenMode(_ context: UILegacyWorkflowContext) async throws -> Bool {
        let browser = context.admitted.windowController.browser
        let args = context.admitted.args
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let requestsFolderReopen = context.admitted.admission.requestsFolderReopen
        let before = context.before
        func argument(_ key: String) throws -> String { try legacyArgument(key, in: args) }
            if requestsFolderReopen {
                let receipt = args.contains("--resume-folder-access")
                    ? URL(fileURLWithPath: try argument("--resume-folder-access")) : nil
                let report = try await FolderReopenVerification.run(browser, fixture: root, output: output, priorReceipt: receipt)
                let after = try await Task.detached { try fixtureSnapshot(root) }.value
                try require(before == after, "Folder reopen modified the listing fixture")
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: output.appendingPathComponent("ui-verification.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return true
            }
        return false
    }

    static func legacyGlassReview(_ context: UILegacyWorkflowContext) async throws -> Bool {
        guard context.admitted.args.contains("--qualify-glass") else { return false }
        let browser = context.admitted.windowController.browser
        let windowController = context.admitted.windowController
        let root = context.admitted.fixture.root, output = context.admitted.fixture.output
        let state = context.admitted.state
        try require(windowController.isWorkspacePresentation && browser.workspace === windowController.workspace,
            "The Glass check must use the production browser workspace.")
        try GlassVerification.verifyBrowser(browser, output: output)
        if context.admitted.args.contains("--glass-in-window") {
            browser.navigate(to: .directory(root))
            try await settled(browser)
            try await GlassVerification.verifyBrowserBackdrop(browser, fixture: root, output: output, inWindow: true)
            state.checks.append("The real navigation responded to a same-window stimulus while the opaque file rows stayed stable")
            try await GlassVerification.verifyStatusFooter(browser, output: output)
            state.checks.append("The current footer expanded with owned-window Glass, fit its controls at 100% and 150%, and retired them with focus restored")
            try await legacyForegroundReport(context, plainCount: browser.table.numberOfRows)
            return true
        }
        let probe = GlassVerification.makeProbeWindow()
        defer { probe.close() }
        try await waitUntil("Glass probe focus") { NSApplication.shared.keyWindow === probe }
        try await Task.sleep(for: .milliseconds(450))
        let capture = output.appendingPathComponent("glass-probe.png")
        try await GlassVerification.captureOwnedWindow(probe, to: capture)
        _ = try GlassVerification.verifyCompositedProbeCapture(at: capture, for: probe)
        probe.orderOut(nil)
        windowController.window?.makeKeyAndOrderFront(nil)
        browser.navigate(to: .directory(root))
        try await settled(browser)
        _ = try await GlassVerification.verifyBrowserBackdrop(browser, fixture: root, output: output)
        state.checks.append("Owned-window Glass captures checked native Regular material, the independent transparent control, and stable file rows")
        try await legacyForegroundReport(context, plainCount: browser.table.numberOfRows)
        return true
    }

}
#endif
