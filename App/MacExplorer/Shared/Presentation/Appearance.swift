import AppKit
import SwiftUI

enum BrowserAppearance: String, CaseIterable, Codable, Identifiable {
    case system, light, dark

    var id: Self { self }
    var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor var nativeOverride: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    var colorSchemeOverride: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct InterfaceAppearance: ViewModifier {
    @Environment(\.colorScheme) private var inherited
    let appearance: BrowserAppearance

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, appearance.colorSchemeOverride ?? inherited)
    }
}

extension View {
    func interfaceAppearance(_ appearance: BrowserAppearance) -> some View {
        modifier(InterfaceAppearance(appearance: appearance))
    }
}

enum InterfaceTextContrast {
    static func readable(_ preferred: NSColor, over backgrounds: [NSColor],
                         in appearance: NSAppearance, minimum: CGFloat) -> NSColor {
        var ink: NSColor?
        var surfaces: [NSColor] = []
        appearance.performAsCurrentDrawingAppearance {
            ink = preferred.usingColorSpace(.sRGB)
            surfaces = backgrounds.compactMap { $0.usingColorSpace(.sRGB) }
        }
        guard let base = surfaces.first else { return .labelColor }
        func ratio(_ foreground: NSColor) -> CGFloat {
            surfaces.map { Self.ratio(foreground: foreground, background: $0) }.min() ?? 0
        }
        let neutral: NSColor = ratio(.black) >= ratio(.white) ? .black : .white
        guard let ink,
              let solid = base.blended(withFraction: ink.alphaComponent, of: ink.withAlphaComponent(1)) else { return neutral }
        for amount: CGFloat in [0, 0.125, 0.25, 0.4, 0.55, 0.7, 0.875] {
            if let color = solid.blended(withFraction: amount, of: neutral), ratio(color) >= minimum { return color }
        }
        return neutral
    }

    static func ratio(foreground: NSColor, background: NSColor) -> CGFloat {
        func luminance(_ color: NSColor) -> CGFloat? {
            guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        guard let foreground = luminance(foreground), let background = luminance(background) else { return 0 }
        return (max(foreground, background) + 0.05) / (min(foreground, background) + 0.05)
    }
}

/// The accent for Traverse's controls, focus cues and active measurements.
/// Platform controls still draw their native selection and focus treatment.
enum InterfaceAccent {
    static var nativeColor: NSColor { .controlAccentColor }
    static var color: Color { .accentColor }
}

enum InterfaceStatusTone: CaseIterable, Sendable {
    case progress, success, warning, error

    var nativeColor: NSColor {
        switch self {
        case .progress: InterfaceAccent.nativeColor
        case .success: .systemGreen
        case .warning: .systemOrange
        case .error: .systemRed
        }
    }

    var color: Color { Color(nsColor: nativeColor) }
    var nativeTextColor: NSColor { Self.textPalette[self] ?? nativeColor }
    var textColor: Color { Color(nsColor: nativeTextColor) }

    // Full-saturation status colors suit icons. Mix text toward the current
    // label color so small warnings stay legible on pale surfaces.
    private static let textPalette = Dictionary(uniqueKeysWithValues: allCases.map { tone in
        (tone, NSColor(name: nil) { appearance in
            var value = NSColor.labelColor
            appearance.performAsCurrentDrawingAppearance {
                let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let lightFraction: CGFloat = (tone == .success || tone == .warning) ? 0.42 : 0.28
                value = tone.nativeColor.blended(withFraction: dark ? 0.18 : lightFraction, of: .labelColor) ?? .labelColor
            }
            return value
        })
    })
}

/// Pure policy; verification can cover accessibility priority without changing
/// machine preferences. Each area opt-in is subordinate to the master style.
enum BrowserMaterialPolicy {
    static func glassEnabled(style: NavigationStyle, enabled: Bool,
                             reduceTransparency: Bool, increaseContrast: Bool) -> Bool {
        style == .glass && enabled && !reduceTransparency && !increaseContrast
    }
}

struct PaneFocusPreferences: Codable, Equatable {
    enum Style: String, Codable, CaseIterable { case accent = "System accent", highContrast = "High contrast", custom = "Custom color" }
    var style = Style.accent
    var thickness = 2
    var caption = false
    var red = 0.25, green = 0.57, blue = 1.0
    var isValid: Bool {
        (1...3).contains(thickness) && [red, green, blue].allSatisfy { $0.isFinite && (0...1).contains($0) }
    }
    var color: NSColor {
        switch style {
        case .accent: InterfaceAccent.nativeColor
        case .highContrast: .labelColor
        case .custom: NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
    }
}

@MainActor
enum BrowserAppearanceController {
    /// Changes this application's appearance only. A nil override tracks the system.
    static func apply(_ appearance: BrowserAppearance) {
        NSApplication.shared.appearance = appearance.nativeOverride
    }
}

/// A native material host. File content is opaque unless explicitly opted in.
/// The same content view survives preference and accessibility changes.
@MainActor
final class NavigationGlassSurface: NSView {
    let contentView: NSView
    var isGlassEnabled: Bool {
        didSet { if oldValue != isGlassEnabled { rebuildMaterial() } }
    }
    /// The navigation occupies its own strip above opaque file rows, so there
    /// is no scrolling content underneath it. Use a public standard material
    /// to supply a genuine behind-window backdrop for the glass to sample.
    /// Disable only in the generated in-window material comparison probe.
    var usesWindowBackdrop: Bool {
        didSet { if oldValue != usesWindowBackdrop { rebuildMaterial() } }
    }

    private let radius: CGFloat
    private let opaqueColor: NSColor
    private let embedsContentInGlass: Bool
    private let notifications: NotificationCenter
    private var materialView: NSView?
    private var backdropView: NSVisualEffectView?
    private var appliedWindowBackdrop: Bool?
    private var contentConstraints: [NSLayoutConstraint] = []
    private(set) var isUsingOpaqueSurface = false

    init(contentView: NSView, cornerRadius: CGFloat = 0, isGlassEnabled: Bool = true, usesWindowBackdrop: Bool = true,
         embedsContentInGlass: Bool = true,
         opaqueColor: NSColor = .controlBackgroundColor) {
        self.contentView = contentView
        self.radius = max(0, cornerRadius)
        self.isGlassEnabled = isGlassEnabled
        self.usesWindowBackdrop = usesWindowBackdrop
        self.opaqueColor = opaqueColor
        self.embedsContentInGlass = embedsContentInGlass
        notifications = NSWorkspace.shared.notificationCenter
        super.init(frame: .zero)
        if !embedsContentInGlass { installContent(in: self) }
        rebuildMaterial()
        notifications.addObserver(self, selector: #selector(accessibilityOptionsChanged(_:)),
                                  name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    deinit { notifications.removeObserver(self) }

    @objc nonisolated private func accessibilityOptionsChanged(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.rebuildMaterial() }
    }

    private func rebuildMaterial() {
        let opaque = !BrowserMaterialPolicy.glassEnabled(style: .glass, enabled: isGlassEnabled,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        if materialView != nil, opaque == isUsingOpaqueSurface,
           opaque || appliedWindowBackdrop == usesWindowBackdrop { return }

        // Small controls that live in the material can need a new parent.
        // Window-sized forms already sit above it, so keep their responder live.
        let responder = embedsContentInGlass ? window?.firstResponder : nil
        let focusedView = responder as? NSView
        let editorOwner = responder.flatMap { owner(of: $0, in: contentView) }
        let editorSelection = (responder as? NSTextView)?.selectedRange()
        let restoreFocus = editorOwner != nil || (focusedView.map { $0 === contentView || $0.isDescendant(of: contentView) } ?? false)
        if embedsContentInGlass {
            NSLayoutConstraint.deactivate(contentConstraints)
            contentConstraints = []
            if #available(macOS 26.0, *), let glass = materialView as? NSGlassEffectView { glass.contentView = nil }
            contentView.removeFromSuperview()
        }
        materialView?.removeFromSuperview()
        backdropView?.removeFromSuperview()
        backdropView = nil

        isUsingOpaqueSurface = opaque
        appliedWindowBackdrop = usesWindowBackdrop
        let material: NSView
        var glassOwnsContent = false
        if isUsingOpaqueSurface {
            material = OpaqueNavigationMaterial(color: opaqueColor)
        } else if #available(macOS 26.0, *) {
            if usesWindowBackdrop {
                let backdrop = NSVisualEffectView()
                backdrop.material = .underWindowBackground
                backdrop.blendingMode = .behindWindow
                backdrop.state = .followsWindowActiveState
                backdrop.translatesAutoresizingMaskIntoConstraints = false
                addSubview(backdrop, positioned: .below, relativeTo: embedsContentInGlass ? nil : contentView)
                NSLayoutConstraint.activate([
                    backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
                    backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
                    backdrop.topAnchor.constraint(equalTo: topAnchor),
                    backdrop.bottomAnchor.constraint(equalTo: bottomAnchor)
                ])
                backdropView = backdrop
            }
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = radius
            if embedsContentInGlass {
                contentView.translatesAutoresizingMaskIntoConstraints = false
                glass.contentView = contentView
                glassOwnsContent = true
            } else {
                // Window-sized tools keep their live forms on the window's
                // palette while the native glass backdrop changes appearance.
                #if compiler(>=6.4)
                if #available(macOS 27.0, *) { glass.effectIsInteractive = false }
                #endif
            }
            material = glass
        } else {
            let visual = NSVisualEffectView()
            visual.material = .headerView
            visual.blendingMode = usesWindowBackdrop ? .behindWindow : .withinWindow
            visual.state = .followsWindowActiveState
            material = visual
        }

        material.translatesAutoresizingMaskIntoConstraints = false
        if embedsContentInGlass { addSubview(material) }
        else { addSubview(material, positioned: .below, relativeTo: contentView) }
        NSLayoutConstraint.activate([
            material.leadingAnchor.constraint(equalTo: leadingAnchor),
            material.trailingAnchor.constraint(equalTo: trailingAnchor),
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        // NSGlassEffectView owns layout when it embeds its content view.
        if embedsContentInGlass && !glassOwnsContent { installContent(in: material) }
        materialView = material
        if let editorOwner {
            window?.makeFirstResponder(editorOwner)
            if let editorSelection { (editorOwner.currentEditor() as? NSTextView)?.setSelectedRange(editorSelection) }
        } else if restoreFocus, let responder { window?.makeFirstResponder(responder) }
    }

    private func installContent(in parent: NSView) {
        contentView.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(contentView)
        contentConstraints = [
            contentView.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: parent.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ]
        NSLayoutConstraint.activate(contentConstraints)
    }

    private func owner(of editor: NSResponder, in view: NSView) -> NSControl? {
        if let control = view as? NSControl, control.currentEditor() === editor { return control }
        for child in view.subviews {
            if let control = owner(of: editor, in: child) { return control }
        }
        return nil
    }
}

@MainActor
private final class OpaqueNavigationMaterial: NSView {
    let color: NSColor
    init(color: NSColor) { self.color = color; super.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.intersection(dirtyRect).fill()
    }
}
