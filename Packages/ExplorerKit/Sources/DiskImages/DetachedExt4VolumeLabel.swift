@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// The journal-free sparse ext4 profile authored by Traverse. A label edit
/// rewrites the primary and every expected backup superblock with a new CRC.
struct DetachedExt4VolumeLabel: Equatable, Sendable {
    private struct Superblock: Equatable, Sendable {
        let offset: UInt64
        let bytes: Data
    }

    private static let label = 0x78..<0x88
    private static let checksum = 0x3fc..<0x400
    private let superblocks: [Superblock]

    func replacements(with name: String) -> [DiskImageCopyLayout.Replacement] {
        var label = Data(name.utf8)
        label.append(Data(count: Self.label.count - label.count))
        return superblocks.map { original in
            var changed = original.bytes
            changed.replaceSubrange(Self.label, with: label)
            let checksum = Ext4Checksum.compute(changed.prefix(Self.checksum.lowerBound))
            withUnsafeBytes(of: checksum.littleEndian) { changed.replaceSubrange(Self.checksum, with: $0) }
            return .init(offset: original.offset, expecting: original.bytes, bytes: changed)
        }
    }

    static func inspect(_ partition: RawDiskImageLayout.Partition,
                        read: (UInt64, Int) throws -> Data) throws -> Self? {
        let extent = partition.bytes, start = extent.lowerBound
        guard let info = partition.ext4Superblock, let name = info.volumeLabel, info.uuid != nil,
              BlankDiskImageOptions.PartitionFormat.ext4.volumeName(name) == name,
              start.isMultiple(of: 4_096), info.blockBytes == 4_096,
              info.capacity == extent.upperBound - start, (16 << 20...1 << 30).contains(info.capacity) else { return nil }

        let offset = start + 1_024
        let original = try read(offset, 1_024)
        guard original.count == 1_024, original[0x3a..<0x3c].elementsEqual([1, 0]),
              original[0x5c..<0x68].elementsEqual([0, 0, 0, 0, 0x42, 0, 0, 0, 0x41, 0x04, 0, 0]),
              original[0x20..<0x24].elementsEqual([0, 0x80, 0, 0]),
              original[0x5a..<0x5c].elementsEqual([0, 0]), original[0x175] == 1,
              original[Self.label].elementsEqual(Array(name.utf8) + Array(repeating: 0, count: Self.label.count - name.utf8.count)),
              hasChecksum(original) else { return nil }

        var superblocks = [Superblock(offset: offset, bytes: original)]
        let groupBytes: UInt64 = 128 << 20
        for group in [1, 3, 5, 7] where UInt64(group) * groupBytes < info.capacity {
            let backupOffset = start + UInt64(group) * groupBytes
            let backup = try read(backupOffset, 1_024)
            guard backup.count == 1_024, backup[0x5a] == UInt8(group), backup[0x5b] == 0,
                  backup[..<0x5a] == original[..<0x5a], backup[0x5c..<0x3fc] == original[0x5c..<0x3fc],
                  hasChecksum(backup) else { return nil }
            superblocks.append(.init(offset: backupOffset, bytes: backup))
        }
        return .init(superblocks: superblocks)
    }

    private static func hasChecksum(_ superblock: Data) -> Bool {
        let expected = Ext4Checksum.compute(superblock.prefix(checksum.lowerBound))
        return withUnsafeBytes(of: expected.littleEndian) { superblock[checksum].elementsEqual($0) }
    }
}
