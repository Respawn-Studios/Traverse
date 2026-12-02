import Foundation

/// One small, read-only optical volume using the two directory hierarchies
/// defined by ECMA-119 and its Joliet annex. Both catalogs share the file data.
internal enum OpticalDiskImage {
    static let blockBytes = 2_048
    private static let firstDataBlock: UInt32 = 25

    private enum Catalog: CaseIterable {
        case primary, joliet

        var descriptorBlock: UInt32 { self == .primary ? 16 : 17 }
        var littlePathTable: UInt32 { self == .primary ? 19 : 21 }
        var root: UInt32 { self == .primary ? 23 : 24 }
        var bigPathTable: UInt32 { littlePathTable + 1 }

        func encode(_ value: String) -> [UInt8] {
            if self == .primary { return Array(value.utf8) }
            return value.utf16.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] }
        }

        func field(_ value: String, length: Int) -> [UInt8] {
            let encoded = encode(value)
            let filler = encode(" ")
            return encoded + (encoded.count..<length).map { filler[$0 % filler.count] }
        }
    }

    private struct Section {
        let name: String
        let block: UInt32
        let bytes: Data

        var nameParts: (stem: String, suffix: String) { OpticalDiskImage.nameParts(name) }
    }

    static func label(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespaces)
        guard (1...16).contains(value.utf8.count),
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else {
            return nil
        }
        return value.uppercased()
    }

    static func validateNames(_ names: [String]) throws {
        try DiskImageInput.validateNames(names, allowsSupplementaryScalars: false)
        // Include the file identifier's version suffix in the 128-byte budget.
        guard names.allSatisfy({ name in
            let identifier = nameParts(name)
            return identifier.stem.utf16.count + identifier.suffix.utf16.count + 3 <= 64 && !name.utf8.contains(0x3b)
        }) else { throw FileOperationFailure.invalidRequest }
    }

    static func capacity(for files: [DiskImageInput]) -> UInt64 {
        UInt64(firstDataBlock + files.reduce(0) { $0 + blocks(for: $1.data.count) }) * UInt64(blockBytes)
    }

    static func extents(label: String, files: [DiskImageInput], check: () throws -> Void) throws -> [(UInt32, Data)] {
        try validateNames(files.map(\.name))
        let timestamp = try Timestamp(.now)
        var next = firstDataBlock
        var sections: [Section] = []
        for file in files.sorted(by: { pathPrecedes($0.name, $1.name) }) {
            try check()
            sections.append(.init(name: file.name, block: next, bytes: file.data))
            next += blocks(for: file.data.count)
        }
        var output: [(UInt32, Data)] = [(18, header(type: 255))]
        for catalog in Catalog.allCases {
            try check()
            let dot = record([0], block: catalog.root, bytes: UInt32(blockBytes), directory: true, time: timestamp.record)
            let dotDot = record([1], block: catalog.root, bytes: UInt32(blockBytes), directory: true, time: timestamp.record)
            output += [
                (catalog.descriptorBlock, descriptor(catalog, label: label, blocks: next, rootRecord: dot, time: timestamp.volume)),
                (catalog.littlePathTable, pathTable(root: catalog.root, bigEndian: false)),
                (catalog.bigPathTable, pathTable(root: catalog.root, bigEndian: true)),
            ]
            var root = dot + dotDot
            for (index, section) in sections.enumerated() {
                let parts = section.nameParts
                let identifier: String
                if catalog == .primary {
                    // Fixed-length unique 8.3 identifiers for readers without Joliet.
                    let suffix = parts.suffix.uppercased().utf8.filter { (65...90).contains($0) || (48...57).contains($0) }
                    identifier = "TRV0000\(index + 1)." + String(decoding: suffix.prefix(3), as: UTF8.self) + ";1"
                } else {
                    identifier = parts.stem + "." + parts.suffix + ";1"
                }
                root.append(record(catalog.encode(identifier), block: section.block, bytes: UInt32(section.bytes.count),
                    directory: false, time: timestamp.record))
            }
            guard root.count <= blockBytes else { throw FileOperationFailure.invalidRequest }
            root.append(Data(count: blockBytes - root.count))
            output.append((catalog.root, root))
        }
        return output + sections.map { ($0.block, $0.bytes) }
    }

    private static func blocks(for bytes: Int) -> UInt32 {
        UInt32(max(1, (bytes + blockBytes - 1) / blockBytes))
    }

    private static func nameParts(_ name: String) -> (stem: String, suffix: String) {
        let encoded = name.utf8
        guard let dot = encoded.lastIndex(of: 0x2e) else { return (name, "") }
        return (String(decoding: encoded[..<dot], as: UTF8.self), String(decoding: encoded[encoded.index(after: dot)...], as: UTF8.self))
    }

    private static func pathPrecedes(_ first: String, _ second: String) -> Bool {
        let lhs = nameParts(first), rhs = nameParts(second)
        if !lhs.stem.utf16.elementsEqual(rhs.stem.utf16) { return lhs.stem.utf16.lexicographicallyPrecedes(rhs.stem.utf16) }
        return lhs.suffix.utf16.lexicographicallyPrecedes(rhs.suffix.utf16)
    }

    private static func header(type: UInt8) -> Data {
        var bytes = Data(count: blockBytes)
        bytes[0] = type
        bytes.replaceSubrange(1..<6, with: "CD001".utf8)
        bytes[6] = 1
        return bytes
    }

    private static func descriptor(_ catalog: Catalog, label: String, blocks: UInt32, rootRecord: Data, time: [UInt8]) -> Data {
        var bytes = header(type: catalog == .primary ? 1 : 2)
        bytes.replaceSubrange(8..<40, with: catalog.field("TRAVERSE", length: 32))
        bytes.replaceSubrange(40..<72, with: catalog.field(label, length: 32))
        bytes.storeOpticalPair(blocks, at: 80)
        if catalog == .joliet { bytes.replaceSubrange(88..<91, with: "%/E".utf8) }
        bytes.storeOpticalPair(UInt16(1), at: 120)
        bytes.storeOpticalPair(UInt16(1), at: 124)
        bytes.storeOpticalPair(UInt16(blockBytes), at: 128)
        bytes.storeOpticalPair(UInt32(10), at: 132)
        bytes.storeOpticalLittle(catalog.littlePathTable, at: 140)
        bytes.writeBigEndian(catalog.bigPathTable, at: 148)
        bytes.replaceSubrange(156..<190, with: rootRecord)
        for offset in [190, 318, 446, 574] {
            bytes.replaceSubrange(offset..<(offset + 128), with: catalog.field(offset == 574 ? "TRAVERSE" : "", length: 128))
        }
        for offset in [702, 739, 776] {
            bytes.replaceSubrange(offset..<(offset + 37), with: catalog.field("", length: 37))
        }
        for offset in [813, 830] { bytes.replaceSubrange(offset..<(offset + 17), with: time) }
        let absentTime = [UInt8](repeating: 48, count: 16) + [0]
        for offset in [847, 864] { bytes.replaceSubrange(offset..<(offset + 17), with: absentTime) }
        bytes[881] = 1
        return bytes
    }

    private static func record(_ identifier: [UInt8], block: UInt32, bytes: UInt32, directory: Bool, time: [UInt8]) -> Data {
        let length = 33 + identifier.count + (identifier.count.isMultiple(of: 2) ? 1 : 0)
        var fields = Data(count: length)
        fields[0] = UInt8(length)
        fields.storeOpticalPair(block, at: 2)
        fields.storeOpticalPair(bytes, at: 10)
        fields.replaceSubrange(18..<25, with: time)
        fields[25] = directory ? 2 : 0
        fields.storeOpticalPair(UInt16(1), at: 28)
        fields[32] = UInt8(identifier.count)
        fields.replaceSubrange(33..<(33 + identifier.count), with: identifier)
        return fields
    }

    private static func pathTable(root: UInt32, bigEndian: Bool) -> Data {
        var bytes = Data(count: blockBytes)
        bytes[0] = 1
        if bigEndian {
            bytes.writeBigEndian(root, at: 2)
            bytes.writeBigEndian(UInt16(1), at: 6)
        } else {
            bytes.storeOpticalLittle(root, at: 2)
            bytes.storeOpticalLittle(UInt16(1), at: 6)
        }
        return bytes
    }

    private struct Timestamp {
        let record: [UInt8]
        let volume: [UInt8]

        init(_ date: Date) throws {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let fields = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            guard let year = fields.year, (1900...2155).contains(year), let month = fields.month, let day = fields.day,
                  let hour = fields.hour, let minute = fields.minute, let second = fields.second else {
                throw FileOperationFailure.invalidRequest
            }
            record = [year - 1900, month, day, hour, minute, second, 0].map(UInt8.init)
            volume = Array(String(format: "%04d%02d%02d%02d%02d%02d00",
                year, month, day, hour, minute, second).utf8) + [0]
        }
    }
}

private extension Data {
    mutating func storeOpticalLittle<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }

    mutating func storeOpticalPair<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        storeOpticalLittle(value, at: offset)
        writeBigEndian(value, at: offset + MemoryLayout<T>.size)
    }
}
