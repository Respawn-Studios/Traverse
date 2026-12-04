import CryptoKit
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
import zlib

/// A checked on-disk partition map. It has no attachment or format authority.
public struct RawDiskImageLayout: Sendable, Equatable {
    public enum GUIDCheckIssue: Sendable, Equatable { case protectiveMBR, primary, backup, conflictingCopies }
    public enum Failure: Error, Sendable, Equatable {
        case unavailable, changed, unsupported, invalidLayout, unsupportedImageEncoding
        case guidCheck(GUIDCheckIssue)
    }
    public enum Scheme: Sendable, Equatable { case guid, masterBootRecord, applePartitionMap, volumeOnly, opticalDisc, unrecognized }
    public enum ImageFormat: Sendable, Equatable { case raw, udif, fixedVHD, qcow2 }
    public enum PartitionKind: Sendable, Equatable {
        case efi, apfs, macOSExtended, basicData, linuxData, ext4, fat16, fat32, exFAT, ntfs, appleHFS, partitionMap, freeSpace, other
    }

    public struct Container: Sendable, Equatable {
        public struct Checkpoint: Sendable, Equatable {
            public let transaction: UInt64
            public let volumeReferences: Int
        }

        public struct Volume: Identifiable, Sendable, Equatable {
            /// Encryption indicators in the checked volume superblock.
            public enum EncryptionFlags: Sendable, Equatable {
                case unencrypted, volumeKey, inconsistent

                init?(_ flags: UInt64) {
                    switch flags & 0x09 {
                    case 0x01: self = .unencrypted
                    case 0x08: self = .volumeKey
                    case 0x09: self = .inconsistent
                    default: return nil
                    }
                }
            }

            public enum Role: Sendable, Equatable {
                case unassigned, system, user, recovery, virtualMemory, preboot, installer, data, baseband
                case update, xart, hardware, backup, enterprise, prelogin, unrecognized(UInt16)

                init(_ code: UInt16) {
                    self = switch code {
                    case 0: .unassigned
                    case 1: .system
                    case 2: .user
                    case 4: .recovery
                    case 8: .virtualMemory
                    case 16: .preboot
                    case 32: .installer
                    case 1 << 6: .data
                    case 2 << 6: .baseband
                    case 3 << 6: .update
                    case 4 << 6: .xart
                    case 5 << 6: .hardware
                    case 6 << 6: .backup
                    case 9 << 6: .enterprise
                    case 11 << 6: .prelogin
                    default: .unrecognized(code)
                    }
                }
            }

            public struct Space: Sendable, Equatable {
                public let allocatedBytes: UInt64
                public let reserveBytes: UInt64
                public let quotaBytes: UInt64
            }

            public let id: Int
            public let name: String?
            public let uuid: UUID
            public let role: Role
            public let volumeGroup: UUID?
            public let caseSensitive: Bool
            public let encryptionFlags: EncryptionFlags?
            public let reportedFiles: UInt64
            public let reportedSnapshots: UInt64
            public let space: Space?
        }

        public let blockBytes: Int
        public let capacity: UInt64
        public let uuid: UUID?
        public let checkpoint: Checkpoint?
        public let volumes: [Volume]?
        let hasSinglePhysicalStore: Bool

        func isRoleFreeDataContainer(covering bytes: UInt64) -> Bool {
            guard capacity == bytes, uuid != nil, hasSinglePhysicalStore, let volumes, !volumes.isEmpty,
                  checkpoint?.volumeReferences == volumes.count else { return false }
            return volumes.allSatisfy { $0.role == .unassigned && $0.volumeGroup == nil }
        }
    }

    public typealias FAT32BootRecord = FATBootRecord

    public struct FATBootRecord: Sendable, Equatable {
        public struct Allocation: Sendable, Equatable {
            public let freeBytes: UInt64
            public let badClusters: UInt64
            public let checkedMirror: Bool
        }

        public enum AllocationIssue: Error, Sendable, Equatable {
            case disagreeingCopies, unverifiedEntries, inspectionLimit, unavailable
        }

        public let clusterBytes: Int
        public let capacity: UInt64
        public let volumeLabel: String?
        public let allocationCheck: Result<Allocation, AllocationIssue>
        public var allocation: Allocation? { try? allocationCheck.get() }
    }

    public struct ExFATBootRecord: Sendable, Equatable {
        public struct RootMetadata: Sendable, Equatable {
            public let volumeLabel: String?
            public let allocatedClusters: UInt64
            public let freeBytes: UInt64
        }

        public let clusterBytes: Int
        public let capacity: UInt64
        public let markedDirty: Bool
        public let reportsMediaFailure: Bool
        public let rootMetadata: RootMetadata?

        init(clusterBytes: Int, capacity: UInt64, markedDirty: Bool, reportsMediaFailure: Bool, rootMetadata: RootMetadata? = nil) {
            self.clusterBytes = clusterBytes
            self.capacity = capacity
            self.markedDirty = markedDirty
            self.reportsMediaFailure = reportsMediaFailure
            self.rootMetadata = rootMetadata
        }
    }

    public struct NTFSBootRecord: Sendable, Equatable {
        public struct VolumeMetadata: Sendable, Equatable {
            public let label: String?
            public let majorVersion: UInt8
            public let minorVersion: UInt8
            public let markedDirty: Bool
        }

        public let clusterBytes: Int
        public let fileRecordBytes: Int
        public let indexRecordBytes: Int
        /// The checked volume extent, including the reserved backup boot sector.
        public let capacity: UInt64
        public let volumeMetadata: VolumeMetadata?
        let hiddenSectors: UInt32
        let checkedCopySerial: UInt64?

        init(clusterBytes: Int, fileRecordBytes: Int, indexRecordBytes: Int, capacity: UInt64, volumeMetadata: VolumeMetadata? = nil,
             hiddenSectors: UInt32 = 0, checkedCopySerial: UInt64? = nil) {
            self.clusterBytes = clusterBytes
            self.fileRecordBytes = fileRecordBytes
            self.indexRecordBytes = indexRecordBytes
            self.capacity = capacity
            self.volumeMetadata = volumeMetadata
            self.hiddenSectors = hiddenSectors
            self.checkedCopySerial = checkedCopySerial
        }

        func rebased(to hiddenSectors: UInt32) -> Self {
            .init(clusterBytes: clusterBytes, fileRecordBytes: fileRecordBytes, indexRecordBytes: indexRecordBytes, capacity: capacity,
                volumeMetadata: volumeMetadata, hiddenSectors: hiddenSectors, checkedCopySerial: checkedCopySerial)
        }

        func matchesBootGeometry(_ other: Self) -> Bool {
            clusterBytes == other.clusterBytes && fileRecordBytes == other.fileRecordBytes
                && indexRecordBytes == other.indexRecordBytes && capacity == other.capacity
                && hiddenSectors == other.hiddenSectors && checkedCopySerial == other.checkedCopySerial
        }

        func bootOffsetPatches(at start: UInt64, newValue: UInt32) -> [DiskImageCopyLayout.Replacement] {
            var before = Data(count: 4), after = Data(count: 4)
            before.writeLittle(hiddenSectors, at: 0)
            after.writeLittle(newValue, at: 0)
            return [start + 28, start + capacity - 512 + 28].map { .init(offset: $0, expecting: before, bytes: after) }
        }
    }

    public struct HFSVolumeHeader: Sendable, Equatable {
        public enum Format: Sendable, Equatable { case hfsPlus, hfsX }
        public enum CatalogComparison: Sendable, Equatable { case caseSensitive, caseInsensitive }
        public struct CheckedCatalog: Sendable, Equatable {
            public let volumeLabel: String
            public let fileCount: Int
        }
        public let format: Format
        public let blockBytes: Int
        public let capacity: UInt64
        public let reportedFreeBytes: UInt64
        public let reportsJournal: Bool
        public let catalogComparison: CatalogComparison?
        public let checkedCatalog: CheckedCatalog?
    }

    public struct Ext4Superblock: Sendable, Equatable {
        public let volumeLabel: String?
        public let uuid: UUID?
        public let blockBytes: Int
        public let capacity: UInt64
        public let reportedFreeBytes: UInt64
        public let reportsJournal: Bool
        public let reportsErrors: Bool
        public let needsJournalRecovery: Bool
        public let markedReadOnly: Bool
    }

    public struct ISO9660Volume: Sendable, Equatable {
        public let name: String?
        public let blockBytes: Int
        public let capacity: UInt64
        public let number: Int
        public let volumeSetSize: Int
    }

    public struct Partition: Identifiable, Sendable, Equatable {
        public struct GUIDEntry: Sendable, Equatable {
            public let type: UUID
            public let identity: UUID
            public let name: String?
        }

        public let id: Int
        public let kind: PartitionKind
        public let bytes: Range<UInt64>
        public let guidEntry: GUIDEntry?
        public let apfsHeader: Container?
        public let fat16BootRecord: FATBootRecord?
        public let fat32BootRecord: FAT32BootRecord?
        public let exFATBootRecord: ExFATBootRecord?
        public let ntfsBootRecord: NTFSBootRecord?
        public let hfsVolumeHeader: HFSVolumeHeader?
        public let ext4Superblock: Ext4Superblock?

        var reportedDataCapacity: UInt64? {
            let capacities = [fat16BootRecord?.capacity, fat32BootRecord?.capacity, exFATBootRecord?.capacity,
                ntfsBootRecord?.capacity, hfsVolumeHeader?.capacity, ext4Superblock?.capacity].compactMap { $0 }
            return capacities.count == 1 ? capacities.first : nil
        }
    }

    public let byteCount: UInt64
    public let imageFormat: ImageFormat
    public let scheme: Scheme
    public let logicalSectorBytes: Int?
    public let partitions: [Partition]
    public let diskGUID: UUID?
    let guidUsableBytes: Range<UInt64>?
    public let fixedVHDIdentifier: UUID?
    public let opticalVolume: ISO9660Volume?
    public let hasUnverifiedEmbeddedMap: Bool
    public let hasUnverifiedExtendedPartition: Bool

    /// The occupied primary entry whose complete logical chain was checked.
    @_spi(ApplicationOwnership)
    public struct MBRExtendedContainer: Equatable, Sendable {
        public let primarySlot: Int
        public let bytes: Range<UInt64>
    }

    @_spi(ApplicationOwnership)
    public let extendedMBRContainer: MBRExtendedContainer?
    let udifVerification: UDIFVerification?

    enum UDIFVerification: Equatable, Sendable {
        case contiguous(UDIFDiskImage.ContiguousEvidence)
        case compressed(UDIFDiskImage.CompressedEvidence)

        init?(_ image: UDIFDiskImage) {
            if let contiguous = image.contiguousEvidence { self = .contiguous(contiguous) }
            else if let compressed = image.compressedEvidence { self = .compressed(compressed) }
            else { return nil }
        }
    }

    static let opticalSuffixes: Set<String> = ["iso", "cdr"]

    /// Unallocated extents within the GUID headers’ agreed usable interval.
    /// Contents of the extents have not been inspected.
    public var guidUnallocatedRanges: [Range<UInt64>]? {
        guard let usable = guidUsableBytes else { return nil }
        return unallocatedRanges(in: usable)
    }

    /// Whole sectors outside the checked primary partition ranges. The first
    /// sector is reserved, and a layout with an extended chain is excluded.
    @_spi(ApplicationOwnership)
    public var primaryMBRUnallocatedRanges: [Range<UInt64>]? {
        guard scheme == .masterBootRecord, !hasUnverifiedEmbeddedMap, !hasUnverifiedExtendedPartition,
              !partitions.isEmpty, partitions.allSatisfy({ (1...4).contains($0.id) }),
              let logicalSectorBytes else { return nil }
        let sector = UInt64(logicalSectorBytes)
        let end = byteCount / sector * sector
        guard end > sector else { return nil }
        return unallocatedRanges(in: sector..<end)
    }

    /// Whole sectors outside every primary MBR entry, including the extended
    /// container. This is layout information for Properties. Its gaps can contain data.
    @_spi(ApplicationOwnership)
    public var extendedMBROutsideUnallocatedRanges: [Range<UInt64>]? {
        guard scheme == .masterBootRecord, opticalVolume == nil, !hasUnverifiedEmbeddedMap, !hasUnverifiedExtendedPartition,
              let extendedMBRContainer, let logicalSectorBytes else { return nil }
        let sector = UInt64(logicalSectorBytes)
        let end = byteCount / sector * sector
        let primary = partitions.filter { (1...4).contains($0.id) }.map(\.bytes)
        let occupied = (primary + [extendedMBRContainer.bytes]).sorted { $0.lowerBound < $1.lowerBound }
        return Self.unallocatedRanges(in: sector..<end, occupied: occupied)
    }

    func unallocatedRanges(in usable: Range<UInt64>) -> [Range<UInt64>] {
        Self.unallocatedRanges(in: usable, occupied: partitions.lazy.map(\.bytes))
    }

    static func unallocatedRanges(in usable: Range<UInt64>, occupied: some Sequence<Range<UInt64>>) -> [Range<UInt64>] {
        var start = usable.lowerBound, ranges: [Range<UInt64>] = []
        for range in occupied {
            if start < range.lowerBound { ranges.append(start..<range.lowerBound) }
            start = range.upperBound
        }
        if start < usable.upperBound { ranges.append(start..<usable.upperBound) }
        return ranges
    }

    init(byteCount: UInt64, imageFormat: ImageFormat, scheme: Scheme, logicalSectorBytes: Int?, partitions: [Partition],
                 diskGUID: UUID? = nil, guidUsableBytes: Range<UInt64>? = nil, fixedVHDIdentifier: UUID? = nil,
                 opticalVolume: ISO9660Volume? = nil, hasUnverifiedEmbeddedMap: Bool = false,
                 hasUnverifiedExtendedPartition: Bool = false, extendedMBRContainer: MBRExtendedContainer? = nil,
                 udifVerification: UDIFVerification? = nil) {
        self.byteCount = byteCount
        self.imageFormat = imageFormat
        self.scheme = scheme
        self.logicalSectorBytes = logicalSectorBytes
        self.partitions = partitions
        self.diskGUID = diskGUID
        self.guidUsableBytes = guidUsableBytes
        self.fixedVHDIdentifier = fixedVHDIdentifier
        self.opticalVolume = opticalVolume
        self.hasUnverifiedEmbeddedMap = hasUnverifiedEmbeddedMap
        self.hasUnverifiedExtendedPartition = hasUnverifiedExtendedPartition
        self.extendedMBRContainer = extendedMBRContainer
        self.udifVerification = udifVerification
    }

    public static func supports(_ entry: FileEntry) -> Bool {
        let suffix = entry.url.pathExtension.lowercased()
        return entry.kind == .file && !entry.isDataless && entry.listedIdentity != nil && entry.byteCount.map { $0 >= 512 } == true
            && (["dmg", "udif", "img", "raw", "vhd", "qcow2", "apfs", "hfs", "hfsx", "ext4"].contains(suffix) || opticalSuffixes.contains(suffix))
    }

    @_spi(ApplicationOwnership)
    public static func supportsPartitionCopy(_ entry: FileEntry) -> Bool {
        supportsLinearPartitionCopy(entry) || supportsReadOnlyDMGPartitionEdit(entry) || MappedGUIDImage.supports(entry)
            && entry.byteCount.map { $0 <= (1 << 30) + 512 } == true
    }

    static func supportsLinearPartitionCopy(_ entry: FileEntry) -> Bool {
        supports(entry) && ["img", "raw", "vhd"].contains(entry.url.pathExtension.lowercased())
            && entry.byteCount.map { $0 <= (1 << 30) + 512 } == true
    }

    @_spi(ApplicationOwnership)
    public var copyableAPFSPartitions: [Partition] {
        guard scheme == .guid, imageFormat == .raw || imageFormat == .fixedVHD else { return [] }
        return partitions.filter { partition in
            let length = partition.bytes.upperBound - partition.bytes.lowerBound
            guard partition.kind == .apfs, partition.guidEntry != nil, (UInt64(1 << 20)...UInt64(1 << 30)).contains(length),
                  let container = partition.apfsHeader, container.capacity == length, container.uuid != nil,
                  container.hasSinglePhysicalStore, let checkpoint = container.checkpoint, checkpoint.volumeReferences > 0,
                  container.volumes?.count == checkpoint.volumeReferences else { return false }
            return true
        }
    }

    @_spi(ApplicationOwnership)
    public var copyablePartitions: [Partition] {
        guard (scheme == .guid || scheme == .masterBootRecord || scheme == .applePartitionMap),
              (imageFormat == .raw || imageFormat == .fixedVHD), !hasUnverifiedExtendedPartition else { return [] }
        let apfs = Set(copyableAPFSPartitions.map(\.id))
        return partitions.filter { partition in
            let length = partition.bytes.upperBound - partition.bytes.lowerBound
            guard (UInt64(1 << 20)...UInt64(1 << 30)).contains(length) else { return false }
            if let ext4 = partition.ext4Superblock {
                return ext4.capacity == length && ext4.uuid != nil && !ext4.reportsJournal
                    && !ext4.reportsErrors && !ext4.needsJournalRecovery
            }
            if let hfs = partition.hfsVolumeHeader { return hfs.capacity == length && !hfs.reportsJournal }
            if relocatableFATFormat(of: partition) != nil || checkedNTFSPartition(of: partition) != nil { return true }
            return apfs.contains(partition.id)
        }
    }

    func relocatableFATFormat(of partition: Partition) -> DiskImageCopyLayout.WrappedFilesystem? {
        guard !hasUnverifiedEmbeddedMap, let sector = logicalSectorBytes, [512, 4_096].contains(sector),
              scheme == .guid || scheme == .masterBootRecord && (1...4).contains(partition.id),
              partition.bytes.lowerBound > 0, partition.bytes.lowerBound.isMultiple(of: UInt64(sector)),
              partition.reportedDataCapacity == UInt64(partition.bytes.count) else { return nil }
        if sector == 512, partition.fat16BootRecord?.allocation?.checkedMirror == true { return .fat16 }
        if partition.fat32BootRecord?.allocation?.checkedMirror == true { return .fat32 }
        if let exFAT = partition.exFATBootRecord, !exFAT.markedDirty, !exFAT.reportsMediaFailure,
           exFAT.rootMetadata != nil { return .exFAT }
        return nil
    }

    func checkedNTFSPartition(of partition: Partition) -> NTFSBootRecord? {
        guard !hasUnverifiedEmbeddedMap, logicalSectorBytes == 512, partition.kind == .basicData,
              scheme == .guid || scheme == .masterBootRecord && (1...4).contains(partition.id),
              partition.bytes.lowerBound >= 512, partition.bytes.lowerBound.isMultiple(of: 512),
              let record = partition.ntfsBootRecord, record.checkedCopySerial != nil,
              record.capacity == UInt64(partition.bytes.count),
              record.hiddenSectors == 0 || UInt64(record.hiddenSectors) == partition.bytes.lowerBound / 512
        else { return nil }
        return record
    }

    @_spi(ApplicationOwnership)
    public static func prepareNewAPFSVolume(_ options: BlankDiskImageOptions, named name: String, in parent: URL,
        observing selection: FileOperationSelection, including selectedFiles: [FileEntry] = [],
        excluding roots: [URL], using operations: RecoverableFileOperations)
        async throws -> ReceivedFilePlan {
        guard options.layout.hasAPFS, let capacities = options.volumeCapacities,
              let label = BlankDiskImageOptions.normalizedVolumeLabel(options.volumeLabel, for: options.layout) else {
            throw FileOperationFailure.invalidRequest
        }
        let guid = options.layout.hasGUIDAPFS ? (disk: UUID(), partition: UUID()) : nil
        let start = guid == nil ? 0 : DiskImageCopyLayout.wrappedVolumeOffset
        let volume = APFSImageVolume(extent: start..<(start + capacities.first), label: label,
            caseSensitive: options.layout.caseSensitiveAPFS, allocation: options.apfsAllocation)
        let exchange: AuthoredExchangePartition?, secondAPFS: AuthoredAPFSPartition?
        if let second = capacities.second {
            guard let format = options.layout.secondVolumeFormat,
                  let name = format.volumeName(options.secondVolumeLabel) else {
                throw FileOperationFailure.invalidRequest
            }
            let start = volume.extent.upperBound
            let extent = start..<(start + second)
            if format.isAPFS {
                exchange = nil
                secondAPFS = .init(volume: .init(extent: extent, label: name, caseSensitive: format == .apfsCaseSensitive), id: UUID())
            } else {
                guard let authored = AuthoredExchangePartition(format: format, extent: extent, label: name, id: UUID())
                else { throw FileOperationFailure.invalidRequest }
                exchange = authored
                secondAPFS = nil
            }
        } else { exchange = nil; secondAPFS = nil }
        if options.includedFilesVolume != nil || !selectedFiles.isEmpty {
            guard let exchange, options.contentVolume == exchange.contentVolume else { throw FileOperationFailure.invalidRequest }
        }
        let capacity = UInt64(options.size.rawValue) << 20
        return try await operations.prepareDetachedAPFSImage(named: name, in: parent, observing: selection, chosenCloudRoots: roots,
            capacityMiB: options.size.rawValue, volume: volume, guid: guid, exchange: exchange,
            secondAPFS: secondAPFS, including: selectedFiles,
            logicalSectorSize: options.logicalSectorSize) { fd, byteCount, checksum, check in
            func readOutput(_ offset: UInt64, _ length: Int) throws -> Data {
                try check()
                return try read(fd, offset: offset, length: length)
            }
            let image: Self
            if let checksum {
                guard var envelope = try UDIFDiskImage.open(fileBytes: byteCount, checkingContiguousPayload: true, read: readOutput),
                      envelope.byteCount == capacity, envelope.contiguousEvidence?.checksum == checksum else {
                    throw FileOperationFailure.destinationChanged
                }
                image = try readLayout(byteCount: capacity) { offset, length in
                    try envelope.readBytes(at: offset, length: length, read: readOutput)
                }
            } else {
                guard byteCount == capacity else { throw FileOperationFailure.destinationChanged }
                image = try readLayout(byteCount: capacity, read: readOutput)
            }
            guard image.partitions.count == (exchange == nil && secondAPFS == nil ? 1 : 2), let partition = image.partitions.first,
                  matchesAuthoredAPFS(partition, volume: volume) else {
                throw FileOperationFailure.destinationChanged
            }
            if let guid {
                guard image.scheme == .guid, image.logicalSectorBytes == options.logicalSectorSize.rawValue, image.diskGUID == guid.disk,
                      partition.id == 1, partition.guidEntry?.identity == guid.partition,
                      partition.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true
                else { throw FileOperationFailure.destinationChanged }
                if let exchange {
                    let second = image.partitions[1]
                    guard second.id == 2, second.kind == .basicData, second.bytes == exchange.extent,
                          second.guidEntry?.identity == exchange.id,
                          second.guidEntry?.name?.utf16.elementsEqual(exchange.label.utf16) == true,
                          PartitionAddition.matches(second, format: exchange.format, label: exchange.label),
                          exchange.format != .fat32 || second.fat32BootRecord?.allocation?.checkedMirror == true else {
                        throw FileOperationFailure.destinationChanged
                    }
                }
                if let other = secondAPFS {
                    let second = image.partitions[1]
                    guard second.id == 2, second.guidEntry?.identity == other.id,
                          second.guidEntry?.name?.utf16.elementsEqual(other.volume.label.utf16) == true,
                          matchesAuthoredAPFS(second, volume: other.volume),
                          let firstContainer = partition.apfsHeader?.uuid, let firstVolume = partition.apfsHeader?.volumes?.first?.uuid,
                          let secondContainer = second.apfsHeader?.uuid, let secondVolume = second.apfsHeader?.volumes?.first?.uuid,
                          Set([guid.disk, guid.partition, other.id, firstContainer, firstVolume, secondContainer, secondVolume]).count == 7
                    else { throw FileOperationFailure.destinationChanged }
                }
            } else {
                guard image.scheme == .volumeOnly, image.diskGUID == nil, partition.guidEntry == nil else {
                    throw FileOperationFailure.destinationChanged
                }
            }
        }
    }

    static func matchesAuthoredAPFS(_ partition: Partition, volume: APFSImageVolume) -> Bool {
        guard partition.kind == .apfs, partition.bytes == volume.extent, let container = partition.apfsHeader,
              container.blockBytes == 4_096, container.isRoleFreeDataContainer(covering: volume.byteCount),
              let uuid = container.uuid, let volumes = container.volumes, volumes.count == 1, let authored = volumes.first
        else { return false }
        if !volume.allocation.isDefault {
            guard let space = authored.space,
                  space.reserveBytes == UInt64(volume.allocation.reserveMiB) << 20,
                  space.quotaBytes == UInt64(volume.allocation.quotaMiB) << 20 else { return false }
        }
        return authored.uuid != uuid && authored.name == volume.label
            && authored.caseSensitive == volume.caseSensitive && authored.encryptionFlags == .unencrypted
            && authored.reportedFiles == 0 && authored.reportedSnapshots == 0
    }

    @_spi(ApplicationOwnership)
    public func prepareAPFSPartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
        observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
        async throws -> ReceivedFilePlan {
        guard copyableAPFSPartitions.contains(where: { $0.id == id }) else { throw Failure.unsupported }
        return try await preparePartitionCopy(id, of: entry, named: name, observing: selection, excluding: roots, using: operations)
    }

    @_spi(ApplicationOwnership)
    public func preparePartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
        observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
        async throws -> ReceivedFilePlan {
        try await preparePartitionCopy(id, of: entry, named: name, observing: selection, excluding: roots, using: operations,
            mapping: nil)
    }

    @_spi(ApplicationOwnership)
    public struct PartitionCopy: Sendable {
        let layout: RawDiskImageLayout
        let mapping: MappedGUIDImage?
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public var partitions: [Partition] { layout.copyablePartitions }

        public func prepare(_ id: Int, of entry: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            if let readOnlyDMG {
                return try await layout.prepareUDIFPartitionCopy(id, of: entry, named: name,
                    observing: selection, excluding: roots, using: operations, from: readOnlyDMG)
            }
            return try await layout.preparePartitionCopy(id, of: entry, named: name, observing: selection, excluding: roots,
                using: operations, mapping: mapping)
        }
    }

    @_spi(ApplicationOwnership)
    public static func inspectPartitionCopy(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PartitionCopy {
        guard supportsPartitionCopy(entry) else { throw Failure.unsupported }
        if supportsLinearPartitionCopy(entry) {
            return .init(layout: try await inspect(entry, excluding: roots, retaining: access), mapping: nil, readOnlyDMG: nil)
        }
        let suffix = entry.url.pathExtension.lowercased()
        return try await inspectImageFile(entry, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try Self.read(fd, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(entry) {
                let (table, image) = try checkedReadOnlyDMGPartitionTable(fileBytes: count, read: read)
                return .init(layout: table.layout, mapping: nil, readOnlyDMG: image)
            }
            let mapping = try MappedGUIDImage(extension: suffix, fileBytes: count, check: { try Task.checkCancellation() }, read: read)
            return .init(layout: try mapping.checkedPartitionCopyLayout(read: read), mapping: mapping, readOnlyDMG: nil)
        }
    }

    func preparePartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
        observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
        mapping: MappedGUIDImage?) async throws -> ReceivedFilePlan {
        let suffix = entry.url.pathExtension.lowercased()
        guard mapping.map({ $0.fileExtension == suffix && Self.supportsPartitionCopy(entry) })
                ?? Self.supportsLinearPartitionCopy(entry),
              let partition = copyablePartitions.first(where: { $0.id == id }) else {
            throw Failure.unsupported
        }
        let expected = self
        let guest = mapping?.layout
        do {
            return try await operations.prepareDiskImageCopy(entry, named: name, observing: selection, chosenCloudRoots: roots) {
                fd, count, check in
                guard entry.byteCount == Int64(count) else { throw FileOperationFailure.sourceChanged }
                func read(_ offset: UInt64, _ length: Int) throws -> Data {
                    try check()
                    return try Self.read(fd, offset: offset, length: length)
                }
                let live: Self
                if let mapping {
                    guard try MappedGUIDImage(extension: suffix, fileBytes: UInt64(count), check: check, read: read) == mapping
                    else { throw FileOperationFailure.sourceChanged }
                    live = try mapping.checkedPartitionCopyLayout(read: read)
                } else {
                    live = try Self.readImage(byteCount: UInt64(count), checkingFixedVHD: suffix == "vhd", read: read)
                }
                guard live == expected else { throw FileOperationFailure.sourceChanged }
                func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                    if let guest { return try guest.readProjection(at: offset, count: length, readingSource: read) }
                    return try read(offset, length)
                }
                let output = try live.standaloneLayout(for: partition, reading: readGuest)
                if partition.apfsHeader == nil {
                    // Reparse the exact output at offset zero before publishing it without the enclosing map.
                    _ = try live.checkedStandaloneCopy(of: partition) {
                        try output.readProjection(at: $0, count: $1, readingSource: readGuest)
                    }
                }
                if let guest { return try guest.applyingMappedVolumeCopy(output) }
                return output
            }
        } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
        catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
        catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
        catch is Failure { throw FileOperationFailure.sourceChanged }
    }

    func standaloneLayout(for partition: Partition, reading read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
        let span = partition.bytes
        if let format = relocatableFATFormat(of: partition), let sector = logicalSectorBytes {
            let patches = try Self.relocatedBootPatches(for: format, volumeBytes: UInt64(span.count), sector: UInt64(sector),
                from: span.lowerBound, to: 0) { offset, length in try read(span.lowerBound + offset, length) }
            return .init(range: span, replacements: patches, partitionSource: .rebasedVolume(span))
        }
        if let ntfs = checkedNTFSPartition(of: partition) {
            return .init(range: span, replacements: ntfs.bootOffsetPatches(at: 0, newValue: 0), partitionSource: .rebasedNTFS(span))
        }
        return .init(range: span)
    }

    func checkedStandaloneCopy(of partition: Partition, reading read: (UInt64, Int) throws -> Data) throws -> Self {
        let bytes = UInt64(partition.bytes.count), ntfs = checkedNTFSPartition(of: partition)
        let usesBootSector = relocatableFATFormat(of: partition) != nil || ntfs != nil
        let output = if usesBootSector { try Self.readStandaloneVolumeImage(byteCount: bytes, read: read) }
            else { try Self.readLayout(byteCount: bytes, read: read) }
        guard output.scheme == .volumeOnly, let bare = output.partitions.first, output.partitions.count == 1, bare.bytes == 0..<bytes,
              !usesBootSector || output.logicalSectorBytes == logicalSectorBytes, bare.apfsHeader == partition.apfsHeader,
              bare.ext4Superblock == partition.ext4Superblock, bare.hfsVolumeHeader == partition.hfsVolumeHeader,
              bare.fat16BootRecord == partition.fat16BootRecord, bare.fat32BootRecord == partition.fat32BootRecord,
              bare.exFATBootRecord == partition.exFATBootRecord, bare.ntfsBootRecord == ntfs?.rebased(to: 0) else {
            throw FileOperationFailure.unsupported
        }
        return output
    }

    func prepareUDIFPartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
        observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
        from image: PartitionAddition.CheckedReadOnlyDMG) async throws -> ReceivedFilePlan {
        guard Self.supportsReadOnlyDMGPartitionEdit(entry), entry.byteCount == Int64(image.fileBytes), image.guestBytes == byteCount,
              scheme == .guid, logicalSectorBytes == 512, let partition = copyablePartitions.first(where: { $0.id == id }) else {
            throw Failure.unsupported
        }
        let prepare: @Sendable (Int32, @Sendable () throws -> Void) throws -> UDIFCopyEdit = { fd, check in
            do {
                var wrapper = try image.reopen(fd, check: check)
                func readGuest(_ offset: UInt64, _ count: Int) throws -> Data {
                    try wrapper.readBytes(at: offset, length: count) {
                        try check()
                        return try Self.read(fd, offset: $0, length: $1)
                    }
                }
                guard try Self.checkedGUIDImage(byteCount: byteCount, read: readGuest).geometry == self else {
                    throw FileOperationFailure.sourceChanged
                }
                let projection = try standaloneLayout(for: partition, reading: readGuest)
                let expected = try checkedStandaloneCopy(of: partition) {
                    try projection.readProjection(at: $0, count: $1, readingSource: readGuest)
                }
                return UDIFCopyEdit(layout: projection) { output, check in
                    let live = try checkedStandaloneCopy(of: partition) { offset, length in
                        try check()
                        return try Self.read(output, offset: offset, length: length)
                    }
                    guard live == expected else { throw FileOperationFailure.destinationChanged }
                }
            } catch is Failure { throw FileOperationFailure.sourceChanged }
        }
        return try await image.prepareRawCopy(of: entry, named: name, observing: selection, excluding: roots,
            using: operations, prepareEdit: prepare)
    }

    @_spi(ApplicationOwnership)
    public struct VolumeGUIDCopy: Sendable, CustomReflectable {
        let original: RawDiskImageLayout
        let format: DiskImageCopyLayout.WrappedFilesystem
        let bootPatches: [DiskImageCopyLayout.Replacement]
        let sectorSize: BlankDiskImageOptions.LogicalSectorSize
        public let outputByteCount: UInt64
        public var logicalSectorBytes: Int { sectorSize.rawValue }
        public var adjustsBootOffsets: Bool { !bootPatches.isEmpty }
        public var filesystem: String {
            switch format {
            case .apfs: "APFS"
            case .hfs: original.partitions.first?.hfsVolumeHeader?.format == .hfsX ? "HFSX" : "HFS+"
            case .ext4: "ext4"
            case .fat16: "FAT16"
            case .fat32: "FAT32"
            case .exFAT: "exFAT"
            case .ntfs: "NTFS"
            }
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsVolumeGUIDCopy(row), row.byteCount == Int64(original.byteCount),
                  let source = original.partitions.first else { throw FileOperationFailure.invalidRequest }
            let diskID = UUID(), partitionID = UUID()
            let label = filesystem + " Volume"
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, size, check in
                    guard UInt64(size) == original.byteCount else { throw FileOperationFailure.sourceChanged }
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    let actual = try RawDiskImageLayout.readStandaloneVolumeImage(byteCount: original.byteCount, read: read)
                    guard actual == original,
                          try RawDiskImageLayout.wrappedBootPatches(for: format, volumeBytes: original.byteCount,
                            sector: UInt64(logicalSectorBytes), read: read) == bootPatches
                    else { throw FileOperationFailure.sourceChanged }
                    let mutation = try DiskImageCopyLayout.wrappingVolume(size: original.byteCount, outputSize: outputByteCount,
                        filesystem: format, name: label, diskID: diskID, partitionID: partitionID, bootPatches: bootPatches,
                        sectorSize: sectorSize)
                    let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount) { offset, length in
                        try mutation.readProjection(at: offset, count: length, readingSource: read)
                    }
                    let start = DiskImageCopyLayout.wrappedVolumeOffset
                    guard result.scheme == .guid, result.logicalSectorBytes == logicalSectorBytes, result.diskGUID == diskID,
                          result.partitions.count == 1, let new = result.partitions.first,
                          new.guidEntry?.identity == partitionID, new.guidEntry?.name == label,
                          new.bytes == start..<(start + original.byteCount),
                          new.apfsHeader == source.apfsHeader,
                          new.hfsVolumeHeader == source.hfsVolumeHeader,
                          new.ext4Superblock == source.ext4Superblock,
                          new.fat16BootRecord == source.fat16BootRecord, new.fat32BootRecord == source.fat32BootRecord,
                          new.exFATBootRecord == source.exFATBootRecord, new.ntfsBootRecord == source.ntfsBootRecord
                    else { throw Failure.invalidLayout }
                    return mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsVolumeGUIDCopy(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw", "apfs", "hfs", "hfsx", "ext4"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(1 << 20)...Int64((1 << 30) - (1 << 20) - DiskImageCopyLayout.standardGUIDBackupBytes)).contains($0)
                && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectVolumeGUIDCopy(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> VolumeGUIDCopy {
        guard supportsVolumeGUIDCopy(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            func readSource(_ offset: UInt64, _ count: Int) throws -> Data {
                try read(fd, offset: offset, length: count)
            }
            let (volume, format, sectorSize) = try checkedStandaloneDataVolume(byteCount: size, read: readSource)
            let patches = try wrappedBootPatches(for: format, volumeBytes: size, sector: UInt64(sectorSize.rawValue), read: readSource)
            let end = DiskImageCopyLayout.wrappedVolumeOffset + size + DiskImageCopyLayout.guidBackupBytes(for: sectorSize)
            let unit: UInt64 = 1 << 20
            let outputSize = ((end + unit - 1) / unit) * unit
            guard outputSize <= 1 << 30 else { throw Failure.unsupported }
            return .init(original: volume, format: format, bootPatches: patches, sectorSize: sectorSize, outputByteCount: outputSize)
        }
    }

    static func checkedStandaloneDataVolume(byteCount size: UInt64, read: (UInt64, Int) throws -> Data) throws
        -> (RawDiskImageLayout, DiskImageCopyLayout.WrappedFilesystem, BlankDiskImageOptions.LogicalSectorSize) {
        let volume = try readStandaloneVolumeImage(byteCount: size, read: read)
        guard volume.imageFormat == .raw, volume.scheme == .volumeOnly,
              volume.opticalVolume == nil, !volume.hasUnverifiedEmbeddedMap,
              volume.partitions.count == 1, let partition = volume.partitions.first,
              partition.bytes == 0..<size else { throw Failure.unsupported }
        let format: DiskImageCopyLayout.WrappedFilesystem
        if partition.apfsHeader?.isRoleFreeDataContainer(covering: size) == true { format = .apfs }
        else if let hfs = partition.hfsVolumeHeader, hfs.capacity == size, !hfs.reportsJournal { format = .hfs }
        else if let ext4 = partition.ext4Superblock, ext4.capacity == size, ext4.uuid != nil,
                !ext4.reportsJournal, !ext4.reportsErrors, !ext4.needsJournalRecovery, !ext4.markedReadOnly { format = .ext4 }
        else if volume.logicalSectorBytes == 512, partition.fat16BootRecord?.allocation?.checkedMirror == true { format = .fat16 }
        else if volume.logicalSectorBytes.map({ [512, 4_096].contains($0) }) == true,
                partition.fat32BootRecord?.allocation?.checkedMirror == true { format = .fat32 }
        else if volume.logicalSectorBytes.map({ [512, 4_096].contains($0) }) == true, let exFAT = partition.exFATBootRecord,
                !exFAT.markedDirty, !exFAT.reportsMediaFailure, exFAT.rootMetadata != nil { format = .exFAT }
        else if volume.logicalSectorBytes == 512, let ntfs = partition.ntfsBootRecord,
                ntfs.capacity == size, ntfs.checkedCopySerial != nil, ntfs.hiddenSectors == 0 { format = .ntfs }
        else { throw Failure.unsupported }
        let sectorSize: BlankDiskImageOptions.LogicalSectorSize =
            (format == .fat32 || format == .exFAT) && volume.logicalSectorBytes == 4_096 ? .fourKiB : .bytes512
        return (volume, format, sectorSize)
    }

    @_spi(ApplicationOwnership)
    public struct StandaloneVolumeFormatting: Sendable, Equatable, CustomReflectable {
        public enum Container: String, Sendable {
            case vhd, vhdx, qcow2

            public var title: String {
                switch self {
                case .vhd: "Fixed VHD"
                case .vhdx: "Fixed VHDX"
                case .qcow2: "QCOW2"
                }
            }
        }

        enum Source: Sendable, Equatable {
            case raw
            case fixedVHD(DetachedFixedVHD)
            case mapped(MappedGUIDImage)
            case readOnlyDMG(UDIFDiskImage.ContiguousEvidence, EntrySnapshot)
            case compressedDMG(CheckedCompressedDMG)
        }
        let geometry: RawDiskImageLayout
        let sectorSize: BlankDiskImageOptions.LogicalSectorSize
        let source: Source
        let fileBytes: UInt64
        public let sourceFormat: BlankDiskImageOptions.PartitionFormat?
        public var isZeroFilled: Bool { geometry.scheme == .unrecognized }
        public var sourceName: String { sourceFormat?.rawValue ?? "NTFS" }
        public var sourceContainer: String? {
            switch source {
            case .raw: nil
            case .fixedVHD: "VHD"
            case .mapped(let mapped): mapped.formatName
            case .readOnlyDMG: "read-only DMG"
            case .compressedDMG: "compressed read-only DMG"
            }
        }
        public var byteCount: UInt64 { geometry.byteCount }
        public var alternativeContainer: Container? {
            switch source {
            case .raw, .readOnlyDMG, .compressedDMG: nil
            case .fixedVHD: byteCount.isMultiple(of: FixedVHDFooter.exactGeometryAlignment) ? .vhd : nil
            case .mapped(.fixedVHDX(let image)):
                VHDXDiskImage.canAuthorStandalone(capacity: byteCount,
                    logicalSectorBytes: UInt64(image.metadata.logicalSectorBytes)) ? .vhdx : nil
            case .mapped(.qcow2):
                QCOW2Conversion.AuthoredLayout(capacity: byteCount) == nil ? nil : .qcow2
            }
        }
        public var formats: [BlankDiskImageOptions.PartitionFormat] {
            BlankDiskImageOptions.PartitionFormat.allCases.filter {
                $0.canCreateEmptyPartition(at: 0..<byteCount, sectorSize: sectorSize)
            }
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, format: BlankDiskImageOptions.PartitionFormat, label: String,
            apfsAllocation: BlankDiskImageOptions.APFSAllocation = .init(), outputContainer: Container? = nil, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsStandaloneVolumeFormatting(row), row.byteCount == Int64(fileBytes),
                  formats.contains(format), let label = format.volumeName(label),
                  outputContainer == nil || outputContainer == alternativeContainer,
                  format.isAPFS ? apfsAllocation.fits(capacityBytes: byteCount) : apfsAllocation.isDefault else {
                throw FileOperationFailure.invalidRequest
            }
            let extent = 0..<byteCount
            let apfs = format.isAPFS ? APFSImageVolume(extent: extent, label: label,
                caseSensitive: format == .apfsCaseSensitive, allocation: apfsAllocation) : nil
            let volumeID = UUID(), serial = UInt32.random(in: 1...UInt32.max), timestamp = Date()
            let suffix = row.url.pathExtension.lowercased()
            let footer = try outputContainer == .vhd ? FixedVHDFooter.make(capacity: byteCount, created: timestamp) : nil
            let fixed = outputContainer == .vhdx
                ? VHDXDiskImage.FixedHeader(capacity: byteCount, sectorBytes: sectorSize.rawValue) : nil
            let qcow = outputContainer == .qcow2 ? QCOW2Conversion.AuthoredLayout(capacity: byteCount) : nil
            let clusters = qcow?.metadata ?? []
            let outputFormat: DiskImageCopyLayout.OutputFormat
            let wrapper: DiskImageCopyLayout?
            switch outputContainer {
            case nil: outputFormat = .raw; wrapper = nil
            case .vhd: outputFormat = .reformattedFixedVHD; wrapper = nil
            case .vhdx:
                guard let fixed else { throw FileOperationFailure.invalidRequest }
                outputFormat = .fixedVHDX; wrapper = fixed.layout
            case .qcow2:
                guard let qcow else { throw FileOperationFailure.invalidRequest }
                outputFormat = .qcow2; wrapper = qcow.copying(with: clusters)
            }
            let verifyOutput: @Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void =
                { fd, size, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    let result: RawDiskImageLayout
                    if let fixed {
                        let output = try VHDXDiskImage.rawCopy(byteCount: size, reading: read)
                        guard fixed.matches(output) else { throw FileOperationFailure.destinationChanged }
                        result = try RawDiskImageLayout.readStandaloneVolumeImage(byteCount: byteCount) {
                            try output.layout.readProjection(at: $0, count: $1, readingSource: read)
                        }
                    } else if let qcow {
                        guard size == qcow.fileBytes else { throw FileOperationFailure.destinationChanged }
                        for cluster in clusters {
                            guard try read(cluster.offset, cluster.bytes.count) == cluster.bytes
                            else { throw FileOperationFailure.destinationChanged }
                        }
                        let output = try QCOW2DiskImage(fileBytes: size, check: check, read: read)
                        guard output.capacity == byteCount else { throw FileOperationFailure.destinationChanged }
                        result = try RawDiskImageLayout.readStandaloneVolumeImage(byteCount: byteCount) {
                            try output.readGuest(at: $0, count: $1, from: read)
                        }
                    } else {
                        let footerCount = footer?.count ?? 0
                        guard size == byteCount + UInt64(footerCount) else { throw FileOperationFailure.destinationChanged }
                        if let footer {
                            guard try read(byteCount, footerCount) == footer else { throw FileOperationFailure.destinationChanged }
                        }
                        result = try RawDiskImageLayout.readStandaloneVolumeImage(byteCount: byteCount, read: read)
                    }
                    guard result.scheme == .volumeOnly, result.imageFormat == .raw,
                          result.partitions.count == 1, let part = result.partitions.first, part.bytes == extent
                    else { throw FileOperationFailure.destinationChanged }
                    let matches = if let apfs { RawDiskImageLayout.matchesAuthoredAPFS(part, volume: apfs) }
                        else { PartitionAddition.matches(part, format: format, label: label) }
                    guard matches, part.hfsVolumeHeader.map({ $0.checkedCatalog?.volumeLabel == label
                        && $0.checkedCatalog?.fileCount == 0 }) ?? true else { throw FileOperationFailure.destinationChanged }
                }
            let formatVolume: @Sendable (DiskImageCopyLayout.StandaloneImageTrailer, @Sendable () throws -> Void) throws -> DiskImageCopyLayout =
                { trailer, check in
                    let replacements = if apfs == nil {
                        try DiskImageCopyLayout.blankPartition(format, at: extent, label: label, sectorSize: sectorSize,
                            serial: serial, volumeID: volumeID, timestamp: timestamp, check: check)
                    } else { [DiskImageCopyLayout.Replacement]() }
                    let outputLength = byteCount + UInt64(footer?.count ?? 0)
                    let updates = replacements + (footer.map { [.init(offset: byteCount, bytes: $0)] } ?? [])
                    return .init(range: extent, outputByteCount: outputLength, replacements: updates,
                        partitionSource: .formatStandaloneVolume(extent, discardingTrailer: trailer), authoredAPFSVolume: apfs)
                }
            do {
                if case .compressedDMG(let image) = source {
                    // The compressed reader still verifies every original
                    // decoded byte before it can publish the empty raw output.
                    return try await image.prepareRawCopy(of: row, named: name, observing: selection, excluding: roots, using: operations) { _, check in
                        .init(layout: try formatVolume(.none, check)) { fd, check in
                            try verifyOutput(fd, byteCount, check)
                        }
                    }
                }
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: outputFormat, checkingOutput: verifyOutput, checkingLayout: { fd, size, check in
                        guard UInt64(size) == fileBytes else { throw FileOperationFailure.sourceChanged }
                        let original = try RawDiskImageLayout.checkedStandaloneFormattingImage(suffix: suffix,
                            fileBytes: fileBytes, fd: fd, check: check)
                        guard original == self else { throw FileOperationFailure.sourceChanged }
                        let trailer: DiskImageCopyLayout.StandaloneImageTrailer = switch source {
                        case .raw, .mapped, .compressedDMG: .none
                        case .fixedVHD: .fixedVHD
                        case .readOnlyDMG: .readOnlyDMG(bytes: fileBytes - byteCount)
                        }
                        let change = try formatVolume(trailer, check)
                        if case .mapped(let mapped) = source {
                            if let wrapper {
                                return try mapped.layout.formattingMappedStandaloneVolume(change, in: wrapper, as: outputFormat)
                            }
                            return try mapped.layout.formattingMappedStandaloneVolume(change)
                        }
                        return change
                    })
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsStandaloneVolumeFormatting(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) { return row.byteCount.map { $0 <= (1 << 30) + 512 } == true }
        guard supports(row), let bytes = row.byteCount else { return false }
        let suffix = row.url.pathExtension.lowercased()
        if suffix == "dmg" || suffix == "udif" { return (513...1 << 30).contains(bytes) }
        return ["img", "raw", "apfs", "hfs", "hfsx", "ext4", "vhd"].contains(suffix)
            && (64 << 20...1 << 30).contains(bytes) && bytes.isMultiple(of: 512)
    }

    @_spi(ApplicationOwnership)
    public static func inspectStandaloneVolumeFormatting(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> StandaloneVolumeFormatting {
        guard supportsStandaloneVolumeFormatting(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            let offer = try checkedStandaloneFormattingImage(suffix: suffix, fileBytes: size, fd: fd,
                check: { try Task.checkCancellation() })
            if case .readOnlyDMG(let envelope, let identity) = offer.source {
                // Check the full data fork once. Later layout reads require the same
                // file snapshot (including ctime) and exact envelope. No guest data
                // is copied to the newly formatted volume.
                var checksum: UInt32 = 0, offset: UInt64 = 0
                while offset < offer.byteCount {
                    try Task.checkCancellation()
                    let length = Int(min(64 << 10, offer.byteCount - offset))
                    checksum = UDIFImageFooter.checksum(try read(fd, offset: offset, length: length), updating: checksum)
                    offset += UInt64(length)
                }
                guard checksum == envelope.checksum else { throw Failure.invalidLayout }
                guard try EntrySnapshot(fd: fd) == identity else { throw Failure.changed }
            }
            return offer
        }
    }

    static func checkedStandaloneFormattingImage(suffix: String, fileBytes: UInt64, fd: Int32,
        check: () throws -> Void) throws -> StandaloneVolumeFormatting {
        func read(_ offset: UInt64, _ length: Int) throws -> Data {
            try check()
            return try Self.read(fd, offset: offset, length: length)
        }
        let source: StandaloneVolumeFormatting.Source
        let capacity: UInt64
        let wrapperSector: UInt64?
        switch suffix {
        case "vhd":
            let fixed = try DetachedFixedVHD(fileBytes: fileBytes, read: read)
            source = .fixedVHD(fixed); capacity = fixed.capacity; wrapperSector = 512
        case "vhdx", "qcow2":
            let mapped = try MappedGUIDImage(extension: suffix, fileBytes: fileBytes, check: check, read: read)
            source = .mapped(mapped); capacity = mapped.capacity; wrapperSector = mapped.logicalSectorBytes
        case "dmg", "udif":
            let identity = try EntrySnapshot(fd: fd)
            guard var image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true,
                checkingCompressedPayload: true, read: read) else {
                throw Failure.unsupportedImageEncoding
            }
            if image.compressedEvidence != nil {
                guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(image.byteCount) else { throw Failure.unsupported }
                let volume = try checkedStandaloneDataVolume(byteCount: image.byteCount) {
                    try image.readBytes(at: $0, length: $1, read: read)
                }
                let compressed = try CheckedCompressedDMG(inspecting: &image, fileBytes: fileBytes, read: read)
                guard try EntrySnapshot(fd: fd) == identity else { throw Failure.changed }
                return try checkedStandaloneFormattingOffer(volume, wrapperSector: 512,
                    source: .compressedDMG(compressed), fileBytes: fileBytes)
            }
            guard let envelope = image.contiguousEvidence, image.byteCount < fileBytes else { throw Failure.unsupportedImageEncoding }
            source = .readOnlyDMG(envelope, identity); capacity = image.byteCount; wrapperSector = 512
        default:
            source = .raw; capacity = fileBytes; wrapperSector = nil
        }
        guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(capacity) else { throw Failure.unsupported }
        func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
            try check()
            switch source {
            case .raw, .readOnlyDMG:
                guard offset <= capacity, length >= 0, UInt64(length) <= capacity - offset else { throw Failure.invalidLayout }
                return try read(offset, length)
            case .fixedVHD(let fixed): return try fixed.readGuest(at: offset, count: length, using: read)
            case .mapped(let mapped): return try mapped.layout.readProjection(at: offset, count: length, readingSource: read)
            case .compressedDMG: throw Failure.invalidLayout
            }
        }
        let volume: RawDiskImageLayout, format: DiskImageCopyLayout.WrappedFilesystem, sector: BlankDiskImageOptions.LogicalSectorSize
        do { (volume, format, sector) = try checkedStandaloneDataVolume(byteCount: capacity, read: readGuest) }
        catch Failure.unsupported where suffix != "dmg" && suffix != "udif"
            && (wrapperSector != nil || suffix == "img" || suffix == "raw") {
            // Inspect the entire pinned extent. A missing signature also
            // describes unknown formats, so an unrecognized header alone
            // never establishes a blank source.
            let sector: BlankDiskImageOptions.LogicalSectorSize = wrapperSector == 4_096 ? .fourKiB : .bytes512
            guard capacity.isMultiple(of: UInt64(sector.rawValue)), try isZeroFilled(0..<capacity, read: readGuest)
            else { throw Failure.unsupported }
            let blank = RawDiskImageLayout(byteCount: capacity, imageFormat: .raw, scheme: .unrecognized,
                logicalSectorBytes: nil, partitions: [])
            let offer = StandaloneVolumeFormatting(geometry: blank, sectorSize: sector,
                source: source, fileBytes: fileBytes, sourceFormat: nil)
            guard !offer.formats.isEmpty else { throw Failure.unsupported }
            return offer
        }
        return try checkedStandaloneFormattingOffer((volume, format, sector), wrapperSector: wrapperSector,
            source: source, fileBytes: fileBytes)
    }

    static func checkedStandaloneFormattingOffer(
        _ evidence: (RawDiskImageLayout, DiskImageCopyLayout.WrappedFilesystem, BlankDiskImageOptions.LogicalSectorSize),
        wrapperSector: UInt64?, source: StandaloneVolumeFormatting.Source, fileBytes: UInt64
    ) throws -> StandaloneVolumeFormatting {
        let (volume, format, sector) = evidence
        let original: BlankDiskImageOptions.PartitionFormat?
        switch format {
        case .hfs: original = volume.partitions.first?.hfsVolumeHeader?.format == .hfsX ? .hfsX : .hfsPlus
        case .ext4: original = .ext4
        case .fat16: original = .fat16
        case .fat32: original = .fat32
        case .exFAT: original = .exFAT
        case .ntfs: original = nil
        case .apfs:
            guard let volumes = volume.partitions.first?.apfsHeader?.volumes, volumes.count == 1,
                  let dataVolume = volumes.first, dataVolume.encryptionFlags == .unencrypted else { throw Failure.unsupported }
            original = dataVolume.caseSensitive == true ? .apfsCaseSensitive : .apfs
        }
        if let wrapperSector, let detectedSector = volume.logicalSectorBytes,
           wrapperSector != UInt64(detectedSector) { throw Failure.unsupported }
        let outputSector: BlankDiskImageOptions.LogicalSectorSize = wrapperSector == 4_096 ? .fourKiB : sector
        let offer = StandaloneVolumeFormatting(geometry: volume, sectorSize: outputSector, source: source,
            fileBytes: fileBytes, sourceFormat: original)
        guard !offer.formats.isEmpty else { throw Failure.unsupported }
        return offer
    }

    static func wrappedBootPatches(for format: DiskImageCopyLayout.WrappedFilesystem, volumeBytes: UInt64, sector: UInt64,
                                           read: (UInt64, Int) throws -> Data) throws -> [DiskImageCopyLayout.Replacement] {
        try relocatedBootPatches(for: format, volumeBytes: volumeBytes, sector: sector,
            from: 0, to: DiskImageCopyLayout.wrappedVolumeOffset, read: read)
    }

    static func relocatedBootPatches(for format: DiskImageCopyLayout.WrappedFilesystem, volumeBytes: UInt64, sector: UInt64,
        from sourceOffset: UInt64, to start: UInt64, read: (UInt64, Int) throws -> Data) throws -> [DiskImageCopyLayout.Replacement] {
        let sourceLBA = sourceOffset / sector, firstLBA = start / sector
        switch format {
        case .apfs, .hfs, .ext4, .ntfs:
            return []
        case .fat16, .fat32:
            let boot = try read(0, Int(sector))
            guard boot.count == Int(sector), boot.little(28, as: UInt32.self) == sourceLBA,
                  let hiddenSectors = UInt32(exactly: firstLBA) else { throw Failure.unsupported }
            var updated = boot
            updated.writeLittle(hiddenSectors, at: 28)
            var patches: [DiskImageCopyLayout.Replacement] = [.init(offset: start, expecting: boot, bytes: updated)]
            if format == .fat32 {
                let reserve = UInt64(boot.little(14, as: UInt16.self)), table = UInt64(boot.little(36, as: UInt32.self))
                let cluster = UInt64(boot[13])
                guard reserve >= 9, table > 0, reserve + 2 * table < volumeBytes / sector, cluster > 0,
                      boot.little(48, as: UInt16.self) == 1, boot.little(50, as: UInt16.self) == 6,
                      try read(6 * sector, Int(sector)) == boot else { throw Failure.unsupported }
                let clusters = Int((volumeBytes / sector - reserve - 2 * table) / cluster)
                for offset in [sector, 7 * sector] {
                    guard checkedFAT32FSInfo(try read(offset, Int(sector)), clusters: clusters) else { throw Failure.unsupported }
                }
                patches.append(.init(offset: start + 6 * sector, expecting: boot, bytes: updated))
            }
            return patches
        case .exFAT:
            let regionBytes = 12 * Int(sector), checksumOffset = 11 * Int(sector)
            return try [UInt64(0), UInt64(regionBytes)].map { offset in
                let region = try read(offset, regionBytes)
                guard checkedExFATRegion(region, sector: Int(sector)), UInt64(1) << region[108] == sector,
                      region.little(64, as: UInt64.self) == sourceLBA else {
                    throw Failure.unsupported
                }
                var updated = region
                updated.writeLittle(firstLBA, at: 64)
                let checksum = exFATBootChecksum(updated, before: checksumOffset)
                for at in stride(from: checksumOffset, to: regionBytes, by: 4) { updated.writeLittle(checksum, at: at) }
                return .init(offset: start + offset, expecting: region, bytes: updated)
            }
        }
    }

    static func readStandaloneVolumeImage(byteCount: UInt64,
                                                   read: (UInt64, Int) throws -> Data) throws -> Self {
        // A VHD footer belongs to its wrapper, even if the enclosing filename was changed to .img.
        guard byteCount >= 512, try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else {
            throw Failure.unsupportedImageEncoding
        }
        return try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
    }

    /// The surviving table and generated replacement have already passed
    /// the same complete layout reader that inspects healthy GPT images.
    @_spi(ApplicationOwnership)
    public struct GUIDRecovery: Sendable, CustomReflectable {
        public enum Side: Equatable, Sendable { case primary, backup }
        public enum Kind: Equatable, Sendable {
            case table(Side), headerChecksum(Side), backupLocation, protectiveMBR
        }

        public let kind: Kind
        let geometry: RawDiskImageLayout
        let mutation: DiskImageCopyLayout

        public var byteCount: UInt64 { geometry.byteCount }
        public var partitionCount: Int { geometry.partitions.count }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsGUIDRecovery(row), row.byteCount == Int64(byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, size, check in
                    guard UInt64(size) == byteCount else { throw FileOperationFailure.sourceChanged }
                    let fresh = try RawDiskImageLayout.guidRecovery(byteCount: UInt64(size)) { start, count in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: start, length: count)
                    }
                    guard fresh.kind == kind, fresh.geometry == geometry, fresh.mutation == mutation else {
                        throw FileOperationFailure.sourceChanged
                    }
                    return fresh.mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDRecovery(_ row: FileEntry) -> Bool {
        supports(row) && row.url.pathExtension.lowercased() == "img" && (row.byteCount ?? 0) <= 1 << 30
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDRecovery(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDRecovery {
        guard supportsGUIDRecovery(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            try guidRecovery(byteCount: count) { start, length in
                try Task.checkCancellation()
                return try read(fd, offset: start, length: length)
            }
        }
    }

    static func guidRecovery(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> GUIDRecovery {
        guard (4_096...1 << 30).contains(byteCount),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8),
              try !read(byteCount - 512, 4).elementsEqual("koly".utf8) else { throw Failure.unsupported }
        var candidates: [(sector: Int, missing: GUIDRecovery.Side)] = []
        for sector in [512, 1_024, 2_048, 4_096] {
            let width = UInt64(sector)
            guard byteCount >= width * 6, byteCount % width == 0 else { continue }
            if try read(width, 8).elementsEqual("EFI PART".utf8) { candidates.append((sector, .backup)) }
            if try read(byteCount - width, 8).elementsEqual("EFI PART".utf8) { candidates.append((sector, .primary)) }
        }
        if candidates.count == 2, candidates[0].sector == candidates[1].sector, candidates[0].missing != candidates[1].missing {
            let sector = candidates[0].sector
            let erased = Data(count: sector)
            if try read(0, sector) == erased {
                return try guidProtectiveMBRRecovery(byteCount: byteCount, erased: erased, read: read)
            }
            return try guidHeaderChecksumRecovery(byteCount: byteCount, sector: sector, read: read)
        }
        guard candidates.count == 1, let (sector, missing) = candidates.first else { throw Failure.unsupported }
        let width = UInt64(sector), last = byteCount / width - 1
        let mbr = try read(0, 512)
        guard mbr.count == 512 else { throw Failure.guidCheck(.protectiveMBR) }
        if !hasProtectiveMBR(mbr, lastLBA: last) {
            guard missing == .backup else { throw Failure.guidCheck(.protectiveMBR) }
            return try guidBackupRelocation(byteCount: byteCount, sector: sector, mbr: mbr, read: read)
        }
        let primaryMissing = missing == .primary
        let oldLBA: UInt64 = primaryMissing ? last : 1
        let newLBA: UInt64 = primaryMissing ? 1 : last
        let invalidSurvivor = Failure.guidCheck(primaryMissing ? .backup : .primary)
        let existing = try read(oldLBA * width, sector)
        guard existing.count == sector, existing.little(12, as: UInt32.self) == 92,
              existing.dropFirst(92).allSatisfy({ $0 == 0 }) else { throw invalidSurvivor }
        let header: Header
        do { header = try Header(existing, at: oldLBA, pointingTo: newLBA) }
        catch Failure.invalidLayout { throw invalidSurvivor }
        let reservedBlocks = (UInt64(max(16_384, header.tableBytes)) + width - 1) / width
        guard last > reservedBlocks + 2, header.first <= header.last, header.last < last else {
            throw invalidSurvivor
        }
        let newTable: UInt64 = primaryMissing ? 2 : last - reservedBlocks
        if primaryMissing {
            guard header.table > header.last, header.table < last, reservedBlocks <= last - header.table,
                  reservedBlocks + newTable <= header.first else { throw invalidSurvivor }
        } else {
            guard header.table >= 2, header.table < header.first, reservedBlocks <= header.first - header.table,
                  header.last < newTable else { throw invalidSurvivor }
        }
        let table = try read(header.table * width, header.tableBytes)
        guard table.count == header.tableBytes, table.crc == header.tableCRC else { throw invalidSurvivor }

        let replacementLBA = min(newLBA, newTable), replacementStart = replacementLBA * width
        let replacementLength = Int((reservedBlocks + 1) * width)
        var replacementBytes = try read(replacementStart, replacementLength)
        guard replacementBytes.count == replacementLength, replacementBytes.allSatisfy({ $0 == 0 }) else {
            throw Failure.unsupported
        }
        var rebuilt = Data(existing.prefix(92)) + Data(count: sector - 92)
        rebuilt.writeLittle(newLBA, at: 24)
        rebuilt.writeLittle(oldLBA, at: 32)
        rebuilt.writeLittle(newTable, at: 72)
        rebuilt.updateGUIDHeaderCRC()
        let tableOffset = Int((newTable - replacementLBA) * width)
        let headerOffset = Int((newLBA - replacementLBA) * width)
        replacementBytes.replaceSubrange(tableOffset..<(tableOffset + table.count), with: table)
        replacementBytes.replaceSubrange(headerOffset..<(headerOffset + sector), with: rebuilt)
        let replacement = DiskImageCopyLayout.Replacement(offset: replacementStart,
            expecting: Data(count: replacementLength), bytes: replacementBytes)
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [replacement])

        let repaired = try readLayout(byteCount: byteCount) { offset, length in
            var bytes = try read(offset, length)
            guard bytes.count == length, mutation.apply(to: &bytes, startingAt: offset) else {
                throw Failure.changed
            }
            return bytes
        }
        guard repaired.scheme == .guid, repaired.logicalSectorBytes == sector else { throw Failure.invalidLayout }
        return .init(kind: .table(missing), geometry: repaired, mutation: mutation)
    }

    static func guidProtectiveMBRRecovery(byteCount: UInt64, erased: Data, read: (UInt64, Int) throws -> Data)
        throws -> GUIDRecovery {
        let width = UInt64(erased.count), last = byteCount / width - 1
        var replacement = erased
        replacement[448] = 2 // CHS for the first protected sector, LBA 1.
        replacement[450] = 0xee
        replacement.writeLittle(UInt32(1), at: 454)
        replacement.updateProtectiveEnd(last, entry: 446)
        replacement.writeLittle(UInt16(0xaa55), at: 510)
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [
            .init(offset: 0, expecting: erased, bytes: replacement)
        ])
        let repaired = try readLayout(byteCount: byteCount) { offset, length in
            try mutation.readProjection(at: offset, count: length, readingSource: read)
        }
        guard repaired.scheme == .guid, repaired.logicalSectorBytes == erased.count, !repaired.hasUnverifiedEmbeddedMap else {
            throw Failure.invalidLayout
        }
        return .init(kind: .protectiveMBR, geometry: repaired, mutation: mutation)
    }

    /// Recognize an intact former image followed only by appended zeroes.
    /// The old protective MBR and both old headers must independently agree.
    static func guidBackupRelocation(byteCount: UInt64, sector: Int, mbr: Data, read: (UInt64, Int) throws -> Data)
        throws -> GUIDRecovery {
        let width = UInt64(sector)
        let primary = try read(width, sector)
        guard primary.count == sector else { throw Failure.guidCheck(.primary) }
        let oldLast = primary.little(32, as: UInt64.self)
        guard (5..<(byteCount / width - 1)).contains(oldLast), hasProtectiveMBR(mbr, lastLBA: oldLast) else {
            throw Failure.guidCheck(.protectiveMBR)
        }
        let oldBytes = (oldLast + 1) * width
        let image = try checkedGUIDImage(byteCount: oldBytes, read: read)
        guard image.sector == sector, byteCount - oldBytes >= UInt64(image.backup.count) else { throw Failure.unsupported }
        let zeros = Data(count: 64 << 10)
        var offset = oldBytes
        while offset < byteCount {
            try Task.checkCancellation()
            let length = Int(min(byteCount - offset, UInt64(zeros.count)))
            guard try read(offset, length) == zeros.prefix(length) else { throw Failure.invalidLayout }
            offset += UInt64(length)
        }
        let relocation = try image.transformation(targetSize: byteCount, usingAppendedSpace: true, read: read)
        return .init(kind: .backupLocation, geometry: relocation.geometry, mutation: relocation.layout)
    }

    static func guidHeaderChecksumRecovery(byteCount: UInt64, sector: Int, read: (UInt64, Int) throws -> Data)
        throws -> GUIDRecovery {
        let width = UInt64(sector)
        let offsets = [width, byteCount - width]
        let headers = try offsets.map { try read($0, sector) }
        guard headers.allSatisfy({ $0.count == sector && $0.little(12, as: UInt32.self) == 92
            && $0.dropFirst(92).allSatisfy({ $0 == 0 }) }) else { throw Failure.unsupported }
        // Ignore only the CRC and the copy-specific header and array addresses.
        // The ordinary reader validates each of those addresses independently.
        let mirroredFields = headers.map { source -> Data in
            var fields = source
            for range in [16..<20, 24..<40, 72..<80] {
                fields.replaceSubrange(range, with: Data(count: range.count))
            }
            return fields
        }
        guard mirroredFields[0] == mirroredFields[1] else { throw Failure.guidCheck(.conflictingCopies) }
        let proposed = headers.map { original -> Data in
            var header = original
            header.updateGUIDHeaderCRC()
            return header
        }
        let wrong = headers.indices.filter { headers[$0] != proposed[$0] }
        guard wrong.count == 1, let index = wrong.first else { throw Failure.unsupported }
        let slot = 16..<20
        let replacement = DiskImageCopyLayout.Replacement(offset: offsets[index] + UInt64(slot.lowerBound),
            expecting: headers[index].subdata(in: slot), bytes: proposed[index].subdata(in: slot))
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [replacement])
        let repaired = try readLayout(byteCount: byteCount) {
            try mutation.readProjection(at: $0, count: $1, readingSource: read)
        }
        guard repaired.scheme == .guid, repaired.logicalSectorBytes == sector else { throw Failure.invalidLayout }
        return .init(kind: .headerChecksum(index == 0 ? .primary : .backup), geometry: repaired, mutation: mutation)
    }

    @_spi(ApplicationOwnership)
    public struct GUIDImageResize: Equatable, Sendable, CustomReflectable {
        public static let maximumSizeMiB = 1_024

        let geometry: RawDiskImageLayout
        let sector: Int
        let mbr: Data
        let primary: Data
        let backup: Data
        let protectiveEntry: Int
        var fixedVHD: DetachedFixedVHD?
        var mapped: MappedGUIDImage?

        public var byteCount: UInt64 { geometry.byteCount }
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawSourceFormat: String? { mapped?.formatName }
        public var maximumOutputSizeMiB: Int { isFixedVHD ? Self.maximumSizeMiB - 1 : Self.maximumSizeMiB }
        public var partitionCount: Int { geometry.partitions.count }
        public var minimumSizeMiB: Int {
            let required = Int((byteCount + UInt64(backup.count) + (1 << 20) - 1) >> 20)
            return isFixedVHD ? max(required, BlankDiskImageOptions.Size.minimumMiB) : required
        }
        var growthSizesMiB: ClosedRange<Int>? {
            minimumSizeMiB <= maximumOutputSizeMiB ? minimumSizeMiB...maximumOutputSizeMiB : nil
        }
        public var smallerSizesMiB: ClosedRange<Int>? {
            guard let usable = geometry.guidUsableBytes else { return nil }
            let lastPartitionEnd = geometry.partitions.map(\.bytes.upperBound).max() ?? 0
            let prefix = max(lastPartitionEnd, usable.lowerBound + UInt64(sector))
            let minimum = max(BlankDiskImageOptions.Size.minimumMiB, Int((prefix + UInt64(backup.count) + (1 << 20) - 1) >> 20))
            // The replacement mirror must fit wholly before the old one.
            let maximum = Int((byteCount - UInt64(backup.count)) >> 20)
            return minimum <= maximum ? minimum...maximum : nil
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        func prepareReadOnlyDMGCapacityCopy(_ image: PartitionAddition.CheckedReadOnlyDMG, of row: FileEntry,
            sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let growing = sizeMiB >= minimumSizeMiB && sizeMiB <= maximumOutputSizeMiB
            guard RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row), row.byteCount == Int64(image.fileBytes),
                  sector == 512, byteCount == image.guestBytes,
                  growing || smallerSizesMiB?.contains(sizeMiB) == true else { throw FileOperationFailure.invalidRequest }
            let capacity = UInt64(sizeMiB) << 20
            return try await image.prepareRawCopy(of: row, named: name, observing: selection, excluding: roots, using: operations) { fd, check in
                do {
                    var wrapper = try image.reopen(fd, check: check)
                    func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                        try wrapper.readBytes(at: offset, length: length) {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                        }
                    }
                    guard try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest) == self
                    else { throw FileOperationFailure.sourceChanged }
                    let change = try transformation(targetSize: capacity, read: readGuest)
                    return UDIFCopyEdit(layout: change.layout) { fd, check in
                        let output = try RawDiskImageLayout.checkedGUIDImage(byteCount: capacity) {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                        }
                        guard output.geometry == change.geometry else { throw FileOperationFailure.destinationChanged }
                    }
                } catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
            }
        }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let growing = sizeMiB >= minimumSizeMiB && sizeMiB <= maximumOutputSizeMiB
            let fileBytes = fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? byteCount
            let suffix = row.url.pathExtension.lowercased()
            let scopedSource = if let mapped { MappedGUIDImage.supports(row) && suffix == mapped.fileExtension }
                else if isFixedVHD { suffix == "vhd" && RawDiskImageLayout.supportsGUIDPartitionNaming(row) }
                else { RawDiskImageLayout.supportsFlatCapacityResize(row) }
            guard scopedSource, row.byteCount == Int64(fileBytes),
                  growing || smallerSizesMiB?.contains(sizeMiB) == true else { throw FileOperationFailure.invalidRequest }
            do {
                let capacity = UInt64(sizeMiB) << 20
                let footer = isFixedVHD ? try FixedVHDFooter.make(capacity: capacity) : nil
                let mappedLayout = mapped?.layout
                let readBack: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = if footer != nil || mappedLayout != nil {
                    { fd, length, check in
                        try check()
                        guard length == capacity + UInt64(footer?.count ?? 0) else { throw FileOperationFailure.destinationChanged }
                        if let footer, try RawDiskImageLayout.read(fd, offset: capacity, length: footer.count) != footer {
                            throw FileOperationFailure.destinationChanged
                        }
                        let layout = try RawDiskImageLayout.checkedGUIDImage(byteCount: capacity) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard layout.geometry.partitions == geometry.partitions, layout.geometry.diskGUID == geometry.diskGUID,
                              layout.sector == sector, layout.geometry.guidUsableBytes?.lowerBound == geometry.guidUsableBytes?.lowerBound,
                              layout.geometry.guidUsableBytes?.upperBound == capacity - UInt64(backup.count)
                        else { throw FileOperationFailure.destinationChanged }
                    }
                } else { nil }
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: isFixedVHD ? .resizedFixedVHD : .raw, checkingOutput: readBack) {
                    fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard UInt64(count) == fileBytes,
                          try RawDiskImageLayout.checkedGUIDResize(byteCount: fileBytes, extension: suffix, check: check, read: read) == self else {
                        throw FileOperationFailure.sourceChanged
                    }
                    func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                        if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: read) }
                        return try read(offset, length)
                    }
                    let changed = try transformation(targetSize: capacity, read: readGuest).layout
                    if let mappedLayout { return try mappedLayout.applyingMappedCapacityChange(changed) }
                    return try footer.map(changed.appendingResizedFixedVHDFooter) ?? changed
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }

        func transformation(targetSize: UInt64, usingAppendedSpace: Bool = false, read: (UInt64, Int) throws -> Data)
            throws -> (layout: DiskImageCopyLayout, geometry: RawDiskImageLayout) {
            let width = UInt64(sector)
            let shrinking = targetSize < byteCount
            let newLastLBA = targetSize / width - 1
            let newBackup = targetSize - UInt64(backup.count)
            let oldBackup = byteCount - UInt64(backup.count)
            let newUsableEnd = newBackup / width - 1
            var pmbr = mbr
            pmbr.updateProtectiveEnd(newLastLBA, entry: protectiveEntry)
            var first = primary, last = Data(backup.suffix(sector))
            first.writeLittle(newLastLBA, at: 32)
            last.writeLittle(newLastLBA, at: 24)
            last.writeLittle(newBackup / width, at: 72)
            first.writeLittle(newUsableEnd, at: 48)
            last.writeLittle(newUsableEnd, at: 48)
            first.updateGUIDHeaderCRC()
            last.updateGUIDHeaderCRC()
            let tail = Data(backup.dropLast(sector)) + last
            var patches: [DiskImageCopyLayout.Replacement] = [
                .init(offset: 0, expecting: mbr, bytes: pmbr),
                .init(offset: width, expecting: primary, bytes: first),
            ]
            if !shrinking { patches.append(.init(offset: oldBackup, expecting: backup, bytes: Data(count: backup.count))) }
            patches.append(.init(offset: newBackup, bytes: tail))
            let existingBytes = usingAppendedSpace ? targetSize : min(byteCount, targetSize)
            let tailSource: DiskImageCopyLayout.PartitionSource?
            if usingAppendedSpace { tailSource = .vacant(byteCount..<targetSize) }
            else if shrinking { tailSource = .trimEmptyTail(newBackup..<oldBackup) }
            else { tailSource = nil }
            let mutation = DiskImageCopyLayout(range: 0..<existingBytes, outputByteCount: targetSize,
                                                replacements: patches, partitionSource: tailSource)
            let result = try RawDiskImageLayout.readLayout(byteCount: targetSize) { offset, length in
                try mutation.readProjection(at: offset, count: length, readingSource: read)
            }
            guard result.scheme == .guid, result.logicalSectorBytes == sector, result.diskGUID == geometry.diskGUID,
                  result.partitions == geometry.partitions, let usable = result.guidUsableBytes,
                  usable.lowerBound == geometry.guidUsableBytes?.lowerBound, usable.upperBound == newBackup
            else { throw Failure.invalidLayout }
            return (mutation, result)
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDGrowth(_ row: FileEntry) -> Bool {
        let limit = row.url.pathExtension.lowercased() == "vhd" ? (Int64(1_023) << 20) + Int64(FixedVHDFooter.size) : 1 << 30
        return MappedGUIDImage.supports(row) || supportsCapacityResizeInput(row) && (row.byteCount ?? 0) < limit
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDShrink(_ row: FileEntry) -> Bool {
        let footerBytes = row.url.pathExtension.lowercased() == "vhd" ? Int64(FixedVHDFooter.size) : 0
        return MappedGUIDImage.supports(row)
            || supportsCapacityResizeInput(row) && (row.byteCount ?? 0) > (Int64(BlankDiskImageOptions.Size.minimumMiB) << 20) + footerBytes
    }

    static func supportsFlatCapacityResize(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased()) && (row.byteCount ?? 0) <= 1 << 30
    }

    static func supportsCapacityResizeInput(_ row: FileEntry) -> Bool {
        supportsGUIDPartitionNaming(row) || supportsFlatCapacityResize(row)
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDShrink(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDImageResize {
        guard supportsGUIDShrink(row) else { throw Failure.unsupported }
        let image = try await inspectGUIDResize(row, excluding: roots, retaining: access)
        guard image.smallerSizesMiB != nil else { throw Failure.unsupported }
        return image
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDGrowth(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDImageResize {
        guard supportsGUIDGrowth(row) else { throw Failure.unsupported }
        let image = try await inspectGUIDResize(row, excluding: roots, retaining: access)
        guard image.minimumSizeMiB <= image.maximumOutputSizeMiB else { throw Failure.unsupported }
        return image
    }

    static func inspectGUIDResize(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)?) async throws -> GUIDImageResize {
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            try checkedGUIDResize(byteCount: count, extension: suffix, check: { try Task.checkCancellation() }) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    static func checkedGUIDResize(byteCount: UInt64, extension suffix: String, check: () throws -> Void,
        read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        guard ["vhdx", "qcow2"].contains(suffix) else {
            return try checkedGUIDResize(byteCount: byteCount, fixedVHD: suffix == "vhd", read: read)
        }
        let input = try MappedGUIDImage(extension: suffix, fileBytes: byteCount, check: check, read: read)
        return try checkedGUIDResize(in: input, read: read)
    }

    static func checkedGUIDResize(in input: MappedGUIDImage, read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        let projection = input.layout
        var image = try checkedGUIDImage(byteCount: input.capacity) { offset, length in
            try projection.readProjection(at: offset, count: length, readingSource: read)
        }
        guard UInt64(image.sector) == input.logicalSectorBytes else { throw Failure.unsupported }
        image.mapped = input
        return image
    }

    static func checkedGUIDResize(byteCount: UInt64, fixedVHD: Bool,
        read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        guard fixedVHD else { return try checkedGUIDImage(byteCount: byteCount, read: read) }
        let envelope = try DetachedFixedVHD(fileBytes: byteCount, read: read)
        return try checkedGUIDResize(in: envelope, read: read)
    }

    static func checkedGUIDResize(in envelope: DetachedFixedVHD, read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        var image = try checkedGUIDImage(byteCount: envelope.capacity) { offset, length in
            try envelope.readGuest(at: offset, count: length, using: read)
        }
        guard image.sector == 512 else { throw Failure.unsupported }
        image.fixedVHD = envelope
        return image
    }

    static func guidGrowth(byteCount: UInt64, fixedVHD: Bool = false, read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        let checked = try checkedGUIDResize(byteCount: byteCount, fixedVHD: fixedVHD, read: read)
        guard checked.minimumSizeMiB <= checked.maximumOutputSizeMiB else { throw Failure.unsupported }
        return checked
    }

    static func checkedGUIDImage(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
        guard (4_096...(1 << 30)).contains(byteCount) else { throw Failure.unsupported }
        let geometry = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard geometry.imageFormat == .raw, geometry.scheme == .guid, geometry.opticalVolume == nil,
              let sector = geometry.logicalSectorBytes, let usable = geometry.guidUsableBytes else { throw Failure.unsupported }
        let width = UInt64(sector), last = byteCount / width - 1, tableBytes = 16_384
        guard byteCount > UInt64(tableBytes + 2 * sector) else { throw Failure.unsupported }
        let backupStart = byteCount - UInt64(tableBytes + sector)
        guard usable.lowerBound >= width * 2 + UInt64(tableBytes), usable.upperBound == backupStart else {
            throw Failure.unsupported
        }
        let mbr = try read(0, sector), primary = try read(width, sector)
        let backup = try read(backupStart, tableBytes + sector)
        guard mbr.count == sector, primary.count == sector, backup.count == tableBytes + sector,
              let protective = stride(from: 446, through: 494, by: 16).first(where: { mbr[$0 + 4] == 0xee }),
              mbr[protective] == 0, mbr.dropFirst(512).allSatisfy({ $0 == 0 }) else { throw Failure.invalidLayout }
        let trailing = Data(backup.suffix(sector))
        let head = try Header(primary, at: 1, pointingTo: last)
        let tail = try Header(trailing, at: last, pointingTo: 1)
        guard head.table == 2, tail.table == backupStart / width, head.tableBytes == tableBytes, tail.tableBytes == tableBytes,
              [primary, trailing].allSatisfy({ $0.little(12, as: UInt32.self) == 92 && $0.dropFirst(92).allSatisfy({ $0 == 0 }) })
        else { throw Failure.unsupported }
        return GUIDImageResize(geometry: geometry, sector: sector, mbr: mbr, primary: primary, backup: backup,
            protectiveEntry: protective)
    }

    @_spi(ApplicationOwnership)
    public struct GUIDSectorConversion: Sendable, CustomReflectable {
        let image: GUIDImageResize
        public var sourceSectorBytes: Int { image.sector }
        public var outputSectorBytes: Int { sourceSectorBytes == 512 ? 4_096 : 512 }
        public var partitionCount: Int { image.partitionCount }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsGUIDSectorConversion(row), row.byteCount == Int64(image.byteCount)
            else { throw FileOperationFailure.invalidRequest }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(image),
                observing: selection, excluding: roots, using: operations) { read, _ in
                    try transformation(read: read)
                }
        }

        func transformation(read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            let end = image.byteCount, sector = UInt64(outputSectorBytes), priorSector = UInt64(sourceSectorBytes)
            guard end.isMultiple(of: sector), (UInt64(64 << 20)...UInt64(1 << 30)).contains(end), image.mbr[..<446].allSatisfy({ $0 == 0 }),
                  image.primary.little(80, as: UInt32.self) == 128, image.primary.little(84, as: UInt32.self) == 128,
                  let usable = image.geometry.guidUsableBytes else { throw Failure.unsupported }
            let tableBytes: UInt64 = 16_384
            let oldFront = tableBytes + 2 * priorSector, newFront = tableBytes + 2 * sector
            let oldBackup = end - tableBytes - priorSector, newBackup = end - tableBytes - sector
            let newLower = max(newFront, (usable.lowerBound + sector - 1) / sector * sector)
            let newLastLBA = end / sector - 1
            let frontSize = max(oldFront, newFront), tailStart = min(oldBackup, newBackup)
            let before = try read(0, Int(frontSize)), after = try read(tailStart, Int(end - tailStart))
            guard before.count == Int(frontSize), after.count == Int(end - tailStart),
                  before.dropFirst(Int(oldFront)).allSatisfy({ $0 == 0 }),
                  after.prefix(Int(oldBackup - tailStart)).allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }

            var entries = Data(image.backup.prefix(Int(tableBytes)))
            let occupied = Set(image.geometry.partitions.map(\.id))
            for id in 1...128 where !occupied.contains(id) {
                let offset = (id - 1) * 128
                guard entries[offset..<(offset + 128)].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            }
            for partition in image.geometry.partitions {
                let extent = partition.bytes
                let offset = (partition.id - 1) * 128
                guard extent.lowerBound >= newLower, extent.upperBound <= newBackup,
                      extent.lowerBound.isMultiple(of: sector), extent.upperBound.isMultiple(of: sector),
                      entries.little(offset + 48, as: UInt64.self) == 0,
                      Self.supports(partition, sectorBytes: Int(max(sector, priorSector))) else { throw Failure.unsupported }
                entries.writeLittle(extent.lowerBound / sector, at: offset + 32)
                entries.writeLittle(extent.upperBound / sector - 1, at: offset + 40)
            }

            // Keep all disk and partition identifiers and re-encode only their address space.
            var pmbr = Data(image.mbr.prefix(512))
            pmbr.updateProtectiveEnd(newLastLBA, entry: image.protectiveEntry)
            let entriesCRC = entries.crc
            func header(at lba: UInt64, peer: UInt64, table: UInt64) -> Data {
                var result = Data(image.primary.prefix(92)) + Data(count: Int(sector) - 92)
                result.writeLittle(lba, at: 24)
                result.writeLittle(peer, at: 32)
                result.writeLittle(newLower / sector, at: 40)
                result.writeLittle(newBackup / sector - 1, at: 48)
                result.writeLittle(table, at: 72)
                result.writeLittle(entriesCRC, at: 88)
                result.updateGUIDHeaderCRC()
                return result
            }
            var front = Data(count: Int(frontSize)), tail = Data(count: Int(end - tailStart))
            front.replaceSubrange(0..<512, with: pmbr)
            front.replaceSubrange(Int(sector)..<Int(2 * sector), with: header(at: 1, peer: newLastLBA, table: 2))
            front.replaceSubrange(Int(2 * sector)..<Int(newFront), with: entries)
            tail.replaceSubrange(Int(newBackup - tailStart)..<Int(end - sector - tailStart), with: entries)
            tail.replaceSubrange(Int(end - sector - tailStart)..<tail.count,
                with: header(at: newLastLBA, peer: 1, table: newBackup / sector))
            let mutation = DiskImageCopyLayout(range: 0..<end, replacements: [
                .init(offset: 0, expecting: before, bytes: front), .init(offset: tailStart, expecting: after, bytes: tail),
            ])
            let output = try RawDiskImageLayout.checkedGUIDImage(byteCount: end) { offset, length in
                try mutation.readProjection(at: offset, count: length, readingSource: read)
            }
            guard output.sector == outputSectorBytes, output.geometry.diskGUID == image.geometry.diskGUID,
                  output.geometry.partitions == image.geometry.partitions, output.geometry.guidUsableBytes == newLower..<newBackup
            else { throw Failure.invalidLayout }
            return mutation
        }

        private static func supports(_ partition: Partition, sectorBytes: Int) -> Bool {
            let length = partition.bytes.upperBound - partition.bytes.lowerBound
            switch partition.kind {
            case .apfs:
                guard let container = partition.apfsHeader else { return false }
                return container.blockBytes >= sectorBytes && container.isRoleFreeDataContainer(covering: length)
            case .macOSExtended:
                guard let hfs = partition.hfsVolumeHeader else { return false }
                return hfs.blockBytes >= sectorBytes && hfs.capacity == length && !hfs.reportsJournal
            case .linuxData:
                guard let ext4 = partition.ext4Superblock else { return false }
                return ext4.blockBytes >= sectorBytes && ext4.capacity == length && ext4.uuid != nil && !ext4.reportsJournal
                    && !ext4.reportsErrors && !ext4.needsJournalRecovery && !ext4.markedReadOnly
            default: return false
            }
        }
    }

}
