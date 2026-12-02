@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// Matching BPB and root-directory label locations in an existing FAT16 or
/// FAT32 volume. FAT32 also requires the same backup boot sector.
struct DetachedFATVolumeLabel: Sendable, Equatable {
    let boot: Data
    let rootEntry: Data
    let offsets: [UInt64]
    private let nameOffset: Int

    func replacements(with name: String) -> [DiskImageCopyLayout.Replacement] {
        var label = Data(name.utf8)
        label.append(Data(repeating: 32, count: 11 - label.count))
        var renamedBoot = boot, renamedRoot = rootEntry
        renamedBoot.replaceSubrange(nameOffset..<(nameOffset + 11), with: label)
        renamedRoot.replaceSubrange(0..<11, with: label)
        return offsets.enumerated().map { index, offset in
            if index == offsets.count - 1 { return .init(offset: offset, expecting: rootEntry, bytes: renamedRoot) }
            return .init(offset: offset - UInt64(nameOffset), expecting: boot, bytes: renamedBoot)
        }
    }

    static func inspect(_ partition: RawDiskImageLayout.Partition, sector: UInt64,
                        read: (UInt64, Int) throws -> Data) throws -> Self? {
        let fat32 = partition.fat32BootRecord != nil
        guard sector == 512 || sector == 4_096 && fat32,
              let record = partition.fat32BootRecord ?? partition.fat16BootRecord,
              record.capacity == partition.bytes.upperBound - partition.bytes.lowerBound,
              record.allocation?.checkedMirror == true, record.volumeLabel != nil else { return nil }
        let start = partition.bytes.lowerBound
        let boot = try read(start, Int(sector))
        let signature = fat32 ? 66 : 38, nameOffset = signature + 5
        guard boot.count == Int(sector), boot[signature] == 0x29, boot[16] == 2,
              boot.labelField(28, as: UInt32.self) == start / sector else { return nil }
        let oldName = boot[nameOffset..<(nameOffset + 11)]
        let reserved = UInt64(boot.labelField(14, as: UInt16.self))
        let table = fat32 ? UInt64(boot.labelField(36, as: UInt32.self)) : UInt64(boot.labelField(22, as: UInt16.self))
        let afterTables = reserved + 2 * table
        let firstRoot = start + afterTables * sector
        let total = record.capacity / sector
        guard reserved > 0, table > 0, afterTables < total else { return nil }

        var offsets = [start + UInt64(nameOffset)]
        var label: (offset: UInt64, entry: Data)?
        // A zero marker terminates the active directory. Later bytes can
        // contain previously deleted data and are copied unchanged.
        func scan(_ bytes: Data, offset: UInt64) -> (valid: Bool, atEnd: Bool) {
            for index in stride(from: 0, to: bytes.count, by: 32) {
                if bytes[index] == 0 { return (true, true) }
                if bytes[index] == 0xe5 { continue }
                let attributes = bytes[index + 11]
                if attributes & 0x08 == 0 || attributes == 0x0f { continue }
                let entry = bytes.subdata(in: index..<(index + 32))
                guard attributes == 0x08, label == nil, entry.prefix(11).elementsEqual(oldName),
                      !fat32 || entry.labelField(20, as: UInt16.self) == 0,
                      entry[26..<32].allSatisfy({ $0 == 0 }) else { return (false, false) }
                label = (offset + UInt64(index), entry)
            }
            return (true, false)
        }

        if fat32 {
            let flags = boot.labelField(40, as: UInt16.self)
            let fsinfo = UInt64(boot.labelField(48, as: UInt16.self))
            let backup = UInt64(boot.labelField(50, as: UInt16.self))
            let clusterSectors = UInt64(boot[13])
            let clusterSize = record.clusterBytes
            guard flags == 0, fsinfo > 0, backup > fsinfo, backup + fsinfo < reserved,
                  try read(start + backup * sector, Int(sector)) == boot,
                  clusterSectors > 0, clusterSize == Int(clusterSectors * sector) else { return nil }
            offsets.append(start + backup * sector + UInt64(nameOffset))
            let clusters = (total - afterTables) / clusterSectors
            var current = UInt64(boot.labelField(44, as: UInt32.self))
            var visited: Set<UInt64> = []
            var sawDirectoryEnd = false
            // Follow and validate the whole bounded root chain even if its
            // directory entries end before the final allocated cluster.
            while (2...clusters + 1).contains(current), visited.count < (128 << 10) / clusterSize,
                  visited.insert(current).inserted {
                try Task.checkCancellation()
                let address = firstRoot + (current - 2) * UInt64(clusterSize)
                if !sawDirectoryEnd {
                    let bytes = try read(address, clusterSize)
                    guard bytes.count == clusterSize else { return nil }
                    let result = scan(bytes, offset: address)
                    guard result.valid else { return nil }
                    sawDirectoryEnd = result.atEnd
                }
                let linkOffset = start + reserved * sector + current * 4
                let link = try read(linkOffset, 4)
                guard link.count == 4, try read(linkOffset + table * sector, 4) == link else { return nil }
                current = UInt64(link.labelField(0, as: UInt32.self) & 0x0fff_ffff)
                if current >= 0x0fff_fff8 { break }
            }
            guard current >= 0x0fff_fff8 else { return nil }
        } else {
            let fixedBytes = Int(boot.labelField(17, as: UInt16.self)) * 32
            guard (512...128 << 10).contains(fixedBytes), fixedBytes.isMultiple(of: Int(sector)),
                  UInt64(fixedBytes) <= partition.bytes.upperBound - firstRoot else { return nil }
            let root = try read(firstRoot, fixedBytes)
            guard root.count == fixedBytes, scan(root, offset: firstRoot).valid else { return nil }
        }
        guard let label else { return nil }
        offsets.append(label.offset)
        return .init(boot: boot, rootEntry: label.entry, offsets: offsets, nameOffset: nameOffset)
    }
}

private extension Data {
    func labelField<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
