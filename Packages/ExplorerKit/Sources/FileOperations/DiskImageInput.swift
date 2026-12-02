import Darwin
import ExplorerCore
import Foundation

/// The selected sources are used only to author a new, detached image.
/// A borrowed resident descriptor supplies both the data and its source witness.
internal struct DiskImageInput: Sendable {
    static let maximumFiles = 8
    static let maximumTotalBytes = 16 << 20

    let source: ResidentLocalFileSource
    let data: Data
    let protection: CopySecurity

    var name: String { source.url.lastPathComponent }

    static func select(_ rows: [FileEntry], from expected: FileOperationSelection,
                       in target: LocalFilePublicationDirectory) throws -> FileOperationSelection? {
        guard expected.urls == [target.url] + rows.map(\.url), expected.identities.count == expected.urls.count,
              let identity = expected.identities.first, identity.isDirectory, target.identity.sameObject(as: identity) else {
            throw FileOperationFailure.destinationChanged
        }
        guard !rows.isEmpty else { return nil }
        return .init(urls: Array(expected.urls.dropFirst()), identities: Array(expected.identities.dropFirst()))
    }

    static func read(_ rows: [FileEntry], expecting selection: FileOperationSelection?, in target: LocalFilePublicationDirectory,
                     excluding cloudRoots: [URL], check: () throws -> Void) throws -> [Self] {
        guard let selection else { return [] }
        let parent = try target.validate()
        var remaining = maximumTotalBytes
        return try rows.map { row in
            let file = try read(row, expecting: selection, parent: parent, excluding: cloudRoots, budget: remaining, check: check)
            remaining -= file.data.count
            return file
        }
    }

    static func read(_ row: FileEntry, expecting selection: FileOperationSelection, parent: DirectoryAnchor,
                     excluding cloudRoots: [URL], budget: Int, check: () throws -> Void) throws -> Self {
        guard row.url.deletingLastPathComponent() == parent.url else { throw FileOperationFailure.invalidRequest }
        let source = try ResidentLocalFileSource.observe(row.url, maximumBytes: budget, excluding: cloudRoots,
            matching: selection, listedRow: row, matchingParent: parent.identity, check: check)
        return try source.withRegularFile(check: check) { descriptor in
            let protection = try ResidentLocalFileSource.plainDataProtection(descriptor)
            let data = try boundedRegularFileBytes(descriptor, maximumBytes: source.byteCount, checkCancellation: check)
            guard try ResidentLocalFileSource.plainDataProtection(descriptor) == protection else {
                throw FileOperationFailure.sourceChanged
            }
            return Self(source: source, data: data, protection: protection)
        }
    }

    func validate(check: () throws -> Void) throws {
        try source.validate(check: check) { descriptor in
            guard try ResidentLocalFileSource.plainDataProtection(descriptor) == protection else {
                throw FileOperationFailure.sourceChanged
            }
        }
    }

    static func validateNames(_ names: [String], allowsSupplementaryScalars: Bool) throws {
        var seen = Set<String>()
        for name in names {
            try validateName(name)
            let key = collisionKey(name)
            let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first?.uppercased() ?? ""
            let reserved = ["AUX", "CON", "CLOCK$", "CONIN$", "CONOUT$", "NUL", "PRN"].contains(stem)
                || ((stem.hasPrefix("LPT") || stem.hasPrefix("COM")) && stem.count == 4
                    && stem.last.map { "0123456789¹²³".contains($0) } == true)
            guard name.utf16.count <= 255, !name.hasSuffix("."), !name.hasPrefix("._"),
                  name.trimmingCharacters(in: .whitespaces) == name, !reserved,
                  name.unicodeScalars.allSatisfy({ scalar in
                    (allowsSupplementaryScalars || scalar.value <= 0xFFFF) && (scalar.value & 0xFFFF) < 0xFFFE && !(0xFDD0...0xFDEF).contains(scalar.value)
                        && !CharacterSet.controlCharacters.contains(scalar) && scalar.properties.generalCategory != .format
                        && !#""*/:<>?\|¥"#.unicodeScalars.contains(scalar)
                  }) else { throw FileOperationFailure.invalidRequest }
            guard seen.insert(key).inserted else { throw FileOperationFailure.conflict }
        }
    }

    static func collisionKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}
