import AppKit
import ExplorerCore
import FileOperations
import SwiftUI

/// Editable metadata controls for a single local non-symlink file or folder in Properties.
struct EditableFileMetadataView: View {
    let item: FilePropertyObservation
    let onMetadataChanged: () -> Void

    @ObservedObject private var tagCatalog = FinderTagCatalogStore.shared
    @State private var isLocked: Bool = false
    @State private var posixMode: UInt16 = 0o644
    @State private var octalText: String = "0644"
    @State private var finderTagItems: [FinderTagItem] = []
    @State private var customTag: String = ""
    @State private var customTagColorIndex: Int = 4
    @State private var isUpdatingTags: Bool = false
    @State private var showingTagPopover = false
    @State private var finderComment: String = ""
    @State private var savedComment: String = ""
    @State private var availableApps: [URL] = []
    @State private var systemDefaultAppPath: String?
    @State private var selectedAppPath: String = ""
    @State private var hasPerFileOverride: Bool = false
    @State private var feedbackMessage: String = ""
    @State private var feedbackIsError: Bool = false

    static let standardFinderTagColors: [(name: String, color: Color)] = [
        ("Red", .red), ("Orange", .orange), ("Yellow", .yellow),
        ("Green", .green), ("Blue", .blue), ("Purple", .purple), ("Gray", .gray)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !item.isDirectory {
                openWithSection
                Divider()
            }
            tagsSection
            Divider()
            commentsSection
            Divider()
            permissionsSection
            if !feedbackMessage.isEmpty {
                Text(feedbackMessage)
                    .interfaceFont(.caption)
                    .foregroundStyle(feedbackIsError ? InterfaceStatusTone.error.textColor : InterfaceStatusTone.success.textColor)
            }
        }
        .onAppear(perform: loadState)
        .onChange(of: item.url) { _, _ in loadState() }
        .onChange(of: item.mode) { _, newMode in
            if let newMode {
                let masked = newMode & 0o7777
                posixMode = masked
                octalText = String(format: "%04o", UInt32(masked))
            }
        }
        .onChange(of: item.isImmutable) { _, newVal in
            isLocked = newVal == true
        }
    }

    private var openWithSection: some View {
        let systemDefaultPath = systemDefaultAppPath
        let selectedURL = selectedAppPath.isEmpty ? nil : URL(fileURLWithPath: selectedAppPath)
        let isAlreadySystemDefault = selectedAppPath == systemDefaultPath && !hasPerFileOverride
        let ext = item.url.pathExtension
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Open With").interfaceFont(.headline)
                Spacer()
                if hasPerFileOverride {
                    Text("Custom for this file")
                        .interfaceFont(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.tint.opacity(0.12), in: Capsule())
                } else {
                    Text("System default")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                OpenWithPopUpButton(
                    apps: availableApps,
                    selectedPath: selectedAppPath,
                    systemDefaultPath: systemDefaultPath,
                    onSelectApp: { selectAppForThisFile($0) },
                    onChooseOther: { chooseOtherApp() }
                )
                .frame(height: 26)
                .frame(maxWidth: .infinity)
            }
            HStack(spacing: 8) {
                if !ext.isEmpty {
                    Button("Use for All .\(ext) Files") {
                        guard let appURL = selectedURL else { return }
                        Task { @MainActor in
                            do {
                                try await OpenWithPreferences.shared.setGlobalDefaultApp(appURL, for: item.url)
                                hasPerFileOverride = false
                                selectedAppPath = appURL.standardizedFileURL.path
                                setFeedback("Set \(OpenWithPreferences.shared.displayName(for: appURL)) as the default for all .\(ext) files.")
                            } catch {
                                setFeedback("macOS declined changing the default for .\(ext) files. Your per-file choice still applies in Traverse.", isError: true)
                            }
                        }
                    }
                    .disabled(selectedURL == nil || isAlreadySystemDefault)
                }
                if hasPerFileOverride {
                    Button("Reset to Default") {
                        OpenWithPreferences.shared.setPerFileApp(nil, for: item.url)
                        hasPerFileOverride = false
                        if let sys = OpenWithPreferences.shared.systemDefaultApp(for: item.url) {
                            selectedAppPath = sys.standardizedFileURL.path
                        }
                        setFeedback("Reverted to system default for this file.")
                    }
                }
            }
            Text("Choosing an app applies immediately to this file in Traverse. Use “Use for All” to update the macOS default for this file type.")
                .interfaceFont(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func selectAppForThisFile(_ appURL: URL) {
        let std = appURL.standardizedFileURL
        selectedAppPath = std.path
        let sysPath = OpenWithPreferences.shared.systemDefaultApp(for: item.url)?.standardizedFileURL.path
        if std.path == sysPath {
            OpenWithPreferences.shared.setPerFileApp(nil, for: item.url)
            hasPerFileOverride = false
            setFeedback("Using system default (\(OpenWithPreferences.shared.displayName(for: std))).")
        } else {
            OpenWithPreferences.shared.setPerFileApp(std, for: item.url)
            hasPerFileOverride = true
            setFeedback("“\(item.name)” will open with \(OpenWithPreferences.shared.displayName(for: std)).")
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Finder Tags").interfaceFont(.headline)
                Spacer()
                Button("+ Tag") { showingTagPopover = true }
                    .popover(isPresented: $showingTagPopover, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Toggle Finder Tags").interfaceFont(.callout.weight(.semibold))
                            ScrollView {
                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(tagCatalog.allTags, id: \.name) { entry in
                                        let active = finderTagItems.contains { $0.name.caseInsensitiveCompare(entry.name) == .orderedSame }
                                        Button {
                                            toggleTag(entry)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Circle()
                                                    .fill(Color(nsColor: tagCatalog.color(for: entry)))
                                                    .frame(width: 9, height: 9)
                                                Text(entry.name)
                                                    .lineLimit(1)
                                                Spacer()
                                                if active { Image(systemName: "checkmark").foregroundStyle(.tint) }
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isUpdatingTags)
                                    }
                                }
                            }
                            .frame(maxHeight: 170)
                            Divider()
                            Text("New Custom Tag").interfaceFont(.caption.weight(.medium)).foregroundStyle(.secondary)
                            HStack(spacing: 6) {
                                ForEach(FinderTagCatalogStore.colorChoices, id: \.index) { choice in
                                    Button {
                                        customTagColorIndex = choice.index
                                    } label: {
                                        Circle()
                                            .fill(Color(nsColor: choice.color))
                                            .frame(width: 14, height: 14)
                                            .overlay(
                                                Circle()
                                                    .strokeBorder(Color.white, lineWidth: customTagColorIndex == choice.index ? 2 : 0)
                                                    .padding(1)
                                            )
                                            .overlay(
                                                Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help(choice.name)
                                }
                            }
                            HStack(spacing: 6) {
                                TextField("Tag name", text: $customTag)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { addCustomTag() }
                                Button("Add", action: addCustomTag)
                                    .disabled(customTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isUpdatingTags)
                            }
                        }
                        .padding(12)
                        .frame(width: 244)
                    }
            }
            if finderTagItems.isEmpty {
                Text("No Finder tags assigned.")
                    .interfaceFont(.caption)
                    .foregroundStyle(.secondary)
            } else {
                PrivateNameChipLayout(spacing: 6) {
                    ForEach(finderTagItems, id: \.name) { tag in
                        HStack(spacing: 5) {
                            Circle().fill(Color(nsColor: tagCatalog.color(for: tag))).frame(width: 7, height: 7)
                            Text(tag.name).interfaceFont(.caption)
                            Button {
                                toggleTag(tag)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .disabled(isUpdatingTags)
                            .accessibilityLabel("Remove \(tag.name) tag")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.08), in: Capsule())
                    }
                }
            }
        }
    }

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Comments").interfaceFont(.headline)
                Spacer()
                if finderComment != savedComment {
                    Button("Save Comment") { applyComment() }
                }
            }
            TextField("Add a Finder comment…", text: $finderComment, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .onSubmit { applyComment() }
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Permissions & Lock").interfaceFont(.headline)
                Spacer()
                Toggle("Locked", isOn: Binding(
                    get: { isLocked },
                    set: { newValue in
                        do {
                            try LocalMetadataMutation.setLocked(newValue, at: item.url)
                            isLocked = newValue
                            setFeedback(newValue ? "Locked “\(item.name)”." : "Unlocked “\(item.name)”.")
                            onMetadataChanged()
                        } catch {
                            setFeedback("Could not update Locked flag.", isError: true)
                        }
                    }
                ))
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("").frame(width: 68, alignment: .leading)
                    Text("Read").interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Write").interfaceFont(.caption).foregroundStyle(.secondary)
                    Text("Execute").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                permissionRow("Owner", readBit: 0o400, writeBit: 0o200, execBit: 0o100)
                permissionRow("Group", readBit: 0o040, writeBit: 0o020, execBit: 0o010)
                permissionRow("Everyone", readBit: 0o004, writeBit: 0o002, execBit: 0o001)
            }
            HStack(spacing: 10) {
                Text("Octal:").interfaceFont(.caption).foregroundStyle(.secondary)
                TextField("0644", text: $octalText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .frame(width: 72)
                    .accessibilityLabel("POSIX permissions in octal")
                    .onChange(of: octalText) { _, value in
                        if let parsed = UInt16(value.trimmingCharacters(in: .whitespaces), radix: 8), parsed <= 0o7777 {
                            posixMode = parsed
                        }
                    }
                Spacer()
                Button("Apply Permissions") { applyPermissions() }
            }
        }
    }

    @ViewBuilder
    private func permissionRow(_ label: String, readBit: UInt16, writeBit: UInt16, execBit: UInt16) -> some View {
        GridRow {
            Text(label).interfaceFont(.callout).frame(width: 68, alignment: .leading)
            Toggle("\(label) Read", isOn: bitBinding(readBit)).labelsHidden().accessibilityLabel("\(label) Read")
            Toggle("\(label) Write", isOn: bitBinding(writeBit)).labelsHidden().accessibilityLabel("\(label) Write")
            Toggle("\(label) Execute", isOn: bitBinding(execBit)).labelsHidden().accessibilityLabel("\(label) Execute")
        }
    }

    private func bitBinding(_ bit: UInt16) -> Binding<Bool> {
        Binding(
            get: { (posixMode & bit) != 0 },
            set: { enabled in
                if enabled { posixMode |= bit } else { posixMode &= ~bit }
                octalText = String(format: "%04o", UInt32(posixMode))
            }
        )
    }

    private func loadState() {
        feedbackMessage = ""
        isLocked = item.isImmutable == true
        let masked = (item.mode ?? 0o644) & 0o7777
        posixMode = masked
        octalText = String(format: "%04o", UInt32(masked))
        let targetURL = item.url
        let isDir = item.isDirectory
        Task { @MainActor in
            let (tagItems, comment) = await Task.detached(priority: .userInitiated) {
                (LocalMetadataMutation.readFinderTagItems(at: targetURL),
                 LocalMetadataMutation.readFinderComment(at: targetURL))
            }.value
            guard item.url == targetURL else { return }
            finderTagItems = tagItems
            finderComment = comment
            savedComment = comment
            if !isDir {
                let apps = OpenWithPreferences.shared.availableApps(for: targetURL)
                let sysDef = OpenWithPreferences.shared.systemDefaultApp(for: targetURL)?.standardizedFileURL.path
                let hasOverride = OpenWithPreferences.shared.perFileApp(for: targetURL) != nil
                let effPath = OpenWithPreferences.shared.effectiveApp(for: targetURL)?.standardizedFileURL.path
                    ?? apps.first?.standardizedFileURL.path ?? ""
                availableApps = apps
                systemDefaultAppPath = sysDef
                hasPerFileOverride = hasOverride
                selectedAppPath = effPath
            } else {
                availableApps = []
                systemDefaultAppPath = nil
                hasPerFileOverride = false
                selectedAppPath = ""
            }
        }
    }

    private func chooseOtherApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        let handleResult: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let appURL = panel.url {
                let std = appURL.standardizedFileURL
                if !availableApps.contains(where: { $0.standardizedFileURL == std }) {
                    availableApps.append(std)
                }
                selectAppForThisFile(std)
            } else {
                // Trigger popup sync so it doesn't remain visually stuck on "Other…"
                let current = selectedAppPath
                selectedAppPath = ""
                selectedAppPath = current
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handleResult)
        } else {
            panel.begin(completionHandler: handleResult)
        }
    }

    private func toggleTag(_ tag: FinderTagItem) {
        guard !isUpdatingTags else { return }
        var next = finderTagItems
        if let idx = next.firstIndex(where: { $0.name.caseInsensitiveCompare(tag.name) == .orderedSame }) {
            next.remove(at: idx)
        } else {
            next.append(tag)
        }
        let targetURL = item.url
        let desired = next
        isUpdatingTags = true
        Task { @MainActor in
            defer { isUpdatingTags = false }
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    try LocalMetadataMutation.setFinderTagItems(desired, at: targetURL)
                    return LocalMetadataMutation.readFinderTagItems(at: targetURL)
                }.value
                guard item.url == targetURL else { return }
                finderTagItems = updated
                NotificationCenter.default.post(
                    name: FinderTagCatalogStore.tagsDidMutateNotification,
                    object: nil,
                    userInfo: ["tagsByURL": [targetURL: updated]]
                )
                setFeedback("Updated Finder tags.")
            } catch {
                setFeedback("Could not update Finder tags. Check permissions or lock status.", isError: true)
            }
        }
    }

    private func addCustomTag() {
        let cleaned = customTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        customTag = ""
        let created = tagCatalog.addCustomTag(name: cleaned, colorIndex: customTagColorIndex)
            ?? FinderTagItem(name: cleaned, colorIndex: customTagColorIndex)
        if !finderTagItems.contains(where: { $0.name.caseInsensitiveCompare(created.name) == .orderedSame }) {
            toggleTag(created)
        }
    }

    private func applyComment() {
        do {
            try LocalMetadataMutation.setFinderComment(finderComment, at: item.url)
            savedComment = finderComment
            setFeedback("Saved Finder comment.")
        } catch {
            setFeedback("Could not save Finder comment.", isError: true)
        }
    }

    private func applyPermissions() {
        do {
            try LocalMetadataMutation.setPOSIXPermissions(posixMode, at: item.url)
            setFeedback("Applied POSIX permissions \(String(format: "%04o", UInt32(posixMode))).")
            onMetadataChanged()
        } catch {
            setFeedback("Could not change POSIX permissions.", isError: true)
        }
    }

    private func tagColor(for tag: String) -> Color {
        Self.standardFinderTagColors.first(where: { $0.name.caseInsensitiveCompare(tag) == .orderedSame })?.color ?? .accentColor
    }

    private func setFeedback(_ text: String, isError: Bool = false) {
        feedbackMessage = text
        feedbackIsError = isError
    }
}

private struct OpenWithPopUpButton: NSViewRepresentable {
    let apps: [URL]
    let selectedPath: String
    let systemDefaultPath: String?
    let onSelectApp: (URL) -> Void
    let onChooseOther: () -> Void

    final class Coordinator: NSObject {
        var apps: [URL] = []
        var onSelectApp: (URL) -> Void
        var onChooseOther: () -> Void
        init(onSelectApp: @escaping (URL) -> Void, onChooseOther: @escaping () -> Void) {
            self.onSelectApp = onSelectApp
            self.onChooseOther = onChooseOther
        }
        @objc func selectionChanged(_ sender: NSPopUpButton) {
            guard let item = sender.selectedItem else { return }
            if item.tag == -1 {
                onChooseOther()
                return
            }
            if apps.indices.contains(item.tag) {
                onSelectApp(apps[item.tag])
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelectApp: onSelectApp, onChooseOther: onChooseOther)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .regular
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setAccessibilityLabel("Open With application")
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        return button
    }

    private static var appInfoCache: [String: (name: String, icon: NSImage)] = [:]

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.apps = apps
        context.coordinator.onSelectApp = onSelectApp
        context.coordinator.onChooseOther = onChooseOther
        button.removeAllItems()
        var selectedIndex = -1
        for (idx, app) in apps.enumerated() {
            let path = app.standardizedFileURL.path
            let isDefault = path == systemDefaultPath
            let cached: (name: String, icon: NSImage)
            if let hit = Self.appInfoCache[path] {
                cached = hit
            } else {
                let name = OpenWithPreferences.shared.displayName(for: app)
                let icon = NSWorkspace.shared.icon(forFile: app.path)
                icon.size = NSSize(width: 16, height: 16)
                let entry = (name, icon)
                if Self.appInfoCache.count >= 128 { Self.appInfoCache.removeAll(keepingCapacity: true) }
                Self.appInfoCache[path] = entry
                cached = entry
            }
            let title = cached.name + (isDefault ? " (Default)" : "")
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = cached.icon
            item.tag = idx
            button.menu?.addItem(item)
            if path == selectedPath {
                selectedIndex = idx
            }
        }
        if !apps.isEmpty {
            button.menu?.addItem(.separator())
        }
        let other = NSMenuItem(title: "Other…", action: nil, keyEquivalent: "")
        other.tag = -1
        button.menu?.addItem(other)
        if selectedIndex >= 0 {
            button.selectItem(at: selectedIndex)
        } else if !apps.isEmpty {
            button.selectItem(at: 0)
        }
    }
}
