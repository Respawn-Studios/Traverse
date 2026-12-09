import AppKit
import SwiftUI
import ExplorerCore

/// Shared dynamic theme resolver for SwiftUI mini-previews across Onboarding,
/// Settings, Theme Studio, Sidebar Customizer, Traverse Tour, and Editor Tour.
@MainActor
struct ThemedPreviewPalette {
    let configuration: TraverseThemeConfiguration
    let appearance: BrowserAppearance

    init(settings: BrowserSettings?) {
        self.configuration = settings?.theme ?? .systemNative
        self.appearance = settings?.appearance ?? .system
    }

    func surfaceFill(for section: TraverseThemeSection) -> Color {
        let resolved = BrowserThemeResolver.resolve(
            section: section,
            configuration: configuration,
            appAppearance: appearance
        )
        let base = resolved.assessment.effectiveBackground.swiftUIColor
        return resolved.isGlass ? base.opacity(max(0.22, resolved.assessment.clampedVeilAlpha)) : base
    }

    func primaryText(for section: TraverseThemeSection) -> Color {
        let resolved = BrowserThemeResolver.resolve(
            section: section,
            configuration: configuration,
            appAppearance: appearance
        )
        return resolved.assessment.polarity == .lightText ? Color.white.opacity(0.92) : Color.black.opacity(0.88)
    }

    func secondaryText(for section: TraverseThemeSection) -> Color {
        let resolved = BrowserThemeResolver.resolve(
            section: section,
            configuration: configuration,
            appAppearance: appearance
        )
        return resolved.assessment.polarity == .lightText ? Color.white.opacity(0.60) : Color.black.opacity(0.55)
    }

    func accent(for section: TraverseThemeSection) -> Color {
        configuration.effectiveAccent(for: section)?.swiftUIColor ?? InterfaceAccent.color
    }

    var usesAnyGlass: Bool {
        configuration.anySectionUsesLiquidGlass
    }

    func usesGlass(for section: TraverseThemeSection) -> Bool {
        configuration.effectiveTheme(for: section).material == .liquidGlass
    }

    var glassBackdropGradient: LinearGradient {
        LinearGradient(
            colors: [Color.blue.opacity(0.32), Color.purple.opacity(0.24), Color.teal.opacity(0.28)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// Compact `?` help badge for Onboarding and Settings.
/// Shows a native tooltip on hover and opens a crisp plain-language popover on click.
struct SettingHelpBadge: View {
    let text: String
    @State private var showingPopover = false

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel("Help")
        .accessibilityHint(text)
        .popover(isPresented: $showingPopover, arrowEdge: .trailing) {
            Text(text)
                .interfaceFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 270, alignment: .leading)
                .padding(12)
        }
    }
}

/// Live miniature preview of the browser pane layout reflecting address bar position
/// (Top Explorer vs Bottom Finder), Glass vs Solid surface, titlebar menus, and Finder tag dots.
struct AddressBarLayoutPreviewView: View {
    @ObservedObject var settings: BrowserSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let animate = settings.motion.allows(.pages) && !reduceMotion
        let palette = ThemedPreviewPalette(settings: settings)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Live layout preview")
                    .interfaceFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(settings.showsPathBar ? "Bottom path bar (Finder)" : "Top address bar (Explorer)")
                    .interfaceFont(.caption2)
                    .foregroundStyle(.secondary)
            }
            ZStack {
                if palette.usesAnyGlass {
                    palette.glassBackdropGradient
                }
                VStack(spacing: 0) {
                    // Titlebar / menu strip
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Circle().fill(Color.red.opacity(0.82)).frame(width: 7, height: 7)
                            Circle().fill(Color.yellow.opacity(0.82)).frame(width: 7, height: 7)
                            Circle().fill(Color.green.opacity(0.82)).frame(width: 7, height: 7)
                        }
                        if settings.showsCommandRow {
                            Text("File  View  Go  Settings")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(palette.secondaryText(for: .titleAndTabs))
                        }
                        Spacer()
                        Text("Traverse")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText(for: .titleAndTabs).opacity(0.8))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.surfaceFill(for: .titleAndTabs))

                    Divider()

                    HStack(spacing: 0) {
                        // Mini sidebar
                        VStack(alignment: .leading, spacing: 4) {
                            miniSidebarRow(icon: "desktopcomputer", title: "This Mac", selected: false, palette: palette)
                            miniSidebarRow(icon: "house", title: "Home", selected: true, palette: palette)
                            miniSidebarRow(icon: "arrow.down.circle", title: "Downloads", selected: false, palette: palette)
                            if settings.showsSidebarTags {
                                HStack(spacing: 3) {
                                    Circle().fill(Color.red).frame(width: 5, height: 5)
                                    Circle().fill(Color.blue).frame(width: 5, height: 5)
                                    Circle().fill(Color.green).frame(width: 5, height: 5)
                                }
                                .padding(.top, 3)
                                .padding(.leading, 4)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(6)
                        .frame(width: 74, alignment: .leading)
                        .background(palette.surfaceFill(for: .sidebar))

                        Divider()

                        // Mini browser pane
                        VStack(spacing: 0) {
                            if !settings.showsPathBar {
                                miniAddressBar(palette: palette)
                                Divider()
                            }

                            // Mini file rows
                            VStack(alignment: .leading, spacing: 3) {
                                miniFileRow(icon: "folder.fill", name: "Projects", tagColor: .blue, isFolder: true, palette: palette)
                                miniFileRow(icon: "doc.text", name: settings.showsFileExtensions ? "Notes.md" : "Notes", tagColor: .green, isFolder: false, palette: palette)
                                miniFileRow(icon: "photo", name: settings.showsFileExtensions ? "Banner.png" : "Banner", tagColor: nil, isFolder: false, palette: palette)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                            if settings.showsPathBar {
                                Divider()
                                miniAddressBar(palette: palette)
                            }
                        }
                        .background(palette.surfaceFill(for: .fileContent))
                    }
                    .frame(height: 98)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75))
            .animation(animate ? .easeInOut(duration: 0.18 * settings.motion.mode.durationScale) : nil, value: settings.showsPathBar)
            .animation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil, value: settings.showsCommandRow)
            .animation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil, value: settings.showsFinderTagDots)
            .animation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil, value: settings.theme)
        }
    }

    private func miniAddressBar(palette: ThemedPreviewPalette) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.left").font(.system(size: 7.5)).foregroundStyle(palette.secondaryText(for: .navigationBar))
            Image(systemName: "chevron.right").font(.system(size: 7.5)).foregroundStyle(palette.secondaryText(for: .navigationBar))
            HStack(spacing: 3) {
                Image(systemName: "folder").font(.system(size: 8)).foregroundStyle(palette.secondaryText(for: .navigationBar))
                Text("Macintosh HD ▸ Users ▸ Home")
                    .font(.system(size: 8.5))
                    .foregroundStyle(palette.primaryText(for: .navigationBar))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(palette.primaryText(for: .navigationBar).opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(palette.surfaceFill(for: .navigationBar))
    }

    private func miniSidebarRow(icon: String, title: String, selected: Bool, palette: ThemedPreviewPalette) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 8)).foregroundStyle(selected ? palette.accent(for: .sidebar) : palette.secondaryText(for: .sidebar))
            Text(title).font(.system(size: 8.5)).foregroundStyle(palette.primaryText(for: .sidebar)).lineLimit(1)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? palette.accent(for: .sidebar).opacity(0.22) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }

    private func miniFileRow(icon: String, name: String, tagColor: Color?, isFolder: Bool, palette: ThemedPreviewPalette) -> some View {
        let iconTint: Color = (isFolder && tagColor != nil) ? tagColor! : palette.secondaryText(for: .fileContent)
        return HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 8.5)).foregroundStyle(iconTint)
            Text(name).font(.system(size: 9)).foregroundStyle(palette.primaryText(for: .fileContent)).lineLimit(1)
            if settings.showsFinderTagDots, let tagColor {
                Circle().fill(tagColor).frame(width: 5, height: 5)
            }
            Spacer()
        }
    }
}

/// Live miniature preview of the Address Bar suggestion dropdown updating immediately
/// as the user adjusts suggestion presentation, saved folder names, and visit history.
struct AddressDropdownLivePreviewView: View {
    @ObservedObject var settings: BrowserSettings

    var body: some View {
        let showsInline = settings.addressPresentation.showsInline
        let showsDropdown = settings.addressPresentation.showsDropdown
        let palette = ThemedPreviewPalette(settings: settings)

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Address bar suggestion preview")
                    .interfaceFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(settings.addressPresentation.rawValue)
                    .interfaceFont(.caption2)
                    .foregroundStyle(.secondary)
            }

            ZStack {
                if palette.usesGlass(for: .navigationBar) || palette.usesGlass(for: .popoversAndCards) {
                    palette.glassBackdropGradient
                } else {
                    palette.surfaceFill(for: .navigationBar)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 0) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10))
                            .foregroundStyle(palette.secondaryText(for: .navigationBar))
                            .padding(.trailing, 6)
                        Text("proj")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.primaryText(for: .navigationBar))
                        if showsInline {
                            Text("ects")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.secondaryText(for: .navigationBar).opacity(0.65))
                        }
                        Spacer()
                        Text("Tab to complete")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.secondaryText(for: .navigationBar).opacity(0.75))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(palette.surfaceFill(for: .navigationBar), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.accent(for: .navigationBar).opacity(0.65), lineWidth: 1))

                    if showsDropdown {
                        VStack(alignment: .leading, spacing: 3) {
                            if settings.ranksAddressVisits {
                                previewSuggestionRow(
                                    name: "Projects",
                                    detail: "Mac folder · /Volumes/Workspace/Projects",
                                    badge: "Frequent",
                                    highlighted: true,
                                    palette: palette
                                )
                            } else {
                                previewSuggestionRow(
                                    name: "Projects",
                                    detail: "Mac folder · ~/Projects",
                                    badge: nil,
                                    highlighted: true,
                                    palette: palette
                                )
                            }
                            if settings.privateNamesAddressSuggestions {
                                previewSuggestionRow(
                                    name: "Client Proposals",
                                    detail: "Saved folder name · ~/Documents/Proposals",
                                    badge: "Saved name",
                                    highlighted: false,
                                    palette: palette
                                )
                            }
                            previewSuggestionRow(
                                name: "Project Archive",
                                detail: "Indexed folder · /Volumes/Workspace/Archive",
                                badge: nil,
                                highlighted: false,
                                palette: palette
                            )
                        }
                        .padding(6)
                        .background(palette.surfaceFill(for: .popoversAndCards), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
                    } else if !showsInline {
                        Text("Suggestions are off. Type a full path and press Return to open it.")
                            .interfaceFont(.caption)
                            .foregroundStyle(palette.secondaryText(for: .navigationBar))
                            .padding(.horizontal, 4)
                    }
                }
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        }
    }

    private func previewSuggestionRow(
        name: String,
        detail: String,
        badge: String?,
        highlighted: Bool,
        palette: ThemedPreviewPalette
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundStyle(palette.secondaryText(for: .popoversAndCards))
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.primaryText(for: .popoversAndCards))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(palette.secondaryText(for: .popoversAndCards))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(palette.primaryText(for: .popoversAndCards).opacity(0.08), in: Capsule())
                    }
                }
                Text(detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(palette.secondaryText(for: .popoversAndCards))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(highlighted ? palette.accent(for: .popoversAndCards).opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
    }
}
