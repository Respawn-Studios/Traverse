import AppKit
import ExplorerCore

/// A provider-reported quota, independent of transfer progress.
struct BrowserStorageUsage: Equatable {
    let used: UInt64
    let limit: UInt64?
    var title = "Account storage"
    var reportedAvailable: UInt64? = nil

    var fraction: Double? {
        limit.flatMap { $0 > 0 ? Double(used) / Double($0) : nil }
    }

    var exactDescription: String {
        let usedText = if let limit, limit > 0 {
            "\(FileSizeText.unsigned(used)) of \(FileSizeText.unsigned(limit)) used"
        } else { "\(FileSizeText.unsigned(used)) used" }
        let available = reportedAvailable ?? limit.flatMap { $0 > 0 ? $0 - min(used, $0) : nil }
        return available.map { usedText + " · \(FileSizeText.unsigned($0)) available" } ?? usedText
    }
}

@MainActor final class BrowserStorageUsageView: NSView {
    private let ring = StorageRing()
    private let caption = label("", size: 11, color: .secondaryLabelColor)
    private(set) var usage: BrowserStorageUsage?

    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier("browser-account-storage")
        ring.setAccessibilityHidden(true)
        caption.setAccessibilityHidden(true)
        caption.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        pin(stack([ring, caption], orientation: .horizontal, spacing: 4), inside: self)
        NSLayoutConstraint.activate([
            ring.widthAnchor.constraint(equalToConstant: 12).interfaceScaled,
            ring.heightAnchor.constraint(equalTo: ring.widthAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ usage: BrowserStorageUsage?) {
        guard self.usage != usage else { return }
        self.usage = usage
        isHidden = usage == nil
        setAccessibilityHidden(usage == nil)
        guard let usage else { return }
        let fraction = usage.fraction
        ring.isHidden = fraction == nil
        ring.fraction = fraction ?? 0
        caption.stringValue = fraction.map { value in
            if value > 1 { return "Over quota" }
            let format = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
            if value > 0, value < 0.01 { return "<\(0.01.formatted(format)) used" }
            return value.formatted(format) + " used"
        } ?? usage.exactDescription
        toolTip = usage.title + " · " + usage.exactDescription
        setAccessibilityLabel(usage.title)
        setAccessibilityValue(usage.exactDescription)
    }

    private final class StorageRing: NSView {
        var fraction: Double = 0 { didSet { needsDisplay = true } }

        override func draw(_ dirtyRect: NSRect) {
            let inset: CGFloat = 1.25
            let track = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
            track.lineWidth = 2
            NSColor.tertiaryLabelColor.setStroke()
            track.stroke()
            guard fraction > 0 else { return }
            let fill = NSBezierPath()
            fill.appendArc(withCenter: CGPoint(x: bounds.midX, y: bounds.midY),
                           radius: max(0, bounds.width / 2 - inset), startAngle: 90,
                           endAngle: 90 - 360 * min(fraction, 1), clockwise: true)
            fill.lineWidth = track.lineWidth
            fill.lineCapStyle = .round
            InterfaceAccent.nativeColor.setStroke()
            if fraction >= 1 { track.stroke() } else { fill.stroke() }
        }
    }
}
