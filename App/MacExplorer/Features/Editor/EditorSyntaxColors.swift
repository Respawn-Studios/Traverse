import AppKit

@MainActor extension EditorFontFamily {
    func nativeFont(ofSize size: CGFloat) -> NSFont {
        let name: String? = switch self {
        case .system: nil
        case .menlo: "Menlo-Regular"
        case .monaco: "Monaco"
        }
        if let name, let font = NSFont(name: name, size: size), font.isFixedPitch { return font }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// Dynamic system colors resolve in the editor's effective appearance. These
/// attributes are temporary presentation; never document content or typing Undo.
@MainActor
enum EditorSyntaxColors {
    static let appearances: [NSAppearance.Name] = [
        .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua
    ]

    static func color(for kind: TextSyntaxToken.Kind, palette: EditorSyntaxPalette) -> NSColor {
        colors[palette]?[kind] ?? .labelColor
    }

    static func minimumContrast(for name: NSAppearance.Name) -> CGFloat {
        name == .accessibilityHighContrastAqua || name == .accessibilityHighContrastDarkAqua ? 7 : 4.5
    }

    static func referenceBackgrounds(in appearance: NSAppearance) -> [NSColor] {
        let currentLineOpacity = EditorCurrentLine.opacity(increasedContrast: true)
        var references: [NSColor] = []
        appearance.performAsCurrentDrawingAppearance {
            let text = NSColor.textBackgroundColor
            let window = NSColor.windowBackgroundColor
            references = [text, window, .controlBackgroundColor]
            for background in [text, window] {
                if let active = background.blended(withFraction: currentLineOpacity, of: .labelColor) {
                    references.append(active)
                }
            }
            references = references.compactMap { $0.usingColorSpace(.sRGB) }
        }
        return references
    }

    private typealias ContrastReference = (name: NSAppearance.Name, appearance: NSAppearance, backgrounds: [NSColor])
    private static let references: [ContrastReference] = appearances.compactMap { name in
        guard let appearance = NSAppearance(named: name) else { return nil }
        // A named High Contrast appearance can resolve to the ordinary AppKit
        // object. Use the requested reference name for cache identity.
        return (name, appearance, referenceBackgrounds(in: appearance))
    }

    private static let colors: [EditorSyntaxPalette: [TextSyntaxToken.Kind: NSColor]] = {
        var palettes: [EditorSyntaxPalette: [TextSyntaxToken.Kind: NSColor]] = [:]
        for palette in EditorSyntaxPalette.allCases {
            for kind in TextSyntaxToken.Kind.allCases {
                let preferred = preferredColor(for: kind, palette: palette)
                let resolved = Dictionary(uniqueKeysWithValues: references.map { ($0.name, readable(preferred, using: $0)) })
                // Retained layout attributes follow future appearance changes
                // without recalculating contrast per glyph or repaint.
                let names = appearances
                palettes[palette, default: [:]][kind] = NSColor(name: nil) { appearance in
                    guard let name = appearance.bestMatch(from: names) else { return preferred }
                    return resolved[name] ?? preferred
                }
            }
        }
        return palettes
    }()

    private static func readable(_ preferred: NSColor, using reference: ContrastReference) -> NSColor {
        InterfaceTextContrast.readable(preferred, over: reference.backgrounds,
            in: reference.appearance, minimum: minimumContrast(for: reference.name))
    }

    #if DEBUG
    static func referenceColor(for kind: TextSyntaxToken.Kind, palette: EditorSyntaxPalette, name: NSAppearance.Name) -> NSColor? {
        references.first { $0.name == name }.map { readable(preferredColor(for: kind, palette: palette), using: $0) }
    }
    #endif

    private static func preferredColor(for kind: TextSyntaxToken.Kind, palette: EditorSyntaxPalette) -> NSColor {
        if palette == .monochrome { return kind == .comment ? .secondaryLabelColor : .labelColor }
        switch kind {
        case .keyword: return .systemPink
        case .property: return palette == .vivid ? .systemCyan : .systemBlue
        case .string: return palette == .vivid ? .systemGreen : .systemRed
        case .number: return .systemOrange
        case .literal, .yamlAlias: return .systemPurple
        case .punctuation: return palette == .vivid ? .labelColor : .secondaryLabelColor
        case .type, .yamlAnchor: return .systemTeal
        case .function: return .systemIndigo
        case .comment: return .secondaryLabelColor
        case .logWarning: return InterfaceStatusTone.warning.nativeTextColor
        case .logError: return InterfaceStatusTone.error.nativeTextColor
        case .patchFile: return .systemIndigo
        case .patchHunk: return .systemTeal
        case .patchAddition: return InterfaceStatusTone.success.nativeTextColor
        case .patchDeletion: return InterfaceStatusTone.error.nativeTextColor
        }
    }
}
