import AppKit
import ExplorerCore
import QuickLookUI

/// A recycled presentation of shallow observations. Visible local tiles can
/// request bounded thumbnails from a separate reader when enabled.
@MainActor
final class FileIconBrowserView: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    let collectionView = FileIconCollectionView()
    let scrollView = NSScrollView()
    private let clipView = FileIconClipView()
    private let flow = FileIconFlowLayout()
    private var entries: [FileEntry] = []
    private var indexes: [URL: Int] = [:]
    private var cut = Set<URL>()
    let thumbnails = FileIconThumbnails()
    private var showsExtensions = true
    var tintsTaggedFolders = true {
        didSet {
            guard oldValue != tintsTaggedFolders else { return }
            for item in visibleItems {
                item.tintsTaggedFolders = tintsTaggedFolders
            }
        }
    }
    var showsFullPathsInTooltips = false
    var emphasizesSelection = true {
        didSet { if emphasizesSelection != oldValue { refreshVisibleItems() } }
    }
    var openingAppearanceForEntry: ((FileEntry) -> FileOpeningAppearance)?
    var showsFolderSummaries = true {
        didSet { for item in visibleItems { if let entry = item.entry { configure(item, entry: entry) } } }
    }
    func summaryEntry(at point: NSPoint) -> FileEntry? {
        guard let path = collectionView.indexPathForItem(at: point), entries.indices.contains(path.item) else { return nil }
        return entries[path.item]
    }
    private var updatingSelection = false
    private var dropTarget: URL?
    private var thumbnailDemandScheduled = false
    private var boundsObservation: BrowserNotificationObservation?
    private var focusObservations: [BrowserNotificationObservation] = []
    private var marquee: IconCollectionMarqueeSelection?
    private var positionsBeforeReflow: [IndexPath: NSPoint]?
    private var reflowQueued = false
    var motion = BrowserMotionPreferences() {
        didSet {
            if motion != oldValue { finishReflow() }
        }
    }
    private static let itemIdentifier = NSUserInterfaceItemIdentifier("FileIconItem")
    #if DEBUG
    private(set) var snapshotReplacementCount = 0
    private(set) var fullSelectionOrderCount = 0
    #endif

    var onSelectionChange: (() -> Void)?
    var onAccessibleActivation: (() -> Bool)?
    var onVisibleEntriesChanged: (() -> Void)?
    var gitBadgeForEntry: ((FileEntry) -> GitStatusBadge?)?
    var onPasteboardWriter: ((URL) -> (any NSPasteboardWriting)?)?
    var onDragWillBegin: ((NSDraggingSession, [URL]) -> Void)?
    var onDragEnded: ((NSDraggingSession) -> Void)?
    var onValidateDrop: ((NSDraggingInfo, URL?) -> NSDragOperation)?
    var onAcceptDrop: ((NSDraggingInfo, URL?) -> Bool)?
    var onDragExited: (() -> Void)?
    var solidBackgroundColor: NSColor = .controlBackgroundColor {
        didSet { applyContentBackground() }
    }
    var contentBackgroundIsTransparent = false {
        didSet { applyContentBackground() }
    }

    private func applyContentBackground() {
        collectionView.backgroundColors = contentBackgroundIsTransparent ? [.clear] : [solidBackgroundColor]
        scrollView.backgroundColor = solidBackgroundColor
        scrollView.contentView.backgroundColor = solidBackgroundColor
        scrollView.drawsBackground = !contentBackgroundIsTransparent
        scrollView.contentView.drawsBackground = !contentBackgroundIsTransparent
        needsDisplay = true
    }

    var orderedSelectedURLs: [URL] {
        #if DEBUG
        fullSelectionOrderCount += 1
        #endif
        return collectionView.selectionIndexPaths.sorted { $0.item < $1.item }.compactMap {
            entries.indices.contains($0.item) ? entries[$0.item].url : nil
        }
    }
    var selectedCount: Int { collectionView.selectionIndexPaths.count }
    var selectedURLs: Set<URL> {
        Set(collectionView.selectionIndexPaths.compactMap {
            entries.indices.contains($0.item) ? entries[$0.item].url : nil
        })
    }

    /// Quick Look needs only the first bounded subset in display order. A
    /// bounded max-heap avoids sorting/materializing a whole Select All set.
    func orderedSelectedURLs(upTo limit: Int) -> [URL] {
        guard limit > 0 else { return [] }
        let paths = collectionView.selectionIndexPaths
        if paths.count <= limit { return orderedSelectedURLs }
        var heap: [Int] = []
        heap.reserveCapacity(limit)
        for path in paths where path.section == 0 && entries.indices.contains(path.item) {
            let index = path.item
            if heap.count < limit {
                heap.append(index)
                var child = heap.count - 1
                while child > 0 {
                    let parent = (child - 1) / 2
                    guard heap[child] > heap[parent] else { break }
                    heap.swapAt(child, parent); child = parent
                }
            } else if index < heap[0] {
                heap[0] = index
                var parent = 0
                while parent * 2 + 1 < heap.count {
                    var child = parent * 2 + 1
                    if child + 1 < heap.count && heap[child + 1] > heap[child] { child += 1 }
                    guard heap[child] > heap[parent] else { break }
                    heap.swapAt(child, parent); parent = child
                }
            }
        }
        return heap.sorted().map { entries[$0].url }
    }
    var visibleEntries: [FileEntry] {
        collectionView.indexPathsForVisibleItems().sorted { $0.item < $1.item }.compactMap {
            entries.indices.contains($0.item) ? entries[$0.item] : nil
        }
    }
    var visibleItems: [FileIconItem] { collectionView.visibleItems().compactMap { $0 as? FileIconItem } }
    var itemCount: Int { entries.count }
    var scrollOffset: Double {
        get { max(0, scrollView.contentView.bounds.origin.y + scrollView.contentView.contentInsets.top) }
        set {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, newValue) - scrollView.contentView.contentInsets.top))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        flow.itemSize = NSSize(width: 136, height: 120)
        flow.minimumInteritemSpacing = 8
        flow.minimumLineSpacing = 8
        flow.sectionInset = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        collectionView.collectionViewLayout = flow
        collectionView.dataSource = self; collectionView.delegate = self
        collectionView.isSelectable = true; collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.controlBackgroundColor]
        collectionView.register(FileIconItem.self, forItemWithIdentifier: Self.itemIdentifier)
        collectionView.setAccessibilityLabel("Files in the current folder, Icons view")
        collectionView.autoresizingMask = [.width]
        collectionView.frame = NSRect(x: 0, y: 0, width: 300, height: 120)
        collectionView.registerForDraggedTypes([.fileURL, ArchiveMemberDragSource.pasteboardType,
            RemoteDownloadDrag.pasteboardType])
        collectionView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.onSelectionAppearanceChanged = { [weak self] in self?.refreshVisibleItems() }
        collectionView.onSelectionCleared = { [weak self] in
            self?.refreshVisibleItems()
            self?.onSelectionChange?()
        }
        collectionView.onContextSelection = { [weak self] event in self?.selectContextItem(event) }
        collectionView.onValidateFileDrop = { [weak self] info in self?.validateDrop(info) ?? [] }
        collectionView.onAcceptFileDrop = { [weak self] info in self?.acceptDrop(info) ?? false }
        collectionView.onFileDragExited = { [weak self] in self?.setDropTarget(nil); self?.onDragExited?() }
        scrollView.contentView = clipView
        clipView.onWillResize = { [weak self] width in self?.prepareForClipWidth(width) }
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true; scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true; scrollView.backgroundColor = .controlBackgroundColor
        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObservation = BrowserNotificationObservation(name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibleEntriesDidChange() }
            }
        thumbnails.onImage = { [weak self] entry, image in
            guard let self else { return }
            for item in visibleItems where item.entry == entry {
                if let image { item.displayThumbnail(image) }
                else { configure(item, entry: entry) }
            }
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            focusObservations.append(BrowserNotificationObservation(name: name) { [weak self] _ in
                // The observation wrapper delivers on OperationQueue.main.
                // Recompute from our own window; do not send Notification's Any
                // payload across an actor boundary.
                MainActor.assumeIsolated { self?.refreshVisibleItems() }
            })
        }
        pin(scrollView, inside: self)
        let selection = IconCollectionMarqueeSelection(collectionView: collectionView, scrollView: scrollView, parent: self) { [weak self] in
            self?.refreshVisibleItems()
            self?.onSelectionChange?()
        }
        marquee = selection
        collectionView.marquee = selection
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = max(1, scrollView.contentView.bounds.width)
        if abs(collectionView.frame.width - width) > 0.5 {
            collectionView.setFrameSize(NSSize(width: width, height: collectionView.frame.height))
            flow.invalidateLayout()
        }
        marquee?.layout()
        visibleEntriesDidChange()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        marquee?.bindWindow()
        visibleEntriesDidChange()
    }

    private func prepareForClipWidth(_ width: CGFloat) {
        let previous = flow.columns(forClipWidth: clipView.bounds.width)
        let next = flow.columns(forClipWidth: width)
        if positionsBeforeReflow == nil, previous > 0, next > 0, previous != next,
           WorkspaceReflowAnimation.isEnabled(in: collectionView, motion: motion) {
            positionsBeforeReflow = WorkspaceReflowAnimation.positions(in: collectionView)
            if !reflowQueued {
                reflowQueued = true
                DispatchQueue.main.async { [weak self] in self?.presentReflow() }
            }
        }
        flow.prepareForClipWidth(width)
    }

    private func presentReflow() {
        reflowQueued = false
        guard let positionsBeforeReflow else { return }
        self.positionsBeforeReflow = nil
        guard WorkspaceReflowAnimation.isEnabled(in: collectionView, motion: motion) else { return }
        layoutSubtreeIfNeeded()
        collectionView.layoutSubtreeIfNeeded()
        WorkspaceReflowAnimation.moveItems(in: collectionView, from: positionsBeforeReflow, motion: motion)
    }

    private func finishReflow() {
        positionsBeforeReflow = nil
        collectionView.visibleItems().forEach { WorkspaceReflowAnimation.finish($0.view) }
    }

    private func visibleEntriesDidChange() {
        refreshThumbnailDemand()
        onVisibleEntriesChanged?()
    }

    private func refreshThumbnailDemand() {
        thumbnails.update(visible: isHiddenOrHasHiddenAncestor || window == nil ? [] : visibleEntries)
    }

    func updateThumbnailScope(_ scope: FileIconThumbnails.Scope?, retainingImages: Bool = false) {
        guard thumbnails.use(scope, retainingImages: retainingImages) else { return }
        for item in visibleItems { if let entry = item.entry { configure(item, entry: entry) } }
        visibleEntriesDidChange()
    }

    /// The ordering actor already builds this paired entry/index snapshot. Reuse
    /// its copy-on-write values; do not rebuild a second full index on the UI actor.
    func update(_ rows: OrderedRows, selected: Set<URL>, cut: Set<URL>, showsExtensions: Bool) {
        finishReflow()
        entries = rows.entries
        indexes = rows.rowsByURL
        self.cut = cut; self.showsExtensions = showsExtensions
        dropTarget = nil
        #if DEBUG
        snapshotReplacementCount += 1
        #endif
        updatingSelection = true
        collectionView.reloadData()
        setSelection(selected)
        updatingSelection = false
        visibleEntriesDidChange()
    }

    /// Cut/extension/selection changes affect visible tiles only. Offscreen
    /// items receive the current appearance when AppKit presents them again.
    func updateAppearance(selected: Set<URL>, cut: Set<URL>, showsExtensions: Bool) {
        self.cut = cut; self.showsExtensions = showsExtensions
        setSelection(selected)
        for item in visibleItems {
            guard let entry = item.entry else { continue }
            configure(item, entry: entry)
        }
    }

    func setSelection(_ urls: Set<URL>) {
        let wasUpdating = updatingSelection; updatingSelection = true
        collectionView.selectionIndexPaths = Set(urls.compactMap { indexes[$0].map { IndexPath(item: $0, section: 0) } })
        updatingSelection = wasUpdating
        refreshVisibleItems()
    }

    func focus() { window?.makeFirstResponder(collectionView) }
    func reveal(_ url: URL) {
        guard let index = indexes[url] else { return }
        collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .centeredVertically)
        collectionView.layoutSubtreeIfNeeded()
    }

    /// Resolve after asynchronous validation. Geometry belongs to the actual
    /// filename in the visible collection view, never a hidden table row.
    func selectionAnchor(for urls: [URL]) -> NSRect? {
        guard !urls.isEmpty, urls.allSatisfy({ indexes[$0] != nil }) else { return nil }
        if !visibleItems.contains(where: { item in item.entry.map { urls.contains($0.url) } == true }), let first = urls.first {
            reveal(first)
        }
        collectionView.layoutSubtreeIfNeeded()
        func visibleAnchor() -> NSRect? {
            guard let item = visibleItems.first(where: { item in item.entry.map { urls.contains($0.url) } == true }) else { return nil }
            let rect = collectionView.convert(item.filenameLabel.bounds, from: item.filenameLabel).intersection(collectionView.visibleRect)
            return rect.isEmpty ? nil : rect
        }
        if let rect = visibleAnchor() { return rect }
        // A tile can intersect the viewport while its filename is clipped.
        // Bring the selected filename into view before exposing native geometry.
        guard let first = urls.first else { return nil }
        reveal(first)
        return visibleAnchor()
    }

    func inlineFilenameAnchor(for url: URL) -> (rect: NSRect, label: NSTextField)? {
        guard let rect = selectionAnchor(for: [url]),
              let item = visibleItems.first(where: { $0.entry?.url == url }) else { return nil }
        return (rect, item.filenameLabel)
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: Self.itemIdentifier, for: indexPath)
        if let cell = item as? FileIconItem, entries.indices.contains(indexPath.item) {
            let entry = entries[indexPath.item]
            configure(cell, entry: entry)
            cell.onAccessibleOpen = { [weak self] url in
                guard let self, self.indexes[url] != nil, self.collectionView.isSelectable, self.collectionView.onOpen != nil,
                      NativeAccessibleAction.canInvoke(self), NativeAccessibleAction.activateWindow(self),
                      self.onAccessibleActivation?() != false else { return false }
                guard self.indexes[url] != nil, self.collectionView.isSelectable, NativeAccessibleAction.canInvoke(self) else { return false }
                self.window?.makeFirstResponder(self.collectionView)
                self.setSelection([url]); self.onSelectionChange?(); self.collectionView.onOpen?(); return true
            }
        }
        return item
    }
    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        guard let item = item as? FileIconItem, entries.indices.contains(indexPath.item) else { return }
        configure(item, entry: entries[indexPath.item])
        if !thumbnailDemandScheduled {
            thumbnailDemandScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.thumbnailDemandScheduled = false
                self?.refreshThumbnailDemand()
            }
        }
    }
    private func configure(_ item: FileIconItem, entry: FileEntry) {
        let opening = openingAppearanceForEntry?(entry) ?? .ordinary
        item.tintsTaggedFolders = tintsTaggedFolders
        item.configure(entry, showsExtensions: showsExtensions, cut: cut.contains(entry.url), emphasized: selectionIsEmphasized,
                       openingAppearance: opening, git: gitBadgeForEntry?(entry), thumbnail: thumbnails.image(for: entry))
        if showsFullPathsInTooltips {
            item.view.toolTip = entry.url.path + (cut.contains(entry.url) ? " · Cut: ready to move when pasted" : "")
            if let explanation = opening.explanation { item.view.toolTip = (item.view.toolTip ?? entry.url.path) + "\n" + explanation }
            item.view.setAccessibilityLabel(entry.name + ", in " + entry.url.deletingLastPathComponent().path
                + (opening.explanation.map { ", " + $0 } ?? ""))
        }
        if showsFolderSummaries, entry.kind == .directory, !showsFullPathsInTooltips { item.view.toolTip = nil }
        item.isDropTarget = entry.url == dropTarget
    }

    func refreshGitBadges(at urls: Set<URL>) {
        for item in visibleItems {
            if let entry = item.entry, urls.contains(entry.url) { configure(item, entry: entry) }
        }
    }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    private func selectionChanged() {
        guard !updatingSelection else { return }
        refreshVisibleItems(); onSelectionChange?()
    }
    private var selectionIsEmphasized: Bool { emphasizesSelection && BrowserSelectionFocus.isEmphasized(in: collectionView) }
    private func refreshVisibleItems() { for item in visibleItems { item.emphasized = selectionIsEmphasized } }

    private func selectContextItem(_ event: NSEvent) {
        let point = collectionView.convert(event.locationInWindow, from: nil)
        if let path = collectionView.indexPathForItem(at: point) {
            if !collectionView.selectionIndexPaths.contains(path) { collectionView.selectionIndexPaths = [path] }
        } else { collectionView.selectionIndexPaths = [] }
        refreshVisibleItems(); onSelectionChange?()
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard entries.indices.contains(indexPath.item) else { return nil }
        return onPasteboardWriter?(entries[indexPath.item].url)
    }
    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        let urls = indexPaths.sorted { $0.item < $1.item }.compactMap { entries.indices.contains($0.item) ? entries[$0.item].url : nil }
        guard urls.count == indexPaths.count else { return }
        onDragWillBegin?(session, urls)
    }
    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) { onDragEnded?(session) }

    private func destination(_ info: NSDraggingInfo) -> (valid: Bool, url: URL?) {
        let point = collectionView.convert(info.draggingLocation, from: nil)
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: point, in: collectionView) else { return (false, nil) }
        guard collectionView.visibleRect.contains(point) else { return (false, nil) }
        guard let path = collectionView.indexPathForItem(at: point) else { return (true, nil) }
        guard entries.indices.contains(path.item), entries[path.item].kind == .directory else { return (false, nil) }
        return (true, entries[path.item].url)
    }
    private func validateDrop(_ info: NSDraggingInfo) -> NSDragOperation {
        let target = destination(info)
        guard target.valid else { setDropTarget(nil); return [] }
        let operation = onValidateDrop?(info, target.url) ?? []
        setDropTarget(operation.isEmpty ? nil : target.url)
        return operation
    }
    private func acceptDrop(_ info: NSDraggingInfo) -> Bool {
        defer { setDropTarget(nil); onDragExited?() }
        let target = destination(info)
        guard target.valid else { return false }
        return onAcceptDrop?(info, target.url) ?? false
    }
    private func setDropTarget(_ url: URL?) {
        guard dropTarget != url else { return }
        dropTarget = url
        for item in visibleItems { item.isDropTarget = url != nil && item.entry?.url == url }
    }
}

@MainActor
private final class FileIconClipView: NSClipView {
    var onWillResize: ((CGFloat) -> Void)?
    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width { onWillResize?(newSize.width) }
        super.setFrameSize(newSize)
    }
}

/// A collection can be resized by NSScrollView before its parent's layout
/// callback. Admit flow preparation from the actual clip allocation, keeping
/// supplied data/selection intact while a hidden or newly born pane is narrow.
@MainActor
private final class FileIconFlowLayout: NSCollectionViewFlowLayout {
    private var viewportWidth: CGFloat {
        guard let collectionView else { return 0 }
        return collectionView.enclosingScrollView?.contentView.bounds.width ?? collectionView.bounds.width
    }
    private var availableWidth: CGFloat {
        adjustedClipWidth(min(viewportWidth, collectionView?.bounds.width ?? 0))
    }
    private func adjustedClipWidth(_ proposed: CGFloat) -> CGFloat {
        var width = proposed
        if let scroll = collectionView?.enclosingScrollView, scroll.hasVerticalScroller,
           scroll.scrollerStyle == .legacy {
            // The first admitted rows can reveal a legacy scroller during
            // native preparation. Size for that allocation before asking the
            // superclass for any attributes, rather than correcting it later.
            let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            width = min(width, scroll.bounds.width - scroller)
        }
        return width
    }
    func columns(forClipWidth proposed: CGFloat) -> Int {
        let width = adjustedClipWidth(proposed) - sectionInset.left - sectionInset.right
        guard width.isFinite, width >= 16 else { return 0 }
        let spacing = minimumInteritemSpacing
        return max(1, Int((width + spacing) / (InterfaceMetrics.points(136) + spacing)))
    }
    private var canPrepareItems: Bool {
        let minimum = 16 + sectionInset.left + sectionInset.right
        return availableWidth.isFinite && availableWidth >= minimum
    }
    /// Run before NSClipView posts its frame change. NSCollectionView handles
    /// that notification by preparing immediately, before the parent's layout.
    func prepareForClipWidth(_ proposed: CGFloat) {
        let width = adjustedClipWidth(proposed)
        if width >= 16 + sectionInset.left + sectionInset.right {
            itemSize.width = min(InterfaceMetrics.points(136), max(16, width - sectionInset.left - sectionInset.right))
        }
        let context = NSCollectionViewFlowLayoutInvalidationContext()
        context.invalidateFlowLayoutDelegateMetrics = true
        context.invalidateFlowLayoutAttributes = true
        invalidateLayout(with: context)
    }
    private func admitItems() -> Bool {
        guard canPrepareItems else { return false }
        let width = min(InterfaceMetrics.points(136), max(16, availableWidth - sectionInset.left - sectionInset.right))
        if itemSize.width != width || itemSize.height != InterfaceMetrics.points(120) {
            itemSize.width = width
            itemSize.height = InterfaceMetrics.points(120)
            // A deferred section may still cache its previous per-item size.
            // Invalidate metrics as well as attributes before native prepare
            // resumes, rather than correcting the public itemSize alone.
            let context = NSCollectionViewFlowLayoutInvalidationContext()
            context.invalidateFlowLayoutDelegateMetrics = true
            context.invalidateFlowLayoutAttributes = true
            invalidateLayout(with: context)
        }
        return true
    }
    override func prepare() {
        guard admitItems() else { return }
        super.prepare()
    }
    override var collectionViewContentSize: NSSize {
        admitItems() ? super.collectionViewContentSize : NSSize(width: max(0, viewportWidth), height: 0)
    }
    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        admitItems() ? super.layoutAttributesForItem(at: indexPath) : nil
    }
    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        admitItems() ? super.layoutAttributesForElements(in: rect) : []
    }
}

@MainActor
final class FileIconCollectionView: NSCollectionView, NSMenuItemValidation {
    var onSummaryPointer: ((NSPoint?) -> Void)?
    private var summaryTracking: NSTrackingArea?
    override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        BrowserPointerSelection.isControlCopyDrag(NSEvent.modifierFlags, controlAliases: behavior.controlAliasesEnabled)
            || super.ignoreModifierKeys(for: session)
    }
    func unobstructedVisibleContentRect() -> NSRect {
        var rect = visibleRect
        if let clip = enclosingScrollView?.contentView {
            let insets = clip.contentInsets
            let clipBody = NSRect(
                x: clip.bounds.minX + insets.left,
                y: clip.bounds.minY + insets.top,
                width: max(0, clip.bounds.width - insets.left - insets.right),
                height: max(0, clip.bounds.height - insets.top - insets.bottom)
            )
            rect = rect.intersection(convert(clipBody, from: clip))
        }
        return rect.isNull ? .zero : rect
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let summaryTracking { removeTrackingArea(summaryTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); summaryTracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if let hit = window?.contentView?.hitTest(event.locationInWindow),
           !(hit === self || hit.isDescendant(of: self)) {
            onSummaryPointer?(nil)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard unobstructedVisibleContentRect().contains(local) else {
            onSummaryPointer?(nil)
            return
        }
        onSummaryPointer?(local)
    }
    override func scrollWheel(with event: NSEvent) {
        onSummaryPointer?(nil)
        super.scrollWheel(with: event)
    }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); onSummaryPointer?(nil) }
    override func reloadData() { nameClick.cancel(); marquee?.cancel(restore: false); onSummaryPointer?(nil); super.reloadData() }

    var onShortcut: ((NSEvent) -> Bool)?
    var marquee: IconCollectionMarqueeSelection?
    private var marqueeOwnsMouse = false
    private let nameClick = SelectedNameClickRename()
    var nameClickRenameEnabled: (() -> Bool)?
    private let pointerSelection = BrowserPointerSelection()
    var behavior = BrowserBehaviorPreferences.explorer { didSet { if behavior != oldValue { pointerSelection.cancel(); marquee?.cancel(restore: false) } } }
    override func mouseDown(with event: NSEvent) {
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: convert(event.locationInWindow, from: nil), in: self) else {
            nameClick.cancel()
            return
        }
        nameClick.begin(event, collection: self, enabled: nameClickRenameEnabled?() == true, action: { [weak self] in
            guard let self, commandValidation?(#selector(BrowserViewController.renameSelection(_:))) != false else { return }; onRename?()
        })
        let adapted = pointerSelection.begin(event, in: self, behavior: behavior,
            isEditingText: BrowserPointerSelection.isEditingText(in: self))
        marqueeOwnsMouse = marquee?.begin(with: adapted, behavior: behavior) == true
        if !marqueeOwnsMouse { super.mouseDown(with: adapted) }
    }
    override func mouseDragged(with event: NSEvent) {
        nameClick.cancel()
        let adapted = pointerSelection.continuing(event, in: self)
        if marqueeOwnsMouse { marquee?.drag(with: adapted, behavior: behavior) } else { super.mouseDragged(with: adapted) }
    }
    override func mouseUp(with event: NSEvent) {
        let adapted = pointerSelection.continuing(event, in: self)
        if marqueeOwnsMouse { marqueeOwnsMouse = false; marquee?.end(with: adapted, behavior: behavior) } else { super.mouseUp(with: adapted) }
    }
    override func viewDidMoveToWindow() { pointerSelection.cancel(); marquee?.bindWindow(); super.viewDidMoveToWindow() }
    var explorerKeysEnabled: Bool {
        get { behavior == .explorer }
        set { behavior = newValue ? .explorer : .mac }
    }
    var onOpen: (() -> Void)?
    var onBack: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCut: (() -> Void)?
    var onPaste: (() -> Void)?
    var onRename: (() -> Void)?
    var onTrash: (() -> Void)?
    var onPermanentDelete: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onUndo: (() -> Void)?
    var onContextSelection: ((NSEvent) -> Void)?
    var onContextMenu: ((NSEvent) -> NSMenu?)?
    var onSelectionAppearanceChanged: (() -> Void)?
    var onSelectionCleared: (() -> Void)?
    var commandValidation: ((Selector?) -> Bool)?
    weak var quickLookController: BrowserQuickLookController?
    var onValidateFileDrop: ((NSDraggingInfo) -> NSDragOperation)?
    var onAcceptFileDrop: ((NSDraggingInfo) -> Bool)?
    var onFileDragExited: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onSelectionAppearanceChanged?()
            DispatchQueue.main.async { [weak self] in self?.onSelectionAppearanceChanged?() }
        }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        pointerSelection.cancel()
        marquee?.cancel(restore: false)
        let accepted = super.resignFirstResponder()
        if accepted { DispatchQueue.main.async { [weak self] in self?.onSelectionAppearanceChanged?() } }
        return accepted
    }
    override func keyDown(with event: NSEvent) {
        nameClick.cancel()
        if event.keyCode == 53, marquee?.isArmedOrActive == true { marquee?.cancel(restore: true); return }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if (event.keyCode == 51 && modifiers == [.command, .option])
            || (event.keyCode == 117 && modifiers == .shift) {
            onPermanentDelete?()
            return
        }
        if let onShortcut {
            if onShortcut(event) { return }
            if event.keyCode == 53, modifiers.isEmpty, !selectionIndexPaths.isEmpty {
                selectionIndexPaths = []
                onSelectionCleared?()
                return
            }
            super.keyDown(with: event); return
        }
        if event.keyCode == 53, modifiers.isEmpty, !selectionIndexPaths.isEmpty {
            selectionIndexPaths = []
            onSelectionCleared?()
            return
        }
        if let action = behavior.fileAction(for: event) {
            switch action {
            case .open: onOpen?()
            case .rename: onRename?()
            case .back: onBack?()
            case .trash: onTrash?()
            case .quickLook: onQuickLook?()
            }
            return
        }
        super.keyDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard WorkspaceReflowAnimation.matchesVisibleItems(at: convert(event.locationInWindow, from: nil), in: self) else { return nil }
        if BrowserPointerSelection.isSelectionAlias(event, in: self, behavior: behavior,
            isEditingText: BrowserPointerSelection.isEditingText(in: self)) { return nil }
        if let window, window.isVisible {
            if !NSApplication.shared.isActive { NSApplication.shared.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
        }
        window?.makeFirstResponder(self)
        onContextSelection?(event)
        return onContextMenu?(event) ?? super.menu(for: event)
    }
    @objc func copy(_ sender: Any?) { if commandValidation?(#selector(copy(_:))) != false { onCopy?() } }
    @objc func cut(_ sender: Any?) { if commandValidation?(#selector(cut(_:))) != false { onCut?() } }
    @objc func paste(_ sender: Any?) { if commandValidation?(#selector(paste(_:))) != false { onPaste?() } }
    @objc func undo(_ sender: Any?) { if commandValidation?(#selector(undo(_:))) != false { onUndo?() } }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { commandValidation?(item.action) ?? true }
    // QuickLookUI's responder declarations lack UI actor annotations. AppKit
    // invokes these on the UI thread; assert that boundary synchronously.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { quickLookController?.acceptsControl == true }
    }
    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { quickLookController?.beginControl(panel) }
    }
    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { quickLookController?.endControl(panel) }
    }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onValidateFileDrop?(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { onValidateFileDrop?(sender) ?? [] }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { !(onValidateFileDrop?(sender) ?? []).isEmpty }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { onAcceptFileDrop?(sender) ?? false }
    override func draggingExited(_ sender: NSDraggingInfo?) { onFileDragExited?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onFileDragExited?() }
}

@MainActor
final class FileIconItem: NSCollectionViewItem, NSGestureRecognizerDelegate {
    private(set) var entry: FileEntry?
    let filenameLabel = label("", size: 12)
    let fileImage = NSImageView()
    let cutBadge = NSImageView()
    var onAccessibleOpen: ((URL) -> Bool)?
    var emphasized = false { didSet { refreshAppearance() } }
    var isDropTarget = false { didSet { refreshAppearance() } }
    var tintsTaggedFolders = true { didSet { if oldValue != tintsTaggedFolders { refreshAppearance() } } }
    private var isCut = false
    private(set) var hasThumbnail = false
    private var openingAppearance = FileOpeningAppearance.ordinary
    private var gitLabel: NSTextField?
    private var gitBadgeColor: NSColor?
    private var tagDots: FinderTagDotsView?
    override var isSelected: Bool { didSet { refreshAppearance() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet {
        refreshAppearance()
        #if DEBUG
        SelectionGestureEvidence.observe(kind: "file", state: highlightState, committed: isSelected)
        #endif
    } }

    override func loadView() {
        let background = FileIconBackground()
        view = background
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openFromDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.buttonMask = 1
        doubleClick.delaysPrimaryMouseButtonEvents = false
        doubleClick.delegate = self
        background.addGestureRecognizer(doubleClick)
        filenameLabel.alignment = .center
        filenameLabel.maximumNumberOfLines = 2
        filenameLabel.cell?.wraps = true
        filenameLabel.cell?.usesSingleLineMode = false
        filenameLabel.lineBreakMode = .byWordWrapping
        filenameLabel.cell?.truncatesLastVisibleLine = true
        fileImage.imageScaling = .scaleProportionallyUpOrDown
        cutBadge.image = symbol("scissors", "Cut: ready to move")
        cutBadge.contentTintColor = .secondaryLabelColor
        for child in [fileImage, filenameLabel, cutBadge] {
            child.translatesAutoresizingMaskIntoConstraints = false
            child.setAccessibilityElement(false); background.addSubview(child)
        }
        NSLayoutConstraint.activate([
            fileImage.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
            fileImage.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            fileImage.widthAnchor.constraint(equalToConstant: 48).interfaceScaled, fileImage.heightAnchor.constraint(equalToConstant: 48).interfaceScaled,
            filenameLabel.topAnchor.constraint(equalTo: fileImage.bottomAnchor, constant: 8),
            filenameLabel.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 8),
            filenameLabel.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -8),
            filenameLabel.heightAnchor.constraint(equalToConstant: 36).interfaceScaled,
            cutBadge.leadingAnchor.constraint(equalTo: fileImage.trailingAnchor, constant: -4),
            cutBadge.topAnchor.constraint(equalTo: fileImage.topAnchor, constant: -4),
            cutBadge.widthAnchor.constraint(equalToConstant: 15).interfaceScaled, cutBadge.heightAnchor.constraint(equalToConstant: 15).interfaceScaled
        ])
        background.setAccessibilityElement(true); background.setAccessibilityRole(.cell)
        background.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Open", target: self, selector: #selector(accessibleOpen(_:)))
        ])
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        WorkspaceReflowAnimation.finish(view)
        if let bg = view as? FileIconBackground {
            bg.resetHoverState()
        }
    }
    func configure(_ entry: FileEntry, showsExtensions: Bool, cut: Bool, emphasized: Bool,
                   openingAppearance: FileOpeningAppearance = .ordinary, git: GitStatusBadge? = nil, thumbnail: NSImage? = nil) {
        _ = view
        self.entry = entry; self.isCut = cut; self.openingAppearance = openingAppearance; self.emphasized = emphasized
        let rawName = showsExtensions || entry.kind == .directory ? entry.name : (entry.name as NSString).deletingPathExtension
        filenameLabel.stringValue = rawName.singleLineDisplayName
        let icon = FileIconRole.classify(name: entry.name, kind: entry.kind.rawValue)
        hasThumbnail = thumbnail != nil
        fileImage.image = thumbnail ?? FileOpeningSymbol.image(role: icon, appearance: openingAppearance)
        cutBadge.isHidden = !cut
        showGitBadge(git)
        showTagDots(entry.finderTagItems)
        view.toolTip = entry.name + (cut ? " · Cut: ready to move when pasted" : "")
        if let explanation = openingAppearance.explanation { view.toolTip = (view.toolTip ?? entry.name) + "\n" + explanation }
        if let git { view.toolTip = ([view.toolTip ?? entry.name] + git.details).joined(separator: "\n") }
        view.setAccessibilityHelp(openingAppearance.explanation ?? (entry.kind.rawValue + ". Open performs the shared browser command."))
        view.setAccessibilityLabel(entry.name + (cut ? ", cut, ready to move" : "")
            + (openingAppearance.explanation.map { ", " + $0 } ?? "")
            + (git.map { ", " + $0.details.joined(separator: ", ") } ?? ""))
        refreshAppearance()
    }

    func displayThumbnail(_ image: NSImage) {
        hasThumbnail = true
        fileImage.image = image
        refreshAppearance()
    }
    private func showGitBadge(_ badge: GitStatusBadge?) {
        guard let badge else { gitLabel?.isHidden = true; gitBadgeColor = nil; return }
        gitBadgeColor = badge.semanticColor
        if gitLabel == nil {
            let note = label("", size: 10, color: .secondaryLabelColor)
            InterfaceMetrics.setFont(note, base: .monospacedSystemFont(ofSize: 10, weight: .semibold))
            note.translatesAutoresizingMaskIntoConstraints = false
            note.setAccessibilityHidden(true)
            view.addSubview(note)
            NSLayoutConstraint.activate([
                note.trailingAnchor.constraint(equalTo: fileImage.leadingAnchor, constant: 4),
                note.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 4),
                note.topAnchor.constraint(equalTo: fileImage.topAnchor)
            ])
            gitLabel = note
        }
        gitLabel?.isHidden = false
        gitLabel?.stringValue = badge.text
    }

    private func showTagDots(_ items: [FinderTagItem]) {
        guard !items.isEmpty else {
            tagDots?.configure(items: [])
            return
        }
        if tagDots == nil {
            let dots = FinderTagDotsView()
            dots.translatesAutoresizingMaskIntoConstraints = false
            dots.setAccessibilityHidden(true)
            view.addSubview(dots)
            NSLayoutConstraint.activate([
                dots.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                dots.topAnchor.constraint(equalTo: fileImage.bottomAnchor, constant: 1)
            ])
            tagDots = dots
        }
        tagDots?.configure(items: items)
    }
    private func refreshAppearance() {
        guard isViewLoaded, let background = view as? FileIconBackground else { return }
        let selected = displaysSelection
        background.selected = selected; background.emphasized = emphasized; background.dropTarget = isDropTarget
        background.setAccessibilitySelected(isSelected)
        let text: NSColor = selected ? (emphasized ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor) : .labelColor
        filenameLabel.textColor = text
        gitLabel?.textColor = selected
            ? text
            : (gitBadgeColor ?? .secondaryLabelColor)
        fileImage.contentTintColor = hasThumbnail ? nil
            : selected ? text : FileOpeningSymbol.tint(
                openingAppearance,
                directory: entry?.kind == .directory,
                finderTagItems: entry?.finderTagItems ?? [],
                tintTaggedFolders: tintsTaggedFolders
            )
        fileImage.alphaValue = isCut ? 0.5 : 1
        filenameLabel.alphaValue = isCut ? 0.65 : 1
        background.needsDisplay = true
    }
    @objc func accessibleOpen(_ action: NSAccessibilityCustomAction) -> Bool {
        guard let entry, isViewLoaded, NativeAccessibleAction.canInvoke(view) else { return false }
        return onAccessibleOpen?(entry.url) ?? false
    }
    @objc private func openFromDoubleClick(_ gesture: NSClickGestureRecognizer) {
        guard gesture.state == .ended, let entry else { return }
        if let collection = view.enclosingScrollView?.documentView as? NSCollectionView,
           !WorkspaceReflowAnimation.matchesVisibleItems(at: gesture.location(in: collection), in: collection) { return }
        _ = onAccessibleOpen?(entry.url)
    }
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool { true }
}

@MainActor
private final class FileIconBackground: NSView {
    var selected = false
    var emphasized = false
    var dropTarget = false
    private var isHovered = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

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
        if window == nil { resetHoverState() }
    }

    func resetHoverState() {
        isHovered = false
        if let layer {
            layer.removeAnimation(forKey: "iconHoverLift")
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
        needsDisplay = true
    }

    private func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        let motion = InterfacePresentation.shared.motion
        let allowAnim = motion.allows(.microAnimations) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let layer {
            let lift = (hovered && allowAnim) ? CGFloat(-1.5 * motion.mode.distanceScale) : 0
            let target = CATransform3DMakeTranslation(0, lift, 0)
            let from = layer.presentation()?.transform ?? layer.transform
            layer.removeAnimation(forKey: "iconHoverLift")
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            if allowAnim {
                let anim = CABasicAnimation(keyPath: "transform")
                anim.fromValue = from; anim.toValue = target
                anim.duration = 0.13 * motion.mode.durationScale
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(anim, forKey: "iconHoverLift")
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        if selected {
            (emphasized ? NSColor.selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor).setFill(); path.fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.05).setFill(); path.fill()
        }
        if dropTarget { FileDropAppearance.draw(path) }
    }
}

@MainActor
final class IconCollectionMarqueeSelection: NSObject {
    private weak var collectionView: NSCollectionView?
    private weak var scrollView: NSScrollView?
    private weak var parent: NSView?
    private let onSelectionUpdated: () -> Void
    private let overlay = IconSelectionOverlay()
    private var observations: [BrowserNotificationObservation] = []
    private var timer: Timer?
    private var lastEvent: NSEvent?
    private var origin: NSPoint?
    private var pointerInWindow: NSPoint?
    private var initialIndices = IndexSet()
    private var modifiers: NSEvent.ModifierFlags = []
    private var armed = false
    private(set) var isActive = false
    var isArmedOrActive: Bool { armed || isActive }

    init(collectionView: NSCollectionView, scrollView: NSScrollView, parent: NSView,
         onSelectionUpdated: @escaping () -> Void) {
        self.collectionView = collectionView
        self.scrollView = scrollView
        self.parent = parent
        self.onSelectionUpdated = onSelectionUpdated
        super.init()
        overlay.setAccessibilityElement(false)
        parent.addSubview(overlay, positioned: .above, relativeTo: nil)
        layout()
        bindWindow()
    }

    isolated deinit { timer?.invalidate() }

    func layout() {
        guard let parent else { return }
        overlay.frame = parent.bounds
        if isActive { update() }
    }

    func bindWindow() {
        observations.removeAll()
        guard let window = overlay.window else { cancel(restore: false); return }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observations.append(BrowserNotificationObservation(name: name, object: window) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel(restore: true) }
            })
        }
        if let clipView = scrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            observations.append(BrowserNotificationObservation(name: NSView.boundsDidChangeNotification, object: clipView) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isActive else { return }
                    self.update()
                }
            })
        }
    }

    func begin(with event: NSEvent, behavior: BrowserBehaviorPreferences) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 1,
              let collectionView, let scrollView, event.window === collectionView.window,
              !scrollView.isHiddenOrHasHiddenAncestor else { return false }
        let initialModifiers = BrowserPointerSelection.modifiers(event.modifierFlags, behavior: behavior)
        guard !initialModifiers.contains(.control) else { return false }
        let clip = scrollView.contentView
        guard clip.bounds.contains(clip.convert(event.locationInWindow, from: nil)) else { return false }
        let point = collectionView.convert(event.locationInWindow, from: nil)
        guard collectionView.indexPathForItem(at: point) == nil else { return false }
        finish(restore: false)
        origin = point
        pointerInWindow = event.locationInWindow
        lastEvent = event
        initialIndices = IndexSet(collectionView.selectionIndexPaths.map(\.item))
        modifiers = initialModifiers.intersection(.deviceIndependentFlagsMask)
        armed = true
        if let parent, overlay.superview === parent, parent.subviews.last !== overlay {
            parent.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
        collectionView.window?.makeFirstResponder(collectionView)
        return true
    }

    func drag(with event: NSEvent, behavior: BrowserBehaviorPreferences) {
        guard armed, let origin, let collectionView, event.window === collectionView.window else { cancel(restore: false); return }
        let point = collectionView.convert(event.locationInWindow, from: nil)
        if !isActive {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 3 else { return }
            isActive = true
            startAutoscroll()
        }
        pointerInWindow = event.locationInWindow
        lastEvent = event
        modifiers = BrowserPointerSelection.modifiers(event.modifierFlags, behavior: behavior).intersection(.deviceIndependentFlagsMask)
        update()
    }

    func end(with event: NSEvent, behavior: BrowserBehaviorPreferences) {
        guard armed else { return }
        if isActive {
            pointerInWindow = event.locationInWindow
            lastEvent = event
            modifiers = BrowserPointerSelection.modifiers(event.modifierFlags, behavior: behavior).intersection(.deviceIndependentFlagsMask)
            update()
        } else if !modifiers.contains(.shift), !modifiers.contains(.command), let collectionView {
            if !collectionView.selectionIndexPaths.isEmpty {
                collectionView.selectionIndexPaths = []
                onSelectionUpdated()
            }
        }
        finish(restore: false)
    }

    func cancel(restore: Bool) { finish(restore: restore) }

    private func startAutoscroll() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, let event = self.lastEvent, let collectionView = self.collectionView, let scrollView = self.scrollView else {
                    self?.cancel(restore: false)
                    return
                }
                if collectionView.autoscroll(with: event) {
                    self.update()
                } else if let pointerInWindow = self.pointerInWindow {
                    let clipView = scrollView.contentView
                    let body = clipView.bounds
                    let local = clipView.convert(pointerInWindow, from: nil)
                    let edgeZone: CGFloat = 28
                    var deltaY: CGFloat = 0
                    if local.y < body.minY + edgeZone, local.y >= body.minY - 8 {
                        deltaY = -max(4, (body.minY + edgeZone - local.y) * 0.45)
                    } else if local.y > body.maxY - edgeZone, local.y <= body.maxY + 8 {
                        deltaY = max(4, (local.y - (body.maxY - edgeZone)) * 0.45)
                    }
                    if deltaY != 0 {
                        let maxY = max(0, collectionView.bounds.height - body.height)
                        let nextY = min(maxY, max(0, body.origin.y + deltaY))
                        if abs(nextY - body.origin.y) > 0.5 {
                            clipView.scroll(to: NSPoint(x: body.origin.x, y: nextY))
                            scrollView.reflectScrolledClipView(clipView)
                            self.update()
                        }
                    }
                }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func update() {
        guard isActive, let origin, let pointerInWindow, let collectionView, let scrollView else { return }
        let point = collectionView.convert(pointerInWindow, from: nil)
        let docRect = NSRect(x: min(origin.x, point.x), y: min(origin.y, point.y),
                             width: max(1, abs(point.x - origin.x)), height: max(1, abs(point.y - origin.y)))
        let attrs = collectionView.collectionViewLayout?.layoutAttributesForElements(in: docRect) ?? []
        let intersected = IndexSet(attrs.compactMap {
            $0.representedElementCategory == .item && $0.frame.intersects(docRect) ? $0.indexPath?.item : nil
        })
        let targetIndices = TableMarqueeSelection.selection(base: initialIndices, intersected: intersected, modifiers: modifiers)
        let targetPaths = Set(targetIndices.map { IndexPath(item: $0, section: 0) })
        if targetPaths != collectionView.selectionIndexPaths {
            collectionView.selectionIndexPaths = targetPaths
            onSelectionUpdated()
        }
        let a = collectionView.convert(origin, to: overlay)
        let b = collectionView.convert(point, to: overlay)
        let clip = scrollView.contentView.convert(scrollView.contentView.bounds, to: overlay)
        let rect = NSRect(x: min(a.x, b.x), y: min(a.y, b.y),
                          width: max(1, abs(b.x - a.x)), height: max(1, abs(b.y - a.y))).intersection(clip)
        overlay.rectangle = (rect.isNull || rect.isEmpty) ? nil : rect
    }

    private func finish(restore: Bool) {
        let shouldRestore = restore && isActive
        isActive = false
        armed = false
        timer?.invalidate()
        timer = nil
        overlay.rectangle = nil
        if shouldRestore, let collectionView {
            collectionView.selectionIndexPaths = Set(initialIndices.map { IndexPath(item: $0, section: 0) })
            onSelectionUpdated()
        }
        origin = nil
        pointerInWindow = nil
        lastEvent = nil
        initialIndices = []
    }
}

@MainActor
private final class IconSelectionOverlay: NSView {
    var rectangle: NSRect? { didSet { needsDisplay = true } }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.zPosition = 1000
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let rectangle, !rectangle.isNull, !rectangle.isEmpty else { return }
        let path = NSBezierPath(roundedRect: rectangle.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
        InterfaceAccent.nativeColor.withAlphaComponent(0.16).setFill()
        path.fill()
        InterfaceAccent.nativeColor.withAlphaComponent(0.85).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
