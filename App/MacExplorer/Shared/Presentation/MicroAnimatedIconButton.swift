import AppKit
import QuartzCore

/// Subtle, motion-aware micro-animations for navigation and chrome icon buttons.
/// Uses layer-only Core Animation transforms so Auto Layout frames never shift.
@MainActor
final class MicroAnimatedIconButton: NSButton {
    enum MicroStyle: Sendable {
        case spinClockwise
        case nudgeLeft
        case nudgeRight
        case nudgeUp
        case subtlePop
    }

    var microStyle: MicroStyle
    var motion = BrowserMotionPreferences()
    private var tracking: NSTrackingArea?
    private var isHovered = false
    private let hoverBackdrop = CALayer()

    init(image: NSImage, style: MicroStyle, target: AnyObject?, action: Selector?) {
        self.microStyle = style
        super.init(frame: .zero)
        self.image = image
        self.target = target
        self.action = action
        self.wantsLayer = true
        self.layer?.masksToBounds = false
        hoverBackdrop.cornerRadius = 5
        hoverBackdrop.opacity = 0
        self.layer?.insertSublayer(hoverBackdrop, at: 0)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverBackdrop.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setHovered(false, animated: false) }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
        setHovered(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(false, animated: true)
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        if allowsMicroAnimation {
            playClickAnimation()
        }
        return super.sendAction(action, to: target)
    }

    private var allowsMicroAnimation: Bool {
        motion.allows(.microAnimations) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func setHovered(_ hovered: Bool, animated: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hoverBackdrop.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            hoverBackdrop.opacity = hovered ? 1 : 0
            CATransaction.commit()
        }
        guard let layer else { return }
        guard allowsMicroAnimation else {
            layer.removeAnimation(forKey: "microHover")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }
        let targetTransform = hovered ? hoverTransform(for: microStyle) : CATransform3DIdentity
        let fromTransform = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "microHover")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        CATransaction.commit()
        if animated {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = fromTransform
            anim.toValue = targetTransform
            anim.duration = 0.14 * motion.mode.durationScale
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(anim, forKey: "microHover")
        }
    }

    private func centeredTransform(_ inner: CATransform3D) -> CATransform3D {
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DMakeTranslation(cx, cy, 0)
        t = CATransform3DConcat(inner, t)
        t = CATransform3DConcat(CATransform3DMakeTranslation(-cx, -cy, 0), t)
        return t
    }

    private func hoverTransform(for style: MicroStyle) -> CATransform3D {
        let scale = CGFloat(motion.mode.distanceScale)
        switch style {
        case .spinClockwise:
            // Clockwise in AppKit flipped/unflipped coordinates
            let angle = CGFloat(-22.0 * .pi / 180.0) * scale
            return centeredTransform(CATransform3DMakeRotation(angle, 0, 0, 1))
        case .nudgeLeft:
            return CATransform3DMakeTranslation(-2.0 * scale, 0, 0)
        case .nudgeRight:
            return CATransform3DMakeTranslation(2.0 * scale, 0, 0)
        case .nudgeUp:
            let dy: CGFloat = isFlipped ? -2.0 * scale : 2.0 * scale
            return CATransform3DMakeTranslation(0, dy, 0)
        case .subtlePop:
            let s = 1.0 + 0.07 * scale
            return centeredTransform(CATransform3DMakeScale(s, s, 1))
        }
    }

    private func playClickAnimation() {
        guard let layer else { return }
        switch microStyle {
        case .spinClockwise:
            let spin = CAKeyframeAnimation(keyPath: "transform")
            let steps: [CGFloat] = [0, -120, -240, -360]
            spin.values = steps.map { deg in
                centeredTransform(CATransform3DMakeRotation(deg * .pi / 180.0, 0, 0, 1))
            }
            spin.duration = max(0.18, 0.36 * motion.mode.durationScale)
            spin.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(spin, forKey: "microSpinClick")
        case .nudgeLeft, .nudgeRight, .nudgeUp, .subtlePop:
            let pulse = CAKeyframeAnimation(keyPath: "transform")
            let current = layer.transform
            let s = 1.0 - 0.06 * CGFloat(motion.mode.distanceScale)
            pulse.values = [current, centeredTransform(CATransform3DMakeScale(s, s, 1)), current]
            pulse.duration = max(0.10, 0.16 * motion.mode.durationScale)
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(pulse, forKey: "microClickPulse")
        }
    }
}
