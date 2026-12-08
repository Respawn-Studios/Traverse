import AppKit
import LocalStorage
import ExplorerCore
import QuartzCore

/// A view of supplied volume observations. It never queries volumes or writes to the clipboard.
@MainActor
final class VolumeBrowserView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onOpen: ((URL) -> Void)?
    var onAccessibleActivation: (() -> Bool)?
    var onSelectionChange: (() -> Void)?
    var onCopyPath: (([URL]) -> Void)?
    var onProperties: (([URL]) -> Void)?
    var onLocationMenu: ((BrowserLocation) -> NSMenu?)?
    var onDriveMenu: ((URL) -> NSMenu?)?
    var onValidateDrop: ((NSDraggingInfo, URL) -> NSDragOperation)?
    var onAcceptDrop: ((NSDraggingInfo, URL) -> Bool)?
    var onDragExited: (() -> Void)?
    var onVisibleDestinationsChanged: (() -> Void)?
    var motion = BrowserMotionPreferences() { didSet { visibleTiles.forEach { $0.motion = motion }; connectedServers.motion = motion } }
    private var visibleBoundsObservation: BrowserNotificationObservation?
    private var clipFrameObservation: BrowserNotificationObservation?
    private var dropTarget: URL?
    var contentBackgroundIsTransparent = false {
        didSet {
            let solid = !contentBackgroundIsTransparent
            // Native color assignment can enable background drawing again.
            // Apply the requested paint policy after both colors are set.
            scrollView.backgroundColor = .controlBackgroundColor
            scrollView.contentView.backgroundColor = .controlBackgroundColor
            collectionView.backgroundColors = solid ? [.controlBackgroundColor] : [.clear]
            scrollView.drawsBackground = solid
            scrollView.contentView.drawsBackground = solid
        }
    }

    var onBack: (() -> Void)? {
        get { collectionView.onBack }
        set { collectionView.onBack = newValue; connectedServers.onBack = newValue }
    }

    var onCopy: (() -> Void)? {
        get { collectionView.onCopy }
        set { collectionView.onCopy = newValue }
    }

    let collectionView = VolumeCollectionView()
    let scrollView = NSScrollView()
    let connectedServers = ConnectedServersView(frame: .zero)
    private var showsEmptyNetworkStorage = true
    private let document = ThisMacDocumentView()
    private let heading = label("Devices and drives (0)", size: 15, weight: .medium)
    private let flow = BrowserLocationFlowLayout()
    private var volumes: [VolumeInfo] = []
    private static let itemIdentifier = NSUserInterfaceItemIdentifier("VolumeBrowserTile")

    var behavior: BrowserBehaviorPreferences {
        get { collectionView.behavior }
        set { collectionView.behavior = newValue; connectedServers.behavior = newValue }
    }

    var explorerKeysEnabled: Bool {
        get { collectionView.explorerKeysEnabled }
        set { collectionView.explorerKeysEnabled = newValue }
    }

    var selectedURLs: [URL] {
        collectionView.selectionIndexPaths.sorted { $0.item < $1.item }.compactMap {
            volumes.indices.contains($0.item) ? volumes[$0.item].url : nil
        }
    }

    var selectedCount: Int { selectedURLs.count }
    var singleSelectedVolume: VolumeInfo? {
        let selection = collectionView.selectionIndexPaths
        guard selection.count == 1, let index = selection.first?.item, volumes.indices.contains(index) else { return nil }
        return volumes[index]
    }
    var tileCount: Int { volumes.count }
    var visibleTiles: [VolumeTileItem] { collectionView.visibleItems().compactMap { $0 as? VolumeTileItem } }
    var driveHeading: NSView { heading }

    struct GridReflow {
        let drives: [ObjectIdentifier: NSPoint]
        let connections: [ObjectIdentifier: NSPoint]
    }

    func captureGridReflow() -> GridReflow? {
        guard WorkspaceReflowAnimation.isEnabled(in: self, motion: motion) else { return nil }
        let drives = WorkspaceReflowAnimation.capture(in: collectionView, relativeTo: self)
        let connections = connectedServers.captureGridReflow(relativeTo: self)
        return drives.isEmpty && connections.isEmpty ? nil : .init(drives: drives, connections: connections)
    }

    func playGridReflow(_ captured: GridReflow) {
        guard WorkspaceReflowAnimation.isEnabled(in: self, motion: motion) else { return }
        WorkspaceReflowAnimation.moveCapturedItems(in: collectionView, relativeTo: self, from: captured.drives, motion: motion)
        connectedServers.playGridReflow(captured.connections, relativeTo: self)
    }
    var visibleDropURLs: [URL] {
        collectionView.indexPathsForVisibleItems().sorted { $0.item < $1.item }.compactMap {
            guard volumes.indices.contains($0.item), volumes[$0.item].isReadOnly != true else { return nil }
            return volumes[$0.item].url
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        flow.itemSize = NSSize(width: 300, height: 76)
        flow.minimumInteritemSpacing = 12
        flow.minimumLineSpacing = 8
        flow.sectionInset = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        collectionView.collectionViewLayout = flow
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.controlBackgroundColor]
        collectionView.register(VolumeTileItem.self, forItemWithIdentifier: Self.itemIdentifier)
        collectionView.setAccessibilityLabel("Devices and drives")
        // The shared document lays out both grids explicitly. A width mask
        // would apply the document's resize delta a second time to this grid.
        collectionView.autoresizingMask = []
        collectionView.clipsToBounds = true
        collectionView.frame = NSRect(x: 0, y: 0, width: 300, height: 76)
        collectionView.onOpenSelection = { [weak self] in self?.openSelection() }
        collectionView.onSelectAll = { [weak self] in self?.selectAll() }
        collectionView.onFocusChange = { [weak self] in self?.updateSelectionAppearance() }
        collectionView.onContextMenu = { [weak self] event in self?.contextMenu(for: event) }
        collectionView.onEmptySpaceClick = { [weak self] in
            self?.clearAllSelections()
            self?.focus()
        }
        collectionView.onEscapeClear = { [weak self] in self?.clearAllSelections() }
        document.onEmptySpaceClick = { [weak self] in
            self?.clearAllSelections()
            self?.focus()
        }
        connectedServers.onDidSelectItem = { [weak self] in self?.clearDriveSelection() }
        connectedServers.onEmptyClick = { [weak self] in
            self?.clearAllSelections()
            self?.focus()
        }
        collectionView.registerForDraggedTypes([.fileURL, ArchiveMemberDragSource.pasteboardType,
            RemoteDownloadDrag.pasteboardType])
        collectionView.onValidateFileDrop = { [weak self] info in self?.validateFileDrop(info) ?? [] }
        collectionView.onAcceptFileDrop = { [weak self] info in self?.acceptFileDrop(info) ?? false }
        collectionView.onFileDragExited = { [weak self] in
            self?.setDropTarget(nil); self?.onDragExited?()
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        visibleBoundsObservation = BrowserNotificationObservation(name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView) { [weak self] _ in
            MainActor.assumeIsolated { self?.onVisibleDestinationsChanged?() }
        }
        clipFrameObservation = BrowserNotificationObservation(name: NSView.frameDidChangeNotification,
            object: scrollView.contentView) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsLayout = true }
        }

        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .controlBackgroundColor
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]
        addSubview(scrollView)
        document.addSubview(heading); document.addSubview(collectionView)
        document.addSubview(connectedServers)
        NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged(_:)),
                                               name: NSWindow.didResignKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    override var isHidden: Bool {
        didSet {
            if !isHidden {
                needsLayout = true
                layoutSubtreeIfNeeded()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !isHidden { needsLayout = true }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        scrollView.layoutSubtreeIfNeeded()
        let padding = InterfaceMetrics.points(12)
        // Reserve a constant legacy-scroller gutter so showing/hiding the vertical
        // scrollbar during status-footer height changes never shifts column counts.
        let scrollerReserve: CGFloat = scrollView.scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let contentWidth = max(1, bounds.width - scrollerReserve)
        let width = max(1, contentWidth - 2 * padding)
        flow.configure(width: width)
        let headingHeight = InterfaceMetrics.points(20)
        heading.frame = NSRect(x: padding, y: InterfaceMetrics.points(10), width: width, height: headingHeight)
        let top = heading.frame.maxY + InterfaceMetrics.points(8)
        let driveHeight = flow.contentHeight(items: volumes.count, width: width)
        collectionView.updateGridFrame(NSRect(x: padding, y: top, width: width, height: driveHeight), flow: flow, motion: motion)
        var end = max(top + driveHeight, collectionView.frame.maxY)
        if !connectedServers.isHidden {
            let serverHeight = connectedServers.preferredHeight(for: width)
            let frame = NSRect(x: padding, y: end + InterfaceMetrics.points(20), width: width, height: serverHeight)
            if connectedServers.frame != frame {
                if connectedServers.frame.height > 0, connectedServers.frame.minY != frame.minY,
                   WorkspaceReflowAnimation.isEnabled(in: connectedServers, motion: motion) {
                    let start = WorkspaceReflowAnimation.position(of: connectedServers)
                    connectedServers.frame = frame
                    WorkspaceReflowAnimation.move(connectedServers, from: start, motion: motion)
                } else {
                    WorkspaceReflowAnimation.finish(connectedServers)
                    connectedServers.frame = frame
                }
            }
            connectedServers.layoutSubtreeIfNeeded()
            end = connectedServers.frame.maxY
        }
        let wasAtTop = scrollView.contentView.bounds.origin.y <= 1
        let nextDocFrame = NSRect(x: 0, y: 0, width: contentWidth,
            height: max(scrollView.contentView.bounds.height, end + padding))
        if document.frame != nextDocFrame {
            document.frame = nextDocFrame
            if wasAtTop, scrollView.contentView.bounds.origin.y != 0 {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }
        onVisibleDestinationsChanged?()
    }
    func updateConnections(_ values: [BrowserConnectedLocation], saved: [WorkspaceConnectionBookmark] = [],
                           notice: String = "", progress: [WorkspaceConnectionBookmark: String] = [:]) {
        connectedServers.update(values, saved: saved, notice: notice, progress: progress)
        updateNetworkSection()
    }

    func updateCloudConnections(_ values: [BrowserCloudConnectionTile]) {
        connectedServers.updateCloud(values)
        updateNetworkSection()
    }

    func updateNetworkVisibility(showsWhenEmpty: Bool, expanded: Bool) {
        showsEmptyNetworkStorage = showsWhenEmpty
        connectedServers.setExpanded(expanded)
        updateNetworkSection()
    }

    private func updateNetworkSection() {
        let hidesSection = !showsEmptyNetworkStorage && connectedServers.itemCount == 0
        if hidesSection, let responder = window?.firstResponder as? NSView,
           responder.isDescendant(of: connectedServers) {
            focus()
        }
        connectedServers.isHidden = hidesSection
        needsLayout = true
    }

    func update(volumes: [VolumeInfo]) {
        let previous = self.volumes
        guard previous != volumes else { return }
        let retained = Set(selectedURLs)
        self.volumes = volumes
        if previous.map(\.id) == volumes.map(\.id) {
            for tile in visibleTiles {
                guard let index = collectionView.indexPath(for: tile)?.item, volumes.indices.contains(index),
                      previous[index] != volumes[index] else { continue }
                tile.configure(volumes[index], emphasized: selectionIsEmphasized, keepingInteraction: true)
            }
            if let dropTarget, !volumes.contains(where: { $0.url == dropTarget && $0.isReadOnly != true }) {
                setDropTarget(nil)
            }
            onVisibleDestinationsChanged?()
            return
        }
        heading.stringValue = "Devices and drives (\(volumes.count))"
        setDropTarget(nil)
        collectionView.reloadData()
        needsLayout = true
        setSelection(retained)
        onVisibleDestinationsChanged?()
    }

    func setSelection(_ urls: Set<URL>) {
        let paths = Set(volumes.indices.compactMap {
            urls.contains(volumes[$0].url) ? IndexPath(item: $0, section: 0) : nil
        })
        if !paths.isEmpty { connectedServers.clearSelection() }
        guard collectionView.selectionIndexPaths != paths else { return }
        collectionView.selectionIndexPaths = paths
        updateSelectionAppearance()
        onSelectionChange?()
    }

    func clearDriveSelection() {
        guard !collectionView.selectionIndexPaths.isEmpty else { return }
        collectionView.selectionIndexPaths = []
        updateSelectionAppearance()
        onSelectionChange?()
    }

    func clearAllSelections() {
        let hadDrives = !collectionView.selectionIndexPaths.isEmpty
        if hadDrives { collectionView.selectionIndexPaths = [] }
        connectedServers.clearSelection()
        updateSelectionAppearance()
        if hadDrives { onSelectionChange?() }
    }

    func selectAll() {
        if !volumes.isEmpty { connectedServers.clearSelection() }
        collectionView.selectionIndexPaths = Set(volumes.indices.map { IndexPath(item: $0, section: 0) })
        updateSelectionAppearance()
        onSelectionChange?()
    }

    func openSelection() {
        let selected = selectedURLs
        guard selected.count == 1, let url = selected.first else { return }
        onOpen?(url)
    }

    func focus() { window?.makeFirstResponder(collectionView) }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        volumes.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.itemIdentifier, for: indexPath)
        if let tile = item as? VolumeTileItem, volumes.indices.contains(indexPath.item) {
            tile.onOpen = { [weak self] url in self?.onOpen?(url) }
            tile.onAccessibleActivation = { [weak self, weak tile] in
                guard let self, let tile, let volume = tile.volume,
                      self.volumes.contains(where:{$0.url == volume.url}), self.collectionView.isSelectable,
                      NativeAccessibleAction.canInvoke(self) else { return false }
                return self.onAccessibleActivation?() ?? true
            }
            tile.configure(volumes[indexPath.item], emphasized: selectionIsEmphasized)
            tile.motion = motion
            tile.isDropTarget = volumes[indexPath.item].url == dropTarget
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if !indexPaths.isEmpty { connectedServers.clearSelection() }
        updateSelectionAppearance()
        onSelectionChange?()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        updateSelectionAppearance()
        onSelectionChange?()
    }

    private func destination(for info: NSDraggingInfo) -> URL? {
        let point = collectionView.convert(info.draggingLocation, from: nil)
        guard let path = collectionView.indexPathForItem(at: point), volumes.indices.contains(path.item),
              volumes[path.item].isReadOnly != true else { return nil }
        return volumes[path.item].url
    }

    private func validateFileDrop(_ info: NSDraggingInfo) -> NSDragOperation {
        guard let url = destination(for: info) else { setDropTarget(nil); return [] }
        let operation = onValidateDrop?(info, url) ?? []
        setDropTarget(operation.isEmpty ? nil : url)
        return operation
    }

    private func acceptFileDrop(_ info: NSDraggingInfo) -> Bool {
        defer { setDropTarget(nil); onDragExited?() }
        guard let url = destination(for: info) else { return false }
        return onAcceptDrop?(info, url) ?? false
    }

    private func setDropTarget(_ url: URL?) {
        guard dropTarget != url else { return }
        dropTarget = url
        for tile in visibleTiles { tile.isDropTarget = tile.volume?.url == url && url != nil }
    }

    private var selectionIsEmphasized: Bool {
        BrowserSelectionFocus.isEmphasized(in: collectionView)
    }

    private func updateSelectionAppearance() {
        for item in visibleTiles {
            item.emphasized = selectionIsEmphasized
            item.syncHoverToPointer()
        }
        connectedServers.refreshSelectionAppearance()
    }

    private func clearVisibleHoverStates() {
        for item in visibleTiles { item.clearHover() }
    }

    @objc private func windowFocusChanged(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        updateSelectionAppearance()
    }

    private func contextMenu(for event: NSEvent) -> NSMenu? {
        let point = collectionView.convert(event.locationInWindow, from: nil)
        guard let path = collectionView.indexPathForItem(at: point), volumes.indices.contains(path.item) else { return nil }
        clearVisibleHoverStates()
        connectedServers.clearSelection()
        if !collectionView.selectionIndexPaths.contains(path) {
            collectionView.selectionIndexPaths = [path]
            updateSelectionAppearance()
            onSelectionChange?()
        }
        return contextMenu(at: path)
    }
    func selectedContextMenu() -> NSMenu? {
        guard let path = collectionView.selectionIndexPaths.sorted().first, volumes.indices.contains(path.item) else { return nil }
        return contextMenu(at: path)
    }
    private func contextMenu(at path: IndexPath) -> NSMenu {
        if selectedCount == 1, let menu = onLocationMenu?(.directory(volumes[path.item].url)) { return menu }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = NSMenuItem(title: "Open", action: #selector(openContextSelection(_:)), keyEquivalent: "")
        open.target = self
        open.isEnabled = selectedCount == 1
        menu.addItem(open)
        let copy = NSMenuItem(title: "Copy Path", action: #selector(copyContextPath(_:)), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = onCopyPath != nil
        menu.addItem(copy)
        menu.addItem(.separator())
        let properties = NSMenuItem(title: "Properties…", action: #selector(showContextProperties(_:)), keyEquivalent: "")
        properties.target = self
        properties.isEnabled = onProperties != nil
        menu.addItem(properties)
        if selectedCount == 1, let url = selectedURLs.first, let actions = onDriveMenu?(url) {
            menu.addItem(.separator())
            let item = NSMenuItem(title: "Drive", action: nil, keyEquivalent: "")
            item.submenu = actions; menu.addItem(item)
        }
        return menu
    }

    @objc private func openContextSelection(_ sender: Any?) { openSelection() }
    @objc private func copyContextPath(_ sender: Any?) { onCopyPath?(selectedURLs) }
    @objc private func showContextProperties(_ sender: Any?) { onProperties?(selectedURLs) }
}

@MainActor
final class VolumeCollectionView: NSCollectionView {
    func updateGridFrame(_ layoutFrame: NSRect, flow: BrowserLocationFlowLayout, motion: BrowserMotionPreferences) {
        let sizeChanged = frame.size != layoutFrame.size
        let animate = sizeChanged && frame.width > 1
            && WorkspaceReflowAnimation.isEnabled(in: self, motion: motion)
        let before = animate ? WorkspaceReflowAnimation.positions(in: self) : [:]
        if !animate {
            for item in visibleItems() { WorkspaceReflowAnimation.finish(item.view) }
        }
        if frame != layoutFrame { frame = layoutFrame }
        if sizeChanged || flow.collectionViewContentSize.width != layoutFrame.width {
            flow.invalidateLayout()
            layoutSubtreeIfNeeded()
        }
        if animate, !before.isEmpty {
            WorkspaceReflowAnimation.moveItems(in: self, from: before, motion: motion)
        }
    }
    var onShortcut: ((NSEvent) -> Bool)?
    var onEmptySpaceClick: (() -> Void)?
    var onEscapeClear: (() -> Void)?
    private let pointerSelection = BrowserPointerSelection()
    var behavior = BrowserBehaviorPreferences.explorer { didSet { if behavior != oldValue { pointerSelection.cancel() } } }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: point, in: self) else { return }
        if indexPathForItem(at: point) == nil {
            onEmptySpaceClick?()
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: pointerSelection.begin(event, in: self, behavior: behavior,
            isEditingText: BrowserPointerSelection.isEditingText(in: self)))
    }
    override func mouseDragged(with event: NSEvent) { super.mouseDragged(with: pointerSelection.continuing(event, in: self)) }
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: pointerSelection.continuing(event, in: self)) }
    override func viewDidMoveToWindow() { pointerSelection.cancel(); super.viewDidMoveToWindow() }
    var explorerKeysEnabled: Bool {
        get { behavior == .explorer }
        set { behavior = newValue ? .explorer : .mac }
    }
    var onOpenSelection: (() -> Void)?
    var onBack: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSelectAll: (() -> Void)?
    var onFocusChange: (() -> Void)?
    var onContextMenu: ((NSEvent) -> NSMenu?)?
    var onValidateFileDrop: ((NSDraggingInfo) -> NSDragOperation)?
    var onAcceptFileDrop: ((NSDraggingInfo) -> Bool)?
    var onFileDragExited: (() -> Void)?

    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: convert(sender.draggingLocation, from: nil), in: self) else {
            onFileDragExited?(); return []
        }
        return onValidateFileDrop?(sender) ?? []
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !draggingUpdated(sender).isEmpty }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: convert(sender.draggingLocation, from: nil), in: self) else { return false }
        return onAcceptFileDrop?(sender) ?? false
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { onFileDragExited?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onFileDragExited?() }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChange?()
            DispatchQueue.main.async { [weak self] in self?.onFocusChange?() }
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        pointerSelection.cancel()
        let accepted = super.resignFirstResponder()
        if accepted {
            // AppKit changes the window's first responder after this method returns.
            DispatchQueue.main.async { [weak self] in self?.onFocusChange?() }
        }
        return accepted
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods.isEmpty {
            if event.keyCode == 53 {
                if let onEscapeClear { onEscapeClear() } else { deselectAll(nil) }
                return
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                onOpenSelection?()
                return
            }
        }
        if let onShortcut {
            if onShortcut(event) { return }
            super.keyDown(with: event); return
        }
        if let action = behavior.fileAction(for: event) {
            switch action {
            case .open: onOpenSelection?(); return
            case .back: onBack?(); return
            default: break // Drive renaming/Trash/preview are separate capabilities.
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: convert(event.locationInWindow, from: nil), in: self) else { return nil }
        if BrowserPointerSelection.isSelectionAlias(event, in: self, behavior: behavior,
            isEditingText: BrowserPointerSelection.isEditingText(in: self)) { return nil }
        return onContextMenu?(event)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func selectAll(_ sender: Any?) {
        if let onSelectAll { onSelectAll() }
        else { super.selectAll(sender) }
    }
}

@MainActor
final class VolumeTileItem: NSCollectionViewItem, NSGestureRecognizerDelegate {
    var motion = BrowserMotionPreferences() {
        didSet {
            (view as? BrowserLocationTileBackground)?.motion = motion
            usageBar.motion = motion
        }
    }
    var emphasized = false { didSet { refreshAppearance() } }
    var isDropTarget = false { didSet { refreshAppearance() } }
    var onOpen: ((URL) -> Void)?
    var onAccessibleActivation: (() -> Bool)?
    private(set) var volume: VolumeInfo?
    private let driveImage = NSImageView()
    private let nameLabel = label("", size: 13, weight: .medium)
    private let capacityLabel = label("", size: 11, color: .secondaryLabelColor)
    private let usageBar = VolumeUsageBar()

    var isHovered: Bool { (view as? BrowserLocationTileBackground)?.isHovered == true }

    func clearHover() {
        (view as? BrowserLocationTileBackground)?.setHovered(false, animated: false)
    }

    func syncHoverToPointer() {
        (view as? BrowserLocationTileBackground)?.syncHoverToPointer()
    }

    #if DEBUG
    func setHoveredForVerification(_ hovered: Bool) {
        (view as? BrowserLocationTileBackground)?.setHovered(hovered)
    }
    #endif

    override var isSelected: Bool { didSet { refreshAppearance() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet {
        refreshAppearance()
        #if DEBUG
        SelectionGestureEvidence.observe(kind: "volume", state: highlightState, committed: isSelected)
        #endif
    } }

    override func loadView() {
        let tile = BrowserLocationTileBackground()
        view = tile
        for child in [driveImage, nameLabel, usageBar, capacityLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.setAccessibilityElement(false)
            tile.addSubview(child)
        }
        driveImage.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.usesSingleLineMode = true
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        capacityLabel.lineBreakMode = .byTruncatingTail
        capacityLabel.usesSingleLineMode = true
        capacityLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            driveImage.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 12),
            driveImage.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
            driveImage.widthAnchor.constraint(equalToConstant: 40).interfaceScaled,
            driveImage.heightAnchor.constraint(equalToConstant: 40).interfaceScaled,
            nameLabel.leadingAnchor.constraint(equalTo: driveImage.trailingAnchor, constant: 12),
            nameLabel.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -12),
            nameLabel.topAnchor.constraint(equalTo: tile.topAnchor, constant: 11),
            usageBar.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            usageBar.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            usageBar.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 6),
            usageBar.heightAnchor.constraint(equalToConstant: 5).interfaceScaled,
            capacityLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            capacityLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            capacityLabel.topAnchor.constraint(equalTo: usageBar.bottomAnchor, constant: 5),
            capacityLabel.bottomAnchor.constraint(lessThanOrEqualTo: tile.bottomAnchor, constant: -10),
        ])
        tile.setAccessibilityElement(true)
        tile.setAccessibilityRole(.cell)
        tile.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Open", target: self, selector: #selector(performAccessibleOpen(_:)))
        ])
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openDoubleClicked(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.buttonMask = 1
        doubleClick.delaysPrimaryMouseButtonEvents = false
        doubleClick.delegate = self
        tile.addGestureRecognizer(doubleClick)
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: NSCollectionViewLayoutAttributes) -> NSCollectionViewLayoutAttributes {
        layoutAttributes
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        WorkspaceReflowAnimation.finish(view)
    }

    func configure(_ volume: VolumeInfo, emphasized: Bool, keepingInteraction: Bool = false) {
        _ = view
        if !keepingInteraction { (view as? BrowserLocationTileBackground)?.setHovered(false, animated: false) }
        self.volume = volume
        self.emphasized = emphasized
        nameLabel.stringValue = volume.name
        let icon: String
        let kind: String
        switch volume.kind {
        case .internalDisk: icon = "internaldrive"; kind = "Internal disk"
        case .externalDisk: icon = "externaldrive"; kind = "External disk"
        case .network: icon = "network"; kind = "Network volume"
        case .unknown: icon = "externaldrive.badge.questionmark"; kind = "Details unavailable"
        }
        driveImage.image = symbol(icon, "Drive") ?? symbol("externaldrive", "Drive")
        let capacity: String
        if let free = volume.availableBytes, let total = volume.totalBytes, total > 0, free >= 0 {
            capacity = "\(FileSizeText.string(free)) free of \(FileSizeText.string(total))"
            usageBar.fraction = min(1, max(0, 1 - Double(free) / Double(total)))
            usageBar.isHidden = false
        } else {
            capacity = "Capacity unavailable"
            usageBar.fraction = 0
            usageBar.isHidden = true
        }
        capacityLabel.stringValue = capacity
        let access = volume.isReadOnly == true ? "Read only" : volume.isReadOnly == nil ? "Access details unavailable" : ""
        let summary = [volume.name, kind, capacity, access].filter { !$0.isEmpty }.joined(separator: ", ")
        view.setAccessibilityLabel(summary)
        view.setAccessibilityHelp("Double-click to open. Volume capacities may share underlying storage.")
        view.toolTip = "\(summary)\n\(volume.url.path)\nVolume capacities may share underlying storage."
        refreshAppearance()
    }

    private func refreshAppearance() {
        guard isViewLoaded, let tile = view as? BrowserLocationTileBackground else { return }
        let selected = displaysSelection
        tile.selected = selected
        tile.emphasized = emphasized
        tile.isDropTarget = isDropTarget
        tile.setAccessibilitySelected(isSelected)
        let foreground: NSColor = selected && emphasized ? .alternateSelectedControlTextColor
            : selected ? .unemphasizedSelectedTextColor : .labelColor
        nameLabel.textColor = foreground
        capacityLabel.textColor = selected ? foreground : .secondaryLabelColor
        driveImage.contentTintColor = selected ? foreground : .secondaryLabelColor
        usageBar.selected = selected && emphasized
        tile.needsDisplay = true
    }

    @objc func performAccessibleOpen(_ action: NSAccessibilityCustomAction) -> Bool {
        // Read the current observation, rather than capture a URL from a previous reuse.
        guard let volume, let onOpen, isViewLoaded, NativeAccessibleAction.canInvoke(view),
              NativeAccessibleAction.activateWindow(view), onAccessibleActivation?() != false else { return false }
        guard self.volume?.url == volume.url, NativeAccessibleAction.canInvoke(view) else { return false }
        onOpen(volume.url)
        return true
    }

    @objc private func openDoubleClicked(_ gesture: NSClickGestureRecognizer) {
        guard gesture.state == .ended, let volume else { return }
        onOpen?(volume.url)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        // Opening a tile must leave the collection's native selection and
        // file-drop recognizers available, including the first click of a drag.
        true
    }
}

@MainActor
final class BrowserLocationTileBackground: NSView {
    var motion = BrowserMotionPreferences() { didSet { hoverOutline.removeAnimation(forKey: "hover") } }
    var selected = false {
        didSet {
            guard selected != oldValue else { return }
            if selected {
                hoverOutline.removeAnimation(forKey: "hover")
                CATransaction.begin(); CATransaction.setDisableActions(true)
                hoverOutline.opacity = 0
                CATransaction.commit()
            } else {
                syncHoverToPointer()
            }
            needsDisplay = true
        }
    }
    var emphasized = false
    var isDropTarget = false
    private(set) var isHovered = false
    private var tracking: NSTrackingArea?
    private let hoverOutline = CAShapeLayer()
    nonisolated(unsafe) private var menuEndObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        hoverOutline.fillColor = NSColor.clear.cgColor
        hoverOutline.opacity = 0
        layer?.addSublayer(hoverOutline)
        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncHoverToPointer() }
        }
    }

    deinit {
        if let menuEndObserver { NotificationCenter.default.removeObserver(menuEndObserver) }
    }

    required init?(coder: NSCoder) { nil }

    func syncHoverToPointer() {
        guard isHovered else { return }
        guard let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else {
            setHovered(false, animated: false)
            return
        }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(local) {
            setHovered(false, animated: false)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); tracking = area
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovered(false, animated: false) }
    }

    override func layout() {
        super.layout()
        refreshHoverOutline()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshHoverOutline()
    }

    func setHovered(_ hovered: Bool, animated: Bool = true) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        refreshHoverOutline()
        let destination: Float = (hovered && !selected) ? 1 : 0
        let previous = hoverOutline.presentation()?.opacity ?? hoverOutline.opacity
        hoverOutline.removeAnimation(forKey: "hover")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        hoverOutline.opacity = destination
        CATransaction.commit()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && motion.allows(.pages) && !reduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = previous; fade.toValue = destination; fade.duration = 0.14 * motion.mode.durationScale
            hoverOutline.add(fade, forKey: "hover")
        }
        if let layer {
            let lift = (hovered && motion.allows(.microAnimations) && !reduceMotion)
                ? CGFloat(-1.5 * motion.mode.distanceScale) : 0
            let targetTransform = CATransform3DMakeTranslation(0, lift, 0)
            let fromTransform = layer.presentation()?.transform ?? layer.transform
            layer.removeAnimation(forKey: "hoverLift")
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = targetTransform
            CATransaction.commit()
            if animated && motion.allows(.microAnimations) && !reduceMotion {
                let anim = CABasicAnimation(keyPath: "transform")
                anim.fromValue = fromTransform; anim.toValue = targetTransform
                anim.duration = 0.14 * motion.mode.durationScale
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(anim, forKey: "hoverLift")
            }
        }
        needsDisplay = true
    }

    private func refreshHoverOutline() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            hoverOutline.path = CGPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 8, cornerHeight: 8, transform: nil)
            hoverOutline.strokeColor = (contrast ? NSColor.labelColor : InterfaceAccent.nativeColor.withAlphaComponent(0.38)).cgColor
            hoverOutline.lineWidth = contrast ? 2 : 1
            CATransaction.commit()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if selected {
            (emphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).setFill()
            rect.fill()
        } else if isHovered {
            (dark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.055)).setFill()
            rect.fill()
        } else {
            (dark ? NSColor.white.withAlphaComponent(0.03) : NSColor.white.withAlphaComponent(0.55)).setFill()
            rect.fill()
            let strokeColor: NSColor = dark
                ? NSColor.white.withAlphaComponent(contrast ? 0.28 : 0.08)
                : NSColor.black.withAlphaComponent(contrast ? 0.28 : 0.08)
            strokeColor.setStroke()
            rect.lineWidth = 0.75
            rect.stroke()
        }
        if isDropTarget {
            FileDropAppearance.draw(rect)
        }
    }
}

/// Deterministic grid layout for This Mac drive and network-storage cards.
/// Computing exact item frames directly prevents AppKit flow-layout self-sizing
/// from widening a clicked card or wrapping sibling cards onto another row.
@MainActor
final class BrowserLocationFlowLayout: NSCollectionViewLayout {
    var itemSize = NSSize(width: 300, height: 76)
    var minimumInteritemSpacing: CGFloat = 12
    var minimumLineSpacing: CGFloat = 8
    var sectionInset = NSEdgeInsetsZero
    private var configuredWidth: CGFloat = 0
    private var cachedAttributes: [NSCollectionViewLayoutAttributes] = []
    private var cachedContentSize: NSSize = .zero

    func columns(for width: CGFloat) -> Int {
        let available = max(1, width)
        let cardWidth = min(InterfaceMetrics.points(300), available)
        let gap = InterfaceMetrics.points(12)
        return max(1, Int((available + gap) / (cardWidth + gap)))
    }

    func configure(width: CGFloat) {
        let safeWidth = max(1, width)
        let size = NSSize(width: min(InterfaceMetrics.points(300), safeWidth), height: InterfaceMetrics.points(76))
        let hGap = InterfaceMetrics.points(12)
        let vGap = InterfaceMetrics.points(8)
        let changed = itemSize != size || minimumInteritemSpacing != hGap || minimumLineSpacing != vGap
            || abs(configuredWidth - safeWidth) > 0.5
        configuredWidth = safeWidth
        itemSize = size
        minimumInteritemSpacing = hGap
        minimumLineSpacing = vGap
        if changed { invalidateLayout() }
    }

    func contentHeight(items: Int, width: CGFloat) -> CGFloat {
        guard items > 0 else { return 1 }
        let cols = columns(for: width)
        let rows = (items + cols - 1) / cols
        return CGFloat(rows) * (itemSize.height + minimumLineSpacing) - minimumLineSpacing
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else {
            cachedAttributes = []
            cachedContentSize = .zero
            return
        }
        let count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        let totalWidth = configuredWidth > 1 ? configuredWidth : max(1, collectionView.bounds.width)
        let available = max(1, totalWidth - sectionInset.left - sectionInset.right)
        let cols = columns(for: available)
        let cardWidth = min(itemSize.width, available)
        let cardHeight = itemSize.height
        var result: [NSCollectionViewLayoutAttributes] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let row = index / cols
            let col = index % cols
            let x = sectionInset.left + CGFloat(col) * (cardWidth + minimumInteritemSpacing)
            let y = sectionInset.top + CGFloat(row) * (cardHeight + minimumLineSpacing)
            let attrs = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
            attrs.frame = NSRect(x: x, y: y, width: cardWidth, height: cardHeight)
            result.append(attrs)
        }
        cachedAttributes = result
        let height = count > 0
            ? sectionInset.top + contentHeight(items: count, width: available) + sectionInset.bottom
            : 1
        cachedContentSize = NSSize(width: totalWidth, height: max(1, height))
    }

    override var collectionViewContentSize: NSSize { cachedContentSize }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let collectionView else { return false }
        return abs(collectionView.bounds.width - newBounds.width) > 0.5
            || abs(collectionView.bounds.height - newBounds.height) > 0.5
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard indexPath.section == 0, cachedAttributes.indices.contains(indexPath.item) else { return nil }
        return cachedAttributes[indexPath.item]
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        cachedAttributes.filter { $0.frame.intersects(rect) }
    }
}

/// Animate the already laid-out native view. Collection selection and drop
/// geometry continue to use the current layout while its cards move.
@MainActor enum WorkspaceReflowAnimation {
    private static let key = "workspaceReflow"

    static func isEnabled(in view: NSView, motion: BrowserMotionPreferences) -> Bool {
        motion.allows(.panes) && view.window?.isVisible == true && !view.isHiddenOrHasHiddenAncestor
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static func position(of view: NSView) -> NSPoint {
        let center = NSPoint(x: view.frame.midX, y: view.frame.midY)
        guard let layer = view.layer, let visible = layer.presentation() else { return center }
        return .init(x: center.x + visible.position.x - layer.position.x,
                     y: center.y + visible.position.y - layer.position.y)
    }

    static func positions(in collection: NSCollectionView) -> [IndexPath: NSPoint] {
        var result: [IndexPath: NSPoint] = [:]
        for item in collection.visibleItems() {
            guard let index = collection.indexPath(for: item) else { continue }
            result[index] = position(of: item.view)
        }
        return result
    }

    static func moveItems(in collection: NSCollectionView, from previous: [IndexPath: NSPoint],
                          motion: BrowserMotionPreferences) {
        for item in collection.visibleItems() {
            guard let index = collection.indexPath(for: item), let start = previous[index] else { continue }
            move(item.view, from: start, motion: motion)
        }
    }

    /// Capture before a pane reparents its collection. Resolving its final
    /// layout later still uses the same native card and its pane coordinates.
    static func capture(in collection: NSCollectionView, relativeTo reference: NSView) -> [ObjectIdentifier: NSPoint] {
        Dictionary(uniqueKeysWithValues: collection.visibleItems().compactMap { item in
            guard let host = item.view.superview else { return nil }
            return (ObjectIdentifier(item), host.convert(position(of: item.view), to: reference))
        })
    }

    static func moveCapturedItems(in collection: NSCollectionView, relativeTo reference: NSView,
                                  from previous: [ObjectIdentifier: NSPoint], motion: BrowserMotionPreferences) {
        for item in collection.visibleItems() {
            guard let start = previous[ObjectIdentifier(item)], let host = item.view.superview else { continue }
            move(item.view, from: host.convert(start, from: reference), motion: motion)
        }
    }

    static func finish(_ view: NSView) { view.layer?.removeAnimation(forKey: key) }

    /// The native collection resolves hit tests against its final layout.
    /// Ignore a pointer action while the moving tile at that point differs.
    static func matchesVisibleItems(at point: NSPoint, in collection: NSCollectionView) -> Bool {
        for item in collection.visibleItems() where item.view.layer?.animation(forKey: key) != nil {
            let frame = collection.convert(item.view.bounds, from: item.view)
            let visible = position(of: item.view)
            let apparentFrame = frame.offsetBy(dx: visible.x - item.view.frame.midX, dy: visible.y - item.view.frame.midY)
            if frame.contains(point) != apparentFrame.contains(point) { return false }
        }
        return true
    }

    static func move(_ view: NSView, from position: NSPoint, motion: BrowserMotionPreferences) {
        let offset = NSPoint(x: position.x - view.frame.midX, y: position.y - view.frame.midY)
        guard abs(offset.x) > 0.5 || abs(offset.y) > 0.5 else { finish(view); return }
        view.wantsLayer = true
        let animation = CABasicAnimation(keyPath: "position")
        animation.isAdditive = true
        animation.fromValue = NSValue(point: offset)
        animation.toValue = NSValue(point: .zero)
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.duration = 0.20 * motion.mode.durationScale
        view.layer?.add(animation, forKey: key)
    }
}

@MainActor
private final class VolumeUsageBar: NSView {
    var fraction: Double = 0 { didSet { updateFillBar(animated: oldValue != fraction) } }
    var selected = false { didSet { updateColors() } }
    var motion = BrowserMotionPreferences()
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        trackLayer.cornerRadius = 2.5
        fillLayer.cornerRadius = 2.5
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = bounds
        fillLayer.frame = NSRect(
            x: bounds.minX,
            y: bounds.minY,
            width: bounds.width * CGFloat(min(1, max(0, fraction))),
            height: bounds.height
        )
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackLayer.backgroundColor = (selected
                ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.25)
                : .quaternaryLabelColor).cgColor
            let fillColor: NSColor = selected ? .alternateSelectedControlTextColor : InterfaceAccent.nativeColor
            fillLayer.backgroundColor = fillColor.cgColor
        }
    }

    private func updateFillBar(animated: Bool) {
        let clamped = CGFloat(min(1, max(0, fraction)))
        let targetFrame = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width * clamped, height: bounds.height)
        let shouldAnimate = animated && window?.isVisible == true && bounds.width > 0
            && motion.allows(.charts) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(!shouldAnimate)
        if shouldAnimate {
            CATransaction.setAnimationDuration(0.22 * motion.mode.durationScale)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        }
        fillLayer.frame = targetFrame
        CATransaction.commit()
        updateColors()
    }
}

@MainActor private final class ThisMacDocumentView: NSView {
    var onEmptySpaceClick: (() -> Void)?
    nonisolated override var isFlipped: Bool { true }
    override func mouseDown(with event: NSEvent) {
        onEmptySpaceClick?()
        super.mouseDown(with: event)
    }
}
