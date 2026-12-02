import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Restore exactly one entirely zeroed FAT in a new file. The original
    /// partition map, boot sectors, directories and data are streamed as-is.
    @_spi(ApplicationOwnership)
    public struct FATMirrorRepair: Sendable, Equatable, CustomReflectable {
        fileprivate let source: RawDiskImageLayout
        fileprivate let sourceBoot: [Data]
        fileprivate let mutation: DiskImageCopyLayout
        public let partitionID: Int
        public let isFAT32: Bool
        public let erasedTableNumber: Int
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFATMirrorRepair(row), row.byteCount == Int64(source.byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.fatMirrorRepair(byteCount: UInt64(count)) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard fresh == self else { throw FileOperationFailure.sourceChanged }
                    return fresh.mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsFATMirrorRepair(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(4 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectFATMirrorRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> FATMirrorRepair {
        guard supportsFATMirrorRepair(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try fatMirrorRepair(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func fatMirrorRepair(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> FATMirrorRepair {
        let chunkBytes = 64 << 10
        guard (4 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        let source = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard source.imageFormat == .raw, let width = source.logicalSectorBytes, [512, 4_096].contains(width),
              source.scheme == .guid || source.scheme == .volumeOnly || (width == 512 && source.scheme == .masterBootRecord),
              source.opticalVolume == nil, !source.hasUnverifiedEmbeddedMap, !source.hasUnverifiedExtendedPartition else {
            throw Failure.unsupported
        }
        let candidates = source.partitions.filter { ($0.fat32BootRecord ?? $0.fat16BootRecord)?.allocationCheck == .failure(.disagreeingCopies) }
        guard candidates.count == 1, let partition = candidates.first, let record = partition.fat32BootRecord ?? partition.fat16BootRecord,
              record.capacity == partition.bytes.upperBound - partition.bytes.lowerBound,
              width == 512 || partition.fat32BootRecord != nil else { throw Failure.unsupported }
        let sector = UInt64(width)
        let start = partition.bytes.lowerBound, isFAT32 = partition.fat32BootRecord != nil
        let boot = try read(start, Int(sector))
        guard boot.count == Int(sector), boot[16] == 2, boot.little(28, as: UInt32.self) == start / sector else {
            throw Failure.invalidLayout
        }
        let reserved = UInt64(boot.little(14, as: UInt16.self))
        let tableSectors = isFAT32 ? UInt64(boot.little(36, as: UInt32.self)) : UInt64(boot.little(22, as: UInt16.self))
        let fixedRootSectors = UInt64(boot.little(17, as: UInt16.self)) * 32 / sector
        let firstData = reserved + 2 * tableSectors + fixedRootSectors
        let totalSectors = record.capacity / sector
        guard reserved > 0, (1...UInt64(12 * chunkBytes) / sector).contains(tableSectors),
              firstData < totalSectors, boot[13] > 0 else { throw Failure.unsupported }
        let clusters = Int((totalSectors - firstData) / UInt64(boot[13]))
        let tableBytes = Int(tableSectors * sector)
        let first = start + reserved * sector, second = first + UInt64(tableBytes)
        var sourceBoot = [boot]
        let rootCluster: Int?
        if isFAT32 {
            guard boot.little(40, as: UInt16.self) == 0 else { throw Failure.unsupported }
            let info = UInt64(boot.little(48, as: UInt16.self)), backup = UInt64(boot.little(50, as: UInt16.self))
            guard info > 0, backup > info, backup + info < reserved,
                  try read(start + backup * sector, Int(sector)) == boot else { throw Failure.invalidLayout }
            for address in [info, backup + info] {
                let bytes = try read(start + address * sector, Int(sector))
                guard checkedFAT32FSInfo(bytes, clusters: clusters) else { throw Failure.invalidLayout }
                sourceBoot.append(bytes)
            }
            rootCluster = Int(boot.little(44, as: UInt32.self))
        } else {
            rootCluster = nil
        }
        let primary = try read(first, tableBytes), mirror = try read(second, tableBytes)
        guard primary.count == tableBytes, mirror.count == tableBytes else { throw Failure.changed }
        let firstErased = primary.allSatisfy { $0 == 0 }
        guard firstErased != mirror.allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
        let survivor = firstErased ? mirror : primary
        try checkFATChainTopology(survivor, clusters: clusters, isFAT32: isFAT32, root: rootCluster)
        let erased = firstErased ? first : second
        let replacements = stride(from: 0, to: tableBytes, by: chunkBytes).map { offset in
            DiskImageCopyLayout.Replacement(offset: erased + UInt64(offset),
                bytes: survivor.subdata(in: offset..<min(offset + chunkBytes, tableBytes)))
        }
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: replacements)
        let projection = try readLayout(byteCount: byteCount) {
            try mutation.readProjection(at: $0, count: $1, readingSource: read)
        }
        guard projection.scheme == source.scheme, projection.diskGUID == source.diskGUID,
              projection.partitions.filter({ $0.id != partition.id }) == source.partitions.filter({ $0.id != partition.id }),
              let verified = projection.partitions.first(where: { $0.id == partition.id }),
              verified.bytes == partition.bytes, verified.guidEntry == partition.guidEntry,
              (verified.fat32BootRecord ?? verified.fat16BootRecord)?.allocation?.checkedMirror == true else {
            throw Failure.invalidLayout
        }
        return .init(source: source, sourceBoot: sourceBoot, mutation: mutation, partitionID: partition.id,
                     isFAT32: isFAT32, erasedTableNumber: firstErased ? 1 : 2)
    }

    static func checkedFAT32FSInfo(_ bytes: Data, clusters: Int) -> Bool {
        guard [512, 4_096].contains(bytes.count), bytes.dropFirst(512).allSatisfy({ $0 == 0 }),
              bytes.little(0, as: UInt32.self) == 0x4161_5252,
              bytes.little(484, as: UInt32.self) == 0x6141_7272,
              bytes.little(508, as: UInt32.self) == 0xaa55_0000 else { return false }
        // These are bounds on advisory values. The allocation is checked
        // independently from the FAT; the backup counter can be stale.
        let free = bytes.little(488, as: UInt32.self), next = bytes.little(492, as: UInt32.self)
        return (free == UInt32.max || Int(free) <= clusters) && (next == UInt32.max || (2...clusters + 1).contains(Int(next)))
    }

    static func checkFATChainTopology(_ table: Data, clusters: Int, isFAT32: Bool, root: Int?) throws {
        let entryBytes = isFAT32 ? 4 : 2, mask = isFAT32 ? 0x0fff_ffff : 0xffff
        let last = clusters + 1, used = (clusters + 2) * entryBytes
        guard clusters > 0, used <= table.count, table.dropFirst(used).allSatisfy({ $0 == 0 }) else {
            throw Failure.invalidLayout
        }
        func entry(_ cluster: Int) -> Int {
            isFAT32 ? Int(table.little(cluster * entryBytes, as: UInt32.self))
                : Int(table.little(cluster * entryBytes, as: UInt16.self))
        }
        // Each cluster has at most one incoming link. Following chains from
        // their heads must consume all links, including those in lost chains.
        var hasPredecessor = [Bool](repeating: false, count: last + 1)
        var remainingLinks = 0
        for cluster in 2...last {
            if cluster.isMultiple(of: 2_048) { try Task.checkCancellation() }
            let next = entry(cluster)
            guard next <= mask else { throw Failure.invalidLayout }
            if (2...last).contains(next) {
                guard !hasPredecessor[next], next != root, entry(next) != 0, entry(next) != mask - 8 else {
                    throw Failure.invalidLayout
                }
                hasPredecessor[next] = true
                remainingLinks += 1
            }
        }
        for head in 2...last where !hasPredecessor[head] {
            if head.isMultiple(of: 2_048) { try Task.checkCancellation() }
            var next = entry(head)
            while (2...last).contains(next) {
                guard remainingLinks > 0 else { throw Failure.invalidLayout }
                remainingLinks -= 1
                if remainingLinks.isMultiple(of: 2_048) { try Task.checkCancellation() }
                next = entry(next)
            }
        }
        guard remainingLinks == 0 else { throw Failure.invalidLayout }
    }
}

private extension Data {
    func little<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
