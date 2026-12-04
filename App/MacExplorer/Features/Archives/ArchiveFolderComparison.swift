import AppKit
import ArchiveStorage
import ExplorerCore
import FileOperations
import LocalStorage

struct ArchiveFolderListing: Sendable {
    struct Entry: Sendable {
        let name: String
        let kind: String
        let bytes: UInt64?

        init(_ item: ZIPArchiveItem) {
            name = item.name
            kind = switch item.kind {
            case .file: "File"
            case .directory: "Folder"
            case .symbolicLink: "Symbolic link"
            case .special: "Special"
            }
            bytes = item.kind == .file ? item.logicalBytes : nil
        }

        init(_ item: TARArchiveItem) {
            name = item.name
            kind = switch item.kind {
            case .file: "File"
            case .directory: "Folder"
            case .symbolicLink: "Symbolic link"
            case .hardLink: "Hard link"
            case .special: "Special"
            }
            bytes = item.kind == .file ? item.logicalBytes : nil
        }
    }

    let location: ArchiveLocation
    let read: @Sendable () async throws -> TextDocumentValue
    let sourceIsCurrent: @Sendable () async -> Bool

    private static let maximumEntries = 1_024

    static func document(page: @Sendable (Int) async throws -> (items: [Entry], total: Int)) async throws -> TextDocumentValue {
        var entries: [Entry] = []
        var expectedTotal: Int?
        repeat {
            try Task.checkCancellation()
            let (items, total) = try await page(entries.count)
            guard total <= maximumEntries else {
                throw EditorComparisonLoadFailure.unavailable("Archive listing comparison supports up to \(maximumEntries.formatted()) items per folder.")
            }
            guard (expectedTotal ?? total) == total, entries.count + items.count <= total,
                  !items.isEmpty || entries.count == total else {
                throw EditorComparisonLoadFailure.unavailable("The listing changed. Open the archive folder again.")
            }
            expectedTotal = total
            entries.append(contentsOf: items)
        } while entries.count < (expectedTotal ?? 0)

        entries.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        var text = Data()
        for item in entries {
            try Task.checkCancellation()
            let size = item.bytes.map { "\t\($0) bytes" } ?? ""
            text.append(contentsOf: "\(displayName(item.name))\t\(item.kind)\(size)\n".utf8)
            guard text.count <= TextDocumentValue.maximumBytes else {
                throw EditorComparisonLoadFailure.unavailable("This archive folder has too much listing text to compare.")
            }
        }
        return try TextDocumentValue.original(text)
    }

    static func displayName(_ name: String) -> String {
        // These scalars cannot be represented as literal name text in the
        // native line diff. Archive names already disallow a raw backslash.
        name.replacingOccurrences(of: "\u{0085}", with: "\\u{0085}")
            .replacingOccurrences(of: "\u{2028}", with: "\\u{2028}")
            .replacingOccurrences(of: "\u{2029}", with: "\\u{2029}")
            .replacingOccurrences(of: "\u{FEFF}", with: "\\u{FEFF}")
    }

    @MainActor static func show(_ left: Self, _ right: Self, from browser: BrowserViewController,
                                peerAccess: FolderAccessController, relativeTo parent: NSWindow) {
        guard let workspace = browser.workspace, !workspace.isClosing else { return }
        let sharesName = left.location.source.lastPathComponent == right.location.source.lastPathComponent
        func label(_ location: ArchiveLocation) -> String {
            let name = sharesName && left.location.source != right.location.source
                ? location.source.path : location.source.lastPathComponent
            return ([name] + location.folderPath).joined(separator: " / ")
        }
        let labels = EditorComparisonWindow.Labels(title: "Compare Archive Listings", source: "Names, kinds and recorded file sizes",
            left: label(left.location), right: label(right.location),
            detail: "Only items directly inside these folders are listed. Matching rows do not verify file contents.", refresh: "Refresh")
        workspace.presentTextComparison(relativeTo: parent, settings: browser.settings, labels: labels) { [access = browser.folderAccess] in
            let lifetime = try await access.retainComparisonAccess(for: [left.location.source], alongside: (peerAccess, right.location.source))
            defer { withExtendedLifetime(lifetime) {} }
            let first = try await left.read()
            let second = try await right.read()
            guard await left.sourceIsCurrent(), await right.sourceIsCurrent() else {
                try Task.checkCancellation()
                throw EditorComparisonLoadFailure.unavailable("An archive changed. Open its folder again to compare the current listing.")
            }
            return .init(documents: .init(left: first, right: second), leftLanguage: .plain, rightLanguage: .plain)
        }
    }
}
