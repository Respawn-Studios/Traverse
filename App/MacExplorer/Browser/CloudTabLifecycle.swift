import AppKit
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

@MainActor
extension CloudFileListingView {
    /// Wires standard cloud table interactions (accessibility, double-click, context
    /// menu, Back/Up navigation, pane focus activation, Escape-to-stop, and status
    /// selection refresh) shared by all cloud tab controllers.
    func configureStandardCloudTable(
        accessibilityLabel: String,
        target: AnyObject,
        doubleAction: Selector,
        contextMenu: @escaping @MainActor () -> NSMenu?,
        onOpen: @escaping @MainActor () -> Void,
        onStop: @escaping @MainActor () -> Void,
        isLoading: @escaping @MainActor () -> Bool,
        currentBrowser: @escaping @MainActor () -> BrowserViewController?,
        selectionDidChange: @escaping @MainActor () -> Void
    ) {
        table.setAccessibilityLabel(accessibilityLabel)
        table.target = target
        table.doubleAction = doubleAction
        table.contextMenuProvider = contextMenu
        table.onOpen = onOpen
        table.onBack = { currentBrowser()?.goBack(nil) }
        table.onUp = { currentBrowser()?.goUp(nil) }
        table.onFocus = {
            guard let browser = currentBrowser() else { return }
            browser.workspace?.activate(browser)
        }
        table.onShortcut = { event in
            guard event.keyCode == 53, isLoading() else { return false }
            onStop()
            return true
        }
        self.selectionDidChange = selectionDidChange
    }
}

@MainActor
extension BrowserViewController {
    /// Opens a newly connected cloud tab using the standard suspension/capacity guard,
    /// view-state preservation, optional connection nickname, and sidebar refresh.
    func installCloudTab(
        location: BrowserLocation,
        nickname: String? = nil,
        register: (UUID) -> Void
    ) -> Bool {
        guard !isBrowserSuspended, canOpenBrowserTab else { return false }
        saveViewState()
        var tab = BrowserTab(location: location)
        if let nickname { tab.nameCurrentConnection(nickname) }
        register(tab.id)
        tabs.append(tab)
        activeID = tab.id
        loadLocation(animatingTab: true)
        refreshCloudStorageLocations()
        return true
    }

    /// Resets local folder loading chrome and mounts the active cloud tab view inside
    /// its dedicated host container, or clears the host when disconnected.
    func mountCloudTabView(_ owner: NSView?, in host: NSView, onMissing: () -> Void) {
        isLoading = false
        folderLoadingFeedbackTask?.cancel()
        folderLoadingFeedbackTask = nil
        overlay.isHidden = true
        guard let owner else {
            host.subviews.forEach { $0.removeFromSuperview() }
            onMissing()
            return
        }
        if owner.superview !== host {
            host.subviews.forEach { $0.removeFromSuperview() }
            owner.removeFromSuperview()
            pin(owner, inside: host)
        }
    }

    /// Updates a saved cloud connection's tab display name, tab strip, and active
    /// window title after a shortcut rename.
    func renameCloudTabDisplayName(
        matching predicate: (UUID) -> Bool,
        nickname: String?,
        for location: BrowserLocation
    ) {
        guard let index = tabs.firstIndex(where: { predicate($0.id) }) else { return }
        tabs[index].setConnectionDisplayName(nickname, for: location)
        tabStrip.update(tabs: tabs, activeID: activeID)
        if isActiveCommandPane, tabs[index].id == activeID {
            viewIfLoaded?.window?.title = "\(tabs[index].displayName) — Traverse"
        }
    }

    /// Closes a forgotten saved cloud tab, or resets the sole remaining tab to Computer.
    func closeOrResetCloudTab(matching predicate: (UUID) -> Bool, clear: (UUID) -> Void) {
        guard let tab = tabs.first(where: { predicate($0.id) }) else { return }
        if tabs.count == 1 {
            clear(tab.id)
            navigate(to: .computer)
        } else {
            closeTab(id: tab.id)
        }
    }

    /// Populates the breadcrumb bar for a cloud folder trail with a provider icon on
    /// the root segment and a consistent tooltip.
    func applyCloudBreadcrumbs(
        prefix: String? = nil,
        stops: [BrowserLocation],
        titles: [String],
        rootImage: NSImage?
    ) {
        let items = titles.enumerated().map { index, title in
            let item = NSPathControlItem()
            item.title = title
            if index == 0 { item.image = rootImage }
            return item
        }
        breadcrumbLocations = stops
        pathControl.setBreadcrumbs(items: items, locations: stops)
        pathControl.placeholderString = nil
        let joined = titles.joined(separator: " › ")
        pathControl.toolTip = prefix.map { "\($0) · \(joined)" } ?? joined
    }
}
