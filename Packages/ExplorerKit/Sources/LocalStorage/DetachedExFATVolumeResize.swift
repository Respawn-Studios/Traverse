import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct ExFATVolumeResize: Sendable {
        public enum Direction: Sendable { case shrink, grow }

        fileprivate let source: ExFATResizeSource
        let direction: Direction
        public let sizesMiB: ClosedRange<Int>
        public var byteCount: UInt64 { source.byteCount }
        public var fileCount: Int { source.allocation.fileCount }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsExFATVolumeResize(row, direction: direction),
                  row.byteCount == Int64(byteCount), sizesMiB.contains(sizeMiB)
            else { throw FileOperationFailure.invalidRequest }
            let output = UInt64(sizeMiB) << 20
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, count, check in
                        guard count == output else { throw FileOperationFailure.destinationChanged }
                        let checked = try ExFATResizeSource.read(byteCount: count) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard source.preservesVolume(in: checked, direction: direction) else { throw FileOperationFailure.destinationChanged }
                    }) { fd, count, check in
                        func read(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        let live = try ExFATResizeSource.read(byteCount: UInt64(count), read: read)
                        guard live == source else { throw FileOperationFailure.sourceChanged }
                        let layout = switch direction {
                        case .shrink: try live.shrinking(to: output)
                        case .grow: try live.growing(to: output, read: read)
                        }
                        let projected = try ExFATResizeSource.read(byteCount: output) { offset, length in
                            try layout.readProjection(at: offset, count: length, readingSource: read)
                        }
                        guard live.preservesVolume(in: projected, direction: direction) else { throw FileOperationFailure.sourceChanged }
                        return layout
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch Failure.unsupported { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsExFATVolumeResize(_ row: FileEntry, direction: ExFATVolumeResize.Direction) -> Bool {
        let sizes: ClosedRange<Int64> = switch direction {
        case .shrink: Int64(65 << 20)...Int64(1 << 30)
        case .grow: Int64(64 << 20)...Int64((1 << 30) - 512)
        }
        return supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { sizes.contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectExFATVolumeResize(_ row: FileEntry, direction: ExFATVolumeResize.Direction,
        excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> ExFATVolumeResize {
        guard supportsExFATVolumeResize(row, direction: direction) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { descriptor, bytes in
            let source = try ExFATResizeSource.read(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try read(descriptor, offset: offset, length: length)
            }
            let sizes = switch direction {
            case .shrink: source.shrinkingSizesMiB
            case .grow: source.growingSizesMiB
            }
            guard let sizes else { throw Failure.unsupported }
            return .init(source: source, direction: direction, sizesMiB: sizes)
        }
    }
}

struct ExFATResizeSource: Equatable, Sendable {
    private typealias Failure = RawDiskImageLayout.Failure
    let byteCount: UInt64
    let sector: Int
    let clusterBytes: UInt64
    let heapBytes: UInt64
    let clusters: UInt64
    let metadata: RawDiskImageLayout.ExFATBootRecord.RootMetadata
    let allocation: ExFATRootDirectory.FlatAllocation
    private let main: Data
    private let backup: Data
    private var width: UInt64 { UInt64(sector) }
    private var fatOffset: UInt64 { UInt64(main.exFATField(80, as: UInt32.self)) * width }
    private var fatBytes: UInt64 { UInt64(main.exFATField(84, as: UInt32.self)) * width }

    private var bitmapClusters: UInt64 { ((clusters + 7) / 8 + clusterBytes - 1) / clusterBytes }

    var shrinkingSizesMiB: ClosedRange<Int>? {
        // Keep the allocation bitmap in its existing cluster chain, including
        // its final cluster. Only its logical length changes.
        let minimumBitmapBits = (bitmapClusters - 1) * clusterBytes * 8 + 1
        let minimumClusters = max(allocation.highestCluster - 1, minimumBitmapBits)
        let minimumBytes = heapBytes + minimumClusters * clusterBytes
        let minimum = max(64, Int((minimumBytes + (1 << 20) - 1) >> 20))
        let maximum = Int((heapBytes + clusters * clusterBytes - 1) >> 20)
        return minimum <= maximum ? minimum...maximum : nil
    }

    var growingSizesMiB: ClosedRange<Int>? { growingSizesMiB(within: 1 << 30) }

    static func read(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> Self {
        guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        let image = try RawDiskImageLayout.readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard image.imageFormat == .raw, image.scheme == .volumeOnly, image.opticalVolume == nil,
              !image.hasUnverifiedEmbeddedMap, image.partitions.count == 1, let volume = image.partitions.first?.exFATBootRecord,
              let sector = image.logicalSectorBytes else { throw Failure.unsupported }
        return try readVolume(volume, byteCount: byteCount, sector: sector, startingLBA: 0, read: read)
    }

    static func readPartition(_ partition: RawDiskImageLayout.Partition, sector: Int, read: (UInt64, Int) throws -> Data) throws -> Self {
        guard partition.kind == .basicData, [512, 4_096].contains(sector), let volume = partition.exFATBootRecord
        else { throw Failure.unsupported }
        let start = partition.bytes.lowerBound, bytes = UInt64(partition.bytes.count)
        return try readVolume(volume, byteCount: bytes, sector: sector, startingLBA: start / UInt64(sector)) { offset, length in
            guard offset <= bytes, length >= 0, UInt64(length) <= bytes - offset else { throw Failure.invalidLayout }
            return try read(start + offset, length)
        }
    }

    static func readVolume(_ volume: RawDiskImageLayout.ExFATBootRecord, byteCount: UInt64, sector: Int,
                           startingLBA: UInt64, read: (UInt64, Int) throws -> Data) throws -> Self {
        guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(byteCount), [512, 4_096].contains(sector),
              volume.capacity == byteCount, byteCount.isMultiple(of: UInt64(sector)),
              !volume.markedDirty, !volume.reportsMediaFailure, let metadata = volume.rootMetadata else { throw Failure.unsupported }
        let regionBytes = 12 * sector
        let main = try read(0, regionBytes), backup = try read(UInt64(regionBytes), regionBytes)
        guard RawDiskImageLayout.checkedExFATRegion(main, sector: sector), RawDiskImageLayout.checkedExFATRegion(backup, sector: sector),
              [0, startingLBA].contains(main.exFATField(64, as: UInt64.self)), main[110] == 1, main[106] == 0, main[107] == 0,
              main[64..<106] == backup[64..<106], main[108..<112] == backup[108..<112] else { throw Failure.unsupported }
        let width = UInt64(sector), clusterBytes = UInt64(volume.clusterBytes)
        let heap = UInt64(main.exFATField(88, as: UInt32.self)) * width
        let clusters = UInt64(main.exFATField(92, as: UInt32.self))
        let fat = UInt64(main.exFATField(80, as: UInt32.self)) * width
        let root = UInt64(main.exFATField(96, as: UInt32.self))
        var budget = 2 << 20, allocation: ExFATRootDirectory.FlatAllocation?
        let directory = ExFATRootDirectory(fat: fat, heap: heap, clusterBytes: volume.clusterBytes, clusterCount: clusters)
        guard try directory.inspect(root: root, remaining: &budget, reportingFlatAllocation: { allocation = $0 }, read: read) == metadata,
              let allocation, allocation.bitmapEntry.offset >= heap else { throw Failure.unsupported }
        return .init(byteCount: byteCount, sector: sector, clusterBytes: clusterBytes, heapBytes: heap, clusters: clusters, metadata: metadata,
            allocation: allocation, main: main, backup: backup)
    }

    func shrinking(to target: UInt64) throws -> DiskImageCopyLayout {
        let patches = try shrunkVolumePatches(to: target, at: 0)
        return .init(range: 0..<target, replacements: patches,
            partitionSource: .trimExFATVolumeTail(target..<byteCount))
    }

    func shrunkVolumePatches(to target: UInt64, at start: UInt64) throws -> [DiskImageCopyLayout.Replacement] {
        guard target > heapBytes, target < byteCount, target.isMultiple(of: width) else { throw Failure.unsupported }
        let retained = (target - heapBytes) / clusterBytes, bitmapLength = (retained + 7) / 8
        guard retained < clusters, allocation.highestCluster <= retained + 1,
              (bitmapLength + clusterBytes - 1) / clusterBytes == bitmapClusters else { throw Failure.unsupported }
        let slot = allocation.bitmapEntry
        var entry = slot.bytes
        entry.writeExFATField(bitmapLength, at: 24)
        var patches = bootPatches(target: target, heap: heapBytes, fatBytes: fatBytes, clusters: retained,
            allocated: metadata.allocatedClusters, keepsOriginalBoot: true, at: start)
        patches.append(.init(offset: start + slot.offset, expecting: slot.bytes, bytes: entry))
        return patches
    }

    private struct Growth {
        let heap: UInt64
        let fatBytes: UInt64
        let clusters: UInt64
    }

    func growingSizesMiB(within bytes: UInt64) -> ClosedRange<Int>? {
        let first = Int(byteCount >> 20) + 1, last = min(1_024, Int(bytes >> 20))
        guard first <= last, growth(to: UInt64(first) << 20) != nil else { return nil }
        return first...last
    }

    private func growth(to target: UInt64) -> Growth? {
        guard target > byteCount, target <= 1 << 30, target.isMultiple(of: width),
              (4_096...65_536).contains(clusterBytes), heapBytes <= 2 << 20,
              fatOffset >= UInt64(main.count + backup.count), fatOffset + fatBytes <= heapBytes,
              (clusters + 2) * 4 <= fatBytes, clusters == (byteCount - heapBytes) / clusterBytes,
              allocation.bitmapChain.count == Int(bitmapClusters)
        else { return nil }
        let unshifted = (target - heapBytes) / clusterBytes
        guard unshifted > clusters else { return nil }
        func geometry(after shift: UInt64) -> Growth {
            let count = unshifted - shift
            let tableSize = ((count + 2) * 4 + width - 1) / width * width
            return .init(heap: heapBytes + shift * clusterBytes, fatBytes: max(fatBytes, tableSize), clusters: count)
        }
        // Search heap positions so ClusterCount remains exactly the number of
        // complete clusters after the final heap offset.
        var first: UInt64 = 0, last = unshifted - clusters - 1
        while first < last {
            let middle = (first + last) / 2
            let proposed = geometry(after: middle)
            if fatOffset + proposed.fatBytes <= proposed.heap { last = middle }
            else { first = middle + 1 }
        }
        let result = geometry(after: first)
        let bitmapLength = (result.clusters + 7) / 8
        let extraBitmapClusters = (bitmapLength + clusterBytes - 1) / clusterBytes - bitmapClusters
        return fatOffset + result.fatBytes <= result.heap && result.clusters - clusters > extraBitmapClusters ? result : nil
    }

    private func grownBitmap(for size: Growth) -> (bytes: Data, added: [UInt64]) {
        let length = (size.clusters + 7) / 8
        let extra = (length + clusterBytes - 1) / clusterBytes - bitmapClusters
        let first = clusters + 2
        let added = Array(first..<(first + extra))
        var result = allocation.bitmap
        result.append(Data(count: Int(length) - result.count))
        for cluster in added {
            let bit = Int(cluster - 2)
            result[bit / 8] |= UInt8(1) << (bit % 8)
        }
        return (result, added)
    }

    func growing(to target: UInt64, read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
        let volume = try grownVolume(to: target, at: 0, read: read)
        return .init(range: volume.oldHeap, outputByteCount: target, outputOffset: volume.newHeapOffset,
            replacements: volume.patches, partitionSource: .growExFATVolumeData(volume.oldHeap, trailingPadding: volume.padding))
    }

    struct GrownVolume {
        let oldHeap: Range<UInt64>
        let padding: Range<UInt64>
        let newHeapOffset: UInt64
        let patches: [DiskImageCopyLayout.Replacement]
    }

    func grownVolume(to target: UInt64, at start: UInt64, read: (UInt64, Int) throws -> Data) throws -> GrownVolume {
        guard let size = growth(to: target), let lastBitmap = allocation.bitmapChain.last else { throw Failure.unsupported }
        let dataEnd = heapBytes + clusters * clusterBytes
        let tail = dataEnd..<byteCount
        let firstUnused = UInt64(main.count + backup.count)
        let usedTableBytes = (clusters + 2) * 4
        let unusedTable = fatOffset + usedTableBytes
        func requireZero(_ range: Range<UInt64>) throws {
            if !range.isEmpty, try !read(range.lowerBound, Int(range.upperBound - range.lowerBound)).allSatisfy({ $0 == 0 }) {
                throw Failure.changed
            }
        }
        try requireZero(firstUnused..<fatOffset)
        try requireZero(unusedTable..<heapBytes)
        try requireZero(tail)
        let bitmap = grownBitmap(for: size)
        let allocated = metadata.allocatedClusters + UInt64(bitmap.added.count)
        var fat = try read(fatOffset, Int(usedTableBytes))
        fat.append(Data(count: Int(size.fatBytes) - fat.count))
        for (current, next) in zip([lastBitmap] + bitmap.added, bitmap.added + [UInt64(UInt32.max)]) where !bitmap.added.isEmpty {
            fat.writeExFATField(UInt32(next), at: Int(current) * 4)
        }
        var patches = bootPatches(target: target, heap: size.heap, fatBytes: size.fatBytes, clusters: size.clusters,
            allocated: allocated, keepsOriginalBoot: false, at: start)
        for chunk in stride(from: 0, to: fat.count, by: 64 << 10) {
            let bytes = fat.subdata(in: chunk..<min(fat.count, chunk + (64 << 10)))
            patches.append(.init(offset: start + fatOffset + UInt64(chunk), bytes: bytes))
        }
        let slot = allocation.bitmapEntry
        var entry = slot.bytes
        entry.writeExFATField(UInt64(bitmap.bytes.count), at: 24)
        patches.append(.init(offset: start + size.heap + (slot.offset - heapBytes), expecting: slot.bytes, bytes: entry))
        let chain = allocation.bitmapChain + bitmap.added
        // Only the last existing bitmap cluster can gain visible bits. New
        // bitmap clusters live beyond the copied payload.
        for index in (allocation.bitmapChain.count - 1)..<chain.count {
            let cluster = chain[index], chunkSize = Int(clusterBytes)
            let offset = (cluster - 2) * clusterBytes, first = index * chunkSize
            let bytes = bitmap.bytes.subdata(in: first..<min(bitmap.bytes.count, first + chunkSize))
            let expected = cluster < clusters + 2 ? try read(heapBytes + offset, bytes.count) : nil
            patches.append(.init(offset: start + size.heap + offset, expecting: expected, bytes: bytes))
        }
        return .init(oldHeap: (start + heapBytes)..<(start + dataEnd), padding: (start + tail.lowerBound)..<(start + tail.upperBound),
            newHeapOffset: start + size.heap, patches: patches.sorted { $0.offset < $1.offset })
    }

    private func bootPatches(target: UInt64, heap: UInt64, fatBytes: UInt64, clusters: UInt64, allocated: UInt64,
                             keepsOriginalBoot: Bool, at start: UInt64 = 0) -> [DiskImageCopyLayout.Replacement] {
        func updated(_ source: Data) -> Data {
            var boot = source
            boot.writeExFATField(target / width, at: 72)
            boot.writeExFATField(UInt32(fatBytes / width), at: 84)
            boot.writeExFATField(UInt32(heap / width), at: 88)
            boot.writeExFATField(UInt32(clusters), at: 92)
            boot[112] = UInt8(allocated * 100 / clusters)
            let end = 11 * sector
            let checksum = RawDiskImageLayout.exFATBootChecksum(boot, before: end)
            for offset in stride(from: end, to: boot.count, by: 4) { boot.writeExFATField(checksum, at: offset) }
            return boot
        }
        return [
            .init(offset: start, expecting: keepsOriginalBoot ? main : nil, bytes: updated(main)),
            .init(offset: start + UInt64(main.count), expecting: keepsOriginalBoot ? backup : nil, bytes: updated(backup)),
        ]
    }

    func preservesVolume(in result: Self, direction: RawDiskImageLayout.ExFATVolumeResize.Direction) -> Bool {
        guard result.sector == sector, result.clusterBytes == clusterBytes, result.fatOffset == fatOffset,
              result.metadata.volumeLabel == metadata.volumeLabel, result.allocation.fileCount == allocation.fileCount,
              result.allocation.retainedDirectoryDigest == allocation.retainedDirectoryDigest,
              result.main[64..<72] == main[64..<72], result.main[96..<106] == main[96..<106],
              result.allocation.bitmapChain.starts(with: allocation.bitmapChain)
        else { return false }
        switch direction {
        case .shrink:
            return result.heapBytes == heapBytes && result.metadata.allocatedClusters == metadata.allocatedClusters
                && result.allocation.highestCluster == allocation.highestCluster && result.allocation.bitmapChain == allocation.bitmapChain
        case .grow:
            guard let size = growth(to: result.byteCount) else { return false }
            let bitmap = grownBitmap(for: size)
            return result.heapBytes == size.heap && result.fatBytes == size.fatBytes && result.clusters == size.clusters
                && result.metadata.allocatedClusters == metadata.allocatedClusters + UInt64(bitmap.added.count)
                && result.allocation.bitmap == bitmap.bytes && result.allocation.bitmapChain == allocation.bitmapChain + bitmap.added
        }
    }
}
