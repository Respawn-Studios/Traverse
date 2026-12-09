import AppKit
import ExplorerCore
import Foundation

/// Unified router for external file-viewer handoffs (`'misc'/'mvis'` reveal
/// Apple Events, `application(_:open:)`, and Desktop folder/drive double-clicks).
///
/// Cold-launch requests mark `workspace.hasIncomingFolderRequest` BEFORE
/// `beginBrowsing()` and flush AFTER `beginBrowsing()` creates `startupTask`,
/// so startup session/profile restore never overwrites a Chrome "Show in Finder"
/// or Desktop double-click navigation.
@MainActor final class ExternalFileViewerRouter {
    private weak var controller: BrowserWindowController?
    private var pending: [(intent: ExternalFileViewerIntent, urls: [URL])] = []
    private var work: Task<Void, Never>?
    private var closed = false

    var hasPendingRequests: Bool { !pending.isEmpty }

    func markPendingOnWorkspaceIfNeeded(_ controller: BrowserWindowController) {
        if !pending.isEmpty {
            controller.workspace.hasIncomingFolderRequest = true
        }
    }

    func attachAndFlush(_ controller: BrowserWindowController) {
        self.controller = controller
        if !pending.isEmpty {
            controller.workspace.hasIncomingFolderRequest = true
        }
        schedule()
    }

    func receiveOpen(_ urls: [URL]) {
        enqueue(intent: .openOrReveal, urls: urls)
    }

    func receiveReveal(_ urls: [URL]) {
        enqueue(intent: .reveal, urls: urls)
    }

    func openFromDesktopDoubleClick(_ url: URL) {
        enqueue(intent: .openOrReveal, urls: [url])
    }

    func closeAndDrain() async {
        closed = true
        pending.removeAll()
        work?.cancel()
        await work?.value
    }

    func resume() {
        closed = false
        schedule()
    }

    /// Decodes file URLs from a reveal Apple Event (`'misc'/'mvis'`).
    /// Supports `typeFileURL`, coerced descriptors, `typeBookmarkData` (resolved
    /// strictly without UI or mounting), and lexical file-URL/path strings.
    func extractFileURLs(from event: NSAppleEventDescriptor) -> [URL] {
        guard let direct = event.paramDescriptor(forKeyword: keyDirectObject) else { return [] }
        var urls: [URL] = []
        let maximum = IncomingFolderURLs.maximumBatch
        if direct.descriptorType == typeAEList {
            let count = min(direct.numberOfItems, maximum)
            guard count > 0 else { return [] }
            for index in 1...count {
                if let item = direct.atIndex(index), let url = decodeDescriptor(item) {
                    urls.append(url)
                }
            }
        } else if let url = decodeDescriptor(direct) {
            urls.append(url)
        }
        return (try? IncomingFolderURLs.admit(urls)) ?? []
    }

    private func decodeDescriptor(_ descriptor: NSAppleEventDescriptor) -> URL? {
        if let coerced = descriptor.coerce(toDescriptorType: typeFileURL),
           let data = coerced.data as Data?,
           let raw = String(data: data, encoding: .utf8),
           let url = URL(string: raw), url.isFileURL {
            return url.standardizedFileURL
        }
        if descriptor.descriptorType == typeBookmarkData {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: descriptor.data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), resolved.isFileURL {
                return resolved.standardizedFileURL
            }
        }
        if let stringValue = descriptor.stringValue {
            if let parsed = URL(string: stringValue), parsed.isFileURL {
                return parsed.standardizedFileURL
            }
            if stringValue.hasPrefix("/") {
                return URL(fileURLWithPath: stringValue).standardizedFileURL
            }
        }
        return nil
    }

    private func enqueue(intent: ExternalFileViewerIntent, urls: [URL]) {
        guard !closed, !urls.isEmpty else { return }
        guard let admitted = try? IncomingFolderURLs.admit(urls), !admitted.isEmpty else { return }
        AppLog.record(
            category: .navigation,
            level: .info,
            event: "externalViewer.enqueue",
            message: "Queued \(admitted.count) external item(s)",
            metadata: ["intent": String(describing: intent), "count": String(admitted.count)]
        )
        pending.append((intent: intent, urls: admitted))
        controller?.workspace.hasIncomingFolderRequest = true
        if let controller, controller.workspace.isClosing {
            controller.resumeBrowsing()
        }
        schedule()
    }

    private func schedule() {
        guard !closed, work == nil, controller != nil, !pending.isEmpty else { return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            guard let controller = self.controller else { return }
            await controller.workspace.startupTask?.value

            while !self.closed, !Task.isCancelled, !self.pending.isEmpty {
                let batch = self.pending.removeFirst()
                let trashURL = URL.trashDirectory
                let actions = await Task.detached(priority: .userInitiated) {
                    ExternalFileViewerRouting.plan(
                        urls: batch.urls,
                        intent: batch.intent,
                        trashURL: trashURL
                    )
                }.value
                guard !self.closed, !Task.isCancelled, !actions.isEmpty else { continue }
                for action in actions {
                    guard !self.closed, !Task.isCancelled else { return }
                    await self.execute(action, in: controller)
                }
            }
        }
    }

    private func execute(_ action: ExternalFileViewerAction, in controller: BrowserWindowController) async {
        let folder: URL
        let revealTargets: [URL]
        switch action {
        case .openFolder(let target):
            folder = target
            revealTargets = []
        case .revealItems(let parent, let items):
            folder = parent
            revealTargets = items
        }

        if let window = controller.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if controller.workspace.isClosing {
            controller.resumeBrowsing()
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)

        let browser = controller.workspace.activeBrowser
        guard browser.canOpenBrowserTab, !browser.isBrowserSuspended else { return }

        let access = FolderAccessLease(url: folder, backend: SystemFolderAccessBackend())
        _ = browser.folderAccess.acceptOpenedFolder(folder, retaining: access)

        let targetLocation = BrowserLocation.directory(folder)
        let targetStandardPath = Self.normalizedPath(folder)
        let targetCanonicalPath = Self.canonicalPath(folder)

        func matchesTarget(_ location: BrowserLocation) -> Bool {
            guard let existingURL = location.directoryURL else { return false }
            return Self.normalizedPath(existingURL) == targetStandardPath
                || Self.canonicalPath(existingURL) == targetCanonicalPath
        }

        if matchesTarget(browser.location) {
            if !revealTargets.isEmpty,
               browser.matchingListedURLs(for: revealTargets).isEmpty,
               !browser.isLoading {
                browser.loadLocation(preservingVisibleRows: true)
            }
        } else if let existing = browser.tabs.first(where: { matchesTarget($0.location) }) {
            browser.selectTab(existing.id)
            if !revealTargets.isEmpty,
               browser.matchingListedURLs(for: revealTargets).isEmpty,
               !browser.isLoading {
                browser.loadLocation(preservingVisibleRows: true)
            }
        } else if browser.tabs.count == 1,
                  browser.location == .computer,
                  controller.workspace.browsers.count == 1 {
            browser.navigate(to: targetLocation)
        } else {
            browser.saveViewState()
            let fresh = BrowserTab(location: targetLocation)
            browser.tabs.append(fresh)
            browser.activeID = fresh.id
            browser.loadLocation(animatingTab: true)
        }

        browser.focusBrowserContent()
        guard !revealTargets.isEmpty else { return }

        let expectedVisit = browser.sessionID
        for _ in 0..<100 {
            guard !closed, !Task.isCancelled, !browser.isBrowserSuspended, browser.sessionID == expectedVisit else {
                return
            }
            if !browser.isLoading { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        guard !closed, !Task.isCancelled, !browser.isBrowserSuspended, browser.sessionID == expectedVisit else {
            return
        }

        let matched = browser.matchingListedURLs(for: revealTargets)
        if !matched.isEmpty {
            browser.setFileSelection(Set(matched))
            browser.fileSelectionDidChange()
            browser.revealFile(matched[0])
            browser.focusBrowserContent()
        } else if !browser.settings.showsHiddenFiles,
                  let hiddenItem = revealTargets.first(where: { $0.lastPathComponent.hasPrefix(".") }) {
            browser.status.stringValue =
                "Opened \(folder.lastPathComponent). Enable Show Hidden Files to highlight \(hiddenItem.lastPathComponent)."
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func canonicalPath(_ url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
