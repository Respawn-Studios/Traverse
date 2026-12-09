import AppKit
import ExplorerCore
import SwiftUI

/// Optional visual walkthrough: read-only showcase with live shortcuts from the user's
/// active map and optional, explicit non-destructive "Try it" actions.
@MainActor final class TraverseTourModel: ObservableObject {
    struct FeatureChip: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let detail: String
    }

    @Published private(set) var page = 0
    let pageCount = 4
    let settings: BrowserSettings
    private weak var workspace: BrowserWorkspaceController?
    private weak var originatingBrowser: BrowserViewController?

    init(settings: BrowserSettings, browser: BrowserViewController? = nil) {
        self.settings = settings
        self.workspace = browser?.workspace
        self.originatingBrowser = browser
    }

    var activeBrowser: BrowserViewController? {
        if let workspace, !workspace.isClosing { return workspace.activeBrowser }
        return originatingBrowser
    }

    var title: String {
        switch page {
        case 0: "Find your way"
        case 1: "Make room for your work"
        case 2: "All your drives in one place"
        default: "Keep changes reviewable"
        }
    }

    var subtitle: String {
        switch page {
        case 0: "Jump anywhere with the address bar and instant search."
        case 1: "Browse two folders side by side with tabs and split panes."
        case 2: "Connect cloud storage and servers alongside local drives."
        default: "Track transfers, undo supported actions, and control conflicts."
        }
    }

    var symbol: String {
        switch page {
        case 0: "location.magnifyingglass"
        case 1: "rectangle.split.2x1"
        case 2: "externaldrive.connected.to.line.below"
        default: "arrow.uturn.backward.circle"
        }
    }

    var detail: String {
        switch page {
        case 0:
            "Jump to a folder from the address bar (\(key(.address))). Use the search menu to look in the current folder or This Mac. Your own saved names work on-device without AI."
        case 1:
            "Create a tab with \(key(.newTab)). Drag a tab to the edge of your files, or use View → Split Pane, to browse two places side by side. Save a layout profile to reuse it anytime."
        case 2:
            "Open This Mac or press \(key(.connectServer)) to add Google Drive, OneDrive, Dropbox, pCloud, SFTP, SMB, WebDAV, or S3. Drag files directly between any panes and press Space for Quick Look."
        default:
            "Open Operation Results to check your changes, or press \(key(.undo)) to undo a supported action. Configure conflict handling, sidebar styling, and defaults anytime in Settings."
        }
    }

    var featureChips: [FeatureChip] {
        switch page {
        case 0:
            return [
                .init(id: "addr", symbol: "text.cursor", title: "Address Bar", detail: key(.address)),
                .init(id: "search", symbol: "magnifyingglass", title: "Scoped Search", detail: key(.filter)),
                .init(id: "cmd", symbol: "command", title: "Command Palette", detail: key(.findCommand)),
                .init(id: "names", symbol: "tag", title: "Private Saved Names", detail: "Local only")
            ]
        case 1:
            return [
                .init(id: "tab", symbol: "plus.square", title: "New Tab", detail: key(.newTab)),
                .init(id: "split", symbol: "rectangle.split.2x1", title: "Split Pane", detail: "View → Split"),
                .init(id: "drag", symbol: "arrow.left.arrow.right", title: "Cross-Pane Drag", detail: "Zero prompts"),
                .init(id: "profiles", symbol: "square.stack.3d.up", title: "Layout Profiles", detail: key(.switchLaunchProfile))
            ]
        case 2:
            return [
                .init(id: "connect", symbol: "cloud", title: "Connect Drive", detail: key(.connectServer)),
                .init(id: "transfer", symbol: "arrow.triangle.2.circlepath", title: "Cloud to Cloud", detail: "Direct drag"),
                .init(id: "ql", symbol: "eye", title: "Quick Look", detail: "Space · \(key(.previewPane))"),
                .init(id: "sidebar", symbol: "sidebar.left", title: "Custom Sidebar", detail: "Right-click")
            ]
        default:
            return [
                .init(id: "results", symbol: "checkmark.circle", title: "Operation Results", detail: "Full history"),
                .init(id: "undo", symbol: "arrow.uturn.backward", title: "Exact Undo", detail: key(.undo)),
                .init(id: "conflicts", symbol: "arrow.triangle.branch", title: "Conflict Policy", detail: "Ask / Keep / Replace"),
                .init(id: "storage", symbol: "chart.pie", title: "Storage Analyzer", detail: "Treemap & Dupes")
            ]
        }
    }

    var tryActionTitle: String? {
        guard let browser = activeBrowser, !browser.isBrowserSuspended,
              browser.viewIfLoaded?.window?.attachedSheet == nil else { return nil }
        switch page {
        case 0: return "Try Address Bar"
        case 1: return browser.workspace?.canSplitActive(at: .trailing) == true ? "Try Split Pane" : nil
        case 2: return "Connect a Drive…"
        default: return "Open Settings…"
        }
    }

    func performTryAction() {
        guard let browser = activeBrowser, !browser.isBrowserSuspended,
              let window = browser.viewIfLoaded?.window, window.attachedSheet == nil else { return }
        window.makeKeyAndOrderFront(nil)
        switch page {
        case 0:
            browser.focusLocation(nil)
        case 1:
            if browser.workspace?.canSplitActive(at: .trailing) == true {
                browser.splitPaneRight(nil)
            }
        case 2:
            browser.addNetworkConnection(nil)
        default:
            browser.showSettings(nil)
        }
    }

    func next() { page = min(page + 1, pageCount - 1) }
    func back() { page = max(page - 1, 0) }
    func selectPage(_ index: Int) { page = min(max(index, 0), pageCount - 1) }

    func key(_ command: BrowserCommand) -> String {
        settings.shortcutMap.shortcuts(for: command).first?.display ?? command.title
    }
}

@MainActor final class TraverseTourController: NSWindowController, NSWindowDelegate {
    static let shared = TraverseTourController()
    private(set) var model: TraverseTourModel?
    init() { super.init(window: nil) }
    required init?(coder: NSCoder) { nil }

    func show(from browser: BrowserViewController) {
        if let window, window.isVisible { window.makeKeyAndOrderFront(nil); return }
        let model = TraverseTourModel(settings: browser.settings, browser: browser)
        let content = TraverseTourView(settings: browser.settings, model: model) { [weak self] in
            self?.window?.performClose(nil)
        }
        let viewport = ToolWindowChrome.initialViewport(
            size: .init(width: 640, height: 545),
            minimum: .init(width: 560, height: 495),
            scale: InterfaceMetrics.scale
        )
        let window = ToolWindowChrome.makeWindow(
            title: "A quick look around Traverse",
            size: viewport.size,
            minimumSize: viewport.minimum,
            styleMask: [.titled, .closable, .resizable]
        )
        window.contentMinSize = viewport.minimum
        let host = InterfaceHostingController(rootView: content)
        host.view.frame = NSRect(origin: .zero, size: viewport.size)
        window.contentViewController = host
        ToolWindowChrome.install(in: window, settings: browser.settings)
        window.setContentSize(viewport.size)
        window.delegate = self
        self.window = window
        self.model = model
        ToolWindowChrome.position(window, relativeTo: browser.view.window)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        model = nil; window = nil; contentViewController = nil
        Task { @MainActor in
            await Task.yield()
            closing.orderOut(nil); closing.contentViewController = nil; closing.contentView = nil
        }
    }
}

private struct TraverseTourView: View {
    @ObservedObject var settings: BrowserSettings
    @ObservedObject var model: TraverseTourModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let close: () -> Void

    private var pageAnimation: Animation? {
        guard !reduceMotion && settings.motion.allows(.pages) else { return nil }
        return .easeInOut(duration: 0.18 * settings.motion.mode.durationScale)
    }

    private var microMotionEnabled: Bool {
        !reduceMotion && settings.motion.allows(.microAnimations)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            progressBar
            ZStack {
                pageContent(for: model.page)
                    .id(model.page)
                    .transition(.opacity)
            }
            .animation(pageAnimation, value: model.page)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider().opacity(0.6)
            footer
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("traverse-optional-tour")
        #if DEBUG
        .background(RenderedToolSession(model: model).allowsHitTesting(false))
        #endif
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(InterfaceAccent.color.opacity(0.14))
                Image(systemName: model.symbol)
                    .interfaceFont(.system(size: 18, weight: .semibold))
                    .foregroundStyle(InterfaceAccent.color)
            }
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .interfaceFont(.title2.bold())
                Text(model.subtitle)
                    .interfaceFont(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(model.page + 1) of \(model.pageCount)")
                .interfaceFont(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
    }

    private var progressBar: some View {
        HStack(spacing: 6) {
            ForEach(0..<model.pageCount, id: \.self) { index in
                Button {
                    model.selectPage(index)
                } label: {
                    Capsule()
                        .fill(index <= model.page ? InterfaceAccent.color : Color.primary.opacity(0.14))
                        .frame(height: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Step \(index + 1) of \(model.pageCount)")
            }
        }
    }

    @ViewBuilder
    private func pageContent(for page: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                heroRender(for: page)
                Text(model.detail)
                    .interfaceFont(.callout)
                    .foregroundStyle(.primary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(model.featureChips) { chip in
                        HStack(spacing: 8) {
                            Image(systemName: chip.symbol)
                                .interfaceFont(.caption.weight(.semibold))
                                .foregroundStyle(InterfaceAccent.color)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(chip.title)
                                    .interfaceFont(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Text(chip.detail)
                                    .interfaceFont(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                        )
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private func heroRender(for page: Int) -> some View {
        switch page {
        case 0: TourAddressSearchMockup(addressShortcut: model.key(.address), animated: microMotionEnabled)
        case 1: TourSplitPaneMockup(animated: microMotionEnabled)
        case 2: TourDrivesCloudMockup(animated: microMotionEnabled)
        default: TourOperationsSafetyMockup(undoShortcut: model.key(.undo), animated: microMotionEnabled)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keep browsing while this stays open. Reopen it from Help → Show Me Around.")
                .interfaceFont(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if let actionTitle = model.tryActionTitle {
                    Button(actionTitle) { model.performTryAction() }
                }
                Spacer()
                if model.page > 0 {
                    Button("Back") { model.back() }
                }
                Button(model.page == model.pageCount - 1 ? "Done" : "Next") {
                    if model.page == model.pageCount - 1 { close() } else { model.next() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

// MARK: - Miniature App Visual Previews

private struct TourMockWindowFrame<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let palette = ThemedPreviewPalette(settings: InterfacePresentation.shared.settings)
        ZStack {
            if palette.usesAnyGlass {
                palette.glassBackdropGradient
            }
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34).opacity(0.85)).frame(width: 7, height: 7)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18).opacity(0.85)).frame(width: 7, height: 7)
                    Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25).opacity(0.85)).frame(width: 7, height: 7)
                    Spacer()
                    Text(title)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(palette.secondaryText(for: .titleAndTabs))
                    Spacer()
                    Color.clear.frame(width: 31, height: 7)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.surfaceFill(for: .titleAndTabs))

                Divider().opacity(0.5)

                content()
                    .background(palette.surfaceFill(for: .fileContent))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
    }
}

private struct TourAddressSearchMockup: View {
    let addressShortcut: String
    let animated: Bool
    @State private var pulse = false

    var body: some View {
        TourMockWindowFrame(title: "Traverse · Projects") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill").font(.system(size: 9)).foregroundStyle(InterfaceAccent.color)
                        Text("Macintosh HD").font(.system(size: 9.5, weight: .medium))
                        Text("›").font(.system(size: 9)).foregroundStyle(.tertiary)
                        Text("Users").font(.system(size: 9.5)).foregroundStyle(.secondary)
                        Text("›").font(.system(size: 9)).foregroundStyle(.tertiary)
                        Text("Projects").font(.system(size: 9.5, weight: .semibold))
                        Spacer()
                        Text(addressShortcut)
                            .font(.system(size: 8, weight: .semibold, design: .rounded))
                            .foregroundStyle(InterfaceAccent.color)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(InterfaceAccent.color.opacity(0.14)))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(InterfaceAccent.color.opacity(pulse ? 0.85 : 0.45), lineWidth: 1.2)
                    )

                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass").font(.system(size: 9)).foregroundStyle(.secondary)
                        Text("Search folder").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }

                VStack(alignment: .leading, spacing: 3) {
                    suggestionRow(icon: "folder.fill", title: "Projects/Traverse", badge: "Current", highlighted: true)
                    suggestionRow(icon: "arrow.down.circle.fill", title: "Downloads", badge: "Pinned", highlighted: false)
                    suggestionRow(icon: "tag.fill", title: "Tax Docs 2026", badge: "Saved Name · Local", highlighted: false)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
            }
            .padding(10)
        }
        .onAppear {
            guard animated else { return }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private func suggestionRow(icon: String, title: String, badge: String, highlighted: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 9.5))
                .foregroundStyle(highlighted ? InterfaceAccent.color : .secondary)
                .frame(width: 12)
            Text(title)
                .font(.system(size: 9.5, weight: highlighted ? .semibold : .regular))
            Spacer()
            Text(badge)
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(highlighted ? InterfaceAccent.color.opacity(0.14) : Color.clear)
        )
    }
}

private struct TourSplitPaneMockup: View {
    let animated: Bool
    @State private var drift = false

    var body: some View {
        TourMockWindowFrame(title: "Traverse · Dual Pane") {
            ZStack {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("PLACES").font(.system(size: 7.5, weight: .bold)).foregroundStyle(.tertiary)
                        sidebarRow("house.fill", "Home", active: false)
                        sidebarRow("arrow.down.circle", "Downloads", active: true)
                        Text("NETWORK").font(.system(size: 7.5, weight: .bold)).foregroundStyle(.tertiary).padding(.top, 3)
                        sidebarRow("cloud.fill", "OneDrive", active: false)
                        sidebarRow("externaldrive.connected.to.line.below", "Homelab SFTP", active: false)
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(width: 96, alignment: .leading)
                    .background(Color.primary.opacity(0.03))

                    Divider().opacity(0.5)

                    paneMock(tab: "Downloads", active: true, rows: [
                        ("doc.richtext.fill", "Roadmap.pdf", "4.2 MB", true),
                        ("photo.fill", "Banner.png", "1.8 MB", false),
                        ("folder.fill", "Exports", "12 items", false)
                    ])

                    Divider().opacity(0.6)

                    paneMock(tab: "OneDrive", active: false, rows: [
                        ("folder.fill", "Documents", "Folder", false),
                        ("folder.fill", "Shared Team", "Folder", false),
                        ("doc.text.fill", "Notes.md", "18 KB", false)
                    ])
                }
                .frame(height: 142)

                HStack(spacing: 4) {
                    Image(systemName: "doc.richtext.fill").font(.system(size: 9)).foregroundStyle(InterfaceAccent.color)
                    Text("Roadmap.pdf").font(.system(size: 9, weight: .semibold))
                    Image(systemName: "plus.circle.fill").font(.system(size: 10)).foregroundStyle(.green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(InterfaceAccent.color.opacity(0.75), lineWidth: 1))
                .shadow(color: Color.black.opacity(0.22), radius: 5, x: 0, y: 2)
                .offset(x: drift ? 54 : 26, y: 12)
            }
        }
        .onAppear {
            guard animated else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { drift = true }
        }
    }

    private func sidebarRow(_ icon: String, _ name: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 8.5)).foregroundStyle(active ? InterfaceAccent.color : .secondary)
            Text(name).font(.system(size: 8.5, weight: active ? .semibold : .regular)).lineLimit(1)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 4).fill(active ? Color.primary.opacity(0.09) : Color.clear))
    }

    private func paneMock(tab: String, active: Bool, rows: [(String, String, String, Bool)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(tab)
                    .font(.system(size: 8.5, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(active ? 0.10 : 0.05)))
                Image(systemName: "plus").font(.system(size: 8)).foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(5)
            .background(Color.primary.opacity(0.025))
            Divider().opacity(0.4)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 5) {
                        Image(systemName: row.0).font(.system(size: 9)).foregroundStyle(row.3 ? InterfaceAccent.color : .secondary)
                        Text(row.1).font(.system(size: 9, weight: row.3 ? .semibold : .regular)).lineLimit(1)
                        Spacer()
                        Text(row.2).font(.system(size: 8)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(row.3 ? InterfaceAccent.color.opacity(0.14) : Color.clear))
                }
            }
            .padding(5)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TourDrivesCloudMockup: View {
    let animated: Bool
    @State private var glow = false

    var body: some View {
        TourMockWindowFrame(title: "Traverse · This Mac & Network") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    driveCard(name: "Macintosh HD", detail: "232 GB free of 494 GB", fill: 0.53)
                    driveCard(name: "Workspace", detail: "1.65 TB free of 2.05 TB", fill: 0.20)
                }

                HStack(spacing: 6) {
                    providerPill("Google Drive", color: Color(red: 0.26, green: 0.52, blue: 0.96), icon: "triangle.fill")
                    providerPill("OneDrive", color: Color(red: 0.0, green: 0.47, blue: 0.84), icon: "cloud.fill")
                    providerPill("Dropbox", color: Color(red: 0.0, green: 0.38, blue: 1.0), icon: "shippingbox.fill")
                    providerPill("pCloud", color: Color(red: 0.10, green: 0.72, blue: 0.75), icon: "shield.fill")
                    providerPill("SFTP / SMB / S3", color: .secondary, icon: "server.rack")
                }

                HStack(spacing: 8) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(InterfaceAccent.color)
                    Text("Spacebar Quick Look works on local, cloud, and server files")
                        .font(.system(size: 9, weight: .medium))
                    Spacer()
                    Text("Space")
                        .font(.system(size: 8, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(InterfaceAccent.color.opacity(glow ? 0.22 : 0.12)))
                        .foregroundStyle(InterfaceAccent.color)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            }
            .padding(10)
        }
        .onAppear {
            guard animated else { return }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { glow = true }
        }
    }

    private func driveCard(name: String, detail: String, fill: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "internaldrive").font(.system(size: 10)).foregroundStyle(.secondary)
                Text(name).font(.system(size: 9.5, weight: .semibold))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule().fill(InterfaceAccent.color).frame(width: geo.size.width * fill)
                }
            }
            .frame(height: 4)
            Text(detail).font(.system(size: 8)).foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
    }

    private func providerPill(_ name: String, color: Color, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 8)).foregroundStyle(color)
            Text(name).font(.system(size: 8.5, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6))
    }
}

private struct TourOperationsSafetyMockup: View {
    let undoShortcut: String
    let animated: Bool
    @State private var barFill: CGFloat = 0.72

    var body: some View {
        TourMockWindowFrame(title: "Traverse · Operation Results & Safety") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Copied 3 items from pCloud to OneDrive")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Verified integrity · Source preserved · Zero silent overwrites")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Undo \(undoShortcut)")
                        .font(.system(size: 8.5, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(InterfaceAccent.color.opacity(0.14)))
                        .foregroundStyle(InterfaceAccent.color)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Conflict Policy").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            policyPill("Ask", selected: false)
                            policyPill("Keep Both", selected: true)
                            policyPill("Replace", selected: false)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.035)))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Storage Analyzer").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
                        HStack(spacing: 2) {
                            RoundedRectangle(cornerRadius: 2).fill(InterfaceAccent.color).frame(height: 12)
                            RoundedRectangle(cornerRadius: 2).fill(Color.orange.opacity(0.85)).frame(width: 44, height: 12)
                            RoundedRectangle(cornerRadius: 2).fill(Color.purple.opacity(0.8)).frame(width: 28, height: 12)
                            RoundedRectangle(cornerRadius: 2).fill(Color.green.opacity(0.75)).frame(width: 18, height: 12)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.035)))
                }

                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down.circle.fill").font(.system(size: 9)).foregroundStyle(InterfaceAccent.color)
                    Text("Live Transfer Status").font(.system(size: 8.5, weight: .medium)).foregroundStyle(.secondary)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule().fill(InterfaceAccent.color).frame(width: geo.size.width * barFill)
                        }
                    }
                    .frame(height: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.03)))
            }
            .padding(10)
        }
        .onAppear {
            guard animated else { return }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { barFill = 0.94 }
        }
    }

    private func policyPill(_ title: String, selected: Bool) -> some View {
        Text(title)
            .font(.system(size: 8, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(selected ? InterfaceAccent.color.opacity(0.16) : Color.primary.opacity(0.06)))
            .foregroundStyle(selected ? InterfaceAccent.color : .secondary)
    }
}

extension BrowserViewController {
    @objc func showTraverseTour(_ sender: Any?) { TraverseTourController.shared.show(from: self) }
}
