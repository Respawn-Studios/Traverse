import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

extension BrowserViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { displayedEntries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard displayedEntries.indices.contains(row), let tableColumn else { return nil }
        let entry = displayedEntries[row]
        let key = tableColumn.identifier.rawValue
        let opening = key == "name" ? fileOpeningAppearance(entry) : .ordinary
        let cell = FileTableCell.view(in: tableView, column: key)
        let text: String
        switch key {
        case "name":
            let rawName = settings.showsFileExtensions || entry.kind == .directory ? entry.name : (entry.name as NSString).deletingPathExtension
            text = rawName.singleLineDisplayName
            let icon = FileIconRole.classify(name: entry.name, kind: entry.kind.rawValue)
            cell.imageView?.image = FileOpeningSymbol.image(role: icon, appearance: opening)
            cell.imageView?.contentTintColor = FileOpeningSymbol.tint(
                opening,
                directory: entry.kind == .directory,
                finderTagItems: entry.finderTagItems,
                tintTaggedFolders: settings.tintsTaggedFolders
            )
        case "modified": text = entry.modifiedAt.map { Self.dateFormatter.string(from: $0) } ?? "—"
        case "created": text = entry.createdAt.map { Self.dateFormatter.string(from: $0) } ?? "—"
        case "accessed": text = entry.accessedAt.map { Self.dateFormatter.string(from: $0) } ?? "—"
        case "extension": text = entry.filenameExtension ?? "—"
        case "kind":
            text = FileKindText.string(name: entry.name, kind: entry.kind.rawValue)
        case "size": text = entry.byteCount.map(FileSizeText.string) ?? "—"
        case "searchParent": text = entry.url.deletingLastPathComponent().path
        case "searchReason": text = metadataSearch.savedNames.reason(entry.url)
        default: text = ""
        }
        cell.textField?.usesSingleLineMode = true
        cell.textField?.maximumNumberOfLines = 1
        cell.textField?.stringValue = text
        cell.textField?.textColor = key == "name" ? .labelColor : .secondaryLabelColor
        cell.textField?.alignment = key == "size" ? .right : .left
        let isCut = cutURLs.contains(entry.url)
        if let name = cell as? FileNameCellView { decorateFilenameCell(name, for: entry, opening: opening, cut: isCut) }
        else {
            cell.toolTip = text + (isCut ? " · Cut: ready to move when pasted" : "")
            cell.setAccessibilityHelp(nil)
            cell.setAccessibilityLabel(text + (isCut ? ", cut, ready to move" : ""))
        }
        cell.alphaValue = isCut ? 0.5 : 1
        return cell
    }

    func decorateFilenameCell(_ cell: FileNameCellView, for entry: FileEntry, opening: FileOpeningAppearance, cut: Bool) {
        let git = gitControls.badge(for: entry)
        cell.showCutMarker(cut)
        cell.showNameBadge(git?.text, color: git?.semanticColor)
        cell.showFinderTagItems(settings.showsFinderTagDots ? entry.finderTagItems : [])
        let tagNote = entry.finderTags.isEmpty ? nil : "Tags: " + entry.finderTags.joined(separator: ", ")
        let details = ([cut ? "Cut: ready to move when pasted" : nil, tagNote, opening.explanation].compactMap { $0 }) + (git?.details ?? [])
        let text = cell.textField?.stringValue ?? entry.name
        if metadataSearch.isShowingResults {
            cell.toolTip = ([entry.url.path, metadataSearch.savedNames.reason(entry.url)] + details).joined(separator: "\n")
        } else if entry.kind == .directory, settings.folderSummariesEnabled {
            cell.toolTip = opening.explanation.map { text + "\n" + $0 }
        } else {
            cell.toolTip = ([entry.name] + details).joined(separator: "\n")
        }
        cell.setAccessibilityHelp(opening.explanation)
        cell.setAccessibilityLabel(([text] + details).joined(separator: ", "))
    }

    static let dateFormatter: DateFormatter = {
        let value = DateFormatter()
        value.dateStyle = .medium
        value.timeStyle = .short
        return value
    }()

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !usesFileIcons && !usesMillerColumns else { return }
        fileSelectionDidChange()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !updatingSortIndicators else { return }
        guard let descriptor = tableView.sortDescriptors.first, let field = SortField(rawValue: descriptor.key ?? "name") else { return }
        saveViewState()
        tabs[activeIndex].sort.field = field
        tabs[activeIndex].sort.ascending = descriptor.ascending
        markFolderViewOverride()
        tableView.headerView?.needsDisplay = true
        requestOrdering()
        recordBrowserSession()
    }
}

extension BrowserViewController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func rebuildSidebar(coalescingLocalLayoutPublication: Bool = false) {
        if coalescingLocalLayoutPublication && sidebarLayout.canSkipMatchingLocalProjectionNotification() { return }
        sidebarLayout.beginRebuild()
        let wasUpdating = updatingSidebarSelection
        updatingSidebarSelection = true
        defer { updatingSidebarSelection = wasUpdating; syncSidebarSelection(); dragDrop.destinationsChanged() }
        for task in sidebarTasks { task.cancel() }
        sidebarTasks = []
        let unorderedFavorites = BrowsingHome.url.map { home in [
            SidebarNode("Home", location: .directory(home), icon: "house"),
            SidebarNode("Desktop", location: .directory(home.appendingPathComponent("Desktop", isDirectory: true)), icon: "menubar.dock.rectangle"),
            SidebarNode("Documents", location: .directory(home.appendingPathComponent("Documents", isDirectory: true)), icon: "doc"),
            SidebarNode("Downloads", location: .directory(home.appendingPathComponent("Downloads", isDirectory: true)), icon: "arrow.down.circle")
        ] } ?? []
        var favorites = sidebarLayoutPlaces(unorderedFavorites)
        if OwnedTrashFeature.browseAvailable {
            favorites.append(SidebarNode("Trash", icon: "trash", children: [],
                                         detail: "Restore items moved to Trash with Traverse", action: .openTrash))
        }
        let visibleRememberedFolders = TraverseAccessPolicy.requiresFolderSelection
            ? rememberedFolders
            : rememberedFolders.filter {
                if case .unavailable = $0.state, $0.url == nil, $0.syncedDrive == nil { return false }
                return true
            }
        let remembered = sidebarLayoutRemembered(rememberedFolderSidebar.group(for: visibleRememberedFolders))
        sidebarRoots = [
            sidebarLayout.bindRoot(SidebarNode("This Mac", location: .computer, icon: "desktopcomputer", children: []), to: .computer),
            sidebarLayout.bindRoot(SidebarNode("Places", group: true, children: favorites), to: .places)
        ]
        let pinned = sidebarLayoutFolderPins(pinnedSidebar.group(controller: pinsController))
        if pinned.children?.isEmpty == false { sidebarRoots.append(pinned) }
        let remotePinned = sidebarLayoutConnectionPins(remotePinsGroup())
        if remotePinned.children?.isEmpty == false { sidebarRoots.append(remotePinned) }
        sidebarRoots.append(sidebarLayout.bindRoot(SidebarNode("Locations", group: true, children: []), to: .locations))
        presentConnectedLocations(connectedLocationSnapshot, rebuilding: true)
        if !visibleRememberedFolders.isEmpty { sidebarRoots.append(remembered) }
        updateSidebarVolumes(rebuilding: true)
        sidebarLayoutOrderRoots()
        var tagsGroup: SidebarNode?
        let customization = sidebarCustomization.preferences
        if settings.showsSidebarTags && !customization.isSectionHidden(.tags) {
            let tagNodes = FinderTagCatalogStore.shared.sidebarTags.map { tag in
                SidebarNode(tag.name, icon: "circle.fill", children: [],
                            detail: "Show items tagged \(tag.name)", action: .openFinderTag(tag.name))
            }
            let title = customization.displayTitle(for: .tags, fallback: "Tags")
            let group = SidebarNode(title, group: true, children: tagNodes)
            sidebarRoots.append(group)
            tagsGroup = group
        }
        applySidebarCustomizationToRoots()
        applySidebarCustomizationAppearance()
        outline.reloadData()
        sidebarLayout.restoreExpansion()
        if let tagsGroup { outline.expandItem(tagsGroup) }
        for root in sidebarRoots where root.group && sidebarLayout.section(for: root) == nil && root !== tagsGroup {
            if let key = root.customizationKey, key.hasPrefix("custom:"),
               let uuid = UUID(uuidString: String(key.dropFirst("custom:".count))),
               let cat = customization.customCategories.first(where: { $0.id == uuid }),
               cat.isCollapsed {
                continue
            }
            outline.expandItem(root)
        }
    }

    func buildCloudConnectionRows() -> [SidebarNode] {
        let driveApp = ApplicationGoogleDrive.shared
        let oneDriveApp = ApplicationOneDrive.shared
        let dropboxApp = ApplicationDropbox.shared
        let webDAVApp = ApplicationWebDAV.shared
        let seafileApp = ApplicationSeafile.shared
        let s3App = ApplicationS3Bucket.shared
        let kDriveApp = ApplicationKDriveAPI.shared
        let pCloudApp = ApplicationPCloudAPI.shared
        let koofrApp = ApplicationKoofrAPI.shared
        if !isControlledVerification {
            driveApp.loadSavedShortcutIfNeeded()
            oneDriveApp.loadSavedShortcutIfNeeded()
            dropboxApp.loadSavedShortcutsIfNeeded()
            webDAVApp.loadSavedShortcutsIfNeeded()
            seafileApp.loadSavedShortcutIfNeeded()
            kDriveApp.loadSavedShortcutsIfNeeded()
        }
        if !isVerificationSession {
            s3App.loadSavedShortcutsIfNeeded()
            pCloudApp.loadSavedShortcutsIfNeeded()
            koofrApp.loadSavedShortcutsIfNeeded()
        }
        let savedDriveRows = driveApp.savedShortcuts.map { shortcut in
            SidebarNode(shortcut.nickname ?? "Google Drive", icon: "cloud", children: [],
                detail: "Google Drive · Saved sign-in", action: .openSavedGoogleDrive(shortcut))
        }
        let savedOneDriveRows = oneDriveApp.savedShortcuts.map { shortcut in
            SidebarNode(shortcut.nickname ?? "OneDrive", icon: "cloud.fill", children: [],
                        detail: "OneDrive · Saved sign-in", action: .openSavedOneDrive(shortcut))
        }
        let savedDropboxRows = dropboxApp.savedShortcuts.map { shortcut in
            let title = shortcut.access == .appFolder ? "Dropbox App Folder" : "Personal Dropbox"
            return SidebarNode(shortcut.nickname ?? title, icon: "tray.full", children: [],
                detail: title + " · Saved sign-in", action: .openSavedDropbox(shortcut))
        }
        let savedWebDAVRows = webDAVApp.savedShortcuts.map { shortcut in
            let provider = shortcut.provider
            return SidebarNode(shortcut.nickname ?? provider.name, icon: "cloud", children: [],
                detail: provider.name + " · Saved sign-in", action: .openSavedWebDAV(shortcut))
        }
        let savedSeafileRows = seafileApp.savedShortcuts.map { shortcut in
            SidebarNode(shortcut.nickname ?? "Seafile", icon: "cloud", children: [],
                        detail: "Seafile · Saved sign-in", action: .openSavedSeafile(shortcut))
        }
        let savedS3Rows = s3App.savedShortcuts.map { shortcut in
            let provider = shortcut.provider.service.name
            return SidebarNode(shortcut.nickname ?? provider, icon: "externaldrive", children: [],
                detail: provider + " · Saved connection", action: .openSavedS3(shortcut))
        }
        let savedKDriveRows = kDriveApp.savedShortcuts.map { shortcut in
            SidebarNode(shortcut.nickname ?? "kDrive API", icon: "cloud", children: [], detail: "kDrive · Saved sign-in",
                action: .openSavedKDriveAPI(shortcut))
        }
        let savedPCloud = pCloudApp.shortcuts(in: self)
        let savedPCloudRows = savedPCloud.map { shortcut in
            SidebarNode(shortcut.nickname ?? "pCloud API", icon: "cloud", children: [], detail: "pCloud API · Saved sign-in",
                action: .openSavedPCloudAPI(shortcut))
        }
        let savedKoofr = koofrApp.shortcuts(in: self)
        let savedKoofrRows = savedKoofr.map { shortcut in
            SidebarNode(shortcut.nickname ?? "Koofr API", icon: "cloud", children: [], detail: "Koofr API · Saved sign-in",
                action: .openSavedKoofrAPI(shortcut))
        }
        let driveRows = googleDriveLocationRows(hidingSaved: Set(driveApp.savedShortcuts.map(\.id)))
        let cloudRows = savedDriveRows + savedOneDriveRows + savedDropboxRows + savedWebDAVRows + savedSeafileRows + savedS3Rows + driveRows
            + savedKDriveRows + savedPCloudRows + savedKoofrRows
            + cloudStorageLocationRows(hidingSavedOneDrive: Set(oneDriveApp.savedShortcuts.map(\.id)),
                hidingSavedDropbox: dropboxApp.savedShortcuts, hidingSavedWebDAV: webDAVApp.savedShortcuts,
                hidingSavedSeafile: seafileApp.savedShortcuts, hidingSavedS3: s3App.savedShortcuts,
                hidingSavedKDrive: kDriveApp.savedShortcuts, hidingSavedPCloud: savedPCloud, hidingSavedKoofr: savedKoofr)
        volumeBrowser.updateCloudConnections(cloudRows.compactMap { row in
            let target: BrowserCloudConnectionTile.Target?
            switch row.action {
            case .openSavedGoogleDrive(let shortcut): target = .savedGoogleDrive(shortcut)
            case .openSavedOneDrive(let shortcut): target = .savedOneDrive(shortcut)
            case .openSavedDropbox(let shortcut): target = .savedDropbox(shortcut)
            case .openSavedWebDAV(let shortcut): target = .savedWebDAV(shortcut)
            case .openSavedSeafile(let shortcut): target = .savedSeafile(shortcut)
            case .openSavedS3(let shortcut): target = .savedS3(shortcut)
            case .openSavedKDriveAPI(let shortcut): target = .savedKDriveAPI(shortcut)
            case .openSavedPCloudAPI(let shortcut): target = .savedPCloudAPI(shortcut)
            case .openSavedKoofrAPI(let shortcut): target = .savedKoofrAPI(shortcut)
            default: target = row.location.map(BrowserCloudConnectionTile.Target.live)
            }
            return target.map { BrowserCloudConnectionTile(target: $0, name: row.title,
                detail: row.detail ?? "Connected", syncedDrive: row.syncedDrive) }
        })
        return cloudRows
    }

    func updateSidebarVolumes(rebuilding: Bool = false) {
        let wasUpdating = updatingSidebarSelection
        updatingSidebarSelection = true
        defer { updatingSidebarSelection = wasUpdating; if !rebuilding { syncSidebarSelection(); dragDrop.destinationsChanged() } }
        let observedNodes = volumes.map { volume in
            SidebarNode(volume.name, location: .directory(volume.url),
                        icon: volume.kind == .network ? "network" : volume.kind == .internalDisk ? "internaldrive" : "externaldrive")
        }
        let unavailable = workspace?.initialVolumeObservationUnavailable == true
            ? [SidebarNode("Locations unavailable. Open This Mac and Refresh to retry",
                           icon: "exclamationmark.triangle", children: [])] : []
        if let group = sidebarLayout.root(for: .locations) ?? sidebarRoots.first(where: { $0.title == "Locations" && $0.group }) {
            group.children = sidebarLayoutVolumes(observedNodes) + unavailable
            if !rebuilding { outline.reloadItem(group, reloadChildren: true) }
        }
        updateNetworkSidebarGroup(rebuilding: rebuilding)
        if !rebuilding { sidebarLayout.restoreExpansion() }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? SidebarNode else { return sidebarRoots.count }
        return item.children?.count ?? 1
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else { return sidebarRoots[index] }
        if node.children == nil { loadSidebarChildren(node) }
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        if node.group { return !(node.children?.isEmpty ?? true) }
        guard node.location?.directoryURL != nil else { return false }
        return node.children == nil || !(node.children?.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? SidebarNode)?.group ?? false }
    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        sidebarLayout.applyingExpansion || !sidebarLayout.drag.isDragging
    }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        guard let node = item as? SidebarNode else { return nil }
        let row = BrowserSidebarRowView()
        row.acceptsPointerFeedback = self.outlineView(outlineView, shouldSelectItem: node)
        (outlineView as? BrowserSidebarOutlineView)?.configurePointerRow(row, item: node)
        return row
    }
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        // Section breathing room and the native disclosure share the same
        // row midpoint. Item rows retain their familiar compact density.
        (item as? SidebarNode)?.group == true ? InterfaceMetrics.points(24) : outlineView.rowHeight
    }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.action {
        case .openTrash: return canShowOwnedTrash
        case .openFinderTag: return true
        case .openSavedGoogleDrive: return canOpenGoogleDrive
        case .openSavedOneDrive: return canConnectOneDrive
        case .openSavedDropbox: return canConnectDropbox
        case .openSavedWebDAV: return canConnectWebDAV
        case .openSavedSeafile: return canConnectSeafile
        case .openSavedS3: return canConnectS3Bucket
        case .openSavedKDriveAPI, .openSavedPCloudAPI, .openSavedKoofrAPI: return canAddNetworkConnection
        case nil: break
        }
        return node.location != nil || node.connectionTarget != nil || node.serverBookmark != nil
            || node.remotePin != nil || rememberedFolderSidebar.referenceID(for: node) != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        if node.group {
            if let groupIcon = node.customIcon,
               let image = SidebarCustomIconStore.shared.nsImage(for: groupIcon, accessibilityDescription: node.title) {
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 5
                let iv = NSImageView(image: image)
                iv.imageScaling = .scaleProportionallyDown
                iv.contentTintColor = image.isTemplate ? (node.customTintColor ?? .secondaryLabelColor) : nil
                iv.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    iv.widthAnchor.constraint(equalToConstant: 12),
                    iv.heightAnchor.constraint(equalToConstant: 12)
                ])
                let text = label(node.title, size: 11, color: node.customTintColor ?? .secondaryLabelColor, weight: .semibold)
                row.addArrangedSubview(iv)
                row.addArrangedSubview(text)
                return sidebarLayoutView(row, for: node)
            }
            return sidebarLayoutView(label(node.title, size: 11, color: node.customTintColor ?? .secondaryLabelColor, weight: .semibold), for: node)
        }
        let id = NSUserInterfaceItemIdentifier("sidebar.location")
        let cell: SidebarLocationCell
        if let reused = outlineView.makeView(withIdentifier: id, owner: self) as? SidebarLocationCell { cell = reused }
        else { cell = SidebarLocationCell(frame: .zero); cell.identifier = id }
        let drive = node.location?.directoryURL.flatMap { root in
            operationCoordinator.drives.volumes.first { $0.url?.standardizedFileURL == root.standardizedFileURL }
        }
        let visible = drive.map { settings.showsSidebarEject && ($0.deviceKind == .externalDisk || $0.deviceKind == .diskImage) && !isSidebarEjectHidden(for: $0) } ?? false
        cell.configureEject(visible: visible, enabled: drive?.canEject == true && !operationCoordinator.drives.isBusy, action: { [weak self] in
            guard let self, let drive else { return }
            self.operationCoordinator.drives.request(drive, action: .eject, policy: self.settings.ejectNewWorkPolicy)
            self.driveStatus.show()
        })
        cell.eject.toolTip = drive?.canEject == true ? "Eject " + node.title + " after its accepted transfers finish"
            : "Eject is not available for this drive. Open Drives to see its supported actions."
        cell.eject.setAccessibilityLabel("Eject " + node.title)
        cell.eject.setAccessibilityHelp(cell.eject.toolTip)
        let trashStatus = node.action == .openTrash ? operationCoordinator.trashIndicator.status : .off
        let provider: BrowserProviderMark? = switch node.action {
        case .openSavedGoogleDrive: .googleDrive
        case .openSavedOneDrive: .oneDrive
        case .openSavedDropbox: .dropbox
        case .openSavedWebDAV(let shortcut): .webDAV(shortcut.provider)
        case .openSavedSeafile: .seafile
        case .openSavedS3(let shortcut): .objectStorage(shortcut.provider.service)
        case .openSavedKDriveAPI: .webDAV(.kDrive)
        case .openSavedPCloudAPI: .webDAV(.pCloud)
        case .openSavedKoofrAPI: .webDAV(.koofr)
        default: node.syncedDrive.map(BrowserProviderMark.synced) ?? node.location.flatMap(BrowserProviderMark.forLocation)
        }
        let customization = sidebarCustomization.preferences
        if case .openFinderTag(let tagName) = node.action {
            cell.imageView?.image = FinderTagPalette.sidebarDotImage(for: tagName)
            cell.imageView?.contentTintColor = nil
        } else if let customIcon = node.customIcon,
                  let customImage = SidebarCustomIconStore.shared.nsImage(for: customIcon, accessibilityDescription: node.title) {
            cell.imageView?.image = customImage
            if !customImage.isTemplate {
                cell.imageView?.contentTintColor = nil
            } else if let customTint = node.customTintColor {
                cell.imageView?.contentTintColor = customTint
            } else if customization.iconStyle == .colorful, case .sfSymbol(let sym) = customIcon {
                cell.imageView?.contentTintColor = SidebarCustomizationPreferences.semanticColor(for: sym)
            } else {
                cell.imageView?.contentTintColor = .secondaryLabelColor
            }
        } else if let customSymbol = node.customSymbolName, let customImage = symbol(customSymbol, node.title) {
            cell.imageView?.image = customImage
            if let customTint = node.customTintColor {
                cell.imageView?.contentTintColor = customTint
            } else if customization.iconStyle == .colorful {
                cell.imageView?.contentTintColor = SidebarCustomizationPreferences.semanticColor(for: customSymbol)
            } else {
                cell.imageView?.contentTintColor = .secondaryLabelColor
            }
        } else {
            cell.imageView?.image = node.action == .openTrash ? TrashIndicator.images[trashStatus.level]
                : provider?.image(maximumSize: 15) ?? symbol(node.icon, node.title)
            if cell.imageView?.image?.isTemplate == false {
                cell.imageView?.contentTintColor = nil
            } else if let customTint = node.customTintColor {
                cell.imageView?.contentTintColor = customTint
            } else if customization.iconStyle == .colorful {
                cell.imageView?.contentTintColor = SidebarCustomizationPreferences.semanticColor(for: node.icon)
            } else {
                cell.imageView?.contentTintColor = .secondaryLabelColor
            }
        }
        cell.configureConnecting(node.serverBookmark.map { savedServerLocations.connectingPhase(for: $0) != nil } ?? false,
            animated: settings.motion.allows(.pages))
        cell.textField?.stringValue = node.title
        cell.textField?.toolTip = node.title
        if let id = pinnedSidebar.id(for: node) {
            let state = pinsController.availability[id] == .unavailable ? "Unavailable; select to retry" : "Path shortcut; access checked when opened"
            let description = [node.detail, state].compactMap { $0 }.joined(separator: " · ")
            cell.setAccessibilityLabel(node.title + ", " + description)
            cell.toolTip = description
        } else {
            let detail = trashStatus.detail ?? node.detail
            cell.setAccessibilityLabel(node.title + (detail.map { ", " + $0 } ?? ""))
            cell.toolTip = detail ?? (node.location == nil ? node.title : nil)
        }
        return sidebarLayoutView(cell, for: node)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !updatingSidebarSelection, outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? SidebarNode else { return }
        let fromMouse = NSApp.currentEvent.map { $0.type == .leftMouseDown || $0.type == .leftMouseUp } == true
        if let action = node.action {
            switch action {
            case .openTrash: showOwnedTrash(nil)
            case .openFinderTag(let tagName): openSidebarFinderTag(tagName)
            case .openSavedGoogleDrive(let shortcut):
                if ApplicationGoogleDrive.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("Google Drive") }
            case .openSavedOneDrive(let shortcut):
                if ApplicationOneDrive.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("OneDrive") }
            case .openSavedDropbox(let shortcut):
                if ApplicationDropbox.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("Dropbox") }
            case .openSavedWebDAV(let shortcut):
                if ApplicationWebDAV.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback(shortcut.provider.name) }
            case .openSavedSeafile(let shortcut):
                if ApplicationSeafile.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("Seafile") }
            case .openSavedS3(let shortcut):
                if ApplicationS3Bucket.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback(shortcut.provider.service.name) }
            case .openSavedKDriveAPI(let shortcut):
                if ApplicationKDriveAPI.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("kDrive") }
            case .openSavedPCloudAPI(let shortcut):
                if ApplicationPCloudAPI.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("pCloud") }
            case .openSavedKoofrAPI(let shortcut):
                if ApplicationKoofrAPI.shared.openSaved(shortcut, from: self) { beginCloudConnectionFeedback("Koofr") }
            }
            syncSidebarSelection()
            if fromMouse { focusBrowserContent() }
            return
        }
        if let connection = node.connectionTarget { focusConnectedLocation(connection); return }
        if let saved = node.serverBookmark { openSavedServer(saved); return }
        if let id = node.remotePin { openRemotePin(id); return }
        if let id = rememberedFolderSidebar.referenceID(for: node) {
            openRememberedFolderReference(id)
            if fromMouse { focusBrowserContent() }
            return
        }
        guard let location = node.location else { return }
        if case .googleDrive(let root) = location { focusGoogleDriveLocation(root); return }
        if location.isLiveCloudStorageRoute { focusCloudStorageLocation(location); return }
        if let url = location.directoryURL, isSyncedCloudLocation(url),
           node.syncedDrive != nil {
            if !focusCloudStorageLocation(location) { syncSidebarSelection() }
            return
        }
        navigate(to: location)
        if fromMouse { focusBrowserContent() }
    }

    func syncSidebarSelection() {
        guard !updatingSidebarSelection else { return }
        updatingSidebarSelection = true
        defer { updatingSidebarSelection = false }
        func matches(_ node: SidebarNode) -> Bool {
            if case .openFinderTag(let tagName) = node.action, let activeTag = metadataSearch.activeFinderTag {
                return tagName.caseInsensitiveCompare(activeTag) == .orderedSame
            }
            if case .openSavedGoogleDrive(let shortcut) = node.action, let tab = currentGoogleDriveTab, tab.isConnected {
                return tab.savedConnectionID == shortcut.id
            }
            if case .openSavedOneDrive(let shortcut) = node.action, let tab = currentOneDriveTab, tab.isConnected {
                return tab.savedConnectionID == shortcut.id
            }
            if case .openSavedDropbox(let shortcut) = node.action, let tab = currentDropboxTab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedWebDAV(let shortcut) = node.action, let tab = currentWebDAVTab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedSeafile(let shortcut) = node.action, let tab = currentSeafileTab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedS3(let shortcut) = node.action, let tab = currentS3BucketTab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedKDriveAPI(let shortcut) = node.action, let tab = currentKDriveAPITab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedPCloudAPI(let shortcut) = node.action, let tab = currentPCloudAPITab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if case .openSavedKoofrAPI(let shortcut) = node.action, let tab = currentKoofrAPITab, tab.isConnected {
                return tab.savedShortcut == shortcut
            }
            if let id = node.remotePin, let pin = remotePins.collection.pins.first(where: { $0.id == id }), let target = currentRemoteBookmark {
                return pin.target.kind == target.kind && pin.target.serverID == target.serverID
                    && pin.target.binding == target.binding && pin.target.relativeToHome == target.relativeToHome && pin.target.components == target.components
            }
            if case .googleDrive(let root) = node.location, case .googleDrive(let folder) = location {
                return root.browserID == folder.browserID
            }
            if let root = node.location, root.isLiveCloudStorageRoute { return root.sharesCloudConnection(with: location) }
            if let root = node.location?.directoryURL, root == cloudAvailabilityFolder?.observation?.rootURL,
               isSyncedCloudLocation(root), node.syncedDrive != nil {
                return true
            }
            if node.location == location { return true }
            guard let id = rememberedFolderSidebar.referenceID(for: node),
                  let reference = rememberedFolders.first(where: { $0.id == id }),
                  case .resolvedUnverified = reference.state, let url = reference.url else { return false }
            return location == .directory(url)
        }
        if let selected = outline.item(atRow: outline.selectedRow) as? SidebarNode, matches(selected) { return }
        if let row = (0..<outline.numberOfRows).first(where: {
            (outline.item(atRow: $0) as? SidebarNode).map(matches) ?? false
        }) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            outline.deselectAll(nil)
        }
    }

    func loadSidebarChildren(_ node: SidebarNode) {
        guard !node.loading, let url = node.location?.directoryURL else { node.children = []; return }
        guard !isBrowserSuspended, operationCoordinator.drives.offlineVolume(containing: url) == nil else {
            node.children = [SidebarNode("Drive unavailable", icon: "eject", children: [])]
            return
        }
        node.loading = true
        node.children = [SidebarNode("Loading…", icon: "clock", children: [])]
        let hidden = settings.showsHiddenFiles
        let task = Task { [weak self, weak node, fileSystem, ordering] in
            var folders: [FileEntry] = []
            var partial = false
            do {
                let lease = await self?.folderAccess.acquireAccess(to: url)
                guard !Task.isCancelled else { return }
                for try await event in fileSystem.entries(in: url, showHidden: hidden, retaining: lease) {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case .batch(let entries): folders.append(contentsOf: entries.filter { $0.kind == .directory })
                    case .finished(let issues): partial = !issues.isEmpty
                    }
                }
                let ordered = try await ordering.order(folders, sort: DirectorySort(), filter: "")
                guard let self, let node, !Task.isCancelled else { return }
                node.children = ordered.entries.map { SidebarNode($0.name, location: .directory($0.url)) }
                if partial { node.children?.append(SidebarNode("Some details unavailable", icon: "exclamationmark.circle", children: [])) }
                node.loading = false
                self.updatingSidebarSelection = true
                self.outline.reloadItem(node, reloadChildren: true)
                self.updatingSidebarSelection = false
                self.syncSidebarSelection()
                self.dragDrop.destinationsChanged()
            } catch {
                guard let self, let node, !Task.isCancelled else { return }
                node.children = [SidebarNode(self.message(for: error), icon: "exclamationmark.circle", children: [])]
                node.loading = false
                self.updatingSidebarSelection = true
                self.outline.reloadItem(node, reloadChildren: true)
                self.updatingSidebarSelection = false
                self.syncSidebarSelection()
                self.dragDrop.destinationsChanged()
            }
        }
        node.task = task
        sidebarTasks.append(task)
    }
}
