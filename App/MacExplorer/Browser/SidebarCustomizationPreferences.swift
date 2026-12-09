import AppKit
import SwiftUI
import ExplorerCore

/// Companion customization preferences for the Sidebar.
/// Stored separately from `sidebar-layout-v1.json` so canonical v1/v2 layout
/// ordering and verification invariants remain untouched.
enum SidebarBackgroundStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case glass
    case vibrant
    case solid
    case tinted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .glass: "Liquid Glass"
        case .vibrant: "Vibrant"
        case .solid: "Solid"
        case .tinted: "Tinted"
        }
    }

    var summary: String {
        switch self {
        case .glass: "Follows the window's Liquid Glass material."
        case .vibrant: "Soft translucent backdrop matching macOS sidebars."
        case .solid: "Clean opaque background with maximum contrast."
        case .tinted: "Applies your chosen accent tint over the sidebar."
        }
    }
}

enum SidebarSelectionStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case adaptive
    case passive
    case alwaysAccent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .adaptive: "Muted when inactive"
        case .passive: "Always monochrome"
        case .alwaysAccent: "Always accented"
        }
    }

    var summary: String {
        switch self {
        case .adaptive: "Highlights in your accent color while focused, then softens to monochrome when you click into files."
        case .passive: "Uses a calm monochrome pill whether focused or unfocused."
        case .alwaysAccent: "Keeps a subtle accent tint visible even when working in the file pane."
        }
    }
}

enum SidebarIconStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case monochrome
    case colorful

    var id: String { rawValue }

    var title: String {
        switch self {
        case .monochrome: "Monochrome"
        case .colorful: "Colorful"
        }
    }

    var summary: String {
        switch self {
        case .monochrome: "Uniform neutral icons. Per-item custom colors still apply."
        case .colorful: "Semantic macOS colors for Places, Drives, Network, and custom icons."
        }
    }
}

struct SidebarRGBAColor: Codable, Equatable, Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
        self.alpha = min(1, max(0, alpha))
    }

    init(_ color: NSColor) {
        let converted = color.usingColorSpace(.sRGB) ?? color
        self.init(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent),
            alpha: Double(converted.alphaComponent)
        )
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    static let presets: [(name: String, color: SidebarRGBAColor)] = [
        ("Blue", SidebarRGBAColor(red: 0.16, green: 0.52, blue: 0.96)),
        ("Indigo", SidebarRGBAColor(red: 0.36, green: 0.38, blue: 0.92)),
        ("Purple", SidebarRGBAColor(red: 0.65, green: 0.35, blue: 0.90)),
        ("Pink", SidebarRGBAColor(red: 0.92, green: 0.30, blue: 0.54)),
        ("Red", SidebarRGBAColor(red: 0.90, green: 0.27, blue: 0.25)),
        ("Orange", SidebarRGBAColor(red: 0.95, green: 0.55, blue: 0.18)),
        ("Yellow", SidebarRGBAColor(red: 0.92, green: 0.74, blue: 0.16)),
        ("Green", SidebarRGBAColor(red: 0.22, green: 0.72, blue: 0.38)),
        ("Teal", SidebarRGBAColor(red: 0.18, green: 0.68, blue: 0.74)),
        ("Graphite", SidebarRGBAColor(red: 0.52, green: 0.54, blue: 0.58))
    ]
}

enum SidebarSectionSlot: Codable, Equatable, Hashable, Sendable {
    case builtIn(SidebarLayoutSection)
    case tags
    case custom(UUID)

    var storageKey: String {
        switch self {
        case .builtIn(let section): "builtin:" + section.rawValue
        case .tags: "tags"
        case .custom(let id): "custom:" + id.uuidString
        }
    }

    var defaultTitle: String {
        switch self {
        case .builtIn(.computer): "This Mac"
        case .builtIn(.places): "Places"
        case .builtIn(.pinnedFolders): "Pinned Folders"
        case .builtIn(.pinnedConnections): "Pinned Connections"
        case .builtIn(.servers): "Network"
        case .builtIn(.locations): "Locations"
        case .builtIn(.rememberedFolders): "Remembered Folders"
        case .tags: "Tags"
        case .custom: "Category"
        }
    }
}

enum SidebarCustomIcon: Codable, Equatable, Hashable, Sendable {
    case sfSymbol(String)
    case emoji(String)
    case imageFile(String)
}

@MainActor
final class SidebarCustomIconStore {
    static let shared = SidebarCustomIconStore()
    private static let maxStoredImages = 128
    private var imageCache: [String: NSImage] = [:]

    private var directoryURL: URL? {
        AppStorageLocations.stateDirectory?.appendingPathComponent("sidebar-icons", isDirectory: true)
    }

    func importImage(from sourceURL: URL) -> String? {
        guard let dir = directoryURL, let sourceImage = NSImage(contentsOf: sourceURL) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           existing.count >= Self.maxStoredImages {
            return nil
        }
        // Normalize to 64x64 Retina PNG (32pt @ 2x) for crisp, bounded sidebar icons.
        let pixelSize = 64
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: 32, height: 32)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        let targetRect = NSRect(x: 0, y: 0, width: 32, height: 32)
        let srcSize = sourceImage.size
        if srcSize.width > 0 && srcSize.height > 0 {
            let scale = min(targetRect.width / srcSize.width, targetRect.height / srcSize.height)
            let drawSize = NSSize(width: srcSize.width * scale, height: srcSize.height * scale)
            let drawRect = NSRect(
                x: (targetRect.width - drawSize.width) / 2,
                y: (targetRect.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            sourceImage.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }
        let filename = UUID().uuidString + ".png"
        let dest = dir.appendingPathComponent(filename)
        do {
            try pngData.write(to: dest, options: .atomic)
            if let img = NSImage(data: pngData) {
                img.size = NSSize(width: 16, height: 16)
                img.isTemplate = false
                imageCache[filename] = img
            }
            return filename
        } catch {
            return nil
        }
    }

    func nsImage(for icon: SidebarCustomIcon, accessibilityDescription: String = "") -> NSImage? {
        switch icon {
        case .sfSymbol(let name):
            let img = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
            img?.isTemplate = true
            return img
        case .emoji(let raw):
            let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4))
            guard !trimmed.isEmpty else { return nil }
            let cacheKey = "emoji:" + trimmed
            if let cached = imageCache[cacheKey] { return cached }
            let size = NSSize(width: 18, height: 18)
            let img = NSImage(size: size, flipped: false) { rect in
                let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13.5)]
                let str = NSAttributedString(string: trimmed, attributes: attrs)
                let strSize = str.size()
                let origin = NSPoint(
                    x: (rect.width - strSize.width) / 2,
                    y: (rect.height - strSize.height) / 2
                )
                str.draw(at: origin)
                return true
            }
            img.isTemplate = false
            imageCache[cacheKey] = img
            return img
        case .imageFile(let filename):
            let clean = (filename as NSString).lastPathComponent
            if let cached = imageCache[clean] { return cached }
            guard let dir = directoryURL else { return nil }
            let url = dir.appendingPathComponent(clean)
            guard let img = NSImage(contentsOf: url) else { return nil }
            img.size = NSSize(width: 16, height: 16)
            img.isTemplate = false
            imageCache[clean] = img
            return img
        }
    }

    func pruneUnreferenced(keeping filenames: Set<String>) {
        guard let dir = directoryURL,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where !filenames.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
            imageCache.removeValue(forKey: file.lastPathComponent)
        }
    }

    static let curatedEmojis: [String] = [
        "📁", "📂", "⭐", "🔥", "⚡", "🚀", "💼", "🏠", "💻", "🖥️",
        "☁️", "🌐", "🔒", "🔑", "🎨", "🎵", "🎬", "📷", "📚", "📝",
        "🧪", "🛠️", "📦", "🎯", "💎", "🌿", "🧭", "📌", "🗂️", "🧩",
        "🧠", "🎮", "📱", "💾", "🗄️", "🌈"
    ]

    static let expandedSymbols: [String] = [
        "folder", "folder.fill", "folder.badge.person.crop", "folder.badge.gearshape", "folder.badge.plus",
        "star", "star.fill", "heart", "heart.fill", "bookmark", "bookmark.fill", "pin", "pin.fill", "flag", "flag.fill",
        "house", "house.fill", "building.2", "briefcase", "briefcase.fill", "bag", "cart", "creditcard",
        "desktopcomputer", "laptopcomputer", "macstudio", "display", "iphone", "ipad", "applewatch", "airpodspro",
        "externaldrive", "externaldrive.fill", "internaldrive", "opticaldiscdrive", "memorychip", "cpu", "server.rack",
        "network", "globe", "cloud", "cloud.fill", "icloud", "wifi", "antenna.radiowaves.left.and.right", "link",
        "doc", "doc.fill", "doc.text", "doc.richtext", "doc.zipper", "book", "books.vertical", "magazine", "newspaper",
        "note.text", "list.bullet.rectangle", "checklist", "calendar", "clock", "timer", "tray", "tray.full",
        "archivebox", "shippingbox", "cube", "square.stack.3d.up", "square.grid.2x2", "rectangle.stack",
        "terminal", "chevron.left.forwardslash.chevron.right", "hammer", "wrench.and.screwdriver", "gearshape", "slider.horizontal.3",
        "paintbrush", "paintpalette", "pencil", "highlighter", "scissors", "wand.and.stars", "sparkles", "camera", "photo",
        "film", "video", "music.note", "headphones", "mic", "gamecontroller", "tv", "play.rectangle",
        "lock", "lock.shield", "key", "checkmark.shield", "eye", "bell", "envelope", "paperplane", "bubble.left.and.bubble.right",
        "person", "person.2", "person.3", "graduationcap", "lightbulb", "bolt", "flame", "leaf", "drop", "sun.max", "moon.stars",
        "tag", "tag.fill", "arrow.down.circle", "arrow.up.circle", "trash", "magnifyingglass", "compass.drawing", "map"
    ]
}

struct SidebarCustomCategory: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var title: String
    var symbolName: String?
    var customIcon: SidebarCustomIcon?
    var color: SidebarRGBAColor?
    var isHidden: Bool
    var isCollapsed: Bool

    var effectiveIcon: SidebarCustomIcon? {
        if let customIcon { return customIcon }
        if let symbolName, !symbolName.isEmpty { return .sfSymbol(symbolName) }
        return nil
    }

    init(id: UUID = UUID(), title: String, symbolName: String? = "folder", customIcon: SidebarCustomIcon? = nil,
         color: SidebarRGBAColor? = nil, isHidden: Bool = false, isCollapsed: Bool = false) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.customIcon = customIcon
        self.color = color
        self.isHidden = isHidden
        self.isCollapsed = isCollapsed
    }
}

struct SidebarSectionStyleOverride: Codable, Equatable, Sendable {
    var customTitle: String?
    var symbolName: String?
    var customIcon: SidebarCustomIcon?
    var color: SidebarRGBAColor?
    var showWhenEmpty: Bool?

    var effectiveIcon: SidebarCustomIcon? {
        if let customIcon { return customIcon }
        if let symbolName, !symbolName.isEmpty { return .sfSymbol(symbolName) }
        return nil
    }

    var isEmpty: Bool {
        (customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (symbolName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && customIcon == nil && color == nil && showWhenEmpty == nil
    }
}

struct SidebarItemStyleOverride: Codable, Equatable, Sendable {
    var customTitle: String?
    var symbolName: String?
    var customIcon: SidebarCustomIcon?
    var color: SidebarRGBAColor?

    var effectiveIcon: SidebarCustomIcon? {
        if let customIcon { return customIcon }
        if let symbolName, !symbolName.isEmpty { return .sfSymbol(symbolName) }
        return nil
    }

    var isEmpty: Bool {
        (customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (symbolName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && customIcon == nil && color == nil
    }
}

struct SidebarCustomItem: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var section: SidebarSectionSlot
    var title: String
    var symbolName: String?
    var customIcon: SidebarCustomIcon?
    var color: SidebarRGBAColor?
    var isHidden: Bool
    var sourceItemKey: String?
    var folderPath: String?

    var effectiveIcon: SidebarCustomIcon? {
        if let customIcon { return customIcon }
        if let symbolName, !symbolName.isEmpty { return .sfSymbol(symbolName) }
        return nil
    }

    init(id: UUID = UUID(), section: SidebarSectionSlot, title: String, symbolName: String? = nil,
         customIcon: SidebarCustomIcon? = nil, color: SidebarRGBAColor? = nil, isHidden: Bool = false,
         sourceItemKey: String? = nil, folderPath: String? = nil) {
        self.id = id
        self.section = section
        self.title = title
        self.symbolName = symbolName
        self.customIcon = customIcon
        self.color = color
        self.isHidden = isHidden
        self.sourceItemKey = sourceItemKey
        self.folderPath = folderPath
    }
}

struct SidebarCustomizationPreferences: Codable, Equatable, Sendable {
    var schema: Int = 1
    var backgroundStyle: SidebarBackgroundStyle = .glass
    var tintColor: SidebarRGBAColor = SidebarRGBAColor(red: 0.16, green: 0.52, blue: 0.96)
    var tintOpacity: Double = 0.14
    var selectionStyle: SidebarSelectionStyle = .adaptive
    var iconStyle: SidebarIconStyle = .monochrome
    var unifiedSectionOrder: [SidebarSectionSlot]?
    var hiddenSections: Set<SidebarSectionSlot> = []
    var sectionOverrides: [SidebarSectionSlot: SidebarSectionStyleOverride] = [:]
    var customCategories: [SidebarCustomCategory] = []
    var hiddenItems: Set<String> = []
    var itemOverrides: [String: SidebarItemStyleOverride] = [:]
    var relocatedItems: [String: SidebarSectionSlot] = [:]
    var customItems: [SidebarCustomItem] = []

    var isDefault: Bool { self == SidebarCustomizationPreferences() }

    var showNetworkWhenEmpty: Bool {
        get { sectionOverrides[.builtIn(.servers)]?.showWhenEmpty == true }
        set {
            var override = sectionOverrides[.builtIn(.servers)] ?? SidebarSectionStyleOverride()
            override.showWhenEmpty = newValue ? true : nil
            sectionOverrides[.builtIn(.servers)] = override.isEmpty ? nil : override
        }
    }

    func displayTitle(for slot: SidebarSectionSlot, fallback: String) -> String {
        if case .custom(let id) = slot, let category = customCategories.first(where: { $0.id == id }) {
            let trimmed = category.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? fallback : trimmed
        }
        if let custom = sectionOverrides[slot]?.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return fallback
    }

    func displayTitle(forItemKey key: String, fallback: String) -> String {
        if let custom = itemOverrides[key]?.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return fallback
    }

    func isSectionHidden(_ slot: SidebarSectionSlot) -> Bool {
        if case .custom(let id) = slot, let category = customCategories.first(where: { $0.id == id }) {
            return category.isHidden
        }
        return hiddenSections.contains(slot)
    }

    mutating func setSectionHidden(_ hidden: Bool, for slot: SidebarSectionSlot) {
        if case .custom(let id) = slot, let idx = customCategories.firstIndex(where: { $0.id == id }) {
            customCategories[idx].isHidden = hidden
            return
        }
        if hidden { hiddenSections.insert(slot) }
        else { hiddenSections.remove(slot) }
    }

    static func semanticColor(for iconName: String) -> NSColor {
        switch iconName {
        case "house", "house.fill": return .systemBlue
        case "menubar.dock.rectangle", "desktopcomputer": return .systemIndigo
        case "doc", "doc.text": return .systemTeal
        case "arrow.down.circle": return .systemGreen
        case "trash", "trash.fill": return .systemRed
        case "internaldrive", "externaldrive": return .systemBlue
        case "network", "server.rack": return .systemPurple
        case "cloud", "cloud.fill", "tray.full": return .systemCyan
        case "pin", "pin.fill": return .systemOrange
        case "star", "star.fill": return .systemYellow
        default: return .systemBlue
        }
    }

    static let curatedSymbols: [(category: String, symbols: [String])] = [
        ("Folders & Places", [
            "folder", "folder.fill", "folder.badge.person.crop", "folder.badge.gearshape",
            "house", "house.fill", "desktopcomputer", "menubar.dock.rectangle",
            "doc", "doc.text", "arrow.down.circle", "tray.full", "archivebox",
            "trash", "bookmark", "star", "heart", "pin", "tag", "flag"
        ]),
        ("Drives & Network", [
            "internaldrive", "externaldrive", "opticaldisc", "memorychip",
            "server.rack", "network", "globe", "cloud", "icloud", "wifi",
            "antenna.radiowaves.left.and.right", "link", "paperplane"
        ]),
        ("Work & Media", [
            "briefcase", "hammer", "wrench.and.screwdriver", "terminal", "chevron.left.forwardslash.chevron.right",
            "cpu", "photo", "music.note", "film", "book", "books.vertical",
            "graduationcap", "paintpalette", "camera", "gamecontroller", "sparkles"
        ]),
        ("Symbols & Badges", [
            "bolt", "flame", "leaf", "sun.max", "moon", "lock", "key",
            "shield", "checkmark.seal", "clock", "calendar", "bell",
            "magnifyingglass", "square.grid.2x2", "list.bullet", "shippingbox"
        ])
    ]
}
