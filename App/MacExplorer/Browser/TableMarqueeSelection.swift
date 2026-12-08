import AppKit
import ExplorerCore

/// One selection owner for the leading gutter and empty table body. Native row
/// file dragging stays with the table; the overlay never participates in hit testing.
@MainActor final class TableMarqueeSelection: NSObject {
    private weak var table: NSTableView?, scroll: NSScrollView?, parent: NSView?
    private let revision: () -> UInt64
    private let pointerBehavior: () -> BrowserBehaviorPreferences
    private let eligibleRows: (IndexSet) -> IndexSet
    private let margin = TableSelectionMargin(), overlay = TableSelectionOverlay()
    private var observations: [BrowserNotificationObservation] = []
    private var timer: Timer?, lastEvent: NSEvent?
    private var pointerInWindow: NSPoint?
    private var origin: NSPoint?, initial = IndexSet(), modifiers: NSEvent.ModifierFlags = []
    private var clickedRow: Int?
    private var admittedRevision: UInt64 = 0
    private(set) var active = false
    private var armed = false
    var isArmedOrActive: Bool { armed || active }
    #if DEBUG
    private(set) var gestureBegins = 0, liveSelectionChanges = 0
    private(set) var nonEmptyBandUpdates = 0
    private(set) var lastBandSize = NSSize.zero
    #endif
    var onBegin: (() -> Void)?

    convenience init(table: FileTableView, scroll: NSScrollView, parent: NSView) {
        self.init(table: table, scroll: scroll, parent: parent,
                  revision: { [weak table] in table?.marqueeRevision ?? 0 },
                  pointerBehavior: { [weak table] in table?.behavior ?? .mac })
    }
    init(table: NSTableView, scroll: NSScrollView, parent: NSView,
         revision: @escaping () -> UInt64, pointerBehavior: @escaping () -> BrowserBehaviorPreferences = { .mac },
         eligibleRows: @escaping (IndexSet) -> IndexSet = { $0 }) {
        self.revision = revision; self.pointerBehavior = pointerBehavior; self.eligibleRows = eligibleRows
        self.table = table; self.scroll = scroll; self.parent = parent
        super.init()
        margin.owner = self; margin.toolTip = "Drag here to select rows. Shift adds; Command toggles."
        margin.setAccessibilityElement(false); overlay.setAccessibilityElement(false)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(margin); parent.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: parent.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
        layout(); bindWindow()
    }
    isolated deinit { timer?.invalidate() }

    static func selection(base: IndexSet, intersected: IndexSet, modifiers: NSEvent.ModifierFlags) -> IndexSet {
        if modifiers.contains(.shift) { return base.union(intersected) }
        if modifiers.contains(.command) { return base.symmetricDifference(intersected) }
        return intersected
    }
    static func band(origin: NSPoint, current: NSPoint, clip: NSRect, minimumWidth: CGFloat) -> NSRect? {
        guard [origin.x,origin.y,current.x,current.y,clip.minX,clip.minY,clip.width,clip.height,minimumWidth].allSatisfy(\.isFinite),
              clip.width > 0, clip.height > 0, minimumWidth > 0 else { return nil }
        // A gutter origin clamps to the body; an empty-body origin keeps its
        // actual horizontal position in either direction. Vertical drags still
        // have a small visible width, rather than intersecting to null.
        let startX = min(clip.maxX,max(clip.minX,origin.x)), endX = min(clip.maxX,max(clip.minX,current.x))
        let width = min(clip.width,max(minimumWidth,abs(endX-startX)))
        let left = min(clip.maxX-width,max(clip.minX,min(startX,endX)))
        let rect = NSRect(x:left,y:min(origin.y,current.y),width:width,height:max(1,abs(origin.y-current.y))).intersection(clip)
        return rect.isNull || rect.isEmpty ? nil : rect
    }
    func layout() {
        let hint = pointerBehavior().controlClickTogglesSelection
            ? "Drag here to select rows. Shift adds; Control or Command toggles."
            : "Drag here to select rows. Shift adds; Command toggles."
        if margin.toolTip != hint { margin.toolTip = hint }
        guard let parent, let scroll else { return }
        let body = scroll.contentView.convert(scroll.contentView.bounds, to: parent)
        let scrollOriginX = scroll.convert(scroll.bounds, to: parent).minX
        let width = max(0, scrollOriginX - parent.bounds.minX)
        let nextMargin = NSRect(x: parent.bounds.minX, y: body.minY, width: width, height: body.height)
        if margin.frame != nextMargin { margin.frame = nextMargin }
        if active { update() }
    }
    func setVisible(_ visible: Bool) {
        if !visible { cancel(restore: false) }
        margin.isHidden = !visible; overlay.isHidden = !visible
    }
    func bindWindow() {
        observations.removeAll()
        guard let window = margin.window else { cancel(restore: false); return }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observations.append(BrowserNotificationObservation(name: name, object: window) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel(restore: true) }
            })
        }
        if let clipView = scroll?.contentView {
            clipView.postsBoundsChangedNotifications = true
            observations.append(BrowserNotificationObservation(name: NSView.boundsDidChangeNotification, object: clipView) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.active else { return }
                    self.update()
                }
            })
        }
    }
    private var current: Bool {
        guard let table, let scroll else { return false }
        return !scroll.isHiddenOrHasHiddenAncestor && !margin.isHiddenOrHasHiddenAncestor
            && table.window === margin.window && margin.window != nil && revision() == admittedRevision
    }
    /// Thin native responder adapters call this before a table's private mouse
    /// tracker. Only empty space and the gutter are consumed; real rows remain
    /// native file-drag/click inputs.
    func begin(with event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, let table, event.window === table.window,
              !margin.isHiddenOrHasHiddenAncestor, table.currentEditor() == nil else { return false }
        let initialModifiers = BrowserPointerSelection.modifiers(event.modifierFlags, behavior: pointerBehavior())
        // Mac Control-primary remains a context request; do not arm the empty
        // body/gutter marquee before AppKit sees it.
        guard !initialModifiers.contains(.control) else { return false }
        finish(restore:false)
        let point = table.convert(event.locationInWindow,from:nil)
        let gutter = margin.bounds.contains(margin.convert(event.locationInWindow,from:nil))
        let clip = scroll?.contentView
        let body = clip.map { $0.bounds.contains($0.convert(event.locationInWindow,from:nil)) } ?? false
        let row = table.row(at: point)
        let startsOnRowWhitespace = body && row >= 0 && event.clickCount == 1
            && !hitsRowContent(point, row: row, in: table)
        guard gutter || (body && row < 0) || startsOnRowWhitespace else { return false }
        let clampedOrigin = gutter ? NSPoint(x: max(0, point.x), y: point.y) : point
        origin = clampedOrigin; initial = table.selectedRowIndexes; clickedRow = startsOnRowWhitespace ? row : nil; armed = true
        modifiers = initialModifiers.intersection(.deviceIndependentFlagsMask); admittedRevision = revision()
        lastEvent = event; pointerInWindow = event.locationInWindow
        elevateOverlay()
        onBegin?()
        guard current else { finish(restore:false); return false }
        if table.window?.firstResponder !== table {
            table.window?.makeFirstResponder(table)
        }
        return current
    }
    private func elevateOverlay() {
        overlay.layer?.zPosition = 1000
        if let parent, overlay.superview === parent, parent.subviews.last !== overlay {
            parent.addSubview(overlay, positioned: .above, relativeTo: nil)
        }
    }
    private func hitsRowContent(_ point: NSPoint, row: Int, in table: NSTableView) -> Bool {
        let col = table.column(at: point)
        guard col == 0 else { return false }
        let cellRect = table.frameOfCell(atColumn: col, row: row)
        let localX = point.x - cellRect.minX
        guard localX >= 0 else { return false }
        guard let cell = table.view(atColumn: col, row: row, makeIfNecessary: false) as? NSTableCellView else {
            return localX <= min(cellRect.width, 160)
        }
        var minOccupiedX = CGFloat.greatestFiniteMagnitude
        var occupiedMaxX: CGFloat = 0
        if let image = cell.imageView, !image.isHidden {
            minOccupiedX = min(minOccupiedX, image.frame.minX)
            occupiedMaxX = max(occupiedMaxX, image.frame.maxX)
        }
        if let text = cell.textField, !text.isHidden {
            minOccupiedX = min(minOccupiedX, text.frame.minX)
            let measured = text.cell?.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: max(16, text.bounds.height))
            ).width ?? text.bounds.width
            occupiedMaxX = max(occupiedMaxX, text.frame.minX + min(text.bounds.width, ceil(measured)))
        }
        guard occupiedMaxX > 0 else { return false }
        let lowerBound = minOccupiedX.isFinite ? max(0, minOccupiedX - 2) : 0
        return localX >= lowerBound && localX <= occupiedMaxX + 8
    }
    func drag(with event: NSEvent) {
        guard armed, current, let origin, let table, event.window === table.window else { cancel(restore:false); return }
        let point = table.convert(event.locationInWindow,from:nil)
        if !active {
            guard hypot(point.x-origin.x,point.y-origin.y) >= 3 else { return }
            guard current else { cancel(restore:false); return }
            active = true
            elevateOverlay()
            #if DEBUG
            gestureBegins += 1
            #endif
            startAutoscroll()
        }
        capture(event); update()
    }
    func end(with event: NSEvent) {
        guard armed else { return }
        if active { capture(event); update() }
        else if current {
            if let clickedRow, let table, clickedRow >= 0, clickedRow < table.numberOfRows {
                let target: IndexSet
                if modifiers.contains(.shift), let low = initial.min(), let high = initial.max() {
                    target = initial.union(IndexSet(integersIn: min(low, clickedRow)...max(high, clickedRow)))
                } else {
                    target = Self.selection(base: initial, intersected: IndexSet(integer: clickedRow), modifiers: modifiers)
                }
                table.selectRowIndexes(eligibleRows(target), byExtendingSelection: false)
            } else if !modifiers.contains(.shift), !modifiers.contains(.command), table?.allowsEmptySelection == true {
                table?.deselectAll(nil)
            }
        }
        finish(restore:false)
    }
    private func capture(_ event: NSEvent) {
        guard event.window === table?.window else { return }
        pointerInWindow = event.locationInWindow; lastEvent = event
        modifiers = BrowserPointerSelection.modifiers(event.modifierFlags, behavior: pointerBehavior()).intersection(.deviceIndependentFlagsMask)
    }
    private func visibleBodyBounds(in clipView: NSClipView) -> NSRect {
        let raw = clipView.bounds
        let insets = clipView.contentInsets
        return NSRect(
            x: raw.minX + insets.left,
            y: raw.minY + insets.top,
            width: max(0, raw.width - insets.left - insets.right),
            height: max(0, raw.height - insets.top - insets.bottom)
        )
    }
    private func startAutoscroll() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.active, self.current, let event = self.lastEvent, let table = self.table, let scroll = self.scroll else { self.cancel(restore: false); return }
                if table.autoscroll(with: event) {
                    self.update()
                } else if let pointerInWindow = self.pointerInWindow {
                    // Edge-proximity autoscroll for fullscreen or screen-edge windows
                    let clipView = scroll.contentView
                    let body = self.visibleBodyBounds(in: clipView)
                    let local = clipView.convert(pointerInWindow, from: nil)
                    let edgeZone: CGFloat = 28
                    var deltaY: CGFloat = 0
                    if local.y < body.minY + edgeZone, local.y >= body.minY - 8 {
                        deltaY = -max(4, (body.minY + edgeZone - local.y) * 0.45)
                    } else if local.y > body.maxY - edgeZone, local.y <= body.maxY + 8 {
                        deltaY = max(4, (local.y - (body.maxY - edgeZone)) * 0.45)
                    }
                    if deltaY != 0 {
                        let maxY = max(-clipView.contentInsets.top, table.bounds.height - clipView.bounds.height)
                        let nextY = min(maxY, max(-clipView.contentInsets.top, clipView.bounds.origin.y + deltaY))
                        if abs(nextY - clipView.bounds.origin.y) > 0.5 {
                            clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: nextY))
                            scroll.reflectScrolledClipView(clipView)
                            self.update()
                        }
                    }
                }
            }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common); RunLoop.main.add(timer, forMode: .eventTracking)
    }
    private func update() {
        guard active, current, let origin, let pointerInWindow, let table, let scroll else { return }
        let point = table.convert(pointerInWindow, from: nil)
        let low = min(origin.y, point.y), high = max(origin.y, point.y)
        let rows = table.rows(in: NSRect(x: 0, y: low, width: max(1, table.bounds.width), height: max(1, high - low)))
        let matches: IndexSet = rows.location == NSNotFound || rows.length == 0 || rows.location >= table.numberOfRows ? []
            : IndexSet(integersIn: rows.location..<min(table.numberOfRows, rows.location + rows.length))
        let selected = eligibleRows(Self.selection(base: initial, intersected: matches, modifiers: modifiers))
        if selected != table.selectedRowIndexes {
            #if DEBUG
            liveSelectionChanges += 1
            #endif
            table.selectRowIndexes(selected, byExtendingSelection: false)
        }
        guard active, current else { return } // Selection callbacks can replace the listing.
        let a = table.convert(origin, to: overlay), b = table.convert(point, to: overlay)
        let clip = scroll.contentView.convert(visibleBodyBounds(in: scroll.contentView), to: overlay)
        overlay.rectangle = Self.band(origin:a,current:b,clip:clip,minimumWidth:max(12,margin.bounds.width))
        #if DEBUG
        if let rectangle = overlay.rectangle { nonEmptyBandUpdates += 1; lastBandSize = rectangle.size }
        #endif
    }
    func cancel(restore: Bool) {
        finish(restore: restore)
    }
    private func finish(restore: Bool) {
        let restoreRows = restore && active && current
        active = false; armed = false; timer?.invalidate(); timer = nil
        overlay.rectangle = nil
        if restoreRows, let table { table.selectRowIndexes(initial, byExtendingSelection: false) }
        origin = nil; initial = []; clickedRow = nil; lastEvent = nil; pointerInWindow = nil
        if margin.window?.firstResponder === margin { margin.window?.makeFirstResponder(table) }
    }
    #if DEBUG
    var verificationState: (active: Bool, timer: Bool, rectangle: NSRect?, margin: NSView, draws: Int) { (active,timer != nil,overlay.rectangle,margin,overlay.visibleDraws) }
    var verificationGeometry: [String: Any] {
        var value: [String: Any] = [:]
        let window = overlay.window
        value["active"] = active
        value["draws"] = overlay.visibleDraws
        value["overlayAttached"] = window != nil
        value["sameWindow"] = window === table?.window
        value["windowVisible"] = window?.isVisible == true
        value["windowOcclusionVisible"] = window?.occlusionState.contains(NSWindow.OcclusionState.visible) == true
        value["overlayHidden"] = overlay.isHiddenOrHasHiddenAncestor
        value["overlayFrame"] = NSStringFromRect(overlay.frame)
        value["overlayBounds"] = NSStringFromRect(overlay.bounds)
        value["overlayVisibleRect"] = NSStringFromRect(overlay.visibleRect)
        value["parentBounds"] = parent.map { NSStringFromRect($0.bounds) } ?? "unattached"
        value["marginFrame"] = NSStringFromRect(margin.frame)
        value["scrollClipBounds"] = scroll.map { NSStringFromRect($0.contentView.bounds) } ?? "unattached"
        value["band"] = overlay.rectangle.map { NSStringFromRect($0) } ?? "absent"
        return value
    }
    static func rasterForVerification() throws -> (Data,Bool,[String:Double]) {
        enum RasterFailure: Error { case unavailable }
        let sample = TableSelectionOverlay(frame:.init(x:0,y:0,width:80,height:80))
        sample.appearance = NSAppearance(named:.darkAqua)
        sample.rectangle = .init(x:10,y:10,width:40,height:40)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:80,pixelsHigh:80,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let context = NSGraphicsContext(bitmapImageRep:rep) else { throw RasterFailure.unavailable }
        sample.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill(); sample.bounds.fill(); sample.draw(sample.bounds); NSGraphicsContext.restoreGraphicsState()
        }
        // Bitmap rows and AppKit drawing use opposite vertical origins. The
        // middle row lies inside this band in either coordinate convention.
        guard let a = rep.colorAt(x:2,y:2)?.usingColorSpace(.deviceRGB), let b = rep.colorAt(x:20,y:40)?.usingColorSpace(.deviceRGB),
              let edge = rep.colorAt(x:10,y:40)?.usingColorSpace(.deviceRGB),
              let data = rep.representation(using:.png,properties:[:]) else { throw RasterFailure.unavailable }
        func difference(_ color: NSColor) -> Double { Double(max(abs(a.redComponent-color.redComponent),max(abs(a.greenComponent-color.greenComponent),abs(a.blueComponent-color.blueComponent)))) }
        let fill = difference(b), stroke = difference(edge)
        return (data,max(fill,stroke) > 0.02 && sample.hitTest(.init(x:20,y:20)) == nil,["fillContrast":fill,"strokeContrast":stroke])
    }
    #endif
    func emptySpaceMenu(for event: NSEvent) -> NSMenu? {
        guard let table, !margin.isHiddenOrHasHiddenAncestor, table.currentEditor() == nil else { return nil }
        if BrowserPointerSelection.isSelectionAlias(event, in: table, behavior: pointerBehavior(),
            isEditingText: false) { return nil }
        if let window = table.window, window.isVisible {
            if !NSApplication.shared.isActive { NSApplication.shared.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
        }
        onBegin?()
        table.window?.makeFirstResponder(table)
        table.deselectAll(nil)
        if let localTable = table as? FileTableView { return localTable.contextMenuProvider?() }
        if let remoteTable = table as? RemoteFileTableView { return remoteTable.contextMenuProvider?() }
        return nil
    }
}

@MainActor private final class TableSelectionMargin: NSView {
    weak var owner: TableMarqueeSelection?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); owner?.bindWindow() }
    override func mouseDown(with event: NSEvent) { if owner?.begin(with:event) != true { super.mouseDown(with:event) } }
    override func mouseDragged(with event: NSEvent) { owner?.drag(with:event) }
    override func mouseUp(with event: NSEvent) { owner?.end(with:event) }
    override func menu(for event: NSEvent) -> NSMenu? { owner?.emptySpaceMenu(for: event) }
    override func cancelOperation(_ sender: Any?) { owner?.cancel(restore: true) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { owner?.cancel(restore: true) } else { super.keyDown(with: event) }
    }
}
@MainActor private final class TableSelectionOverlay: NSView {
    var rectangle: NSRect? { didSet { needsDisplay = true } }
    #if DEBUG
    private(set) var visibleDraws = 0
    #endif
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.zPosition = 1000
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let rectangle, !rectangle.isNull, !rectangle.isEmpty else { return }
        #if DEBUG
        visibleDraws += 1
        #endif
        let path = NSBezierPath(roundedRect: rectangle.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
        InterfaceAccent.nativeColor.withAlphaComponent(0.16).setFill()
        path.fill()
        InterfaceAccent.nativeColor.withAlphaComponent(0.85).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
