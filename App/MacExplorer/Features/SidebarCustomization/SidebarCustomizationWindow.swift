import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ExplorerCore

/// Represents a snapshot row in the live interactive Sidebar Customization preview.
struct SidebarCustomizerItemSnapshot: Identifiable, Equatable {
    let id: String
    let title: String
    let defaultTitle: String
    let symbolName: String
    var customIcon: SidebarCustomIcon? = nil
    let isGroup: Bool
    let sectionSlot: SidebarSectionSlot
    let isCustomItem: Bool
    let customItemID: UUID?
    let canDuplicate: Bool
    let canRemove: Bool
    let isHidden: Bool
    let customColor: SidebarRGBAColor?
}

@MainActor
final class SidebarCustomizationWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var browser: BrowserViewController?

    func show(for browser: BrowserViewController) {
        self.browser = browser
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let viewport = ToolWindowChrome.initialViewport(
            size: NSSize(width: 860, height: 610),
            minimum: NSSize(width: 720, height: 500),
            scale: browser.settings.interfaceSize.scale
        )
        let host = InterfaceHostingController(
            rootView: SidebarCustomizationRootView(
                browser: browser,
                controller: browser.sidebarCustomization,
                settings: browser.settings,
                onClose: { [weak self] in self?.window?.close() }
            )
        )
        let window = ToolWindowChrome.makeWindow(
            title: "Customize Sidebar",
            size: viewport.size,
            minimumSize: viewport.minimum,
            content: host
        )
        window.delegate = self
        ToolWindowChrome.install(in: window, settings: browser.settings,
                                 initialContentSize: viewport.size, minimumContentSize: viewport.minimum)
        self.window = window
        ToolWindowChrome.position(window, relativeTo: browser.view.window)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

private enum SidebarCustomizerInspectorTab: String, CaseIterable, Identifiable {
    case item = "Selected Item"
    case appearance = "Appearance"
    var id: String { rawValue }
}

private struct SidebarCustomizationRootView: View {
    let browser: BrowserViewController
    @ObservedObject var controller: BrowserSidebarCustomizationController
    @ObservedObject var settings: BrowserSettings
    let onClose: () -> Void

    @State private var selectedTarget: SelectionTarget?
    @State private var inspectorTab: SidebarCustomizerInspectorTab = .item
    @State private var symbolSearch = ""
    @State private var customSymbolInput = ""
    @State private var hoveredID: String?
    @State private var draggedSectionKey: String?
    @State private var draggedItemKey: String?
    @State private var confirmingReset = false
    @State private var revision = 0

    enum SelectionTarget: Equatable {
        case section(SidebarSectionSlot)
        case item(String, isCustom: Bool, customID: UUID?, defaultTitle: String, defaultSymbol: String, currentSection: SidebarSectionSlot)
    }

    private var prefs: SidebarCustomizationPreferences { controller.preferences }

    private var orderedSlots: [SidebarSectionSlot] {
        let base: [SidebarSectionSlot] = [
            .builtIn(.computer),
            .builtIn(.places),
            .builtIn(.pinnedFolders),
            .builtIn(.pinnedConnections),
            .builtIn(.servers),
            .builtIn(.locations),
            .builtIn(.rememberedFolders),
            .tags
        ] + prefs.customCategories.map { .custom($0.id) }
        guard let custom = prefs.unifiedSectionOrder, !custom.isEmpty else { return base }
        let known = Set(base)
        var result = custom.filter { known.contains($0) }
        for slot in base where !result.contains(slot) { result.append(slot) }
        return result
    }

    private func previewItems(for slot: SidebarSectionSlot) -> [SidebarCustomizerItemSnapshot] {
        _ = revision
        var items: [SidebarCustomizerItemSnapshot] = []
        let builtIn = browser.customizerBaseItems(for: slot)
        for entry in builtIn {
            let effectiveSection = prefs.relocatedItems[entry.id] ?? entry.sectionSlot
            guard effectiveSection == slot else { continue }
            let override = prefs.itemOverrides[entry.id]
            let title = prefs.displayTitle(forItemKey: entry.id, fallback: entry.defaultTitle)
            let symbol = override?.symbolName ?? entry.symbolName
            items.append(SidebarCustomizerItemSnapshot(
                id: entry.id,
                title: title,
                defaultTitle: entry.defaultTitle,
                symbolName: symbol,
                isGroup: false,
                sectionSlot: slot,
                isCustomItem: false,
                customItemID: nil,
                canDuplicate: true,
                canRemove: false,
                isHidden: prefs.hiddenItems.contains(entry.id),
                customColor: override?.color
            ))
        }
        // Also pull built-in items relocated into this slot from other slots
        for otherSlot in orderedSlots where otherSlot != slot {
            for entry in browser.customizerBaseItems(for: otherSlot) where prefs.relocatedItems[entry.id] == slot {
                let override = prefs.itemOverrides[entry.id]
                let title = prefs.displayTitle(forItemKey: entry.id, fallback: entry.defaultTitle)
                let symbol = override?.symbolName ?? entry.symbolName
                items.append(SidebarCustomizerItemSnapshot(
                    id: entry.id,
                    title: title,
                    defaultTitle: entry.defaultTitle,
                    symbolName: symbol,
                    isGroup: false,
                    sectionSlot: slot,
                    isCustomItem: false,
                    customItemID: nil,
                    canDuplicate: true,
                    canRemove: false,
                    isHidden: prefs.hiddenItems.contains(entry.id),
                    customColor: override?.color
                ))
            }
        }
        for custom in prefs.customItems where custom.section == slot {
            items.append(SidebarCustomizerItemSnapshot(
                id: "custom-item:" + custom.id.uuidString,
                title: custom.title,
                defaultTitle: custom.title,
                symbolName: custom.symbolName ?? "folder",
                isGroup: false,
                sectionSlot: slot,
                isCustomItem: true,
                customItemID: custom.id,
                canDuplicate: true,
                canRemove: true,
                isHidden: custom.isHidden,
                customColor: custom.color
            ))
        }
        return items
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                leftPreviewPane
                    .frame(width: 286)
                Divider()
                rightInspectorPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footerBar
        }
        .onAppear {
            if selectedTarget == nil {
                selectedTarget = .section(.builtIn(.servers))
            }
        }
        .alert("Reset Sidebar to Defaults?", isPresented: $confirmingReset) {
            Button("Reset", role: .destructive) {
                controller.reset()
                if let fence = browser.sidebarLayout.fence() {
                    _ = browser.sidebarLayout.reset(captured: fence)
                }
                settings.showsSidebarTags = true
                browser.rebuildSidebar()
                revision += 1
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This restores default categories, item order, icons, colors, and sidebar appearance.")
        }
    }

    // MARK: - Left Pane (Live Interactive Sidebar Preview)

    private var leftPreviewPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Live Sidebar Preview")
                    .interfaceFont(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Drag to reorder")
                    .interfaceFont(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(orderedSlots, id: \.storageKey) { slot in
                        if slot == .builtIn(.computer) {
                            thisMacPreviewRow
                        } else {
                            sectionPreviewBlock(for: slot)
                        }
                    }
                }
                .padding(10)
            }
            .background(previewBackdrop)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Divider()
            HStack(spacing: 8) {
                Button {
                    addNewCategory()
                } label: {
                    Label("New Category", systemImage: "folder.badge.plus")
                }
                .controlSize(.small)
                Spacer()
                Button {
                    addFolderShortcut()
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var previewBackdrop: some View {
        let palette = ThemedPreviewPalette(settings: settings)
        ZStack {
            if palette.usesGlass(for: .sidebar) || prefs.backgroundStyle != .solid {
                palette.glassBackdropGradient
            }
            switch prefs.backgroundStyle {
            case .glass:
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(palette.surfaceFill(for: .sidebar))
            case .vibrant:
                Rectangle().fill(.regularMaterial)
                Rectangle().fill(palette.surfaceFill(for: .sidebar).opacity(0.65))
            case .solid:
                Rectangle().fill(palette.surfaceFill(for: .sidebar))
            case .tinted:
                Rectangle().fill(.ultraThinMaterial)
                Rectangle().fill(prefs.tintColor.swiftUIColor.opacity(prefs.tintOpacity))
            }
        }
    }

    private var thisMacPreviewRow: some View {
        let key = "builtin:computer"
        let override = prefs.itemOverrides[key]
        let hidden = prefs.isSectionHidden(.builtIn(.computer))
        let isSelected = selectedTarget == .section(.builtIn(.computer))
        let title = prefs.displayTitle(for: .builtIn(.computer), fallback: "This Mac")
        let icon = override?.symbolName ?? "desktopcomputer"
        return HStack(spacing: 7) {
            previewIcon(symbol: icon, customColor: override?.color)
            Text(title)
                .interfaceFont(.callout.weight(.medium))
                .lineLimit(1)
                .opacity(hidden ? 0.45 : 1)
            Spacer(minLength: 4)
            if hoveredID == key || hidden {
                Button {
                    controller.update { $0.setSectionHidden(!hidden, for: .builtIn(.computer)) }
                    browser.rebuildSidebar()
                    revision += 1
                } label: {
                    Image(systemName: hidden ? "eye.slash" : "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(hidden ? "Show in sidebar" : "Hide from sidebar")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(selectionPill(selected: isSelected))
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? key : (hoveredID == key ? nil : hoveredID) }
        .onTapGesture {
            selectedTarget = .section(.builtIn(.computer))
            inspectorTab = .item
        }
    }

    private func sectionPreviewBlock(for slot: SidebarSectionSlot) -> some View {
        let hidden = prefs.isSectionHidden(slot)
        let title = prefs.displayTitle(for: slot, fallback: slot.defaultTitle)
        let isSelected = selectedTarget == .section(slot)
        let sectionItems = previewItems(for: slot)
        let sectionKey = slot.storageKey

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let customIcon = sectionSymbol(for: slot) {
                    previewIcon(symbol: customIcon, customColor: sectionColor(for: slot), size: 11)
                }
                Text(title)
                    .interfaceFont(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .opacity(hidden ? 0.45 : 1)
                Spacer(minLength: 4)
                if hoveredID == sectionKey || hidden {
                    Button {
                        toggleSectionHidden(slot, hidden: !hidden)
                    } label: {
                        Image(systemName: hidden ? "eye.slash" : "eye")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(hidden ? "Show category" : "Hide category")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(selectionPill(selected: isSelected))
            .contentShape(Rectangle())
            .onHover { hoveredID = $0 ? sectionKey : (hoveredID == sectionKey ? nil : hoveredID) }
            .onTapGesture {
                selectedTarget = .section(slot)
                inspectorTab = .item
            }
            .onDrag {
                draggedSectionKey = sectionKey
                draggedItemKey = nil
                return NSItemProvider(object: ("section:" + sectionKey) as NSString)
            }
            .onDrop(of: [.plainText], isTargeted: nil) { providers in
                handleDrop(providers: providers, ontoSection: slot)
            }

            if !hidden {
                if sectionItems.isEmpty {
                    Text(slot == .builtIn(.servers) ? "Connections appear here" : "Drop items here")
                        .interfaceFont(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 22)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onDrop(of: [.plainText], isTargeted: nil) { providers in
                            handleDrop(providers: providers, ontoSection: slot)
                        }
                } else {
                    ForEach(sectionItems) { item in
                        itemPreviewRow(item)
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    private func itemPreviewRow(_ item: SidebarCustomizerItemSnapshot) -> some View {
        let isSelected: Bool = {
            if case .item(let id, _, _, _, _, _) = selectedTarget { return id == item.id }
            return false
        }()
        return HStack(spacing: 7) {
            previewIcon(symbol: item.symbolName, customColor: item.customColor)
            Text(item.title)
                .interfaceFont(.callout)
                .lineLimit(1)
                .opacity(item.isHidden ? 0.45 : 1)
            Spacer(minLength: 4)
            if hoveredID == item.id || item.isHidden {
                if item.canDuplicate {
                    Button {
                        duplicateItem(item)
                    } label: {
                        Image(systemName: "plus.square.on.square")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Duplicate item")
                }
                Button {
                    toggleItemHidden(item)
                } label: {
                    Image(systemName: item.isHidden ? "eye.slash" : "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(item.isHidden ? "Show item" : "Hide item")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(selectionPill(selected: isSelected))
        .contentShape(Rectangle())
        .onHover { hoveredID = $0 ? item.id : (hoveredID == item.id ? nil : hoveredID) }
        .onTapGesture {
            selectedTarget = .item(
                item.id,
                isCustom: item.isCustomItem,
                customID: item.customItemID,
                defaultTitle: item.defaultTitle,
                defaultSymbol: item.symbolName,
                currentSection: item.sectionSlot
            )
            customSymbolInput = item.symbolName
            inspectorTab = .item
        }
        .onDrag {
            draggedItemKey = item.id
            draggedSectionKey = nil
            return NSItemProvider(object: ("item:" + item.id) as NSString)
        }
        .onDrop(of: [.plainText], isTargeted: nil) { providers in
            handleDrop(providers: providers, ontoSection: item.sectionSlot)
        }
    }

    @ViewBuilder
    private func previewIcon(symbol: String, customColor: SidebarRGBAColor?, size: CGFloat = 13) -> some View {
        let tint: Color = {
            if let customColor { return customColor.swiftUIColor }
            if prefs.iconStyle == .colorful {
                return Color(nsColor: SidebarCustomizationPreferences.semanticColor(for: symbol))
            }
            return .secondary
        }()
        Image(systemName: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil ? symbol : "folder")
            .font(.system(size: size))
            .foregroundStyle(tint)
            .frame(width: 16, alignment: .center)
    }

    @ViewBuilder
    private func selectionPill(selected: Bool) -> some View {
        if selected {
            switch prefs.selectionStyle {
            case .adaptive:
                RoundedRectangle(cornerRadius: 6).fill(InterfaceAccent.color.opacity(0.22))
            case .passive:
                RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.11))
            case .alwaysAccent:
                RoundedRectangle(cornerRadius: 6).fill(InterfaceAccent.color.opacity(0.28))
            }
        } else {
            Color.clear
        }
    }

    // MARK: - Right Pane (Inspector & Appearance)

    private var rightInspectorPane: some View {
        VStack(spacing: 0) {
            Picker("", selection: $inspectorTab) {
                ForEach(SidebarCustomizerInspectorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch inspectorTab {
                    case .item:
                        selectedItemInspector
                    case .appearance:
                        appearanceInspector
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var selectedItemInspector: some View {
        switch selectedTarget {
        case .none:
            Text("Select any category or item in the preview on the left to customize its name, icon, color, or category.")
                .interfaceFont(.callout)
                .foregroundStyle(.secondary)
        case .section(let slot):
            sectionInspector(for: slot)
        case .item(let key, let isCustom, let customID, let defaultTitle, let defaultSymbol, let currentSection):
            itemInspector(
                key: key,
                isCustom: isCustom,
                customID: customID,
                defaultTitle: defaultTitle,
                defaultSymbol: defaultSymbol,
                currentSection: currentSection
            )
        }
    }

    private func sectionInspector(for slot: SidebarSectionSlot) -> some View {
        let isCustomCategory: Bool = {
            if case .custom = slot { return true }
            return false
        }()
        let titleBinding = Binding<String>(
            get: { prefs.displayTitle(for: slot, fallback: slot.defaultTitle) },
            set: { newValue in
                controller.update { p in
                    if case .custom(let id) = slot, let idx = p.customCategories.firstIndex(where: { $0.id == id }) {
                        p.customCategories[idx].title = newValue
                    } else {
                        var ov = p.sectionOverrides[slot] ?? SidebarSectionStyleOverride()
                        ov.customTitle = newValue.trimmingCharacters(in: .whitespacesAndNewlines) == slot.defaultTitle ? nil : newValue
                        p.sectionOverrides[slot] = ov.isEmpty ? nil : ov
                    }
                }
                browser.rebuildSidebar()
                revision += 1
            }
        )
        let hiddenBinding = Binding<Bool>(
            get: { !prefs.isSectionHidden(slot) },
            set: { visible in
                toggleSectionHidden(slot, hidden: !visible)
            }
        )
        return VStack(alignment: .leading, spacing: 14) {
            Text(isCustomCategory ? "Custom Category" : "Category: \(slot.defaultTitle)")
                .interfaceFont(.headline)

            HStack {
                Text("Label").frame(width: 72, alignment: .leading)
                TextField(slot.defaultTitle, text: titleBinding)
                    .textFieldStyle(.roundedBorder)
            }

            Toggle("Show in sidebar", isOn: hiddenBinding)

            if slot == .builtIn(.servers) {
                Toggle("Show Network category even when no servers or cloud drives are connected", isOn: Binding(
                    get: { prefs.showNetworkWhenEmpty },
                    set: { show in
                        controller.update { $0.showNetworkWhenEmpty = show }
                        browser.rebuildSidebar()
                        revision += 1
                    }
                ))
            }

            if isCustomCategory, case .custom(let id) = slot {
                Divider()
                colorSwatchesPicker(
                    selected: sectionColor(for: slot),
                    onSelect: { color in
                        controller.update { p in
                            if let idx = p.customCategories.firstIndex(where: { $0.id == id }) {
                                p.customCategories[idx].color = color
                            }
                        }
                        browser.rebuildSidebar()
                        revision += 1
                    }
                )
                symbolPickerSection(
                    selectedSymbol: sectionSymbol(for: slot) ?? "folder",
                    onSelectIcon: { icon in
                        controller.update { p in
                            if let idx = p.customCategories.firstIndex(where: { $0.id == id }) {
                                p.customCategories[idx].customIcon = icon
                                if case .sfSymbol(let sym) = icon {
                                    p.customCategories[idx].symbolName = sym
                                } else if icon == nil {
                                    p.customCategories[idx].symbolName = nil
                                }
                            }
                        }
                        browser.rebuildSidebar()
                        revision += 1
                    }
                )
                Divider()
                Button(role: .destructive) {
                    removeCustomCategory(id)
                } label: {
                    Label("Remove Category", systemImage: "trash")
                }
            }
        }
    }

    private func itemInspector(
        key: String,
        isCustom: Bool,
        customID: UUID?,
        defaultTitle: String,
        defaultSymbol: String,
        currentSection: SidebarSectionSlot
    ) -> some View {
        let titleBinding = Binding<String>(
            get: {
                if let customID, let custom = prefs.customItems.first(where: { $0.id == customID }) {
                    return custom.title
                }
                return prefs.displayTitle(forItemKey: key, fallback: defaultTitle)
            },
            set: { newValue in
                controller.update { p in
                    if let customID, let idx = p.customItems.firstIndex(where: { $0.id == customID }) {
                        p.customItems[idx].title = newValue
                    } else {
                        var ov = p.itemOverrides[key] ?? SidebarItemStyleOverride()
                        ov.customTitle = newValue.trimmingCharacters(in: .whitespacesAndNewlines) == defaultTitle ? nil : newValue
                        p.itemOverrides[key] = ov.isEmpty ? nil : ov
                    }
                }
                browser.rebuildSidebar()
                revision += 1
            }
        )
        let currentItemColor: SidebarRGBAColor? = {
            if let customID, let custom = prefs.customItems.first(where: { $0.id == customID }) {
                return custom.color
            }
            return prefs.itemOverrides[key]?.color
        }()
        let currentItemSymbol: String = {
            if let customID, let custom = prefs.customItems.first(where: { $0.id == customID }) {
                return custom.symbolName ?? defaultSymbol
            }
            return prefs.itemOverrides[key]?.symbolName ?? defaultSymbol
        }()
        let categorySlots = orderedSlots.filter { $0 != .builtIn(.computer) }
        let sectionBinding = Binding<SidebarSectionSlot>(
            get: {
                if let customID, let custom = prefs.customItems.first(where: { $0.id == customID }) {
                    return custom.section
                }
                return prefs.relocatedItems[key] ?? currentSection
            },
            set: { targetSlot in
                controller.update { p in
                    if let customID, let idx = p.customItems.firstIndex(where: { $0.id == customID }) {
                        p.customItems[idx].section = targetSlot
                    } else {
                        p.relocatedItems[key] = targetSlot
                    }
                }
                browser.rebuildSidebar()
                revision += 1
            }
        )

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Item Settings").interfaceFont(.headline)
                Spacer()
                Button {
                    let snapshot = SidebarCustomizerItemSnapshot(
                        id: key, title: titleBinding.wrappedValue, defaultTitle: defaultTitle,
                        symbolName: currentItemSymbol, isGroup: false, sectionSlot: sectionBinding.wrappedValue,
                        isCustomItem: isCustom, customItemID: customID, canDuplicate: true, canRemove: isCustom,
                        isHidden: false, customColor: currentItemColor
                    )
                    duplicateItem(snapshot)
                } label: {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }
                .controlSize(.small)
                if isCustom, let customID {
                    Button(role: .destructive) {
                        controller.update { p in p.customItems.removeAll { $0.id == customID } }
                        selectedTarget = .section(currentSection)
                        browser.rebuildSidebar()
                        revision += 1
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                Text("Label").frame(width: 72, alignment: .leading)
                TextField(defaultTitle, text: titleBinding)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("Category").frame(width: 72, alignment: .leading)
                Picker("", selection: sectionBinding) {
                    ForEach(categorySlots, id: \.storageKey) { slot in
                        Text(prefs.displayTitle(for: slot, fallback: slot.defaultTitle)).tag(slot)
                    }
                }
                .labelsHidden()
            }

            Divider()

            colorSwatchesPicker(selected: currentItemColor) { color in
                controller.update { p in
                    if let customID, let idx = p.customItems.firstIndex(where: { $0.id == customID }) {
                        p.customItems[idx].color = color
                    } else {
                        var ov = p.itemOverrides[key] ?? SidebarItemStyleOverride()
                        ov.color = color
                        p.itemOverrides[key] = ov.isEmpty ? nil : ov
                    }
                }
                browser.rebuildSidebar()
                revision += 1
            }

            Divider()

            symbolPickerSection(
                selectedSymbol: currentItemSymbol,
                onSelectIcon: { icon in
                    controller.update { p in
                        if let customID, let idx = p.customItems.firstIndex(where: { $0.id == customID }) {
                            p.customItems[idx].customIcon = icon
                            if case .sfSymbol(let sym) = icon {
                                p.customItems[idx].symbolName = sym
                            } else if icon == nil {
                                p.customItems[idx].symbolName = nil
                            }
                        } else {
                            var ov = p.itemOverrides[key] ?? SidebarItemStyleOverride()
                            ov.customIcon = icon
                            if case .sfSymbol(let sym) = icon {
                                ov.symbolName = sym
                            } else if icon == nil {
                                ov.symbolName = nil
                            }
                            p.itemOverrides[key] = ov.isEmpty ? nil : ov
                        }
                    }
                    browser.rebuildSidebar()
                    revision += 1
                }
            )
        }
    }

    private func colorSwatchesPicker(selected: SidebarRGBAColor?, onSelect: @escaping (SidebarRGBAColor?) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Icon Color").interfaceFont(.subheadline.weight(.medium))
                Spacer()
                if selected != nil {
                    Button("Default") { onSelect(nil) }
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                ForEach(SidebarRGBAColor.presets, id: \.name) { preset in
                    let active = selected == preset.color
                    Button {
                        onSelect(preset.color)
                    } label: {
                        Circle()
                            .fill(preset.color.swiftUIColor)
                            .frame(width: 20, height: 20)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(active ? 0.85 : 0.15), lineWidth: active ? 2 : 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(preset.name)
                }
                ColorPicker("", selection: Binding(
                    get: { selected?.swiftUIColor ?? .accentColor },
                    set: { onSelect(SidebarRGBAColor(NSColor($0))) }
                ), supportsOpacity: false)
                .labelsHidden()
                .help("Choose custom color")
            }
        }
    }

    private func chooseCustomImageIcon(onSelectIcon: @escaping (SidebarCustomIcon?) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Choose Sidebar Icon Image"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .icns, .svg, .heic, .tiff]
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            if let filename = SidebarCustomIconStore.shared.importImage(from: url) {
                onSelectIcon(.imageFile(filename))
            }
        }
        if let win = NSApp.keyWindow {
            panel.beginSheetModal(for: win, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }

    private func symbolPickerSection(selectedSymbol: String, onSelectIcon: @escaping (SidebarCustomIcon?) -> Void) -> some View {
        let query = symbolSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filteredExpanded = query.isEmpty
            ? SidebarCustomIconStore.expandedSymbols
            : SidebarCustomIconStore.expandedSymbols.filter { $0.lowercased().contains(query) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Custom Icon").interfaceFont(.subheadline.weight(.medium))
                Spacer()
                Button("Choose Image…") { chooseCustomImageIcon(onSelectIcon: onSelectIcon) }
                    .controlSize(.small)
                Button("Reset Icon") { onSelectIcon(nil) }
                    .buttonStyle(.link)
                    .controlSize(.small)
            }
            HStack(spacing: 8) {
                TextField("Search SF Symbols, or enter any symbol / emoji…", text: $symbolSearch)
                    .textFieldStyle(.roundedBorder)
                if !query.isEmpty {
                    if NSImage(systemSymbolName: query, accessibilityDescription: nil) != nil {
                        Button("Use Symbol") { onSelectIcon(.sfSymbol(query)) }
                            .controlSize(.small)
                    } else if symbolSearch.trimmingCharacters(in: .whitespacesAndNewlines).count <= 4 {
                        Button("Use Emoji") {
                            onSelectIcon(.emoji(symbolSearch.trimmingCharacters(in: .whitespacesAndNewlines)))
                        }
                        .controlSize(.small)
                    }
                }
            }
            Text("Emoji")
                .interfaceFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 5), count: 12), spacing: 5) {
                ForEach(SidebarCustomIconStore.curatedEmojis, id: \.self) { emoji in
                    Button {
                        onSelectIcon(.emoji(emoji))
                    } label: {
                        Text(emoji)
                            .font(.system(size: 14))
                            .frame(width: 28, height: 26)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("SF Symbols (\(filteredExpanded.count))")
                .interfaceFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 10), spacing: 6) {
                ForEach(filteredExpanded, id: \.self) { name in
                    let active = selectedSymbol == name
                    Button {
                        onSelectIcon(.sfSymbol(name))
                    } label: {
                        Image(systemName: name)
                            .font(.system(size: 14))
                            .frame(width: 30, height: 28)
                            .background(active ? InterfaceAccent.color.opacity(0.22) : Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(active ? InterfaceAccent.color : Color.clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(name)
                }
            }
        }
    }

    // MARK: - Appearance Inspector

    private var appearanceInspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Background & Material").interfaceFont(.headline)
                Picker("Background", selection: Binding(
                    get: { prefs.backgroundStyle },
                    set: { style in
                        controller.update { $0.backgroundStyle = style }
                        browser.updateMaterialSurfaces()
                    }
                )) {
                    ForEach(SidebarBackgroundStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                Text(prefs.backgroundStyle.summary)
                    .interfaceFont(.caption).foregroundStyle(.secondary)

                if prefs.backgroundStyle == .tinted {
                    colorSwatchesPicker(selected: prefs.tintColor) { color in
                        guard let color else { return }
                        controller.update { $0.tintColor = color }
                        browser.updateMaterialSurfaces()
                    }
                    HStack {
                        Text("Tint strength").interfaceFont(.callout)
                        Slider(value: Binding(
                            get: { prefs.tintOpacity },
                            set: { opacity in
                                controller.update { $0.tintOpacity = opacity }
                                browser.updateMaterialSurfaces()
                            }
                        ), in: 0.05...0.35)
                        Text("\(Int(prefs.tintOpacity * 100))%")
                            .interfaceFont(.caption).monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Selection Highlight").interfaceFont(.headline)
                ForEach(SidebarSelectionStyle.allCases) { style in
                    let active = prefs.selectionStyle == style
                    Button {
                        controller.update { $0.selectionStyle = style }
                        browser.applySidebarCustomizationAppearance()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(active ? InterfaceAccent.color : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(style.title).interfaceFont(.callout.weight(.medium))
                                Text(style.summary).interfaceFont(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(active ? InterfaceAccent.color.opacity(0.10) : Color.primary.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Icon Style").interfaceFont(.headline)
                Picker("Icons", selection: Binding(
                    get: { prefs.iconStyle },
                    set: { style in
                        controller.update { $0.iconStyle = style }
                        browser.outline.reloadData()
                        browser.sidebarLayout.restoreExpansion()
                    }
                )) {
                    ForEach(SidebarIconStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                Text(prefs.iconStyle.summary)
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Quick Options").interfaceFont(.headline)
                Toggle("Show Network category even when empty", isOn: Binding(
                    get: { prefs.showNetworkWhenEmpty },
                    set: { show in
                        controller.update { $0.showNetworkWhenEmpty = show }
                        browser.rebuildSidebar()
                        revision += 1
                    }
                ))
                Toggle("Show Color Tags section", isOn: Binding(
                    get: { settings.showsSidebarTags && !prefs.isSectionHidden(.tags) },
                    set: { show in
                        toggleSectionHidden(.tags, hidden: !show)
                    }
                ))
                Toggle("Show Eject buttons beside external drives", isOn: $settings.showsSidebarEject)
            }
        }
    }

    private var footerBar: some View {
        HStack {
            Button("Reset to Defaults…") { confirmingReset = true }
            Spacer()
            Button("Done") { onClose() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Actions

    private func sectionSymbol(for slot: SidebarSectionSlot) -> String? {
        if case .custom(let id) = slot {
            return prefs.customCategories.first(where: { $0.id == id })?.symbolName
        }
        return prefs.sectionOverrides[slot]?.symbolName
    }

    private func sectionColor(for slot: SidebarSectionSlot) -> SidebarRGBAColor? {
        if case .custom(let id) = slot {
            return prefs.customCategories.first(where: { $0.id == id })?.color
        }
        return prefs.sectionOverrides[slot]?.color
    }

    private func toggleSectionHidden(_ slot: SidebarSectionSlot, hidden: Bool) {
        if slot == .tags {
            settings.showsSidebarTags = !hidden
        }
        controller.update { $0.setSectionHidden(hidden, for: slot) }
        browser.rebuildSidebar()
        revision += 1
    }

    private func toggleItemHidden(_ item: SidebarCustomizerItemSnapshot) {
        controller.update { p in
            if let customID = item.customItemID, let idx = p.customItems.firstIndex(where: { $0.id == customID }) {
                p.customItems[idx].isHidden.toggle()
            } else if p.hiddenItems.contains(item.id) {
                p.hiddenItems.remove(item.id)
            } else {
                p.hiddenItems.insert(item.id)
            }
        }
        browser.rebuildSidebar()
        revision += 1
    }

    private func duplicateItem(_ item: SidebarCustomizerItemSnapshot) {
        let sourceKey: String? = item.isCustomItem
            ? prefs.customItems.first(where: { $0.id == item.customItemID })?.sourceItemKey
            : item.id
        let folderPath: String? = item.isCustomItem
            ? prefs.customItems.first(where: { $0.id == item.customItemID })?.folderPath
            : nil
        let copy = SidebarCustomItem(
            section: item.sectionSlot,
            title: item.title + " Copy",
            symbolName: item.symbolName,
            color: item.customColor,
            isHidden: false,
            sourceItemKey: sourceKey,
            folderPath: folderPath
        )
        controller.update { $0.customItems.append(copy) }
        browser.rebuildSidebar()
        selectedTarget = .item(
            "custom-item:" + copy.id.uuidString,
            isCustom: true,
            customID: copy.id,
            defaultTitle: copy.title,
            defaultSymbol: copy.symbolName ?? "folder",
            currentSection: copy.section
        )
        revision += 1
    }

    private func addNewCategory() {
        let count = prefs.customCategories.count + 1
        let category = SidebarCustomCategory(title: "Category \(count)", symbolName: "folder")
        controller.update { p in
            p.customCategories.append(category)
            var order = orderedSlots
            if !order.contains(.custom(category.id)) { order.append(.custom(category.id)) }
            p.unifiedSectionOrder = order
        }
        browser.rebuildSidebar()
        selectedTarget = .section(.custom(category.id))
        inspectorTab = .item
        revision += 1
    }

    private func removeCustomCategory(_ id: UUID) {
        let slot = SidebarSectionSlot.custom(id)
        controller.update { p in
            p.customCategories.removeAll { $0.id == id }
            p.unifiedSectionOrder?.removeAll { $0 == slot }
            p.customItems.removeAll { $0.section == slot }
            for (k, v) in p.relocatedItems where v == slot { p.relocatedItems.removeValue(forKey: k) }
        }
        browser.rebuildSidebar()
        selectedTarget = .section(.builtIn(.servers))
        revision += 1
    }

    private func addFolderShortcut() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add to Sidebar"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let targetSlot: SidebarSectionSlot = {
            if case .section(let slot) = selectedTarget, slot != .builtIn(.computer) { return slot }
            return .builtIn(.places)
        }()
        let item = SidebarCustomItem(
            section: targetSlot,
            title: url.lastPathComponent,
            symbolName: "folder",
            folderPath: url.standardizedFileURL.path
        )
        controller.update { $0.customItems.append(item) }
        browser.rebuildSidebar()
        selectedTarget = .item(
            "custom-item:" + item.id.uuidString,
            isCustom: true,
            customID: item.id,
            defaultTitle: item.title,
            defaultSymbol: "folder",
            currentSection: targetSlot
        )
        revision += 1
    }

    private func handleDrop(providers: [NSItemProvider], ontoSection targetSlot: SidebarSectionSlot) -> Bool {
        if let sectionKey = draggedSectionKey,
           let sourceSlot = orderedSlots.first(where: { $0.storageKey == sectionKey }),
           sourceSlot != targetSlot {
            controller.update { p in
                var order = orderedSlots
                if let from = order.firstIndex(of: sourceSlot), let to = order.firstIndex(of: targetSlot) {
                    let moved = order.remove(at: from)
                    order.insert(moved, at: to)
                    p.unifiedSectionOrder = order
                }
            }
            draggedSectionKey = nil
            browser.rebuildSidebar()
            revision += 1
            return true
        }
        if let itemKey = draggedItemKey, targetSlot != .builtIn(.computer) {
            controller.update { p in
                if itemKey.hasPrefix("custom-item:"),
                   let uuid = UUID(uuidString: String(itemKey.dropFirst("custom-item:".count))),
                   let idx = p.customItems.firstIndex(where: { $0.id == uuid }) {
                    p.customItems[idx].section = targetSlot
                } else {
                    p.relocatedItems[itemKey] = targetSlot
                }
            }
            draggedItemKey = nil
            browser.rebuildSidebar()
            revision += 1
            return true
        }
        return false
    }
}
