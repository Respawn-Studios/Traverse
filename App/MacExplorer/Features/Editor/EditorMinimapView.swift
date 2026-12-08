import AppKit

/// Lightweight native code-overview minimap strip docked along the trailing edge
/// of `NativeTextEditorSurface`. Renders compact line-density bars (capped at
/// 4,000 lines for smooth 60fps performance) plus a 1:1 aligned draggable viewport indicator.
@MainActor
final class EditorMinimapView: NSView {
    static let preferredWidth: CGFloat = 72
    private static let maxRenderedLines = 4_000

    private weak var scrollView: NSScrollView?
    private weak var textView: NSTextView?
    private var lineLengths: [Int] = []
    private var gitMarks: [Int: EditorGitLineChange] = [:]
    private var isDragging = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.scrollBar)
        setAccessibilityLabel("Code minimap")
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func attach(scrollView: NSScrollView, textView: NSTextView) {
        self.scrollView = scrollView
        self.textView = textView
        refreshContent()
    }

    func refreshContent(gitMarks: [Int: EditorGitLineChange]? = nil) {
        if let gitMarks { self.gitMarks = gitMarks }
        guard !isHidden else { return }
        guard let text = textView?.string else {
            lineLengths = []
            needsDisplay = true
            return
        }
        var lengths: [Int] = []
        lengths.reserveCapacity(min(Self.maxRenderedLines, 256))
        var count = 0
        text.enumerateLines { line, stop in
            lengths.append(min(120, line.count))
            count += 1
            if count >= Self.maxRenderedLines { stop = true }
        }
        lineLengths = lengths
        needsDisplay = true
    }

    func refreshViewport() {
        guard !isHidden else { return }
        needsDisplay = true
    }

    /// Always fits `lineLengths.count` inside `bounds.height` so viewport & click-drag
    /// stay 1:1 aligned even for files with 800–4,000+ lines.
    private func linePitch(for totalLines: CGFloat) -> CGFloat {
        guard totalLines > 0, bounds.height > 0 else { return 2.0 }
        return min(2.0, bounds.height / totalLines)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.controlBackgroundColor.withAlphaComponent(0.35).setFill()
        bounds.fill()
        NSColor.separatorColor.withAlphaComponent(0.35).setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()

        guard !lineLengths.isEmpty else { return }
        let totalLines = CGFloat(lineLengths.count)
        let pitch = linePitch(for: totalLines)
        let contentHeight = min(bounds.height, totalLines * pitch)
        let usableWidth = max(12, bounds.width - 12)
        // When pitch < 1pt (very tall files), stride so we draw ~1 bar per pixel row.
        let strideStep = max(1, Int(ceil(1.0 / max(0.02, pitch))))
        let barHeight = max(1.0, min(1.5, pitch * CGFloat(strideStep) * 0.72))

        let baseColor = NSColor.secondaryLabelColor.withAlphaComponent(0.28)
        var idx = 0
        while idx < lineLengths.count {
            let groupEnd = min(lineLengths.count, idx + strideStep)
            var maxLen = 0
            var groupMark: EditorGitLineChange?
            for i in idx..<groupEnd {
                let len = lineLengths[i]
                if len > maxLen { maxLen = len }
                if groupMark == nil, let m = gitMarks[i] { groupMark = m }
            }
            if maxLen > 0 || groupMark != nil {
                let y = CGFloat(idx) * pitch
                if y > bounds.height { break }
                let w = max(2, usableWidth * CGFloat(max(maxLen, 12)) / 120.0)
                let rect = NSRect(x: 6, y: y, width: w, height: barHeight)
                if let mark = groupMark {
                    mark.color.withAlphaComponent(0.72).setFill()
                } else {
                    baseColor.setFill()
                }
                rect.fill()
            }
            idx = groupEnd
        }

        // Draw translucent viewport rectangle
        if let vp = viewportRect(contentHeight: contentHeight) {
            NSColor.controlAccentColor.withAlphaComponent(isDragging ? 0.24 : 0.14).setFill()
            NSBezierPath(roundedRect: vp, xRadius: 3, yRadius: 3).fill()
            NSColor.controlAccentColor.withAlphaComponent(0.35).setStroke()
            let border = NSBezierPath(roundedRect: vp.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            border.lineWidth = 1
            border.stroke()
        }
    }

    private func viewportRect(contentHeight: CGFloat) -> NSRect? {
        guard let scrollView, let doc = scrollView.documentView else { return nil }
        let docHeight = max(1, doc.bounds.height)
        let vis = scrollView.contentView.bounds
        let mappedHeight = min(bounds.height, contentHeight)
        guard mappedHeight > 0 else { return nil }
        let startFrac = max(0, min(1, vis.origin.y / docHeight))
        let heightFrac = max(0.04, min(1, vis.height / docHeight))
        let h = max(18, min(mappedHeight, heightFrac * mappedHeight))
        let maxY = max(0, mappedHeight - h)
        let y = min(maxY, startFrac * mappedHeight)
        return NSRect(x: 2, y: y, width: max(8, bounds.width - 4), height: h)
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        scroll(toEvent: event)
    }

    override func mouseDragged(with event: NSEvent) {
        scroll(toEvent: event)
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        needsDisplay = true
    }

    private func scroll(toEvent event: NSEvent) {
        guard let scrollView, let doc = scrollView.documentView else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let totalLines = CGFloat(max(1, lineLengths.count))
        let pitch = linePitch(for: totalLines)
        let mappedHeight = max(1, min(bounds.height, totalLines * pitch))
        let frac = max(0, min(1, pt.y / mappedHeight))
        let docHeight = doc.bounds.height
        let visHeight = scrollView.contentView.bounds.height
        let targetY = max(0, min(max(0, docHeight - visHeight), frac * docHeight - visHeight * 0.5))
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        needsDisplay = true
    }
}
