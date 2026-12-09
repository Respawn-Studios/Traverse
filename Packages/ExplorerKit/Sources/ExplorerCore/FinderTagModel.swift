import Darwin
import Foundation

/// Native macOS Finder tag entry preserving both the tag name and its
/// `_kMDItemUserTags` color index (`0=None, 1=Gray, 2=Green, 3=Purple,
/// 4=Blue, 5=Yellow, 6=Red, 7=Orange`).
public struct FinderTagItem: Codable, Hashable, Sendable {
    public static let userTagsXAttr = "com.apple.metadata:_kMDItemUserTags"

    public let name: String
    public let colorIndex: Int

    public init(name: String, colorIndex: Int? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed
        let resolved = colorIndex ?? Self.standardColorIndex(forName: trimmed)
        self.colorIndex = (0...7).contains(resolved) ? resolved : 0
    }

    /// Parses one raw entry from `com.apple.metadata:_kMDItemUserTags` (e.g. `"Work\n4"` or `"Red"`).
    public static func parseXattrEntry(_ raw: String) -> FinderTagItem? {
        let parts = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard let rawName = parts.first else { return nil }
        let name = String(rawName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if parts.count == 2, let parsed = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)), (0...7).contains(parsed) {
            return FinderTagItem(name: name, colorIndex: parsed)
        }
        return FinderTagItem(name: name, colorIndex: standardColorIndex(forName: name))
    }

    public var xattrEntry: String {
        "\(name)\n\(colorIndex)"
    }

    public static func standardColorIndex(forName name: String) -> Int {
        switch name.lowercased() {
        case "gray", "grey": 1
        case "green": 2
        case "purple": 3
        case "blue": 4
        case "yellow": 5
        case "red": 6
        case "orange": 7
        default: 0
        }
    }

    public static let standardTags: [FinderTagItem] = [
        FinderTagItem(name: "Red", colorIndex: 6),
        FinderTagItem(name: "Orange", colorIndex: 7),
        FinderTagItem(name: "Yellow", colorIndex: 5),
        FinderTagItem(name: "Green", colorIndex: 2),
        FinderTagItem(name: "Blue", colorIndex: 4),
        FinderTagItem(name: "Purple", colorIndex: 3),
        FinderTagItem(name: "Gray", colorIndex: 1),
    ]

    /// Reads native macOS `com.apple.metadata:_kMDItemUserTags` xattr without
    /// following symlinks. Returns `nil` when the attribute is absent or unreadable.
    public static func readFromExtendedAttribute(at url: URL) -> [FinderTagItem]? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        let size = getxattr(path, userTagsXAttr, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size <= 65_536 else { return nil }
        var data = Data(count: size)
        let readCount = data.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return getxattr(path, userTagsXAttr, base, size, 0, XATTR_NOFOLLOW)
        }
        guard readCount > 0 else { return nil }
        let slice = data.prefix(readCount)
        guard let rawList = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil) as? [String] else {
            return nil
        }
        var items: [FinderTagItem] = []
        var seen = Set<String>()
        for raw in rawList {
            guard let parsed = parseXattrEntry(raw) else { continue }
            let key = parsed.name.lowercased()
            if seen.insert(key).inserted {
                items.append(parsed)
            }
        }
        return items
    }
}

public extension String {
    /// Sanitizes control line-break characters (such as macOS's `Icon\r` custom
    /// folder icon file) for single-line UI display labels without altering the
    /// underlying filesystem path or URL.
    var singleLineDisplayName: String {
        guard unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\u{2028}" || $0 == "\u{2029}" }) else {
            return self
        }
        let cleaned = unicodeScalars.filter { $0 != "\r" && $0 != "\n" && $0 != "\u{2028}" && $0 != "\u{2029}" }
        return String(String.UnicodeScalarView(cleaned))
    }
}
