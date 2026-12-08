import SwiftUI
import ExplorerCore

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
            VStack(spacing: 0) {
                // Titlebar / menu strip
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red.opacity(0.75)).frame(width: 7, height: 7)
                        Circle().fill(Color.yellow.opacity(0.75)).frame(width: 7, height: 7)
                        Circle().fill(Color.green.opacity(0.75)).frame(width: 7, height: 7)
                    }
                    if settings.showsCommandRow {
                        Text("File  View  Go  Settings")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Traverse")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(settings.navigationStyle == .glass ? Color.primary.opacity(0.05) : Color(nsColor: .windowBackgroundColor))

                Divider()

                HStack(spacing: 0) {
                    // Mini sidebar
                    VStack(alignment: .leading, spacing: 4) {
                        miniSidebarRow(icon: "desktopcomputer", title: "This Mac", selected: false)
                        miniSidebarRow(icon: "house", title: "Home", selected: true)
                        miniSidebarRow(icon: "arrow.down.circle", title: "Downloads", selected: false)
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
                    .background(settings.navigationStyle == .glass && settings.glassSidebar
                                ? Color.primary.opacity(0.04)
                                : Color(nsColor: .windowBackgroundColor))

                    Divider()

                    // Mini browser pane
                    VStack(spacing: 0) {
                        if !settings.showsPathBar {
                            miniAddressBar
                            Divider()
                        }

                        // Mini file rows
                        VStack(alignment: .leading, spacing: 3) {
                            miniFileRow(icon: "folder.fill", name: "Projects", tagColor: .blue)
                            miniFileRow(icon: "doc.text", name: settings.showsFileExtensions ? "Notes.md" : "Notes", tagColor: .green)
                            miniFileRow(icon: "photo", name: settings.showsFileExtensions ? "Banner.png" : "Banner", tagColor: nil)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                        if settings.showsPathBar {
                            Divider()
                            miniAddressBar
                        }
                    }
                    .background(settings.navigationStyle == .glass && settings.glassFileContent
                                ? Color.primary.opacity(0.025)
                                : Color(nsColor: .controlBackgroundColor))
                }
                .frame(height: 98)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            .animation(animate ? .easeInOut(duration: 0.18 * settings.motion.mode.durationScale) : nil, value: settings.showsPathBar)
            .animation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil, value: settings.showsCommandRow)
            .animation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil, value: settings.showsFinderTagDots)
        }
    }

    private var miniAddressBar: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.left").font(.system(size: 7.5)).foregroundStyle(.tertiary)
            Image(systemName: "chevron.right").font(.system(size: 7.5)).foregroundStyle(.tertiary)
            HStack(spacing: 3) {
                Image(systemName: "folder").font(.system(size: 8)).foregroundStyle(.secondary)
                Text("Macintosh HD ▸ Users ▸ Home")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(InterfaceAccent.color.opacity(0.07))
    }

    private func miniSidebarRow(icon: String, title: String, selected: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 8)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 8.5)).lineLimit(1)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.primary.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }

    private func miniFileRow(icon: String, name: String, tagColor: Color?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 8.5)).foregroundStyle(.secondary)
            Text(name).font(.system(size: 9)).lineLimit(1)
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

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 0) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 6)
                    Text("proj")
                        .font(.system(size: 11.5, weight: .medium))
                    if showsInline {
                        Text("ects")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text("Tab to complete")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(InterfaceAccent.color.opacity(0.55), lineWidth: 1))

                if showsDropdown {
                    VStack(alignment: .leading, spacing: 3) {
                        if settings.ranksAddressVisits {
                            previewSuggestionRow(
                                name: "Projects",
                                detail: "Mac folder · /Volumes/Workspace/Projects",
                                badge: "Frequent",
                                highlighted: true
                            )
                        } else {
                            previewSuggestionRow(
                                name: "Projects",
                                detail: "Mac folder · ~/Projects",
                                badge: nil,
                                highlighted: true
                            )
                        }
                        if settings.privateNamesAddressSuggestions {
                            previewSuggestionRow(
                                name: "Client Proposals",
                                detail: "Saved folder name · ~/Documents/Proposals",
                                badge: "Saved name",
                                highlighted: false
                            )
                        }
                        previewSuggestionRow(
                            name: "Project Archive",
                            detail: "Indexed folder · /Volumes/Workspace/Archive",
                            badge: nil,
                            highlighted: false
                        )
                    }
                    .padding(6)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
                } else if !showsInline {
                    Text("Suggestions are off. Type a full path and press Return to open it.")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
        }
    }

    private func previewSuggestionRow(name: String, detail: String, badge: String?, highlighted: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(name).font(.system(size: 11, weight: .medium))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
                Text(detail)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(highlighted ? InterfaceAccent.color.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
    }
}
