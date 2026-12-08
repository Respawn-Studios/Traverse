import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
import LocalStorage
import QuickLookUI

@MainActor
// QuickLookUI's Objective-C protocols lack actor annotations. AppKit invokes
// this panel's data source/delegate on its UI thread; retain MainActor isolation
// and runtime checking instead of exposing mutable preview state off-thread.
final class BrowserQuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    weak var browser: BrowserViewController?
    private var preparation: Task<Void, Never>?
    private var revision = UUID()
    private var requested = false
    private weak var controlledPanel: QLPreviewPanel?
    private var access: FileAccessLifetimes?
    private var lastSelection: [FileEntry] = []
    private(set) var previewURLs: [URL] = []

    init(browser: BrowserViewController) { self.browser = browser }

    var isActive: Bool { requested }

    var acceptsControl: Bool {
        requested && !previewURLs.isEmpty && browser?.isBrowserSuspended == false
            && browser?.isMetadataAccessQualification == false
    }

    func dismissIfVisible() -> Bool {
        guard requested, controlledPanel?.isVisible == true else { return false }
        endSession()
        browser?.focusBrowserContent()
        return true
    }

    func toggle() {
        if requested {
            let wasVisible = controlledPanel?.isVisible == true
            endSession()
            if wasVisible { return }
        }
        guard let browser, browser.canQuickLook else { return }
        if browser.workspace?.dismissPreviewOpenedForQuickLook() == true { return }
        requested = true
        prepareSelection()
    }

    /// Displays an already-staged local file URL (e.g. from `ManagedCloudCache`)
    /// directly in macOS's native `QLPreviewPanel`.
    func previewStagedURL(_ url: URL) {
        preparation?.cancel()
        preparation = nil
        revision = UUID()
        requested = true
        previewURLs = [url]
        guard let panel = QLPreviewPanel.shared() else { endSession(); return }
        if panel.isVisible, controlledPanel === panel {
            panel.reloadData()
            return
        }
        panel.dataSource = self
        panel.delegate = self
        controlledPanel = panel
        panel.makeKeyAndOrderFront(nil)
        panel.reloadData()
    }

    func selectionDidChange() {
        guard requested, browser?.quickLookEntries != lastSelection else { return }
        prepareSelection()
    }

    private func prepareSelection() {
        preparation?.cancel()
        revision = UUID()
        let token = revision
        guard let browser, !browser.isMetadataAccessQualification, !browser.isBrowserSuspended else { endSession(); return }
        let entries = browser.quickLookEntries
        lastSelection = entries
        let visit = browser.sessionID
        guard !entries.isEmpty else { endSession(); return }
        let observed = entries.filter { $0.kind != .file || $0.hasListedFileIdentity }
        preparation = Task { [weak self, weak browser] in
            guard let self, let browser else { return }
            let lifetime = await browser.accessLifetime(for: observed.map(\.url))
            guard !Task.isCancelled else { return }
            let readable = TraverseAccessPolicy.requiresFolderSelection ? observed.filter { lifetime.covers($0.url) } : observed
            let eligible = try? await browser.fileSystem.prepareQuickLookSelection(readable, retaining: lifetime)
            guard !Task.isCancelled, self.requested, self.revision == token else { return }
            guard browser.sessionID == visit, !browser.isMetadataAccessQualification,
                  !browser.isBrowserSuspended, browser.quickLookEntries == entries else {
                self.endSession()
                return
            }
            self.preparation = nil
            guard let eligible else {
                browser.status.stringValue = "Quick Look could not check this selection. Try again."
                self.endSession()
                return
            }
            guard !eligible.panelURLs.isEmpty else {
                self.endSession()
                if let entry = entries.first, browser.selectedItemCount == 1, entry.kind == .file,
                   eligible.inlineURLs == [entry.url], browser.isActiveCommandPane, let workspace = browser.workspace {
                    workspace.showPreviewForQuickLook(from: browser)
                    return
                }
                if !eligible.inlineURLs.isEmpty {
                    browser.status.stringValue = "Select one cloud file to open Preview and check availability."
                    return
                }
                browser.status.stringValue = eligible.changedItemCount > 0 || observed.count < entries.count
                    ? "The selection changed. Refresh the folder before opening Quick Look."
                    : "Quick Look is unavailable for links, aliases or inaccessible items."
                return
            }
            self.access = lifetime
            self.previewURLs = eligible.panelURLs
            if !eligible.inlineURLs.isEmpty {
                browser.status.stringValue = "Quick Look skipped cloud items. Select one to check availability in Preview."
            } else if eligible.changedItemCount > 0 {
                browser.status.stringValue = "Quick Look skipped changed items. Refresh the folder to see them."
            } else if eligible.panelURLs.count != browser.selectedItemCount {
                browser.status.stringValue = "Quick Look shows up to 256 items. Links, aliases and inaccessible items are excluded."
            }
            // The active file surface owns QL control. Changing its
            // data source outside begin/end control violates the native API.
            browser.focusBrowserContent()
            guard let panel = QLPreviewPanel.shared() else { self.endSession(); return }
            panel.updateController()
            panel.makeKeyAndOrderFront(nil)
            panel.updateController()
            if self.controlledPanel === panel { panel.reloadData() }
        }
    }

    func beginControl(_ panel: QLPreviewPanel) {
        controlledPanel = panel
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    func endControl(_ panel: QLPreviewPanel) {
        guard controlledPanel === panel else { return }
        panel.dataSource = nil
        panel.delegate = nil
        controlledPanel = nil
    }

    func endSession() {
        requested = false
        revision = UUID()
        preparation?.cancel()
        preparation = nil
        previewURLs = []
        lastSelection = []
        access = nil
        if let panel = controlledPanel {
            // Release our providers before native orderOut starts its animated
            // dismissal or changes responders. Those transitions can call the
            // native end-control callback reentrantly.
            endControl(panel)
            panel.orderOut(nil)
            panel.updateController()
        }
    }

    #if DEBUG
    /// Lifecycle evidence contains types/booleans only, never selected paths.
    func cleanupState(of panel: QLPreviewPanel) -> [String: Any] {
        ["panelVisible": panel.isVisible,
         "sourceType": panel.dataSource.map { String(describing: type(of: $0)) } ?? "nil",
         "delegateType": panel.delegate.map { String(describing: type(of: $0)) } ?? "nil",
         "controllerType": panel.currentController.map { String(describing: type(of: $0)) } ?? "nil",
         "sourceIsBrowser": (panel.dataSource as AnyObject?) === self,
         "delegateIsBrowser": (panel.delegate as AnyObject?) === self,
         "ownsPanel": controlledPanel === panel,
         "requested": requested, "preparationRetained": preparation != nil,
         "accessRetained": access != nil, "previewCount": previewURLs.count]
    }

    var hasReleasedSession: Bool {
        !requested && preparation == nil && controlledPanel == nil && access == nil
            && previewURLs.isEmpty && lastSelection.isEmpty
    }
    #endif

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { acceptsControl ? previewURLs.count : 0 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard acceptsControl, previewURLs.indices.contains(index) else { return nil }
        return previewURLs[index] as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags.isEmpty && (event.keyCode == 49 || event.keyCode == 53) {
            endSession()
            browser?.focusBrowserContent()
            return true
        }
        if flags.isEmpty && ([125, 126].contains(event.keyCode)
            || ((browser?.usesFileIcons == true || browser?.usesMillerColumns == true) && [123, 124].contains(event.keyCode))) {
            browser?.activeFileView.keyDown(with: event)
            return true
        }
        return false
    }

    func windowWillClose(_ notification: Notification) { endSession() }
}

@MainActor
extension BrowserViewController {
    fileprivate var quickLookEntries: [FileEntry] {
        guard !showsComputerVolumes, !metadataSearch.showsChosenCloudResults else { return [] }
        return orderedSelectedURLs(upTo: LocalQuickLookSelection.maximumItems).compactMap { url in
            guard let row = rowsByURL[url], displayedEntries.indices.contains(row),
                  displayedEntries[row].kind != .symbolicLink else { return nil }
            return displayedEntries[row]
        }
    }
    var quickLookSelection: [URL] { quickLookEntries.map(\.url) }

    var canQuickLook: Bool {
        if isArchiveLocation {
            guard !isBrowserSuspended, view.window?.attachedSheet == nil,
                  !(view.window?.firstResponder is NSTextView) else { return false }
            return currentArchive?.selectedCount == 1
        }
        if isRemoteLocation {
            guard !isBrowserSuspended, view.window?.attachedSheet == nil,
                  !(view.window?.firstResponder is NSTextView) else { return false }
            return (remoteTable?.selectedRowIndexes.count ?? 0) == 1
        }
        return !isMetadataAccessQualification && !isBrowserSuspended && !isLoading
            && view.window?.attachedSheet == nil && !(view.window?.firstResponder is NSTextView)
            && !quickLookEntries.isEmpty && (hasFileCommandFocus || quickLook.isActive)
    }

    @objc func showQuickLook(_ sender: Any?) {
        if (isRemoteLocation || isArchiveLocation) && quickLook.dismissIfVisible() { return }
        if isArchiveLocation { currentArchive?.quickLookSelection(); return }
        if isOneDriveLocation { currentOneDriveTab?.quickLookSelection(); return }
        if isDropboxLocation { currentDropboxTab?.quickLookSelection(); return }
        if isPCloudAPILocation { currentPCloudAPITab?.quickLookSelection(); return }
        if isGoogleDriveLocation { currentGoogleDriveTab?.quickLookSelection(); return }
        if isWebDAVLocation { currentWebDAVTab?.quickLookSelection(); return }
        if isS3BucketLocation { currentS3BucketTab?.quickLookSelection(); return }
        if isSeafileLocation { currentSeafileTab?.quickLookSelection(); return }
        if isKDriveAPILocation { currentKDriveAPITab?.quickLookSelection(); return }
        if isKoofrAPILocation { currentKoofrAPITab?.quickLookSelection(); return }
        if isSFTPLocation { sftpTabs[activeID]?.quickLookSelection(); return }
        if isSMBLocation { smbTabs[activeID]?.quickLookSelection(); return }
        quickLook.toggle()
    }
}
