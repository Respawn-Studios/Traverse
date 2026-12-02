import ExplorerCore
import Foundation

package enum FAT32FreeSpaceInformation {
    package static func sector(freeClusters: UInt32, nextFree: UInt32) -> Data {
        var info = Data(count: 512)
        info.store(UInt32(0x4161_5252), at: 0)
        info.store(UInt32(0x6141_7272), at: 484)
        info.store(freeClusters, at: 488)
        info.store(nextFree, at: 492)
        info.store(UInt32(0xaa55_0000), at: 508)
        return info
    }
}

/// A freshly authored FAT16 or FAT32 root and its initial chains.
/// No existing FAT volume is opened or mutated.
internal struct FATImageContents {
    enum Kind {
        case fat16(rootBytes: Int), fat32
    }

    struct Payload {
        let firstCluster: Int
        let data: Data
    }

    let fat: Data
    let directory: Data
    let payloads: [Payload]
    let freeClusters: UInt32
    let nextFree: UInt32

    init(_ kind: Kind, labelEntry: Data, clusterBytes: Int, clusterCount: Int, files: [DiskImageInput],
         includesEFIDirectory: Bool = false, check: () throws -> Void) throws {
        let names = files.map(\.name)
        try DiskImageInput.validateNames(names, allowsSupplementaryScalars: false)
        var usedNames = Set(names.map(DiskImageInput.collisionKey))
        var serial = 0
        let entries = try files.map { file in
            try check()
            return try Self.directoryEntries(for: file.name, reserving: &usedNames, serial: &serial)
        }
        let rootRecords = labelEntry.count + 32 + (includesEFIDirectory ? 32 : 0) + entries.reduce(0) { $0 + $1.count }
        let rootClusters: Int, directoryBytes: Int, entryBytes: Int, endOfChain: UInt32
        switch kind {
        case .fat16(let rootBytes):
            guard !includesEFIDirectory, rootRecords <= rootBytes else { throw FileOperationFailure.invalidRequest }
            rootClusters = 0 // FAT16 uses a fixed root outside the allocation table.
            directoryBytes = Self.clusters(for: rootRecords, bytes: 512) * 512
            entryBytes = 2
            endOfChain = 0xffff
        case .fat32:
            guard !includesEFIDirectory || files.isEmpty else { throw FileOperationFailure.invalidRequest }
            rootClusters = Self.clusters(for: rootRecords, bytes: clusterBytes)
            directoryBytes = rootClusters * clusterBytes
            entryBytes = 4
            endOfChain = 0x0fff_ffff
        }
        let fileClusters = files.map { Self.clusters(for: $0.data.count, bytes: clusterBytes) }
        let usedClusters = rootClusters + (includesEFIDirectory ? 1 : 0) + fileClusters.reduce(0, +)
        guard usedClusters < clusterCount else { throw FileOperationFailure.invalidRequest }
        var allocation = Data(count: max(512, (usedClusters + 2) * entryBytes))

        func writeEntry(_ value: UInt32, at cluster: Int) {
            let offset = cluster * entryBytes
            switch kind {
            case .fat16: allocation.store(UInt16(value), at: offset)
            case .fat32: allocation.store(value, at: offset)
            }
        }

        writeEntry(endOfChain - 7, at: 0)
        writeEntry(endOfChain, at: 1)

        func addChain(first: Int, length: Int) {
            for cluster in first..<(first + length) {
                let next = cluster + 1 < first + length ? UInt32(cluster + 1) : endOfChain
                writeEntry(next, at: cluster)
            }
        }

        addChain(first: 2, length: rootClusters)
        var root = labelEntry
        var nextCluster = 2 + rootClusters
        var bodies: [Payload] = []
        if includesEFIDirectory {
            root.append(Self.shortDirectoryEntry("EFI", cluster: nextCluster))
            // FAT's parent link for a directory immediately below the root is zero.
            let emptyDirectory = Self.shortDirectoryEntry(".", cluster: nextCluster) + Self.shortDirectoryEntry("..", cluster: 0)
            bodies.append(.init(firstCluster: nextCluster, data: emptyDirectory))
            addChain(first: nextCluster, length: 1)
            nextCluster += 1
        }
        for (index, file) in files.enumerated() {
            try check()
            let count = fileClusters[index]
            let first = count > 0 ? UInt32(nextCluster) : 0
            var entry = entries[index]
            let short = entry.count - 32
            entry[short + 11] = 0x20
            for date in [16, 18, 24] { entry.store(UInt16(0x0021), at: short + date) }
            entry.store(UInt16(first >> 16), at: short + 20)
            entry.store(UInt16(truncatingIfNeeded: first), at: short + 26)
            entry.store(UInt32(file.data.count), at: short + 28)
            root.append(entry)
            if count > 0 {
                bodies.append(.init(firstCluster: nextCluster, data: file.data))
                addChain(first: nextCluster, length: count)
                nextCluster += count
            }
        }
        root.append(Data(count: directoryBytes - root.count))
        fat = allocation
        directory = root
        payloads = bodies
        freeClusters = UInt32(clusterCount - usedClusters)
        nextFree = UInt32(nextCluster)
    }

    private static func shortDirectoryEntry(_ name: String, cluster: Int) -> Data {
        var row = Data(count: 32)
        row.replaceSubrange(0..<11, with: name.padding(toLength: 11, withPad: " ", startingAt: 0).utf8)
        row[11] = 0x10
        for date in [16, 18, 24] { row.store(UInt16(0x0021), at: date) }
        row.store(UInt16(cluster >> 16), at: 20)
        row.store(UInt16(truncatingIfNeeded: cluster), at: 26)
        return row
    }

    private static func directoryEntries(for name: String, reserving names: inout Set<String>, serial: inout Int) throws -> Data {
        let pieces = name.split(separator: ".", omittingEmptySubsequences: false)
        let suffix = pieces.count > 1 ? pieces.last?.uppercased() ?? "" : ""
        let aliasExtension = (suffix.utf8.count <= 3 && suffix.utf8.allSatisfy(shortASCII)) ? suffix : ""
        var shortBase = pieces.first.map(String.init) ?? ""
        let exactShort = (1...8).contains(shortBase.utf8.count) && shortBase.utf8.allSatisfy(shortASCII)
            && pieces.count <= 2 && (pieces.count == 1 || pieces[1].utf8.elementsEqual(aliasExtension.utf8))
        if !exactShort {
            repeat {
                serial += 1
                guard serial <= 2 * DiskImageInput.maximumFiles else { throw FileOperationFailure.conflict }
                let digits = String(serial)
                shortBase = "TRV" + String(repeating: "0", count: 5 - digits.count) + digits
            } while !names.insert(DiskImageInput.collisionKey(shortBase + (aliasExtension.isEmpty ? "" : "." + aliasExtension))).inserted
        }
        let alias = Array((shortBase.padding(toLength: 8, withPad: " ", startingAt: 0)
            + aliasExtension.padding(toLength: 3, withPad: " ", startingAt: 0)).utf8)
        var directory = Data()
        if !exactShort {
            var units = Array(name.utf16)
            if !units.count.isMultiple(of: 13) {
                units.append(0)
                units += Array(repeating: UInt16.max, count: clusters(for: units.count, bytes: 13) * 13 - units.count)
            }
            let count = units.count / 13
            let checksum = alias.reduce(UInt8(0)) { (($0 >> 1) | ($0 << 7)) &+ $1 }
            let nameOffsets = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
            for ordinal in (1...count).reversed() {
                var row = Data(count: 32)
                row[0] = UInt8(ordinal) | (ordinal == count ? 0x40 : 0)
                row[11] = 0x0f
                row[13] = checksum
                for (index, offset) in nameOffsets.enumerated() {
                    row.store(units[(ordinal - 1) * 13 + index], at: offset)
                }
                directory.append(row)
            }
        }
        directory.append(contentsOf: alias)
        directory.append(Data(count: 21))
        return directory
    }

    private static func clusters(for bytes: Int, bytes size: Int) -> Int { (bytes + size - 1) / size }
    private static func shortASCII(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95 }

}

private extension Data {
    mutating func store<Value: FixedWidthInteger>(_ value: Value, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
