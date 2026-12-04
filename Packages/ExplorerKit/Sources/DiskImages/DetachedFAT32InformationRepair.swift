import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Reconstruct only erased FAT32 FSInfo sectors from the checked FAT.
    @_spi(ApplicationOwnership)
    public struct FAT32InformationRepair: Sendable, Equatable, CustomReflectable {
        fileprivate let source: RawDiskImageLayout
        fileprivate let allocationWitness: Data
        fileprivate let mutation: DiskImageCopyLayout
        public let repairsMain: Bool
        public let repairsBackup: Bool
        public let freeClusters: UInt32
        public let partitionID: Int?
        public let volumeLabel: String?
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFAT32BootRepair(row), row.byteCount == Int64(source.byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.fat32InformationRepair(byteCount: UInt64(count)) { offset, length in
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
    public static func inspectFAT32InformationRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> FAT32InformationRepair {
        guard supportsFAT32BootRepair(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try fat32InformationRepair(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func fat32InformationRepair(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> FAT32InformationRepair {
        guard (32 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512) else { throw Failure.unsupported }
        let source = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard source.imageFormat == .raw, let width = source.logicalSectorBytes, [512, 4_096].contains(width),
              source.scheme == .guid || source.scheme == .volumeOnly || (width == 512 && source.scheme == .masterBootRecord),
              source.opticalVolume == nil, !source.hasUnverifiedEmbeddedMap, !source.hasUnverifiedExtendedPartition else {
            throw Failure.unsupported
        }
        let sector = UInt64(width)
        let erased = Data(count: Int(sector))
        let candidates = try source.partitions.compactMap { partition -> FAT32InformationRepair? in
            guard let record = partition.fat32BootRecord, record.capacity == UInt64(partition.bytes.count) else { return nil }
            let start = partition.bytes.lowerBound
            let boot = try read(start, Int(sector))
            guard boot.count == Int(sector), boot[16] == 2,
                  boot.fat32Field(28, as: UInt32.self) == start / sector,
                  boot.fat32Field(40, as: UInt16.self) == 0,
                  boot.fat32Field(48, as: UInt16.self) == 1, boot.fat32Field(50, as: UInt16.self) == 6 else { return nil }
            let reserved = UInt64(boot.fat32Field(14, as: UInt16.self))
            let tableSectors = UInt64(boot.fat32Field(36, as: UInt32.self)), tableBytes = Int(tableSectors * sector)
            guard reserved >= 9, (1...(768 << 10)).contains(tableBytes) else { return nil }
            let locations = [start + sector, start + 7 * sector]
            let info = try locations.map { try read($0, Int(sector)) }
            let missing = info.map { $0 == erased }
            guard missing.contains(true) else { return nil }
            let clusters = Int((record.capacity / sector - reserved - 2 * tableSectors) / UInt64(boot[13]))
            guard try read(start + 6 * sector, Int(sector)) == boot,
                  info.allSatisfy({ $0 == erased || checkedFAT32FSInfo($0, clusters: clusters)
                    && $0[4..<484].allSatisfy({ $0 == 0 }) && $0[496..<508].allSatisfy({ $0 == 0 }) }),
                  let allocation = record.allocation, allocation.checkedMirror else { throw Failure.invalidLayout }

            let first = start + reserved * sector
            let table = try read(first, tableBytes)
            guard table.count == tableBytes, try read(first + UInt64(tableBytes), tableBytes) == table else {
                throw Failure.invalidLayout
            }
            try checkFATChainTopology(table, clusters: clusters, isFAT32: true, root: Int(boot.fat32Field(44, as: UInt32.self)))
            let free = UInt32(allocation.freeBytes / UInt64(record.clusterBytes))
            let next = (2...clusters + 1).first { table.fat32Field($0 * 4, as: UInt32.self) == 0 }
            guard (free == 0) == (next == nil) else { throw Failure.invalidLayout }
            let reconstructed = FAT32FreeSpaceInformation.sector(freeClusters: free, nextFree: next.map(UInt32.init) ?? .max)
                + Data(count: width - 512)
            let replacements = zip(locations, missing).compactMap { offset, needsRepair -> DiskImageCopyLayout.Replacement? in
                needsRepair ? .init(offset: offset, expecting: erased, bytes: reconstructed) : nil
            }
            var digest = SHA256()
            digest.update(data: boot)
            digest.update(data: table)
            for bytes in info { digest.update(data: bytes) }
            return .init(source: source, allocationWitness: Data(digest.finalize()),
                mutation: .init(range: 0..<byteCount, replacements: replacements),
                repairsMain: missing[0], repairsBackup: missing[1], freeClusters: free,
                partitionID: source.scheme == .volumeOnly ? nil : partition.id, volumeLabel: record.volumeLabel)
        }
        guard candidates.count == 1, let repair = candidates.first else { throw Failure.unsupported }
        return repair
    }
}

private extension Data {
    func fat32Field<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
