import Foundation

/// Entry sets and contiguous data extents for a newly authored exFAT volume.
struct ExFATImageContents {
    struct Payload {
        let firstCluster: Int
        let data: Data
    }

    let directory: Data
    let rootClusters: Int
    let firstFreeCluster: Int
    let payloads: [Payload]

    static func validateNames(_ names: [String]) throws {
        _ = try checkedNames(names)
    }

    private static func checkedNames(_ names: [String]) throws -> [[UInt16]] {
        try DiskImageInput.validateNames(names, allowsSupplementaryScalars: true)
        guard let upcase else { throw FileOperationFailure.invalidRequest }
        var used = Set<[UInt16]>()
        return try names.map { name in
            let folded = name.utf16.map { upcase[Int($0)] }
            guard used.insert(folded).inserted else { throw FileOperationFailure.conflict }
            return folded
        }
    }

    init(metadata: Data, root: Int, clusterBytes: Int, clusters: Int, files: [DiskImageInput], check: () throws -> Void) throws {
        let folded = files.isEmpty ? [] : try Self.checkedNames(files.map(\.name))
        let nameUnits = files.map { Array($0.name.utf16) }
        let setBytes = nameUnits.reduce(0) { $0 + (2 + Self.roundedUp($1.count, in: 15)) * 32 }
        let rootClusters = Self.roundedUp(metadata.count + setBytes + 32, in: clusterBytes)
        let endOfHeap = clusters + 2
        var next = root + rootClusters
        var contents = metadata
        var payloads: [Payload] = []
        for (index, file) in files.enumerated() {
            try check()
            let count = Self.roundedUp(file.data.count, in: clusterBytes)
            guard next + count <= endOfHeap else { throw FileOperationFailure.invalidRequest }
            contents.append(Self.entrySet(name: nameUnits[index], folded: folded[index],
                firstCluster: count == 0 ? 0 : UInt32(next), bytes: UInt64(file.data.count)))
            if count > 0 { payloads.append(.init(firstCluster: next, data: file.data)) }
            next += count
        }
        guard next <= endOfHeap else { throw FileOperationFailure.invalidRequest }
        contents.append(Data(count: rootClusters * clusterBytes - contents.count))
        directory = contents
        self.rootClusters = rootClusters
        firstFreeCluster = next
        self.payloads = payloads
    }

    private static func entrySet(name: [UInt16], folded: [UInt16], firstCluster: UInt32, bytes: UInt64) -> Data {
        let nameEntries = roundedUp(name.count, in: 15)
        var entries = Data(count: (2 + nameEntries) * 32)
        entries[0] = 0x85
        entries[1] = UInt8(1 + nameEntries)
        entries.store(UInt16(0x20), at: 4)
        // The filesystem epoch is the authored file date.
        for offset in [8, 12, 16] { entries.store(UInt32(0x0021_0000), at: offset) }
        for offset in 22...24 { entries[offset] = 0x80 }
        entries[32] = 0xc0
        entries[33] = bytes == 0 ? 1 : 3 // Allocation is allowed. Nonempty files occupy one contiguous extent.
        entries[35] = UInt8(name.count)
        let nameHash = folded.reduce(UInt16(0)) { checksum, unit in
            rotateAdd(rotateAdd(checksum, UInt8(truncatingIfNeeded: unit)), UInt8(unit >> 8))
        }
        entries.store(nameHash, at: 36)
        entries.store(bytes, at: 40)
        entries.store(firstCluster, at: 52)
        entries.store(bytes, at: 56)
        for index in 0..<nameEntries { entries[64 + index * 32] = 0xc1 }
        for (index, unit) in name.enumerated() { entries.store(unit, at: 66 + (index / 15) * 32 + (index % 15) * 2) }
        let setChecksum = entries.enumerated().reduce(UInt16(0)) { checksum, element in
            (2...3).contains(element.offset) ? checksum : rotateAdd(checksum, element.element)
        }
        entries.store(setChecksum, at: 2)
        return entries
    }

    private static func rotateAdd(_ sum: UInt16, _ byte: UInt8) -> UInt16 {
        ((sum >> 1) | (sum << 15)) &+ UInt16(byte)
    }

    private static func roundedUp(_ bytes: Int, in unit: Int) -> Int { (bytes + unit - 1) / unit }

    private static let upcase: [UInt16]? = {
        guard let bytes = ExFATUpcaseTable.bytes, bytes.count == 5_836 else { return nil }
        let limit = Int(UInt16.max) + 1
        var mapping: [UInt16] = []
        mapping.reserveCapacity(limit)
        var offset = 0
        func read() -> UInt16 {
            defer { offset += 2 }
            return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        while offset < bytes.count {
            guard mapping.count < limit else { return nil }
            let word = read()
            if word == UInt16.max && mapping.count < limit - 1 {
                guard offset < bytes.count else { return nil }
                let length = Int(read()), start = mapping.count
                guard length > 0, start + length <= limit else { return nil }
                mapping.append(contentsOf: (start..<(start + length)).map(UInt16.init))
            } else { mapping.append(word) }
        }
        return mapping.count == limit && mapping[0x61] == 0x41 ? mapping : nil
    }()
}

private extension Data {
    mutating func store<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
