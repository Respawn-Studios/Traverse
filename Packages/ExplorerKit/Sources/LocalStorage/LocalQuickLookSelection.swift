import Darwin
import ExplorerCore
import Foundation

/// System Quick Look reopens its URLs outside the browsing worker's I/O policy.
/// Use the existing bounded inline reader for provider files.
public struct LocalQuickLookSelection: Sendable {
    public static let maximumItems = 256
    public private(set) var panelURLs: [URL] = []
    public private(set) var inlineURLs: [URL] = []
    public private(set) var changedItemCount = 0

    static func observe(_ entries: [FileEntry], check: () throws -> Void) throws -> Self {
        var selection = Self()
        for entry in entries.prefix(maximumItems) {
            try check()
            switch try disposition(of: entry, check: check) {
            case .panel: selection.panelURLs.append(entry.url)
            case .inline: selection.inlineURLs.append(entry.url)
            case .changed: selection.changedItemCount += 1
            case .unavailable: break
            }
        }
        return selection
    }

    private enum Disposition { case panel, inline, changed, unavailable }

    private static func disposition(of entry: FileEntry, check: () throws -> Void) throws -> Disposition {
        let url = entry.url
        guard InlineFilePreview.isLocalURL(url), entry.kind != .symbolicLink else { return .unavailable }
        if entry.isDataless { return .inline }
        var path = URL(fileURLWithPath: "/", isDirectory: true)
        var info = stat()
        for component in url.pathComponents.dropFirst() {
            try check()
            path.appendPathComponent(component)
            let result = path.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &info) } ?? -1 }
            guard result == 0 else { return errno == EDEADLK ? .inline : .unavailable }
            guard info.st_mode & S_IFMT != S_IFLNK else { return .unavailable }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return .inline }
        }
        if entry.kind == .file, !entry.matchesListedFile(info) { return .changed }
        if InlineFilePreview.isProviderPath(url) { return .inline }
        let freshURL = URL(fileURLWithPath: url.path)
        guard let values = try? freshURL.resourceValues(forKeys: [.isUbiquitousItemKey, .isAliasFileKey]),
              values.isAliasFile == false else { return .unavailable }
        if values.isUbiquitousItem == true { return .inline }
        if entry.kind == .file {
            try check()
            var current = stat()
            guard lstat(url.path, &current) == 0, info.st_flags == current.st_flags,
                  ListedEntryIdentity(info) == ListedEntryIdentity(current),
                  entry.matchesListedFile(current) else { return .changed }
        }
        return .panel
    }
}
