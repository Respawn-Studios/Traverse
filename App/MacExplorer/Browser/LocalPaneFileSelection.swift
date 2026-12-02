import Foundation

/// One cached local UI selection. The concrete transfer owner observes the file
/// again; this object supplies neither a native reference nor write authority.
@MainActor final class LocalPaneFileSelection {
    weak var browser: BrowserViewController?
    let url: URL, tab: UUID, visit: UUID, directory: URL
    let isFolder: Bool
    init(browser: BrowserViewController, url: URL, directory: URL, isFolder: Bool = false) {
        self.browser = browser; self.url = url; self.directory = directory; self.isFolder = isFolder
        tab = browser.activeID; visit = browser.sessionID
    }
    var isCurrent: Bool {
        guard let browser, !browser.isBrowserSuspended, !browser.isOfflineCurrentFolder, !browser.isReadOnlyFileSession,
              !browser.metadataSearch.isShowingResults, browser.activeID == tab, browser.sessionID == visit,
              browser.location.directoryURL == directory, browser.workspace?.browsers[browser.paneID] === browser,
              browser.orderedSelectedURLs(upTo: 2) == [url], let index = browser.rowsByURL[url],
              browser.displayedEntries.indices.contains(index) else { return false }
        return browser.displayedEntries[index].kind == (isFolder ? .directory : .file)
    }
    func acquireAccess() async -> FileAccessLifetimes {
        guard isCurrent, let browser else { return .init(leases: []) }
        return await browser.accessLifetime(for: [url])
    }

    /// Group only exact local paths with the same immediate parent. This is a
    /// presentation hint. Folder access and child identity are checked afresh.
    nonisolated static func commonParent(of urls: [URL]) -> URL? {
        guard let first = urls.first, first.isFileURL else { return nil }
        let parent = first.deletingLastPathComponent()
        return urls.allSatisfy {
            $0.isFileURL && ($0.host == nil || $0.host == "" || $0.host == "localhost")
                && $0.query == nil && $0.fragment == nil && !$0.path.utf8.contains(0)
                && $0.deletingLastPathComponent().path.utf8.elementsEqual(parent.path.utf8)
        } ? parent : nil
    }
}
