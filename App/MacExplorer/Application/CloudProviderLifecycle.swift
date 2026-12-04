import AppKit
import Foundation

/// Captures the active browser pane, tab, visit, and window identity for an
/// asynchronous cloud connection or shortcut flow so stale completions cannot
/// hijack a tab or window after navigation, focus loss, or shutdown.
@MainActor
struct BrowserVisitGuard {
    private weak var browser: BrowserViewController?
    private weak var window: NSWindow?
    let tabID: UUID
    let visitID: UUID

    init(browser: BrowserViewController, window: NSWindow) {
        self.browser = browser
        self.window = window
        self.tabID = browser.activeID
        self.visitID = browser.locationVisitID
    }

    var ownsVisit: Bool {
        guard let browser, let window else { return false }
        return !browser.isBrowserSuspended
            && browser.activeID == tabID
            && browser.locationVisitID == visitID
            && browser.viewIfLoaded?.window === window
    }

    func canFinish(
        closing: Bool,
        checkingGate: Bool = true,
        requiresAddConnection: Bool = true,
        requiresOpenTab: Bool = false,
        requiresNoSheet: Bool = true,
        requiresKeyOrVerification: Bool = true
    ) -> Bool {
        guard !Task.isCancelled, !closing,
              !checkingGate || !ApplicationFileActivity.gate.isClosed,
              let browser, let window, ownsVisit else { return false }
        if requiresAddConnection && !browser.canAddNetworkConnection { return false }
        if requiresOpenTab && !browser.canOpenBrowserTab { return false }
        if requiresNoSheet && window.attachedSheet != nil { return false }
        if requiresKeyOrVerification && !(window.isKeyWindow || browser.isControlledVerification) { return false }
        return true
    }

    static func refreshLiveBrowserSidebars() {
        for browser in ApplicationOperationCoordinator.shared.liveBrowsers
        where browser.isViewLoaded && !browser.isBrowserSuspended {
            browser.updateSidebarVolumes()
        }
    }
}

/// Tracks disconnecting cloud tab tasks and serializes application shutdown
/// drains across all `Application<Provider>` coordinators.
@MainActor
final class CloudDrainCoordinator {
    private var drains: [UUID: Task<Void, Never>] = [:]
    private var drainRequests = 0

    var isClosing: Bool { drainRequests > 0 }
    var hasPendingDrains: Bool { !drains.isEmpty }

    func retain(_ drain: Task<Void, Never>, onComplete: (@MainActor () -> Void)? = nil) {
        let id = UUID()
        drains[id] = Task { [weak self] in
            await drain.value
            self?.drains[id] = nil
            onComplete?()
        }
    }

    func drainAll(
        cancelActive: @MainActor () -> [Task<Void, Never>],
        disconnectTabs: @MainActor () -> Void = {}
    ) async {
        drainRequests += 1
        defer { drainRequests -= 1 }
        let active = cancelActive()
        for task in active { task.cancel() }
        for task in active { await task.value }
        disconnectTabs()
        while !drains.isEmpty {
            let pending = Array(drains.values)
            for task in pending { await task.value }
        }
    }
}
