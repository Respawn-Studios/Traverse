import AppKit
import ExplorerCore
import SwiftUI

/// Single shared non-modal Theme Studio window so users can adjust Liquid Glass
/// transparency, custom tones, and per-section overrides while watching their
/// open Traverse browser windows update live.
@MainActor
final class TraverseThemeStudioWindowController: NSObject, NSWindowDelegate {
    static let shared = TraverseThemeStudioWindowController()

    private var window: NSWindow?

    func show(settings: BrowserSettings, relativeTo owner: NSWindow? = nil) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let host = InterfaceHostingController(
            rootView: TraverseThemeStudioView(settings: settings)
        )
        let viewport = ToolWindowChrome.initialViewport(
            size: NSSize(width: 820, height: 610),
            minimum: NSSize(width: 680, height: 500),
            scale: settings.interfaceSize.scale
        )
        let win = ToolWindowChrome.makeWindow(
            title: "Traverse Theme Studio",
            size: viewport.size,
            minimumSize: viewport.minimum,
            content: host
        )
        ToolWindowChrome.install(
            in: win,
            settings: settings,
            initialContentSize: viewport.size,
            minimumContentSize: viewport.minimum
        )
        ToolWindowChrome.position(win, relativeTo: owner)
        win.delegate = self
        window = win
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            window = nil
        }
    }
}

/// Compact Theme & Liquid Glass summary card embedded in Settings -> Appearance.
struct TraverseThemeSettingsSummaryCard: View {
    @ObservedObject var settings: BrowserSettings
    @State private var hoveredPresetID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Theme & Liquid Glass Studio")
                        .interfaceFont(.headline)
                    Text("Customize Solid and Liquid Glass tones, independent glass transparency, and per-section overrides.")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Theme Studio…") {
                    TraverseThemeStudioWindowController.shared.show(settings: settings, relativeTo: NSApp.keyWindow)
                }
                .buttonStyle(.borderedProminent)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 8) {
                ForEach(TraverseThemeConfiguration.builtInPresets) { preset in
                    let selected = settings.theme.presetID == preset.id
                    let hovered = hoveredPresetID == preset.id
                    Button {
                        settings.theme = settings.theme.applying(preset: preset, mode: .palettePreservingLayout)
                    } label: {
                        HStack(spacing: 7) {
                            ZStack {
                                Circle()
                                    .fill(preset.swatchPrimary.swiftUIColor)
                                    .frame(width: 18, height: 18)
                                Circle()
                                    .fill(preset.swatchAccent.swiftUIColor)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 5, y: 5)
                            }
                            Text(preset.name)
                                .interfaceFont(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selected ? InterfaceAccent.color.opacity(0.18) : Color.primary.opacity(hovered ? 0.08 : 0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(selected ? InterfaceAccent.color : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 1)
                        )
                        .scaleEffect(hovered && settings.motion.allows(.microAnimations) ? 1.02 : 1.0)
                        .animation(settings.motion.allows(.microAnimations) ? .easeOut(duration: 0.14) : nil, value: hovered)
                    }
                    .buttonStyle(.plain)
                    .onHover { isHovering in
                        hoveredPresetID = isHovering ? preset.id : (hoveredPresetID == preset.id ? nil : hoveredPresetID)
                    }
                }
            }

            HStack(spacing: 12) {
                Toggle("Protect readability (WCAG AA)", isOn: Binding(
                    get: { settings.theme.enforceReadability },
                    set: { value in
                        var updated = settings.theme
                        updated.enforceReadability = value
                        settings.theme = updated
                    }
                ))
                SettingHelpBadge(text: "Automatically keeps text polarity crisp and maintains a subtle veil on dense text surfaces so file names stay readable.")
                Spacer()
                if settings.theme != .systemNative {
                    Button("Reset Theme") {
                        settings.theme = .systemNative
                    }
                    .buttonStyle(.borderless)
                    .interfaceFont(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private enum ThemeEditorScope: Hashable, Identifiable {
    case global
    case section(TraverseThemeSection)

    var id: String {
        switch self {
        case .global: return "global"
        case .section(let section): return section.rawValue
        }
    }

    var title: String {
        switch self {
        case .global: return "Global Default"
        case .section(let section): return section.title
        }
    }

    var subtitle: String {
        switch self {
        case .global: return "Applies to every section unless a section has its own override."
        case .section(let section): return section.subtitle
        }
    }

    var iconName: String {
        switch self {
        case .global: return "globe"
        case .section(.sidebar): return "sidebar.left"
        case .section(.titleAndTabs): return "macwindow"
        case .section(.navigationBar): return "arrow.left.arrow.right.square"
        case .section(.fileContent): return "list.bullet.rectangle"
        case .section(.statusBar): return "dock.rectangle"
        case .section(.editorChrome): return "chevron.left.forwardslash.chevron.right"
        case .section(.popoversAndCards): return "rectangle.on.rectangle"
        }
    }
}

struct TraverseThemeStudioView: View {
    @ObservedObject var settings: BrowserSettings
    @State private var scope: ThemeEditorScope = .global
    @State private var hoveredPresetID: String?
    @State private var hoveredToneName: String?

    private var activeSectionForAssessment: TraverseThemeSection {
        switch scope {
        case .global: return .navigationBar
        case .section(let section): return section
        }
    }

    private var currentThemeSlice: TraverseSectionTheme {
        switch scope {
        case .global:
            return settings.theme.global
        case .section(let section):
            return settings.theme.effectiveTheme(for: section)
        }
    }

    private var hasSectionOverride: Bool {
        guard case .section(let section) = scope else { return false }
        return settings.theme.hasOverride(for: section)
    }

    private var isDark: Bool {
        BrowserThemeResolver.isDarkAppearance(settings.appearance)
    }

    private var currentAssessment: ThemeContrastEngine.ContrastAssessment {
        ThemeContrastEngine.assess(
            section: activeSectionForAssessment,
            theme: currentThemeSlice,
            isDarkAppearance: isDark,
            enforceReadability: settings.theme.enforceReadability,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
    }

    private func mutateActiveSlice(_ transform: (inout TraverseSectionTheme) -> Void) {
        var updated = settings.theme
        updated.presetID = "custom"
        switch scope {
        case .global:
            transform(&updated.global)
        case .section(let section):
            var slice = updated.sectionOverrides[section] ?? updated.global
            transform(&slice)
            updated.sectionOverrides[section] = slice
        }
        settings.theme = updated
    }

    var body: some View {
        HSplitView {
            // Left rail: Scope list + live mini preview
            VStack(alignment: .leading, spacing: 12) {
                Text("Live Preview")
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                ThemeStudioMiniPreview(
                    configuration: settings.theme,
                    appAppearance: settings.appearance,
                    selectedScope: $scope
                )

                Divider()

                Text("Sections")
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        scopeRow(.global)
                        Divider().padding(.vertical, 4)
                        ForEach(TraverseThemeSection.allCases) { section in
                            scopeRow(.section(section))
                        }
                    }
                }

                Divider()

                HStack {
                    Button("Reset All") {
                        settings.theme = .systemNative
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
            }
            .padding(14)
            .frame(minWidth: 230, idealWidth: 250, maxWidth: 290)

            // Right inspector: Presets + Section controls
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    presetsSection
                    Divider()
                    scopeHeader
                    materialAndTransparencySection
                    toneColorSection
                    accentAndSelectionSection
                    readabilitySection
                }
                .padding(18)
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .interfaceAppearance(settings.appearance)
    }

    @ViewBuilder
    private func scopeRow(_ item: ThemeEditorScope) -> some View {
        let isSelected = scope == item
        let isOverridden: Bool = {
            if case .section(let section) = item { return settings.theme.hasOverride(for: section) }
            return false
        }()
        Button {
            scope = item
        } label: {
            HStack(spacing: 8) {
                Image(systemName: item.iconName)
                    .frame(width: 16)
                    .foregroundStyle(isSelected ? InterfaceAccent.color : .secondary)
                Text(item.title)
                    .interfaceFont(.callout)
                    .lineLimit(1)
                Spacer()
                if isOverridden {
                    Text("Custom")
                        .interfaceFont(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(InterfaceAccent.color.opacity(0.18), in: Capsule())
                        .foregroundStyle(InterfaceAccent.color)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? InterfaceAccent.color.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Built-In Presets")
                    .interfaceFont(.headline)
                Spacer()
                if settings.theme.presetID == "custom" {
                    Text("Custom Theme")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                ForEach(TraverseThemeConfiguration.builtInPresets) { preset in
                    let selected = settings.theme.presetID == preset.id
                    let hovered = hoveredPresetID == preset.id
                    Button {
                        settings.theme = settings.theme.applying(preset: preset, mode: .palettePreservingLayout)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle().fill(preset.swatchPrimary.swiftUIColor).frame(width: 14, height: 14)
                                Circle().fill(preset.swatchSecondary.swiftUIColor).frame(width: 14, height: 14)
                                Circle().fill(preset.swatchAccent.swiftUIColor).frame(width: 10, height: 10)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(InterfaceAccent.color)
                                }
                            }
                            Text(preset.name)
                                .interfaceFont(.callout)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text(preset.summary)
                                .interfaceFont(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selected ? InterfaceAccent.color.opacity(0.14) : Color.primary.opacity(hovered ? 0.08 : 0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(selected ? InterfaceAccent.color : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 1)
                        )
                        .scaleEffect(hovered && settings.motion.allows(.microAnimations) ? 1.02 : 1.0)
                        .animation(settings.motion.allows(.microAnimations) ? .easeOut(duration: 0.14) : nil, value: hovered)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredPresetID = hovering ? preset.id : (hoveredPresetID == preset.id ? nil : hoveredPresetID)
                    }
                }
            }
        }
    }

    private var scopeHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(scope.title)
                    .interfaceFont(.title3)
                Text(scope.subtitle)
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if case .section(let section) = scope {
                if hasSectionOverride {
                    Button("Inherit Global") {
                        var updated = settings.theme
                        updated.sectionOverrides.removeValue(forKey: section)
                        updated.presetID = "custom"
                        settings.theme = updated
                    }
                    .buttonStyle(.bordered)
                } else {
                    Text("Inheriting Global")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
        }
    }

    private var materialAndTransparencySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Surface Material")
                    .interfaceFont(.headline)
                SettingHelpBadge(text: "Liquid Glass blends live desktop vibrancy with your tone color. Solid uses an opaque custom surface.")
                Spacer()
                Picker("Material", selection: Binding(
                    get: { currentThemeSlice.material },
                    set: { value in mutateActiveSlice { $0.material = value } }
                )) {
                    ForEach(TraverseSurfaceMaterial.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

            if currentThemeSlice.material == .liquidGlass {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Liquid Glass Transparency")
                            .interfaceFont(.callout)
                        SettingHelpBadge(text: "Controls glass clarity independently of macOS System Settings. Lower values add a protective frosted veil; higher values switch to crystal-clear glass.")
                        Spacer()
                        Text("\(Int((currentThemeSlice.transparency * 100).rounded()))%")
                            .interfaceFont(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { currentThemeSlice.transparency },
                            set: { value in mutateActiveSlice { $0.transparency = value } }
                        ),
                        in: 0...1,
                        step: 0.02
                    )
                    HStack {
                        Text("Opaque Veil").interfaceFont(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text("Balanced Frost").interfaceFont(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text("Crystal Clear").interfaceFont(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private var toneColorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Surface Color Tone")
                    .interfaceFont(.headline)
                Spacer()
                if currentThemeSlice.toneColor != nil {
                    Button("Use System Native") {
                        mutateActiveSlice { $0.toneColor = nil }
                    }
                    .buttonStyle(.borderless)
                    .interfaceFont(.caption)
                }
                ColorPicker(
                    "Custom Tone",
                    selection: Binding(
                        get: { (currentThemeSlice.toneColor ?? ThemeRGBAColor(hex: 0x20242B)).swiftUIColor },
                        set: { color in
                            if let rgba = ThemeRGBAColor(nsColor: NSColor(color)) {
                                mutateActiveSlice {
                                    $0.toneColor = rgba
                                    if $0.tintStrength < 0.15 { $0.tintStrength = 0.35 }
                                }
                            }
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(ThemeRGBAColor.curatedTones, id: \.name) { entry in
                    let isSelected = currentThemeSlice.toneColor?.hexString == entry.color.hexString
                    let hovered = hoveredToneName == entry.name
                    Button {
                        mutateActiveSlice {
                            $0.toneColor = entry.color
                            if $0.tintStrength < 0.15 { $0.tintStrength = 0.36 }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(entry.color.swiftUIColor)
                                .frame(width: 13, height: 13)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75))
                            Text(entry.name)
                                .interfaceFont(.caption2)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? InterfaceAccent.color.opacity(0.18) : Color.primary.opacity(hovered ? 0.08 : 0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isSelected ? InterfaceAccent.color : Color.clear, lineWidth: 1.2)
                        )
                        .scaleEffect(hovered && settings.motion.allows(.microAnimations) ? 1.03 : 1.0)
                        .animation(settings.motion.allows(.microAnimations) ? .easeOut(duration: 0.12) : nil, value: hovered)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredToneName = hovering ? entry.name : (hoveredToneName == entry.name ? nil : hoveredToneName)
                    }
                }
            }

            if currentThemeSlice.toneColor != nil {
                HStack {
                    Text("Tone Intensity")
                        .interfaceFont(.callout)
                    Slider(
                        value: Binding(
                            get: { currentThemeSlice.tintStrength },
                            set: { value in mutateActiveSlice { $0.tintStrength = value } }
                        ),
                        in: 0.08...1.0,
                        step: 0.02
                    )
                    Text("\(Int((currentThemeSlice.tintStrength * 100).rounded()))%")
                        .interfaceFont(.caption)
                        .monospacedDigit()
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
    }

    private var accentAndSelectionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Accent & Selection")
                    .interfaceFont(.headline)
                Spacer()
                Picker("Selection Style", selection: Binding(
                    get: { currentThemeSlice.selectionStyle },
                    set: { value in mutateActiveSlice { $0.selectionStyle = value } }
                )) {
                    ForEach(ThemeSelectionStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 240)
            }

            HStack(spacing: 8) {
                Button("System") {
                    var updated = settings.theme
                    updated.presetID = "custom"
                    switch scope {
                    case .global: updated.globalAccent = nil
                    case .section(let section):
                        var slice = updated.sectionOverrides[section] ?? updated.global
                        slice.accentColor = nil
                        updated.sectionOverrides[section] = slice
                    }
                    settings.theme = updated
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                ForEach(ThemeRGBAColor.curatedAccents, id: \.name) { accent in
                    let activeAccent: ThemeRGBAColor? = {
                        switch scope {
                        case .global: return settings.theme.globalAccent
                        case .section(let section): return settings.theme.effectiveAccent(for: section)
                        }
                    }()
                    let isSelected = activeAccent?.hexString == accent.color.hexString
                    Button {
                        var updated = settings.theme
                        updated.presetID = "custom"
                        switch scope {
                        case .global: updated.globalAccent = accent.color
                        case .section(let section):
                            var slice = updated.sectionOverrides[section] ?? updated.global
                            slice.accentColor = accent.color
                            updated.sectionOverrides[section] = slice
                        }
                        settings.theme = updated
                    } label: {
                        Circle()
                            .fill(accent.color.swiftUIColor)
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white, lineWidth: isSelected ? 2 : 0)
                                    .padding(1)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(accent.name)
                }
                Spacer()
            }
        }
    }

    private var readabilitySection: some View {
        let assessment = currentAssessment
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: assessment.passesAA ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(assessment.passesAA ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                let ratioText = String(format: "%.1f:1", assessment.primaryContrast)
                let grade = assessment.passesAAA ? "WCAG AAA" : (assessment.passesAA ? "WCAG AA" : "Low Contrast")
                Text("\(grade) (\(ratioText))")
                    .interfaceFont(.callout)
                    .fontWeight(.medium)
                Text(assessment.passesAA
                     ? "Text and icons remain crisp over this surface."
                     : "This tone reduces text contrast. Click Fix Contrast to balance it automatically.")
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !assessment.passesAA {
                Button("Fix Contrast") {
                    let fixed = ThemeContrastEngine.autoAdjusted(
                        theme: currentThemeSlice,
                        for: activeSectionForAssessment,
                        isDarkAppearance: isDark
                    )
                    mutateActiveSlice { $0 = fixed }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill((assessment.passesAA ? Color.green : Color.orange).opacity(0.10))
        )
    }
}

private struct ThemeStudioMiniPreview: View {
    let configuration: TraverseThemeConfiguration
    let appAppearance: BrowserAppearance
    @Binding var selectedScope: ThemeEditorScope

    private func previewColor(for section: TraverseThemeSection) -> Color {
        let style = BrowserThemeResolver.resolve(
            section: section,
            configuration: configuration,
            appAppearance: appAppearance
        )
        let base = style.assessment.effectiveBackground.swiftUIColor
        return style.isGlass ? base.opacity(max(0.14, style.assessment.clampedVeilAlpha)) : base
    }

    private func textColor(for section: TraverseThemeSection) -> Color {
        let style = BrowserThemeResolver.resolve(
            section: section,
            configuration: configuration,
            appAppearance: appAppearance
        )
        return style.assessment.polarity == .lightText ? .white : .black
    }

    var body: some View {
        ZStack {
            // Subtle wallpaper gradient behind the mini window so Liquid Glass transparency is immediately visible
            LinearGradient(
                colors: [Color.blue.opacity(0.45), Color.purple.opacity(0.35), Color.teal.opacity(0.4)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(spacing: 1) {
                // Title & Tabs
                HStack(spacing: 4) {
                    Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                    RoundedRectangle(cornerRadius: 3).fill(textColor(for: .titleAndTabs).opacity(0.18)).frame(width: 44, height: 10)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(previewColor(for: .titleAndTabs))
                .onTapGesture { selectedScope = .section(.titleAndTabs) }

                // Nav Bar
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3).fill(textColor(for: .navigationBar).opacity(0.18)).frame(height: 10)
                    RoundedRectangle(cornerRadius: 3).fill(textColor(for: .navigationBar).opacity(0.14)).frame(width: 44, height: 10)
                }
                .padding(.horizontal, 8)
                .frame(height: 18)
                .background(previewColor(for: .navigationBar))
                .onTapGesture { selectedScope = .section(.navigationBar) }

                // Sidebar + File Content
                HStack(spacing: 1) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<4, id: \.self) { idx in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(textColor(for: .sidebar).opacity(idx == 0 ? 0.45 : 0.22))
                                .frame(width: idx == 0 ? 38 : 30, height: 5)
                        }
                        Spacer()
                    }
                    .padding(6)
                    .frame(width: 58)
                    .background(previewColor(for: .sidebar))
                    .onTapGesture { selectedScope = .section(.sidebar) }

                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<4, id: \.self) { idx in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(textColor(for: .fileContent).opacity(idx == 1 ? 0.40 : 0.20))
                                .frame(height: 6)
                        }
                        Spacer()
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity)
                    .background(previewColor(for: .fileContent))
                    .onTapGesture { selectedScope = .section(.fileContent) }
                }
                .frame(height: 76)

                // Status Bar
                HStack {
                    RoundedRectangle(cornerRadius: 2).fill(textColor(for: .statusBar).opacity(0.28)).frame(width: 36, height: 5)
                    Spacer()
                    RoundedRectangle(cornerRadius: 2).fill(textColor(for: .statusBar).opacity(0.28)).frame(width: 24, height: 5)
                }
                .padding(.horizontal, 8)
                .frame(height: 16)
                .background(previewColor(for: .statusBar))
                .onTapGesture { selectedScope = .section(.statusBar) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75))
            .padding(8)
        }
        .frame(height: 150)
    }
}
