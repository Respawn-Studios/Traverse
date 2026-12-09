import AppKit
import SwiftUI

/// Embed this single card in the existing Settings -> General page. The caller
/// supplies the application-owned coordinator; this view never creates one.
@MainActor struct FolderDefaultSettingsCard: View {
    @Environment(\.interfaceScale) private var interfaceScale
    @ObservedObject private var owner: FolderDefaultCoordinator
    @ObservedObject private var presentation: FolderDefaultSettingsPresentation
    private let settings: BrowserSettings?
    @ObservedObject private var desktopInterception = ApplicationDesktopInterception.shared
    @State private var runningBrowsers: [String] = []

    private static let monitoredBrowserIdentifiers: [(id: String, name: String)] = [
        ("com.google.Chrome", "Chrome"),
        ("com.apple.Safari", "Safari"),
        ("org.mozilla.firefox", "Firefox"),
        ("com.brave.Browser", "Brave"),
        ("company.thebrowser.Browser", "Arc"),
        ("com.microsoft.edgemac", "Edge"),
        ("com.operasoftware.Opera", "Opera"),
        ("com.vivaldi.Vivaldi", "Vivaldi")
    ]

    private static func detectRunningBrowserNames() -> [String] {
        let runningIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return monitoredBrowserIdentifiers.compactMap { runningIDs.contains($0.id) ? $0.name : nil }
    }

    init(
        owner: FolderDefaultCoordinator,
        presentation: FolderDefaultSettingsPresentation,
        settings: BrowserSettings? = nil
    ) {
        self.owner = owner
        self.presentation = presentation
        self.settings = settings
    }

    @ViewBuilder private var actionButtons: some View {
        Button(owner.traverse?.bundleIdentifier == FolderDefaultIdentityPolicy.previewIdentifier ? "Make Traverse Preview Default" : "Make Traverse Default") { presentation.present(.makeTraverse) }
            .disabled(!presentation.isActive || !owner.canMakeDefault)
        Button("Restore Previous") { presentation.present(.restorePrevious) }
            .disabled(!presentation.isActive || !owner.canRestorePrevious)
        if owner.showsSeparateRestoreFinderButton {
            Button("Restore Finder") { presentation.present(.restoreFinder) }
                .disabled(!presentation.isActive || !owner.canRestoreFinder)
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { desktopInterception.loginItemStatus == .enabled || desktopInterception.loginItemStatus == .requiresApproval },
            set: { desktopInterception.setLaunchAtLogin($0) }
        )
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Current app: \(owner.current?.name ?? "Unavailable")")
                        .interfaceFont(.callout).textSelection(.enabled)
                    Spacer(minLength: 8)
                    if owner.isBusy { ProgressView().controlSize(.small) }
                    Button("Refresh") {
                        owner.refresh()
                        desktopInterception.refreshState()
                        runningBrowsers = Self.detectRunningBrowserNames()
                    }
                    .disabled(owner.isBusy)
                }
                if owner.permitsChanges {
                    Text(owner.detail).interfaceFont(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if interfaceScale >= 1.3 { VStack(alignment: .leading, spacing: 8) { actionButtons } }
                    else { HStack { actionButtons } }
                    if !runningBrowsers.isEmpty {
                        let names = runningBrowsers.count == 1
                            ? runningBrowsers[0]
                            : runningBrowsers.dropLast().joined(separator: ", ") + " and " + (runningBrowsers.last ?? "")
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(InterfaceAccent.color)
                                .padding(.top, 1)
                            Text("Already-open apps such as \(names) cache macOS's default folder app while running. Quit (Cmd+Q) and reopen them after changing this setting so actions like Show in Finder route to \(owner.current?.name ?? "the selected app").")
                                .interfaceFont(.caption)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(InterfaceAccent.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(InterfaceAccent.color.opacity(0.22), lineWidth: 0.75))
                    }
                }
                if owner.permitsChanges, let recovery = owner.recovery {
                    Text("Saved previous app: \(recovery.previous.name)")
                        .interfaceFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if owner.permitsChanges, let settings {
                    Divider()
                    desktopIntegrationSection(settings: settings)
                }
                if owner.permitsChanges {
                    Text("Already-open apps such as Chrome or Safari may need a restart to pick up a default folder app change. Manage protected folder access separately in macOS System Settings. Before removing Traverse, click Restore Finder or Restore Previous (or run defaults delete -g NSFileViewer in Terminal).")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if IncomingFolderService.available {
                    Label(owner.permitsChanges
                        ? "Traverse can also receive folders opened explicitly with it. This does not change your folder app."
                        : "Select a folder in Finder or on the desktop, then choose Finder → Services → Open in Traverse. Add a shortcut in System Settings → Keyboard → Keyboard Shortcuts → Services.",
                          systemImage: "arrow.up.forward.app")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(6)
        } label: { Label(owner.permitsChanges ? "Default Folder App" : "Finder Integration", systemImage: "folder.badge.gearshape") }
        .onAppear {
            runningBrowsers = Self.detectRunningBrowserNames()
        }
        .onChange(of: owner.current?.bundleIdentifier) { _, _ in
            runningBrowsers = Self.detectRunningBrowserNames()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            presentation.refresh()
            desktopInterception.refreshState()
            runningBrowsers = Self.detectRunningBrowserNames()
        }
    }

    @ViewBuilder
    private func desktopIntegrationSection(settings: BrowserSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                "Open Desktop folders and drives on double-click",
                isOn: Binding(
                    get: { settings.interceptsDesktopFolderDoubleClicks },
                    set: { settings.interceptsDesktopFolderDoubleClicks = $0 }
                )
            )
            .accessibilityIdentifier("desktop-double-click-toggle")

            if !owner.isCurrent && !desktopInterception.isDefaultFolderApp {
                Text("Activates automatically once Traverse is set as the default folder app.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !settings.interceptsDesktopFolderDoubleClicks {
                Text("Desktop double-clicks stay handled by Finder.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if desktopInterception.isTapActive {
                Label(
                    "Active. Double-clicking Desktop folders, mounted drives, and folder aliases opens Traverse. Hold Option while double-clicking to open in Finder.",
                    systemImage: "checkmark.circle.fill"
                )
                .interfaceFont(.caption)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
            } else if !desktopInterception.isAccessibilityTrusted {
                Label(
                    "Accessibility permission is required to intercept Desktop double-clicks. Apps, files, widgets, and inline renames stay handled natively by macOS.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .interfaceFont(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Grant Accessibility Access…") {
                        desktopInterception.requestAccessibilityPermission()
                    }
                    .controlSize(.small)
                    Button("Open Accessibility Settings…") {
                        desktopInterception.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                }
            } else {
                Text("Waiting to activate Desktop double-click handling. Click Refresh to check status.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if desktopInterception.loginItemStatus != .unavailable {
                Toggle("Launch Traverse at login", isOn: launchAtLoginBinding)
                    .accessibilityIdentifier("launch-at-login-toggle")
                Text("Closing the last window keeps Traverse running in the background so Desktop double-clicks continue to open Traverse. Quit Traverse (Cmd+Q) at any time.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if desktopInterception.loginItemStatus == .requiresApproval {
                    HStack(spacing: 8) {
                        Label("Approve Traverse in System Settings -> General -> Login Items.", systemImage: "info.circle")
                            .interfaceFont(.caption).foregroundStyle(.orange)
                        Button("Open Login Items…") {
                            desktopInterception.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                    }
                }
            }

            if let note = desktopInterception.lastStatusNote, !note.isEmpty {
                Text(note)
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
