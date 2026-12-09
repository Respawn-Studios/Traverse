import AppKit
import ExplorerCore
import Combine

/// Existing sidebar composition, persistence and native drag integration.
@MainActor extension BrowserViewController {
    func connectSidebarLayout() {
        var previous = sidebarLayoutOwner.preferences
        sidebarLayoutOwner.$preferences.dropFirst().sink { [weak self] next in
            let orderingChanged = !previous.hasSameOrdering(as: next)
            previous = next
            Task { @MainActor [weak self] in
                guard let self else { return }
                if orderingChanged { rebuildSidebar(coalescingLocalLayoutPublication: true) }
                else { sidebarLayout.restoreExpansion() }
            }
        }.store(in: &subscriptions)
        sidebarLayoutOwner.$status.sink { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, !isBrowserSuspended, !value.isEmpty, sidebarLayoutOwner.status == value else { return }
                status.stringValue = value
            }
        }.store(in: &subscriptions)
        sidebarLayoutOwner.restoreIfNeeded()
        sidebarCustomization.restoreIfNeeded()
        sidebarCustomization.$preferences.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isBrowserSuspended else { return }
                self.rebuildSidebar()
                self.updateMaterialSurfaces()
                self.applySidebarCustomizationAppearance()
            }
        }.store(in: &subscriptions)
        outline.onEmptySpaceMenu = { [weak self] in
            guard let self else { return nil }
            let menu = NSMenu(title: "Sidebar")
            menu.addItem(BrowserMenus.item("Customize Sidebar…", #selector(BrowserViewController.showSidebarCustomization(_:)), target: self))
            return menu
        }
        // Run AFTER dragDrop.configureDestinationViews, which currently replaces
        // the registered list. Preserve every existing file/archive drag type.
        var types = outline.registeredDraggedTypes
        if !types.contains(BrowserSidebarLayoutDragCoordinator.pasteboardType) {
            types.append(BrowserSidebarLayoutDragCoordinator.pasteboardType)
        }
        outline.registerForDraggedTypes(types)
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        outline.onSidebarLayoutMenu = { [weak self] node, existing in
            guard let self else { return existing }
            let menu: NSMenu?
            if node.group && self.sidebarLayout.section(for: node) == .locations { menu = BrowserMenus.locationsMenu(target: self) }
            else if node.group && self.sidebarLayout.section(for: node) == .servers { menu = self.networkCategoryMenu() }
            else if node.action == .openTrash { menu = self.trashSidebarMenu() }
            else if case .openFinderTag(let tagName) = node.action { menu = self.finderTagSidebarMenu(tagName) }
            else if case .openSavedGoogleDrive(let shortcut) = node.action { menu = self.savedGoogleDriveMenu(shortcut) }
            else if case .openSavedOneDrive(let shortcut) = node.action { menu = self.savedOneDriveMenu(shortcut) }
            else if case .openSavedDropbox(let shortcut) = node.action { menu = self.savedDropboxMenu(shortcut) }
            else if case .openSavedWebDAV(let shortcut) = node.action { menu = self.savedWebDAVMenu(shortcut) }
            else if case .openSavedSeafile(let shortcut) = node.action { menu = self.savedSeafileMenu(shortcut) }
            else if case .openSavedS3(let shortcut) = node.action { menu = self.savedS3Menu(shortcut) }
            else if case .openSavedKDriveAPI(let shortcut) = node.action { menu = self.savedKDriveAPIMenu(shortcut) }
            else if case .openSavedPCloudAPI(let shortcut) = node.action { menu = self.savedPCloudAPIMenu(shortcut) }
            else if case .openSavedKoofrAPI(let shortcut) = node.action { menu = self.savedKoofrAPIMenu(shortcut) }
            else if let url = node.location?.directoryURL, node.syncedDrive != nil,
                    let driveMenu = self.syncedCloudLocationMenu(url) {
                menu = driveMenu
            }
            else { menu = existing }
            return self.sidebarLayout.drag.appendAlternatives(to: menu, for: node) ?? menu
        }
        // Preserve BrowserDragDrop's existing exit callback, including its
        // transfer admission/focus cleanup, and add only expansion reconciliation.
        let existingExit = outline.onFileDragExited
        outline.onFileDragExited = { [weak self] in
            existingExit?(); self?.sidebarLayout.restoreExpansion()
        }
    }

    private func finderTagSidebarMenu(_ tagName: String) -> NSMenu {
        let menu = NSMenu(title: tagName)
        menu.autoenablesItems = false
        let openItem = BrowserMenus.item("Open “\(tagName)” Tag", #selector(openSidebarFinderTagFromMenu(_:)), target: self)
        openItem.representedObject = tagName
        menu.addItem(openItem)
        let newTabItem = BrowserMenus.item("Open Tag in New Tab", #selector(openSidebarFinderTagInNewTab(_:)), target: self)
        newTabItem.representedObject = tagName
        menu.addItem(newTabItem)
        menu.addItem(.separator())
        menu.addItem(BrowserMenus.item("New Custom Tag…", #selector(promptNewCustomFinderTag(_:)), target: self))
        if FinderTagCatalogStore.shared.isCustomTag(tagName) {
            let removeItem = BrowserMenus.item("Remove Custom Tag “\(tagName)”", #selector(removeCustomFinderTag(_:)), target: self)
            removeItem.representedObject = tagName
            menu.addItem(removeItem)
        }
        menu.addItem(.separator())
        menu.addItem(BrowserMenus.item("Customize Sidebar…", #selector(showSidebarCustomization(_:)), target: self))
        return menu
    }

    @objc private func openSidebarFinderTagFromMenu(_ sender: NSMenuItem) {
        guard let tagName = sender.representedObject as? String else { return }
        openSidebarFinderTag(tagName)
    }

    @objc private func openSidebarFinderTagInNewTab(_ sender: NSMenuItem) {
        guard let tagName = sender.representedObject as? String else { return }
        openNewTab(at: .computer)
        openSidebarFinderTag(tagName)
    }

    @objc func promptNewCustomFinderTag(_ sender: Any?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "New Custom Finder Tag"
        alert.informativeText = "Choose a name and color dot. Custom tags appear in your Sidebar and Properties."
        alert.addButton(withTitle: "Create Tag")
        alert.addButton(withTitle: "Cancel")

        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        container.frame = NSRect(x: 0, y: 0, width: 260, height: 58)

        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        nameField.placeholderString = "Tag name (e.g. Client Work)"
        let colorPopup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 24), pullsDown: false)
        for choice in FinderTagCatalogStore.colorChoices {
            let item = NSMenuItem(title: choice.name, action: nil, keyEquivalent: "")
            item.tag = choice.index
            item.image = FinderTagPalette.sidebarDotImage(for: choice.name, colorIndex: choice.index)
            colorPopup.menu?.addItem(item)
        }
        colorPopup.selectItem(withTag: 4) // Default Blue
        container.addArrangedSubview(nameField)
        container.addArrangedSubview(colorPopup)
        alert.accessoryView = container

        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let colorIndex = colorPopup.selectedTag()
            Task { @MainActor [weak self] in
                if let created = FinderTagCatalogStore.shared.addCustomTag(name: name, colorIndex: colorIndex) {
                    self?.status.stringValue = "Created custom tag “\(created.name)”."
                    self?.rebuildSidebar()
                }
            }
        }
        window.makeFirstResponder(nameField)
    }

    @objc private func removeCustomFinderTag(_ sender: NSMenuItem) {
        guard let tagName = sender.representedObject as? String else { return }
        FinderTagCatalogStore.shared.removeCustomTag(named: tagName)
        status.stringValue = "Removed custom tag “\(tagName)” from Traverse."
        rebuildSidebar()
    }

    private func networkCategoryMenu() -> NSMenu {
        let menu = NSMenu(title: "Network")
        menu.autoenablesItems = false
        let add = BrowserMenus.item("Add Connection…", #selector(addNetworkConnection(_:)), target: self)
        add.isEnabled = canAddNetworkConnection
        menu.addItem(add)
        let cloud = BrowserMenus.item("Connect to Cloud Storage…", #selector(openCloudConnectionChooser(_:)), target: self)
        cloud.isEnabled = canAddNetworkConnection
        menu.addItem(cloud)
        let folder = BrowserMenus.item("Open Cloud Folder…", #selector(openCloudFolder(_:)), target: self)
        folder.isEnabled = canOpenCloudFolder
        menu.addItem(folder)
        menu.addItem(.separator())
        menu.addItem(BrowserMenus.item("Customize Sidebar…", #selector(showSidebarCustomization(_:)), target: self))
        return menu
    }

    private func trashSidebarMenu() -> NSMenu {
        let menu = NSMenu(title: "Trash")
        menu.autoenablesItems = false
        let open = BrowserMenus.item("Open Trash", #selector(showOwnedTrash(_:)), target: self)
        open.isEnabled = canShowOwnedTrash
        menu.addItem(open)
        if TrashIndicator.isAvailable {
            let finder = BrowserMenus.item("Empty Trash in Finder…", #selector(openSidebarTrashInFinder(_:)), target: self)
            finder.toolTip = "Opens your Home Trash in Finder so you can choose Empty Trash."
            finder.isEnabled = !isBrowserSuspended
            menu.addItem(finder)
        }
        return menu
    }

    @objc private func openSidebarTrashInFinder(_ sender: Any?) {
        if !ownedTrash.openHomeTrashInFinder() { status.stringValue = "Finder couldn’t open your Home Trash." }
    }

    func sidebarLayoutPlaces(_ nodes: [SidebarNode]) -> [SidebarNode] {
        guard nodes.count == SidebarPlace.allCases.count || nodes.isEmpty else { return nodes }
        return sidebarLayoutRows(zip(nodes, SidebarPlace.allCases).map {
            .init(node: $0.0, id: .stored(.place($0.1)))
        }, in: .places)
    }
    func sidebarLayoutFolderPins(_ root: SidebarNode) -> SidebarNode {
        sidebarLayout.bindRoot(root, to: .pinnedFolders)
        let children = root.children ?? []
        let values = children.compactMap { node -> BrowserSidebarLayoutAdapter.Row? in
            pinnedSidebar.id(for: node).map { .init(node: node, id: .folderPin($0)) }
        }
        guard values.count == children.count else { return root }
        root.children = sidebarLayoutRows(values, in: .pinnedFolders)
        return root
    }
    func sidebarLayoutConnectionPins(_ root: SidebarNode) -> SidebarNode {
        sidebarLayout.bindRoot(root, to: .pinnedConnections)
        let children = root.children ?? []
        let values = children.compactMap { node -> BrowserSidebarLayoutAdapter.Row? in
            node.remotePin.map { .init(node: node, id: .connectionPin($0)) }
        }
        guard values.count == children.count else { return root }
        root.children = sidebarLayoutRows(values, in: .pinnedConnections)
        return root
    }
    func sidebarLayoutRemembered(_ root: SidebarNode) -> SidebarNode {
        sidebarLayout.bindRoot(root, to: .rememberedFolders)
        let known = Set(folderAccess.locations.filter(\.isRemembered).map(\.id))
        let children = root.children ?? []
        let values = children.compactMap { node -> BrowserSidebarLayoutAdapter.Row? in
            guard let id = rememberedFolderSidebar.referenceID(for: node),
                  let reference = rememberedFolders.first(where: { $0.id == id }) else { return nil }
            return .init(node: node, id: BrowserSidebarLayoutAdapter.referenceID(reference, rememberedIDs: known))
        }
        guard values.count == children.count else { return root }
        root.children = sidebarLayoutRows(values, in: .rememberedFolders)
        return root
    }
    func sidebarLayoutVolumes(_ nodes: [SidebarNode]) -> [SidebarNode] {
        guard nodes.count == volumes.count else { return nodes }
        let cached = operationCoordinator.drives.volumes
        return sidebarLayoutRows(zip(nodes, volumes).map {
            .init(node: $0.0, id: BrowserSidebarLayoutAdapter.volumeID($0.1, cached: cached))
        }, in: .locations)
    }
    func sidebarLayoutServers(_ nodes: [SidebarNode], values: [BrowserConnectedLocation], saved: [WorkspaceConnectionBookmark] = []) -> [SidebarNode] {
        guard nodes.count == values.count + saved.count else { return nodes }
        let identities = BrowserSidebarLayoutAdapter.serverRowIDs(live: values, saved: saved)
        return sidebarLayoutRows(zip(nodes, identities).map { .init(node: $0.0, id: $0.1) }, in: .servers)
    }
    private func sidebarLayoutRows(_ values: [BrowserSidebarLayoutAdapter.Row], in section: SidebarLayoutSection) -> [SidebarNode] {
        do { return try sidebarLayout.bindRows(values, in: section) }
        catch {
            // Render the existing observations honestly, with reordering
            // unavailable, rather than hiding rows or inventing an identity.
            status.stringValue = "Sidebar ordering is unavailable for this observation. Existing rows remain visible."
            return values.map(\.node)
        }
    }
    func sidebarLayoutOrderRoots() {
        do { sidebarRoots = try sidebarLayout.orderedRoots(sidebarRoots) }
        catch { status.stringValue = "Sidebar category order could not be applied. Existing rows remain visible." }
    }
    func sidebarLayoutView(_ existing: NSView, for node: SidebarNode) -> NSView {
        guard sidebarLayout.subject(for: node) != nil else { return existing }
        return BrowserSidebarNameView(content: existing, node: node, outline: outline,
                                      coordinator: sidebarLayout.drag)
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? SidebarNode else { return nil }
        return sidebarLayout.drag.pasteboardWriter(for: node, in: outlineView)
    }
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        sidebarLayout.drag.willBegin(session, outline: outlineView, items: draggedItems)
    }
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        sidebarLayout.drag.ended(session)
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SidebarNode else { return }
        sidebarLayout.disclosureChanged(node, expanded: true)
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SidebarNode else { return }
        sidebarLayout.disclosureChanged(node, expanded: false)
    }

    /// `nil` alone means an ordinary file/archive drag may use the existing
    /// destination path. An invalid internal drag returns `.some([])`/false.
    func sidebarLayoutValidateDrop(_ info: any NSDraggingInfo, outline: NSOutlineView,
                                   item: Any?, childIndex: Int) -> NSDragOperation? {
        guard sidebarLayout.drag.containsInternalType(info) else { return nil }
        return sidebarLayout.drag.validate(info, outline: outline, proposedItem: item, childIndex: childIndex)
    }
    func sidebarLayoutAcceptDrop(_ info: any NSDraggingInfo, outline: NSOutlineView,
                                 item: Any?, childIndex: Int) -> Bool? {
        guard sidebarLayout.drag.containsInternalType(info) else { return nil }
        return sidebarLayout.drag.accept(info, outline: outline, item: item, childIndex: childIndex)
    }
}
