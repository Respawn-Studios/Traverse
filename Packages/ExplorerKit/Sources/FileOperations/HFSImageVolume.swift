import Darwin
import Foundation

/// A detached HFS Plus or HFSX data volume with a single catalog leaf.
/// Only the checked data forks of selected regular files are copied.
package struct HFSImageVolume {
    struct Extent {
        let sector: UInt64
        let bytes: Data
    }

    static let blockBytes = 4_096
    static let sectorsPerBlock: UInt32 = UInt32(blockBytes / 512)
    private static let bitmapStart = 1
    private static let extentNodes = 8
    private static let catalogNodes = 16
    private static let firstUserCNID: UInt32 = 16
    private static let dateEpochOffset = 2_082_844_800.0
    private static let maximumLabelBytes = 31
    private static let folderRecordBytes = 88
    private static let fileRecordBytes = 248
    private static let nodeDescriptorBytes = 14

    static func label(_ name: String) -> String? {
        let value = name.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard (1...maximumLabelBytes).contains(value.utf8.count),
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                  || $0 == 32 || $0 == 45 || $0 == 95 }) else { return nil }
        return value
    }

    static func validateNames(_ names: [String], caseSensitive: Bool) throws {
        var keys = Set<String>()
        let rootRecords = catalogKeyBytes(maximumLabelBytes) + folderRecordBytes + threadBytes(maximumLabelBytes)
        var remaining = blockBytes - nodeDescriptorBytes - rootRecords - 6
        for name in names {
            try validateName(name)
            let count = name.utf8.count
            guard (1...255).contains(count), !name.hasPrefix("._"),
                  name.utf8.allSatisfy({ (32...126).contains($0) && $0 != 0x3A && $0 != 0x5C }) else {
                throw FileOperationFailure.invalidRequest
            }
            guard keys.insert(caseSensitive ? name : name.lowercased()).inserted else { throw FileOperationFailure.conflict }
            remaining -= catalogKeyBytes(count) + fileRecordBytes + threadBytes(count) + 4
            guard remaining >= 0 else { throw FileOperationFailure.invalidRequest }
        }
    }

    private static func catalogKeyBytes(_ length: Int) -> Int { 8 + 2 * length }
    private static func threadBytes(_ length: Int) -> Int { catalogKeyBytes(0) + 10 + 2 * length }

    fileprivate struct Placement: Equatable, Sendable {
        let id: UInt32
        let name: [UInt16]
        let firstBlock: Int
        let blocks: Int
        let byteCount: Int
    }

    private struct Geometry {
        let total: Int
        var mapBlocks: Int { (total + 8 * blockBytes - 1) / (8 * blockBytes) }
        var extents: Int { bitmapStart + mapBlocks }
        var catalog: Int { extents + extentNodes }
        var firstDataBlock: Int { catalog + catalogNodes }
    }

    static func extents(sectors: UInt32, name: String, caseSensitive: Bool, files: [DiskImageInput],
                        volumeID: UUID = UUID(), timestamp now: Date = .now, check: () throws -> Void) throws -> [Extent] {
        guard let name = label(name), sectors.isMultiple(of: sectorsPerBlock),
              ((60 << 20)...(1_024 << 20)).contains(Int(sectors) * 512),
              files.count <= DiskImageInput.maximumFiles else { throw FileOperationFailure.invalidRequest }
        try validateNames(files.map(\.name), caseSensitive: caseSensitive)
        let geometry = Geometry(total: Int(sectors / sectorsPerBlock))
        let ordered = files.sorted {
            let lhs = caseSensitive ? $0.name : $0.name.lowercased()
            let rhs = caseSensitive ? $1.name : $1.name.lowercased()
            return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
        let sizes = try ordered.map { file in
            try check()
            return (file.name, file.data.count)
        }
        guard let (placements, nextFree) = place(sizes, geometry: geometry) else {
            throw FileOperationFailure.invalidRequest
        }
        let modified = timestamp(now.timeIntervalSince1970)
        let created = timestamp(now.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: now)))
        let id = withUnsafeBytes(of: volumeID.uuid) { Data($0.prefix(8)) }
        let header = volumeHeader(geometry, nextFree: nextFree, fileCount: placements.count, caseSensitive: caseSensitive,
                                  created: created, modified: modified, id: id)
        func region(block: Int, bytes: Data) -> Extent {
            .init(sector: UInt64(block) * UInt64(sectorsPerBlock), bytes: bytes)
        }
        let metadata: [Extent] = [
            .init(sector: 2, bytes: header),
            region(block: bitmapStart, bytes: allocationBitmap(geometry, nextFree: nextFree)),
            region(block: geometry.extents, bytes: treeHeader(nodes: extentNodes, records: 0, compare: 0)),
            region(block: geometry.catalog, bytes: catalogHeader(fileCount: placements.count, caseSensitive: caseSensitive)),
            region(block: geometry.catalog + 1, bytes: try catalogLeaf(name: name, date: modified, files: placements)),
            .init(sector: UInt64(sectors - 2), bytes: header),
        ]
        return metadata + zip(placements, ordered).compactMap { placement, file in
            placement.blocks > 0 ? region(block: placement.firstBlock, bytes: file.data) : nil
        }
    }

    private static func place(_ files: [(String, Int)], geometry: Geometry) -> ([Placement], Int)? {
        var nextFree = geometry.firstDataBlock
        var placements: [Placement] = []
        for (name, bytes) in files {
            guard (0...(geometry.total * blockBytes)).contains(bytes) else { return nil }
            let blocks = (bytes + blockBytes - 1) / blockBytes
            guard blocks < geometry.total - 1 - nextFree else { return nil }
            placements.append(.init(id: firstUserCNID + UInt32(placements.count), name: Array(name.utf16),
                firstBlock: blocks == 0 ? 0 : nextFree, blocks: blocks, byteCount: bytes))
            nextFree += blocks
        }
        return (placements, nextFree)
    }

    private static func volumeHeader(_ geometry: Geometry, nextFree: Int, fileCount: Int, caseSensitive: Bool,
                                     created: UInt32, modified: UInt32, id: Data) -> Data {
        var header = Data(count: 512)
        header.writeBigEndian(caseSensitive ? UInt16(0x4858) : UInt16(0x482b), at: 0)
        header.writeBigEndian(caseSensitive ? UInt16(5) : UInt16(4), at: 2)
        header.writeBigEndian(UInt32(1 << 8), at: 4) // Cleanly unmounted
        header.replaceSubrange(8..<12, with: (fileCount == 0 ? "Trv1" : "Trv2").utf8)
        header.writeBigEndian(created, at: 16)
        header.writeBigEndian(modified, at: 20)
        header.writeBigEndian(UInt32(fileCount), at: 32)
        header.writeBigEndian(UInt32(blockBytes), at: 40)
        header.writeBigEndian(UInt32(geometry.total), at: 44)
        header.writeBigEndian(UInt32(geometry.total - nextFree - 1), at: 48)
        header.writeBigEndian(UInt32(nextFree), at: 52)
        header.writeBigEndian(UInt32(blockBytes), at: 56)
        header.writeBigEndian(UInt32(blockBytes), at: 60)
        header.writeBigEndian(firstUserCNID + UInt32(fileCount), at: 64)
        header.writeBigEndian(UInt32(1), at: 68)
        header.writeBigEndian(UInt64(1), at: 72) // MacRoman encoding bitmap
        header.replaceSubrange(104..<112, with: id)

        func fork(at offset: Int, firstBlock: Int, blocks: Int) {
            header.writeBigEndian(UInt64(blocks * blockBytes), at: offset)
            header.writeBigEndian(UInt32(blocks * blockBytes), at: offset + 8)
            header.writeBigEndian(UInt32(blocks), at: offset + 12)
            header.writeBigEndian(UInt32(firstBlock), at: offset + 16)
            header.writeBigEndian(UInt32(blocks), at: offset + 20)
        }
        fork(at: 112, firstBlock: bitmapStart, blocks: geometry.mapBlocks)
        fork(at: 192, firstBlock: geometry.extents, blocks: extentNodes)
        fork(at: 272, firstBlock: geometry.catalog, blocks: catalogNodes)
        return header
    }

    private static func allocationBitmap(_ geometry: Geometry, nextFree: Int) -> Data {
        var bitmap = Data(count: geometry.mapBlocks * blockBytes)
        for index in 0..<nextFree {
            bitmap[index / 8] |= UInt8(0x80) >> (index % 8)
        }
        bitmap[(geometry.total - 1) / 8] |= UInt8(0x80) >> ((geometry.total - 1) % 8)
        return bitmap
    }

    private static func timestamp(_ unixTime: Double) -> UInt32 {
        UInt32(max(0, min(Double(UInt32.max), unixTime + dateEpochOffset)))
    }

    private static func catalogHeader(fileCount: Int, caseSensitive: Bool) -> Data {
        treeHeader(nodes: catalogNodes, records: 2 + 2 * fileCount, compare: caseSensitive ? 0xbc : 0xcf)
    }

    private static func treeHeader(nodes: Int, records: Int, compare: UInt8) -> Data {
        var node = Data(count: blockBytes)
        node[8] = 1 // BTHeaderNode
        node.writeBigEndian(UInt16(3), at: 10)
        let leaf = records != 0
        let leafNode: UInt32 = leaf ? 1 : 0
        node.writeBigEndian(UInt16(leafNode), at: 14)
        node.writeBigEndian(leafNode, at: 16) // Root
        node.writeBigEndian(UInt32(records), at: 20)
        node.writeBigEndian(leafNode, at: 24)
        node.writeBigEndian(leafNode, at: 28)
        node.writeBigEndian(UInt16(blockBytes), at: 32)
        node.writeBigEndian(leaf ? UInt16(516) : 10, at: 34)
        node.writeBigEndian(UInt32(nodes), at: 36)
        node.writeBigEndian(UInt32(nodes - (leaf ? 2 : 1)), at: 40)
        node.writeBigEndian(UInt32(nodes * blockBytes), at: 46)
        node[51] = compare
        node.writeBigEndian(leaf ? UInt32(6) : 2, at: 52)
        node[248] = leaf ? 0xc0 : 0x80
        writeOffsets([14, 120, 248, blockBytes - 8], in: &node)
        return node
    }

    private static func catalogLeaf(name: String, date: UInt32, files: [Placement]) throws -> Data {
        let parent: UInt32 = 1, root: UInt32 = 2
        let label = Array(name.utf16)
        var folder = Data(count: folderRecordBytes)
        folder.writeBigEndian(UInt16(1), at: 0)
        folder.writeBigEndian(UInt32(files.count), at: 4)
        folder.writeBigEndian(root, at: 8)
        for offset in stride(from: 12, through: 24, by: 4) { folder.writeBigEndian(date, at: offset) }
        folder.writeBigEndian(UInt16(S_IFDIR | 0o755), at: 42)

        var folderEntry = catalogKey(parent: parent, name: label)
        folderEntry.append(folder)
        var records = [
            folderEntry,
            thread(id: root, parent: parent, name: label, type: 3)
        ]
        records.append(contentsOf: files.map { fileRecord($0, parent: root, date: date) })
        records.append(contentsOf: files.map { thread(id: $0.id, parent: root, name: $0.name, type: 4) })
        var node = Data(count: blockBytes)
        node[8] = 0xff // BTLeafNode
        node[9] = 1
        node.writeBigEndian(UInt16(records.count), at: 10)
        var offsets = [nodeDescriptorBytes]
        let offsetTable = blockBytes - 2 * (records.count + 1)
        var position = nodeDescriptorBytes
        for record in records {
            let end = position + record.count
            guard end <= offsetTable else { throw FileOperationFailure.invalidRequest }
            node.replaceSubrange(position..<end, with: record)
            position = end
            offsets.append(position)
        }
        writeOffsets(offsets, in: &node)
        return node
    }

    private static func fileRecord(_ file: Placement, parent: UInt32, date: UInt32) -> Data {
        var record = Data(count: fileRecordBytes)
        record.writeBigEndian(UInt16(2), at: 0)
        record.writeBigEndian(UInt16(2), at: 2) // Thread exists
        record.writeBigEndian(file.id, at: 8)
        for offset in stride(from: 12, through: 24, by: 4) { record.writeBigEndian(date, at: offset) }
        record.writeBigEndian(UInt16(S_IFREG | 0o644), at: 42)
        let dataFork = 88
        record.writeBigEndian(UInt64(file.byteCount), at: dataFork)
        if file.blocks > 0 {
            record.writeBigEndian(UInt32(blockBytes), at: dataFork + 8)
            record.writeBigEndian(UInt32(file.blocks), at: dataFork + 12)
            record.writeBigEndian(UInt32(file.firstBlock), at: dataFork + 16)
            record.writeBigEndian(UInt32(file.blocks), at: dataFork + 20)
        }
        var entry = catalogKey(parent: parent, name: file.name)
        entry.append(record)
        return entry
    }

    private static func thread(id: UInt32, parent: UInt32, name: [UInt16], type: UInt16) -> Data {
        var record = Data(count: 10 + 2 * name.count)
        record.writeBigEndian(type, at: 0)
        record.writeBigEndian(parent, at: 4)
        writeName(name, in: &record, at: 8)
        var entry = catalogKey(parent: id, name: [])
        entry.append(record)
        return entry
    }

    private static func catalogKey(parent: UInt32, name: [UInt16]) -> Data {
        var key = Data(count: catalogKeyBytes(name.count))
        key.writeBigEndian(UInt16(6 + 2 * name.count), at: 0)
        key.writeBigEndian(parent, at: 2)
        writeName(name, in: &key, at: 6)
        return key
    }

    private static func writeName(_ name: [UInt16], in record: inout Data, at start: Int) {
        record.writeBigEndian(UInt16(name.count), at: start)
        for (index, unit) in name.enumerated() {
            record.writeBigEndian(unit, at: start + 2 + 2 * index)
        }
    }

    private static func writeOffsets(_ offsets: [Int], in node: inout Data) {
        for (index, offset) in offsets.enumerated() {
            node.writeBigEndian(UInt16(offset), at: blockBytes - 2 * (index + 1))
        }
    }

    package struct LabelSlot: Equatable, Sendable {
        package let name: String
        package var fileCount: Int { files.count }
        package let partition: Range<UInt64>
        fileprivate let date: UInt32
        fileprivate let files: [Placement]
        fileprivate let offset: UInt64
        fileprivate let leaf: Data

        package func replacement(with proposed: String) throws -> DiskImageCopyLayout.Replacement {
            guard let label = HFSImageVolume.label(proposed) else { throw FileOperationFailure.invalidRequest }
            return .init(offset: offset, expecting: leaf, bytes: try catalogLeaf(name: label, date: date, files: files))
        }
    }

    /// Admit only the exact clean, flat single-leaf layout emitted by Traverse.
    /// The marker alone does not establish format, allocation, or catalog identity.
    package static func inspectLabel(in range: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> LabelSlot? {
        let base = range.lowerBound, bytes = range.upperBound - base
        guard ((60 << 20)...(1_024 << 20)).contains(bytes), base.isMultiple(of: UInt64(blockBytes)),
              bytes.isMultiple(of: UInt64(blockBytes)) else { return nil }
        let header = try read(base + 1_024, 512)
        guard header.count == 512 else { return nil }
        let caseSensitive: Bool
        switch header.hfsInteger(at: 0, as: UInt32.self) {
        case 0x482b_0004: caseSensitive = false
        case 0x4858_0005: caseSensitive = true
        default: return nil
        }
        let count = Int(header.hfsInteger(at: 32, as: UInt32.self))
        guard count <= DiskImageInput.maximumFiles,
              header[8..<12].elementsEqual((count == 0 ? "Trv1" : "Trv2").utf8),
              try read(range.upperBound - 1_024, 512) == header else { return nil }
        let geometry = Geometry(total: Int(bytes) / blockBytes)
        func blockOffset(_ block: Int) -> UInt64 { base + UInt64(block * blockBytes) }
        let offset = blockOffset(geometry.catalog + 1)
        let leaf = try read(offset, blockBytes)
        guard let (name, entries) = catalogEntries(in: leaf, fileCount: count),
              let (files, nextFree) = place(entries, geometry: geometry) else { return nil }
        let names = entries.map { $0.0 }
        do { try validateNames(names, caseSensitive: caseSensitive) }
        catch { return nil }
        let order = caseSensitive ? names : names.map { $0.lowercased() }
        guard zip(order, order.dropFirst()).allSatisfy({ $0.utf8.lexicographicallyPrecedes($1.utf8) }) else { return nil }
        let created = header.hfsInteger(at: 16, as: UInt32.self)
        let modified = header.hfsInteger(at: 20, as: UInt32.self)
        guard header == volumeHeader(geometry, nextFree: nextFree, fileCount: count, caseSensitive: caseSensitive,
                                     created: created, modified: modified, id: Data(header[104..<112])),
              try leaf == catalogLeaf(name: name, date: modified, files: files),
              try read(blockOffset(geometry.catalog), blockBytes) == catalogHeader(fileCount: count, caseSensitive: caseSensitive),
              try read(blockOffset(geometry.extents), blockBytes) == treeHeader(nodes: extentNodes, records: 0, compare: 0),
              try read(blockOffset(bitmapStart), geometry.mapBlocks * blockBytes) == allocationBitmap(geometry, nextFree: nextFree)
        else { return nil }
        return .init(name: name, partition: range, date: modified, files: files, offset: offset, leaf: leaf)
    }

    private static func catalogEntries(in leaf: Data, fileCount: Int) -> (String, [(String, Int)])? {
        let records = 2 + 2 * fileCount
        guard leaf.count == blockBytes, leaf.hfsInteger(at: 10, as: UInt16.self) == UInt16(records) else { return nil }
        let offsets = (0...records).map { Int(leaf.hfsInteger(at: blockBytes - 2 * ($0 + 1), as: UInt16.self)) }
        guard offsets.first == nodeDescriptorBytes, offsets[records] <= blockBytes - 2 * (records + 1),
              zip(offsets, offsets.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }

        func key(_ index: Int, parent: UInt32, body: Int) -> (name: String, bodyStart: Int)? {
            let start = offsets[index], end = offsets[index + 1]
            guard end - start >= catalogKeyBytes(1) + body, leaf.hfsInteger(at: start + 2, as: UInt32.self) == parent else { return nil }
            let count = Int(leaf.hfsInteger(at: start + 6, as: UInt16.self))
            let keyBytes = catalogKeyBytes(count)
            guard (1...255).contains(count), keyBytes == end - start - body,
                  leaf.hfsInteger(at: start, as: UInt16.self) == UInt16(keyBytes - 2) else { return nil }
            let units = (0..<count).map { leaf.hfsInteger(at: start + 8 + 2 * $0, as: UInt16.self) }
            guard units.allSatisfy({ (32...126).contains($0) }) else { return nil }
            return (String(decoding: units, as: UTF16.self), start + keyBytes)
        }

        guard let root = key(0, parent: 1, body: folderRecordBytes), label(root.name) == root.name else { return nil }
        var files: [(String, Int)] = []
        for index in 2..<(2 + fileCount) {
            guard let item = key(index, parent: 2, body: fileRecordBytes),
                  let length = Int(exactly: leaf.hfsInteger(at: item.bodyStart + 88, as: UInt64.self)) else { return nil }
            files.append((item.name, length))
        }
        // The exact rebuilt leaf also verifies every file and folder thread.
        return (root.name, files)
    }
}

private extension Data {
    func hfsInteger<T: FixedWidthInteger>(at offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
