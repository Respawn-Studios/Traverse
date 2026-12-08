#if DEBUG && !TRAVERSE_NETWORK_QUALIFICATION
import AppKit
import ExplorerCore

/// Captures deterministic Retina PNG screenshots of Traverse's real AppKit windows
/// for visual QA inspection. Invoked via `tools/visual_qa.py`.
@MainActor enum VisualQASceneDriver {
    struct Manifest: Codable {
        let outputDirectory: String
        let fixtureRoot: String
        let scenes: [String]
        let appearance: String?
    }

    struct CaptureRecord: Codable {
        let scene: String
        let path: String
        let width: Int
        let height: Int
    }

    struct Report: Codable {
        let ok: Bool
        let captures: [CaptureRecord]
        let skipped: [String]
    }

    static func run(windowController: BrowserWindowController, manifestPath: String) async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        let outputDir = URL(fileURLWithPath: manifest.outputDirectory, isDirectory: true)
        let fixtureRoot = URL(fileURLWithPath: manifest.fixtureRoot, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        guard let window = windowController.window else {
            throw UIVerification.Failure(message: "Visual QA requires a native workspace window")
        }
        window.setFrame(NSRect(x: 120, y: 120, width: 1180, height: 740), display: true)
        if let appearanceName = manifest.appearance {
            switch appearanceName.lowercased() {
            case "dark": window.appearance = NSAppearance(named: .darkAqua)
            case "light": window.appearance = NSAppearance(named: .aqua)
            default: window.appearance = nil
            }
        }

        let workspace = windowController.workspace
        let browser = windowController.browser
        let primaryFolder = fixtureRoot.appendingPathComponent("Projects", isDirectory: true)
        let secondaryFolder = fixtureRoot.appendingPathComponent("Archive", isDirectory: true)

        var captures: [CaptureRecord] = []
        var skipped: [String] = []

        func recordSnapshot(_ targetWindow: NSWindow, scene: String) async throws {
            let destination = outputDir.appendingPathComponent("\(scene).png")
            try await UIVerification.snapshot(targetWindow, to: destination)
            let image = NSImage(contentsOf: destination)
            let rep = image?.representations.first
            captures.append(CaptureRecord(
                scene: scene,
                path: destination.path,
                width: rep?.pixelsWide ?? Int(targetWindow.frame.width),
                height: rep?.pixelsHigh ?? Int(targetWindow.frame.height)
            ))
        }

        for scene in manifest.scenes {
            switch scene {
            case "this_mac":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .computer)
                try await Task.sleep(for: .milliseconds(300))
                // Verify selecting a drive card never widens cards or wraps siblings onto another row.
                let drives = browser.volumeBrowser.collectionView
                let beforeFrames = drives.visibleItems().map { $0.view.frame }
                if drives.numberOfItems(inSection: 0) > 1 {
                    drives.selectionIndexPaths = [IndexPath(item: 1, section: 0)]
                    drives.layoutSubtreeIfNeeded()
                    let afterFrames = drives.visibleItems().map { $0.view.frame }
                    if beforeFrames.count == afterFrames.count {
                        for (before, after) in zip(beforeFrames, afterFrames) {
                            if abs(before.width - after.width) > 1.0 || abs(before.minY - after.minY) > 1.0 {
                                throw UIVerification.Failure(message: "This Mac drive tile shifted geometry on selection: \(before) -> \(after)")
                            }
                        }
                    }
                }
                try await recordSnapshot(window, scene: scene)

            case "local_browser":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .directory(primaryFolder))
                try await Task.sleep(for: .milliseconds(350))
                try await recordSnapshot(window, scene: scene)

            case "dual_pane":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .directory(primaryFolder))
                _ = workspace.splitActive(at: .trailing, showing: .directory(secondaryFolder))
                try await Task.sleep(for: .milliseconds(350))
                // Stress-test split-pane resizing across 100 width transitions to verify zero SIGABRT layout cycles.
                let originalFrame = window.frame
                for step in 0..<100 {
                    let delta = CGFloat((step % 2 == 0 ? 1 : -1) * ((step % 5) * 45 + 30))
                    let nextWidth = max(860, min(1420, originalFrame.width + delta))
                    window.setFrame(NSRect(x: originalFrame.origin.x, y: originalFrame.origin.y,
                                           width: nextWidth, height: originalFrame.height), display: true)
                    window.contentView?.layoutSubtreeIfNeeded()
                }
                window.setFrame(originalFrame, display: true)
                try await Task.sleep(for: .milliseconds(250))
                try await recordSnapshot(window, scene: scene)
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }

            case "properties_window":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .directory(primaryFolder))
                try await Task.sleep(for: .milliseconds(350))
                let readmeURL = primaryFolder.appendingPathComponent("README.md")
                if let row = browser.rowsByURL[readmeURL] {
                    browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                }
                browser.showProperties(nil)
                try await Task.sleep(for: .milliseconds(450))
                if let propsWindow = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.title.localizedCaseInsensitiveContains("Properties") }) {
                    propsWindow.appearance = window.appearance
                    try await recordSnapshot(propsWindow, scene: scene)
                    propsWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            case "batch_rename":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .directory(primaryFolder))
                try await Task.sleep(for: .milliseconds(350))
                let fileRows = IndexSet(browser.displayedEntries.enumerated().compactMap { $0.element.kind == .file ? $0.offset : nil })
                if fileRows.count >= 2 {
                    browser.table.selectRowIndexes(fileRows, byExtendingSelection: false)
                    browser.batchRenameSelection(nil)
                    try await Task.sleep(for: .milliseconds(450))
                    if let renameWindow = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.title.localizedCaseInsensitiveContains("Rename") }) {
                        renameWindow.appearance = window.appearance
                        try await recordSnapshot(renameWindow, scene: scene)
                        renameWindow.close()
                        try await Task.sleep(for: .milliseconds(150))
                    } else {
                        skipped.append(scene)
                    }
                } else {
                    skipped.append(scene)
                }

            case "miller_columns":
                while workspace.browsers.count > 1 { _ = workspace.closeActivePane() }
                browser.navigate(to: .directory(primaryFolder))
                try await Task.sleep(for: .milliseconds(300))
                browser.setPaneViewMode(.columns)
                try await Task.sleep(for: .milliseconds(350))
                let readmeURL = primaryFolder.appendingPathComponent("README.md")
                browser.setFileSelection([readmeURL])
                browser.fileSelectionDidChange()
                try await Task.sleep(for: .milliseconds(300))
                try await recordSnapshot(window, scene: scene)
                browser.setPaneViewMode(.details)
                try await Task.sleep(for: .milliseconds(200))

            case "smart_cleanup":
                let cleanupController = SmartCleanupWindowController(scopeURL: primaryFolder, settings: browser.settings)
                if let cleanupWindow = cleanupController.window {
                    cleanupWindow.appearance = window.appearance
                    cleanupWindow.center()
                    cleanupWindow.makeKeyAndOrderFront(nil)
                    try await Task.sleep(for: .milliseconds(550))
                    try await recordSnapshot(cleanupWindow, scene: scene)
                    cleanupWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            case "connect_sheet":
                browser.navigate(to: .computer)
                try await Task.sleep(for: .milliseconds(200))
                browser.addNetworkConnection(nil)
                try await Task.sleep(for: .milliseconds(350))
                if let sheet = window.attachedSheet {
                    sheet.appearance = window.appearance
                    try await recordSnapshot(sheet, scene: scene)
                    window.endSheet(sheet)
                    try await Task.sleep(for: .milliseconds(200))
                } else {
                    skipped.append(scene)
                }

            case "settings_general":
                browser.showSettings(nil)
                try await Task.sleep(for: .milliseconds(400))
                if let settingsWindow = NSApp.windows.first(where: { $0 !== window && ($0 is FolderDefaultSettingsWindow || $0.title.localizedCaseInsensitiveContains("Settings")) }) {
                    settingsWindow.appearance = window.appearance
                    try await recordSnapshot(settingsWindow, scene: scene)
                    settingsWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            case "traverse_tour":
                TraverseTourController.shared.show(from: browser)
                try await Task.sleep(for: .milliseconds(400))
                if let tourWindow = TraverseTourController.shared.window {
                    tourWindow.appearance = window.appearance
                    try await recordSnapshot(tourWindow, scene: scene)
                    tourWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            case "editor_tour":
                EditorTourController.shared.show(settings: browser.settings, owner: window)
                try await Task.sleep(for: .milliseconds(400))
                if let tourWindow = EditorTourController.shared.window {
                    tourWindow.appearance = window.appearance
                    try await recordSnapshot(tourWindow, scene: scene)
                    tourWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            case "setup_final":
                TraverseSetupController.shared.show(from: browser)
                try await Task.sleep(for: .milliseconds(300))
                if let setupModel = TraverseSetupController.shared.model,
                   let setupWindow = TraverseSetupController.shared.window {
                    setupModel.page = TraverseSetupModel.titles.count - 1
                    try await Task.sleep(for: .milliseconds(300))
                    setupWindow.appearance = window.appearance
                    try await recordSnapshot(setupWindow, scene: scene)
                    setupWindow.close()
                    try await Task.sleep(for: .milliseconds(150))
                } else {
                    skipped.append(scene)
                }

            default:
                skipped.append(scene)
            }
        }

        let report = Report(ok: !captures.isEmpty, captures: captures, skipped: skipped)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: outputDir.appendingPathComponent("manifest-report.json"), options: .atomic)
    }
}
#endif
