import AppKit
import CoreImage
import ExplorerCore
import QuartzCore

/// Shared appearance at a given point in any sidebar's collapse.
struct SidebarCollapseAppearance {
    let opacity: CGFloat
    let blurRadius: CGFloat

    init(visibleWidth: CGFloat, readableWidth: CGFloat, motion: BrowserMotionPreferences,
         reduceMotion: Bool, reduceTransparency: Bool) {
        guard motion.allows(.panes), !reduceMotion else {
            opacity = 1; blurRadius = 0
            return
        }
        let progress = 1 - min(1, max(0, visibleWidth / max(1, readableWidth)))
        // Keep the text sharp near its readable width. Blur first, then fade.
        opacity = 1 - Self.amount(progress, startingAt: 0.30)
        blurRadius = progress < 1 && !reduceTransparency
            ? Self.amount(progress, startingAt: 0.22) * 9 * motion.mode.distanceScale : 0
    }

    private static func amount(_ progress: CGFloat, startingAt start: CGFloat) -> CGFloat {
        let fraction = max(0, (progress - start) / (1 - start))
        return fraction * fraction * (3 - 2 * fraction)
    }
}

/// One native divider for a sidebar and its matching content. The tree and its
/// controllers stay installed while collapsed; presentation never rebuilds them.
@MainActor
final class NativeSidebarSplitView: NSSplitView, NSSplitViewDelegate {
    private(set) var sidebarWidth: CGFloat = 200
    private(set) var isSidebarCollapsed = false
    var remainingMinimum: (() -> CGFloat)?
    var canCollapse: (() -> Bool)?
    var onToggleRequested: (() -> Void)?
    var onWidthChanged: (() -> Void)?
    var onCollapsedChanged: (() -> Void)?
    var onPresentationChanged: (() -> Void)?
    var motion = BrowserMotionPreferences()
    private var positioning = false
    private let transition = DisplayLinkedTransition()
    private var sidebarContentConstraints: (width: NSLayoutConstraint, trailing: NSLayoutConstraint)?
    private weak var sidebarEffectContent: NSView?
    private var hasCollapseBlur = false
    private var isTrackingDivider = false
    private var usesDragGeometry = false
    private var dividerTracking: NSTrackingArea?
    private var trackedDividerRect = NSRect.zero
    var isAnimating: Bool { transition.isAnimating }
    var snapshot: PaneWorkspaceSnapshot.Sidebar {
        .init(isCollapsed: isSidebarCollapsed, expandedWidth: Double(sidebarWidth))
    }
    var reservedWidth: CGFloat { isSidebarCollapsed ? 0 : sidebarWidth + dividerThickness }
    var presentsCollapse: Bool { isAnimating || (isTrackingDivider && subminimumProgress > 0) }
    var collapsedFraction: CGFloat {
        usesDragGeometry ? subminimumProgress : 1 - min(1, max(0, sidebarPosition / max(1, expandedPosition)))
    }

    /// Retarget from the current live divider, keeping native blur and text live.
    private(set) var sidebarPosition: CGFloat = 200 {
        didSet { layoutSidebar() }
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 820, height: 500))
        isVertical = true; dividerStyle = .thin; delegate = self
        setAccessibilityLabel("Sidebar and file panes")
    }
    required init?(coder: NSCoder) { nil }

    override func drawDivider(in _: NSRect) {
        // The sidebar owns these allocations during restore and motion. Draw
        // only in the current gap, even if AppKit retained an earlier rect.
        let panes = arrangedSubviews
        guard panes.count == 2, !panes[0].isHidden else { return }
        let edge = panes[0].frame.maxX
        let width = panes[1].frame.minX - edge
        guard width > 0, width <= dividerThickness else { return }
        super.drawDivider(in: .init(x: edge, y: bounds.minY, width: width, height: bounds.height))
    }

    private var maximumSidebarWidth: CGFloat {
        max(0, min(340, bounds.width - dividerThickness - (remainingMinimum?() ?? 400)))
    }
    private var minimumSidebarWidth: CGFloat { min(180, maximumSidebarWidth) }
    private var expandedPosition: CGFloat { min(sidebarWidth, maximumSidebarWidth) }
    private var subminimumProgress: CGFloat { 1 - min(1, max(0, sidebarPosition / max(1, minimumSidebarWidth))) }
    private var dividerHitRect: NSRect {
        guard subviews.count == 2, bounds.height > 0 else { return .zero }
        let edge = arrangedSubviews[0].frame.maxX
        if edge <= bounds.minX {
            guard canCollapse?() == true else { return .zero }
            // Keep the outer window resize strip available to macOS.
            return NSRect(x: bounds.minX + 6, y: bounds.minY, width: 10, height: bounds.height).intersection(bounds)
        }
        return NSRect(x: edge - 4, y: bounds.minY, width: dividerThickness + 8, height: bounds.height).intersection(bounds)
    }
    var sidebarContentWidth: CGFloat {
        usesDragGeometry ? max(minimumSidebarWidth, min(sidebarPosition, maximumSidebarWidth)) : expandedPosition
    }

    /// The split owns the moving viewport. Keep the active tree at its expanded
    /// width, so rows slide out whole instead of rewrapping on each tick.
    /// Reduced motion lets the viewport do most of the clipping while its
    /// text moves a shorter distance.
    func installSidebarContent(_ content: NSView?) {
        guard let host = arrangedSubviews.first, host.subviews.first !== content else { return }
        if let constraints = sidebarContentConstraints {
            NSLayoutConstraint.deactivate([constraints.width, constraints.trailing])
        }
        clearCollapseBlur()
        sidebarContentConstraints = nil
        host.subviews.forEach { $0.removeFromSuperview() }
        sidebarEffectContent = (content as? NavigationGlassSurface)?.contentView ?? content
        guard let content else { return }
        host.clipsToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(content)
        let width = content.widthAnchor.constraint(equalToConstant: expandedPosition)
        let trailing = content.trailingAnchor.constraint(equalTo: host.trailingAnchor)
        NSLayoutConstraint.activate([width, trailing,
            content.topAnchor.constraint(equalTo: host.topAnchor),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor)])
        sidebarContentConstraints = (width, trailing)
    }

    func restore(_ value: PaneWorkspaceSnapshot.Sidebar?) {
        let value = value ?? .init()
        sidebarWidth = CGFloat(value.expandedWidth)
        isSidebarCollapsed = value.isCollapsed
        finishAnimation()
    }

    func setCollapsed(_ collapsed: Bool, animated: Bool) {
        guard isSidebarCollapsed != collapsed else { return }
        isSidebarCollapsed = collapsed
        // Update minimum-size/focus/footer ownership before the first frame.
        // Expansion may grow the window before claiming space from the panes.
        onCollapsedChanged?()
        moveSidebar(to: collapsed ? 0 : expandedPosition, animated: animated)
    }

    private func moveSidebar(to target: CGFloat, animated: Bool) {
        let start = sidebarPosition
        guard animated, start != target, motion.allows(.panes), let window, window.isVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishAnimation(); return
        }
        subviews.first?.isHidden = false
        transition.animate(in: window, duration: motion.mode.paneDuration(closing: true), startsOnFirstFrame: true,
                           update: { [weak self] progress in
            self?.sidebarPosition = start + (target - start) * progress
        }, completion: { [weak self] in
            self?.finishAnimation()
        })
    }

    /// Resize, close, a native drag or a motion-policy change settles the current
    /// requested state and invalidates older animation completions.
    func finishAnimation() {
        transition.cancel()
        usesDragGeometry = isTrackingDivider
        let target: CGFloat = isSidebarCollapsed ? 0 : expandedPosition
        sidebarPosition = target
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        // AppKit can request another layout at the same size during a frame.
        // Only a real allocation change interrupts the requested transition.
        if isTrackingDivider { layoutSidebar() }
        else if isAnimating {
            if oldSize != bounds.size { finishAnimation() }
            else { layoutSidebar() }
        } else { sidebarPosition = isSidebarCollapsed ? 0 : expandedPosition }
    }

    private func layoutSidebar() {
        let panes = arrangedSubviews
        guard panes.count == 2, !positioning else { return }
        let width = min(maximumSidebarWidth, max(0, sidebarPosition))
        let divider = width > 0 ? dividerThickness : 0
        // Install frames before updating child constraints or notifying owners.
        // Either can resize this split synchronously during native layout.
        positioning = true
        panes[0].frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        panes[1].frame = NSRect(x: width + divider, y: 0,
            width: max(0, bounds.width - width - divider), height: bounds.height)
        panes[0].isHidden = isSidebarCollapsed && !isAnimating && width == 0
        positioning = false
        if let constraints = sidebarContentConstraints {
            let expanded = sidebarContentWidth
            let distance = motion.mode.distanceScale * (usesDragGeometry ? 0.35 : 1)
            let retainedWidth = max(0, expanded - width) * (1 - distance)
            if constraints.width.constant != expanded { constraints.width.constant = expanded }
            if constraints.trailing.constant != retainedWidth { constraints.trailing.constant = retainedWidth }
        }
        updateCollapseEffect(in: panes[0])
        refreshDividerTracking()
        onPresentationChanged?()
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return dividerHitRect.contains(convert(point, from: superview)) ? self : hit
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshDividerTracking()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshDividerTracking()
    }

    private func refreshDividerTracking() {
        guard !isTrackingDivider else { return }
        let liveRect = window == nil ? .zero : dividerHitRect
        guard liveRect != trackedDividerRect else { return }
        trackedDividerRect = liveRect
        if let dividerTracking { removeTrackingArea(dividerTracking); self.dividerTracking = nil }
        if !liveRect.isEmpty {
            let area = NSTrackingArea(rect: liveRect, options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow],
                owner: self, userInfo: nil)
            addTrackingArea(area)
            dividerTracking = area
        }
        window?.invalidateCursorRects(for: self)
        // Geometry can move the grip beneath a stationary pointer while the
        // sidebar animates or the window resizes.
        if let window, window.isKeyWindow, NSApp.isActive,
           liveRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            NSCursor.columnResize.set()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        let rect = dividerHitRect
        if !rect.isEmpty { addCursorRect(rect, cursor: .columnResize) }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isTrackingDivider || dividerHitRect.contains(convert(event.locationInWindow, from: nil)) { NSCursor.columnResize.set() }
        else { super.cursorUpdate(with: event) }
    }

    override func mouseEntered(with event: NSEvent) {
        if let dividerTracking, event.trackingArea === dividerTracking { cursorUpdate(with: event) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        guard event.type == .leftMouseDown, let window, dividerHitRect.contains(convert(event.locationInWindow, from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        let anchor = convert(event.locationInWindow, from: nil).x - sidebarPosition
        // AppKit retired the double-click-collapse delegate in macOS 10.15.
        if event.clickCount == 2, canCollapse?() == true { onToggleRequested?(); return }
        transition.cancel()
        trackDivider(in: window, anchor: anchor)
    }

    private func trackDivider(in window: NSWindow, anchor: CGFloat) {
        let startedCollapsed = isSidebarCollapsed
        isTrackingDivider = true
        usesDragGeometry = true
        NSCursor.columnResize.push()
        defer { NSCursor.pop(); refreshDividerTracking(); window.invalidateCursorRects(for: self) }
        var released = false
        var moved = false
        var proposed: CGFloat = sidebarPosition
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown], timeout: NSEvent.foreverDuration,
                           mode: .eventTracking) { [self] event, stop in
            guard let event else { stop.pointee = true; return }
            if event.type == .keyDown {
                if event.keyCode == 53 { stop.pointee = true }
                return
            }
            if event.type == .leftMouseDragged { moved = true }
            if moved {
                proposed = convert(event.locationInWindow, from: nil).x - anchor
                let lower = canCollapse?() == true ? 0 : minimumSidebarWidth
                sidebarPosition = min(maximumSidebarWidth, max(lower, proposed))
                layoutSubtreeIfNeeded()
            }
            if event.type == .leftMouseUp { released = true; stop.pointee = true }
        }
        isTrackingDivider = false
        guard released && moved else {
            moveSidebar(to: startedCollapsed ? 0 : expandedPosition, animated: true)
            return
        }
        if startedCollapsed {
            if proposed >= 90, canCollapse?() == true {
                // A window may need to grow before committing the new pane width.
                // Retain the dragged divider while its owner lays out the window.
                isTrackingDivider = true
                onToggleRequested?()
                isTrackingDivider = false
                if !isAnimating && !isSidebarCollapsed { finishAnimation() }
            }
            // The workspace may refuse an expansion that cannot fit its panes.
            if isSidebarCollapsed { moveSidebar(to: 0, animated: true) }
            return
        }
        if canCollapse?() == true, minimumSidebarWidth > 0, sidebarPosition <= minimumSidebarWidth / 2 {
            setCollapsed(true, animated: true)
            return
        }
        let oldWidth = sidebarWidth
        sidebarWidth = min(340, max(180, sidebarPosition))
        moveSidebar(to: expandedPosition, animated: true)
        if sidebarWidth != oldWidth { onWidthChanged?() }
    }

    private func updateCollapseEffect(in host: NSView) {
        let system = NSWorkspace.shared
        let minimum = max(1, minimumSidebarWidth)
        let width = isTrackingDivider || isAnimating ? sidebarPosition : minimum
        let appearance = SidebarCollapseAppearance(visibleWidth: width, readableWidth: minimum, motion: motion,
            reduceMotion: system.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: system.accessibilityDisplayShouldReduceTransparency)
        host.alphaValue = appearance.opacity
        guard appearance.blurRadius > 0, let content = sidebarEffectContent else {
            clearCollapseBlur()
            return
        }
        if !hasCollapseBlur {
            guard let blur = CIFilter(name: "CIGaussianBlur") else { return }
            blur.name = "sidebarCollapse"
            blur.setValue(0, forKey: kCIInputRadiusKey)
            if content.layer == nil { content.wantsLayer = true }
            content.contentFilters.append(blur)
            hasCollapseBlur = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.setValue(appearance.blurRadius, forKeyPath: "filters.sidebarCollapse.inputRadius")
        CATransaction.commit()
    }

    private func clearCollapseBlur() {
        guard hasCollapseBlur else { return }
        hasCollapseBlur = false
        sidebarEffectContent?.contentFilters.removeAll { $0.name == "sidebarCollapse" }
    }
    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === subviews.first && canCollapse?() == true
    }
    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        isSidebarCollapsed && !isAnimating
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(180, proposedMinimumPosition)
    }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(maximumSidebarWidth, proposedMaximumPosition)
    }
    func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        guard !isSidebarCollapsed else { return .zero }
        return proposedEffectiveRect.union(drawnRect.insetBy(dx: -3, dy: 0)).intersection(bounds)
    }
    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !positioning, !isAnimating, !isTrackingDivider, subviews.count == 2 else { return }
        let collapsed = isSubviewCollapsed(subviews[0])
        if collapsed != isSidebarCollapsed {
            isSidebarCollapsed = collapsed
            onCollapsedChanged?()
        }
        if !collapsed {
            sidebarWidth = min(340, max(180, subviews[0].frame.width))
            sidebarPosition = min(sidebarWidth, maximumSidebarWidth)
        } else { sidebarPosition = 0 }
        onWidthChanged?()
    }
}
