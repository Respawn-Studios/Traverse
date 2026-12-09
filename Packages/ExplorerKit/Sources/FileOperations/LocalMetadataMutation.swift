import Darwin
import ExplorerCore
import Foundation

/// Explicit, bounded local file metadata mutations kept outside UI callbacks.
public enum LocalMetadataMutation {
    public enum Failure: Error, Equatable, Sendable {
        case invalidURL
        case symbolicLinkUnsupported
        case posixFailure(Int32)
        case encodingFailure
    }

    private static let finderCommentXAttr = "com.apple.metadata:kMDItemFinderComment"
    private static let finderInfoXAttr = "com.apple.FinderInfo"

    public static func setPOSIXPermissions(_ mode: UInt16, at url: URL) throws {
        guard url.isFileURL else { throw Failure.invalidURL }
        let path = url.standardizedFileURL.path
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure.posixFailure(errno) }
        guard (info.st_mode & S_IFMT) != S_IFLNK else { throw Failure.symbolicLinkUnsupported }
        let masked = mode_t(mode & 0o7777)
        guard chmod(path, masked) == 0 else { throw Failure.posixFailure(errno) }
    }

    public static func setLocked(_ locked: Bool, at url: URL) throws {
        guard url.isFileURL else { throw Failure.invalidURL }
        var copy = url.standardizedFileURL
        var values = URLResourceValues()
        values.isUserImmutable = locked
        try copy.setResourceValues(values)
    }

    public static func readFinderTags(at url: URL) -> [String] {
        readFinderTagItems(at: url).map(\.name)
    }

    public static func readFinderTagItems(at url: URL) -> [FinderTagItem] {
        guard url.isFileURL else { return [] }
        if let xattrItems = FinderTagItem.readFromExtendedAttribute(at: url) {
            return xattrItems
        }
        var copy = url.standardizedFileURL
        copy.removeAllCachedResourceValues()
        let values = try? copy.resourceValues(forKeys: [.tagNamesKey])
        let names = values?.tagNames ?? []
        return names.map { FinderTagItem(name: $0) }
    }

    public static func setFinderTags(_ tags: [String], at url: URL) throws {
        let existing = Dictionary(
            readFinderTagItems(at: url).map { ($0.name.lowercased(), $0.colorIndex) },
            uniquingKeysWith: { first, _ in first }
        )
        let items = tags.compactMap { raw -> FinderTagItem? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let color = existing[trimmed.lowercased()] ?? FinderTagItem.standardColorIndex(forName: trimmed)
            return FinderTagItem(name: trimmed, colorIndex: color)
        }
        try setFinderTagItems(items, at: url)
    }

    /// Writes native macOS Finder tags (`com.apple.metadata:_kMDItemUserTags`,
    /// `com.apple.FinderInfo` primary label bits, and `NSURLTagNamesKey` sync)
    /// without following symbolic links.
    public static func setFinderTagItems(_ items: [FinderTagItem], at url: URL) throws {
        guard url.isFileURL else { throw Failure.invalidURL }
        let standardized = url.standardizedFileURL
        let path = standardized.path
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure.posixFailure(errno) }
        guard (info.st_mode & S_IFMT) != S_IFLNK else { throw Failure.symbolicLinkUnsupported }

        var unique: [FinderTagItem] = []
        var seen = Set<String>()
        for item in items {
            let trimmed = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            unique.append(FinderTagItem(name: trimmed, colorIndex: item.colorIndex))
        }

        if unique.isEmpty {
            let rmStatus = removexattr(path, FinderTagItem.userTagsXAttr, XATTR_NOFOLLOW)
            if rmStatus != 0 && errno != ENOATTR {
                throw Failure.posixFailure(errno)
            }
            updateFinderInfoLabelColor(0, atPath: path)
            try? (standardized as NSURL).setResourceValue([String](), forKey: .tagNamesKey)
            return
        }

        let xattrStrings = unique.map(\.xattrEntry)
        guard let encoded = try? PropertyListSerialization.data(fromPropertyList: xattrStrings, format: .binary, options: 0) else {
            throw Failure.encodingFailure
        }
        let writeStatus = encoded.withUnsafeBytes { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return setxattr(path, FinderTagItem.userTagsXAttr, base, encoded.count, 0, XATTR_NOFOLLOW)
        }
        guard writeStatus == 0 else { throw Failure.posixFailure(errno) }

        // Keep Finder's legacy 3-bit FinderInfo label in sync with the last colored tag.
        // Note: Do NOT call NSURL.setResourceValue(forKey: .tagNamesKey) after writing
        // _kMDItemUserTags, because Foundation overwrites custom "\n<colorIndex>" suffixes.
        let primaryColor = unique.last(where: { $0.colorIndex > 0 })?.colorIndex ?? 0
        updateFinderInfoLabelColor(primaryColor, atPath: path)
    }

    private static func updateFinderInfoLabelColor(_ colorIndex: Int, atPath path: String) {
        let clamped = UInt8((0...7).contains(colorIndex) ? colorIndex : 0)
        var buffer = [UInt8](repeating: 0, count: 32)
        let existingSize = getxattr(path, finderInfoXAttr, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        if existingSize < 0 {
            // Only create FinderInfo when setting a non-zero color label.
            guard clamped > 0 else { return }
        }
        // Byte 9 bits 1..3 hold the 3-bit Finder label color index (0..7).
        buffer[9] = (buffer[9] & ~0x0E) | ((clamped & 0x07) << 1)
        _ = setxattr(path, finderInfoXAttr, buffer, buffer.count, 0, XATTR_NOFOLLOW)
    }

    public static func readFinderComment(at url: URL) -> String {
        guard url.isFileURL else { return "" }
        let path = url.standardizedFileURL.path
        let size = getxattr(path, finderCommentXAttr, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size <= 65_536 else { return "" }
        var data = Data(count: size)
        let readCount = data.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return getxattr(path, finderCommentXAttr, base, size, 0, XATTR_NOFOLLOW)
        }
        guard readCount > 0 else { return "" }
        let slice = data.prefix(readCount)
        if let string = try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil) as? String {
            return string
        }
        return String(data: slice, encoding: .utf8) ?? ""
    }

    public static func setFinderComment(_ comment: String, at url: URL) throws {
        guard url.isFileURL else { throw Failure.invalidURL }
        let path = url.standardizedFileURL.path
        let trimmed = comment.trimmingCharacters(in: .newlines)
        if trimmed.isEmpty {
            let status = removexattr(path, finderCommentXAttr, XATTR_NOFOLLOW)
            if status != 0 && errno != ENOATTR {
                throw Failure.posixFailure(errno)
            }
            return
        }
        guard let encoded = try? PropertyListSerialization.data(fromPropertyList: trimmed, format: .binary, options: 0) else {
            throw Failure.encodingFailure
        }
        let status = encoded.withUnsafeBytes { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return -1 }
            return setxattr(path, finderCommentXAttr, base, encoded.count, 0, XATTR_NOFOLLOW)
        }
        guard status == 0 else { throw Failure.posixFailure(errno) }
    }
}
