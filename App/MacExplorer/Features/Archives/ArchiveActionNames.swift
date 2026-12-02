import Foundation
import ExplorerCore

enum ArchiveActionNames {
    static let quickMemberExtraction = "Extract Beside Archive"
    static let selectedZIPContentCheck = "Check Selected ZIP Contents"
    static let tarContentCheck = "Check TAR Contents"
    static let editTextInXZCopy = "Edit Text in TAR.xz Copy…"
    static let removeFromXZCopy = "Remove from TAR.xz Copy…"
    static let addFileToXZCopy = "Add File to TAR.xz Copy…"
    static let tarContentCheckHelp = "Read the archive without extracting it. Compressed TAR also checks the stream. TAR has no per-file checksums."

    static func formatName(for source: URL) -> String {
        let kind = ArchiveFilename(source.lastPathComponent)?.kind
        if kind == .tarBzip2 { return "TAR.bz2" }
        if kind == .tarGzip { return "TAR.gz" }
        if kind == .tarXZ { return "TAR.xz" }
        return source.pathExtension.uppercased()
    }

    static func editedCopyName(_ source: URL) -> String {
        let leaf = source.lastPathComponent
        let suffix = ArchiveFilename(leaf).map { String(leaf.suffix($0.matchedExtension.count + 1)) }
            ?? "." + source.pathExtension
        let stem = String(leaf.dropLast(suffix.count))
        return stem + "-edited" + suffix
    }

    static func extractionFolder(for source: URL) -> String {
        let leaf = source.lastPathComponent
        let stem = ArchiveFilename.removingExtension(from: leaf) ?? source.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? "Archive" : stem
    }

    static func extractionTitle(for source: URL?) -> String {
        guard let source else { return "Extract to New Folder" }
        let name = extractionFolder(for: source)
        let label = name.count > 48 ? String(name.prefix(45)) + "…" : name
        return "Extract to “\(label)”"
    }

    static func isTAR(_ source: URL) -> Bool {
        guard let kind = ArchiveFilename(source.lastPathComponent)?.kind else { return false }
        return [.tar, .tarGzip, .tarBzip2, .tarXZ].contains(kind)
    }
}
