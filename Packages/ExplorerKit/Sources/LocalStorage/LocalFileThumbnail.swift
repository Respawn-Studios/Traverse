import CoreGraphics
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import Darwin
import ExplorerCore
import FileOperations
import Foundation

/// Render a small image from a guarded local snapshot. The original path never
/// reaches a thumbnail extension, and no derivative files are written.
public enum LocalFileThumbnail {
    static let maximumBytes = Int(ArchiveImagePreview.maximumSourceBytes)
    static let maximumSide = 192

    struct PackageLayout {
        let parts: Set<String>
        let mediaType: String?

        var isOffice: Bool { mediaType == nil }
    }

    public static func supports(_ entry: FileEntry) -> Bool {
        guard entry.kind == .file, !entry.isDataless, entry.url.isFileURL, entry.listedIdentity != nil,
              !AutomaticMetadataPolicy.excludes(entry.url), !KnownCloudLocation.contains(entry.url),
              let size = entry.byteCount, size > 0, entry.modifiedAt != nil else { return false }
        if packageLayout(for: entry.name) != nil { return true }
        guard size <= Int64(maximumBytes) else { return false }
        return ArchiveImagePreview.supportsFilename(entry.name)
    }

    static func packageLayout(for filename: String) -> PackageLayout? {
        func openDocument(_ subtype: String) -> PackageLayout {
            .init(parts: ["content.xml", "META-INF/manifest.xml"], mediaType: "application/vnd.oasis.opendocument.\(subtype)")
        }
        let suffix = (filename as NSString).pathExtension.lowercased()
        if let parts = OfficeDocumentPackage.requiredParts(for: suffix) { return .init(parts: parts, mediaType: nil) }
        switch suffix {
        case "odt": return openDocument("text")
        case "ods": return openDocument("spreadsheet")
        case "odp": return openDocument("presentation")
        default: return nil
        }
    }

    static func readPackageImage(_ entry: FileEntry, layout: PackageLayout,
                                 expecting selection: (parent: DirectoryAnchor, identity: EntrySnapshot)? = nil,
                                 maximumSide: Int = LocalFileThumbnail.maximumSide, check: () throws -> Void) throws -> CGImage? {
        try check()
        let root = try selection?.parent ?? DirectoryAnchor(entry.url.deletingLastPathComponent(), resolve: false)
        let source: PinnedLocalFileSource
        if let selection {
            source = try PinnedLocalFileSource(pinnedAt: entry.url, in: root, expecting: selection.identity)
        } else {
            source = try PinnedLocalFileSource(entry.url)
        }
        let stamp = source.observed
        guard stamp.device == root.device, stamp.flags & UInt32(SF_FIRMLINK) == 0 else { throw TextComparisonReadFailure.changed }
        if selection == nil {
            var info = stat()
            guard fstat(source.descriptor, &info) == 0, entry.matchesListedFile(info) else {
                throw TextComparisonReadFailure.changed
            }
        }
        try root.validate()
        let image = try packageImage(source, layout: layout, maximumSide: maximumSide, check: check)
        try source.validate()
        try root.validate()
        try check()
        return image
    }

    /// Read the package directory, a small type or relationship part, and the
    /// embedded raster thumbnail when declared by this package format.
    private static func packageImage(_ source: PinnedLocalFileSource, layout: PackageLayout, maximumSide: Int,
                                     check: () throws -> Void) throws -> CGImage? {
        var present = Set<String>()
        var records: [String: ZIPPayloadRecord] = [:]
        let archiveLimit = 1 << 20, imageLimit: UInt64 = 512 << 10
        let authorityName = layout.isOffice ? OfficeThumbnailRelationship.part : "mimetype"
        func reader(_ offset: UInt64, _ count: Int) throws -> Data {
            try source.read(offset, count, maximum: archiveLimit, check: check)
        }
        let limits = ZIPReadLimits(members: 4_096, nodes: 8_192, centralBytes: archiveLimit,
            nameBytes: archiveLimit, searchBytes: archiveLimit)
        _ = try ZIPMetadataParser.parse(length: UInt64(source.observed.size), limits: limits, capture: { member in
            if layout.parts.contains(member.name), member.kind == .file { present.insert(member.name) }
            let previewCandidate = layout.isOffice ? OfficeThumbnailRelationship.supportsImage(named: member.name)
                : member.name == "Thumbnails/thumbnail.png"
            guard previewCandidate || member.name == authorityName else { return }
            guard records.updateValue(member, forKey: member.name) == nil else { throw ZIPArchiveFailure.malformed }
        }, cancelled: {
            do { try check(); return false } catch { return true }
        }, read: reader)
        guard layout.parts == present, records.count > 1, let authority = records[authorityName],
              authority.kind == .file else { return nil }
        let expected = layout.mediaType.map { Data($0.utf8) }
        func contents(_ extent: ZIPPayloadExtent) throws -> Data {
            let record = extent.record
            var bytes = Data()
            bytes.reserveCapacity(Int(record.logical))
            try ZIPContentDecoder.check(method: record.method, packed: record.packed, logical: record.logical,
                expectedCRC: record.crc, check: check, read: { try reader(extent.payload + $0, $1) }, decoded: { _ in },
                consume: { bytes.append(contentsOf: $0) })
            return bytes
        }
        let previewName: String
        if let expected {
            guard authority.method == 0, authority.logical == UInt64(expected.count), authority.packed == authority.logical else { return nil }
            previewName = "Thumbnails/thumbnail.png"
        } else {
            let relationshipLimit: UInt64 = 64 << 10
            guard authority.logical > 0, authority.logical <= relationshipLimit, authority.packed <= relationshipLimit else { return nil }
            let bounded = ZIPContentLimits(files: 1, nodes: 1, memberBytes: relationshipLimit,
                jobBytes: relationshipLimit, packedBytes: relationshipLimit, expansionRatio: 512)
            let manifest = try ZIPContentVerifier.prepare([authority], limits: bounded, check: check, read: reader)
            guard let extent = manifest.extents.first,
                  let target = try OfficeThumbnailRelationship.target(in: contents(extent)) else { return nil }
            previewName = target
        }
        guard let selected = records[previewName], selected.kind == .file, selected.logical > 0,
              selected.logical <= imageLimit, selected.packed <= imageLimit else { return nil }
        let bounds = ZIPContentLimits(files: 2, nodes: 2, memberBytes: imageLimit,
            jobBytes: imageLimit + authority.logical, packedBytes: imageLimit + authority.packed, expansionRatio: 512)
        let verified = try ZIPContentVerifier.prepare([authority, selected], limits: bounds, check: check, read: reader)
        if let expected {
            guard let type = verified.extents.first(where: { $0.record.name == authorityName }),
                  try contents(type) == expected else { return nil }
        }
        guard let preview = verified.extents.first(where: { $0.record.name == previewName }) else { return nil }
        return try ArchiveImagePreview.decode(contents(preview), filename: previewName, maximumSide: maximumSide, check: check).image
    }

    static func render(_ bytes: Data, filename: String, check: () throws -> Void) throws -> CGImage? {
        try check()
        guard bytes.count <= maximumBytes else { return nil }
        return try ArchiveImagePreview.decode(bytes, filename: filename, maximumSide: maximumSide, check: check).image
    }
}

package enum OfficeDocumentPackage {
    package static let relationshipsPart = "_rels/.rels"

    package static func requiredParts(for suffix: String) -> Set<String>? {
        let main: String
        switch suffix {
        case "docx": main = "word/document.xml"
        case "xlsx": main = "xl/workbook.xml"
        case "pptx": main = "ppt/presentation.xml"
        default: return nil
        }
        return ["[Content_Types].xml", relationshipsPart, main]
    }
}

private final class OfficeThumbnailRelationship: NSObject, XMLParserDelegate {
    static let part = OfficeDocumentPackage.relationshipsPart
    private static let namespace = "http://schemas.openxmlformats.org/package/2006/relationships"
    private static let role = namespace + "/metadata/thumbnail"

    private var depth = 0
    private var validRoot = false
    private var target: String?

    static func supportsImage(named name: String) -> Bool {
        ["png", "jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased())
    }

    static func target(in bytes: Data) throws -> String? {
        guard let text = String(data: bytes, encoding: .utf8), !text.contains("<!DOCTYPE"),
              let parser = LocalXMLParser.makeUTF8Parser(for: text) else { return nil }
        let delegate = Self()
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        try Task.checkCancellation()
        let valid = parser.parse()
        try Task.checkCancellation()
        return valid && delegate.validRoot && delegate.depth == 0 ? delegate.target : nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        depth += 1
        if depth == 1 {
            validRoot = elementName == "Relationships" && namespaceURI == Self.namespace
            if !validRoot { parser.abortParsing() }
            return
        }
        guard depth == 2, elementName == "Relationship", namespaceURI == Self.namespace,
              attributeDict["Type"] == Self.role else { return }
        guard target == nil, attributeDict["TargetMode", default: "Internal"] == "Internal",
              let raw = attributeDict["Target"], let name = Self.archivePath(raw), Self.supportsImage(named: name) else {
            validRoot = false; parser.abortParsing(); return
        }
        target = name
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }

    private static func archivePath(_ raw: String) -> String? {
        guard raw.utf8.count <= 256 else { return nil }
        let path = raw.first == "/" ? raw.dropFirst() : raw[...]
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, components.allSatisfy({ component in
            !component.isEmpty && component != "." && component != ".." && component.utf8.allSatisfy {
                switch $0 { case 45, 46, 48...57, 65...90, 95, 97...122: true; default: false }
            }
        }) else { return nil }
        return String(path)
    }
}
