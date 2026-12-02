import AppKit

/// Keeps the destination tied to the same pane, tab, visit, and checked page
/// while the source presents the copy review.
@MainActor struct CloudPaneCopyDestination<Page: Identifiable> where Page.ID == UUID {
    let pane: UUID
    let tab: UUID
    let visit: UUID
    let page: Page
    let title: String

    static func available(from browser: BrowserViewController, in window: NSWindow,
                          locating: (BrowserViewController) -> (Page, [String])?) -> [Self] {
        guard let workspace = browser.workspace, !workspace.isClosing, workspace.browsers[browser.paneID] === browser else {
            return []
        }
        return workspace.layout.paneIDs.enumerated().compactMap { index, pane in
            guard pane != browser.paneID, let peer = workspace.browsers[pane], !peer.isBrowserSuspended,
                  peer.viewIfLoaded?.window === window, let (page, path) = locating(peer) else { return nil }
            return .init(pane: pane, tab: peer.activeID, visit: peer.locationVisitID, page: page,
                title: "Pane \(index + 1) · \(path.joined(separator: " › "))")
        }
    }

    func currentBrowser(from source: BrowserViewController, in window: NSWindow) -> BrowserViewController? {
        guard let workspace = source.workspace, !workspace.isClosing, workspace.browsers[source.paneID] === source,
              let peer = workspace.browsers[pane], peer.activeID == tab, peer.locationVisitID == visit,
              !peer.isBrowserSuspended, peer.viewIfLoaded?.window === window else { return nil }
        return peer
    }

    static func choose(_ candidates: [Self], title: String, in window: NSWindow) async -> Self? {
        if candidates.count <= 1 { return candidates.first }
        let rows = candidates.map { NativeChoiceSheet<Self>.Row(title: $0.title, detail: "", value: $0) }
        let sheet = NativeChoiceSheet(title: title, heading: "Destination pane", confirm: "Choose Pane", rows: rows)
        guard let destination = await sheet.choose(in: window) else { return nil }
        if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return destination
    }
}
