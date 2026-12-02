import AppKit

extension EditorUnsavedLineChanges.Kind {
    var interfaceTone: InterfaceStatusTone {
        switch self {
        case .added: .success
        case .changed: .progress
        case .removed: .warning
        }
    }
}

/// Read-only line and character shading, clipped by the same viewport as
/// syntax coloring and Find.
@MainActor enum EditorComparisonBackground {
    enum Accent {
        case removed, inserted
        var color: NSColor { self == .removed ? .systemRed : .systemGreen }
        var sign: String { self == .removed ? "−" : "+" }
        var identifier: String { self == .removed ? "diff-excerpt-removed" : "diff-excerpt-inserted" }
    }

    @MainActor struct Tint {
        let accent: Accent
        let row: NSColor
        let inline: NSColor
        let contrast: Bool
        private let appearance: NSAppearance

        init(_ accent: Accent, appearance: NSAppearance) {
            self.accent = accent
            self.appearance = appearance
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            // Changed lines use a known background even over Glass. Both
            // views can keep hue in the text when its luminance is sufficient.
            switch (dark, accent) {
            case (true, .removed):
                row = .init(srgbRed: 0.39, green: 0.21, blue: 0.24, alpha: 1)
                inline = .init(srgbRed: 0.50, green: 0.20, blue: 0.25, alpha: 1)
            case (true, .inserted):
                row = .init(srgbRed: 0.17, green: 0.29, blue: 0.21, alpha: 1)
                inline = .init(srgbRed: 0.20, green: 0.41, blue: 0.28, alpha: 1)
            case (false, .removed):
                row = .init(srgbRed: 0.98, green: 0.87, blue: 0.88, alpha: 1)
                inline = .init(srgbRed: 0.98, green: 0.79, blue: 0.81, alpha: 1)
            case (false, .inserted):
                row = .init(srgbRed: 0.84, green: 0.95, blue: 0.87, alpha: 1)
                inline = .init(srgbRed: 0.76, green: 0.92, blue: 0.80, alpha: 1)
            }
        }

        func readableForeground(_ preferred: NSColor) -> NSColor {
            InterfaceTextContrast.readable(preferred, over: [row], in: appearance, minimum: contrast ? 7 : 4.5)
        }

        func contrastRatio(with foreground: NSColor) -> CGFloat {
            InterfaceTextContrast.ratio(foreground: foreground, background: row)
        }

        func fill(_ rect: NSRect, clippedTo dirtyRect: NSRect) {
            row.setFill(); rect.intersection(dirtyRect).fill()
            accent.color.setFill()
            NSRect(x: rect.minX, y: rect.minY, width: contrast ? 3 : 2, height: rect.height).intersection(dirtyRect).fill()
        }
    }

    static func draw(_ ranges: [NSRange], details: [NSRange], accent: Accent?, text: NSTextView, dirtyRect: NSRect) {
        guard let accent, !ranges.isEmpty, let viewport = EditorTextViewport(text, drawing: dirtyRect) else { return }
        let tint = Tint(accent, appearance: text.effectiveAppearance)
        let sign = tint.readableForeground(.labelColor)
        func shade(_ fragment: NSRect) {
            let line = NSRect(x: 0, y: viewport.origin.y + fragment.minY, width: text.bounds.width, height: max(1, fragment.height))
            guard line.intersects(dirtyRect) else { return }
            tint.fill(line, clippedTo: dirtyRect)
            // Put the sign in the text inset, leaving the text and its
            // existing syntax, selection and line-number drawing untouched.
            sign.setFill()
            let y = floor(line.midY)
            NSRect(x: 4, y: y, width: 5, height: 1).intersection(dirtyRect).fill()
            if accent == .inserted {
                NSRect(x: 6, y: y - 2, width: 1, height: 5).intersection(dirtyRect).fill()
            }
        }
        for range in viewport.visibleRanges(in: ranges) {
            let glyphs = viewport.visibleGlyphs(for: range)
            guard glyphs.length > 0 else { continue }
            viewport.layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in shade(fragment) }
        }
        tint.inline.setFill()
        for range in viewport.visibleRanges(in: details) {
            viewport.forEachVisibleBox(in: range) { rect in
                guard rect.intersects(dirtyRect) else { return }
                NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 1), xRadius: 2, yRadius: 2).fill()
            }
        }
    }
}
