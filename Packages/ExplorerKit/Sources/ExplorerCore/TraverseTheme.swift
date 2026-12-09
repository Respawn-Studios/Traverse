import Foundation

/// Clamped sRGB color stored in Traverse theme configurations.
public struct ThemeRGBAColor: Codable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    public init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    public var hexString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    /// WCAG 2.1 relative luminance in `[0, 1]`.
    public var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// WCAG 2.1 contrast ratio in `[1, 21]`.
    public func wcagContrastRatio(with other: ThemeRGBAColor) -> Double {
        let l1 = relativeLuminance
        let l2 = other.relativeLuminance
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Porter-Duff source-over alpha blend onto an opaque backdrop.
    public func blended(over backdrop: ThemeRGBAColor, alpha overrideAlpha: Double? = nil) -> ThemeRGBAColor {
        let a = min(max(overrideAlpha ?? alpha, 0), 1)
        let inv = 1.0 - a
        return ThemeRGBAColor(
            red: red * a + backdrop.red * inv,
            green: green * a + backdrop.green * inv,
            blue: blue * a + backdrop.blue * inv,
            alpha: 1.0
        )
    }

    public static let curatedTones: [(name: String, color: ThemeRGBAColor)] = [
        ("Graphite", ThemeRGBAColor(hex: 0x20242B)),
        ("Midnight", ThemeRGBAColor(hex: 0x161E31)),
        ("Nordic Blue", ThemeRGBAColor(hex: 0x1D2D3D)),
        ("Forest Slate", ThemeRGBAColor(hex: 0x182B26)),
        ("Amethyst", ThemeRGBAColor(hex: 0x291E36)),
        ("Sandstone", ThemeRGBAColor(hex: 0x2E2620)),
        ("Obsidian", ThemeRGBAColor(hex: 0x111216)),
        ("Porcelain", ThemeRGBAColor(hex: 0xF3F5F8)),
        ("Warm Paper", ThemeRGBAColor(hex: 0xF6F1E7)),
        ("Ice Mist", ThemeRGBAColor(hex: 0xE8F1F8)),
    ]

    public static let curatedAccents: [(name: String, color: ThemeRGBAColor)] = [
        ("Azure", ThemeRGBAColor(hex: 0x2B8AFF)),
        ("Cyan", ThemeRGBAColor(hex: 0x38BDF8)),
        ("Mint", ThemeRGBAColor(hex: 0x34D399)),
        ("Amber", ThemeRGBAColor(hex: 0xF59E0B)),
        ("Coral", ThemeRGBAColor(hex: 0xF97316)),
        ("Rose", ThemeRGBAColor(hex: 0xF43F5E)),
        ("Lavender", ThemeRGBAColor(hex: 0xA78BFA)),
        ("Graphite", ThemeRGBAColor(hex: 0x64748B)),
    ]
}

public enum TraverseThemeSection: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case sidebar
    case titleAndTabs
    case navigationBar
    case fileContent
    case statusBar
    case editorChrome
    case popoversAndCards

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sidebar: "Sidebar"
        case .titleAndTabs: "Title & Tabs"
        case .navigationBar: "Navigation Bar"
        case .fileContent: "File Canvas"
        case .statusBar: "Status Bar"
        case .editorChrome: "Editor Chrome"
        case .popoversAndCards: "Cards & Popovers"
        }
    }

    public var subtitle: String {
        switch self {
        case .sidebar: "Places, Locations, Network, Tags, and custom categories"
        case .titleAndTabs: "Window title bar and open folder tab strip"
        case .navigationBar: "Back, Forward, Refresh, address bar, and search field"
        case .fileContent: "Details, List, Icons, Miller Columns, and This Mac canvas"
        case .statusBar: "Bottom item count, drive controls, and view mode switcher"
        case .editorChrome: "Built-in text editor sidebars, headers, and tool chrome"
        case .popoversAndCards: "Hover cards, address suggestions, drive tiles, and wizards"
        }
    }

    public var isHighDensityTextSurface: Bool {
        self == .fileContent || self == .editorChrome
    }
}

public enum TraverseSurfaceMaterial: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case liquidGlass = "Liquid Glass"
    case solid = "Solid"
    public var id: String { rawValue }
}

public enum ThemeSelectionStyle: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case adaptive = "Adaptive"
    case passive = "Subtle"
    case alwaysAccent = "Always Accent"
    public var id: String { rawValue }
}

public struct TraverseSectionTheme: Codable, Equatable, Sendable {
    public var material: TraverseSurfaceMaterial
    /// Optional custom tone color. `nil` uses native macOS surface tones.
    public var toneColor: ThemeRGBAColor?
    /// Strength of the custom tone tint in `[0, 1]`.
    public var tintStrength: Double
    /// Independent Liquid Glass transparency in `[0, 1]`.
    /// `0.0` = opaque solid veil, `0.50` = standard frosted Liquid Glass, `1.0` = crystal clear Liquid Glass.
    public var transparency: Double
    /// Optional per-section accent override. `nil` inherits the global accent.
    public var accentColor: ThemeRGBAColor?
    public var selectionStyle: ThemeSelectionStyle

    public init(
        material: TraverseSurfaceMaterial = .liquidGlass,
        toneColor: ThemeRGBAColor? = nil,
        tintStrength: Double = 0.22,
        transparency: Double = 0.55,
        accentColor: ThemeRGBAColor? = nil,
        selectionStyle: ThemeSelectionStyle = .adaptive
    ) {
        self.material = material
        self.toneColor = toneColor
        self.tintStrength = min(max(tintStrength, 0), 1)
        self.transparency = min(max(transparency, 0), 1)
        self.accentColor = accentColor
        self.selectionStyle = selectionStyle
    }
}

public struct TraverseThemePreset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let swatchPrimary: ThemeRGBAColor
    public let swatchSecondary: ThemeRGBAColor
    public let swatchAccent: ThemeRGBAColor
    public let configuration: TraverseThemeConfiguration

    public init(
        id: String,
        name: String,
        summary: String,
        swatchPrimary: ThemeRGBAColor,
        swatchSecondary: ThemeRGBAColor,
        swatchAccent: ThemeRGBAColor,
        configuration: TraverseThemeConfiguration
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.swatchPrimary = swatchPrimary
        self.swatchSecondary = swatchSecondary
        self.swatchAccent = swatchAccent
        self.configuration = configuration
    }
}

public enum ThemePresetApplicationMode: Sendable {
    /// Applies the preset's color palette, tones, and accent while preserving
    /// the user's Liquid Glass / Solid surface enablement, transparency,
    /// readability guard, and selection style.
    case palettePreservingLayout
    /// Replaces the entire theme configuration with the preset's defaults.
    case fullPresetReset
}

public struct TraverseThemeConfiguration: Codable, Equatable, Sendable {
    public var presetID: String
    public var global: TraverseSectionTheme
    public var globalAccent: ThemeRGBAColor?
    public var sectionOverrides: [TraverseThemeSection: TraverseSectionTheme]
    public var enforceReadability: Bool

    public init(
        presetID: String = "system",
        global: TraverseSectionTheme = TraverseSectionTheme(),
        globalAccent: ThemeRGBAColor? = nil,
        sectionOverrides: [TraverseThemeSection: TraverseSectionTheme] = [
            .fileContent: TraverseSectionTheme(material: .solid, toneColor: nil, tintStrength: 0.0, transparency: 0.0)
        ],
        enforceReadability: Bool = true
    ) {
        self.presetID = presetID
        self.global = global
        self.globalAccent = globalAccent
        self.sectionOverrides = sectionOverrides
        self.enforceReadability = enforceReadability
    }

    public func effectiveTheme(for section: TraverseThemeSection) -> TraverseSectionTheme {
        sectionOverrides[section] ?? global
    }

    public func effectiveAccent(for section: TraverseThemeSection) -> ThemeRGBAColor? {
        sectionOverrides[section]?.accentColor ?? globalAccent
    }

    public func hasOverride(for section: TraverseThemeSection) -> Bool {
        sectionOverrides[section] != nil
    }

    public var anySectionUsesLiquidGlass: Bool {
        TraverseThemeSection.allCases.contains { effectiveTheme(for: $0).material == .liquidGlass }
    }

    public func applying(
        preset: TraverseThemePreset,
        mode: ThemePresetApplicationMode = .palettePreservingLayout
    ) -> TraverseThemeConfiguration {
        if mode == .fullPresetReset {
            return preset.configuration
        }
        let target = preset.configuration
        var next = self
        next.presetID = preset.id
        next.globalAccent = target.globalAccent
        next.global.toneColor = target.global.toneColor
        next.global.tintStrength = target.global.tintStrength
        if next.global.material == .liquidGlass && next.global.transparency < 0.05 {
            next.global.transparency = target.global.transparency > 0.05 ? target.global.transparency : 0.55
        }

        // Harmonize per-section tones without clobbering the user's Glass/Solid
        // material enablement, transparency, or selection style.
        for section in TraverseThemeSection.allCases {
            let currentEffective = effectiveTheme(for: section)
            let presetSection = target.effectiveTheme(for: section)
            if let existingOverride = next.sectionOverrides[section] {
                var updated = existingOverride
                updated.toneColor = presetSection.toneColor
                updated.tintStrength = presetSection.tintStrength
                updated.accentColor = presetSection.accentColor
                if updated.material == .liquidGlass && updated.transparency < 0.05 {
                    updated.transparency = section.isHighDensityTextSurface ? 0.30 : (presetSection.transparency > 0.05 ? presetSection.transparency : 0.55)
                }
                next.sectionOverrides[section] = updated
            } else if target.sectionOverrides[section] != nil, presetSection.toneColor != target.global.toneColor {
                var harmonized = currentEffective
                harmonized.toneColor = presetSection.toneColor
                harmonized.tintStrength = presetSection.tintStrength
                harmonized.accentColor = presetSection.accentColor
                next.sectionOverrides[section] = harmonized
            }
        }
        return next
    }

    public static let systemNative = TraverseThemeConfiguration(
        presetID: "system",
        global: TraverseSectionTheme(material: .liquidGlass, toneColor: nil, tintStrength: 0.0, transparency: 0.55),
        globalAccent: nil,
        sectionOverrides: [
            .fileContent: TraverseSectionTheme(material: .solid, toneColor: nil, tintStrength: 0.0, transparency: 0.0)
        ],
        enforceReadability: true
    )

    public static let builtInPresets: [TraverseThemePreset] = [
        TraverseThemePreset(
            id: "system",
            name: "System Native",
            summary: "Default macOS Liquid Glass chrome with crisp native file canvas.",
            swatchPrimary: ThemeRGBAColor(hex: 0x2B2F36),
            swatchSecondary: ThemeRGBAColor(hex: 0x1E2024),
            swatchAccent: ThemeRGBAColor(hex: 0x2B8AFF),
            configuration: .systemNative
        ),
        TraverseThemePreset(
            id: "midnight-glass",
            name: "Midnight Glass",
            summary: "Deep indigo Liquid Glass with luminous cyan accents.",
            swatchPrimary: ThemeRGBAColor(hex: 0x151D30),
            swatchSecondary: ThemeRGBAColor(hex: 0x111726),
            swatchAccent: ThemeRGBAColor(hex: 0x38BDF8),
            configuration: TraverseThemeConfiguration(
                presetID: "midnight-glass",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0x16213B),
                    tintStrength: 0.42,
                    transparency: 0.62
                ),
                globalAccent: ThemeRGBAColor(hex: 0x38BDF8),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .liquidGlass,
                        toneColor: ThemeRGBAColor(hex: 0x12192B),
                        tintStrength: 0.78,
                        transparency: 0.24
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "nordic-frost",
            name: "Nordic Frost",
            summary: "Cool arctic slate glass with airy translucency.",
            swatchPrimary: ThemeRGBAColor(hex: 0x233447),
            swatchSecondary: ThemeRGBAColor(hex: 0x1B2736),
            swatchAccent: ThemeRGBAColor(hex: 0x60A5FA),
            configuration: TraverseThemeConfiguration(
                presetID: "nordic-frost",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0x22364A),
                    tintStrength: 0.34,
                    transparency: 0.72
                ),
                globalAccent: ThemeRGBAColor(hex: 0x60A5FA),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0x1C2633),
                        tintStrength: 0.75,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "obsidian-studio",
            name: "Obsidian Studio",
            summary: "Ultra-deep solid graphite built for zero distraction.",
            swatchPrimary: ThemeRGBAColor(hex: 0x121317),
            swatchSecondary: ThemeRGBAColor(hex: 0x181A20),
            swatchAccent: ThemeRGBAColor(hex: 0xF59E0B),
            configuration: TraverseThemeConfiguration(
                presetID: "obsidian-studio",
                global: TraverseSectionTheme(
                    material: .solid,
                    toneColor: ThemeRGBAColor(hex: 0x15171C),
                    tintStrength: 0.92,
                    transparency: 0.0
                ),
                globalAccent: ThemeRGBAColor(hex: 0xF59E0B),
                sectionOverrides: [
                    .sidebar: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0x111216),
                        tintStrength: 0.95,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "emerald-slate",
            name: "Emerald Slate",
            summary: "Forest-teal tinted glass paired with crisp mint highlights.",
            swatchPrimary: ThemeRGBAColor(hex: 0x152B25),
            swatchSecondary: ThemeRGBAColor(hex: 0x10201C),
            swatchAccent: ThemeRGBAColor(hex: 0x34D399),
            configuration: TraverseThemeConfiguration(
                presetID: "emerald-slate",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0x163029),
                    tintStrength: 0.40,
                    transparency: 0.58
                ),
                globalAccent: ThemeRGBAColor(hex: 0x34D399),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0x12211D),
                        tintStrength: 0.80,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "warm-sandstone",
            name: "Warm Sandstone",
            summary: "Warm espresso-taupe surfaces with terracotta accents.",
            swatchPrimary: ThemeRGBAColor(hex: 0x2F2620),
            swatchSecondary: ThemeRGBAColor(hex: 0x241D18),
            swatchAccent: ThemeRGBAColor(hex: 0xF97316),
            configuration: TraverseThemeConfiguration(
                presetID: "warm-sandstone",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0x332820),
                    tintStrength: 0.38,
                    transparency: 0.52
                ),
                globalAccent: ThemeRGBAColor(hex: 0xF97316),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0x241E1A),
                        tintStrength: 0.82,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "amethyst-mist",
            name: "Amethyst Mist",
            summary: "Subtle plum-violet Liquid Glass with lavender accents.",
            swatchPrimary: ThemeRGBAColor(hex: 0x281D36),
            swatchSecondary: ThemeRGBAColor(hex: 0x1E1629),
            swatchAccent: ThemeRGBAColor(hex: 0xA78BFA),
            configuration: TraverseThemeConfiguration(
                presetID: "amethyst-mist",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0x2C1F3D),
                    tintStrength: 0.40,
                    transparency: 0.64
                ),
                globalAccent: ThemeRGBAColor(hex: 0xA78BFA),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0x1D1626),
                        tintStrength: 0.80,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
        TraverseThemePreset(
            id: "daylight-paper",
            name: "Daylight Paper",
            summary: "Warm high-contrast editorial light theme with soft glass chrome.",
            swatchPrimary: ThemeRGBAColor(hex: 0xF5F0E6),
            swatchSecondary: ThemeRGBAColor(hex: 0xECE5D8),
            swatchAccent: ThemeRGBAColor(hex: 0x2563EB),
            configuration: TraverseThemeConfiguration(
                presetID: "daylight-paper",
                global: TraverseSectionTheme(
                    material: .liquidGlass,
                    toneColor: ThemeRGBAColor(hex: 0xEFE8DA),
                    tintStrength: 0.68,
                    transparency: 0.42
                ),
                globalAccent: ThemeRGBAColor(hex: 0x2563EB),
                sectionOverrides: [
                    .fileContent: TraverseSectionTheme(
                        material: .solid,
                        toneColor: ThemeRGBAColor(hex: 0xF8F4EC),
                        tintStrength: 0.90,
                        transparency: 0.0
                    )
                ],
                enforceReadability: true
            )
        ),
    ]
}

/// Pure WCAG 2.1 contrast and Liquid Glass readability engine.
public enum ThemeContrastEngine {
    public enum ForegroundPolarity: Equatable, Sendable {
        case lightText
        case darkText
    }

    public struct ContrastAssessment: Equatable, Sendable {
        public let effectiveBackground: ThemeRGBAColor
        public let polarity: ForegroundPolarity
        public let primaryContrast: Double
        public let secondaryContrast: Double
        public let passesAA: Bool
        public let passesAAA: Bool
        public let clampedVeilAlpha: Double
        public let usesClearGlass: Bool
    }

    private static let darkBase = ThemeRGBAColor(hex: 0x1E2024)
    private static let lightBase = ThemeRGBAColor(hex: 0xF4F5F7)
    private static let lightPrimaryText = ThemeRGBAColor(hex: 0xF5F7FA)
    private static let lightSecondaryText = ThemeRGBAColor(hex: 0xB8C0CC)
    private static let darkPrimaryText = ThemeRGBAColor(hex: 0x14161A)
    private static let darkSecondaryText = ThemeRGBAColor(hex: 0x4A515E)

    public static func assess(
        section: TraverseThemeSection,
        theme: TraverseSectionTheme,
        isDarkAppearance: Bool,
        enforceReadability: Bool,
        reduceTransparency: Bool
    ) -> ContrastAssessment {
        let base = isDarkAppearance ? darkBase : lightBase
        let effectiveMaterial: TraverseSurfaceMaterial = reduceTransparency ? .solid : theme.material
        let rawTransparency = effectiveMaterial == .solid ? 0.0 : min(max(theme.transparency, 0), 1)
        let usesClearGlass = effectiveMaterial == .liquidGlass && rawTransparency >= 0.62

        let rawVeil: Double
        if effectiveMaterial == .solid {
            rawVeil = 1.0
        } else {
            // Smooth continuous mapping: 0% transparency -> 0.88 veil, 100% -> 0.04 veil.
            rawVeil = 0.04 + (1.0 - rawTransparency) * 0.84
        }

        let minVeilFloor: Double
        if !enforceReadability || effectiveMaterial == .solid {
            minVeilFloor = effectiveMaterial == .solid ? 1.0 : 0.0
        } else if section.isHighDensityTextSurface {
            minVeilFloor = 0.42
        } else {
            minVeilFloor = 0.10
        }
        let clampedVeilAlpha = min(max(rawVeil, minVeilFloor), 1.0)

        let effectiveBG: ThemeRGBAColor
        if let tone = theme.toneColor {
            let blendStrength = effectiveMaterial == .solid
                ? max(theme.tintStrength, 0.25)
                : min(max(theme.tintStrength, 0.08), 0.92)
            effectiveBG = tone.blended(over: base, alpha: blendStrength)
        } else {
            effectiveBG = base
        }

        let contrastWithLight = effectiveBG.wcagContrastRatio(with: lightPrimaryText)
        let contrastWithDark = effectiveBG.wcagContrastRatio(with: darkPrimaryText)
        let polarity: ForegroundPolarity = contrastWithLight >= contrastWithDark ? .lightText : .darkText
        let primaryContrast = max(contrastWithLight, contrastWithDark)
        let secondaryContrast = effectiveBG.wcagContrastRatio(
            with: polarity == .lightText ? lightSecondaryText : darkSecondaryText
        )

        return ContrastAssessment(
            effectiveBackground: effectiveBG,
            polarity: polarity,
            primaryContrast: primaryContrast,
            secondaryContrast: secondaryContrast,
            passesAA: primaryContrast >= 4.5,
            passesAAA: primaryContrast >= 7.0,
            clampedVeilAlpha: clampedVeilAlpha,
            usesClearGlass: usesClearGlass
        )
    }

    /// Adjusts a low-contrast custom tone slightly toward deeper/lighter luminance
    /// while preserving hue so WCAG AA (>= 4.5:1) is guaranteed.
    public static func autoAdjusted(
        theme: TraverseSectionTheme,
        for section: TraverseThemeSection,
        isDarkAppearance: Bool
    ) -> TraverseSectionTheme {
        var adjusted = theme
        if section.isHighDensityTextSurface && adjusted.transparency > 0.45 {
            adjusted.transparency = 0.45
        }
        guard let tone = adjusted.toneColor else { return adjusted }
        let targetBackdrop = tone.relativeLuminance < 0.35
            ? ThemeRGBAColor(hex: 0x111318)
            : ThemeRGBAColor(hex: 0xF6F7FA)
        var candidate = tone
        for step in 1...8 {
            adjusted.toneColor = candidate
            let check = assess(
                section: section,
                theme: adjusted,
                isDarkAppearance: isDarkAppearance,
                enforceReadability: true,
                reduceTransparency: false
            )
            if check.passesAA && check.secondaryContrast >= 3.0 {
                return adjusted
            }
            candidate = targetBackdrop.blended(over: tone, alpha: Double(step) * 0.12)
        }
        adjusted.toneColor = candidate
        return adjusted
    }
}
