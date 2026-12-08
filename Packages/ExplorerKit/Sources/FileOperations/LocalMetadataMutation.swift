import Darwin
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
        guard url.isFileURL else { return [] }
        var copy = url.standardizedFileURL
        copy.removeAllCachedResourceValues()
        let values = try? copy.resourceValues(forKeys: [.tagNamesKey])
        return values?.tagNames ?? []
    }

    public static func setFinderTags(_ tags: [String], at url: URL) throws {
        guard url.isFileURL else { throw Failure.invalidURL }
        let cleaned = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var unique: [String] = []
        var seen = Set<String>()
        for tag in cleaned where seen.insert(tag).inserted {
            unique.append(tag)
        }
        try (url.standardizedFileURL as NSURL).setResourceValue(unique, forKey: .tagNamesKey)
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
