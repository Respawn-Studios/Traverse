import CryptoKit
@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// A bounded read of the exFAT allocation records and label in a checked
/// image extent. No ordinary directory is opened and no file body is read.
struct ExFATRootDirectory {
    let fat: UInt64
    let heap: UInt64
    let clusterBytes: Int
    let clusterCount: UInt64

    struct EntrySlot: Equatable, Sendable {
        let offset: UInt64
        let bytes: Data
    }

    struct FlatAllocation: Equatable, Sendable {
        let bitmapEntry: EntrySlot
        let bitmap: Data
        let bitmapChain: [UInt64]
        let highestCluster: UInt64
        let fileCount: Int
        let metadataDigest: Data
        let retainedDirectoryDigest: Data
    }

    private enum TrackedChain: Equatable { case directory, bitmap }

    private struct SystemEntry {
        let start: UInt64
        let length: UInt64
        let checksum: UInt32
    }

    func inspect(root: UInt64, remaining: inout Int, reportingLabel: ((EntrySlot) -> Void)? = nil,
                 reportingFlatAllocation: ((FlatAllocation) -> Void)? = nil,
                 read: (UInt64, Int) throws -> Data) throws
        -> RawDiskImageLayout.ExFATBootRecord.RootMetadata? {
        var seen = Set<UInt64>()
        var directoryAddresses: [UInt64] = [], bitmapChain: [UInt64] = []
        func readChain(start: UInt64, length: Int?, maximum: Int, tracking: TrackedChain? = nil) throws -> Data? {
            var result = Data(), cluster = start, blocks = 0
            while blocks < 512, (2...clusterCount + 1).contains(cluster), seen.insert(cluster).inserted {
                try Task.checkCancellation()
                let amount = length.map { min(clusterBytes, $0 - result.count) } ?? clusterBytes
                guard amount > 0, amount <= maximum - result.count, amount + 4 <= remaining else { return nil }
                remaining -= amount + 4
                let address = heap + (cluster - 2) * UInt64(clusterBytes)
                let data = try read(address, amount)
                let link = try read(fat + cluster * 4, 4)
                guard data.count == amount, link.count == 4 else { return nil }
                if tracking == .directory { directoryAddresses.append(address) }
                if tracking == .bitmap { bitmapChain.append(cluster) }
                result.append(data)
                let next = link.exFATField(0, as: UInt32.self)
                if next == .max { return length.map { $0 == result.count } == false ? nil : result }
                cluster = UInt64(next)
                blocks += 1
            }
            return nil
        }

        let maximumBitmap = 1 << 20, maximumUpcase = 128 << 10
        let expectedBitmap = (clusterCount + 7) / 8
        guard expectedBitmap <= UInt64(maximumBitmap),
              let directory = try readChain(start: root, length: nil, maximum: 128 << 10,
                tracking: reportingLabel != nil || reportingFlatAllocation != nil ? .directory : nil),
              let records = Self.records(in: directory), records.bitmap.length == expectedBitmap,
              (2...UInt64(maximumUpcase)).contains(records.upcase.length), records.upcase.length.isMultiple(of: 2),
              let bitmap = try readChain(start: records.bitmap.start, length: Int(expectedBitmap), maximum: maximumBitmap,
                tracking: reportingFlatAllocation == nil ? nil : .bitmap),
              let upcase = try readChain(start: records.upcase.start, length: Int(records.upcase.length), maximum: maximumUpcase),
              Self.validUpcase(upcase, checksum: records.upcase.checksum) else { return nil }

        guard seen.allSatisfy({ cluster in
            let index = Int(cluster - 2)
            return bitmap[index / 8] & (UInt8(1) << (index % 8)) != 0
        }) else { return nil }
        var allocated = 0
        for index in bitmap.indices {
            if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
            let bitCount = min(8, Int(clusterCount) - index * 8)
            let mask = UInt8.max >> (8 - bitCount)
            allocated += (bitmap[index] & mask).nonzeroBitCount
        }
        if let reportingLabel, let label = records.labelOffset {
            let cluster = label / clusterBytes, within = label % clusterBytes
            let entry = directory.subdata(in: label..<(label + 32))
            if directoryAddresses.indices.contains(cluster), within + 32 <= clusterBytes,
               entry[24..<32].allSatisfy({ $0 == 0 }) {
                reportingLabel(.init(offset: directoryAddresses[cluster] + UInt64(within), bytes: entry))
            }
        }
        if let reportingFlatAllocation {
            let tableBytes = (clusterCount + 2) * 4
            guard tableBytes <= 8 << 20 else { return nil }
            let table = try read(fat, Int(tableBytes))
            guard table.count == Int(tableBytes), table.exFATField(0, as: UInt32.self) == 0xffff_fff8,
                  table.exFATField(4, as: UInt32.self) == .max,
                  let files = try flatFileCount(in: directory, systemClusters: seen, bitmap: bitmap, table: table),
                  let last = bitmap.lastIndex(where: { $0 != 0 }) else { return nil }
            let slot = records.bitmapOffset
            let address = directoryAddresses[slot / clusterBytes] + UInt64(slot % clusterBytes)
            let entry = directory.subdata(in: slot..<(slot + 32))
            let highest = UInt64(last * 8 + 9 - bitmap[last].leadingZeroBitCount)
            var digest = SHA256()
            for data in [directory, table, bitmap] { digest.update(data: data) }
            var retained = directory
            retained.resetBytes(in: (slot + 24)..<(slot + 32))
            var retainedDigest = SHA256()
            retainedDigest.update(data: retained)
            retainedDigest.update(data: upcase)
            reportingFlatAllocation(.init(bitmapEntry: .init(offset: address, bytes: entry), bitmap: bitmap,
                bitmapChain: bitmapChain, highestCluster: highest, fileCount: files,
                metadataDigest: Data(digest.finalize()), retainedDirectoryDigest: Data(retainedDigest.finalize())))
        }
        return .init(volumeLabel: records.label, allocatedClusters: UInt64(allocated),
                     freeBytes: (clusterCount - UInt64(allocated)) * UInt64(clusterBytes))
    }

    private static func records(in directory: Data)
        -> (label: String?, labelOffset: Int?, bitmap: SystemEntry, bitmapOffset: Int, upcase: SystemEntry)? {
        var bitmap: SystemEntry?, table: SystemEntry?, label: String?, labelOffset: Int?, bitmapOffset: Int?
        var offset = 0
        while offset < directory.count, directory[offset] != 0 {
            let type = directory[offset]
            if type & 0x80 == 0 { offset += 32; continue }
            switch type {
            case 0x81, 0x82:
                let entry = SystemEntry(start: UInt64(directory.exFATField(offset + 20, as: UInt32.self)),
                    length: directory.exFATField(offset + 24, as: UInt64.self),
                    checksum: directory.exFATField(offset + 4, as: UInt32.self))
                if type == 0x81 {
                    guard bitmap == nil, directory[offset + 1] & 1 == 0 else { return nil }
                    bitmap = entry
                    bitmapOffset = offset
                } else {
                    guard table == nil else { return nil }
                    table = entry
                }
            case 0x83:
                let count = Int(directory[offset + 1])
                guard labelOffset == nil, count <= 11 else { return nil }
                labelOffset = offset
                if count > 0 {
                    let units = (0..<count).map { directory.exFATField(offset + 2 + 2 * $0, as: UInt16.self) }
                    let name = String(decoding: units, as: UTF16.self)
                    guard name.utf16.elementsEqual(units),
                          BlankDiskImageOptions.supportsExFATLabel(name) else { return nil }
                    label = name
                }
            case 0x85:
                let secondaries = Int(directory[offset + 1])
                let end = offset + secondaries * 32
                guard secondaries >= 2, end < directory.count,
                      stride(from: offset + 32, through: end, by: 32).allSatisfy({ directory[$0] & 0xc0 == 0xc0 }) else { return nil }
                offset = end
            case _ where type & 0x60 == 0x20: break // A benign primary entry.
            default: return nil
            }
            offset += 32
        }
        guard let bitmap, let bitmapOffset, let table else { return nil }
        return (label, labelOffset, bitmap, bitmapOffset, table)
    }

    /// Prove that a flat directory accounts for every used allocation bit.
    /// Files can use contiguous clusters or an exact bounded FAT chain.
    private func flatFileCount(in directory: Data, systemClusters: Set<UInt64>, bitmap: Data, table: Data) throws -> Int? {
        var claimed = Data(count: bitmap.count)
        func claim(_ cluster: UInt64) -> Bool {
            guard (2...clusterCount + 1).contains(cluster) else { return false }
            let index = Int(cluster - 2), byte = index / 8, mask = UInt8(1) << (index % 8)
            guard bitmap[byte] & mask != 0, claimed[byte] & mask == 0 else { return false }
            claimed[byte] |= mask
            return true
        }
        guard systemClusters.allSatisfy(claim) else { return nil }
        var offset = 0, files = 0
        while offset < directory.count, directory[offset] != 0 {
            try Task.checkCancellation()
            let kind = directory[offset]
            if kind & 0x80 == 0 || [0x81, 0x82, 0x83].contains(kind) { offset += 32; continue }
            let secondaryCount = Int(directory[offset + 1]), stream = offset + 32
            let end = stream + secondaryCount * 32
            guard kind == 0x85, (2...18).contains(secondaryCount), end <= directory.count,
                  directory.exFATField(offset + 4, as: UInt16.self) & 0x10 == 0,
                  directory[stream] == 0xc0, [1, 3].contains(directory[stream + 1]),
                  (1...255).contains(Int(directory[stream + 3])),
                  (Int(directory[stream + 3]) + 14) / 15 == secondaryCount - 1,
                  stride(from: stream + 32, to: end, by: 32).allSatisfy({ directory[$0] == 0xc1 }) else { return nil }
            var checksum: UInt16 = 0
            for index in offset..<end where index != offset + 2 && index != offset + 3 {
                checksum = ((checksum >> 1) | (checksum << 15)) &+ UInt16(directory[index])
            }
            guard checksum == directory.exFATField(offset + 2, as: UInt16.self) else { return nil }
            let length = directory.exFATField(stream + 24, as: UInt64.self)
            let validLength = directory.exFATField(stream + 8, as: UInt64.self)
            var cluster = UInt64(directory.exFATField(stream + 20, as: UInt32.self))
            let unit = UInt64(clusterBytes), contiguous = directory[stream + 1] & 2 != 0
            guard validLength <= length, length <= clusterCount * unit, length != 0 || cluster == 0 else { return nil }
            let used = (length + unit - 1) / unit
            for index in 0..<used {
                if index.isMultiple(of: 2_048) { try Task.checkCancellation() }
                guard claim(cluster) else { return nil }
                if contiguous { cluster += 1 }
                else {
                    cluster = UInt64(table.exFATField(Int(cluster) * 4, as: UInt32.self))
                    guard (index + 1 == used) == (cluster == UInt64(UInt32.max)) else { return nil }
                }
            }
            files += 1
            offset = end
        }
        return claimed == bitmap ? files : nil
    }

    private static func validUpcase(_ bytes: Data, checksum: UInt32) -> Bool {
        let observed = bytes.reduce(UInt32.zero) { (($0 >> 1) | ($0 << 31)) &+ UInt32($1) }
        guard observed == checksum else { return false }
        func ascii(_ index: Int) -> UInt16 { UInt16((97...122).contains(index) ? index - 32 : index) }
        if bytes.count == 65_536 * 2 {
            return (0..<128).allSatisfy { bytes.exFATField(2 * $0, as: UInt16.self) == ascii($0) }
        }
        var offset = 0, index = 0
        while offset < bytes.count, index < 65_536 {
            let unit = bytes.exFATField(offset, as: UInt16.self)
            offset += 2
            if unit == .max, index != 0xffff {
                guard offset + 2 <= bytes.count else { return false }
                let run = Int(bytes.exFATField(offset, as: UInt16.self))
                guard run > 0, run <= 65_536 - index else { return false }
                let end = min(128, index + run)
                if index < end, (index..<end).contains(where: { ascii($0) != UInt16($0) }) { return false }
                index += run
                offset += 2
            } else {
                if index < 128, unit != ascii(index) { return false }
                index += 1
            }
        }
        return index == 65_536 && offset == bytes.count
    }
}

extension Data {
    func exFATField<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    mutating func writeExFATField<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
