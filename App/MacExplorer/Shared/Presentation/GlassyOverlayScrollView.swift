import AppKit

/// Slim, translucent glassy overlay scroller for sidebars that never claims horizontal layout width
/// even when macOS "Show scroll bars: Always" is enabled.
@MainActor
final class SidebarGlassyScroller: NSScroller {
    private var isPointerHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override class func scrollerWidth(for controlSize: NSControl.ControlSize,
                                      scrollerStyle: NSScroller.Style) -> CGFloat {
        7
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        scrollerStyle = .overlay
        knobStyle = .default
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isPointerHovered else { return }
        isPointerHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isPointerHovered else { return }
        isPointerHovered = false
        needsDisplay = true
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        guard isPointerHovered || flag else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let wash = isDark ? NSColor(white: 1.0, alpha: 0.06) : NSColor(white: 0.0, alpha: 0.05)
        let insetSlot = slotRect.insetBy(dx: 0.5, dy: 2)
        guard insetSlot.width > 1, insetSlot.height > 4 else { return }
        let path = NSBezierPath(roundedRect: insetSlot, xRadius: insetSlot.width / 2, yRadius: insetSlot.width / 2)
        wash.setFill()
        path.fill()
    }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard knob.height > 2, knob.width > 1 else { return }

        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let active = isPointerHovered || isHighlighted

        let targetWidth: CGFloat = active ? 5.5 : 4.0
        let drawWidth = min(targetWidth, max(3.0, knob.width - 1.0))
        let drawRect = NSRect(
            x: knob.midX - drawWidth / 2,
            y: knob.minY + 2,
            width: drawWidth,
            height: max(12, knob.height - 4)
        )
        let radius = drawRect.width / 2
        let path = NSBezierPath(roundedRect: drawRect, xRadius: radius, yRadius: radius)

        if reduceTransparency {
            let flatColor: NSColor = active ? .secondaryLabelColor : .tertiaryLabelColor
            flatColor.setFill()
            path.fill()
            if increaseContrast {
                NSColor.labelColor.withAlphaComponent(0.6).setStroke()
                path.lineWidth = 1.0
                path.stroke()
            }
            return
        }

        if increaseContrast {
            let fill = isDark
                ? NSColor(white: 1.0, alpha: active ? 0.68 : 0.58)
                : NSColor(white: 0.0, alpha: active ? 0.62 : 0.52)
            fill.setFill()
            path.fill()
            let stroke = isDark
                ? NSColor(white: 1.0, alpha: 0.85)
                : NSColor(white: 0.0, alpha: 0.72)
            stroke.setStroke()
            path.lineWidth = 1.0
            path.stroke()
            return
        }

        let fill = isDark
            ? NSColor(white: 1.0, alpha: active ? 0.42 : 0.24)
            : NSColor(white: 0.0, alpha: active ? 0.34 : 0.18)
        fill.setFill()
        path.fill()

        let rim = isDark
            ? NSColor(white: 1.0, alpha: active ? 0.22 : 0.10)
            : NSColor(white: 1.0, alpha: 0.35)
        let rimRect = drawRect.insetBy(dx: 0.25, dy: 0.25)
        let rimPath = NSBezierPath(roundedRect: rimRect, xRadius: rimRect.width / 2, yRadius: rimRect.width / 2)
        rim.setStroke()
        rimPath.lineWidth = 0.5
        rimPath.stroke()
    }
}

/// Overlay-locked `NSScrollView` for sidebars that preserves a slim glassy scrollbar even when
/// macOS System Settings -> Appearance -> Show scroll bars is set to "Always".
@MainActor
final class SidebarGlassyScrollView: NSScrollView {
    nonisolated(unsafe) private var scrollerStyleObserver: NSObjectProtocol?

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureGlassyOverlay()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureGlassyOverlay()
    }

    deinit {
        if let scrollerStyleObserver {
            NotificationCenter.default.removeObserver(scrollerStyleObserver)
        }
    }

    private func configureGlassyOverlay() {
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        super.scrollerStyle = .overlay
        installGlassyScrollerIfNeeded()

        scrollerStyleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.enforceOverlayStyle()
            }
        }
    }

    private func installGlassyScrollerIfNeeded() {
        if !(verticalScroller is SidebarGlassyScroller) {
            let glassy = SidebarGlassyScroller()
            verticalScroller = glassy
        }
    }

    private func enforceOverlayStyle() {
        super.scrollerStyle = .overlay
        installGlassyScrollerIfNeeded()
        tile()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceOverlayStyle()
        syncOutlineColumnWidth()
    }

    override func layout() {
        super.layout()
        syncOutlineColumnWidth()
    }

    override func tile() {
        if super.scrollerStyle != .overlay {
            super.scrollerStyle = .overlay
        }
        installGlassyScrollerIfNeeded()
        super.tile()
        syncOutlineColumnWidth()
    }

    private func syncOutlineColumnWidth() {
        guard let outline = documentView as? NSOutlineView,
              let column = outline.outlineTableColumn,
              outline.tableColumns.count == 1 else { return }
        let targetWidth = contentView.bounds.width
        guard targetWidth > 1, abs(column.width - targetWidth) > 0.5 else { return }
        column.minWidth = min(column.minWidth, targetWidth)
        column.maxWidth = max(column.maxWidth, targetWidth)
        column.width = targetWidth
        outline.sizeLastColumnToFit()
    }
}
