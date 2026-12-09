import AppKit
import SwiftUI

/// Optional visual walkthrough for Traverse's native Editor: read-only showcase
/// with four illustrated pages covering syntax/minimap editing, project sidebar
/// and instant search, Git diff and history, and seamless local/cloud saves.
@MainActor final class EditorTourModel: ObservableObject {
    struct FeatureChip: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let detail: String
    }

    @Published private(set) var page = 0
    let pageCount = 4
    let settings: BrowserSettings?

    init(settings: BrowserSettings?) {
        self.settings = settings
    }

    var title: String {
        switch page {
        case 0: "Fast native code editing"
        case 1: "Navigate projects effortlessly"
        case 2: "Track changes and diffs"
        default: "Edit local and cloud files"
        }
    }

    var subtitle: String {
        switch page {
        case 0: "Syntax highlighting, code minimap, and smart indentation built with AppKit."
        case 1: "Browse project files, jump to symbols, and search across open editors."
        case 2: "Inspect unsaved line markers, compare revisions, and review Git history."
        default: "Save straight back to local folders, SFTP/SMB servers, and cloud drives."
        }
    }

    var symbol: String {
        switch page {
        case 0: "chevron.left.forwardslash.chevron.right"
        case 1: "sidebar.left"
        case 2: "arrow.left.arrow.right.square"
        default: "icloud.and.arrow.up"
        }
    }

    var detail: String {
        switch page {
        case 0:
            "Open code, JSON, Markdown, and logs in tabs with live syntax checks, matching bracket highlights, indent guides, and an optional minimap along the trailing edge."
        case 1:
            "Toggle the Files sidebar to browse nearby folders without leaving your document. Press Cmd+P or Cmd+Shift+O to jump to symbols, tasks, and open buffers."
        case 2:
            "Unsaved edits are highlighted directly in the gutter. Compare against disk, clipboard, another open editor, or Git HEAD side by side with linked scrolling."
        default:
            "Edit files on Google Drive, OneDrive, Dropbox, pCloud, SFTP, or SMB just like local documents. Reopen this guide anytime from Help -> Show Editor Tour or Settings."
        }
    }

    var featureChips: [FeatureChip] {
        switch page {
        case 0:
            return [
                .init(id: "syntax", symbol: "paintbrush", title: "Live Syntax", detail: "Code, JSON, XML"),
                .init(id: "minimap", symbol: "sidebar.right", title: "Code Minimap", detail: "Overview strip"),
                .init(id: "indent", symbol: "increase.indent", title: "Smart Indent", detail: "Matches file style"),
                .init(id: "tabs", symbol: "rectangle.stack", title: "Native Tabs", detail: "Per-drive groups")
            ]
        case 1:
            return [
                .init(id: "sidebar", symbol: "sidebar.left", title: "Files Sidebar", detail: "Project tree"),
                .init(id: "find", symbol: "magnifyingglass", title: "Find & Replace", detail: "Cmd+F · Multi-tab"),
                .init(id: "symbols", symbol: "list.bullet.indent", title: "Symbol Outline", detail: "Jump to blocks"),
                .init(id: "cmd", symbol: "command", title: "Command Finder", detail: "All editor actions")
            ]
        case 2:
            return [
                .init(id: "gutter", symbol: "line.3.horizontal", title: "Change Gutter", detail: "Unsaved markers"),
                .init(id: "diff", symbol: "square.split.2x1", title: "Side-by-Side Diff", detail: "Linked scrolling"),
                .init(id: "git", symbol: "arrow.triangle.branch", title: "Git History", detail: "Compare revisions"),
                .init(id: "review", symbol: "checkmark.circle", title: "Unsaved Jump", detail: "Option+F7")
            ]
        default:
            return [
                .init(id: "cloud", symbol: "cloud", title: "Cloud Editing", detail: "Zero extra prompts"),
                .init(id: "remote", symbol: "server.rack", title: "SFTP & SMB", detail: "Verified write-back"),
                .init(id: "versions", symbol: "clock.arrow.circlepath", title: "Saved Versions", detail: "Remote recovery"),
                .init(id: "prefs", symbol: "slider.horizontal.3", title: "Editor Defaults", detail: "Settings -> Editor")
            ]
        }
    }

    func next() { page = min(page + 1, pageCount - 1) }
    func back() { page = max(page - 1, 0) }
    func selectPage(_ index: Int) { page = min(max(index, 0), pageCount - 1) }
}

@MainActor final class EditorTourController: NSWindowController, NSWindowDelegate {
    static let shared = EditorTourController()
    private(set) var model: EditorTourModel?

    init() { super.init(window: nil) }
    required init?(coder: NSCoder) { nil }

    static var isAutomatedVerificationLaunch: Bool {
        let args = ProcessInfo.processInfo.arguments
        if args.contains(where: {
            $0 == "--verify-ui" || $0 == "--native-check" || $0 == "--visual-qa-manifest"
                || $0 == "--visual-qa" || $0 == "--offscreen" || $0.hasPrefix("--check-")
        }) {
            return true
        }
        #if TRAVERSE_SFTP_EDITOR_QA
        if GeneratedSandboxReview.containerReviewRequested { return true }
        #endif
        #if TRAVERSE_ARCHIVE_DRIVE_QA
        if GeneratedArchiveDriveReview.requested { return true }
        #endif
        #if TRAVERSE_DRIVE_IMAGE_QA
        if GeneratedDriveImageReview.requested { return true }
        #endif
        return false
    }

    func showOnFirstLaunchIfNeeded(for editor: NativeTextEditorWindow) {
        guard !Self.isAutomatedVerificationLaunch,
              !editor.readOnlyPresentation,
              let settings = editor.commandDiscoverySettings,
              !settings.editorTourCompleted,
              let editorWindow = editor.window,
              editorWindow.frame.origin.x > -5000 else { return }
        settings.editorTourCompleted = true
        show(settings: settings, owner: editorWindow)
    }

    func show(settings: BrowserSettings?, owner: NSWindow?) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let model = EditorTourModel(settings: settings)
        let content = EditorTourView(model: model) { [weak self] in
            self?.window?.performClose(nil)
        }
        let viewport = ToolWindowChrome.initialViewport(
            size: .init(width: 640, height: 545),
            minimum: .init(width: 560, height: 495),
            scale: InterfaceMetrics.scale
        )
        let window = ToolWindowChrome.makeWindow(
            title: "Welcome to Traverse Editor",
            size: viewport.size,
            minimumSize: viewport.minimum,
            styleMask: [.titled, .closable, .resizable]
        )
        window.contentMinSize = viewport.minimum
        let host = InterfaceHostingController(rootView: content)
        host.view.frame = NSRect(origin: .zero, size: viewport.size)
        window.contentViewController = host
        ToolWindowChrome.install(in: window, settings: settings)
        window.setContentSize(viewport.size)
        window.delegate = self
        self.window = window
        self.model = model
        ToolWindowChrome.position(window, relativeTo: owner ?? NSApp.keyWindow ?? NSApp.mainWindow)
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

private struct EditorTourView: View {
    @ObservedObject var model: EditorTourModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let close: () -> Void

    private var pageAnimation: Animation? {
        guard !reduceMotion, model.settings?.motion.allows(.pages) ?? true else { return nil }
        let scale = model.settings?.motion.mode.durationScale ?? 1.0
        return .easeInOut(duration: 0.18 * scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    progressBar
                    visualStage
                        .frame(maxWidth: .infinity)
                        .frame(height: 196)
                        .id(model.page)
                        .transition(.opacity)
                    Text(model.detail)
                        .interfaceFont(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    featureGrid
                }
            }
            footer
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(pageAnimation, value: model.page)
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 40, height: 40)
                Image(systemName: model.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .interfaceFont(.title3)
                    .fontWeight(.semibold)
                Text(model.subtitle)
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(model.page + 1) of \(model.pageCount)")
                .interfaceFont(.caption)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
    }

    private var progressBar: some View {
        HStack(spacing: 6) {
            ForEach(0..<model.pageCount, id: \.self) { index in
                Button {
                    model.selectPage(index)
                } label: {
                    Capsule()
                        .fill(index == model.page ? Color.accentColor : Color.primary.opacity(0.15))
                        .frame(height: 4)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Page \(index + 1)")
            }
        }
    }

    @ViewBuilder
    private var visualStage: some View {
        switch model.page {
        case 0: EditorCodeMockup()
        case 1: EditorSidebarSearchMockup()
        case 2: EditorGitDiffMockup()
        default: EditorCloudSaveMockup()
        }
    }

    private var featureGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(model.featureChips) { chip in
                HStack(spacing: 9) {
                    Image(systemName: chip.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.accentColor.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(chip.title)
                            .interfaceFont(.caption)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                        Text(chip.detail)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                )
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reopen anytime from Help → Show Editor Tour or Settings → Editor.")
                .interfaceFont(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Close") { close() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if model.page > 0 {
                    Button("Back") { model.back() }
                }
                if model.page + 1 < model.pageCount {
                    Button("Next") { model.next() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Start Editing") { close() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}

// MARK: - Miniature Editor Mockup Frame

private struct EditorMockupFrame<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    @ViewBuilder let content: () -> Content

    private var palette: ThemedPreviewPalette {
        ThemedPreviewPalette(settings: InterfacePresentation.shared.settings)
    }

    private var frameBackground: Color {
        palette.surfaceFill(for: .editorChrome)
    }

    private var headerBackground: Color {
        palette.surfaceFill(for: .titleAndTabs)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(Color.red.opacity(0.75)).frame(width: 7, height: 7)
                    Circle().fill(Color.yellow.opacity(0.75)).frame(width: 7, height: 7)
                    Circle().fill(Color.green.opacity(0.75)).frame(width: 7, height: 7)
                }
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                Spacer()
                Text("UTF-8 · Swift")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(headerBackground)

            Divider().opacity(0.5)

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(frameBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.08), radius: 8, y: 3)
    }
}

// MARK: - Page 0: Native Code Editing & Minimap

private struct EditorCodeMockup: View {
    var body: some View {
        EditorMockupFrame(title: "StorageScanner.swift") {
            HStack(spacing: 0) {
                VStack(alignment: .trailing, spacing: 5) {
                    ForEach(1...7, id: \.self) { num in
                        Text("\(num)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(num == 4 ? Color.accentColor : .secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.03))

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 5) {
                    codeLine("struct", " StorageSummary", " {", kw: .purple, id: .blue)
                    codeLine("    let", " totalBytes: UInt64", "", kw: .purple, id: .teal)
                    codeLine("    let", " itemCount: Int", "", kw: .purple, id: .teal)
                    HStack(spacing: 0) {
                        codeLine("    func", " formattedSize()", " -> String {", kw: .purple, id: .orange)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color.accentColor.opacity(0.14)))
                    codeLine("        return", " ByteCountFormatter.string(totalBytes)", "", kw: .purple, id: .green)
                    codeLine("    }", "", "", kw: .primary, id: .primary)
                    codeLine("}", "", "", kw: .primary, id: .primary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().opacity(0.4)

                // Miniature code minimap
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(0..<12, id: \.self) { row in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(row == 3 || row == 4 ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.2))
                            .frame(width: CGFloat([26, 20, 22, 30, 28, 14, 18, 24, 16, 26, 20, 12][row]), height: 2.5)
                    }
                    Spacer()
                }
                .padding(8)
                .frame(width: 48)
                .background(Color.primary.opacity(0.025))
            }
        }
    }

    private func codeLine(_ prefix: String, _ middle: String, _ suffix: String, kw: Color, id: Color) -> some View {
        HStack(spacing: 0) {
            Text(prefix).foregroundStyle(kw)
            Text(middle).foregroundStyle(id)
            Text(suffix).foregroundStyle(.primary)
        }
        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
        .lineLimit(1)
    }
}

// MARK: - Page 1: Files Sidebar & Project Search

private struct EditorSidebarSearchMockup: View {
    var body: some View {
        EditorMockupFrame(title: "Project Workspace") {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("FILES")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                    sidebarItem("folder.fill", "Sources", selected: false, indent: 0)
                    sidebarItem("doc.text.fill", "App.swift", selected: true, indent: 8)
                    sidebarItem("doc.text", "Settings.swift", selected: false, indent: 8)
                    sidebarItem("doc.text", "EditorTour.swift", selected: false, indent: 8)
                    sidebarItem("folder", "Tests", selected: false, indent: 0)
                    Spacer()
                }
                .padding(10)
                .frame(width: 148)
                .background(Color.primary.opacity(0.035))

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("Find in Open Editors…")
                            .font(.system(size: 10.5, weight: .medium))
                        Spacer()
                        Text("3 matches")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1))

                    VStack(alignment: .leading, spacing: 5) {
                        matchRow("App.swift:42", "presentEditor(in:arrangement:)")
                        matchRow("Settings.swift:317", "editorTourCompleted = false")
                        matchRow("EditorTour.swift:124", "showOnFirstLaunchIfNeeded")
                    }
                    Spacer()
                }
                .padding(10)
            }
        }
    }

    private func sidebarItem(_ icon: String, _ name: String, selected: Bool, indent: CGFloat) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9.5))
                .foregroundStyle(selected ? .white : .secondary)
            Text(name)
                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .white : .primary)
            Spacer()
        }
        .padding(.leading, indent + 5)
        .padding(.trailing, 5)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : Color.clear))
    }

    private func matchRow(_ location: String, _ snippet: String) -> some View {
        HStack(spacing: 6) {
            Text(location)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.accentColor)
                .frame(width: 118, alignment: .leading)
            Text(snippet)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.04)))
    }
}

// MARK: - Page 2: Git Diff & Unsaved Change Gutter

private struct EditorGitDiffMockup: View {
    var body: some View {
        EditorMockupFrame(title: "Compare · HEAD vs Working Copy") {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("HEAD (Saved)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    diffLine("  let timeout = 60", kind: .neutral)
                    diffLine("- if parts.count == 1 { return false }", kind: .removed)
                    diffLine("- if volume.kind != .internalDisk {", kind: .removed)
                    diffLine("      return false", kind: .neutral)
                    Spacer()
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Working Copy")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    diffLine("  let timeout = 300", kind: .added)
                    diffLine("+ guard !excludes(url) else { return false }", kind: .added)
                    diffLine("+ return volume.kind != .network", kind: .added)
                    diffLine("  // Linked scroll active", kind: .neutral)
                    Spacer()
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private enum DiffKind { case neutral, removed, added }

    private func diffLine(_ text: String, kind: DiffKind) -> some View {
        let tint: Color = switch kind {
        case .neutral: .clear
        case .removed: Color.red.opacity(0.16)
        case .added: Color.green.opacity(0.16)
        }
        let fg: Color = switch kind {
        case .neutral: .secondary
        case .removed: .red
        case .added: .green
        }
        return Text(text)
            .font(.system(size: 9.2, weight: .medium, design: .monospaced))
            .foregroundStyle(fg)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 4).fill(tint))
    }
}

// MARK: - Page 3: Local, Cloud & Server Save-Back

private struct EditorCloudSaveMockup: View {
    var body: some View {
        EditorMockupFrame(title: "Cloud & Server Editing") {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    destinationBadge("laptopcomputer", "Macintosh HD", "Atomic local save", tint: .blue)
                    destinationBadge("cloud.fill", "OneDrive · Dropbox", "Direct cloud sync", tint: .cyan)
                    destinationBadge("server.rack", "SFTP · SMB", "Verified write-back", tint: .purple)
                }
                .padding(.horizontal, 12)
                .padding(.top, 14)

                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 13))
                    Text("Saved notes.md back to OneDrive · 2.4 KB verified")
                        .font(.system(size: 10.5, weight: .medium))
                    Spacer()
                    Text("Cmd+S")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.1)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.green.opacity(0.28), lineWidth: 0.75))
                .padding(.horizontal, 12)

                Spacer()
            }
        }
    }

    private func destinationBadge(_ icon: String, _ title: String, _ detail: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 9.2))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
    }
}
