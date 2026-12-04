import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Recover one wholly erased boot region from its checked counterpart.
    @_spi(ApplicationOwnership)
    public struct ExFATBootRepair: Sendable, Equatable, CustomReflectable {
        public enum Region: Sendable { case main, backup }

        fileprivate let projection: RawDiskImageLayout
        fileprivate let mutation: DiskImageCopyLayout
        public let region: Region
        public var logicalSectorBytes: Int { projection.logicalSectorBytes ?? 512 }
        public let partitionID: Int?
        public let volumeLabel: String?
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsExFATBootRepair(row), row.byteCount == Int64(projection.byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.exFATBootRepair(byteCount: UInt64(count)) { offset, length in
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
    public static func supportsExFATBootRepair(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(1 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectExFATBootRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ExFATBootRepair {
        guard supportsExFATBootRepair(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try exFATBootRepair(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func exFATBootRepair(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> ExFATBootRepair {
        guard (1 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8),
              try !read(byteCount - 512, 4).elementsEqual("koly".utf8) else { throw Failure.unsupported }
        let (scheme, knownSector, extents) = try bootRepairExtents(for: .exFAT, byteCount: byteCount, read: read)
        struct Candidate {
            let extent: Range<UInt64>
            let region: ExFATBootRepair.Region
            let sector: Int
            let bytes: Data
        }
        func candidate(in extent: Range<UInt64>, sector: Int) throws -> Candidate? {
            guard extent.count >= 1 << 20, extent.count.isMultiple(of: sector) else { return nil }
            let regionBytes = 12 * sector, zeros = Data(count: regionBytes)
            let main = try read(extent.lowerBound, regionBytes)
            let backup = try read(extent.lowerBound + UInt64(regionBytes), regionBytes)
            let region: ExFATBootRepair.Region
            var survivor: Data
            if main == zeros { region = .main; survivor = backup }
            else if backup == zeros { region = .backup; survivor = main }
            else { return nil }
            guard checkedExFATRegion(survivor, sector: sector), survivor[106] == 0, survivor[107] == 0,
                  Int(survivor[108]) == sector.trailingZeroBitCount, survivor[110] == 1,
                  survivor[112] <= 100 || survivor[112] == 0xff else { return nil }
            // The reconstructed region has no retained current allocation
            // percentage. This field is excluded from its checksum.
            survivor[112] = 0xff
            return .init(extent: extent, region: region, sector: sector, bytes: survivor)
        }
        let widths = knownSector.map { [$0] } ?? [512, 4_096]
        let candidates = try extents.flatMap { extent in
            try widths.compactMap { sector in try candidate(in: extent, sector: sector) }
        }
        guard candidates.count == 1, let found = candidates.first else { throw Failure.unsupported }
        let extent = found.extent, region = found.region, verified = found.bytes, sector = found.sector
        let regionBytes = verified.count, zeros = Data(count: regionBytes)
        let slot = extent.lowerBound + (region == .backup ? UInt64(regionBytes) : 0)
        func replacement(_ bytes: Data) -> DiskImageCopyLayout {
            .init(range: 0..<byteCount, replacements: [.init(offset: slot, expecting: zeros, bytes: bytes)])
        }
        // Use a regular metadata projection to verify the allocation and
        // root while treating the surviving backup's dynamic flags as stale.
        let checked = replacement(verified)
        let projected = try readImage(byteCount: byteCount, checkingOpticalVolume: true) {
            try checked.readProjection(at: $0, count: $1, readingSource: read)
        }
        guard projected.imageFormat == .raw, projected.scheme == scheme, projected.logicalSectorBytes == sector,
              projected.opticalVolume == nil, !projected.hasUnverifiedEmbeddedMap, !projected.hasUnverifiedExtendedPartition,
              let partition = projected.partitions.first(where: { $0.bytes == extent }),
              let volume = partition.exFATBootRecord, volume.capacity == UInt64(extent.count),
              !volume.markedDirty, !volume.reportsMediaFailure, let metadata = volume.rootMetadata else {
            throw Failure.invalidLayout
        }
        // A backup cannot attest a clean main. Preserve the needs-check
        // indication in the output even after the structural checks above.
        var restored = verified
        if region == .main { restored[106] = 0x02 }
        return .init(projection: projected, mutation: replacement(restored), region: region,
                     partitionID: scheme == .volumeOnly ? nil : partition.id,
                     volumeLabel: metadata.volumeLabel)
    }
}
