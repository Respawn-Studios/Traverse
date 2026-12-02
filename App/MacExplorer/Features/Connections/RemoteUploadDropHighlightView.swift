import AppKit

/// Current-folder affordance only. It cannot intercept the actual native drop.
@MainActor final class RemoteUploadDropHighlightView: NSView {
    private let label = NSTextField(labelWithString: "")
    var caption: String = "" {
        didSet {
            guard caption != oldValue else { return }
            label.stringValue = caption
            needsDisplay = true
        }
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        InterfaceMetrics.setFont(label, base: .systemFont(ofSize: 13, weight: .medium))
        label.textColor = .labelColor
        label.maximumNumberOfLines = 2; label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false; addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40)])
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), xRadius: 8, yRadius: 8)
        FileDropAppearance.draw(outline, fillsArea: true)
        guard !caption.isEmpty, !label.frame.isEmpty else { return }
        NSColor.windowBackgroundColor.setFill()
        let badge = NSBezierPath(roundedRect: label.frame.insetBy(dx: -10, dy: -5), xRadius: 7, yRadius: 7)
        badge.fill()
    }
}
