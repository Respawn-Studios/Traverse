import AppKit
import Combine
import ExplorerCore
import SwiftUI

/// Explicit, optional setup. macOS owns folder opening and access grants.
@MainActor
final class TraverseSetupModel: ObservableObject {
    static let titles = ["Choose your style", "Customize navigation", "Search and privacy", "Permissions and default app", "Updates and finish"]
    static let subtitles = [
        "Pick a Finder or Explorer starting point, then fine-tune any detail.",
        "Adjust tabs, views, color tags, and keyboard habits.",
        "Control how filename search and address suggestions behave.",
        "Grant folder access and configure Finder integration.",
        "Optional updates, local crash reports, and a quick tour."
    ]
    static let symbols = ["sparkles.rectangle.stack", "sidebar.squares.leading", "magnifyingglass", "lock.shield", "checkmark.seal"]
    @Published var page = 0 {
        didSet {
            if !isClosed, Self.titles.indices.contains(page), oldValue != page {
                ApplicationDiagnostics.shared.event(.onboarding, .presenting, trace: sessionTrace, count: UInt64(page + 1), context: .init(.setupPage))
            }
        }
    }
    @Published var rememberAccess = true
    @Published var choosing = false
    @Published var finishing = false
    @Published var showsTourAfterSetup = false
    @Published var showsAdditionalAccess = false
    @Published var rememberUpdateAccess = true
    @Published var message = ""
    @Published var chosenFolder: String?
    @Published private(set) var changingStartup = false
    @Published private(set) var isClosed = false
    private let settings: BrowserSettings
    let folderAccess: FolderAccessController
    private weak var workspace: BrowserWorkspaceController?
    private weak var originatingBrowser: BrowserViewController?
    // Restoring a workspace replaces its startup browser. Setup edits shared
    // preferences/access, so it must not depend on that retired pane's lifetime.
    var browser: BrowserViewController? {
        if let workspace, !workspace.isClosing { return workspace.activeBrowser }
        return originatingBrowser
    }
    weak var window: NSWindow?
    private var task: Task<Void, Never>?
    private let sessionTrace = UUID()

    init(browser: BrowserViewController) {
        settings = browser.settings; folderAccess = browser.folderAccess
        workspace = browser.workspace; originatingBrowser = browser
        ApplicationDiagnostics.shared.event(.onboarding, .presenting, trace: sessionTrace, count: 1, context: .init(.setupPage))
    }
    func chooseStartup(_ mode: BrowserStartupMode) {
        guard !isClosed, task == nil, !changingStartup else { return }
        let settings = settings
        let trace = ApplicationDiagnostics.shared.workflow(.onboarding, context: .init(.setupStartup))
        changingStartup = true; message = ""
        task = Task { [weak self] in
            trace.event(.committing, context: .init(.setupStartup))
            do {
                try await settings.chooseStartup(mode, profile: settings.startupProfileID)
                trace.event(.completed, context: .init(.setupStartup))
            } catch {
                trace.event(error is CancellationError ? .cancelled : .failed, context: .init(.setupStartup), error: DiagnosticErrors.project(error), causes: DiagnosticErrors.causes(error))
                self?.message = "Your startup choice could not be saved. Please try again."
            }
            self?.changingStartup = false; self?.task = nil
        }
    }
    func chooseFolder(initialDirectory: URL? = nil) {
        guard !isClosed else { return }
        guard task == nil else { message = "Your previous setup choice is still finishing. Please try again."; return }
        guard let window else { message = "Close and reopen setup to choose a folder."; return }
        choosing = true; message = "Opening the folder selection window…"
        let remember = rememberAccess, folderAccess = folderAccess
        task = Task { [weak self] in
            let choice = await folderAccess.chooseFolder(in: window, initialDirectory: initialDirectory ?? BrowsingHome.url, remember: remember,
                purpose: .setup)
            guard let self else { return }
            defer { self.task = nil; self.choosing = false }
            guard !Task.isCancelled else { return }
            guard let choice else { self.message = "No folder selected. You can choose one later."; return }
            self.chosenFolder = choice.selection.url.lastPathComponent.isEmpty ? "Macintosh HD" : choice.selection.url.lastPathComponent
            switch choice.remembering {
            case .saved: self.message = "Folder selected · remembered on this Mac."
            case .failed: self.message = "Folder selected for this session. Traverse couldn’t remember it for next time."
            case .notRequested:
                self.message = folderAccess.locations.contains { $0.id == choice.selection.id && $0.isRemembered }
                    ? "This location is already remembered on this Mac."
                    : "Folder selected · this session only."
            }
        }
    }
    func finish(openTour: Bool? = nil) {
        guard !isClosed else { return }
        guard task == nil else { message = "Your previous setup choice is still finishing. Please try again."; return }
        let settings = settings
        let trace = ApplicationDiagnostics.shared.workflow(.onboarding, context: .init(.setupFinish))
        finishing = true; message = "Saving your choices…"
        task = Task { [weak self] in
            do {
                trace.event(.committing, context: .init(.setupFinish))
                try await settings.completeInitialSetup()
                // The acknowledged save is independent of whether this page
                // has since closed. Do not misreport a committed choice as lost.
                trace.event(.completed, context: .init(.setupFinish))
                guard let self, !Task.isCancelled else { return }
                let showTour = openTour ?? self.showsTourAfterSetup
                let browser = self.browser
                self.task = nil; self.finishing = false; self.window?.close()
                if let browser {
                    await browser.refreshRememberedFolderReferences()
                    if showTour { TraverseTourController.shared.show(from: browser) }
                }
            } catch {
                trace.event(error is CancellationError ? .cancelled : .failed, context: .init(.setupFinish), error: DiagnosticErrors.project(error), causes: DiagnosticErrors.causes(error))
                self?.message = "Setup could not be saved. Your existing settings were preserved; you can retry."
                self?.finishing = false; self?.task = nil
            }
        }
    }
    func close() {
        guard !isClosed else { return }
        ApplicationDiagnostics.shared.event(.onboarding, .finished, trace: sessionTrace,
            context: .init(.setupWindow, flags: task == nil ? [] : [.cancellationRequested]))
        isClosed = true
        task?.cancel(); task = nil
        if choosing { folderAccess.invalidatePendingRequests() }
        choosing = false
    }
}

@MainActor
final class TraverseSetupController: NSWindowController, NSWindowDelegate {
    static let shared = TraverseSetupController()
    private(set) var model: TraverseSetupModel?
    init() { super.init(window: nil) }
    required init?(coder: NSCoder) { nil }
    func show(from browser: BrowserViewController) {
        if let window, window.isVisible, model?.isClosed == false {
            window.makeKeyAndOrderFront(nil); return
        }
        let model = TraverseSetupModel(browser: browser)
        let content = TraverseSetupView(settings: browser.settings, model: model)
        let viewport = ToolWindowChrome.initialViewport(size: .init(width: 680, height: 610),
            minimum: .init(width: 600, height: 520), scale: InterfaceMetrics.scale)
        let window = ToolWindowChrome.makeWindow(title: "Welcome to Traverse",
            size: viewport.size, minimumSize: .zero)
        let host = InterfaceHostingController(rootView: content)
        host.sizingOptions = []
        host.view.frame = .init(origin: .zero, size: viewport.size)
        window.contentViewController = host
        ToolWindowChrome.install(in: window, settings: browser.settings)
        window.setContentSize(viewport.size)
        window.contentMinSize = viewport.minimum
        window.delegate = self; self.window = window; self.model = model; model.window = window
        ToolWindowChrome.position(window, relativeTo: browser.view.window)
        window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        // Welcome is a fresh session, not a retained settings window. Retiring
        // its hosting hierarchy also retires its old accessible button actions.
        // An old window's late notification must not cancel a newer session.
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        model?.close()
        model?.window = nil
        model = nil
        window = nil
        // NSWindowController retains/tracks its content controller independently
        // of window. Otherwise assigning the next window can reinstall this
        // completed session's hosting controller over its freshly built page.
        contentViewController = nil
        // AppKit can retain a closed, non-released window. Its hosting view
        // must not keep an old setup session/action graph alive. Let close
        // complete before detaching that obsolete hierarchy.
        Task { @MainActor in
            await Task.yield()
            closing.orderOut(nil)
            closing.contentViewController = nil
            closing.contentView = nil
        }
    }
}

extension NSRect {
    func clamped(to area: NSRect) -> NSRect {
        let width = min(width, area.width), height = min(height, area.height)
        return .init(x: min(max(minX, area.minX), max(area.minX, area.maxX - width)),
              y: min(max(minY, area.minY), max(area.minY, area.maxY - height)), width: width, height: height)
    }
}

struct TraverseSetupView: View {
    @ObservedObject var settings: BrowserSettings
    @ObservedObject var model: TraverseSetupModel
    @StateObject private var folderOpening = ApplicationFolderDefaults.shared.makePresentation(initialGeneral: false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var lastPage: Int { TraverseSetupModel.titles.count - 1 }
    private var stepIndex: Int { min(max(0, model.page), lastPage) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: TraverseSetupModel.symbols[stepIndex])
                        .interfaceFont(.system(size: 28, weight: .medium))
                        .foregroundStyle(.tint)
                        .frame(width: 38, height: 38)
                        .background(InterfaceAccent.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TraverseSetupModel.titles[stepIndex]).interfaceFont(.title2.bold())
                        Text(TraverseSetupModel.subtitles[stepIndex]).interfaceFont(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(stepIndex + 1) of \(lastPage + 1)").interfaceFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                HStack(spacing: 6) {
                    ForEach(0...lastPage, id: \.self) { idx in
                        Button {
                            changePage(to: idx)
                        } label: {
                            Capsule()
                                .fill(idx <= stepIndex ? InterfaceAccent.color : Color.primary.opacity(0.14))
                                .frame(height: 4)
                        }
                        .buttonStyle(.plain)
                        .help(TraverseSetupModel.titles[idx])
                        .accessibilityLabel("Step \(idx + 1): \(TraverseSetupModel.titles[idx])")
                    }
                }
            }
            ZStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if stepIndex == 0 { appearance }
                        else if stepIndex == 1 { navigation }
                        else if stepIndex == 2 { search }
                        else if stepIndex == 3 { access }
                        else { TraverseSetupUpdatesPage(settings: settings, model: model) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .padding(.trailing, 4)
                }
                .id(stepIndex)
                .transition(.opacity)
            }
            .disabled(model.choosing || model.finishing || model.changingStartup)
            if !model.message.isEmpty {
                Text(model.message).interfaceFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("setup-status")
            }
            Divider()
            HStack {
                if stepIndex > 0 { Button("Back") { changePage(to: stepIndex - 1) } }
                if stepIndex < lastPage { Button("Skip Setup") { model.finish() } }
                Spacer()
                Text("Change these anytime in Settings.").interfaceFont(.caption).foregroundStyle(.secondary)
                if stepIndex < lastPage {
                    Button("Continue") { changePage(to: stepIndex + 1) }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Show Me Around") { model.finish(openTour: true) }
                        .accessibilityIdentifier("setup-show-me-around")
                    Button(model.finishing ? "Saving…" : "Start Browsing") { model.finish(openTour: false) }
                        .keyboardShortcut(.defaultAction)
                }
            }.disabled(model.choosing || model.finishing || model.changingStartup)
        }.padding(22).frame(minWidth: 600, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.isClosed)
            .background(FolderDefaultSettingsWindowReader(changed: folderOpening.bind).frame(width: 0, height: 0))
            #if DEBUG
            .background(RenderedToolSession(model: model).allowsHitTesting(false))
            #endif
            .onChange(of: model.page, initial: true) { _, page in
                folderOpening.selectGeneral(page == 3)
            }
            .onDisappear { folderOpening.bind(nil) }
    }

    private func changePage(to page: Int) {
        let clamped = min(max(0, page), lastPage)
        guard clamped != model.page else { return }
        folderOpening.selectGeneral(clamped == 3)
        let animate = settings.motion.allows(.pages) && !reduceMotion
        withAnimation(animate ? .easeInOut(duration: 0.16 * settings.motion.mode.durationScale) : nil) {
            model.page = clamped
        }
        model.message = ""
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Experience preset").interfaceFont(.headline)
                    Spacer()
                    if settings.activeExperiencePreset == .custom {
                        Text("Custom (Hybrid)")
                            .interfaceFont(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
                HStack(spacing: 10) {
                    presetCard(
                        preset: .finder,
                        title: "Finder",
                        symbol: "macwindow",
                        highlights: ["Return renames · ⌘O opens", "Bottom path bar & native titlebar", "Prominent color tags & eject icons"]
                    )
                    presetCard(
                        preset: .explorer,
                        title: "Explorer",
                        symbol: "rectangle.split.2x1",
                        highlights: ["Return opens · F2 renames", "Top address bar & menu row", "Folders first · Extensions visible"]
                    )
                }
                Text("Select a starting point. You can mix and match any individual option on the next step or in Settings.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            AddressBarLayoutPreviewView(settings: settings)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Appearance & Theme").interfaceFont(.headline)
                    Spacer()
                    Button("Open Theme Studio…") {
                        TraverseThemeStudioWindowController.shared.show(settings: settings, relativeTo: NSApp.keyWindow)
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(BrowserAppearance.allCases, id: \.self) { value in
                        Text(value.displayName).tag(value)
                    }
                }.pickerStyle(.segmented)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 122), spacing: 6)], spacing: 6) {
                    ForEach(TraverseThemeConfiguration.builtInPresets) { preset in
                        let selected = settings.theme.presetID == preset.id
                        Button {
                            settings.theme = settings.theme.applying(preset: preset, mode: .palettePreservingLayout)
                        } label: {
                            HStack(spacing: 6) {
                                ZStack {
                                    Circle().fill(preset.swatchPrimary.swiftUIColor).frame(width: 15, height: 15)
                                    Circle().fill(preset.swatchAccent.swiftUIColor).frame(width: 6, height: 6).offset(x: 4, y: 4)
                                }
                                Text(preset.name).interfaceFont(.caption).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? InterfaceAccent.color.opacity(0.18) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(selected ? InterfaceAccent.color : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("Theme presets update colors and accents while preserving your Liquid Glass or Solid surface choices below.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Picker("Surface style", selection: $settings.navigationStyle) {
                Text("Liquid Glass").tag(NavigationStyle.glass)
                Text("Solid").tag(NavigationStyle.solid)
            }.pickerStyle(.segmented)
            HStack(spacing: 6) {
                Toggle("Extend glass into the file content area", isOn: $settings.glassFileContent)
                    .disabled(settings.navigationStyle != .glass)
                SettingHelpBadge(text: "Lets the window's subtle translucent backdrop extend behind the file list. Turn off for a solid high-contrast file background.")
            }
            Picker("Motion", selection: $settings.motion.mode) {
                ForEach(BrowserMotionMode.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Divider()
            InterfaceSizePicker(settings: settings)
        }.accessibilityIdentifier("setup-appearance")
    }

    private func presetCard(preset: BrowserExperiencePreset, title: String, symbol: String, highlights: [String]) -> some View {
        let selected = settings.activeExperiencePreset == preset
        return Button {
            settings.applyExperiencePreset(preset)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .interfaceFont(.title3)
                        .foregroundStyle(selected ? InterfaceAccent.color : .secondary)
                    Text(title).interfaceFont(.headline)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? InterfaceAccent.color : .secondary.opacity(0.5))
                }
                ForEach(highlights, id: \.self) { line in
                    Text("• \(line)")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? InterfaceAccent.color.opacity(0.11) : Color.primary.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? InterfaceAccent.color : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 0.8))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("When Traverse opens").interfaceFont(.headline)
            Picker("Start with", selection: Binding(get: { settings.startupMode }, set: model.chooseStartup)) {
                Text("Last session").tag(BrowserStartupMode.lastSession)
                Text("This Mac").tag(BrowserStartupMode.computer)
                if settings.startupProfileID != nil { Text("Saved profile").tag(BrowserStartupMode.profile) }
            }.pickerStyle(.segmented).disabled(model.changingStartup)
                .accessibilityIdentifier("setup-startup")
            HStack(spacing: 14) {
                Picker("New tabs open", selection: $settings.newTabDestination) {
                    ForEach(BrowserNewTabDestination.allCases) { Text($0.title).tag($0) }
                }
                Picker("Default view", selection: $settings.viewMode) {
                    ForEach(BrowserViewMode.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            Divider()
            Text("Hybrid layout & behavior").interfaceFont(.headline)
            Picker("Keyboard and file behavior", selection: $settings.keyboardProfile) {
                Text("Explorer").tag(KeyboardProfile.explorer)
                Text("Mac").tag(KeyboardProfile.mac)
                if settings.keyboardProfile == .custom { Text("Custom").tag(KeyboardProfile.custom) }
            }.pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Toggle("Finder-style bottom path bar", isOn: $settings.showsPathBar)
                    SettingHelpBadge(text: "Places the clickable folder breadcrumb bar along the bottom like macOS Finder instead of at the top like Windows Explorer.")
                }
                Toggle("Show menus in the window title bar", isOn: $settings.showsCommandRow)
                HStack(spacing: 6) {
                    Toggle("Keep folders above files", isOn: $settings.foldersFirst)
                    SettingHelpBadge(text: "Always groups folders at the top of the list before files, regardless of sort order.")
                }
                HStack(spacing: 6) {
                    Toggle("Show filename extensions", isOn: $settings.showsFileExtensions)
                    SettingHelpBadge(text: "Displays file endings like .pdf, .png, and .txt in file lists.")
                }
                Toggle("Show Finder color tag dots on files", isOn: $settings.showsFinderTagDots)
                Toggle("Show Color Tags section in sidebar", isOn: $settings.showsSidebarTags)
                Toggle("Show Eject buttons beside external drives", isOn: $settings.showsSidebarEject)
                Toggle("Show Open Terminal in the navigation bar", isOn: $settings.showsTerminalButton)
            }
            AddressBarLayoutPreviewView(settings: settings)
        }.accessibilityIdentifier("setup-navigation")
    }
    private var search: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Search defaults").interfaceFont(.headline)
            Picker("Look in", selection: $settings.defaultSearchScope) {
                ForEach(BrowserDefaultSearchScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.accessibilityIdentifier("setup-search-scope")
            HStack(spacing: 6) {
                Picker("Search sources", selection: $settings.privateNamesSources) {
                    ForEach(PrivateNameSources.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                SettingHelpBadge(text: "Controls whether searches look only at filenames or also match private nicknames and labels you save locally on this Mac.")
            }
            Text("These choices apply to new folders and tabs. This Mac uses your Mac’s filename index. Searches start when you press Return; file contents aren’t read.")
                .interfaceFont(.callout).foregroundStyle(.secondary)
            Divider()
            Text("Address suggestions").interfaceFont(.headline)
            HStack(spacing: 6) {
                Toggle("Suggest saved folder names", isOn: $settings.privateNamesAddressSuggestions)
                SettingHelpBadge(text: "Shows folders matching your private nicknames or labels in the address bar dropdown while typing.")
            }
            HStack(spacing: 6) {
                Toggle("Improve suggestions using folder visits", isOn: $settings.ranksAddressVisits)
                    .accessibilityIdentifier("setup-folder-visits")
                SettingHelpBadge(text: "Prioritizes folders you open often so they appear at the top of the address bar dropdown. Stored only on this Mac.")
            }
            AddressDropdownLivePreviewView(settings: settings)
            Text("Optional visit history remembers folder locations and visit counts only on this Mac, for up to \(settings.addressVisitDays) days. Turn it off to clear saved visits. Manage the limits in Settings.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }.accessibilityIdentifier("setup-search")
    }
    private var access: some View {
        VStack(alignment: .leading, spacing: 13) {
            if AppFeatureAvailability.policy.edition == .directPublic {
                Text("This Direct Edition starts with separate history and saved locations. Earlier Traverse data stays in its previous location; finish pending Undo in that edition before switching. Saved passwords and folder references do not transfer automatically.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("setup-direct-history-boundary")
            }
            if TraverseAccessPolicy.requiresFolderSelection {
                permission("Choose folders or whole drives", icon: "externaldrive", detail:
                    "Choose each drive you want to use below, or start with Home. The selection window is provided by macOS to allow access; browsing afterward stays in Traverse. Nothing is scanned or changed during setup.")
            } else {
                permission("Open folders with your Mac account", icon: "externaldrive", detail:
                    "Open accessible folders and drives right away. Adding a saved location is optional.")
                TraverseFullDiskAccessOption(access: model.folderAccess, motion: settings.motion, showsDragShortcut: true)
            }
            if let coordinator = folderOpening.owner.coordinator {
                FolderDefaultSettingsCard(owner: coordinator, presentation: folderOpening, settings: settings)
            }
            if !TraverseAccessPolicy.requiresFolderSelection { StandardFolderAccessView() }
            if TraverseAccessPolicy.requiresFolderSelection || model.showsAdditionalAccess {
                Toggle(TraverseAccessPolicy.requiresFolderSelection ? "Remember selected access on this Mac" : "Remember this location on this Mac", isOn: $model.rememberAccess)
                    .disabled(!model.folderAccess.canRememberFolders || model.choosing)
                Text("Keep this choice for next time. Turn this off to use a new selection only until you quit. Manage saved locations in Settings.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(model.choosing ? "Choosing…" : "Choose a Folder or Drive…") { model.chooseFolder() }
                        .disabled(model.choosing || model.finishing).accessibilityIdentifier("setup-choose-access")
                }
                if TraverseAccessPolicy.requiresFolderSelection, let browser = model.browser, !browser.volumes.isEmpty {
                    FolderAccessDriveChoicesView(access: model.folderAccess, drives: browser.volumes) {
                        model.chooseFolder(initialDirectory: $0)
                    }.disabled(model.choosing || model.finishing)
                }
                FolderAccessLocationsView(access: model.folderAccess)
            }
            Group {
                let access = model.folderAccess
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        withAnimation(ToolPageMotionPolicy.detailAnimation(.disclosure,
                                      motion: settings.motion, reduceMotion: reduceMotion)) {
                            model.showsAdditionalAccess.toggle()
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "chevron.right").rotationEffect(.degrees(model.showsAdditionalAccess ? 90 : 0))
                                .accessibilityHidden(true)
                            Text("More access options").interfaceFont(.headline)
                            Spacer()
                        }.padding(.vertical, 8).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityValue(model.showsAdditionalAccess ? "Expanded" : "Collapsed")
                        .accessibilityIdentifier("setup-more-access")
                    if model.showsAdditionalAccess {
                        TraversePermissionChecklist(access: access, showConnections: {
                            model.browser?.showSMBConnections(nil)
                        }, motion: settings.motion, includesFullDiskAccess: TraverseAccessPolicy.requiresFolderSelection)
                            .transition(.opacity)
                    }
                }
            }
            Text("You can start browsing now and choose locations when you need them.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }.accessibilityIdentifier("setup-access")
    }
    private func permission(_ title: String, icon: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).interfaceFont(.headline)
            Text(detail).interfaceFont(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.help(detail)
    }
}

private struct TraverseSetupUpdatesPage: View {
    @ObservedObject var settings: BrowserSettings
    @ObservedObject var model: TraverseSetupModel
    @ObservedObject private var updates = ApplicationUpdates.shared
    @State private var invitation = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if updates.directUpdatesAvailable {
                if updates.requiresInvitation {
                    Toggle("Check for updates automatically", isOn: $settings.automaticUpdateChecks)
                        .accessibilityIdentifier("setup-update-checks")
                } else {
                    Toggle("Check for updates automatically", isOn: $settings.publicAutomaticUpdateChecks)
                        .accessibilityIdentifier("setup-update-checks")
                    Text("Optional and off by default. No invitation is needed; you choose when to download and install.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Text("When enabled, Traverse checks when you open it and about every six hours while running. You choose when to download and install; file work must finish before restarting.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                if updates.requiresInvitation && updates.hasInvitation {
                    Label("Beta update access is ready", systemImage: "checkmark.circle")
                } else if updates.requiresInvitation {
                    Text("Private beta invitation").interfaceFont(.headline)
                    Text("Use the password supplied with your beta download. You can also set this up later in Help → Updates.")
                        .interfaceFont(.callout).foregroundStyle(.secondary)
                    SecureField("Invitation password", text: $invitation)
                        .textFieldStyle(ToolTextEntryStyle()).privacySensitive().disabled(updates.working)
                        .accessibilityIdentifier("setup-update-invitation")
                        .onSubmit { submitInvitation() }
                    Toggle("Remember beta access securely on this Mac", isOn: $model.rememberUpdateAccess)
                        .disabled(updates.working).accessibilityIdentifier("setup-remember-invitation")
                    Text("Saved passwords use your Mac’s Keychain. Without saving, enter the invitation again after quitting. macOS may ask you to approve Keychain access.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(updates.working ? "Checking…" : "Enable Beta Updates") { submitInvitation() }
                            .disabled(updates.working || invitation.isEmpty)
                        if updates.working { ProgressView().controlSize(.small) }
                    }
                }
                if !updates.notice.isEmpty { Text(updates.notice).interfaceFont(.callout).foregroundStyle(.secondary) }
                if !updates.credentialNotice.isEmpty { Text(updates.credentialNotice).interfaceFont(.caption).foregroundStyle(.secondary) }
            } else { Text(updates.editionMessage).foregroundStyle(.secondary) }
            Divider()
            Toggle("Keep crash reports locally", isOn: $settings.crashCaptureEnabled)
            Text("Native captures can contain private paths. They stay on this Mac; nothing is sent automatically. Review, hide private details or remove copies in Help → Crash Reports & Feedback. Changing capture applies next launch.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            Text("Choose Show Me Around below for a quick visual tour, or Start Browsing right away. You can reopen the tour anytime from Help.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("setup-updates")
        .onDisappear { clearInvitation() }
    }

    private func submitInvitation() {
        guard !updates.working, !invitation.isEmpty else { return }
        updates.useInvitation(invitation, remember: model.rememberUpdateAccess, checkImmediately: false)
        clearInvitation()
    }

    private func clearInvitation() {
        invitation = ""
        clearPrivateTextUndo(in: model.window)
    }
}
