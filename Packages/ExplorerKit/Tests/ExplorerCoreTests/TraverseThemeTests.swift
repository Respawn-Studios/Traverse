import ExplorerCore
import Foundation
import Testing

@Suite("TraverseTheme and FinderTagModel")
struct TraverseThemeTests {
    @Test("All 8 built-in presets pass WCAG AA across every section in dark and light appearances")
    func presetsPassWCAG() {
        #expect(TraverseThemeConfiguration.builtInPresets.count == 8)
        for preset in TraverseThemeConfiguration.builtInPresets {
            for section in TraverseThemeSection.allCases {
                let effective = preset.configuration.effectiveTheme(for: section)
                for isDark in [true, false] {
                    let assessment = ThemeContrastEngine.assess(
                        section: section,
                        theme: effective,
                        isDarkAppearance: isDark,
                        enforceReadability: preset.configuration.enforceReadability,
                        reduceTransparency: false
                    )
                    #expect(assessment.passesAA, "Preset \(preset.id) section \(section.rawValue) dark=\(isDark) failed AA (\(assessment.primaryContrast))")
                }
            }
        }
    }

    @Test("Independent Liquid Glass transparency maps continuously to clear glass and veil alpha")
    func transparencyMappingAndReadabilityFloor() {
        let low = TraverseSectionTheme(material: .liquidGlass, toneColor: ThemeRGBAColor(hex: 0x161E31), tintStrength: 0.4, transparency: 0.15)
        let high = TraverseSectionTheme(material: .liquidGlass, toneColor: ThemeRGBAColor(hex: 0x161E31), tintStrength: 0.4, transparency: 0.90)

        let sidebarLow = ThemeContrastEngine.assess(section: .sidebar, theme: low, isDarkAppearance: true, enforceReadability: true, reduceTransparency: false)
        let sidebarHigh = ThemeContrastEngine.assess(section: .sidebar, theme: high, isDarkAppearance: true, enforceReadability: true, reduceTransparency: false)

        #expect(!sidebarLow.usesClearGlass)
        #expect(sidebarHigh.usesClearGlass)
        #expect(sidebarLow.clampedVeilAlpha > sidebarHigh.clampedVeilAlpha)

        // High-density text surfaces keep a readability floor when enforceReadability is on.
        let canvasHigh = ThemeContrastEngine.assess(section: .fileContent, theme: high, isDarkAppearance: true, enforceReadability: true, reduceTransparency: false)
        #expect(canvasHigh.clampedVeilAlpha >= 0.42)

        // Reduce Transparency forces opaque veil regardless of slider.
        let reduced = ThemeContrastEngine.assess(section: .sidebar, theme: high, isDarkAppearance: true, enforceReadability: true, reduceTransparency: true)
        #expect(reduced.clampedVeilAlpha == 1.0)
        #expect(!reduced.usesClearGlass)
    }

    @Test("Per-section overrides win over global theme and Codable round-trips cleanly")
    func sectionOverridesAndCodable() throws {
        var config = TraverseThemeConfiguration.systemNative
        config.global = TraverseSectionTheme(material: .liquidGlass, toneColor: ThemeRGBAColor(hex: 0x1D2D3D), tintStrength: 0.35, transparency: 0.72)
        config.sectionOverrides[.sidebar] = TraverseSectionTheme(material: .solid, toneColor: ThemeRGBAColor(hex: 0x111216), tintStrength: 0.9, transparency: 0.0)

        #expect(config.effectiveTheme(for: .sidebar).material == .solid)
        #expect(config.effectiveTheme(for: .navigationBar).material == .liquidGlass)
        #expect(config.hasOverride(for: .sidebar))
        #expect(!config.hasOverride(for: .navigationBar))
        #expect(config.anySectionUsesLiquidGlass)

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(TraverseThemeConfiguration.self, from: data)
        #expect(decoded == config)
    }

    @Test("autoAdjusted rescues mid-grey tones to WCAG AA")
    func autoAdjustedContrast() {
        let midTone = TraverseSectionTheme(
            material: .solid,
            toneColor: ThemeRGBAColor(hex: 0x777777),
            tintStrength: 0.95,
            transparency: 0.0
        )
        let fixed = ThemeContrastEngine.autoAdjusted(theme: midTone, for: .fileContent, isDarkAppearance: true)
        let assessment = ThemeContrastEngine.assess(
            section: .fileContent,
            theme: fixed,
            isDarkAppearance: true,
            enforceReadability: true,
            reduceTransparency: false
        )
        #expect(assessment.passesAA)
    }

    @Test("FinderTagItem parses native xattr strings and singleLineDisplayName strips Icon\\r")
    func finderTagAndSingleLineName() {
        let parsed = FinderTagItem.parseXattrEntry("Urgent\n6")
        #expect(parsed == FinderTagItem(name: "Urgent", colorIndex: 6))
        #expect(parsed?.xattrEntry == "Urgent\n6")

        let standard = FinderTagItem.parseXattrEntry("Blue")
        #expect(standard == FinderTagItem(name: "Blue", colorIndex: 4))

        #expect("Icon\r".singleLineDisplayName == "Icon")
        #expect("Line1\nLine2\u{2028}Line3".singleLineDisplayName == "Line1Line2Line3")
        #expect("Normal.txt".singleLineDisplayName == "Normal.txt")
    }

    @Test("Preset application preserves user layout/material in palettePreservingLayout mode and resets in fullPresetReset mode")
    func presetApplicationPreservesUserChoices() throws {
        let basePreset = try #require(TraverseThemeConfiguration.builtInPresets.first)
        let targetPreset = try #require(TraverseThemeConfiguration.builtInPresets.dropFirst().first { $0.configuration.globalAccent != nil })

        var config = basePreset.configuration
        config.global.material = .solid
        config.global.transparency = 0.0
        config.sectionOverrides[.sidebar] = TraverseSectionTheme(
            material: .liquidGlass,
            toneColor: ThemeRGBAColor(hex: 0x102030),
            tintStrength: 0.4,
            transparency: 0.62
        )

        let preserved = config.applying(preset: targetPreset, mode: .palettePreservingLayout)
        #expect(preserved.presetID == targetPreset.id)
        #expect(preserved.global.material == .solid)
        #expect(preserved.global.transparency == 0.0)
        #expect(preserved.sectionOverrides[.sidebar]?.material == .liquidGlass)
        #expect(preserved.sectionOverrides[.sidebar]?.transparency == 0.62)
        #expect(preserved.globalAccent == targetPreset.configuration.globalAccent)

        let reset = config.applying(preset: targetPreset, mode: .fullPresetReset)
        #expect(reset.global.material == targetPreset.configuration.global.material)
        #expect(reset.sectionOverrides == targetPreset.configuration.sectionOverrides)
    }
}
