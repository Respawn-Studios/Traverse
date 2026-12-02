import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct FATVolumeResize: Sendable, CustomReflectable {
        enum Volume: Sendable { case fat16(FAT16ResizeSource), fat32(FAT32VolumeResize) }
        let volume: Volume
        let direction: FAT32VolumeResize.Direction

        public let sizesMiB: ClosedRange<Int>
        public var byteCount: UInt64 {
            switch volume {
            case .fat16(let source): source.record.capacity
            case .fat32(let source): source.byteCount
            }
        }
        public var formatName: String {
            switch volume {
            case .fat16: "FAT16"
            case .fat32: "FAT32"
            }
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            switch volume {
            case .fat32(let source):
                return try await source.prepareCopy(of: row, sizeMiB: sizeMiB, named: name, observing: selection,
                    excluding: roots, using: operations)
            case .fat16(let source):
                guard RawDiskImageLayout.supportsFATVolumeResize(row), row.byteCount == Int64(byteCount), sizesMiB.contains(sizeMiB)
                else { throw FileOperationFailure.invalidRequest }
                let target = UInt64(sizeMiB) << 20
                do {
                    return try await operations.prepareDiskImageCopy(row, named: name, observing: selection,
                        chosenCloudRoots: roots, checkingOutput: { descriptor, bytes, check in
                            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                                try check()
                                return try RawDiskImageLayout.read(descriptor, offset: offset, length: length)
                            }
                            let result = try FAT16ResizeSource.read(byteCount: bytes, read: read)
                            guard bytes == target,
                                  try source.preservesVolume(in: result, direction: direction == .grow ? .grow : .shrink) else {
                                throw FileOperationFailure.copyContentMismatch
                            }
                            if direction == .grow { try source.requireZeroPartialCluster(read: read) }
                        }, checkingLayout: { descriptor, bytes, check in
                            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                                try check()
                                return try RawDiskImageLayout.read(descriptor, offset: offset, length: length)
                            }
                            guard try FAT16ResizeSource.read(byteCount: UInt64(bytes), read: read) == source else {
                                throw FileOperationFailure.sourceChanged
                            }
                            if direction == .grow {
                                let boot = try source.growing(to: target, read: read)
                                return DiskImageCopyLayout(range: 0..<source.record.capacity, outputByteCount: target,
                                    replacements: [.init(offset: 0, expecting: source.boot, bytes: boot)])
                            }
                            let shrink = try source.shrinking(to: target)
                            return DiskImageCopyLayout(range: 0..<target,
                                replacements: [.init(offset: 0, expecting: source.boot, bytes: shrink.boot)],
                                partitionSource: .trimVolumeTail(target..<source.record.capacity))
                        })
                } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
                catch ResidentLocalFileSource.Failure.unavailable, ResidentLocalFileSource.Failure.tooLarge, Failure.unsupported {
                    throw FileOperationFailure.unsupported
                } catch is Failure { throw FileOperationFailure.sourceChanged }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsFATVolumeResize(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(3 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }
}

/// FAT16 keeps its fixed root directory and mirrored table at the same sectors.
/// A resized copy changes only the sector count in the volume. Growth uses
/// existing free table entries and zero data sectors at the end.
struct FAT16ResizeSource: Equatable, Sendable {
    typealias Failure = RawDiskImageLayout.Failure
    let record: RawDiskImageLayout.FATBootRecord
    let boot: Data
    let tableDigest: Data
    let firstDataSector: Int
    let sectorsPerCluster: Int
    let clusterCount: Int
    let highestAllocated: Int
    let growthClusterLimit: Int

    static func read(byteCount: UInt64, inspected: RawDiskImageLayout? = nil, read: (UInt64, Int) throws -> Data) throws -> Self {
        guard (UInt64(3 << 20)...UInt64(1 << 30)).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        let image = try inspected ?? RawDiskImageLayout.readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard image.imageFormat == .raw, image.scheme == .volumeOnly, image.logicalSectorBytes == 512,
              image.opticalVolume == nil, !image.hasUnverifiedEmbeddedMap, image.partitions.count == 1,
              let record = image.partitions.first?.fat16BootRecord else {
            throw Failure.unsupported
        }
        return try readVolume(record, byteCount: byteCount, startingLBA: 0, read: read)
    }

    static func readPartition(_ partition: RawDiskImageLayout.Partition, sector: Int,
                              read: (UInt64, Int) throws -> Data) throws -> Self {
        let start = partition.bytes.lowerBound, bytes = partition.bytes.upperBound - start
        guard [.fat16, .basicData].contains(partition.kind), sector == 512, start > 0, start.isMultiple(of: 512),
              let record = partition.fat16BootRecord else { throw Failure.unsupported }
        return try readVolume(record, byteCount: bytes, startingLBA: start / 512) { offset, length in
            guard offset <= bytes, length >= 0, UInt64(length) <= bytes - offset else { throw Failure.invalidLayout }
            return try read(start + offset, length)
        }
    }

    private static func readVolume(_ record: RawDiskImageLayout.FATBootRecord, byteCount: UInt64, startingLBA: UInt64,
                                   read: (UInt64, Int) throws -> Data) throws -> Self {
        guard (UInt64(3 << 20)...UInt64(1 << 30)).contains(byteCount), byteCount.isMultiple(of: 512),
              record.capacity == byteCount, let allocation = record.allocation, allocation.checkedMirror,
              allocation.badClusters == 0 else { throw Failure.unsupported }
        let boot = try read(0, 512)
        guard boot.count == 512, boot[16] == 2, [0, startingLBA].contains(UInt64(boot.shrinkField(28, as: UInt32.self))) else {
            throw Failure.unsupported
        }
        let cluster = Int(boot[13]), reserved = Int(boot.shrinkField(14, as: UInt16.self))
        let rootBytes = Int(boot.shrinkField(17, as: UInt16.self)) * 32
        let fatBytes = Int(boot.shrinkField(22, as: UInt16.self)) * 512
        let firstData = reserved + 2 * fatBytes / 512 + rootBytes / 512
        let sectors = Int(byteCount / 512)
        guard (512...(256 << 10)).contains(fatBytes), sectorGeometryIsValid(cluster: cluster, rootBytes: rootBytes,
              reserved: reserved, firstData: firstData, total: sectors, record: record) else { throw Failure.invalidLayout }
        let clusters = (sectors - firstData) / cluster
        let firstFAT = UInt64(reserved * 512)
        let table = try read(firstFAT, fatBytes)
        guard table.count == fatBytes, try read(firstFAT + UInt64(fatBytes), fatBytes) == table else {
            throw Failure.invalidLayout
        }
        try RawDiskImageLayout.checkFATChainTopology(table, clusters: clusters, isFAT32: false, root: nil)
        let highest = try (2...clusters + 1).last { number in
            if number.isMultiple(of: 2_048) { try Task.checkCancellation() }
            return table.shrinkField(number * 2, as: UInt16.self) != 0
        } ?? 1
        // The topology check above already proved the entire padding zero.
        let growthLimit = min(0xffee, table.count / 2 - 2)
        return .init(record: record, boot: boot, tableDigest: Data(SHA256.hash(data: table)), firstDataSector: firstData,
            sectorsPerCluster: cluster, clusterCount: clusters, highestAllocated: highest, growthClusterLimit: growthLimit)
    }

    private static func sectorGeometryIsValid(cluster: Int, rootBytes: Int, reserved: Int, firstData: Int,
                                              total: Int, record: RawDiskImageLayout.FATBootRecord) -> Bool {
        cluster > 0 && cluster.nonzeroBitCount == 1 && cluster * 512 == record.clusterBytes
            && rootBytes > 0 && rootBytes.isMultiple(of: 512) && reserved > 0 && firstData < total
            && (4_085...0xffee).contains((total - firstData) / cluster)
    }

    func sizes() throws -> ClosedRange<Int> {
        // Keep the same format margin as Traverse's FAT16 formatter.
        let minimumSectors = firstDataSector + max(4_101, highestAllocated - 1) * sectorsPerCluster
        let maximumSectors = firstDataSector + clusterCount * sectorsPerCluster - 1
        let minimum = (minimumSectors + 2_047) / 2_048
        let maximum = maximumSectors / 2_048
        guard minimum <= maximum else { throw Failure.unsupported }
        return minimum...maximum
    }

    func shrinking(to target: UInt64) throws -> (boot: Data, freeBytes: UInt64) {
        try resizing(to: target, direction: .shrink)
    }

    func growthSizes(within bytes: UInt64) -> ClosedRange<Int>? {
        guard clusterCount < growthClusterLimit else { return nil }
        let firstLarger = firstDataSector + (clusterCount + 1) * sectorsPerCluster
        let lastLarger = firstDataSector + (growthClusterLimit + 1) * sectorsPerCluster - 1
        let fieldLimit = boot.shrinkField(19, as: UInt16.self) == 0 ? (1 << 30) / 512 : Int(UInt16.max)
        let lower = (firstLarger + 2_047) / 2_048
        let upper = min(lastLarger, fieldLimit, Int(min(bytes, 1 << 30) / 512)) / 2_048
        return lower <= upper ? lower...upper : nil
    }

    func growing(to target: UInt64, read: (UInt64, Int) throws -> Data) throws -> Data {
        let resized = try resizing(to: target, direction: .grow)
        try requireZeroPartialCluster(read: read)
        return resized.boot
    }

    func requireZeroPartialCluster(read: (UInt64, Int) throws -> Data) throws {
        let end = UInt64(firstDataSector + clusterCount * sectorsPerCluster) * 512
        let remaining = Int(record.capacity - end)
        if remaining > 0 {
            let tail = try read(end, remaining)
            guard tail.count == remaining, tail.allSatisfy({ $0 == 0 }) else {
                throw FileOperationFailure.sourceChanged
            }
        }
    }

    private func resizing(to target: UInt64, direction: RawDiskImageLayout.ExFATVolumeResize.Direction) throws
        -> (boot: Data, freeBytes: UInt64) {
        guard target <= 1 << 30, target.isMultiple(of: 512), let free = record.allocation?.freeBytes else { throw Failure.unsupported }
        let sectors = Int(target / 512)
        guard sectors > firstDataSector else { throw Failure.unsupported }
        let resized = (sectors - firstDataSector) / sectorsPerCluster
        let freeBytes: UInt64
        switch direction {
        case .shrink:
            guard target < record.capacity, resized >= 4_101, highestAllocated <= resized + 1, resized < clusterCount else {
                throw Failure.unsupported
            }
            let removed = UInt64((clusterCount - resized) * record.clusterBytes)
            guard removed <= free else { throw Failure.invalidLayout }
            freeBytes = free - removed
        case .grow:
            guard target > record.capacity, resized > clusterCount, resized <= growthClusterLimit else { throw Failure.unsupported }
            freeBytes = free + UInt64((resized - clusterCount) * record.clusterBytes)
        }
        var changed = boot
        if boot.shrinkField(19, as: UInt16.self) == 0 {
            changed.setShrinkField(UInt32(sectors), at: 32)
        } else {
            guard let narrow = UInt16(exactly: sectors) else { throw Failure.invalidLayout }
            changed.setShrinkField(narrow, at: 19)
        }
        return (changed, freeBytes)
    }

    func preservesVolume(in result: Self, direction: RawDiskImageLayout.ExFATVolumeResize.Direction = .shrink) throws -> Bool {
        let expected = try resizing(to: result.record.capacity, direction: direction)
        return result.boot == expected.boot && result.tableDigest == tableDigest
            && result.record.clusterBytes == record.clusterBytes && result.record.volumeLabel == record.volumeLabel
            && result.record.allocation?.freeBytes == expected.freeBytes && result.highestAllocated == highestAllocated
    }
}

private extension Data {
    func shrinkField<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    mutating func setShrinkField<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
