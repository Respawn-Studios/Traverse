import AppKit
import Combine
import ExplorerCore
import Foundation

/// Persists Traverse's custom Finder tags and resolves tag colors consistently
/// across the Sidebar, context menu, Properties, file lists, and hover cards.
@MainActor
final class FinderTagCatalogStore: ObservableObject {
    static let shared = FinderTagCatalogStore()
    static let tagsDidMutateNotification = Notification.Name("TraverseFinderTagsDidMutate")

    @Published private(set) var customTags: [FinderTagItem] = []
    @Published private(set) var observedTags: [FinderTagItem] = []

    var allTags: [FinderTagItem] {
        var result: [FinderTagItem] = []
        var seen = Set<String>()
        for tag in FinderTagItem.standardTags {
            let key = tag.name.lowercased()
            if seen.insert(key).inserted { result.append(tag) }
        }
        for tag in customTags {
            let key = tag.name.lowercased()
            if seen.insert(key).inserted { result.append(tag) }
        }
        for tag in observedTags {
            let key = tag.name.lowercased()
            if seen.insert(key).inserted { result.append(tag) }
        }
        return result
    }

    var sidebarTags: [FinderTagItem] {
        var result = FinderTagItem.standardTags
        var seen = Set(result.map { $0.name.lowercased() })
        for tag in customTags {
            let key = tag.name.lowercased()
            if seen.insert(key).inserted { result.append(tag) }
        }
        return result
    }

    private let fileURL: URL?

    init(stateDirectory: URL? = AppStorageLocations.stateDirectory) {
        self.fileURL = stateDirectory?.appendingPathComponent("finder-tags.json")
        load()
    }

    func isStandardTag(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return FinderTagItem.standardTags.contains { $0.name.lowercased() == lowered }
    }

    func isCustomTag(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return customTags.contains { $0.name.lowercased() == lowered }
    }

    @discardableResult
    func addCustomTag(name: String, colorIndex: Int) -> FinderTagItem? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128, !trimmed.contains("/"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
            return nil
        }
        let clampedColor = (0...7).contains(colorIndex) ? colorIndex : 0
        let item = FinderTagItem(name: trimmed, colorIndex: clampedColor)
        let key = trimmed.lowercased()
        if let idx = customTags.firstIndex(where: { $0.name.lowercased() == key }) {
            customTags[idx] = item
        } else if !isStandardTag(trimmed) {
            if customTags.count >= 128 { return nil }
            customTags.append(item)
        }
        save()
        return item
    }

    func removeCustomTag(named name: String) {
        let key = name.lowercased()
        guard !isStandardTag(name) else { return }
        let before = customTags.count
        customTags.removeAll { $0.name.lowercased() == key }
        if customTags.count != before { save() }
    }

    func observeEntries(_ entries: [FileEntry]) {
        var added = false
        var seen = Set(allTags.map { $0.name.lowercased() })
        for entry in entries {
            for item in entry.finderTagItems {
                let key = item.name.lowercased()
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                if observedTags.count < 128 {
                    observedTags.append(item)
                    added = true
                }
            }
        }
        if added { objectWillChange.send() }
    }

    func colorIndex(forTagNamed name: String) -> Int {
        let key = name.lowercased()
        if let custom = customTags.first(where: { $0.name.lowercased() == key }) {
            return custom.colorIndex
        }
        if let observed = observedTags.first(where: { $0.name.lowercased() == key }) {
            return observed.colorIndex
        }
        return FinderTagItem.standardColorIndex(forName: name)
    }

    func color(for item: FinderTagItem) -> NSColor {
        if item.colorIndex > 0 {
            return Self.nsColor(forColorIndex: item.colorIndex)
        }
        return color(forTagNamed: item.name)
    }

    func color(forTagNamed name: String) -> NSColor {
        let index = colorIndex(forTagNamed: name)
        if index > 0 {
            return Self.nsColor(forColorIndex: index)
        }
        return .systemGray
    }

    static func nsColor(forColorIndex index: Int) -> NSColor {
        switch index {
        case 1: return .systemGray
        case 2: return .systemGreen
        case 3: return .systemPurple
        case 4: return .systemBlue
        case 5: return .systemYellow
        case 6: return .systemRed
        case 7: return .systemOrange
        default: return .secondaryLabelColor
        }
    }

    static let colorChoices: [(index: Int, name: String, color: NSColor)] = [
        (6, "Red", .systemRed),
        (7, "Orange", .systemOrange),
        (5, "Yellow", .systemYellow),
        (2, "Green", .systemGreen),
        (4, "Blue", .systemBlue),
        (3, "Purple", .systemPurple),
        (1, "Gray", .systemGray),
        (0, "None", .secondaryLabelColor),
    ]

    private func load() {
        var loaded: [FinderTagItem] = []
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([FinderTagItem].self, from: data) {
            loaded = Array(decoded.prefix(128))
        }
        // Read-only import of Finder's favorite tags when available.
        if let finderDefaults = UserDefaults(suiteName: "com.apple.finder"),
           let favs = finderDefaults.array(forKey: "FavoriteTagNames") as? [String] {
            var seen = Set(FinderTagItem.standardTags.map { $0.name.lowercased() } + loaded.map { $0.name.lowercased() })
            for raw in favs {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
                if loaded.count < 128 {
                    loaded.append(FinderTagItem(name: trimmed, colorIndex: FinderTagItem.standardColorIndex(forName: trimmed)))
                }
            }
        }
        customTags = loaded
    }

    private func save() {
        guard let fileURL else { return }
        guard let data = try? JSONEncoder().encode(customTags) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
