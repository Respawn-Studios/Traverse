import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Resize a standalone volume while preserving its original cluster numbering.
    @_spi(ApplicationOwnership)
    public struct FAT32VolumeResize: Sendable, CustomReflectable {
        public enum Direction: Sendable { case grow, shrink }

        fileprivate let volume: FAT32ResizeSource
        fileprivate let direction: Direction
        public let sizesMiB: ClosedRange<Int>
        public var byteCount: UInt64 { volume.byteCount }
        public var logicalSectorBytes: Int { volume.sector }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFAT32VolumeResize(row), row.byteCount == Int64(byteCount), sizesMiB.contains(sizeMiB)
            else { throw FileOperationFailure.invalidRequest }
            let target = UInt64(sizeMiB) << 20
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    let fresh = try RawDiskImageLayout.checkedFAT32Resize(byteCount: UInt64(count), direction: direction, read: read)
                    guard fresh.volume == volume, fresh.sizesMiB.contains(sizeMiB) else { throw FileOperationFailure.sourceChanged }
                    switch direction {
                    case .grow: return try fresh.volume.growing(to: target, read: read)
                    case .shrink: return try fresh.volume.shrinking(to: target, read: read)
                    }
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch Failure.unsupported { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsFAT32VolumeResize(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(65 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectFAT32VolumeResize(_ row: FileEntry, direction: FAT32VolumeResize.Direction,
        excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> FAT32VolumeResize {
        guard supportsFAT32VolumeResize(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try checkedFAT32Resize(byteCount: bytes, direction: direction) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func inspectFATVolumeResize(_ row: FileEntry, direction: FAT32VolumeResize.Direction,
        excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> FATVolumeResize {
        guard supportsFATVolumeResize(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            let image = try readImage(byteCount: bytes, checkingOpticalVolume: true, read: read)
            if image.partitions.first?.fat16BootRecord != nil {
                let source = try FAT16ResizeSource.read(byteCount: bytes, inspected: image, read: read)
                let sizes: ClosedRange<Int>
                switch direction {
                case .grow:
                    guard let allowed = source.growthSizes(within: 1 << 30) else { throw Failure.unsupported }
                    try source.requireZeroPartialCluster(read: read)
                    sizes = allowed
                case .shrink: sizes = try source.sizes()
                }
                return .init(volume: .fat16(source), direction: direction, sizesMiB: sizes)
            }
            let source = try checkedFAT32Resize(byteCount: bytes, direction: direction, inspected: image, read: read)
            return .init(volume: .fat32(source), direction: direction, sizesMiB: source.sizesMiB)
        }
    }

    private static func checkedFAT32Resize(byteCount: UInt64, direction: FAT32VolumeResize.Direction,
                                           inspected: RawDiskImageLayout? = nil,
                                           read: (UInt64, Int) throws -> Data) throws -> FAT32VolumeResize {
        guard (UInt64(65 << 20)...UInt64(1 << 30)).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        let image = try inspected ?? readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard image.imageFormat == .raw, image.scheme == .volumeOnly, image.opticalVolume == nil,
              !image.hasUnverifiedEmbeddedMap, let width = image.logicalSectorBytes, [512, 4_096].contains(width),
              image.partitions.count == 1, let record = image.partitions.first?.fat32BootRecord else { throw Failure.unsupported }
        let volume = try FAT32ResizeSource.readVolume(record, byteCount: byteCount, width: width, startingLBA: 0,
            direction: direction, read: read)
        let sizes = switch direction {
        case .grow: try volume.growthSizes(within: 1 << 30)
        case .shrink: try volume.shrinkingSizes()
        }
        return .init(volume: volume, direction: direction, sizesMiB: sizes)
    }
}

struct FAT32ResizeSource: Sendable, Equatable {
    private typealias Failure = RawDiskImageLayout.Failure
    typealias Direction = RawDiskImageLayout.FAT32VolumeResize.Direction
    static let maximumFATBytes: UInt64 = 768 << 10
    let byteCount: UInt64
    let record: RawDiskImageLayout.FAT32BootRecord
    let sector: Int
    let boot: Data
    let summaries: [Data]
    let tableDigest: Data
    let dataSector: UInt64
    let clusterSectors: UInt64
    let originalClusters: Int
    let highestCluster: Int?
    let reserve: Data?

    private var reservedSectors: UInt64 { UInt64(boot.resizeField(14, as: UInt16.self)) }
    private var fatSectors: UInt64 { (dataSector - reservedSectors) / 2 }

    static func readPartition(_ partition: RawDiskImageLayout.Partition, sector: Int, direction: Direction,
                              read: (UInt64, Int) throws -> Data) throws -> Self {
        guard [.fat32, .basicData].contains(partition.kind), [512, 4_096].contains(sector), let record = partition.fat32BootRecord
        else { throw Failure.unsupported }
        let start = partition.bytes.lowerBound, bytes = UInt64(partition.bytes.count)
        return try readVolume(record, byteCount: bytes, width: sector, startingLBA: start / UInt64(sector), direction: direction) { offset, length in
            guard offset <= bytes, length >= 0, UInt64(length) <= bytes - offset else { throw Failure.invalidLayout }
            return try read(start + offset, length)
        }
    }

    static func readVolume(_ record: RawDiskImageLayout.FAT32BootRecord, byteCount: UInt64, width: Int, startingLBA: UInt64,
                           direction: Direction, read: (UInt64, Int) throws -> Data) throws -> Self {
        guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(byteCount), [512, 4_096].contains(width),
              byteCount.isMultiple(of: UInt64(width)), record.capacity == byteCount,
              let allocation = record.allocation, allocation.checkedMirror, allocation.badClusters == 0 else { throw Failure.unsupported }
        let sector = UInt64(width), boot = try read(0, width)
        guard boot.count == width, boot[16] == 2, boot[13] > 0, [0, startingLBA].contains(UInt64(boot.resizeField(28, as: UInt32.self))),
              boot.resizeField(40, as: UInt16.self) == 0, boot.resizeField(48, as: UInt16.self) == 1,
              boot.resizeField(50, as: UInt16.self) == 6 else { throw Failure.unsupported }
        let reserved = UInt64(boot.resizeField(14, as: UInt16.self)), fatSectors = UInt64(boot.resizeField(36, as: UInt32.self))
        let fatBytes = fatSectors * sector, dataSector = reserved + 2 * fatSectors, clusterSectors = UInt64(boot[13])
        guard reserved >= 9, (1...FAT32ResizeSource.maximumFATBytes).contains(fatBytes), dataSector < byteCount / sector,
              try read(6 * sector, width) == boot else { throw Failure.invalidLayout }
        let clusters = Int((byteCount / sector - dataSector) / clusterSectors)
        let summaries = try [sector, 7 * sector].map { try read($0, width) }
        let table = try read(reserved * sector, Int(fatBytes))
        guard table.count == Int(fatBytes), try read(reserved * sector + fatBytes, Int(fatBytes)) == table,
              summaries.allSatisfy({ RawDiskImageLayout.checkedFAT32FSInfo($0, clusters: clusters) }) else { throw Failure.invalidLayout }
        let root = Int(boot.resizeField(44, as: UInt32.self))
        try RawDiskImageLayout.checkFATChainTopology(table, clusters: clusters, isFAT32: true, root: root)
        let reserve: Data?
        let highest: Int?
        switch direction {
        case .grow:
            guard reserved * sector <= 256 << 10 else { throw Failure.unsupported }
            let bytes = try read(0, Int(reserved * sector))
            guard bytes.count == Int(reserved * sector), bytes.prefix(width) == boot,
                  bytes[(6 * width)..<(7 * width)] == boot, bytes[width..<(2 * width)] == summaries[0],
                  bytes[(7 * width)..<(8 * width)] == summaries[1] else { throw Failure.invalidLayout }
            reserve = bytes
            highest = nil
        case .shrink:
            reserve = nil
            highest = try (2...clusters + 1).last { cluster in
                if cluster.isMultiple(of: 2_048) { try Task.checkCancellation() }
                return table.resizeField(cluster * 4, as: UInt32.self) != 0
            }
            guard let highest, highest >= root else { throw Failure.invalidLayout }
        }
        return .init(byteCount: byteCount, record: record, sector: width, boot: boot, summaries: summaries,
            tableDigest: Data(SHA256.hash(data: table)), dataSector: dataSector, clusterSectors: clusterSectors,
            originalClusters: clusters, highestCluster: highest, reserve: reserve)
    }

    func shrinkingSizes() throws -> ClosedRange<Int> {
        guard let highestCluster else { throw Failure.unsupported }
        let minBytes = (dataSector + UInt64(max(65_525, highestCluster - 1)) * clusterSectors) * UInt64(sector)
        let minimum = max(BlankDiskImageOptions.Size.minimumMiB, Int((minBytes + (1 << 20) - 1) >> 20))
        let maximum = Int((byteCount - 1) >> 20)
        guard minimum <= maximum else { throw Failure.unsupported }
        return minimum...maximum
    }

    func growthSizes(within length: UInt64) throws -> ClosedRange<Int> {
        let width = UInt64(sector), maximumFAT = Self.maximumFATBytes / width
        let maximumClusters = Self.maximumFATBytes / 4 - 2
        let maximumSectors = reservedSectors + 2 * maximumFAT + maximumClusters * clusterSectors + clusterSectors - 1
        let maximum = min(BlankDiskImageOptions.Size.maximumMiB, Int(min(length, maximumSectors * width) >> 20))
        let minimumBytes = byteCount + (clusterSectors + 2) * width
        let minimum = Int((minimumBytes + (1 << 20) - 1) >> 20)
        guard minimum <= maximum, grownGeometry(bytes: UInt64(minimum) << 20) != nil,
              grownGeometry(bytes: UInt64(maximum) << 20) != nil else { throw RawDiskImageLayout.Failure.unsupported }
        return minimum...maximum
    }

    private func grownGeometry(bytes: UInt64) -> (fatSectors: UInt64, dataSector: UInt64, clusters: Int)? {
        let width = UInt64(sector), total = bytes / width, reserved = reservedSectors
        var low = fatSectors, high = Self.maximumFATBytes / width
        guard bytes > byteCount, bytes.isMultiple(of: width), total > reserved + 2 * high else { return nil }
        func clusters(fat: UInt64) -> UInt64 { (total - reserved - 2 * fat) / clusterSectors }
        guard (clusters(fat: high) + 2) * 4 <= high * width else { return nil }
        while low < high {
            let candidate = (low + high) / 2
            if (clusters(fat: candidate) + 2) * 4 <= candidate * width { high = candidate }
            else { low = candidate + 1 }
        }
        let firstData = reserved + 2 * low, count = Int(clusters(fat: low))
        guard count > originalClusters, total - firstData > byteCount / width - dataSector else { return nil }
        return (low, firstData, count)
    }

    func growing(to target: UInt64, read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
        let growth = try grownVolume(to: target, at: 0, read: read)
        let layout = DiskImageCopyLayout(range: growth.oldData, outputByteCount: target, outputOffset: growth.newDataOffset,
            replacements: growth.patches, partitionSource: .growFAT32VolumeData(growth.oldData))
        try verify(layout, size: target, free: growth.free, read: read)
        return layout
    }

    struct Growth {
        let oldData: Range<UInt64>
        let newDataOffset: UInt64
        let patches: [DiskImageCopyLayout.Replacement]
        let free: UInt32
    }

    func grownVolume(to target: UInt64, at start: UInt64, read: (UInt64, Int) throws -> Data) throws -> Growth {
        let width = UInt64(sector), reserveBytes = reservedSectors * width
        guard var header = reserve, let geometry = grownGeometry(bytes: target), let allocation = record.allocation else {
            throw Failure.unsupported
        }
        let oldFATBytes = Int(fatSectors * width)
        let table = try read(reserveBytes, oldFATBytes)
        guard table.count == oldFATBytes, Data(SHA256.hash(data: table)) == tableDigest,
              try read(reserveBytes + UInt64(oldFATBytes), oldFATBytes) == table else { throw RawDiskImageLayout.Failure.invalidLayout }

        let free = UInt32(allocation.freeBytes / UInt64(record.clusterBytes)) + UInt32(geometry.clusters - originalClusters)
        let info = updatedSummaries(free: free)
        var larger = boot
        larger.setResizeField(UInt32(target / width), at: 32)
        larger.setResizeField(UInt32(geometry.fatSectors), at: 36)
        header.replaceSubrange(0..<sector, with: larger)
        header.replaceSubrange(sector..<(2 * sector), with: info[0])
        header.replaceSubrange((6 * sector)..<(7 * sector), with: larger)
        header.replaceSubrange((7 * sector)..<(8 * sector), with: info[1])

        var replacements: [DiskImageCopyLayout.Replacement] = []
        func append(_ data: Data, at start: UInt64) {
            for first in stride(from: 0, to: data.count, by: 64 << 10) {
                let end = min(data.count, first + (64 << 10))
                replacements.append(.init(offset: start + UInt64(first), bytes: Data(data[first..<end])))
            }
        }
        append(header, at: start)
        append(table, at: start + reserveBytes)
        append(table, at: start + reserveBytes + geometry.fatSectors * width)
        return .init(oldData: (start + dataSector * width)..<(start + byteCount), newDataOffset: start + geometry.dataSector * width,
            patches: replacements, free: free)
    }

    func shrinking(to target: UInt64, read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
        let result = try shrunkVolume(to: target, at: 0)
        let layout = DiskImageCopyLayout(range: 0..<target, replacements: result.patches, partitionSource: .trimVolumeTail(target..<byteCount))
        try verify(layout, size: target, free: result.free, read: read)
        return layout
    }

    func shrunkVolume(to target: UInt64, at start: UInt64) throws -> (patches: [DiskImageCopyLayout.Replacement], free: UInt32) {
        let width = UInt64(sector), sectors = target / width
        guard target < byteCount, target.isMultiple(of: width), sectors > dataSector, let highestCluster,
              let total = UInt32(exactly: sectors), let allocation = record.allocation else { throw RawDiskImageLayout.Failure.unsupported }
        let retained = Int((sectors - dataSector) / clusterSectors), removed = originalClusters - retained
        let available = Int(allocation.freeBytes / UInt64(record.clusterBytes))
        guard retained >= 65_525, highestCluster <= retained + 1, removed > 0, available >= removed else { throw Failure.unsupported }
        let free = UInt32(available - removed)
        var smaller = boot
        smaller.setResizeField(total, at: 32)
        let info = updatedSummaries(free: free)
        let changes: [DiskImageCopyLayout.Replacement] = [
            .init(offset: start, expecting: boot, bytes: smaller),
            .init(offset: start + width, expecting: summaries[0], bytes: info[0]),
            .init(offset: start + 6 * width, expecting: boot, bytes: smaller),
            .init(offset: start + 7 * width, expecting: summaries[1], bytes: info[1]),
        ]
        return (changes, free)
    }

    func preservesVolume(in result: Self, direction: Direction, read: (UInt64, Int) throws -> Data) throws -> Bool {
        guard result.sector == sector, result.record.clusterBytes == record.clusterBytes, result.record.volumeLabel == record.volumeLabel,
              let previous = record.allocation, let checked = result.record.allocation else { return false }
        let width = UInt64(sector)
        var expectedBoot = boot
        expectedBoot.setResizeField(UInt32(result.byteCount / width), at: 32)
        let resized: Bool
        switch direction {
        case .shrink:
            resized = result.byteCount < byteCount && result.dataSector == dataSector && result.highestCluster == highestCluster
                && result.tableDigest == tableDigest
        case .grow:
            guard let geometry = grownGeometry(bytes: result.byteCount) else { return false }
            expectedBoot.setResizeField(UInt32(geometry.fatSectors), at: 36)
            let priorLength = Int(fatSectors * width)
            let prefix = try read(reservedSectors * width, priorLength)
            let added = try read(reservedSectors * width + UInt64(priorLength), Int(geometry.fatSectors * width) - priorLength)
            resized = result.dataSector == geometry.dataSector && result.originalClusters == geometry.clusters
                && Data(SHA256.hash(data: prefix)) == tableDigest && added.allSatisfy { $0 == 0 }
        }
        let now = Int(checked.freeBytes / UInt64(result.record.clusterBytes))
        let expectedFree = Int(previous.freeBytes / UInt64(record.clusterBytes)) + result.originalClusters - originalClusters
        return resized && result.boot == expectedBoot && now == expectedFree && result.summaries == updatedSummaries(free: UInt32(now))
    }

    private func updatedSummaries(free: UInt32) -> [Data] {
        summaries.map { source in
            var updated = source
            updated.setResizeField(free, at: 488)
            updated.setResizeField(UInt32.max, at: 492)
            return updated
        }
    }

    private func verify(_ layout: DiskImageCopyLayout, size: UInt64, free: UInt32, read: (UInt64, Int) throws -> Data) throws {
        let projected = try RawDiskImageLayout.readLayout(byteCount: size) {
            try layout.readProjection(at: $0, count: $1, readingSource: read)
        }
        guard projected.scheme == .volumeOnly, projected.logicalSectorBytes == sector,
              projected.partitions.count == 1, let result = projected.partitions.first?.fat32BootRecord,
              result.capacity == size, result.clusterBytes == record.clusterBytes, result.volumeLabel == record.volumeLabel,
              let checked = result.allocation, checked.checkedMirror, checked.badClusters == 0,
              checked.freeBytes == UInt64(free) * UInt64(result.clusterBytes) else { throw RawDiskImageLayout.Failure.invalidLayout }
    }
}

private extension Data {
    func resizeField<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    mutating func setResizeField<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
