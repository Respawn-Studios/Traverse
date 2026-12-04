import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Repair just the first sector of one FAT32 boot copy. FSInfo and both
    /// allocation tables must survive and remain byte-for-byte unchanged.
    @_spi(ApplicationOwnership)
    public struct FAT32BootRepair: Sendable, Equatable, CustomReflectable {
        public enum Side: Equatable, Sendable { case main, backup }

        fileprivate let projection: RawDiskImageLayout
        fileprivate let mutation: DiskImageCopyLayout
        fileprivate let informationSectors: [Data]
        public let side: Side
        public let partitionID: Int?
        public let volumeLabel: String?
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFAT32BootRepair(row), row.byteCount == Int64(projection.byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.fat32BootRepair(byteCount: UInt64(count)) { offset, length in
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
    public static func supportsFAT32BootRepair(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(32 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectFAT32BootRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> FAT32BootRepair {
        guard supportsFAT32BootRepair(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try fat32BootRepair(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func fat32BootRepair(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> FAT32BootRepair {
        guard (32 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8),
              try !read(byteCount - 512, 4).elementsEqual("koly".utf8) else { throw Failure.unsupported }
        let (scheme, knownSector, ranges) = try bootRepairExtents(for: .fat32, byteCount: byteCount, read: read)
        struct Candidate {
            let extent: Range<UInt64>
            let sector: UInt64
            let side: FAT32BootRepair.Side
            let boot: Data
        }
        func candidate(in range: Range<UInt64>, sector: UInt64) throws -> Candidate? {
            guard range.count >= 32 << 20, range.count.isMultiple(of: Int(sector)),
                  range.lowerBound.isMultiple(of: sector) else { return nil }
            let start = range.lowerBound
            let blank = Data(count: Int(sector))
            let main = try read(start, Int(sector)), backup = try read(start + 6 * sector, Int(sector))
            guard main.count == Int(sector), backup.count == Int(sector) else { throw Failure.changed }
            guard (main == blank) != (backup == blank) else { return nil }
            let side: FAT32BootRepair.Side = main == blank ? .main : .backup
            let survivor = side == .main ? backup : main
            guard BootRepairVolume.fat32.matchesBootSignature(survivor),
                  survivor.fatWord(11, as: UInt16.self) == sector,
                  survivor[16] == 2, survivor.fatWord(28, as: UInt32.self) == start / sector,
                  survivor.fatWord(40, as: UInt16.self) == 0,
                  survivor.fatWord(48, as: UInt16.self) == 1, survivor.fatWord(50, as: UInt16.self) == 6,
                  survivor[52..<64].allSatisfy({ $0 == 0 }) else { return nil }
            return .init(extent: range, sector: sector, side: side, boot: survivor)
        }
        let widths: [UInt64] = knownSector.map { [UInt64($0)] } ?? [512, 4_096]
        let candidates = try ranges.flatMap { range in
            try widths.compactMap { try candidate(in: range, sector: $0) }
        }
        guard candidates.count == 1, let found = candidates.first else { throw Failure.unsupported }
        let extent = found.extent, sector = found.sector, side = found.side, boot = found.boot
        let start = extent.lowerBound
        let backupOffset = 6 * sector, blank = Data(count: Int(sector))
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [
            .init(offset: start + (side == .backup ? backupOffset : 0), expecting: blank, bytes: boot)
        ])
        let projected = try readImage(byteCount: byteCount, checkingOpticalVolume: true) {
            try mutation.readProjection(at: $0, count: $1, readingSource: read)
        }
        guard projected.imageFormat == .raw, projected.scheme == scheme, projected.logicalSectorBytes == Int(sector),
              projected.opticalVolume == nil, !projected.hasUnverifiedEmbeddedMap, !projected.hasUnverifiedExtendedPartition,
              let partition = projected.partitions.first(where: { $0.bytes == extent }), let volume = partition.fat32BootRecord,
              volume.capacity == UInt64(extent.count), volume.allocation?.checkedMirror == true else { throw Failure.invalidLayout }
        let reserve = UInt64(boot.fatWord(14, as: UInt16.self)), table = UInt64(boot.fatWord(36, as: UInt32.self))
        let tableBytes = Int(table * sector)
        guard reserve >= 9, (1...(768 << 10)).contains(tableBytes) else { throw Failure.unsupported }
        // The projected boot checks this geometry before any FAT access.
        let clusters = Int((volume.capacity / sector - reserve - 2 * table) / UInt64(boot[13]))
        let info = try [sector, backupOffset + sector].map { try read(start + $0, Int(sector)) }
        guard info.allSatisfy({ checkedFAT32FSInfo($0, clusters: clusters) }) else { throw Failure.invalidLayout }
        let first = start + reserve * sector
        let primary = try read(first, tableBytes), mirror = try read(first + UInt64(tableBytes), tableBytes)
        guard primary.count == tableBytes, primary == mirror else { throw Failure.invalidLayout }
        try checkFATChainTopology(primary, clusters: clusters, isFAT32: true, root: Int(boot.fatWord(44, as: UInt32.self)))
        return .init(projection: projected, mutation: mutation, informationSectors: info, side: side,
                     partitionID: scheme == .volumeOnly ? nil : partition.id, volumeLabel: volume.volumeLabel)
    }
}

private extension Data {
    func fatWord<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
