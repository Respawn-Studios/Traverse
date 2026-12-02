import CoreFoundation
import Darwin
import Foundation

/// Conversion of captured bytes only. A caller may display the XML or pass
/// the same value to the checked new-file writer while retaining its source.
package struct BinaryPropertyListText: Sendable {
    package enum Preparation: Sendable {
        case converted(BinaryPropertyListText)
        case unavailable(String)
    }

    package static let maximumBytes = 128 << 10
    let original: Data
    package let document: TextDocumentValue
    package let visibleXML: String
    package let canMakeEditableCopy: Bool

    private init(original: Data, document: TextDocumentValue, visibleXML: String, canMakeEditableCopy: Bool) {
        self.original = original
        self.document = document
        self.visibleXML = visibleXML
        self.canMakeEditableCopy = canMakeEditableCopy
    }

    func readCopy(in directory: DirectoryAnchor, source url: URL, matching file: EntrySnapshot,
                  access: OrdinaryCloudAccess, check: () throws -> Void) throws -> TextDocumentValue {
        guard canMakeEditableCopy else { throw FileOperationFailure.unsupported }
        try access.requireItem(in: directory, name: url.lastPathComponent, matching: file)
        let bytes = try LocalTextComparisonRead.withRegularFile(at: url, within: directory, expecting: file,
            requiresUnquarantinedSource: true, checkCancellation: check) { descriptor in
                try Self.requireSource(descriptor)
                let result = try boundedRegularFileBytes(descriptor, maximumBytes: LocalTextPreviewCopySource.maximumBytes,
                                                          checkCancellation: check)
                try Self.requireSource(descriptor)
                return result
            }
        try access.requireItem(in: directory, name: url.lastPathComponent, matching: file)
        guard bytes == original else { throw FileOperationFailure.sourceChanged }
        return document
    }

    private static func requireSource(_ descriptor: Int32) throws {
        var facts = stat(), volume = statfs()
        guard fstat(descriptor, &facts) == 0, facts.st_uid == geteuid(), facts.st_nlink == 1,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0, fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: volume.f_fstypename, { $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8) }) else {
            throw FileOperationFailure.unsupported
        }
    }

    package static func prepare(_ source: Data, check: () throws -> Void) throws -> Preparation {
        try check()
        guard source.count <= 64 << 10, source.starts(with: "bplist00".utf8),
              let objectCount = binaryPropertyListObjectCount(source) else {
            return .unavailable("This binary property list has an invalid object table.")
        }
        let maximumObjects = 2_048
        guard objectCount <= maximumObjects else {
            return .unavailable("This binary property list has too many objects to preview.")
        }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let propertyList = try? PropertyListSerialization.propertyList(from: source, options: [], format: &format),
              format == .binary else { return .unavailable("macOS could not read this binary property list.") }

        var remaining = maximumBytes - 512, objects = maximumObjects
        func reserve(_ bytes: Int) -> Bool {
            guard bytes <= remaining else { return false }
            remaining -= bytes
            return true
        }
        // A small encoded list can reference the same object many times. Count
        // every occurrence before asking Foundation to expand it into XML.
        func fits(_ value: Any, depth: Int) throws -> Bool {
            try check()
            guard depth < 32, objects > 0, reserve(2 * depth + 64) else { return false }
            objects -= 1
            switch value {
            case let dictionary as NSDictionary:
                guard dictionary.count <= objects else { return false }
                for (key, child) in dictionary {
                    guard let key = key as? String, reserve(depth + 16 + 6 * key.utf8.count),
                          try fits(child, depth: depth + 1) else { return false }
                }
            case let array as NSArray:
                guard array.count <= objects else { return false }
                for child in array {
                    guard try fits(child, depth: depth + 1) else { return false }
                }
            case let string as String: return reserve(6 * string.utf8.count)
            case let data as Data: return reserve(2 * data.count + (depth + 2) * (data.count / 32 + 1))
            case is Date, is NSNumber: break
            default: return false
            }
            return true
        }
        guard try fits(propertyList, depth: 0) else {
            return .unavailable("This binary property list is too complex to display as XML.")
        }
        try check()
        guard let xml = try? PropertyListSerialization.data(fromPropertyList: propertyList, format: .xml, options: 0),
              xml.count <= maximumBytes, let text = String(data: xml, encoding: .utf8) else {
            return .unavailable("This binary property list cannot be displayed as bounded XML.")
        }
        try check()
        guard let root = text.range(of: "<plist ")?.lowerBound else {
            return .unavailable("This binary property list cannot be displayed as bounded XML.")
        }
        let visibleXML = String(text[root...])
        // Keep the standard XML declaration. The external DTD is optional.
        let declaration = #"<?xml version="1.0" encoding="UTF-8"?>"# + "\n"
        let document = try TextDocumentValue.original(Data((declaration + visibleXML).utf8))
        // Some binary values, such as dates with subsecond precision, may
        // render in XML without preserving the exact parsed value.
        let roundTrip = try? PropertyListSerialization.propertyList(from: document.encoded, options: [], format: nil)
        try check()
        let lossless = roundTrip.map { CFEqual(propertyList as AnyObject, $0 as AnyObject) } == true
        return .converted(.init(original: source, document: document, visibleXML: visibleXML, canMakeEditableCopy: lossless))
    }

    /// Bound the declared table before entering the system decoder. Foundation
    /// still interprets and validates the objects; expanded XML has its own limits.
    private static func binaryPropertyListObjectCount(_ source: Data) -> UInt64? {
        let trailerSize = 32
        guard source.count >= 8 + 1 + trailerSize else { return nil }
        let trailer = Array(source.suffix(trailerSize))
        let offsetWidth = UInt64(trailer[6])
        guard (1...8).contains(offsetWidth), (1...8).contains(trailer[7]) else { return nil }
        func read(_ start: Int) -> UInt64 {
            trailer[start..<(start + 8)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        let count = read(8)
        let table = read(24)
        let end = UInt64(source.count - trailerSize)
        guard count > 0, read(16) < count, table >= 9, table < end else { return nil }
        let tableBytes = end - table
        guard tableBytes.isMultiple(of: offsetWidth), count == tableBytes / offsetWidth else { return nil }
        return count
    }
}
