import CryptoKit
import Foundation

/// CRC-32C using ext4's running state, without a final complement.
package enum Ext4Checksum {
    package static func compute(_ bytes: some Sequence<UInt8>, seed: UInt32 = .max) -> UInt32 {
        var crc = seed
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0x82f6_3b78)
            }
        }
        return crc
    }
}

/// Sparse, journal-free ext4 for new regular-file images. The root and all
/// selected data use inline extent leaves and checked allocation maps.
package enum Ext4ImageVolume {
    static let sectorsPerBlock: UInt32 = 8
    private static let blockBytes = 4_096
    private static let blocksPerGroup = blockBytes * 8
    package static let groupBytes = UInt64(blocksPerGroup * blockBytes)
    package static let sparseSuperblockGroups = [0, 1, 3, 5, 7]
    private static let inodesPerGroup = 2_048
    private static let inodeBytes = 256
    private static let firstOrdinaryInode = 11
    private static let inodeTableBlocks = inodesPerGroup * inodeBytes / blockBytes

    struct Extent {
        let sector: UInt64
        let bytes: Data

        init(block: Int, bytes: Data) {
            sector = UInt64(block) * UInt64(Ext4ImageVolume.sectorsPerBlock)
            self.bytes = bytes
        }
    }

    private struct Group {
        let number: Int
        let blocks: Int
        let dataBlocks: Int
        let usedInodes: Int

        var start: Int { number * blocksPerGroup }
        // At most eight groups fit the 1 GiB detached image size.
        var storesSuperblock: Bool { sparseSuperblockGroups.contains(number) }
        var blockBitmap: Int { start + (storesSuperblock ? 2 : 0) }
        var inodeBitmap: Int { blockBitmap + 1 }
        var inodeTable: Int { inodeBitmap + 1 }
        var dataStart: Int { inodeTable + inodeTableBlocks }
        var usedBlocks: Int { dataStart - start + dataBlocks }
    }

    package static func superblockOffset(in group: Int) -> UInt64? {
        guard sparseSuperblockGroups.contains(group) else { return nil }
        return group == 0 ? 1_024 : UInt64(group) * groupBytes
    }

    static func label(_ source: String) -> String? {
        let name = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...16).contains(name.utf8.count), name.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 32 || $0 == 45 || $0 == 95
        }) else { return nil }
        return name
    }

    static func validateNames(_ names: [String]) throws {
        guard names.count <= DiskImageInput.maximumFiles else { throw FileOperationFailure.invalidRequest }
        var unique = Set<Data>()
        for name in names {
            try validateName(name)
            let bytes = Data(name.utf8)
            guard !name.hasPrefix("._"), bytes.count <= 255,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw FileOperationFailure.invalidRequest
            }
            guard unique.insert(bytes).inserted else { throw FileOperationFailure.conflict }
        }
    }

    static func extents(sectors: UInt32, name: String, files: [DiskImageInput], volumeID: UUID = UUID(),
                        timestamp: Date = .now, check: () throws -> Void) throws -> [Extent] {
        guard sectors % sectorsPerBlock == 0, let label = label(name) else { throw FileOperationFailure.invalidRequest }
        return try extents(blocks: Int(sectors / sectorsPerBlock), label: label,
            dataFiles: files.map { ($0.name, $0.data) }, volumeID: volumeID, timestamp: timestamp, check: check)
    }

    static func supportsEmptyVolume(sectors: UInt32) -> Bool {
        let blocks = Int(sectors / sectorsPerBlock)
        guard sectors.isMultiple(of: sectorsPerBlock), (4_096...8 * blocksPerGroup).contains(blocks) else { return false }
        return groups(for: blocks, rootDataBlocks: 1, rootInodes: firstOrdinaryInode - 1).allSatisfy { $0.usedBlocks < $0.blocks }
    }

    /// Exact single-group metadata for the layout this writer produces. The
    /// data extents keep their addresses, including every inode and file block.
    package struct SingleGroup: Equatable, Sendable {
        fileprivate struct Contents: Equatable, Sendable {
            let label: String
            let identifier: Data
            let time: UInt32
            let dataBlocks: Int
            let files: Int
            let directoryAndInodeDigest: SHA256.Digest
        }

        fileprivate let contents: Contents
        fileprivate let blocks: Int
        private var group: Group { group(with: blocks) }

        package var fileCount: Int { contents.files }
        package var byteCount: UInt64 { UInt64(blocks) * UInt64(blockBytes) }
        package var sizesMiB: ClosedRange<Int> {
            let first = ((group.usedBlocks * blockBytes) >> 20) + 1
            return max(16, first)...((blocksPerGroup * blockBytes) >> 20)
        }

        package func preservesContents(in resized: SingleGroup) -> Bool { contents == resized.contents }

        package func resizing(to sizeMiB: Int) throws -> DiskImageCopyLayout {
            let patches = try resizePatches(to: sizeMiB, startingAt: 0)
            let target = UInt64(sizeMiB) << 20
            return .init(range: 0..<min(target, byteCount), outputByteCount: target, replacements: patches,
                partitionSource: target < byteCount ? .trimVolumeTail(target..<byteCount) : nil)
        }

        package func resizePatches(to sizeMiB: Int, startingAt start: UInt64) throws -> [DiskImageCopyLayout.Replacement] {
            guard sizesMiB.contains(sizeMiB) else { throw FileOperationFailure.invalidRequest }
            let target = UInt64(sizeMiB) << 20
            guard target != byteCount, start <= (1 << 30) - target else { throw FileOperationFailure.invalidRequest }
            let resized = group(with: Int(target) / blockBytes)
            return zip(metadata(for: group), metadata(for: resized)).map { original, replacement in
                .init(offset: start + original.offset, expecting: original.bytes, bytes: replacement.bytes)
            }
        }

        private func group(with blocks: Int) -> Group {
            Group(number: 0, blocks: blocks, dataBlocks: contents.dataBlocks, usedInodes: firstOrdinaryInode - 1 + contents.files)
        }

        fileprivate func metadata() -> [(offset: UInt64, bytes: Data)] { metadata(for: group) }

        private func metadata(for group: Group) -> [(offset: UInt64, bytes: Data)] {
            let allocation = bitmap(valid: group.blocks, used: group.usedBlocks)
            let inodes = bitmap(valid: inodesPerGroup, used: group.usedInodes)
            let descriptor = groupDescriptor(group, allocation: allocation, inodes: inodes,
                seed: Ext4Checksum.compute(contents.identifier))
            return [
                (1_024, superblock(group: 0, blocks: group.blocks, groups: [group], name: contents.label,
                    identifier: contents.identifier, time: contents.time)),
                (UInt64(blockBytes), descriptor + Data(count: blockBytes - descriptor.count)),
                (UInt64(group.blockBitmap * blockBytes), allocation),
            ]
        }
    }

    package static func inspectSingleGroup(byteCount: UInt64, name: String, volumeID: UUID,
        reading read: (UInt64, Int) throws -> Data) throws -> SingleGroup {
        guard (UInt64(16 << 20)...UInt64(blocksPerGroup * blockBytes)).contains(byteCount),
              byteCount.isMultiple(of: UInt64(blockBytes)), label(name) == name else { throw FileOperationFailure.unsupported }
        let header = try read(1_024, 1_024)
        guard header.count == 1_024 else { throw FileOperationFailure.unsupported }
        let blocks = Int(byteCount) / blockBytes
        let freeInodes = Int(header.ext4Load(0x10, as: UInt32.self))
        let fileCount = inodesPerGroup - freeInodes - (firstOrdinaryInode - 1)
        guard (0...DiskImageInput.maximumFiles).contains(fileCount),
              try read(0, 1_024) == Data(count: 1_024) else { throw FileOperationFailure.unsupported }
        let template = Group(number: 0, blocks: blocks, dataBlocks: 1, usedInodes: firstOrdinaryInode - 1 + fileCount)
        let identifier = withUnsafeBytes(of: volumeID.uuid) { Data($0) }
        let time = header.ext4Load(0x30, as: UInt32.self)
        let contents = try checkedRootFileLayout(template, fileCount: fileCount, time: time,
            seed: Ext4Checksum.compute(identifier), read: read)
        let source = SingleGroup(contents: .init(label: name, identifier: identifier, time: time,
            dataBlocks: contents.blocks, files: fileCount, directoryAndInodeDigest: contents.digest), blocks: blocks)
        guard try source.metadata().allSatisfy({ try read($0.offset, $0.bytes.count) == $0.bytes }),
              try read(UInt64(template.inodeBitmap * blockBytes), blockBytes) == bitmap(valid: inodesPerGroup, used: template.usedInodes)
        else { throw FileOperationFailure.unsupported }
        return source
    }

    /// A projected repair must match this writer's entire bounded metadata
    /// layout before a superblock copy is eligible. File data stays outside it.
    package static func checkSuperblockRecoveryLayout(byteCount: UInt64, name: String, volumeID: UUID,
        reading read: (UInt64, Int) throws -> Data) throws {
        guard (UInt64(blocksPerGroup * blockBytes + 1)...UInt64(8 * blocksPerGroup * blockBytes)).contains(byteCount),
              byteCount.isMultiple(of: UInt64(blockBytes)), label(name) == name,
              try read(0, 1_024) == Data(count: 1_024) else { throw FileOperationFailure.unsupported }
        let blocks = Int(byteCount) / blockBytes
        let groupCount = (blocks + blocksPerGroup - 1) / blocksPerGroup
        let primary = try read(1_024, 1_024)
        guard groupCount > 1, primary.count == 1_024 else { throw FileOperationFailure.unsupported }
        let remainingInodes = Int(primary.ext4Load(0x10, as: UInt32.self))
        let usedInodes = groupCount * inodesPerGroup - remainingInodes
        let fileCount = usedInodes - (firstOrdinaryInode - 1)
        guard (0...DiskImageInput.maximumFiles).contains(fileCount) else { throw FileOperationFailure.unsupported }
        let root = Group(number: 0, blocks: blocksPerGroup, dataBlocks: 1, usedInodes: usedInodes)
        let identifier = withUnsafeBytes(of: volumeID.uuid) { Data($0) }
        let seed = Ext4Checksum.compute(identifier), time = primary.ext4Load(0x30, as: UInt32.self)
        let contents = try checkedRootFileLayout(root, fileCount: fileCount, time: time, seed: seed, read: read)
        let groups = groups(for: blocks, rootDataBlocks: contents.blocks, rootInodes: usedInodes)
        guard groups.allSatisfy({ $0.usedBlocks < $0.blocks }) else { throw FileOperationFailure.unsupported }
        var descriptors = Data(count: blockBytes)
        let unusedInodeTable = Data(count: inodeTableBlocks * blockBytes)
        for group in groups {
            let allocation = bitmap(valid: group.blocks, used: group.usedBlocks)
            let inodes = bitmap(valid: inodesPerGroup, used: group.usedInodes)
            guard try read(UInt64(group.blockBitmap * blockBytes), blockBytes) == allocation,
                  try read(UInt64(group.inodeBitmap * blockBytes), blockBytes) == inodes else {
                throw FileOperationFailure.unsupported
            }
            if group.number != 0, try read(UInt64(group.inodeTable * blockBytes), unusedInodeTable.count) != unusedInodeTable {
                throw FileOperationFailure.unsupported
            }
            descriptors.replaceSubrange(group.number * 32..<(group.number + 1) * 32,
                with: groupDescriptor(group, allocation: allocation, inodes: inodes, seed: seed))
        }
        for group in groups where group.storesSuperblock {
            let offset = group.number == 0 ? 1_024 : UInt64(group.start * blockBytes)
            guard try read(offset, 1_024) == superblock(group: group.number, blocks: blocks, groups: groups, name: name,
                                                       identifier: identifier, time: time),
                  try read(UInt64((group.start + 1) * blockBytes), blockBytes) == descriptors
            else { throw FileOperationFailure.unsupported }
        }
    }

    private static func checkedRootFileLayout(_ template: Group, fileCount: Int, time: UInt32, seed: UInt32,
        read: (UInt64, Int) throws -> Data) throws -> (blocks: Int, digest: SHA256.Digest) {
        let directory = try read(UInt64(template.dataStart * blockBytes), blockBytes)
        guard directory.count == blockBytes else { throw FileOperationFailure.unsupported }
        let names = try checkedRootNames(directory, files: fileCount)
        guard directory == rootDirectory(names, seed: seed) else { throw FileOperationFailure.unsupported }

        let table = try read(UInt64(template.inodeTable * blockBytes), inodeTableBlocks * blockBytes)
        guard table.count == inodeTableBlocks * blockBytes else { throw FileOperationFailure.unsupported }
        var expected = Data(count: table.count)
        expected.replaceSubrange(inodeBytes..<(2 * inodeBytes), with:
            inode(number: 2, bytes: blockBytes, start: template.dataStart, blocks: 1, isDirectory: true, time: time, seed: seed))
        var nextBlock = template.dataStart + 1, totalBytes = 0
        for index in names.indices {
            let number = firstOrdinaryInode + index
            let slot = ((number - 1) * inodeBytes)..<(number * inodeBytes)
            let bytes = Int(table.ext4Load(slot.lowerBound + 4, as: UInt32.self))
            totalBytes += bytes
            let length = blocksFor(bytes)
            guard totalBytes <= DiskImageInput.maximumTotalBytes, nextBlock + length < template.blocks else {
                throw FileOperationFailure.unsupported
            }
            expected.replaceSubrange(slot, with: inode(number: number, bytes: bytes, start: nextBlock,
                blocks: length, isDirectory: false, time: time, seed: seed))
            nextBlock += length
        }
        guard expected == table else { throw FileOperationFailure.unsupported }
        return (nextBlock - template.dataStart, SHA256.hash(data: directory + table))
    }

    private static func checkedRootNames(_ data: Data, files: Int) throws -> [String] {
        let end = blockBytes - 12
        var offset = 0, names: [String] = []
        // The exact rebuilt block below also checks both reserved records,
        // directory checksums, file types, final padding and inode numbers.
        for index in 0..<(files + 2) {
            guard offset <= end - 8 else { throw FileOperationFailure.unsupported }
            let width = Int(data.ext4Load(offset + 4, as: UInt16.self)), count = Int(data[offset + 6])
            guard width >= 8 + count, width <= end - offset, width.isMultiple(of: 4),
                  let name = String(bytes: data[(offset + 8)..<(offset + 8 + count)], encoding: .utf8)
            else { throw FileOperationFailure.unsupported }
            if index >= 2 { names.append(name) }
            offset += width
        }
        do { try validateNames(names) } catch { throw FileOperationFailure.unsupported }
        guard offset == end,
              zip(names, names.dropFirst()).allSatisfy({ $0.utf8.lexicographicallyPrecedes($1.utf8) })
        else { throw FileOperationFailure.unsupported }
        return names
    }

    private static func groups(for blocks: Int, rootDataBlocks: Int, rootInodes: Int) -> [Group] {
        (0..<((blocks + blocksPerGroup - 1) / blocksPerGroup)).map { number in
            Group(number: number, blocks: min(blocksPerGroup, blocks - number * blocksPerGroup),
                dataBlocks: number == 0 ? rootDataBlocks : 0, usedInodes: number == 0 ? rootInodes : 0)
        }
    }

    private static func extents(blocks: Int, label: String, dataFiles: [(String, Data)],
                                volumeID: UUID, timestamp: Date, check: () throws -> Void) throws -> [Extent] {
        guard (4_096...8 * blocksPerGroup).contains(blocks), label.utf8.count <= 16 else {
            throw FileOperationFailure.invalidRequest
        }
        try validateNames(dataFiles.map(\.0))
        let files = dataFiles.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        let fileBlocks = files.map { blocksFor($0.1.count) }
        let groups = Self.groups(for: blocks, rootDataBlocks: 1 + fileBlocks.reduce(0, +), rootInodes: firstOrdinaryInode - 1 + files.count)
        guard let first = groups.first, groups.allSatisfy({ $0.usedBlocks < $0.blocks }) else {
            throw FileOperationFailure.invalidRequest
        }
        try check()
        let identifier = withUnsafeBytes(of: volumeID.uuid) { Data($0) }
        let seed = Ext4Checksum.compute(identifier)
        let time = UInt32(clamping: Int64(timestamp.timeIntervalSince1970))
        var result: [Extent] = []
        var descriptors = Data(count: blockBytes)
        for group in groups {
            try check()
            let allocation = bitmap(valid: group.blocks, used: group.usedBlocks)
            let inodeBitmap = bitmap(valid: inodesPerGroup, used: group.usedInodes)
            let descriptor = groupDescriptor(group, allocation: allocation, inodes: inodeBitmap, seed: seed)
            descriptors.replaceSubrange((group.number * 32)..<((group.number + 1) * 32), with: descriptor)
            result.append(.init(block: group.blockBitmap, bytes: allocation))
            result.append(.init(block: group.inodeBitmap, bytes: inodeBitmap))
        }
        for group in groups where group.storesSuperblock {
            let header = superblock(group: group.number, blocks: blocks, groups: groups, name: label,
                identifier: identifier, time: time)
            // The primary begins after 1024 bytes of boot padding.
            let contents = group.number == 0 ? Data(count: 1_024) + header : header
            result.append(.init(block: group.start, bytes: contents))
            result.append(.init(block: group.start + 1, bytes: descriptors))
        }

        var inodeTable = Data(count: blocksFor(first.usedInodes * inodeBytes) * blockBytes)
        func addInode(_ number: Int, bytes: Int, start: Int, blocks: Int, isDirectory: Bool = false) {
            let range = ((number - 1) * inodeBytes)..<(number * inodeBytes)
            let entry = inode(number: number, bytes: bytes, start: start, blocks: blocks,
                isDirectory: isDirectory, time: time, seed: seed)
            inodeTable.replaceSubrange(range, with: entry)
        }
        addInode(2, bytes: blockBytes, start: first.dataStart, blocks: 1, isDirectory: true)
        var start = first.dataStart + 1
        for (index, file) in files.enumerated() {
            try check()
            let length = fileBlocks[index]
            addInode(firstOrdinaryInode + index, bytes: file.1.count, start: start, blocks: length)
            if length > 0 { result.append(.init(block: start, bytes: file.1)) }
            start += length
        }
        result.append(.init(block: first.inodeTable, bytes: inodeTable))
        result.append(.init(block: first.dataStart, bytes: rootDirectory(files.map(\.0), seed: seed)))
        return result
    }

    private static func blocksFor(_ bytes: Int) -> Int { (bytes + blockBytes - 1) / blockBytes }

    private static func bitmap(valid: Int, used: Int) -> Data {
        var bitmap = Data(repeating: 0xff, count: blockBytes)
        for free in used..<valid { bitmap[free / 8] &= ~(UInt8(1) << (free % 8)) }
        return bitmap
    }

    private static func groupDescriptor(_ group: Group, allocation: Data, inodes: Data, seed: UInt32) -> Data {
        var data = Data(count: 32)
        data.ext4Store(UInt32(group.blockBitmap), at: 0)
        data.ext4Store(UInt32(group.inodeBitmap), at: 4)
        data.ext4Store(UInt32(group.inodeTable), at: 8)
        data.ext4Store(UInt16(group.blocks - group.usedBlocks), at: 12)
        data.ext4Store(UInt16(inodesPerGroup - group.usedInodes), at: 14)
        data.ext4Store(UInt16(group.number == 0 ? 1 : 0), at: 16)
        data.ext4Store(UInt16(0x0004), at: 18) // Inode table is already zeroed.
        let blocksHash = UInt16(truncatingIfNeeded: Ext4Checksum.compute(allocation, seed: seed))
        let inodesHash = UInt16(truncatingIfNeeded: Ext4Checksum.compute(inodes.prefix(inodesPerGroup / 8), seed: seed))
        data.ext4Store(blocksHash, at: 24)
        data.ext4Store(inodesHash, at: 26)
        data.ext4Store(UInt16(inodesPerGroup - group.usedInodes), at: 28)
        let groupSeed = withUnsafeBytes(of: UInt32(group.number).littleEndian) { Ext4Checksum.compute($0, seed: seed) }
        data.ext4Store(UInt16(truncatingIfNeeded: Ext4Checksum.compute(data, seed: groupSeed)), at: 30)
        return data
    }

    private static func superblock(group: Int, blocks: Int, groups: [Group], name: String,
                                   identifier: Data, time: UInt32) -> Data {
        var data = Data(count: 1_024)
        data.ext4Store(UInt32(groups.count * inodesPerGroup), at: 0)
        data.ext4Store(UInt32(blocks), at: 4)
        data.ext4Store(UInt32(groups.reduce(0) { $0 + $1.blocks - $1.usedBlocks }), at: 12)
        data.ext4Store(UInt32(groups.reduce(0) { $0 + inodesPerGroup - $1.usedInodes }), at: 16)
        data.ext4Store(UInt32(2), at: 0x18) // Four KiB blocks and clusters.
        data.ext4Store(UInt32(2), at: 0x1c)
        data.ext4Store(UInt32(blocksPerGroup), at: 0x20)
        data.ext4Store(UInt32(blocksPerGroup), at: 0x24)
        data.ext4Store(UInt32(inodesPerGroup), at: 0x28)
        data.ext4Store(time, at: 0x30)
        data.ext4Store(UInt16.max, at: 0x36)
        data.ext4Store(UInt16(0xef53), at: 0x38)
        data.ext4Store(UInt16(1), at: 0x3a) // Clean.
        data.ext4Store(UInt16(2), at: 0x3c) // Remount read-only on a detected error.
        data.ext4Store(time, at: 0x40)
        data.ext4Store(UInt32(1), at: 0x4c) // Dynamic revision.
        data.ext4Store(UInt32(firstOrdinaryInode), at: 0x54)
        data.ext4Store(UInt16(inodeBytes), at: 0x58)
        data.ext4Store(UInt16(group), at: 0x5a)
        data.ext4Store(UInt32(0x0042), at: 0x60) // Inline extents and typed directory entries.
        data.ext4Store(UInt32(0x0441), at: 0x64) // Metadata checksums, extra inode size and sparse backups.
        data.replaceSubrange(0x68..<0x78, with: identifier)
        data.replaceSubrange(0x78..<(0x78 + name.utf8.count), with: name.utf8)
        data.ext4Store(time, at: 0x108)
        data.ext4Store(UInt16(32), at: 0x15c)
        data.ext4Store(UInt16(32), at: 0x15e)
        data[0x175] = 1 // CRC-32C.
        data.ext4Store(Ext4Checksum.compute(data.prefix(0x3fc)), at: 0x3fc)
        return data
    }

    private static func inode(number: Int, bytes: Int, start: Int, blocks: Int, isDirectory: Bool,
                              time: UInt32, seed: UInt32) -> Data {
        var entry = Data(count: inodeBytes)
        entry.ext4Store(UInt16(isDirectory ? 0o040755 : 0o100600), at: 0)
        entry.ext4Store(UInt32(bytes), at: 4)
        for offset in [8, 12, 16, 0x90] { entry.ext4Store(time, at: offset) }
        entry.ext4Store(UInt16(isDirectory ? 2 : 1), at: 0x1a)
        entry.ext4Store(UInt32(blocks) * sectorsPerBlock, at: 0x1c)
        entry.ext4Store(UInt32(0x0008_0000), at: 0x20)
        entry.ext4Store(UInt16(0xf30a), at: 0x28)
        entry.ext4Store(UInt16(blocks == 0 ? 0 : 1), at: 0x2a)
        entry.ext4Store(UInt16(4), at: 0x2c)
        if blocks > 0 {
            entry.ext4Store(UInt16(blocks), at: 0x38)
            entry.ext4Store(UInt32(start), at: 0x3c)
        }
        entry.ext4Store(UInt16(32), at: 0x80)
        let checksum = Ext4Checksum.compute(entry, seed: inodeSeed(number, seed: seed))
        entry.ext4Store(UInt16(truncatingIfNeeded: checksum), at: 0x7c)
        entry.ext4Store(UInt16(checksum >> 16), at: 0x82)
        return entry
    }

    private static func inodeSeed(_ number: Int, seed: UInt32) -> UInt32 {
        let objectSeed = withUnsafeBytes(of: UInt32(number).littleEndian) { Ext4Checksum.compute($0, seed: seed) }
        return Ext4Checksum.compute([0, 0, 0, 0], seed: objectSeed) // Inode generation.
    }

    private static func rootDirectory(_ names: [String], seed: UInt32) -> Data {
        let members = [(2, ".", UInt8(2)), (2, "..", UInt8(2))]
            + names.enumerated().map { (firstOrdinaryInode + $0.offset, $0.element, UInt8(1)) }
        let tail = blockBytes - 12
        var data = Data(count: blockBytes), offset = 0
        for (index, member) in members.enumerated() {
            let (number, name, type) = member
            let length = name.utf8.count
            let width = index == members.count - 1 ? tail - offset : (8 + length + 3) & ~3
            data.ext4Store(UInt32(number), at: offset)
            data.ext4Store(UInt16(width), at: offset + 4)
            data[offset + 6] = UInt8(length)
            data[offset + 7] = type
            data.replaceSubrange((offset + 8)..<(offset + 8 + length), with: name.utf8)
            offset += width
        }
        data.ext4Store(UInt16(12), at: tail + 4)
        data[tail + 7] = 0xde
        data.ext4Store(Ext4Checksum.compute(data.prefix(tail), seed: inodeSeed(2, seed: seed)), at: tail + 8)
        return data
    }
}

private extension Data {
    func ext4Load<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    mutating func ext4Store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { bytes in
            replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }
}
