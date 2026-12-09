import Foundation
import Combine
import ExplorerCore

/// Owns sidebar customization state and persists it to `sidebar-customization-v1.json`
/// independently of `sidebar-layout-v1.json`.
@MainActor
final class BrowserSidebarCustomizationController: ObservableObject {
    @Published private(set) var preferences = SidebarCustomizationPreferences()
    /// Pre-mutation snapshot of built-in sidebar items captured before hiding/relocating,
    /// so hidden and relocated items never vanish from the Sidebar Customizer preview.
    var rawBaseItemsSnapshot: [SidebarSectionSlot: [SidebarCustomizerItemSnapshot]] = [:]

    private let file: BrowserSnapshotFile?
    private let queue = DispatchQueue(label: "local.macexplorer.sidebar-customization", qos: .utility)
    private var loaded = false

    init(directory: URL?) {
        self.file = directory.map {
            BrowserSnapshotFile(directory: $0, name: "sidebar-customization-v1.json", maximumBytes: 262_144)
        }
    }

    func restoreIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let file else { return }
        let snapshot = file
        queue.async { [weak self] in
            guard let data = try? snapshot.read(),
                  let decoded = try? JSONDecoder().decode(SidebarCustomizationPreferences.self, from: data),
                  decoded.schema == 1 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.preferences.isDefault else { return }
                self.preferences = decoded
            }
        }
    }

    func update(_ mutate: (inout SidebarCustomizationPreferences) -> Void) {
        var next = preferences
        mutate(&next)
        guard next != preferences else { return }
        preferences = next
        persist(next)
    }

    func reset() {
        let fresh = SidebarCustomizationPreferences()
        preferences = fresh
        persist(fresh)
    }

    private func persist(_ value: SidebarCustomizationPreferences) {
        // Prune unreferenced custom icon PNGs on disk.
        var referencedImages = Set<String>()
        func collect(_ icon: SidebarCustomIcon?) {
            if case .imageFile(let name) = icon { referencedImages.insert((name as NSString).lastPathComponent) }
        }
        for cat in value.customCategories { collect(cat.customIcon) }
        for ov in value.sectionOverrides.values { collect(ov.customIcon) }
        for ov in value.itemOverrides.values { collect(ov.customIcon) }
        for item in value.customItems { collect(item.customIcon) }
        SidebarCustomIconStore.shared.pruneUnreferenced(keeping: referencedImages)

        guard let file else { return }
        let snapshot = file
        queue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(value) else { return }
            try? snapshot.write(data) { _ = try JSONDecoder().decode(SidebarCustomizationPreferences.self, from: $0) }
        }
    }
}

@MainActor
enum BrowserSidebarCustomizationRegistry {
    private final class WeakBox {
        weak var value: BrowserSidebarCustomizationController?
        init(_ value: BrowserSidebarCustomizationController) { self.value = value }
    }

    private static var owners: [String: WeakBox] = [:]

    static func owner(for directory: URL?) -> BrowserSidebarCustomizationController {
        guard let directory else { return BrowserSidebarCustomizationController(directory: nil) }
        let key = directory.standardizedFileURL.path
        owners = owners.filter { $0.value.value != nil }
        if let existing = owners[key]?.value { return existing }
        let created = BrowserSidebarCustomizationController(directory: directory)
        owners[key] = WeakBox(created)
        return created
    }
}

@MainActor
extension BrowserViewController {
    @objc func showSidebarCustomization(_ sender: Any?) {
        guard !isBrowserSuspended else { return }
        sidebarCustomizationWindow.show(for: self)
    }

    func applySidebarCustomizationAppearance() {
        let prefs = sidebarCustomization.preferences
        outline.selectionStyle = prefs.selectionStyle
        outline.refreshSelectionFocus()
    }

    func customizerItemKey(for node: SidebarNode) -> String {
        if let key = node.customizationKey { return key }
        if node.location == .computer { return "builtin:computer" }
        if node.action == .openTrash { return "action:trash" }
        if case .openFinderTag(let tag) = node.action { return "tag:" + tag }
        if let url = node.location?.directoryURL { return "dir:" + url.standardizedFileURL.path }
        if let saved = node.serverBookmark { return "server:" + saved.title }
        if let conn = node.connectionTarget { return "conn:" + conn.connection.uuidString }
        return "item:" + node.title
    }

    func customizerBaseItems(for slot: SidebarSectionSlot) -> [SidebarCustomizerItemSnapshot] {
        if let cached = sidebarCustomization.rawBaseItemsSnapshot[slot] {
            return cached
        }
        return liveBaseItems(for: slot)
    }

    private func liveBaseItems(for slot: SidebarSectionSlot) -> [SidebarCustomizerItemSnapshot] {
        let nodes: [SidebarNode]
        switch slot {
        case .builtIn(.computer):
            if let root = sidebarLayout.root(for: .computer) {
                nodes = [root]
            } else {
                nodes = []
            }
        case .builtIn(let section):
            nodes = sidebarLayout.root(for: section)?.children ?? []
        case .tags:
            let tagsRoot = sidebarRoots.first { root in
                guard root.group, let firstAction = root.children?.first?.action else { return false }
                if case .openFinderTag = firstAction { return true }
                return false
            }
            nodes = tagsRoot?.children ?? []
        case .custom:
            nodes = []
        }
        return nodes.filter { !($0.customizationKey?.hasPrefix("custom-item:") ?? false) }.map { node in
            let key = customizerItemKey(for: node)
            return SidebarCustomizerItemSnapshot(
                id: key,
                title: node.title,
                defaultTitle: node.title,
                symbolName: node.customSymbolName ?? node.icon,
                customIcon: node.customIcon,
                isGroup: false,
                sectionSlot: slot,
                isCustomItem: false,
                customItemID: nil,
                canDuplicate: true,
                canRemove: false,
                isHidden: false,
                customColor: node.customTintColor.map(SidebarRGBAColor.init)
            )
        }
    }

    func applySidebarCustomizationToRoots() {
        // Always capture the raw pre-mutation base snapshot BEFORE hiding/relocating items
        // so hidden and relocated items remain visible and recoverable in the Customizer.
        var snapshot: [SidebarSectionSlot: [SidebarCustomizerItemSnapshot]] = [:]
        for section in SidebarLayoutSection.allCases {
            snapshot[.builtIn(section)] = liveBaseItems(for: .builtIn(section))
        }
        snapshot[.tags] = liveBaseItems(for: .tags)
        sidebarCustomization.rawBaseItemsSnapshot = snapshot

        let prefs = sidebarCustomization.preferences
        guard !prefs.isDefault else { return }

        // Index all built-in nodes by customization key so we can relocate/duplicate/override cleanly.
        var nodesByKey: [String: SidebarNode] = [:]
        for root in sidebarRoots {
            if !root.group {
                let key = customizerItemKey(for: root)
                root.customizationKey = key
                nodesByKey[key] = root
            } else if let section = sidebarLayout.section(for: root) {
                let slot = SidebarSectionSlot.builtIn(section)
                if let ov = prefs.sectionOverrides[slot] {
                    if let customTitle = ov.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !customTitle.isEmpty {
                        root.title = customTitle
                    }
                    root.customIcon = ov.effectiveIcon
                    if let col = ov.color { root.customTintColor = col.nsColor }
                }
            }
            for child in root.children ?? [] {
                let key = customizerItemKey(for: child)
                child.customizationKey = key
                nodesByKey[key] = child
            }
        }

        // Apply overrides on non-group roots (e.g. "This Mac").
        sidebarRoots.removeAll { root in
            if !root.group {
                let key = customizerItemKey(for: root)
                if prefs.hiddenItems.contains(key) { return true }
                if let ov = prefs.itemOverrides[key] {
                    if let customTitle = ov.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !customTitle.isEmpty {
                        root.title = customTitle
                    }
                    if let sym = ov.symbolName, !sym.isEmpty { root.customSymbolName = sym }
                    root.customIcon = ov.effectiveIcon
                    if let col = ov.color { root.customTintColor = col.nsColor }
                }
            }
            if let section = sidebarLayout.section(for: root) {
                return prefs.isSectionHidden(.builtIn(section))
            }
            return false
        }

        // Build custom category roots.
        var customGroupMap: [UUID: SidebarNode] = [:]
        for category in prefs.customCategories where !category.isHidden {
            let group = SidebarNode(category.title, icon: category.symbolName ?? "folder", group: true, children: [])
            group.customSymbolName = category.symbolName
            group.customIcon = category.effectiveIcon
            group.customTintColor = category.color?.nsColor
            group.customizationKey = SidebarSectionSlot.custom(category.id).storageKey
            customGroupMap[category.id] = group
            sidebarRoots.append(group)
        }

        // Collect relocated items out of their original groups.
        var relocatedBuckets: [SidebarSectionSlot: [SidebarNode]] = [:]
        for root in sidebarRoots where root.group {
            guard var children = root.children else { continue }
            var kept: [SidebarNode] = []
            for child in children {
                let key = customizerItemKey(for: child)
                if prefs.hiddenItems.contains(key) { continue }
                if let ov = prefs.itemOverrides[key] {
                    if let customTitle = ov.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !customTitle.isEmpty {
                        child.title = customTitle
                    }
                    if let sym = ov.symbolName, !sym.isEmpty { child.customSymbolName = sym }
                    child.customIcon = ov.effectiveIcon
                    if let col = ov.color { child.customTintColor = col.nsColor }
                }
                if let targetSlot = prefs.relocatedItems[key] {
                    let currentSlot: SidebarSectionSlot? = sidebarLayout.section(for: root).map { .builtIn($0) }
                    if currentSlot != targetSlot {
                        relocatedBuckets[targetSlot, default: []].append(child)
                        continue
                    }
                }
                kept.append(child)
            }
            children = kept
            root.children = children
        }

        // Helper to resolve a SidebarNode for a target slot.
        func groupNode(for slot: SidebarSectionSlot) -> SidebarNode? {
            switch slot {
            case .builtIn(let section):
                return sidebarLayout.root(for: section)
            case .tags:
                return sidebarRoots.first { $0.group && ($0.children?.contains {
                    if case .openFinderTag = $0.action { return true }; return false
                } ?? false) }
            case .custom(let id):
                return customGroupMap[id]
            }
        }

        // Append relocated items into target groups.
        for (slot, items) in relocatedBuckets {
            if let target = groupNode(for: slot) {
                target.children = (target.children ?? []) + items
            }
        }

        // Append custom & duplicated items.
        for custom in prefs.customItems where !custom.isHidden {
            guard let target = groupNode(for: custom.section) else { continue }
            let node: SidebarNode
            if let sourceKey = custom.sourceItemKey, let original = nodesByKey[sourceKey] {
                let isExpandableFolder = original.location?.directoryURL != nil && original.children == nil
                node = SidebarNode(
                    custom.title,
                    location: original.location,
                    icon: custom.symbolName ?? original.icon,
                    children: isExpandableFolder ? nil : [],
                    connectionTarget: original.connectionTarget,
                    detail: original.detail,
                    remotePin: original.remotePin,
                    serverBookmark: original.serverBookmark,
                    action: original.action,
                    syncedDrive: original.syncedDrive
                )
            } else if let path = custom.folderPath {
                node = SidebarNode(custom.title, location: .directory(URL(fileURLWithPath: path, isDirectory: true)),
                                   icon: custom.symbolName ?? "folder", children: nil)
            } else {
                continue
            }
            node.customSymbolName = custom.symbolName
            node.customIcon = custom.effectiveIcon
            node.customTintColor = custom.color?.nsColor
            node.customizationKey = "custom-item:" + custom.id.uuidString
            target.children = (target.children ?? []) + [node]
        }

        // Apply unified section ordering if user customized section order.
        if let order = prefs.unifiedSectionOrder, !order.isEmpty {
            let slotIndex: [SidebarSectionSlot: Int] = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
            func rank(for root: SidebarNode) -> Int {
                if let section = sidebarLayout.section(for: root) {
                    return slotIndex[.builtIn(section)] ?? Int.max
                }
                if let key = root.customizationKey, key.hasPrefix("custom:"),
                   let uuid = UUID(uuidString: String(key.dropFirst("custom:".count))) {
                    return slotIndex[.custom(uuid)] ?? Int.max
                }
                return slotIndex[.tags] ?? Int.max
            }
            sidebarRoots.sort { rank(for: $0) < rank(for: $1) }
        }
    }
}
