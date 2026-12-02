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

        fileprivate func isRoleFreeDataContainer(covering bytes: UInt64) -> Bool {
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
        fileprivate let hiddenSectors: UInt32
        fileprivate let checkedCopySerial: UInt64?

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

        fileprivate func rebased(to hiddenSectors: UInt32) -> Self {
            .init(clusterBytes: clusterBytes, fileRecordBytes: fileRecordBytes, indexRecordBytes: indexRecordBytes, capacity: capacity,
                volumeMetadata: volumeMetadata, hiddenSectors: hiddenSectors, checkedCopySerial: checkedCopySerial)
        }

        func matchesBootGeometry(_ other: Self) -> Bool {
            clusterBytes == other.clusterBytes && fileRecordBytes == other.fileRecordBytes
                && indexRecordBytes == other.indexRecordBytes && capacity == other.capacity
                && hiddenSectors == other.hiddenSectors && checkedCopySerial == other.checkedCopySerial
        }

        fileprivate func bootOffsetPatches(at start: UInt64, newValue: UInt32) -> [DiskImageCopyLayout.Replacement] {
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

        fileprivate var reportedDataCapacity: UInt64? {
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
    private let guidUsableBytes: Range<UInt64>?
    public let fixedVHDIdentifier: UUID?
    public let opticalVolume: ISO9660Volume?
    public let hasUnverifiedEmbeddedMap: Bool
    public let hasUnverifiedExtendedPartition: Bool
    private let udifVerification: UDIFVerification?

    private enum UDIFVerification: Equatable, Sendable {
        case contiguous(UDIFDiskImage.ContiguousEvidence)
        case compressed(UDIFDiskImage.CompressedEvidence)

        init?(_ image: UDIFDiskImage) {
            if let contiguous = image.contiguousEvidence { self = .contiguous(contiguous) }
            else if let compressed = image.compressedEvidence { self = .compressed(compressed) }
            else { return nil }
        }
    }

    private static let opticalSuffixes: Set<String> = ["iso", "cdr"]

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

    func unallocatedRanges(in usable: Range<UInt64>) -> [Range<UInt64>] {
        var start = usable.lowerBound, ranges: [Range<UInt64>] = []
        for partition in partitions {
            if start < partition.bytes.lowerBound { ranges.append(start..<partition.bytes.lowerBound) }
            start = partition.bytes.upperBound
        }
        if start < usable.upperBound { ranges.append(start..<usable.upperBound) }
        return ranges
    }

    private init(byteCount: UInt64, imageFormat: ImageFormat, scheme: Scheme, logicalSectorBytes: Int?, partitions: [Partition],
                 diskGUID: UUID? = nil, guidUsableBytes: Range<UInt64>? = nil, fixedVHDIdentifier: UUID? = nil,
                 opticalVolume: ISO9660Volume? = nil, hasUnverifiedEmbeddedMap: Bool = false,
                 hasUnverifiedExtendedPartition: Bool = false, udifVerification: UDIFVerification? = nil) {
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

    private static func supportsLinearPartitionCopy(_ entry: FileEntry) -> Bool {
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

    private func relocatableFATFormat(of partition: Partition) -> DiskImageCopyLayout.WrappedFilesystem? {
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

    private static func matchesAuthoredAPFS(_ partition: Partition, volume: APFSImageVolume) -> Bool {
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
        fileprivate let layout: RawDiskImageLayout
        fileprivate let mapping: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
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

    private func preparePartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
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

    private func standaloneLayout(for partition: Partition, reading read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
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

    private func checkedStandaloneCopy(of partition: Partition, reading read: (UInt64, Int) throws -> Data) throws -> Self {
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

    private func prepareUDIFPartitionCopy(_ id: Int, of entry: FileEntry, named name: String,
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
        fileprivate let original: RawDiskImageLayout
        fileprivate let format: DiskImageCopyLayout.WrappedFilesystem
        fileprivate let bootPatches: [DiskImageCopyLayout.Replacement]
        fileprivate let sectorSize: BlankDiskImageOptions.LogicalSectorSize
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

    private static func checkedStandaloneDataVolume(byteCount size: UInt64, read: (UInt64, Int) throws -> Data) throws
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

        fileprivate enum Source: Sendable, Equatable {
            case raw
            case fixedVHD(DetachedFixedVHD)
            case mapped(MappedGUIDImage)
            case readOnlyDMG(UDIFDiskImage.ContiguousEvidence, EntrySnapshot)
            case compressedDMG(CheckedCompressedDMG)
        }
        fileprivate let geometry: RawDiskImageLayout
        fileprivate let sectorSize: BlankDiskImageOptions.LogicalSectorSize
        fileprivate let source: Source
        fileprivate let fileBytes: UInt64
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

    private static func checkedStandaloneFormattingImage(suffix: String, fileBytes: UInt64, fd: Int32,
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

    private static func checkedStandaloneFormattingOffer(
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

    private static func wrappedBootPatches(for format: DiskImageCopyLayout.WrappedFilesystem, volumeBytes: UInt64, sector: UInt64,
                                           read: (UInt64, Int) throws -> Data) throws -> [DiskImageCopyLayout.Replacement] {
        try relocatedBootPatches(for: format, volumeBytes: volumeBytes, sector: sector,
            from: 0, to: DiskImageCopyLayout.wrappedVolumeOffset, read: read)
    }

    private static func relocatedBootPatches(for format: DiskImageCopyLayout.WrappedFilesystem, volumeBytes: UInt64, sector: UInt64,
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

    private static func readStandaloneVolumeImage(byteCount: UInt64,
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
        fileprivate let geometry: RawDiskImageLayout
        fileprivate let mutation: DiskImageCopyLayout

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

    private static func guidProtectiveMBRRecovery(byteCount: UInt64, erased: Data, read: (UInt64, Int) throws -> Data)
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
    private static func guidBackupRelocation(byteCount: UInt64, sector: Int, mbr: Data, read: (UInt64, Int) throws -> Data)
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

    private static func guidHeaderChecksumRecovery(byteCount: UInt64, sector: Int, read: (UInt64, Int) throws -> Data)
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
        fileprivate let mbr: Data
        fileprivate let primary: Data
        fileprivate let backup: Data
        fileprivate let protectiveEntry: Int
        fileprivate var fixedVHD: DetachedFixedVHD?
        fileprivate var mapped: MappedGUIDImage?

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

        fileprivate func transformation(targetSize: UInt64, usingAppendedSpace: Bool = false, read: (UInt64, Int) throws -> Data)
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

    private static func supportsCapacityResizeInput(_ row: FileEntry) -> Bool {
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

    private static func inspectGUIDResize(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)?) async throws -> GUIDImageResize {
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

    private static func checkedGUIDResize(byteCount: UInt64, fixedVHD: Bool,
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
        fileprivate let image: GUIDImageResize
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

        fileprivate func transformation(read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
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

    @_spi(ApplicationOwnership)
    public static func supportsGUIDSectorConversion(_ row: FileEntry) -> Bool {
        supportsGUIDRecovery(row) && (row.byteCount ?? 0) >= 64 << 20 && (row.byteCount ?? 0).isMultiple(of: 4_096)
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDSectorConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDSectorConversion {
        guard supportsGUIDSectorConversion(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            let plan = GUIDSectorConversion(image: try checkedGUIDImage(byteCount: count, read: read))
            guard [512, 4_096].contains(plan.sourceSectorBytes) else { throw Failure.unsupported }
            _ = try plan.transformation(read: read)
            return plan
        }
    }

    @_spi(ApplicationOwnership)
    public struct FixedVHDConversion: Sendable, CustomReflectable {
        fileprivate let source: RawDiskImageLayout
        fileprivate let sourceFooter: Data?
        public var sourceIsVHD: Bool { sourceFooter != nil }
        public var byteCount: UInt64 { source.byteCount }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFixedVHDConversion(row),
                  (row.url.pathExtension.lowercased() == "vhd") == sourceIsVHD,
                  row.byteCount == Int64(byteCount + UInt64(sourceIsVHD ? FixedVHDFooter.size : 0))
            else { throw FileOperationFailure.invalidRequest }
            let footer: Data? = try sourceIsVHD ? nil : FixedVHDFooter.make(capacity: byteCount)
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: sourceIsVHD ? .raw : .fixedVHD) { fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    let size = UInt64(count)
                    let fresh = try RawDiskImageLayout.fixedVHDConversion(byteCount: size, sourceIsVHD: sourceIsVHD, read: read)
                    guard fresh.source == source, fresh.sourceFooter == sourceFooter else { throw FileOperationFailure.sourceChanged }
                    let outputSize = byteCount + UInt64(footer?.count ?? 0)
                    let changes: [DiskImageCopyLayout.Replacement] = footer.map { [.init(offset: byteCount, bytes: $0)] } ?? []
                    let output = DiskImageCopyLayout(range: 0..<byteCount, outputByteCount: outputSize, replacements: changes)
                    let projection = try RawDiskImageLayout.readImage(byteCount: outputSize, checkingOpticalVolume: true,
                        checkingFixedVHD: footer != nil) { offset, length in
                            try output.readProjection(at: offset, count: length, readingSource: read)
                        }
                    guard projection.imageFormat == (sourceIsVHD ? .raw : .fixedVHD),
                          projection.wrapped(as: .raw) == source.wrapped(as: .raw) else { throw Failure.invalidLayout }
                    return output
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsFixedVHDConversion(_ row: FileEntry) -> Bool {
        guard supportsLinearPartitionCopy(row), let bytes = row.byteCount, bytes >= 1 << 20 else { return false }
        if row.url.pathExtension.lowercased() == "vhd" {
            return bytes.isMultiple(of: 512) && bytes <= (1 << 30) + 512
        }
        return bytes <= (1 << 30) - 512 && bytes.isMultiple(of: Int64(FixedVHDFooter.exactGeometryAlignment))
    }

    @_spi(ApplicationOwnership)
    public static func inspectFixedVHDConversion(_ row: FileEntry, excluding roots: [URL],
        retaining access: (any Sendable)? = nil) async throws -> FixedVHDConversion {
        guard supportsFixedVHDConversion(row) else { throw Failure.unsupported }
        let vhd = row.url.pathExtension.lowercased() == "vhd"
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try fixedVHDConversion(byteCount: bytes, sourceIsVHD: vhd) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func fixedVHDConversion(byteCount: UInt64, sourceIsVHD: Bool,
        read: (UInt64, Int) throws -> Data) throws -> FixedVHDConversion {
        let footerBytes = UInt64(FixedVHDFooter.size)
        guard (UInt64(1 << 20)...UInt64((1 << 30) + 512)).contains(byteCount),
              byteCount.isMultiple(of: 512) else { throw Failure.unsupported }
        let footer: Data?
        if sourceIsVHD {
            let bytes = try read(byteCount - footerBytes, FixedVHDFooter.size)
            guard bytes.count == FixedVHDFooter.size, bytes[84] == 0 else { throw Failure.unsupported }
            footer = bytes
        } else { footer = nil }
        let guest = byteCount - (sourceIsVHD ? footerBytes : 0)
        let shape = try readImage(byteCount: byteCount, checkingOpticalVolume: !sourceIsVHD, checkingFixedVHD: sourceIsVHD, read: read)
        guard guest == shape.byteCount, (UInt64(1 << 20)...UInt64(1 << 30)).contains(guest),
              shape.imageFormat == (sourceIsVHD ? .fixedVHD : .raw), shape.logicalSectorBytes == 512,
              shape.scheme == .guid || shape.scheme == .masterBootRecord,
              shape.opticalVolume == nil, !shape.hasUnverifiedEmbeddedMap, !shape.hasUnverifiedExtendedPartition
        else { throw Failure.unsupported }
        if sourceIsVHD {
            guard try iso9660Volume(byteCount: guest, read: read) == nil else { throw Failure.unsupported }
        } else {
            guard guest <= (1 << 30) - footerBytes else { throw Failure.unsupported }
            // The exact CHS geometry can represent the entire checked guest.
            guard guest.isMultiple(of: FixedVHDFooter.exactGeometryAlignment) else { throw Failure.unsupported }
        }
        return .init(source: shape, sourceFooter: footer)
    }

    @_spi(ApplicationOwnership)
    public struct PrimaryMBRConversion: Sendable, CustomReflectable {
        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public let outputByteCount: UInt64
        public var partitionCount: Int { table.layout.partitions.count }
        public var sourceContainer: String? {
            if readOnlyDMG != nil { return "read-only DMG" }
            return fixedVHD == nil ? mapped?.formatName : "fixed VHD"
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let source = table.layout
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension,
                  RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) == (readOnlyDMG != nil),
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? source.byteCount),
                  case .primaryMBR(_, let mbr) = table else { throw FileOperationFailure.invalidRequest }
            let diskIdentity = UUID()
            let partitionIDs = source.partitions.map { _ in UUID() }
            let planned = zip(source.partitions, partitionIDs).map { partition, identity in
                let kind: DiskImageCopyLayout.ConvertedPartition.Kind = if partition.hfsVolumeHeader != nil { .hfs }
                    else if partition.ext4Superblock != nil { .linux } else { .basicData }
                return DiskImageCopyLayout.ConvertedPartition(number: partition.id, bytes: partition.bytes,
                    label: "Partition \(partition.id)", kind: kind, identity: identity)
            }
            @Sendable func verify(_ read: (UInt64, Int) throws -> Data) throws {
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskIdentity,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == source.partitions.count else { throw Failure.invalidLayout }
                for (index, pair) in zip(source.partitions, result.partitions).enumerated() {
                    let (before, after) = pair
                    let kind: PartitionKind = if before.hfsVolumeHeader != nil { .macOSExtended }
                        else if before.ext4Superblock != nil { .linuxData } else { .basicData }
                    guard before.id == after.id, before.bytes == after.bytes, after.guidEntry?.identity == partitionIDs[index],
                          after.kind == kind,
                          before.fat16BootRecord == after.fat16BootRecord, before.fat32BootRecord == after.fat32BootRecord,
                          before.exFATBootRecord == after.exFATBootRecord, before.ntfsBootRecord == after.ntfsBootRecord,
                          before.ext4Superblock == after.ext4Superblock, before.hfsVolumeHeader == after.hfsVolumeHeader
                    else { throw Failure.invalidLayout }
                }
            }
            @Sendable func converting(_ read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
                try Self.validateDataPartitions(source, read: read)
                let mutation = try DiskImageCopyLayout.convertingPrimaryMBR(mbr, inputSize: source.byteCount,
                    outputSize: outputByteCount, diskIdentity: diskIdentity, partitions: planned)
                try verify { try mutation.readProjection(at: $0, count: $1, readingSource: read) }
                return mutation
            }
            if let readOnlyDMG {
                return try await readOnlyDMG.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations) { fd, check in
                    do {
                        var wrapper = try readOnlyDMG.reopen(fd, check: check)
                        func readGuest(_ offset: UInt64, _ count: Int) throws -> Data {
                            try wrapper.readBytes(at: offset, length: count) {
                                try check()
                                return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                            }
                        }
                        guard try RawDiskImageLayout.checkedPartitionTable(byteCount: source.byteCount, read: readGuest) == table
                        else { throw FileOperationFailure.sourceChanged }
                        return UDIFCopyEdit(layout: try converting(readGuest)) { output, check in
                            do {
                                try verify { offset, length in
                                    try check()
                                    return try RawDiskImageLayout.read(output, offset: offset, length: length)
                                }
                            } catch is Failure { throw FileOperationFailure.destinationChanged }
                        }
                    } catch is Failure { throw FileOperationFailure.sourceChanged }
                }
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table, observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .legacyMapToGUID) { read, _ in
                try converting(read)
            }
        }

        fileprivate static func validateDataPartitions(_ image: RawDiskImageLayout, read: (UInt64, Int) throws -> Data) throws {
            let extent = Int(DiskImageCopyLayout.standardGUIDFirstUsableByte - 512)
            let bytes = try read(512, extent)
            guard bytes.count == extent else { throw Failure.changed }
            guard bytes.allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            for part in image.partitions where part.kind == .macOSExtended {
                guard try RawDiskImageLayout.convertibleHFSFormat(part, read: read) != nil else { throw Failure.unsupported }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsPrimaryMBRConversion(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) || supportsReadOnlyDMGPartitionEdit(row) { return true }
        guard supports(row), let bytes = row.byteCount, bytes.isMultiple(of: 512) else { return false }
        let suffix = row.url.pathExtension.lowercased()
        guard ["img", "raw", "vhd"].contains(suffix) else { return false }
        let guest = bytes - (suffix == "vhd" ? Int64(FixedVHDFooter.size) : 0)
        return supportsPrimaryMBRConversion(guestBytes: UInt64(max(0, guest)))
    }

    private static func supportsPrimaryMBRConversion(guestBytes: UInt64) -> Bool {
        guestBytes > UInt64(PartitionAddition.minimumSizeMiB) << 20
            && guestBytes <= (1 << 30) - DiskImageCopyLayout.standardGUIDBackupBytes
    }

    @_spi(ApplicationOwnership)
    public static func inspectPrimaryMBRConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PrimaryMBRConversion {
        guard supportsPrimaryMBRConversion(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (inspection, evidence) = try checkedReadOnlyDMGSource(fileBytes: count, read: read) { capacity, guest in
                    let table = try checkedPartitionTable(byteCount: capacity, read: guest)
                    return (table, try primaryMBRConversionSize(table, read: guest))
                }
                return .init(table: inspection.0, fixedVHD: nil, mapped: nil, readOnlyDMG: evidence, outputByteCount: inspection.1)
            }
            let (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count,
                extension: row.url.pathExtension.lowercased(), read: read)
            let layout = mapped?.layout
            let size = try primaryMBRConversionSize(table) { offset, length in
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                if let layout { return try layout.readProjection(at: offset, count: length, readingSource: read) }
                return try read(offset, length)
            }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil, outputByteCount: size)
        }
    }

    private static func primaryMBRConversionSize(_ table: PartitionAddition.Table,
        read: (UInt64, Int) throws -> Data) throws -> UInt64 {
        guard case .primaryMBR(let geometry, let mbr) = table, supportsPrimaryMBRConversion(guestBytes: geometry.byteCount),
              !geometry.partitions.isEmpty, mbr[..<440].allSatisfy({ $0 == 0 }), mbr[444..<446].allSatisfy({ $0 == 0 }),
              [446, 462, 478, 494].allSatisfy({ mbr[$0] == 0 }),
              geometry.partitions.allSatisfy({ $0.bytes.lowerBound >= DiskImageCopyLayout.standardGUIDFirstUsableByte })
        else { throw Failure.unsupported }
        try PrimaryMBRConversion.validateDataPartitions(geometry, read: read)
        // Preserve the entire guest before appending the secondary GUID table.
        let unit: UInt64 = 1 << 20
        return (geometry.byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
    }

    @_spi(ApplicationOwnership)
    public struct AppleMapGUIDConversion: Sendable, Equatable, CustomReflectable {
        fileprivate struct Volume: Sendable, Equatable {
            let partition: Partition
            let name: String
        }

        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let front: Data
        fileprivate let volumes: [Volume]
        public let outputByteCount: UInt64
        public var partitionCount: Int { volumes.count }
        public var sourceContainer: String? { fixedVHD == nil ? mapped?.formatName : "fixed VHD" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let inputByteCount = table.layout.byteCount
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension,
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? inputByteCount)
            else { throw FileOperationFailure.invalidRequest }
            let diskID = UUID()
            let ids = volumes.map { _ in UUID() }
            let partitions = zip(volumes, ids).map { volume, identity in
                DiskImageCopyLayout.ConvertedPartition(number: volume.partition.id, bytes: volume.partition.bytes,
                    label: volume.name, kind: .hfs, identity: identity)
            }
            let layout = try DiskImageCopyLayout.convertingApplePartitionMap(front, inputSize: inputByteCount,
                outputSize: outputByteCount, diskIdentity: diskID, partitions: partitions)
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskID,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == volumes.count else { throw Failure.invalidLayout }
                for (index, volume) in volumes.enumerated() {
                    let original = volume.partition, converted = result.partitions[index]
                    guard converted.id == original.id, converted.bytes == original.bytes, converted.kind == .macOSExtended,
                          converted.guidEntry?.identity == ids[index], converted.guidEntry?.name == volume.name,
                          converted.hfsVolumeHeader == original.hfsVolumeHeader else { throw Failure.invalidLayout }
                }
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table, observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .legacyMapToGUID,
                checkingOutput: { fd, size, check in
                    guard size == outputByteCount else { throw FileOperationFailure.destinationChanged }
                    do {
                        try verify { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                    } catch is Failure { throw FileOperationFailure.destinationChanged }
                }) { read, _ in
                guard try RawDiskImageLayout.checkedAppleMapConversion(byteCount: inputByteCount,
                    fixedVHD: fixedVHD, mapped: mapped, read: read) == self else { throw Failure.changed }
                try verify { offset, length in try layout.readProjection(at: offset, count: length, readingSource: read) }
                return layout
            }
        }
    }

    /// Check a driverless 512-byte Apple Partition Map in a detached guest.
    @_spi(ApplicationOwnership)
    public static func inspectAppleMapConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> AppleMapGUIDConversion? {
        guard supportsPrimaryMBRConversion(row), !supportsReadOnlyDMGPartitionEdit(row) else { return nil }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            switch suffix {
            case "vhd":
                let fixedVHD = try DetachedFixedVHD(fileBytes: size, read: readFile)
                return try checkedAppleMapConversion(byteCount: fixedVHD.capacity, fixedVHD: fixedVHD) { offset, length in
                    try fixedVHD.readGuest(at: offset, count: length, using: readFile)
                }
            case "vhdx", "qcow2":
                let mapped = try MappedGUIDImage(extension: suffix, fileBytes: size, check: { try Task.checkCancellation() }, read: readFile)
                guard mapped.logicalSectorBytes == 512 else { return nil }
                let layout = mapped.layout
                return try checkedAppleMapConversion(byteCount: mapped.capacity, mapped: mapped) { offset, length in
                    try layout.readProjection(at: offset, count: length, readingSource: readFile)
                }
            default:
                return try checkedAppleMapConversion(byteCount: size, read: readFile)
            }
        }
    }

    private static func checkedAppleMapConversion(byteCount: UInt64, fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
        read: (UInt64, Int) throws -> Data) throws -> AppleMapGUIDConversion? {
        let descriptor = try read(0, 512)
        guard descriptor.count == 512, descriptor.big(0, as: UInt16.self) == 0x4552 else { return nil }
        guard supportsPrimaryMBRConversion(guestBytes: byteCount), descriptor.big(2, as: UInt16.self) == 512,
              descriptor[8..<512].allSatisfy({ $0 == 0 }),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        for width: UInt64 in [512, 1_024, 2_048, 4_096] where byteCount.isMultiple(of: width) {
            guard try !read(byteCount - width, 8).starts(with: "EFI PART".utf8) else { throw Failure.unsupported }
        }
        let table = try checkedPartitionTable(byteCount: byteCount, read: read)
        guard case .appleMap(let image, _, _) = table, image.opticalVolume == nil,
              (2...32).contains(image.partitions.count), image.partitions.first?.kind == .partitionMap,
              image.partitions.first?.id == 1 else { throw Failure.unsupported }
        let firstUsable = DiskImageCopyLayout.standardGUIDFirstUsableByte
        let front = try read(0, Int(firstUsable))
        let mapEnd = (image.partitions.count + 1) * 512
        guard front.count == Int(firstUsable), front.prefix(512).elementsEqual(descriptor),
              front[mapEnd...].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
        var volumes: [AppleMapGUIDConversion.Volume] = []
        for partition in image.partitions.sorted(by: { $0.id < $1.id }) {
            let offset = partition.id * 512
            let record = front.subdata(in: offset..<(offset + 512))
            let status = record.big(88, as: UInt32.self)
            guard record.big(2, as: UInt16.self) == 0, record.big(80, as: UInt32.self) == 0,
                  UInt64(record.big(84, as: UInt32.self)) * 512 == UInt64(partition.bytes.count),
                  record[92...].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            switch partition.kind {
            case .partitionMap where status == 0x33, .freeSpace where status == 0x31: continue
            case .appleHFS where status == 0x33 || status == 0x37:
                let name = record[16..<48].prefix { $0 != 0 }
                guard partition.bytes.lowerBound >= firstUsable, partition.bytes.lowerBound.isMultiple(of: 4_096),
                      !name.isEmpty, name.allSatisfy({ (32...126).contains($0) }),
                      try convertibleHFSFormat(partition, read: read) != nil else { throw Failure.unsupported }
                volumes.append(.init(partition: partition, name: String(decoding: name, as: UTF8.self)))
            default: throw Failure.unsupported
            }
        }
        guard !volumes.isEmpty else { throw Failure.unsupported }
        let unit: UInt64 = 1 << 20
        let size = (byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
        return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, front: front, volumes: volumes, outputByteCount: size)
    }

    @_spi(ApplicationOwnership)
    public struct ExtendedMBRConversion: Sendable, Equatable, CustomReflectable {
        fileprivate struct Record: Sendable, Equatable {
            let offset: UInt64
            let bytes: Data
        }

        fileprivate let source: RawDiskImageLayout
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let mbr: Data
        fileprivate let extendedRecords: [Record]
        public let outputByteCount: UInt64
        public var partitionCount: Int { source.partitions.count }
        public var logicalPartitionCount: Int { extendedRecords.count }
        public var sourceContainer: String? { fixedVHD == nil ? mapped?.formatName : "fixed VHD" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            let fileBytes = fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? source.byteCount
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension, row.byteCount == Int64(fileBytes)
            else { throw FileOperationFailure.invalidRequest }
            let diskIdentity = UUID()
            let partitionIDs = source.partitions.map { _ in UUID() }
            let partitions = zip(source.partitions, partitionIDs).map { partition, identity in
                DiskImageCopyLayout.ConvertedPartition(number: partition.id, bytes: partition.bytes,
                    label: "Partition \(partition.id)", kind: .basicData, identity: identity)
            }
            let witnesses = extendedRecords.map { DiskImageCopyLayout.Replacement(offset: $0.offset, expecting: $0.bytes, bytes: $0.bytes) }
            let layout = try DiskImageCopyLayout.convertingExtendedMBR(mbr, records: witnesses, inputSize: source.byteCount,
                outputSize: outputByteCount, diskIdentity: diskIdentity, partitions: partitions)
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskIdentity,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == partitions.count else { throw Failure.invalidLayout }
                for (index, before) in source.partitions.enumerated() {
                    let after = result.partitions[index]
                    guard before.id == after.id, before.bytes == after.bytes, after.kind == .basicData,
                          after.guidEntry?.identity == partitionIDs[index], after.guidEntry?.name == "Partition \(before.id)",
                          before.fat32BootRecord == after.fat32BootRecord, before.exFATBootRecord == after.exFATBootRecord
                    else { throw Failure.invalidLayout }
                }
                for record in extendedRecords {
                    guard try read(record.offset, record.bytes.count) == record.bytes else { throw Failure.changed }
                }
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, size, check in
                        guard size == outputByteCount else { throw FileOperationFailure.destinationChanged }
                        do {
                            try verify { offset, length in
                                try check()
                                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                            }
                        } catch is Failure { throw FileOperationFailure.destinationChanged }
                    }) { fd, count, check in
                        func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard UInt64(count) == fileBytes else { throw Failure.changed }
                        if let fixedVHD, try DetachedFixedVHD(fileBytes: fileBytes, read: readFile) != fixedVHD { throw Failure.changed }
                        if let mapped, try MappedGUIDImage(extension: mapped.fileExtension, fileBytes: fileBytes,
                            check: check, read: readFile) != mapped { throw Failure.changed }
                        let mappedLayout = mapped?.layout
                        func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: readFile) }
                            if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: readFile) }
                            return try readFile(offset, length)
                        }
                        let fresh = try RawDiskImageLayout.checkedExtendedMBR(byteCount: source.byteCount,
                            fixedVHD: fixedVHD, mapped: mapped, read: readGuest)
                        guard fresh == self else { throw Failure.changed }
                        try verify { offset, length in
                            try layout.readProjection(at: offset, count: length, readingSource: readGuest)
                        }
                        return try mappedLayout?.applyingMappedCapacityChange(layout) ?? layout
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    /// Detect a complete, inactive extended chain in a detached 512-byte guest.
    @_spi(ApplicationOwnership)
    public static func inspectExtendedMBRConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ExtendedMBRConversion? {
        guard supportsPrimaryMBRConversion(row), !supportsReadOnlyDMGPartitionEdit(row) else { return nil }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            switch suffix {
            case "vhd":
                let fixed = try DetachedFixedVHD(fileBytes: size, read: readFile)
                return try checkedExtendedMBR(byteCount: fixed.capacity, fixedVHD: fixed) { offset, length in
                    try fixed.readGuest(at: offset, count: length, using: readFile)
                }
            case "vhdx", "qcow2":
                let mapped = try MappedGUIDImage(extension: suffix, fileBytes: size, check: { try Task.checkCancellation() }, read: readFile)
                guard mapped.logicalSectorBytes == 512 else { return nil }
                let layout = mapped.layout
                return try checkedExtendedMBR(byteCount: mapped.capacity, mapped: mapped) { offset, length in
                    try layout.readProjection(at: offset, count: length, readingSource: readFile)
                }
            default:
                return try checkedExtendedMBR(byteCount: size, read: readFile)
            }
        }
    }

    private static func checkedExtendedMBR(byteCount: UInt64, fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
        read: (UInt64, Int) throws -> Data) throws -> ExtendedMBRConversion? {
        let mbr = try read(0, 512)
        guard mbr.count == 512, mbr[510..<512].elementsEqual([0x55, 0xaa]),
              stride(from: 450, to: 510, by: 16).contains(where: { MBRPartition.isExtended(mbr[$0]) }) else { return nil }
        guard supportsPrimaryMBRConversion(guestBytes: byteCount), mbr[..<440].allSatisfy({ $0 == 0 }),
              mbr[444..<446].allSatisfy({ $0 == 0 }),
              stride(from: 446, to: 510, by: 16).allSatisfy({ offset in
                  mbr[offset] == 0 && (mbr[offset + 4] != 0 || mbr[offset..<(offset + 16)].allSatisfy { $0 == 0 })
              }) else { throw Failure.unsupported }
        let primary = try primaryMBREntries(mbr)
        let containers = primary.filter(\.isExtended)
        let minimum = DiskImageCopyLayout.standardGUIDFirstUsableByte
        guard containers.count == 1, let container = containers.first,
              primary.allSatisfy({ $0.start * 512 >= minimum && $0.end <= byteCount / 512 }) else { throw Failure.unsupported }
        var records: [ExtendedMBRConversion.Record] = []
        guard let logical = try logicalMBRPartitions(in: container, sector: 512, read: read, observing: { offset, record in
            guard offset >= minimum, record[..<446].allSatisfy({ $0 == 0 }), record[446] == 0 else { return false }
            records.append(.init(offset: offset, bytes: record))
            return true
        }), records.count == logical.count else { throw Failure.unsupported }
        let entries = (primary.filter { !$0.isExtended } + logical).sorted { $0.start < $1.start }
        let observed = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard observed.scheme == .masterBootRecord, observed.imageFormat == .raw, observed.logicalSectorBytes == 512,
              !observed.hasUnverifiedExtendedPartition, !observed.hasUnverifiedEmbeddedMap, observed.opticalVolume == nil,
              observed.partitions.count == entries.count else { throw Failure.unsupported }
        try PrimaryMBRConversion.validateDataPartitions(observed, read: read)
        for (entry, part) in zip(entries, observed.partitions) {
            let extent = entry.start * 512..<entry.end * 512
            guard part.id == entry.id, part.bytes == extent else { throw Failure.invalidLayout }
            if entry.type == 0x07, let volume = part.exFATBootRecord {
                guard volume.capacity == UInt64(extent.count), volume.rootMetadata != nil,
                      !volume.markedDirty, !volume.reportsMediaFailure else { throw Failure.unsupported }
            } else if [0x0b, 0x0c].contains(entry.type), let volume = part.fat32BootRecord {
                let boot = try read(extent.lowerBound, 512)
                guard volume.capacity == UInt64(extent.count), volume.allocation?.checkedMirror == true,
                      volume.allocation?.badClusters == 0, boot.count == 512,
                      boot.little(28, as: UInt32.self) == entry.start,
                      boot.little(50, as: UInt16.self) == 6, try read(extent.lowerBound + 6 * 512, 512) == boot
                else { throw Failure.unsupported }
            } else { throw Failure.unsupported }
        }
        let unit: UInt64 = 1 << 20
        let size = (byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
        return .init(source: observed, fixedVHD: fixedVHD, mapped: mapped, mbr: mbr, extendedRecords: records, outputByteCount: size)
    }

    @_spi(ApplicationOwnership)
    public struct GUIDToPrimaryMBR: Sendable, CustomReflectable {
        fileprivate let image: GUIDImageResize
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public var partitionCount: Int { image.partitionCount }
        public var byteCount: UInt64 { image.byteCount }
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            let fileBytes = readOnlyDMG?.fileBytes ?? fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? byteCount
            guard RawDiskImageLayout.supportsGUIDToPrimaryMBR(row), (suffix == "vhd") == isFixedVHD,
                  RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) == (readOnlyDMG != nil), mappedSuffix == mapped?.fileExtension,
                  row.byteCount == Int64(fileBytes) else {
                throw FileOperationFailure.invalidRequest
            }
            if let readOnlyDMG {
                return try await readOnlyDMG.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations, prepareEdit: checkedDMGEdit)
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(image), observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .guidToPrimaryMBR) {
                read, _ in try transformation(read: read)
            }
        }

        private func checkedDMGEdit(_ descriptor: Int32, check: @Sendable () throws -> Void) throws -> UDIFCopyEdit {
            guard let readOnlyDMG else { throw FileOperationFailure.invalidRequest }
            do {
                var wrapper = try readOnlyDMG.reopen(descriptor, check: check)
                func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                    try wrapper.readBytes(at: offset, length: length) {
                        try check()
                        return try RawDiskImageLayout.read(descriptor, offset: $0, length: $1)
                    }
                }
                guard try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest) == image else {
                    throw FileOperationFailure.sourceChanged
                }
                let layout = try transformation(read: readGuest)
                let projected = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount) {
                    try layout.readProjection(at: $0, count: $1, readingSource: readGuest)
                }
                guard case .primaryMBR = projected else { throw Failure.invalidLayout }
                return UDIFCopyEdit(layout: layout) { output, check in
                    let actual = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount) {
                        try check()
                        return try RawDiskImageLayout.read(output, offset: $0, length: $1)
                    }
                    guard actual == projected else { throw FileOperationFailure.destinationChanged }
                }
            } catch is Failure { throw FileOperationFailure.sourceChanged }
        }

        fileprivate func transformation(read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            let partitions = image.geometry.partitions
            guard image.sector == 512, (1...4).contains(partitions.count), image.protectiveEntry == 446,
                  image.mbr[..<446].allSatisfy({ $0 == 0 }), image.mbr[462..<510].allSatisfy({ $0 == 0 }),
                  image.primary.little(80, as: UInt32.self) == 128, image.primary.little(84, as: UInt32.self) == 128,
                  partitions.allSatisfy({ (1...4).contains($0.id) }) else { throw Failure.unsupported }
            let table = image.backup.prefix(16_384)
            let occupied = Set(partitions.map(\.id))
            for slot in 1...128 where !occupied.contains(slot) {
                let offset = (slot - 1) * 128
                guard table[offset..<(offset + 128)].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            }
            let planned = try partitions.map { part in
                let offset = (part.id - 1) * 128
                guard table.little(offset + 48, as: UInt64.self) == 0,
                      let type = try primaryType(of: part, read: read) else { throw Failure.unsupported }
                return (slot: part.id, bytes: part.bytes, type: type)
            }
            let head = try read(0, Int(DiskImageCopyLayout.standardGUIDFirstUsableByte))
            guard UInt64(head.count) == DiskImageCopyLayout.standardGUIDFirstUsableByte,
                  head.prefix(512) == image.mbr, head[512..<1_024] == image.primary, head.suffix(16_384) == table else {
                throw Failure.invalidLayout
            }
            let mutation = try DiskImageCopyLayout.replacingGUIDWithPrimaryMBR(front: head, backup: image.backup,
                size: byteCount, partitions: planned)
            let projected = try RawDiskImageLayout.readLayout(byteCount: byteCount) { offset, count in
                try mutation.readProjection(at: offset, count: count, readingSource: read)
            }
            guard projected.scheme == .masterBootRecord, projected.logicalSectorBytes == 512, projected.diskGUID == nil,
                  projected.partitions.count == partitions.count else { throw Failure.invalidLayout }
            for (original, converted) in zip(partitions.sorted { $0.id < $1.id }, projected.partitions.sorted { $0.id < $1.id }) {
                guard original.id == converted.id, original.bytes == converted.bytes, converted.guidEntry == nil,
                      original.fat16BootRecord == converted.fat16BootRecord, original.fat32BootRecord == converted.fat32BootRecord,
                      original.exFATBootRecord == converted.exFATBootRecord, original.ext4Superblock == converted.ext4Superblock,
                      original.ntfsBootRecord == converted.ntfsBootRecord,
                      original.hfsVolumeHeader == converted.hfsVolumeHeader else {
                    throw Failure.invalidLayout
                }
            }
            return mutation
        }

        private func primaryType(of part: Partition, read: (UInt64, Int) throws -> Data) throws -> UInt8? {
            let size = part.bytes.upperBound - part.bytes.lowerBound
            if part.kind == .macOSExtended {
                return try RawDiskImageLayout.convertibleHFSFormat(part, read: read)?.primaryMBRType
            }
            if part.kind == .linuxData, let ext4 = part.ext4Superblock, ext4.capacity == size, ext4.uuid != nil,
               !ext4.reportsErrors, !ext4.reportsJournal, !ext4.needsJournalRecovery, !ext4.markedReadOnly {
                return BlankDiskImageOptions.PartitionFormat.ext4.primaryMBRType
            }
            guard part.kind == .basicData, part.reportedDataCapacity == size else { return nil }
            if part.fat16BootRecord?.allocation?.checkedMirror == true, part.fat16BootRecord?.allocation?.badClusters == 0 {
                return BlankDiskImageOptions.PartitionFormat.fat16.primaryMBRType
            }
            if part.fat32BootRecord?.allocation?.checkedMirror == true, part.fat32BootRecord?.allocation?.badClusters == 0 {
                return BlankDiskImageOptions.PartitionFormat.fat32.primaryMBRType
            }
            if let exFAT = part.exFATBootRecord, !exFAT.markedDirty, !exFAT.reportsMediaFailure,
               exFAT.rootMetadata != nil { return BlankDiskImageOptions.PartitionFormat.exFAT.primaryMBRType }
            if image.geometry.checkedNTFSPartition(of: part) != nil { return 0x07 }
            return nil
        }
    }

    static func convertibleHFSFormat(_ part: Partition, read: (UInt64, Int) throws -> Data)
        throws -> BlankDiskImageOptions.PartitionFormat? {
        guard let header = part.hfsVolumeHeader, !header.reportsJournal, header.capacity == UInt64(part.bytes.count),
              header.format != .hfsX || header.catalogComparison != nil else { return nil }
        let start = try read(part.bytes.lowerBound, 1_536)
        let alternate = try read(part.bytes.upperBound - 1_024, 512)
        guard start.count == 1_536, alternate.count == 512 else { throw Failure.changed }
        // Require an unmounted data volume with neither boot blocks nor
        // blessed Finder folders. The last eight Finder bytes are its ID.
        let unmounted: UInt32 = 1 << 8
        let excluded: UInt32 = 1 << 7 | 1 << 11 | 1 << 13 | 1 << 14 | 1 << 15 | 1 << 30
        let primaryFlags = start.big(1_028, as: UInt32.self)
        let alternateFlags = alternate.big(4, as: UInt32.self)
        guard primaryFlags & (unmounted | excluded) == unmounted, alternateFlags & (unmounted | excluded) == unmounted,
              start.prefix(1_024).allSatisfy({ $0 == 0 }), start[1_104..<1_128].allSatisfy({ $0 == 0 }),
              alternate[80..<104].allSatisfy({ $0 == 0 }) else { return nil }
        return header.format == .hfsX ? .hfsX : .hfsPlus
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDToPrimaryMBR(_ row: FileEntry) -> Bool {
        supportsReadOnlyDMGPartitionEdit(row) || MappedGUIDImage.supports(row)
            || supports(row) && ["img", "raw", "vhd"].contains(row.url.pathExtension.lowercased())
                && row.byteCount.map { ((1 << 20)...(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDToPrimaryMBR(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDToPrimaryMBR {
        guard supportsGUIDToPrimaryMBR(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (image, evidence) = try checkedReadOnlyDMGCapacity(fileBytes: count, read: read)
                let plan = GUIDToPrimaryMBR(image: image, fixedVHD: nil, mapped: nil, readOnlyDMG: evidence)
                var wrapper = try evidence.reopen(fd, check: { try Task.checkCancellation() })
                _ = try plan.transformation { try wrapper.readBytes(at: $0, length: $1, read: read) }
                return plan
            }
            let suffix = row.url.pathExtension.lowercased()
            let fixedVHD = suffix == "vhd"
                ? try DetachedFixedVHD(fileBytes: count, read: read) : nil
            let mapped = ["vhdx", "qcow2"].contains(suffix)
                ? try MappedGUIDImage(extension: suffix, fileBytes: count, check: { try Task.checkCancellation() }, read: read) : nil
            if let mapped, mapped.logicalSectorBytes != 512 { throw Failure.unsupported }
            if fixedVHD == nil, mapped == nil, try read(count - 512, 8).elementsEqual("conectix".utf8) {
                throw Failure.unsupportedImageEncoding
            }
            let mappedLayout = mapped?.layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: read) }
                return try read(offset, length)
            }
            let image = try checkedGUIDImage(byteCount: fixedVHD?.capacity ?? mapped?.capacity ?? count, read: readGuest)
            let plan = GUIDToPrimaryMBR(image: image, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil)
            _ = try plan.transformation(read: readGuest)
            return plan
        }
    }

    @_spi(ApplicationOwnership)
    public struct PartitionAddition: Sendable, CustomReflectable {
        public static let minimumSizeMiB = BlankDiskImageOptions.Size.minimumMiB

        enum MappedEdit: Equatable, Sendable { case partition, name, guidToPrimaryMBR, legacyMapToGUID }

        public struct Space: Equatable, Sendable {
            public let startByte: UInt64
            public let minimumSizeMiB: Int
            public let maximumSizeMiB: Int
            public let exactByteCount: UInt64?
            fileprivate let entry: Int
        }

        enum Table: Sendable, Equatable {
            case guid(GUIDImageResize)
            case primaryMBR(RawDiskImageLayout, sector: Data)
            case appleMap(RawDiskImageLayout, descriptor: Data, entries: Data)

            var layout: RawDiskImageLayout {
                switch self {
                case .guid(let image): image.geometry
                case .primaryMBR(let layout, _), .appleMap(let layout, _, _): layout
                }
            }

            var formats: [BlankDiskImageOptions.PartitionFormat] {
                switch self {
                case .guid(let image):
                    image.sector == 512 ? BlankDiskImageOptions.PartitionFormat.allCases
                        : BlankDiskImageOptions.PartitionFormat.allCases.filter(\.supportsFourKiBSectors)
                case .primaryMBR: BlankDiskImageOptions.PartitionFormat.allCases.filter { $0.primaryMBRType != nil }
                case .appleMap: [.hfsPlus, .hfsX]
                }
            }

            var sectorSize: BlankDiskImageOptions.LogicalSectorSize {
                layout.logicalSectorBytes == 4_096 ? .fourKiB : .bytes512
            }
        }

        fileprivate enum VolumeEdit: Sendable {
            case insert, initialize, replace

            func source(at extent: Range<UInt64>) -> DiskImageCopyLayout.PartitionSource {
                switch self {
                case .insert: .vacant(extent)
                case .initialize: .blankAllocatedPartition(extent)
                case .replace: .discard(extent)
                }
            }
        }

        struct CheckedReadOnlyDMG: Equatable, Sendable {
            enum Payload: Equatable, Sendable {
                case contiguous(UDIFDiskImage.ContiguousEvidence, DiskImageCopyLayout.PayloadIntegrity)
                case compressed(CheckedCompressedDMG)
            }
            let fileBytes: UInt64
            let guestBytes: UInt64
            let payload: Payload

            var isCompressed: Bool {
                if case .compressed = payload { return true }
                return false
            }

            func reopen(_ fd: Int32, check: @Sendable () throws -> Void) throws -> UDIFDiskImage {
                do {
                    switch payload {
                    case .compressed(let compressed): return try compressed.readImage(fd, check: check)
                    case .contiguous(let expected, _):
                        guard let image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true, read: {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                        }), image.byteCount == guestBytes, image.contiguousEvidence == expected else {
                            throw FileOperationFailure.sourceChanged
                        }
                        return image
                    }
                } catch is Failure { throw FileOperationFailure.sourceChanged }
            }

            func verifyAPFSPartition(_ fd: Int32, extent: Range<UInt64>, scratch: URL, excluding roots: [URL],
                                     check: @Sendable () throws -> Void) throws -> Bool {
                var image = try reopen(fd, check: check)
                return try RawDiskImageLayout.verifyUDIFAPFS(&image, extent: extent, in: scratch, excluding: roots,
                    expecting: payload, check: check) {
                    try check()
                    return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                }
            }

            func prepareRawCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                excluding roots: [URL], using operations: RecoverableFileOperations,
                prepareEdit: @escaping @Sendable (Int32, @Sendable () throws -> Void) throws -> UDIFCopyEdit) async throws -> ReceivedFilePlan {
                switch payload {
                case .compressed(let compressed):
                    return try await compressed.prepareRawCopy(of: row, named: name, observing: selection,
                        excluding: roots, using: operations, prepareEdit: prepareEdit)
                case .contiguous(_, let integrity):
                    return try await operations.prepareUDIFPayloadCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                        guestBytes: guestBytes, guestSHA256: integrity.sha256, validateEnvelope: { fd, check in
                            _ = try reopen(fd, check: check)
                        }, readPayload: { fd, check, consume in
                            var offset: UInt64 = 0
                            while offset < guestBytes {
                                try check()
                                let length = Int(min(64 << 10, guestBytes - offset))
                                try consume(RawDiskImageLayout.read(fd, offset: offset, length: length))
                                offset += UInt64(length)
                            }
                        }, prepareEdit: prepareEdit)
                }
            }
        }

        fileprivate let table: Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: CheckedReadOnlyDMG?
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public let spaces: [Space]
        public var formats: [BlankDiskImageOptions.PartitionFormat] {
            table.formats.filter { format in spaces.contains { sizes(for: format, in: $0) != nil } }
        }
        public func sizes(for format: BlankDiskImageOptions.PartitionFormat, in space: Space) -> ClosedRange<Int>? {
            guard table.formats.contains(format), spaces.contains(space) else { return nil }
            if let bytes = space.exactByteCount,
               !format.canCreateEmptyPartition(at: space.startByte..<(space.startByte + bytes), sectorSize: table.sectorSize) {
                return nil
            }
            let minimum = max(space.minimumSizeMiB, format.minimumSizeMiB(for: table.sectorSize))
            return minimum <= space.maximumSizeMiB ? minimum...space.maximumSizeMiB : nil
        }
        public func canAddEFISystemPartition(in space: Space) -> Bool {
            guard case .guid(let image) = table, image.sector == 512,
                  !image.geometry.partitions.contains(where: { $0.kind == .efi }),
                  let sizes = sizes(for: .fat32, in: space), space.exactByteCount == nil else { return false }
            return sizes.contains(BlankDiskImageOptions.efiSystemPartitionMiB)
        }

        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareEFISystemPartitionCopy(of row: FileEntry, in space: Space, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard canAddEFISystemPartition(in: space),
                  Self.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  case .guid(let image) = table
            else { throw FileOperationFailure.invalidRequest }
            let length = UInt64(BlankDiskImageOptions.efiSystemPartitionMiB) << 20
            let extent = space.startByte..<(space.startByte + length)
            let entry = space.entry, label = "EFI", id = UUID()
            let changes = Self.editingGUIDEntry(in: image, entry: entry,
                type: BlankDiskImageOptions.efiSystemPartitionGUIDType, at: extent, label: label, id: id)
            let serial = UInt32.random(in: 1...UInt32.max), time = Date()
            let original = image.geometry
            let outputBytes = fixedVHD?.fileBytes ?? original.byteCount
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: original.byteCount, read: read)
                try Self.requireUnchangedLayout(result, except: entry, in: original)
                guard let system = result.partitions.first(where: { $0.id == entry }), system.kind == .efi,
                      system.bytes == extent, system.guidEntry?.identity == id, system.guidEntry?.name == label,
                      try Self.isEmptyEFISystemPartition(system, label: label, read: read) else { throw Failure.invalidLayout }
            }
            return try await Self.prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                checkingOutput: { fd, size, check in
                    guard size == outputBytes else { throw FileOperationFailure.destinationChanged }
                    do {
                        try verify { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                    } catch is Failure { throw FileOperationFailure.destinationChanged }
                }) { read, check in
                    let volume = try DiskImageCopyLayout.blankPartition(.fat32, at: extent, label: label, sectorSize: .bytes512,
                        serial: serial, volumeID: id, timestamp: time, includesEFIDirectory: true, check: check)
                    let mutation = DiskImageCopyLayout(range: 0..<original.byteCount,
                        replacements: (changes + volume).sorted { $0.offset < $1.offset }, partitionSource: .vacant(extent))
                    try verify { offset, length in
                        var bytes = try read(offset, length)
                        guard mutation.apply(to: &bytes, startingAt: offset) else { throw Failure.changed }
                        return bytes
                    }
                    return mutation
                }
        }

        private static func isEmptyEFISystemPartition(_ partition: Partition, label: String,
            read: (UInt64, Int) throws -> Data) throws -> Bool {
            guard let fat = partition.fat32BootRecord, let allocation = fat.allocation,
                  allocation.checkedMirror, allocation.badClusters == 0,
                  fat.capacity == UInt64(partition.bytes.count), fat.volumeLabel == label,
                  (512...4_096).contains(fat.clusterBytes) else { return false }
            let start = partition.bytes.lowerBound
            let boot = try read(start, 512)
            guard boot.count == 512, boot.little(11, as: UInt16.self) == 512,
                  boot.little(28, as: UInt32.self) == start / 512, boot.little(44, as: UInt32.self) == 2,
                  try read(start + 6 * 512, 512) == boot else { return false }
            let reserved = UInt64(boot.little(14, as: UInt16.self))
            let sectorsPerFAT = UInt64(boot.little(36, as: UInt32.self))
            let rootOffset = start + (reserved + 2 * sectorsPerFAT) * 512
            let cluster = UInt64(fat.clusterBytes)
            guard reserved == 32, sectorsPerFAT > 0, rootOffset.isMultiple(of: 4_096),
                  rootOffset + 2 * cluster <= partition.bytes.upperBound,
                  allocation.freeBytes == (partition.bytes.upperBound - rootOffset) / cluster * cluster - 2 * cluster
            else { return false }
            let root = try read(rootOffset, fat.clusterBytes), child = try read(rootOffset + cluster, fat.clusterBytes)
            let firstFAT = try read(start + reserved * 512, 512)
            guard root.count == fat.clusterBytes, child.count == fat.clusterBytes, firstFAT.count == 512 else { return false }
            return root.prefix(11).elementsEqual("EFI        ".utf8) && root[11] == 0x08
                && root[32..<43].elementsEqual("EFI        ".utf8) && root[43] == 0x10
                && root.little(52, as: UInt16.self) == 0 && root.little(58, as: UInt16.self) == 3
                && root[64...].allSatisfy { $0 == 0 } && firstFAT.little(12, as: UInt32.self) == 0x0fff_ffff
                && child.prefix(11).elementsEqual(".          ".utf8) && child[11] == 0x10
                && child.little(26, as: UInt16.self) == 3
                && child[32..<43].elementsEqual("..         ".utf8) && child[43] == 0x10
                && child.little(58, as: UInt16.self) == 0 && child[64...].allSatisfy { $0 == 0 }
        }

        public func prepareCopy(of row: FileEntry, in space: Space, format: BlankDiskImageOptions.PartitionFormat, label: String,
            sizeMiB: Int? = nil, apfsAllocation: BlankDiskImageOptions.APFSAllocation = .init(), named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard Self.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  let sizes = sizes(for: format, in: space), let label = format.volumeName(label) else {
                throw FileOperationFailure.invalidRequest
            }
            let length: UInt64
            if let exact = space.exactByteCount {
                guard sizeMiB == nil else { throw FileOperationFailure.invalidRequest }
                length = exact
            } else {
                guard let sizeMiB, sizes.contains(sizeMiB) else {
                    throw FileOperationFailure.invalidRequest
                }
                length = UInt64(sizeMiB) << 20
            }
            let extent = space.startByte..<(space.startByte + length)
            return try await Self.prepareVolumeCopy(of: row, named: name, in: table, entry: space.entry, extent: extent,
                format: format, label: label, allocation: apfsAllocation, partitionID: UUID(), edit: .insert,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG)
        }

        fileprivate static func matchesImageRow(_ row: FileEntry, in table: Table, fixedVHD: DetachedFixedVHD?,
            mapped: MappedGUIDImage?, readOnlyDMG: CheckedReadOnlyDMG? = nil) -> Bool {
            if let readOnlyDMG {
                return RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) && row.byteCount == Int64(readOnlyDMG.fileBytes)
            }
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            return (RawDiskImageLayout.supportsPartitionAddition(row) || MappedGUIDImage.supports(row))
                && (suffix == "vhd") == (fixedVHD != nil)
                && mappedSuffix == mapped?.fileExtension
                && row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? table.layout.byteCount)
        }

        fileprivate static func prepareVolumeCopy(of row: FileEntry, named name: String, in table: Table, entry: Int,
            extent: Range<UInt64>, format: BlankDiskImageOptions.PartitionFormat, label: String,
            allocation: BlankDiskImageOptions.APFSAllocation, partitionID: UUID, edit: VolumeEdit,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
            fixedVHD: DetachedFixedVHD?, mapped: MappedGUIDImage?, readOnlyDMG: CheckedReadOnlyDMG? = nil,
            allowingBlankPrimaryMBR: Bool = false)
            async throws -> ReceivedFilePlan {
            if format.isAPFS {
                guard case .guid(let image) = table, format.canCreateEmptyPartition(at: extent, sectorSize: table.sectorSize),
                      format.volumeName(label) == label, allocation.fits(capacityBytes: UInt64(extent.count))
                else { throw FileOperationFailure.invalidRequest }
                let volume = APFSImageVolume(extent: extent, label: label, caseSensitive: format == .apfsCaseSensitive,
                                             allocation: allocation)
                let original = table.layout
                let changes = editingGUIDEntry(in: image, entry: entry, type: format.guidType, at: extent, label: label, id: partitionID)
                let mutation = DiskImageCopyLayout(range: 0..<original.byteCount, replacements: changes,
                    partitionSource: edit.source(at: extent), authoredAPFSVolume: volume)
                return try await prepareEditedCopy(of: row, named: name, in: table, observing: selection, excluding: roots,
                    using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG, checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.readLayout(byteCount: fixedVHD?.capacity ?? size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try requireUnchangedLayout(result, except: entry, in: original)
                        guard let edited = result.partitions.first(where: { $0.id == entry }),
                              edited.guidEntry?.identity == partitionID, edited.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true,
                              RawDiskImageLayout.matchesAuthoredAPFS(edited, volume: volume)
                        else { throw FileOperationFailure.destinationChanged }
                    }) { read, _ in
                        let result = try checkingChange(mutation, to: entry, in: original, read: read)
                        guard let projected = result.partitions.first(where: { $0.id == entry }), projected.kind == .apfs,
                              projected.bytes == extent, projected.apfsHeader == nil, projected.guidEntry?.identity == partitionID,
                              projected.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true
                        else { throw Failure.invalidLayout }
                        return mutation
                    }
            }
            guard allocation.isDefault else { throw FileOperationFailure.invalidRequest }
            let volumeID = UUID(), serial = UInt32.random(in: 1...UInt32.max), timestamp = Date()
            return try await prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                allowingBlankPrimaryMBR: allowingBlankPrimaryMBR) { read, check in
                try creatingVolume(in: table, entry: entry, format: format, at: extent, edit: edit,
                    label: label, id: partitionID, serial: serial, volumeID: volumeID, timestamp: timestamp, read: read, check: check)
            }
        }

        static func prepareEditedCopy(of row: FileEntry, named name: String, in table: Table,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
            fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
            readOnlyDMG: CheckedReadOnlyDMG? = nil,
            mappedEdit: MappedEdit = .partition,
            allowingBlankPrimaryMBR: Bool = false,
            checkingOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
            checkingReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
            editing edit: @escaping @Sendable ((UInt64, Int) throws -> Data, () throws -> Void) throws -> DiskImageCopyLayout)
            async throws -> ReceivedFilePlan {
            let byteCount = table.layout.byteCount
            let fileBytes = fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? byteCount
            if let readOnlyDMG {
                guard fixedVHD == nil, mapped == nil, case .guid = table, table.sectorSize == .bytes512,
                      readOnlyDMG.guestBytes == byteCount else { throw FileOperationFailure.invalidRequest }
            }
            if let readOnlyDMG, case .compressed(let compressed) = readOnlyDMG.payload {
                guard case .guid(let original) = table else {
                    throw FileOperationFailure.invalidRequest
                }
                return try await compressed.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations, prepareEdit: { fd, check in
                        do {
                            var wrapper = try compressed.readImage(fd, check: check)
                            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                                try wrapper.readMetadata(at: offset, length: length) {
                                    try check()
                                    return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                                }
                            }
                            guard try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest) == original
                            else { throw FileOperationFailure.sourceChanged }
                            let layout = try edit(readGuest, check)
                            let projected = try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount) {
                                try layout.readProjection(at: $0, count: $1, readingSource: readGuest)
                            }
                            return UDIFCopyEdit(layout: layout, checkReadOnlyOutput: checkingReadOnlyOutput) { output, check in
                                let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount) { offset, length in
                                    try check()
                                    return try RawDiskImageLayout.read(output, offset: offset, length: length)
                                }
                                guard result.mbr == projected.mbr, result.primary == projected.primary,
                                      result.backup == projected.backup else { throw FileOperationFailure.destinationChanged }
                                if let checkingOutput {
                                    try checkingOutput(output, byteCount, check)
                                } else if result.geometry != projected.geometry {
                                    throw FileOperationFailure.destinationChanged
                                }
                            }
                        } catch is Failure { throw FileOperationFailure.sourceChanged }
                    })
            }
            if let fixedVHD {
                // A fixed VHD has a flat 512-byte guest and a separate footer.
                // The guest edit uses the same checked map as the raw image.
                guard table.sectorSize == .bytes512, fixedVHD.capacity == byteCount
                else { throw FileOperationFailure.invalidRequest }
            }
            if let mapped {
                guard fixedVHD == nil,
                      mapped.capacity == byteCount, let logicalSectorBytes = table.layout.logicalSectorBytes,
                      mapped.logicalSectorBytes == UInt64(exactly: logicalSectorBytes)
                else { throw FileOperationFailure.invalidRequest }
            }
            let mappedLayout = mapped?.layout
            let outputVHD = mappedEdit == .legacyMapToGUID ? nil : fixedVHD
            let outputCheck: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = if let outputVHD {
                { descriptor, count, check in
                    try outputVHD.checkOutput(descriptor, fileBytes: count, check: check)
                    try checkingOutput?(descriptor, count, check)
                }
            } else { checkingOutput }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: outputVHD == nil ? .raw : .editedFixedVHD, checkingOutput: outputCheck,
                    checkingReadOnlyOutput: checkingReadOnlyOutput) {
                    fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard UInt64(count) == fileBytes else { throw FileOperationFailure.sourceChanged }
                    if let fixedVHD {
                        guard try DetachedFixedVHD(fileBytes: fileBytes, read: read) == fixedVHD else {
                            throw FileOperationFailure.sourceChanged
                        }
                    }
                    if let mapped {
                        guard try MappedGUIDImage(extension: mapped.fileExtension, fileBytes: fileBytes, check: check, read: read) == mapped
                        else { throw FileOperationFailure.sourceChanged }
                    }
                    if let readOnlyDMG, case .contiguous(let envelope, _) = readOnlyDMG.payload {
                        guard let image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true, read: read),
                              image.byteCount == byteCount, image.contiguousEvidence == envelope
                        else { throw FileOperationFailure.sourceChanged }
                    }
                    func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                        if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                        if let mappedLayout {
                            return try mappedLayout.readProjection(at: offset, count: length, readingSource: read)
                        }
                        return try read(offset, length)
                    }
                    let current: Table
                    if case .guid = table { current = .guid(try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest)) }
                    else {
                        current = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount,
                            allowingBlankPrimaryMBR: allowingBlankPrimaryMBR, read: readGuest)
                    }
                    guard current == table else { throw FileOperationFailure.sourceChanged }
                    let output = try edit(readGuest, check)
                    if let readOnlyDMG, case .contiguous(_, let payload) = readOnlyDMG.payload {
                        return try output.checkingReadOnlyDMGPartitionEdit(payload, sourceBytes: fileBytes)
                    }
                    if let mappedLayout {
                        switch mappedEdit {
                        case .partition: return try mappedLayout.applyingMappedPartitionEdit(output)
                        case .name: return try mappedLayout.applyingMappedPartitionNameChange(output)
                        case .guidToPrimaryMBR: return try mappedLayout.applyingMappedGUIDToPrimaryMBR(output)
                        case .legacyMapToGUID: return try mappedLayout.applyingMappedCapacityChange(output)
                        }
                    }
                    if outputVHD != nil, case .primaryMBR = table { try output.validatePrimaryMBRPartitionEdit() }
                    return outputVHD == nil ? output : try output.retainingFixedVHDFooter(after: byteCount)
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }

        private static func creatingVolume(in table: Table, entry: Int, format: BlankDiskImageOptions.PartitionFormat,
            at extent: Range<UInt64>, edit: VolumeEdit, label: String, id: UUID, serial: UInt32, volumeID: UUID, timestamp: Date,
            read: (UInt64, Int) throws -> Data,
            check: () throws -> Void) throws -> DiskImageCopyLayout {
            let original = table.layout
            let changes: [DiskImageCopyLayout.Replacement]
            switch table {
            case .guid(let image): changes = editingGUIDEntry(in: image, entry: entry, type: format.guidType, at: extent, label: label, id: id)
            case .primaryMBR(_, let sector):
                if edit == .insert { changes = [try DiskImageCopyLayout.insertPrimaryMBRPartition(format, at: extent, slot: entry, in: sector)] }
                else { changes = [try DiskImageCopyLayout.retypePrimaryMBRPartition(format, slot: entry, in: sector)] }
            case .appleMap(_, _, let entries):
                guard edit != .initialize, table.formats.contains(format) else { throw Failure.unsupported }
                let record = appleMapRecord(entries, at: entry)
                let type = appleMapType(format == .hfsX ? "Apple_HFSX" : "Apple_HFS")
                var updated = record
                if edit == .insert {
                    guard isPlainAppleMapFreeSpace(record, bytes: extent) else { throw Failure.changed }
                    updated.replaceSubrange(16..<48, with: appleMapType(label))
                    updated.replaceSubrange(88..<92, with: [0, 0, 0, 0x37])
                }
                updated.replaceSubrange(48..<80, with: type)
                changes = [.init(offset: UInt64(entry * 512), expecting: record, bytes: updated)]
            }
            let volume = try DiskImageCopyLayout.blankPartition(format, at: extent, label: label, sectorSize: table.sectorSize, serial: serial,
                volumeID: volumeID, timestamp: timestamp, check: check)
            let mutation = DiskImageCopyLayout(range: 0..<original.byteCount,
                replacements: (changes + volume).sorted { $0.offset < $1.offset }, partitionSource: edit.source(at: extent))
            let result = try checkingChange(mutation, to: entry, in: original, read: read)
            guard let added = result.partitions.first(where: { $0.id == entry }), added.bytes == extent,
                  Self.matches(added, format: format, label: label) else { throw Failure.invalidLayout }
            if case .guid = table {
                guard added.guidEntry?.identity == id, added.guidEntry?.name?.utf8.elementsEqual(label.utf8) == true
                else { throw Failure.invalidLayout }
            }
            return mutation
        }

        fileprivate static func removingVolume(_ partition: Partition, in table: Table, requiringBlank: Bool,
                                                 read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            let changes: [DiskImageCopyLayout.Replacement]
            switch table {
            case .guid(let image):
                changes = rewritingGUIDTable(in: image) { entries in
                    let offset = (partition.id - 1) * 128
                    entries.resetBytes(in: offset..<(offset + 128))
                }
            case .primaryMBR(_, let sector):
                let offset = 446 + (partition.id - 1) * 16
                var updated = sector
                updated.resetBytes(in: offset..<(offset + 16))
                changes = [.init(offset: 0, expecting: sector, bytes: updated)]
            case .appleMap(_, _, let entries):
                let record = appleMapRecord(entries, at: partition.id)
                var updated = record
                updated.replaceSubrange(16..<48, with: appleMapType("Extra"))
                updated.replaceSubrange(48..<80, with: appleMapType("Apple_Free"))
                updated.replaceSubrange(88..<92, with: [0, 0, 0, 0x31])
                changes = [.init(offset: UInt64(partition.id * 512), expecting: record, bytes: updated)]
            }
            let original = table.layout
            let source: DiskImageCopyLayout.PartitionSource = requiringBlank ? .blankAllocatedPartition(partition.bytes) : .discard(partition.bytes)
            let mutation = DiskImageCopyLayout(range: 0..<original.byteCount, replacements: changes, partitionSource: source)
            let result = try checkingChange(mutation, to: partition.id, in: original, read: read)
            let replaced = result.partitions.first(where: { $0.id == partition.id })
            if case .appleMap = table {
                guard replaced?.kind == .freeSpace, replaced?.bytes == partition.bytes else { throw Failure.invalidLayout }
            } else if replaced != nil { throw Failure.invalidLayout }
            return mutation
        }

        private static func checkingChange(_ mutation: DiskImageCopyLayout, to entry: Int, in original: RawDiskImageLayout,
                                            read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let result = try RawDiskImageLayout.readLayout(byteCount: original.byteCount) { offset, length in
                var bytes = try read(offset, length)
                guard bytes.count == length, mutation.apply(to: &bytes, startingAt: offset) else { throw Failure.changed }
                return bytes
            }
            try requireUnchangedLayout(result, except: entry, in: original)
            return result
        }

        static func requireUnchangedLayout(_ result: RawDiskImageLayout, except entry: Int, in original: RawDiskImageLayout) throws {
            try requireUnchangedLayout(result, except: [entry], in: original)
        }

        static func requireUnchangedLayout(_ result: RawDiskImageLayout, except entries: Set<Int>, in original: RawDiskImageLayout) throws {
            guard result.byteCount == original.byteCount, result.scheme == original.scheme, result.logicalSectorBytes == original.logicalSectorBytes,
                  result.diskGUID == original.diskGUID, result.guidUsableBytes == original.guidUsableBytes,
                  result.partitions.filter({ !entries.contains($0.id) }) == original.partitions.filter({ !entries.contains($0.id) })
            else { throw Failure.invalidLayout }
        }

        fileprivate static func namingGUIDPartition(_ partition: Partition, label: String, in image: GUIDImageResize,
                                                     read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            guard let details = partition.guidEntry else { throw Failure.unsupported }
            let start = (partition.id - 1) * 128 + 56
            let changes = rewritingGUIDTable(in: image) { table in
                table.resetBytes(in: start..<(start + 72))
                for (index, unit) in label.utf16.enumerated() { table.writeLittle(unit, at: start + 2 * index) }
            }
            let mutation = DiskImageCopyLayout(range: 0..<image.byteCount, replacements: changes)
            let result = try checkingChange(mutation, to: partition.id, in: image.geometry, read: read)
            try requirePartitionName(label, for: partition, details: details, in: result)
            return mutation
        }

        fileprivate static func requirePartitionName(_ label: String, for partition: Partition, details: Partition.GUIDEntry,
                                                     in result: RawDiskImageLayout) throws {
            let expected = Partition(id: partition.id, kind: partition.kind, bytes: partition.bytes,
                guidEntry: .init(type: details.type, identity: details.identity, name: label), apfsHeader: partition.apfsHeader,
                fat16BootRecord: partition.fat16BootRecord, fat32BootRecord: partition.fat32BootRecord,
                exFATBootRecord: partition.exFATBootRecord, ntfsBootRecord: partition.ntfsBootRecord,
                hfsVolumeHeader: partition.hfsVolumeHeader, ext4Superblock: partition.ext4Superblock)
            guard let renamed = result.partitions.first(where: { $0.id == partition.id }), renamed == expected,
                  renamed.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true else { throw Failure.invalidLayout }
        }

        private static func editingGUIDEntry(in image: GUIDImageResize, entry: Int, type: [UInt8],
                                            at extent: Range<UInt64>, label: String, id: UUID) -> [DiskImageCopyLayout.Replacement] {
            let offset = (entry - 1) * 128
            let sector = UInt64(image.sector)
            let identifier = Swift.withUnsafeBytes(of: id.uuid) { Array($0) }
            let wireID = ([3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)).map { identifier[$0] }
            return rewritingGUIDTable(in: image) { table in
                table.replaceSubrange(offset..<(offset + 16), with: type)
                table.replaceSubrange((offset + 16)..<(offset + 32), with: wireID)
                table.writeLittle(extent.lowerBound / sector, at: offset + 32)
                table.writeLittle(extent.upperBound / sector - 1, at: offset + 40)
                table.resetBytes(in: (offset + 56)..<(offset + 128))
                for (index, unit) in label.utf16.enumerated() { table.writeLittle(unit, at: offset + 56 + 2 * index) }
            }
        }

        private static func rewritingGUIDTable(in image: GUIDImageResize, editing edit: (inout Data) -> Void) -> [DiskImageCopyLayout.Replacement] {
            let sector = UInt64(image.sector)
            let oldTable = Data(image.backup.dropLast(image.sector))
            var table = oldTable
            edit(&table)
            let oldLast = Data(image.backup.suffix(image.sector))
            var primary = image.primary, backup = oldLast
            let crc = table.crc
            primary.writeLittle(crc, at: 88)
            backup.writeLittle(crc, at: 88)
            primary.updateGUIDHeaderCRC()
            backup.updateGUIDHeaderCRC()
            return [
                .init(offset: sector, expecting: image.primary, bytes: primary),
                .init(offset: 2 * sector, expecting: oldTable, bytes: table),
                .init(offset: image.byteCount - UInt64(image.backup.count), expecting: oldTable, bytes: table),
                .init(offset: image.byteCount - sector, expecting: oldLast, bytes: backup),
            ]
        }

        static func resizingGUIDPartition(_ partition: Partition, to end: UInt64, in image: GUIDImageResize)
            -> [DiskImageCopyLayout.Replacement] {
            let offset = (partition.id - 1) * 128 + 40
            return rewritingGUIDTable(in: image) { table in
                table.writeLittle(end / UInt64(image.sector) - 1, at: offset)
            }
        }

        fileprivate static func relocatingGUIDPartition(_ partition: Partition, to extent: Range<UInt64>, in image: GUIDImageResize)
            -> [DiskImageCopyLayout.Replacement] {
            let entry = (partition.id - 1) * 128
            let sector = UInt64(image.sector)
            return rewritingGUIDTable(in: image) { table in
                table.writeLittle(extent.lowerBound / sector, at: entry + 32)
                table.writeLittle(extent.upperBound / sector - 1, at: entry + 40)
            }
        }

        fileprivate static func matches(_ partition: Partition, format: BlankDiskImageOptions.PartitionFormat, label: String) -> Bool {
            let capacity = partition.bytes.upperBound - partition.bytes.lowerBound
            switch format {
            case .exFAT:
                guard let volume = partition.exFATBootRecord else { return false }
                return volume.capacity == capacity && !volume.markedDirty && !volume.reportsMediaFailure
                    && volume.rootMetadata?.volumeLabel?.utf8.elementsEqual(label.utf8) == true
            case .fat16, .fat32:
                guard let volume = format == .fat16 ? partition.fat16BootRecord : partition.fat32BootRecord else { return false }
                return volume.capacity == capacity && volume.volumeLabel == label
            case .hfsPlus, .hfsX:
                guard let volume = partition.hfsVolumeHeader else { return false }
                return volume.capacity == capacity && !volume.reportsJournal
                    && volume.checkedCatalog?.volumeLabel == label && volume.checkedCatalog?.fileCount == 0
                    && (format == .hfsX ? volume.format == .hfsX && volume.catalogComparison == .caseSensitive
                        : volume.format == .hfsPlus)
            case .ext4:
                guard let volume = partition.ext4Superblock else { return false }
                return volume.capacity == capacity && volume.volumeLabel == label && volume.uuid != nil
                    && !volume.reportsJournal && !volume.reportsErrors && !volume.needsJournalRecovery && !volume.markedReadOnly
            case .apfs, .apfsCaseSensitive:
                return false
            }
        }

        static func appleMapType(_ spelling: String) -> Data {
            let name = Data(spelling.utf8)
            return name + Data(count: 32 - name.count)
        }

        static func appleMapRecord(_ entries: Data, at partition: Int) -> Data {
            let offset = (partition - 1) * 512
            return Data(entries[offset..<(offset + 512)])
        }

        static func hasPlainAppleMapData(_ record: Data, bytes: Range<UInt64>) -> Bool {
            let first = UInt64(record.big(8, as: UInt32.self))
            let count = UInt64(record.big(12, as: UInt32.self))
            return first * 512 == bytes.lowerBound && (first + count) * 512 == bytes.upperBound
                && record.big(80, as: UInt32.self) == 0 && record.big(84, as: UInt32.self) == count
                && record[92..<512].allSatisfy { $0 == 0 }
        }

        static func isPlainAppleMapFreeSpace(_ record: Data, bytes: Range<UInt64>) -> Bool {
            record[48..<80] == appleMapType("Apple_Free") && record.big(88, as: UInt32.self) == 0x31
                && hasPlainAppleMapData(record, bytes: bytes)
        }

        static func isPlainAppleMapHFS(_ partition: Partition, in entries: Data) -> Bool {
            let range = partition.bytes, length = range.upperBound - range.lowerBound
            guard partition.kind == .appleHFS, let hfs = partition.hfsVolumeHeader, hfs.capacity == length,
                  range.lowerBound.isMultiple(of: 4_096), length.isMultiple(of: 4_096),
                  length >= UInt64(minimumSizeMiB) << 20 else { return false }
            let record = appleMapRecord(entries, at: partition.id)
            return record[48..<80] == appleMapType(hfs.format == .hfsX ? "Apple_HFSX" : "Apple_HFS")
                && (record.big(88, as: UInt32.self) == 0x33 || record.big(88, as: UInt32.self) == 0x37)
                && hasPlainAppleMapData(record, bytes: range)
        }
    }

    enum MappedGUIDImage: Sendable, Equatable {
        case fixedVHDX(VHDXDiskImage.RawCopy)
        case qcow2(QCOW2DiskImage, fileBytes: UInt64)

        static func supports(_ row: FileEntry) -> Bool {
            switch row.url.pathExtension.lowercased() {
            case "vhdx": VHDXDiskImage.supportsRawCopy(row)
            case "qcow2": QCOW2Conversion.supports(row)
            default: false
            }
        }

        init(extension suffix: String, fileBytes: UInt64, check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws {
            switch suffix {
            case "vhdx":
                let image = try VHDXDiskImage.rawCopy(byteCount: fileBytes, reading: read)
                guard image.metadata.allocation == .fixed else { throw Failure.unsupported }
                self = .fixedVHDX(image)
            case "qcow2":
                let image = try QCOW2DiskImage(fileBytes: fileBytes, check: check, read: read)
                guard image.capacity <= 1 << 30 else { throw Failure.unsupported }
                self = .qcow2(image, fileBytes: fileBytes)
            default: throw Failure.unsupported
            }
        }

        var sourceBytes: UInt64 {
            switch self {
            case .fixedVHDX(let image): image.sourceBytes
            case .qcow2(_, let fileBytes): fileBytes
            }
        }

        var layout: DiskImageCopyLayout {
            switch self {
            case .fixedVHDX(let image): image.layout
            case .qcow2(let image, _): image.rawCopyLayout
            }
        }

        var capacity: UInt64 {
            switch self {
            case .fixedVHDX(let image): image.metadata.capacity
            case .qcow2(let image, _): image.capacity
            }
        }

        var logicalSectorBytes: UInt64 {
            switch self {
            case .fixedVHDX(let image): UInt64(image.metadata.logicalSectorBytes)
            case .qcow2: 512
            }
        }

        var formatName: String {
            switch self {
            case .fixedVHDX: "VHDX"
            case .qcow2: "QCOW2"
            }
        }

        var fileExtension: String { formatName.lowercased() }

        func checkedPartitionCopyLayout(read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let guest = layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                try guest.readProjection(at: offset, count: length, readingSource: read)
            }
            let sector = try readGuest(0, 512)
            guard sector.count == 512 else { throw Failure.changed }
            if stride(from: 446, through: 494, by: 16).contains(where: { sector[$0 + 4] == 0xee }) {
                return try checkedGUIDLayout(read: read)
            }
            guard logicalSectorBytes == 512,
                  case .primaryMBR(let checked, _) = try RawDiskImageLayout.checkedPartitionTable(byteCount: capacity, read: readGuest)
            else { throw Failure.unsupported }
            return checked
        }

        func checkedGUIDLayout(read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let guest = layout
            let checked = try RawDiskImageLayout.checkedGUIDImage(byteCount: capacity) { offset, length in
                try guest.readProjection(at: offset, count: length, readingSource: read)
            }
            guard UInt64(checked.sector) == logicalSectorBytes else { throw Failure.changed }
            return checked.geometry
        }
    }

    @_spi(ApplicationOwnership)
    public struct ImagePartitionNames: Sendable, CustomReflectable {
        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public let partitions: [Partition]
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawCopySourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public var isApplePartitionMap: Bool { table.layout.scheme == .applePartitionMap }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func currentName(for partitionID: Int) -> String? {
            guard let partition = partitions.first(where: { $0.id == partitionID }) else { return nil }
            if case .appleMap(_, _, let entries) = table {
                return DiskImageCopyLayout.appleMapPartitionName(in: PartitionAddition.appleMapRecord(entries, at: partitionID))
            }
            return partition.guidEntry?.name
        }

        public func accepts(_ name: String, for partitionID: Int) -> Bool {
            guard let partition = partitions.first(where: { $0.id == partitionID }) else { return false }
            if isApplePartitionMap {
                return DiskImageCopyLayout.appleMapPartitionNameField(name) != nil && currentName(for: partitionID) != name
            }
            guard (1...35).contains(name.utf16.count),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0)
                      || CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .format }),
                  partition.guidEntry?.name?.utf16.elementsEqual(name.utf16) != true else { return false }
            return true
        }

        public func prepareCopy(of row: FileEntry, partition id: Int, label: String, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard accepts(label, for: id), let partition = partitions.first(where: { $0.id == id }) else {
                throw FileOperationFailure.invalidRequest
            }
            if case .appleMap(let image, let descriptor, let entries) = table {
                guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped),
                      let field = DiskImageCopyLayout.appleMapPartitionNameField(label) else { throw FileOperationFailure.invalidRequest }
                let original = PartitionAddition.appleMapRecord(entries, at: id)
                var updated = original
                updated.replaceSubrange(16..<48, with: field)
                let patch = DiskImageCopyLayout.Replacement(offset: UInt64(id * 512), expecting: original, bytes: updated)
                let recordOffset = (id - 1) * 512
                var revised = entries
                revised.replaceSubrange(recordOffset..<(recordOffset + 512), with: updated)
                let expected = PartitionAddition.Table.appleMap(image, descriptor: descriptor, entries: revised)
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                    observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped,
                    mappedEdit: .name, checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedPartitionTable(byteCount: fixedVHD?.capacity ?? size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard result == expected else { throw FileOperationFailure.destinationChanged }
                    }) { _, _ in DiskImageCopyLayout(range: 0..<image.byteCount, replacements: [patch]) }
            }
            guard case .guid(let image) = table else { throw FileOperationFailure.invalidRequest }
            if let mapped {
                return try await prepareMappedCopy(mapped, image: image, of: row, partition: partition, label: label, named: name,
                    observing: selection, excluding: roots, using: operations)
            }
            if let readOnlyDMG {
                guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: nil, mapped: nil, readOnlyDMG: readOnlyDMG),
                      let details = partition.guidEntry else { throw FileOperationFailure.invalidRequest }
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                    observing: selection, excluding: roots, using: operations, readOnlyDMG: readOnlyDMG,
                    checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try PartitionAddition.requireUnchangedLayout(result.geometry, except: partition.id, in: image.geometry)
                        try PartitionAddition.requirePartitionName(label, for: partition, details: details, in: result.geometry)
                    }) { read, _ in
                        try PartitionAddition.namingGUIDPartition(partition, label: label, in: image, read: read)
                    }
            }
            guard RawDiskImageLayout.supportsGUIDPartitionNaming(row),
                  (row.url.pathExtension.lowercased() == "vhd") == isFixedVHD,
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? image.byteCount) else { throw FileOperationFailure.invalidRequest }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(image),
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD) { read, _ in
                    try PartitionAddition.namingGUIDPartition(partition, label: label, in: image, read: read)
                }
        }

        private func prepareMappedCopy(_ container: MappedGUIDImage, image: GUIDImageResize, of row: FileEntry, partition: Partition, label: String,
            named name: String, observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard MappedGUIDImage.supports(row), row.byteCount == Int64(container.sourceBytes),
                  let details = partition.guidEntry else { throw FileOperationFailure.invalidRequest }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try PartitionAddition.requireUnchangedLayout(result.geometry, except: partition.id, in: image.geometry)
                        try PartitionAddition.requirePartitionName(label, for: partition, details: details, in: result.geometry)
                    }) { fd, size, check in
                        func read(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        let checked = try MappedGUIDImage(extension: row.url.pathExtension.lowercased(),
                            fileBytes: UInt64(size), check: check, read: read)
                        guard checked == container else { throw FileOperationFailure.sourceChanged }
                        let mappedLayout = checked.layout
                        func guest(_ offset: UInt64, _ length: Int) throws -> Data {
                            try mappedLayout.readProjection(at: offset, count: length, readingSource: read)
                        }
                        let original = try RawDiskImageLayout.checkedGUIDImage(byteCount: image.byteCount, read: guest)
                        guard original == image else { throw FileOperationFailure.sourceChanged }
                        let renamed = try PartitionAddition.namingGUIDPartition(partition, label: label, in: original, read: guest)
                        return try mappedLayout.applyingMappedPartitionNameChange(renamed)
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDPartitionNaming(_ row: FileEntry) -> Bool {
        supportsGUIDRecovery(row) || (supports(row) && row.url.pathExtension.lowercased() == "vhd"
            && row.byteCount.map { ((Int64(1 << 20) + 512)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true)
    }

    @_spi(ApplicationOwnership)
    public static func canInspectPartitionNames(_ row: FileEntry) -> Bool {
        supportsGUIDPartitionNaming(row) || MappedGUIDImage.supports(row) || supportsReadOnlyDMGPartitionEdit(row)
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDPartitionNames(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ImagePartitionNames {
        let names = try await inspectPartitionNames(row, excluding: roots, retaining: access)
        guard !names.isApplePartitionMap else { throw Failure.unsupported }
        return names
    }

    @_spi(ApplicationOwnership)
    public static func inspectPartitionNames(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ImagePartitionNames {
        guard canInspectPartitionNames(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try Self.read(fd, offset: offset, length: length)
            }
            let table: PartitionAddition.Table, fixedVHD: DetachedFixedVHD?, mapped: MappedGUIDImage?
            let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
            if supportsReadOnlyDMGPartitionEdit(row) {
                (table, readOnlyDMG) = try checkedReadOnlyDMGPartitionTable(fileBytes: count, read: read)
                fixedVHD = nil; mapped = nil
            } else {
                (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count, extension: suffix, read: read)
                readOnlyDMG = nil
            }
            if case .appleMap(let image, _, let entries) = table {
                let partitions = image.partitions.filter {
                    PartitionAddition.isPlainAppleMapHFS($0, in: entries)
                        && DiskImageCopyLayout.appleMapPartitionName(in: PartitionAddition.appleMapRecord(entries, at: $0.id)) != nil
                }
                guard !partitions.isEmpty else { throw Failure.unsupported }
                return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil, partitions: partitions)
            }
            guard case .guid(let image) = table else { throw Failure.unsupported }
            let partitions = image.geometry.partitions.filter { part in
                guard image.backup.little((part.id - 1) * 128 + 48, as: UInt64.self) == 0 else { return false }
                let length = part.bytes.upperBound - part.bytes.lowerBound
                switch part.kind {
                case .apfs: return part.apfsHeader?.isRoleFreeDataContainer(covering: length) == true
                case .basicData:
                    return [part.fat16BootRecord?.capacity, part.fat32BootRecord?.capacity,
                            part.exFATBootRecord?.capacity, part.ntfsBootRecord?.capacity].contains(length)
                case .macOSExtended: return part.hfsVolumeHeader?.capacity == length
                case .linuxData: return part.ext4Superblock?.capacity == length
                default: return false
                }
            }
            guard !partitions.isEmpty else { throw Failure.unsupported }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG, partitions: partitions)
        }
    }

    @_spi(ApplicationOwnership)
    public struct PartitionMove: Sendable, CustomReflectable {
        private struct AppleMapMove: Sendable {
            let patch: DiskImageCopyLayout.Replacement
            let originalFreeID: Int
            let vacatedID: Int
            let remainder: Range<UInt64>?
        }

        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawCopySourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public var partitions: [Partition] {
            table.layout.partitions.filter { !destinations(for: $0.id).isEmpty }
        }

        public func destinations(for id: Int) -> [Range<UInt64>] {
            let layout = table.layout
            guard let source = layout.partitions.first(where: { $0.id == id }), let format = format(of: source) else { return [] }
            let gaps: [Range<UInt64>]
            switch table {
            case .guid: gaps = layout.guidUnallocatedRanges ?? []
            case .primaryMBR: gaps = layout.unallocatedRanges(in: 512..<layout.byteCount)
            case .appleMap(let image, _, let entries):
                let count = image.partitions.count
                let canSplit = entries.count == (count + 1) * 512 && entries.suffix(512).allSatisfy { $0 == 0 }
                guard image.partitions.allSatisfy({ [.partitionMap, .appleHFS, .freeSpace].contains($0.kind) }),
                      image.partitions.first?.bytes.lowerBound == 512, image.partitions.last?.bytes.upperBound == layout.byteCount,
                      zip(image.partitions, image.partitions.dropFirst()).allSatisfy({ $0.bytes.upperBound == $1.bytes.lowerBound })
                else { return [] }
                return image.partitions.compactMap { gap in
                    guard gap.kind == .freeSpace, gap.bytes.lowerBound.isMultiple(of: 1 << 20),
                          gap.bytes.count >= source.bytes.count, gap.bytes.count == source.bytes.count || canSplit,
                          PartitionAddition.isPlainAppleMapFreeSpace(PartitionAddition.appleMapRecord(entries, at: gap.id), bytes: gap.bytes)
                    else { return nil }
                    return gap.bytes.lowerBound..<(gap.bytes.lowerBound + UInt64(source.bytes.count))
                }
            }
            let alignment: UInt64 = 1 << 20
            let length = UInt64(source.bytes.count)
            return gaps.compactMap { gap in
                let start = (gap.lowerBound + alignment - 1) / alignment * alignment
                guard start <= gap.upperBound, length <= gap.upperBound - start else { return nil }
                let destination = start..<(start + length)
                if case .primaryMBR(_, let sector) = table,
                   (try? DiskImageCopyLayout.relocatePrimaryMBRPartition(source.bytes, to: destination, slot: id,
                       format: format, mediaBytes: layout.byteCount, in: sector)) == nil { return nil }
                return destination
            }
        }

        private func format(of partition: Partition) -> DiskImageCopyLayout.PartitionRelocation.Format? {
            let layout = table.layout, length = UInt64(partition.bytes.count)
            guard length >= 1 << 20 else { return nil }
            if case .guid(let image) = table, image.backup.little((partition.id - 1) * 128 + 48, as: UInt64.self) != 0 {
                return nil
            }
            switch partition.kind {
            case .apfs:
                return layout.apfsVerificationExtent(partitionID: partition.id) == partition.bytes ? .volume(.apfs) : nil
            case .macOSExtended:
                guard let hfs = partition.hfsVolumeHeader, hfs.capacity == length, !hfs.reportsJournal,
                      hfs.checkedCatalog != nil else { return nil }
                return .volume(.hfs)
            case .appleHFS:
                guard case .appleMap(_, _, let entries) = table, partition.bytes.lowerBound.isMultiple(of: 4_096),
                      length.isMultiple(of: 4_096), let hfs = partition.hfsVolumeHeader, hfs.capacity == length,
                      !hfs.reportsJournal, hfs.checkedCatalog != nil else { return nil }
                let record = PartitionAddition.appleMapRecord(entries, at: partition.id)
                guard record[48..<80] == PartitionAddition.appleMapType(hfs.format == .hfsX ? "Apple_HFSX" : "Apple_HFS"),
                      [0x33, 0x37].contains(record.big(88, as: UInt32.self)),
                      PartitionAddition.hasPlainAppleMapData(record, bytes: partition.bytes) else { return nil }
                return .volume(.hfs)
            case .linuxData:
                guard let ext4 = partition.ext4Superblock, ext4.capacity == length, ext4.uuid != nil,
                      !ext4.reportsJournal, !ext4.reportsErrors, !ext4.needsJournalRecovery, !ext4.markedReadOnly else { return nil }
                return .volume(.ext4)
            case .basicData, .fat16, .fat32:
                let picked = layout.relocatableFATFormat(of: partition)
                if picked == .fat16, partition.fat16BootRecord?.allocation?.badClusters != 0 { return nil }
                if picked == .fat32, partition.fat32BootRecord?.allocation?.badClusters != 0 { return nil }
                if let picked { return .volume(picked) }
                return layout.checkedNTFSPartition(of: partition) == nil ? nil : .ntfs
            default: return nil
            }
        }

        public func prepareCopy(of row: FileEntry, partition id: Int, to extent: Range<UInt64>, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            let layout = table.layout
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            guard RawDiskImageLayout.canInspectPartitionMove(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension, ["dmg", "udif"].contains(suffix) == (readOnlyDMG != nil),
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? layout.byteCount),
                  let sector = layout.logicalSectorBytes,
                  let partition = layout.partitions.first(where: { $0.id == id }), let format = format(of: partition),
                  destinations(for: id).contains(extent) else { throw FileOperationFailure.invalidRequest }
            let ntfs = try movedNTFS(for: partition, format: format, to: extent.lowerBound)
            let appleMap = try movedAppleMap(for: partition, to: extent)
            let expected = Partition(id: id, kind: partition.kind, bytes: extent, guidEntry: partition.guidEntry, apfsHeader: partition.apfsHeader,
                fat16BootRecord: partition.fat16BootRecord, fat32BootRecord: partition.fat32BootRecord,
                exFATBootRecord: partition.exFATBootRecord, ntfsBootRecord: ntfs?.record,
                hfsVolumeHeader: partition.hfsVolumeHeader, ext4Superblock: partition.ext4Superblock)
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let checked = try RawDiskImageLayout.checkedPartitionTable(byteCount: layout.byteCount, read: read).layout
                if let appleMap {
                    try PartitionAddition.requireUnchangedLayout(checked, except: [id, appleMap.originalFreeID, appleMap.vacatedID], in: layout)
                    guard checked.partitions.contains(where: { $0.id == appleMap.vacatedID && $0.kind == .freeSpace && $0.bytes == partition.bytes }),
                          appleMap.remainder.map({ tail in
                              checked.partitions.contains { $0.id == appleMap.originalFreeID && $0.kind == .freeSpace && $0.bytes == tail }
                          }) != false else { throw Failure.invalidLayout }
                } else {
                    try PartitionAddition.requireUnchangedLayout(checked, except: id, in: layout)
                }
                guard checked.partitions.first(where: { $0.id == id }) == expected else { throw Failure.invalidLayout }
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                checkingOutput: { descriptor, _, check in
                    try verify { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(descriptor, offset: offset, length: length)
                    }
                }) { read, _ in
                    let from = partition.bytes
                    let boot = switch format {
                    case .volume(let volume):
                        try RawDiskImageLayout.relocatedBootPatches(for: volume, volumeBytes: UInt64(from.count),
                            sector: UInt64(sector), from: from.lowerBound, to: extent.lowerBound) { offset, length in
                                try read(from.lowerBound + offset, length)
                            }
                    case .ntfs: ntfs?.patches ?? []
                    }
                    let map: [DiskImageCopyLayout.Replacement], mapType: DiskImageCopyLayout.PartitionRelocation.Table
                    switch table {
                    case .guid(let image):
                        map = PartitionAddition.relocatingGUIDPartition(partition, to: extent, in: image)
                        mapType = .guid
                    case .primaryMBR(_, let sectorBytes):
                        map = [try DiskImageCopyLayout.relocatePrimaryMBRPartition(from, to: extent, slot: id,
                            format: format, mediaBytes: layout.byteCount, in: sectorBytes)]
                        mapType = .primaryMBR(slot: id)
                    case .appleMap:
                        guard let appleMap else { throw FileOperationFailure.invalidRequest }
                        map = [appleMap.patch]
                        mapType = .appleMap(volume: id, free: appleMap.originalFreeID)
                    }
                    let mutation = DiskImageCopyLayout(range: 0..<layout.byteCount, replacements: (map + boot).sorted { $0.offset < $1.offset },
                        partitionSource: .relocatePartition(.init(original: from, destination: extent, sector: UInt64(sector),
                            format: format, table: mapType)))
                    try verify { try mutation.readProjection(at: $0, count: $1, readingSource: read) }
                    return mutation
                }
        }

        private func movedNTFS(for partition: Partition, format: DiskImageCopyLayout.PartitionRelocation.Format, to start: UInt64)
            throws -> (record: NTFSBootRecord, patches: [DiskImageCopyLayout.Replacement])? {
            guard format == .ntfs else { return nil }
            guard let previous = table.layout.checkedNTFSPartition(of: partition),
                  let destinationLBA = UInt32(exactly: start / 512) else { throw FileOperationFailure.invalidRequest }
            // A volume with an unset field stays unset. Rebase existing offsets only.
            let hidden = previous.hiddenSectors == 0 ? 0 : destinationLBA
            return (previous.rebased(to: hidden), previous.bootOffsetPatches(at: start, newValue: hidden))
        }

        private func movedAppleMap(for partition: Partition, to extent: Range<UInt64>) throws -> AppleMapMove? {
            guard case .appleMap(let layout, _, let entries) = table else { return nil }
            guard let free = layout.partitions.first(where: { $0.kind == .freeSpace && $0.bytes.lowerBound == extent.lowerBound })
            else { throw FileOperationFailure.invalidRequest }
            let count = layout.partitions.count
            let splits = extent.upperBound < free.bytes.upperBound
            let input = splits ? entries : Data(entries.prefix(count * 512))
            let patch = try DiskImageCopyLayout.relocateAppleMapPartition(partition.bytes, to: extent, volume: partition.id,
                free: free.id, mediaBytes: layout.byteCount, records: input)
            return .init(patch: patch, originalFreeID: free.id, vacatedID: splits ? count + 1 : free.id,
                remainder: splits ? extent.upperBound..<free.bytes.upperBound : nil)
        }
    }

    @_spi(ApplicationOwnership)
    public static func canInspectPartitionMove(_ row: FileEntry) -> Bool {
        canInspectPartitionNames(row)
    }

    @_spi(ApplicationOwnership)
    public static func inspectPartitionMove(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PartitionMove {
        guard canInspectPartitionMove(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { descriptor, count in
            func readBytes(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(descriptor, offset: offset, length: length)
            }
            let offer: PartitionMove
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (table, evidence) = try checkedReadOnlyDMGPartitionTable(fileBytes: count, read: readBytes)
                offer = .init(table: table, fixedVHD: nil, mapped: nil, readOnlyDMG: evidence)
            } else {
                let (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count, extension: suffix, read: readBytes)
                offer = .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil)
            }
            guard !offer.partitions.isEmpty else { throw Failure.unsupported }
            return offer
        }
    }

    @_spi(ApplicationOwnership)
    public struct EditablePartitions: Sendable, CustomReflectable {
        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        public var isFixedVHD: Bool { fixedVHD != nil }
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public let partitions: [Partition]
        public let unformattedPartitionIDs: Set<Int>
        public var formats: [BlankDiskImageOptions.PartitionFormat] {
            table.formats.filter { format in
                partitions.contains { format.canCreateEmptyPartition(at: $0.bytes, sectorSize: table.sectorSize) }
            }
        }
        public func formats(for partitionID: Int) -> [BlankDiskImageOptions.PartitionFormat] {
            guard let partition = partitions.first(where: { $0.id == partitionID }) else { return [] }
            return table.formats.filter { $0.canCreateEmptyPartition(at: partition.bytes, sectorSize: table.sectorSize) }
        }
        public var removable: [Partition] {
            if case .primaryMBR = table, table.layout.partitions.count < 2 { return [] }
            return partitions
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, partition id: Int, format: BlankDiskImageOptions.PartitionFormat,
            label: String, apfsAllocation: BlankDiskImageOptions.APFSAllocation = .init(), named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL],
            using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  let partition = partitions.first(where: { $0.id == id }), formats(for: id).contains(format),
                  let label = format.volumeName(label) else { throw FileOperationFailure.invalidRequest }
            return try await PartitionAddition.prepareVolumeCopy(of: row, named: name, in: table, entry: id, extent: partition.bytes,
                format: format, label: label, allocation: apfsAllocation, partitionID: partition.guidEntry?.identity ?? UUID(),
                edit: unformattedPartitionIDs.contains(id) ? .initialize : .replace,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                allowingBlankPrimaryMBR: !unformattedPartitionIDs.isEmpty)
        }

        public func prepareCopyRemoving(_ id: Int, from row: FileEntry, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  let partition = removable.first(where: { $0.id == id }) else { throw FileOperationFailure.invalidRequest }
            let requiringBlank = unformattedPartitionIDs.contains(id)
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                allowingBlankPrimaryMBR: !unformattedPartitionIDs.isEmpty) { read, _ in
                    try PartitionAddition.removingVolume(partition, in: table, requiringBlank: requiringBlank, read: read)
                }
        }
    }

    @_spi(ApplicationOwnership)
    public static func canInspectEditablePartitions(_ row: FileEntry) -> Bool {
        supportsPartitionAddition(row) || MappedGUIDImage.supports(row) || supportsReadOnlyDMGPartitionEdit(row)
    }

    @_spi(ApplicationOwnership)
    public static func inspectEditablePartitions(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil,
        includingUnformatted: Bool = false)
        async throws -> EditablePartitions {
        guard canInspectEditablePartitions(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func readBytes(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            let table: PartitionAddition.Table, fixedVHD: DetachedFixedVHD?, mapped: MappedGUIDImage?
            let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (checked, evidence) = try checkedReadOnlyDMGPartitionTable(fileBytes: count, read: readBytes)
                table = checked; readOnlyDMG = evidence
                fixedVHD = nil; mapped = nil
            } else {
                (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count, extension: suffix,
                    allowingBlankPrimaryMBR: includingUnformatted, read: readBytes)
                readOnlyDMG = nil
            }
            let mappedLayout = mapped?.layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: readBytes) }
                if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: readBytes) }
                return try readBytes(offset, length)
            }
            var partitions: [Partition] = []
            var unformatted: Set<Int> = []
            for part in table.layout.partitions {
                let range = part.bytes, length = range.upperBound - range.lowerBound
                if case .appleMap(_, _, let entries) = table {
                    if PartitionAddition.isPlainAppleMapHFS(part, in: entries) { partitions.append(part) }
                    continue
                }
                guard range.lowerBound >= 1 << 20, range.lowerBound.isMultiple(of: 1 << 20),
                      length >= UInt64(PartitionAddition.minimumSizeMiB) << 20 else { continue }
                switch table {
                case .guid(let image):
                    // Flags can encode a platform-specific role or protection.
                    guard image.backup.little((part.id - 1) * 128 + 48, as: UInt64.self) == 0 else { continue }
                case .primaryMBR(_, let sector):
                    guard sector[446 + (part.id - 1) * 16] == 0 else { continue }
                case .appleMap: continue
                }
                if part.kind == .apfs {
                    if part.apfsHeader?.isRoleFreeDataContainer(covering: length) == true { partitions.append(part) }
                    continue
                }
                guard [.basicData, .fat16, .fat32, .macOSExtended, .linuxData].contains(part.kind) else { continue }
                if part.fat16BootRecord != nil || part.fat32BootRecord != nil || part.exFATBootRecord != nil
                    || part.ntfsBootRecord != nil || part.hfsVolumeHeader != nil || part.ext4Superblock != nil {
                    // Existing whole-MiB routes keep their admission. Other lengths must
                    // match an unambiguous filesystem-reported capacity exactly.
                    if length.isMultiple(of: 1 << 20) || part.reportedDataCapacity == length { partitions.append(part) }
                    continue
                }
                let isPrimaryFAT: Bool = if case .primaryMBR = table { part.kind == .fat16 || part.kind == .fat32 } else { false }
                guard includingUnformatted, readOnlyDMG?.isCompressed != true,
                      part.kind == .basicData || part.kind == .linuxData || isPrimaryFAT,
                      table.formats.contains(where: { $0.canCreateEmptyPartition(at: range, sectorSize: table.sectorSize) }) else { continue }
                if case .guid = table, try !isZeroFilled(range, read: readGuest) { continue }
                partitions.append(part); unformatted.insert(part.id)
            }
            guard !partitions.isEmpty else { throw Failure.unsupported }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                partitions: partitions, unformattedPartitionIDs: unformatted)
        }
    }

    private static func isZeroFilled(_ extent: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> Bool {
        let zeroes = Data(count: 256 << 10)
        var offset = extent.lowerBound
        while offset < extent.upperBound {
            let count = Int(min(UInt64(zeroes.count), extent.upperBound - offset))
            guard try read(offset, count) == zeroes.prefix(count) else { return false }
            offset += UInt64(count)
        }
        return true
    }

    @_spi(ApplicationOwnership)
    public static func supportsPartitionAddition(_ row: FileEntry) -> Bool {
        let minimum = Int64(PartitionAddition.minimumSizeMiB) << 20
        if row.url.pathExtension.lowercased() == "vhd" {
            return supportsGUIDPartitionNaming(row) && (row.byteCount ?? 0) > minimum + Int64(FixedVHDFooter.size)
        }
        return supportsGUIDRecovery(row) && (row.byteCount ?? 0) > minimum
    }

    @_spi(ApplicationOwnership)
    public static func canInspectPartitionAddition(_ row: FileEntry) -> Bool {
        canInspectEditablePartitions(row)
    }

    static func supportsReadOnlyDMGPartitionEdit(_ row: FileEntry) -> Bool {
        ["dmg", "udif"].contains(row.url.pathExtension.lowercased()) && supportsReadOnlyDMGConversion(row)
    }

    private static func checkedReadOnlyDMGPartitionTable(fileBytes: UInt64, read: UDIFDiskImage.Read)
        throws -> (PartitionAddition.Table, PartitionAddition.CheckedReadOnlyDMG) {
        try withoutActuallyEscaping(read) { source in
            try checkedReadOnlyDMGSource(fileBytes: fileBytes, read: source) { capacity, guest in
                let image = try checkedGUIDImage(byteCount: capacity, read: guest)
                guard image.sector == 512 else { throw Failure.unsupported }
                return .guid(image)
            }
        }
    }

    private static func checkedReadOnlyDMGSource<Layout>(fileBytes: UInt64, read: @escaping UDIFDiskImage.Read,
        inspecting: (UInt64, UDIFDiskImage.Read) throws -> Layout) throws -> (Layout, PartitionAddition.CheckedReadOnlyDMG) {
        guard var wrapper = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true,
            checkingCompressedPayload: true, read: read)
        else { throw Failure.unsupportedImageEncoding }
        if wrapper.compressedEvidence != nil {
            let geometry = try inspecting(wrapper.byteCount) {
                try wrapper.readBytes(at: $0, length: $1, read: read)
            }
            let checked = try CheckedCompressedDMG(inspecting: &wrapper, fileBytes: fileBytes, read: read)
            return (geometry, .init(fileBytes: fileBytes, guestBytes: wrapper.byteCount, payload: .compressed(checked)))
        }
        guard let envelope = wrapper.contiguousEvidence, wrapper.byteCount < fileBytes else { throw Failure.unsupportedImageEncoding }
        let geometry = try inspecting(wrapper.byteCount, read)
        let payload = try contiguousImageIntegrity(guestBytes: wrapper.byteCount, expecting: envelope.checksum, read: read)
        return (geometry, .init(fileBytes: fileBytes, guestBytes: wrapper.byteCount, payload: .contiguous(envelope, payload)))
    }

    static func checkedReadOnlyDMGCapacity(fileBytes: UInt64, read: UDIFDiskImage.Read) throws
        -> (GUIDImageResize, PartitionAddition.CheckedReadOnlyDMG) {
        let (table, wrapper) = try checkedReadOnlyDMGPartitionTable(fileBytes: fileBytes, read: read)
        guard case .guid(let image) = table else { throw Failure.unsupported }
        return (image, wrapper)
    }

    @_spi(ApplicationOwnership)
    public static func inspectPartitionAddition(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PartitionAddition {
        guard canInspectPartitionAddition(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func readBytes(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            let table: PartitionAddition.Table, fixedVHD: DetachedFixedVHD?, mapped: MappedGUIDImage?
            let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (checked, evidence) = try checkedReadOnlyDMGPartitionTable(fileBytes: count, read: readBytes)
                table = checked; readOnlyDMG = evidence
                fixedVHD = nil; mapped = nil
            } else {
                (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count, extension: suffix, read: readBytes)
                readOnlyDMG = nil
            }
            let ranges: [Range<UInt64>]
            let entry: Int?
            switch table {
            case .guid(let image):
                ranges = image.geometry.guidUnallocatedRanges ?? []
                let entries = image.backup.prefix(16_384)
                entry = (0..<128).first(where: { index in
                    let offset = index * 128
                    return entries[offset..<(offset + 128)].allSatisfy { $0 == 0 }
                })
            case .primaryMBR(let image, let sector):
                ranges = image.unallocatedRanges(in: 512..<image.byteCount)
                entry = (0..<4).first(where: { index in
                    let offset = 446 + index * 16
                    return sector[offset..<(offset + 16)].allSatisfy { $0 == 0 }
                })
            case .appleMap(let image, _, let entries):
                let spaces: [PartitionAddition.Space] = image.partitions.compactMap { part in
                    let length = part.bytes.upperBound - part.bytes.lowerBound
                    let size = Int(length >> 20)
                    guard part.kind == .freeSpace, part.bytes.lowerBound.isMultiple(of: 4_096), length.isMultiple(of: 4_096),
                          size >= PartitionAddition.minimumSizeMiB,
                          PartitionAddition.isPlainAppleMapFreeSpace(PartitionAddition.appleMapRecord(entries, at: part.id), bytes: part.bytes)
                    else { return nil }
                    return .init(startByte: part.bytes.lowerBound, minimumSizeMiB: size, maximumSizeMiB: size,
                        exactByteCount: length, entry: part.id)
                }
                guard !spaces.isEmpty else { throw Failure.unsupported }
                return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil, spaces: spaces)
            }
            guard let entry else { throw Failure.unsupported }
            let alignment: UInt64 = 1 << 20
            let spaces: [PartitionAddition.Space] = ranges.compactMap { range in
                let start = (range.lowerBound + alignment - 1) / alignment * alignment
                guard start < range.upperBound else { return nil }
                let available = Int((range.upperBound - start) >> 20)
                guard available >= PartitionAddition.minimumSizeMiB else { return nil }
                return .init(startByte: start, minimumSizeMiB: PartitionAddition.minimumSizeMiB, maximumSizeMiB: available,
                    exactByteCount: nil, entry: entry + 1)
            }
            guard !spaces.isEmpty else { throw Failure.unsupported }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG, spaces: spaces)
        }
    }

    static func checkedPartitionEditTable(byteCount: UInt64, extension suffix: String, allowingBlankPrimaryMBR: Bool = false,
                                          read: (UInt64, Int) throws -> Data)
        throws -> (PartitionAddition.Table, DetachedFixedVHD?, MappedGUIDImage?) {
        switch suffix {
        case "vhd":
            let wrapper = try DetachedFixedVHD(fileBytes: byteCount, read: read)
            let table = try checkedPartitionTable(byteCount: wrapper.capacity, allowingBlankPrimaryMBR: allowingBlankPrimaryMBR) { offset, length in
                try wrapper.readGuest(at: offset, count: length, using: read)
            }
            guard table.sectorSize == .bytes512 else { throw Failure.unsupported }
            return (table, wrapper, nil)
        case "vhdx", "qcow2":
            let mapped = try MappedGUIDImage(extension: suffix, fileBytes: byteCount, check: { try Task.checkCancellation() }, read: read)
            let projected = mapped.layout
            let table = try checkedPartitionTable(byteCount: mapped.capacity, allowingBlankPrimaryMBR: allowingBlankPrimaryMBR) { offset, length in
                try projected.readProjection(at: offset, count: length, readingSource: read)
            }
            guard let logicalSectorBytes = table.layout.logicalSectorBytes,
                  mapped.logicalSectorBytes == UInt64(exactly: logicalSectorBytes)
            else { throw Failure.unsupported }
            return (table, nil, mapped)
        default:
            return (try checkedPartitionTable(byteCount: byteCount, allowingBlankPrimaryMBR: allowingBlankPrimaryMBR, read: read), nil, nil)
        }
    }

    static func checkedPartitionTable(byteCount: UInt64, allowingBlankPrimaryMBR: Bool = false, read: (UInt64, Int) throws -> Data) throws
        -> PartitionAddition.Table {
        guard (4_096...(1 << 30)).contains(byteCount) else { throw Failure.unsupported }
        let sector = try read(0, 512)
        guard sector.count == 512 else { throw Failure.changed }
        if stride(from: 446, through: 494, by: 16).contains(where: { sector[$0 + 4] == 0xee }) {
            let image = try checkedGUIDImage(byteCount: byteCount, read: read)
            guard [512, 4_096].contains(image.sector), image.primary.little(80, as: UInt32.self) == 128,
                  image.primary.little(84, as: UInt32.self) == 128 else { throw Failure.unsupported }
            return .guid(image)
        }
        let image = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        if image.imageFormat == .raw, image.scheme == .applePartitionMap {
            guard image.logicalSectorBytes == 512, sector[8..<512].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            let declared = image.partitions.count
            let hasSpare = declared < 128 && image.partitions.contains { $0.kind == .partitionMap && $0.bytes.count >= (declared + 1) * 512 }
            let count = (declared + (hasSpare ? 1 : 0)) * 512
            let entries = try read(512, count)
            guard entries.count == count else { throw Failure.changed }
            return .appleMap(image, descriptor: sector, entries: entries)
        }
        guard image.imageFormat == .raw, image.scheme == .masterBootRecord, image.logicalSectorBytes == 512,
              !image.hasUnverifiedExtendedPartition else { throw Failure.unsupported }
        // Exclude container or damaged GPT evidence even when the legacy
        // table alone looks usable. A partition entry must cover its volume.
        let last = try read(byteCount - 512, 8)
        guard !last.starts(with: "conectix".utf8), !last.starts(with: "EFI PART".utf8) else { throw Failure.unsupported }
        for width: UInt64 in [1_024, 2_048, 4_096] where byteCount.isMultiple(of: width) {
            guard try !read(byteCount - width, 8).starts(with: "EFI PART".utf8) else { throw Failure.unsupported }
        }
        for index in 0..<4 {
            let offset = 446 + index * 16, type = sector[offset + 4]
            if type == 0 {
                guard sector[offset..<(offset + 16)].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
                continue
            }
            guard let part = image.partitions.first(where: { $0.id == index + 1 }) else { throw Failure.unsupported }
            let capacity: UInt64? = switch type {
            case 0x04, 0x06, 0x0e: part.fat16BootRecord?.capacity
            case 0x0b, 0x0c: part.fat32BootRecord?.capacity
            case 0x07: part.exFATBootRecord?.capacity ?? part.ntfsBootRecord?.capacity
            case 0x83: part.ext4Superblock?.capacity
            case 0xaf: part.hfsVolumeHeader?.capacity
            default: nil
            }
            let length = UInt64(part.bytes.count)
            if capacity != length {
                // Format and removal can admit an allocated primary slot
                // without a boot record only after checking its entire extent.
                guard allowingBlankPrimaryMBR, capacity == nil, sector[offset] == 0,
                      [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83].contains(type),
                      part.bytes.lowerBound >= 1 << 20, part.bytes.lowerBound.isMultiple(of: 1 << 20),
                      length >= UInt64(PartitionAddition.minimumSizeMiB) << 20,
                      try isZeroFilled(part.bytes, read: read) else { throw Failure.unsupported }
            }
        }
        return .primaryMBR(image, sector: sector)
    }

    public static func inspect(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> Self {
        guard supports(entry) else { throw Failure.unavailable }
        let suffix = entry.url.pathExtension.lowercased()
        return try await inspectImageFile(entry, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try Self.read(fd, offset: offset, length: length)
            }
            if suffix == "qcow2" { return try readQCOW2(fileBytes: count, check: { try Task.checkCancellation() }, read: read) }
            return try readImage(byteCount: count, checkingOpticalVolume: opticalSuffixes.contains(suffix),
                checkingFixedVHD: suffix == "vhd", read: read)
        }
    }

    static func readQCOW2(fileBytes: UInt64, check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws -> Self {
        let map = try QCOW2DiskImage(fileBytes: fileBytes, check: check, read: read)
        do {
            let guest = try readImageLayout(byteCount: map.capacity, checkingOpticalVolume: true) { offset, length in
                try map.readGuest(at: offset, count: length, from: read)
            }
            return guest.wrapped(as: .qcow2)
        } catch Failure.unsupported {
            return .init(byteCount: map.capacity, imageFormat: .qcow2, scheme: .unrecognized, logicalSectorBytes: nil, partitions: [])
        }
    }

    @_spi(ApplicationOwnership)
    public var canVerifyAPFSImage: Bool { apfsVerificationExtent(partitionID: nil) != nil }

    @_spi(ApplicationOwnership)
    public func canVerifyAPFSPartition(_ id: Int) -> Bool { apfsVerificationExtent(partitionID: id) != nil }

    private func apfsVerificationExtent(partitionID: Int?) -> Range<UInt64>? {
        guard imageFormat != .udif || udifVerification != nil, !hasUnverifiedEmbeddedMap, opticalVolume == nil,
              (64 << 20...1 << 30).contains(byteCount) else { return nil }
        let partition: Partition
        if let partitionID {
            guard scheme == .guid, let usable = guidUsableBytes, let selected = partitions.first(where: { $0.id == partitionID }),
                  selected.kind == .apfs, selected.guidEntry != nil,
                  usable.lowerBound <= selected.bytes.lowerBound, selected.bytes.upperBound <= usable.upperBound else { return nil }
            partition = selected
        } else {
            guard scheme == .volumeOnly, partitions.count == 1, let standalone = partitions.first,
                  standalone.bytes == 0..<byteCount else { return nil }
            partition = standalone
        }
        let length = partition.bytes.upperBound - partition.bytes.lowerBound
        guard (64 << 20...1 << 30).contains(length), partition.bytes.lowerBound.isMultiple(of: 4_096),
              length.isMultiple(of: 4_096), let header = partition.apfsHeader,
              header.isRoleFreeDataContainer(covering: length), let volumes = header.volumes,
              volumes.allSatisfy({ $0.encryptionFlags == .unencrypted }) else { return nil }
        return partition.bytes
    }

    /// The tool receives a zero-based read-only container descriptor.
    @_spi(ApplicationOwnership)
    public func verifyAPFSImage(_ row: FileEntry, partitionID: Int? = nil, scratchDirectory: URL? = nil,
        observingVHDX vhdx: VHDXDiskImage? = nil, excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> Bool {
        let suffix = row.url.pathExtension.lowercased()
        let needsScratch = partitionID != nil || imageFormat != .raw || vhdx != nil
        guard let extent = apfsVerificationExtent(partitionID: partitionID),
              (suffix == "vhdx") == (vhdx != nil), vhdx == nil || vhdx?.allocation == .fixed,
              !needsScratch || scratchDirectory != nil else { throw Failure.unavailable }
        return try await Self.inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try Self.read(fd, offset: offset, length: length)
            }
            func observe() throws -> (Self, MappedGUIDImage?) {
                if suffix == "qcow2" || suffix == "vhdx" {
                    let mapped = try MappedGUIDImage(extension: suffix, fileBytes: count, check: { try Task.checkCancellation() }, read: read)
                    if case .fixedVHDX(let source) = mapped, source.metadata != vhdx { throw Failure.changed }
                    let projection = mapped.layout
                    let guest = try Self.readImageLayout(byteCount: mapped.capacity, checkingOpticalVolume: true) {
                        try projection.readProjection(at: $0, count: $1, readingSource: read)
                    }
                    guard guest.byteCount == mapped.capacity,
                          guest.logicalSectorBytes.map({ UInt64($0) == mapped.logicalSectorBytes }) != false else { throw Failure.changed }
                    return (suffix == "qcow2" ? guest.wrapped(as: .qcow2) : guest, mapped)
                }
                return (try Self.readImage(byteCount: count, checkingOpticalVolume: true,
                    checkingFixedVHD: suffix == "vhd", read: read), nil)
            }
            let (initial, mapping) = try observe()
            guard initial == self else { throw Failure.changed }
            let passed: Bool
            if imageFormat == .udif, let scratchDirectory {
                passed = try verifyUDIFAPFS(inputBytes: count, extent: extent, in: scratchDirectory, excluding: roots, read: read)
            } else if needsScratch, let scratchDirectory {
                passed = try APFSImageVolume.verifyReadOnlyPartition(fd, extent: extent, scratchDirectory: scratchDirectory,
                    excluding: roots, projecting: mapping?.layout) { try Task.checkCancellation() }
            } else {
                passed = try APFSImageVolume.verifyReadOnly(fd) { try Task.checkCancellation() }
            }
            let (final, checked) = try observe()
            guard final == initial, checked == mapping else { throw Failure.changed }
            return passed
        }
    }

    private func verifyUDIFAPFS(inputBytes: UInt64, extent: Range<UInt64>, in scratch: URL,
                                excluding roots: [URL], read: UDIFDiskImage.Read) throws -> Bool {
        guard let evidence = udifVerification,
              var image = try UDIFDiskImage.open(fileBytes: inputBytes, checkingContiguousPayload: true,
                checkingCompressedPayload: true, read: read),
              image.byteCount == byteCount, UDIFVerification(image) == evidence else { throw Failure.changed }
        return try Self.verifyUDIFAPFS(&image, extent: extent, in: scratch, excluding: roots, check: { try Task.checkCancellation() }, read: read)
    }

    private static func verifyUDIFAPFS(_ image: inout UDIFDiskImage, extent: Range<UInt64>, in scratch: URL,
        excluding roots: [URL], expecting payload: PartitionAddition.CheckedReadOnlyDMG.Payload? = nil,
        check: @Sendable () throws -> Void, read: UDIFDiskImage.Read) throws -> Bool {
        let byteCount = image.byteCount
        guard extent.upperBound <= byteCount, extent.lowerBound.isMultiple(of: 4_096),
              let evidence = UDIFVerification(image) else { throw Failure.invalidLayout }
        let expectedHash = switch payload {
        case .contiguous(_, let checked): checked.sha256
        case .compressed(let checked): checked.payload.sha256
        case nil: nil as Data?
        }
        return try APFSImageVolume.verifyReadOnlyStream(byteCount: extent.upperBound - extent.lowerBound,
            scratchDirectory: scratch, excluding: roots, check: check) { consume in
            var offset: UInt64 = 0
            var hash = expectedHash.map { _ in SHA256() }
            func verifiedChunk(_ data: Data) throws {
                try check()
                let end = offset + UInt64(data.count)
                guard end <= byteCount else { throw Failure.invalidLayout }
                hash?.update(data: data)
                let lower = max(offset, extent.lowerBound), upper = min(end, extent.upperBound)
                if lower == offset, upper == end { try consume(data) }
                else if lower < upper {
                    try consume(data.subdata(in: Int(lower - offset)..<Int(upper - offset)))
                }
                offset = end
            }
            switch evidence {
            case .contiguous(let contiguous):
                var checksum: UInt32 = 0
                while offset < byteCount {
                    let count = Int(min(64 << 10, byteCount - offset))
                    let bytes = try read(offset, count)
                    guard bytes.count == count else { throw Failure.changed }
                    checksum = UDIFImageFooter.checksum(bytes, updating: checksum)
                    try verifiedChunk(bytes)
                }
                guard checksum == contiguous.checksum else { throw Failure.invalidLayout }
            case .compressed:
                let verified = try image.streamCompressedPayload(read: read, check: check, consume: verifiedChunk)
                if case .compressed(let checked) = payload {
                    guard verified.packedSHA256 == checked.packedSHA256, verified.guestCRC32 == checked.payload.crc32 else {
                        throw Failure.changed
                    }
                }
            }
            guard offset == byteCount else { throw Failure.invalidLayout }
            if let hash, let expectedHash, Data(hash.finalize()) != expectedHash { throw Failure.changed }
        }
    }

    static func inspectImageFile<Value: Sendable>(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)?,
        reading: @escaping @Sendable (Int32, UInt64) throws -> Value) async throws -> Value {
        guard supports(entry) || VHDXDiskImage.supports(entry),
              let count = entry.byteCount, !KnownCloudLocation.contains(entry.url, including: roots) else {
            throw Failure.unavailable
        }
        let worker = Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(access) {} }
            try Task.checkCancellation()
            return try DatalessFilePolicy.withoutMaterialization(unavailable: Failure.unavailable) {
                let url = entry.url, name = url.lastPathComponent
                let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                guard parent.isOnLocalVolume else { throw Failure.unavailable }
                let observed = try EntrySnapshot(parent: parent.fd, name: name)
                let policy = OrdinaryCloudAccess(chosenCloudRoots: roots)
                try policy.requireItem(in: parent, name: name, matching: observed)
                let result = try LocalTextComparisonRead.withRegularFile(at: url, within: parent, expecting: observed,
                    matching: entry, checkCancellation: { try Task.checkCancellation() }) { fd in
                        try reading(fd, UInt64(count))
                    }
                try policy.requireItem(in: parent, name: name, matching: observed)
                return result
            }
        }
        do {
            return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } catch TextComparisonReadFailure.changed { throw Failure.changed }
        catch FileOperationFailure.sourceChanged { throw Failure.changed }
    }

    static func readImage(byteCount: UInt64, checkingOpticalVolume: Bool = false, checkingFixedVHD: Bool = false,
                          read: (UInt64, Int) throws -> Data) throws -> Self {
        if checkingFixedVHD {
            guard byteCount >= UInt64(2 * FixedVHDFooter.size), byteCount % 512 == 0 else { throw Failure.unsupportedImageEncoding }
            let data = try read(byteCount - UInt64(FixedVHDFooter.size), FixedVHDFooter.size)
            let footer: FixedVHDFooter
            do { footer = try FixedVHDFooter(checking: data, fileBytes: byteCount) }
            catch FixedVHDFooter.Failure.unsupported { throw Failure.unsupportedImageEncoding }
            catch FixedVHDFooter.Failure.invalid { throw Failure.invalidLayout }
            do {
                let layout = try readImageLayout(byteCount: footer.capacity, checkingOpticalVolume: false) { offset, length in
                    guard length >= 0, offset <= footer.capacity, UInt64(length) <= footer.capacity - offset else {
                        throw Failure.invalidLayout
                    }
                    return try read(offset, length)
                }
                guard layout.logicalSectorBytes == 512
                    || (layout.scheme == .volumeOnly && layout.logicalSectorBytes == nil)
                else { throw Failure.invalidLayout }
                return layout.wrapped(as: .fixedVHD, fixedVHDIdentifier: footer.identity)
            } catch Failure.unsupported {
                return .init(byteCount: footer.capacity, imageFormat: .fixedVHD, scheme: .unrecognized,
                             logicalSectorBytes: 512, partitions: [], fixedVHDIdentifier: footer.identity)
            }
        }
        guard var wrapped = try UDIFDiskImage.open(fileBytes: byteCount, checkingContiguousPayload: true,
            checkingCompressedPayload: true, read: read) else {
            return try readImageLayout(byteCount: byteCount, checkingOpticalVolume: checkingOpticalVolume, read: read)
        }
        let layout = try readImageLayout(byteCount: wrapped.byteCount, checkingOpticalVolume: checkingOpticalVolume) { offset, length in
            if wrapped.contiguousEvidence != nil {
                guard length >= 0, offset <= wrapped.byteCount, UInt64(length) <= wrapped.byteCount - offset
                else { throw Failure.invalidLayout }
                return try read(offset, length)
            }
            return try wrapped.readBytes(at: offset, length: length, read: read)
        }
        return layout.wrapped(as: .udif, verification: UDIFVerification(wrapped))
    }

    private func wrapped(as format: ImageFormat, fixedVHDIdentifier: UUID? = nil, verification: UDIFVerification? = nil) -> Self {
        .init(byteCount: byteCount, imageFormat: format, scheme: scheme, logicalSectorBytes: logicalSectorBytes, partitions: partitions,
              diskGUID: diskGUID, guidUsableBytes: guidUsableBytes, fixedVHDIdentifier: fixedVHDIdentifier, opticalVolume: opticalVolume,
              hasUnverifiedEmbeddedMap: hasUnverifiedEmbeddedMap, hasUnverifiedExtendedPartition: hasUnverifiedExtendedPartition,
              udifVerification: verification)
    }

    private static func readImageLayout(byteCount: UInt64, checkingOpticalVolume: Bool,
                                        read: (UInt64, Int) throws -> Data) throws -> Self {
        guard checkingOpticalVolume, let optical = try iso9660Volume(byteCount: byteCount, read: read) else {
            return try readLayout(byteCount: byteCount, read: read)
        }
        let map: Self?
        let unverified: Bool
        do {
            let observed = try readLayout(byteCount: byteCount, read: read)
            map = observed.scheme == .volumeOnly ? nil : observed
            unverified = false
        } catch Failure.unsupported {
            map = nil
            unverified = false
        } catch Failure.invalidLayout, Failure.guidCheck(_) {
            map = nil
            unverified = true
        }
        return .init(byteCount: byteCount, imageFormat: .raw, scheme: map?.scheme ?? .opticalDisc,
                     logicalSectorBytes: map?.logicalSectorBytes, partitions: map?.partitions ?? [], diskGUID: map?.diskGUID,
                     guidUsableBytes: map?.guidUsableBytes, opticalVolume: optical,
                     hasUnverifiedEmbeddedMap: unverified, hasUnverifiedExtendedPartition: map?.hasUnverifiedExtendedPartition == true)
    }

    /// ECMA-119 volume descriptor set. Observe the primary volume and check
    /// its referenced extents without reading the directory or path table.
    static func iso9660Volume(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> ISO9660Volume? {
        let sector: UInt64 = 2_048, first: UInt64 = 16
        let completeSectors = byteCount / sector
        guard completeSectors > first else { return nil }
        var primary: Data?
        for index in first..<min(completeSectors, first + 64) {
            try Task.checkCancellation()
            let bytes = try read(index * sector, Int(sector))
            guard bytes.count == Int(sector) else { throw Failure.changed }
            guard bytes[1..<6].elementsEqual("CD001".utf8) else {
                if index == first { return nil }
                throw Failure.invalidLayout
            }
            let type = bytes[0], version = bytes[6]
            guard version == 1 || type == 2 && version == 2 else { throw Failure.invalidLayout }
            switch type {
            case 0, 2, 3: continue
            case 1:
                guard primary == nil || primary == bytes else { throw Failure.invalidLayout }
                primary = bytes
            case 255:
                guard bytes[7...].allSatisfy({ $0 == 0 }), let primary else { throw Failure.invalidLayout }
                return try checkedISO9660Primary(primary, descriptorEnd: (index + 1) * sector, byteCount: byteCount)
            default: throw Failure.invalidLayout
            }
        }
        throw Failure.invalidLayout
    }

    private static func checkedISO9660Primary(_ bytes: Data, descriptorEnd: UInt64, byteCount: UInt64) throws -> ISO9660Volume {
        func both16(_ offset: Int) -> UInt16? {
            let value = bytes.little(offset, as: UInt16.self)
            return value == bytes.big(offset + 2, as: UInt16.self) ? value : nil
        }
        func both32(_ offset: Int) -> UInt32? {
            let value = bytes.little(offset, as: UInt32.self)
            return value == bytes.big(offset + 4, as: UInt32.self) ? value : nil
        }
        guard bytes[7] == 0, let blocks = both32(80), let block = both16(128), [512, 1_024, 2_048].contains(block),
              let setSize = both16(120), let number = both16(124), number > 0, setSize >= number, bytes[881] == 1,
              let tableBytes = both32(132), tableBytes >= 10, let rootBlock = both32(158), let rootBytes = both32(166),
              rootBytes > 0, rootBytes % UInt32(block) == 0,
              bytes[156] == 34, bytes[181] & 2 != 0, bytes[182] == 0, bytes[183] == 0,
              both16(184) == number, bytes[188] == 1, bytes[189] == 0 else { throw Failure.invalidLayout }
        let blockBytes = UInt64(block), capacity = UInt64(blocks) * blockBytes
        guard capacity >= descriptorEnd, capacity <= byteCount else { throw Failure.invalidLayout }

        func extent(_ first: UInt32, _ length: UInt64) throws -> Range<UInt64> {
            let lower = UInt64(first) * blockBytes
            let allocated = (length + blockBytes - 1) / blockBytes * blockBytes
            guard lower >= descriptorEnd, lower <= capacity, allocated <= capacity - lower else { throw Failure.invalidLayout }
            return lower..<(lower + allocated)
        }
        let littleTable = bytes.little(140, as: UInt32.self), bigTable = bytes.big(148, as: UInt32.self)
        var extents = try [extent(littleTable, UInt64(tableBytes)), extent(bigTable, UInt64(tableBytes)),
                           extent(rootBlock, UInt64(rootBytes) + UInt64(bytes[157]) * blockBytes)]
        for copy in [bytes.little(144, as: UInt32.self), bytes.big(152, as: UInt32.self)] where copy != 0 {
            try extents.append(extent(copy, UInt64(tableBytes)))
        }
        extents.sort { $0.lowerBound < $1.lowerBound }
        guard zip(extents, extents.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else { throw Failure.invalidLayout }
        let label = bytes[40..<72]
        let name = label.allSatisfy({ (32...126).contains($0) })
            ? String(decoding: label, as: UTF8.self).trimmingCharacters(in: .whitespaces) : ""
        return .init(name: name.isEmpty ? nil : name, blockBytes: Int(block), capacity: capacity, number: Int(number), volumeSetSize: Int(setSize))
    }

    private struct Header {
        let first: UInt64, last: UInt64, table: UInt64
        let diskID: UUID
        let count: Int, entrySize: Int, tableCRC: UInt32
        var tableBytes: Int { count * entrySize }

        init(_ bytes: Data, at lba: UInt64, pointingTo other: UInt64) throws {
            guard bytes.starts(with: "EFI PART".utf8), bytes.little(8, as: UInt32.self) == 0x00010000,
                  bytes.little(20, as: UInt32.self) == 0,
                  bytes.little(24, as: UInt64.self) == lba, bytes.little(32, as: UInt64.self) == other else {
                throw Failure.invalidLayout
            }
            let length = Int(bytes.little(12, as: UInt32.self))
            guard (92...bytes.count).contains(length) else { throw Failure.invalidLayout }
            var checked = Data(bytes.prefix(length))
            checked.replaceSubrange(16..<20, with: [0, 0, 0, 0])
            guard checked.crc == bytes.little(16, as: UInt32.self) else { throw Failure.invalidLayout }
            first = bytes.little(40, as: UInt64.self)
            last = bytes.little(48, as: UInt64.self)
            guard let diskID = bytes.guid(at: 56) else { throw Failure.invalidLayout }
            self.diskID = diskID
            table = bytes.little(72, as: UInt64.self)
            count = Int(bytes.little(80, as: UInt32.self))
            entrySize = Int(bytes.little(84, as: UInt32.self))
            tableCRC = bytes.little(88, as: UInt32.self)
            guard count > 0 else { throw Failure.invalidLayout }
            guard count <= 128, entrySize == 128 else { throw Failure.unsupported }
        }
    }

    static func readLayout(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> Self {
        func bytes(at offset: UInt64, length: Int) throws -> Data {
            guard offset <= byteCount, UInt64(length) <= byteCount - offset else { throw Failure.invalidLayout }
            let result = try read(offset, length)
            guard result.count == length else { throw Failure.changed }
            return result
        }
        guard byteCount >= 4_096 else { throw Failure.unsupported }
        let sectorSizes = [512, 1_024, 2_048, 4_096].filter { byteCount >= UInt64($0 * 6) && byteCount % UInt64($0) == 0 }
        let possibleSectorSizes = try sectorSizes.filter { size in
            return try bytes(at: UInt64(size), length: 8).starts(with: "EFI PART".utf8)
        }
        let mbr = try bytes(at: 0, length: 512)
        if mbr.big(0, as: UInt16.self) == 0x4552 {
            guard possibleSectorSizes.isEmpty else { throw Failure.invalidLayout }
            return try readAppleMap(mbr, byteCount: byteCount, read: bytes)
        }
        guard let size = possibleSectorSizes.first else {
            let hasBackupMarker = try sectorSizes.contains { size in
                let sector = UInt64(size)
                guard hasProtectiveMBR(mbr, lastLBA: byteCount / sector - 1) else { return false }
                return try bytes(at: byteCount - sector, length: 8).starts(with: "EFI PART".utf8)
            }
            if hasBackupMarker { throw Failure.guidCheck(.primary) }
            let fatSignature = mbr[3..<11].elementsEqual("EXFAT   ".utf8)
                || mbr[82..<90].elementsEqual("FAT32   ".utf8) || mbr[54..<62].elementsEqual("FAT16   ".utf8)
            let apfsSignature = mbr[32..<36].elementsEqual("NXSB".utf8)
            let ntfsSignature = mbr[3..<11].elementsEqual("NTFS    ".utf8)
            let range = 0..<byteCount
            if let hfs = try hfsVolumeHeader(in: range, read: bytes), hfs.capacity == byteCount {
                try requireNoPartitionEntries(in: mbr)
                guard !fatSignature, !apfsSignature, !ntfsSignature,
                      try ext4Superblock(in: range, read: bytes) == nil else { throw Failure.invalidLayout }
                let volume = Partition(id: 1, kind: .macOSExtended, bytes: range, guidEntry: nil, apfsHeader: nil,
                    fat16BootRecord: nil, fat32BootRecord: nil, exFATBootRecord: nil, ntfsBootRecord: nil,
                    hfsVolumeHeader: hfs, ext4Superblock: nil)
                return .init(byteCount: byteCount, imageFormat: .raw, scheme: .volumeOnly,
                             logicalSectorBytes: nil, partitions: [volume])
            }
            if fatSignature {
                return try readVolumeOnly(mbr, byteCount: byteCount, sectorSizes: sectorSizes, read: bytes)
            }
            if apfsSignature {
                if mbr[510] == 0x55 && mbr[511] == 0xaa { try requireNoPartitionEntries(in: mbr) }
                var checkpointBytes = 2 << 20
                guard let apfs = try apfsHeader(in: range, remaining: &checkpointBytes, read: bytes), apfs.capacity == byteCount
                else { throw Failure.invalidLayout }
                let volume = Partition(id: 1, kind: .apfs, bytes: range, guidEntry: nil, apfsHeader: apfs, fat16BootRecord: nil, fat32BootRecord: nil,
                    exFATBootRecord: nil, ntfsBootRecord: nil, hfsVolumeHeader: nil, ext4Superblock: nil)
                return .init(byteCount: byteCount, imageFormat: .raw, scheme: .volumeOnly,
                             logicalSectorBytes: nil, partitions: [volume])
            }
            if ntfsSignature {
                try requireNoPartitionEntries(in: mbr)
                let size = Int(mbr.little(11, as: UInt16.self))
                guard sectorSizes.contains(size), let ntfs = try ntfsBootRecord(in: range, sector: UInt64(size), read: bytes),
                      ntfs.capacity == byteCount else { throw Failure.invalidLayout }
                let volume = Partition(id: 1, kind: .ntfs, bytes: range, guidEntry: nil, apfsHeader: nil, fat16BootRecord: nil, fat32BootRecord: nil,
                    exFATBootRecord: nil, ntfsBootRecord: ntfs, hfsVolumeHeader: nil, ext4Superblock: nil)
                return .init(byteCount: byteCount, imageFormat: .raw, scheme: .volumeOnly,
                             logicalSectorBytes: size, partitions: [volume])
            }
            if let ext4 = try ext4Superblock(in: range, read: bytes), ext4.capacity == byteCount {
                try requireNoPartitionEntries(in: mbr)
                let volume = Partition(id: 1, kind: .ext4, bytes: range, guidEntry: nil, apfsHeader: nil, fat16BootRecord: nil, fat32BootRecord: nil,
                    exFATBootRecord: nil, ntfsBootRecord: nil, hfsVolumeHeader: nil, ext4Superblock: ext4)
                return .init(byteCount: byteCount, imageFormat: .raw, scheme: .volumeOnly,
                             logicalSectorBytes: nil, partitions: [volume])
            }
            return try readMBR(mbr, byteCount: byteCount, sectorSizes: sectorSizes, read: bytes)
        }
        guard possibleSectorSizes.count == 1 else { throw Failure.invalidLayout }
        let sector = UInt64(size), lastLBA = byteCount / sector - 1
        guard hasProtectiveMBR(mbr, lastLBA: lastLBA) else { throw Failure.guidCheck(.protectiveMBR) }
        func checkedCopy(primary: Bool) throws -> (Header, Data) {
            let lba = primary ? 1 : lastLBA, other = primary ? lastLBA : 1
            let failure = Failure.guidCheck(primary ? .primary : .backup)
            let header: Header
            do {
                header = try Header(bytes(at: lba * sector, length: size), at: lba, pointingTo: other)
            } catch Failure.invalidLayout { throw failure }
            let tableSectors = (UInt64(header.tableBytes) + sector - 1) / sector
            guard header.first <= header.last, header.last < lastLBA else { throw failure }
            if primary {
                guard header.table >= 2, header.table < header.first,
                      tableSectors <= header.first - header.table else { throw failure }
            } else {
                guard header.table > header.last, header.table < lastLBA,
                      tableSectors <= lastLBA - header.table else { throw failure }
            }
            let table = try bytes(at: header.table * sector, length: header.tableBytes)
            guard table.crc == header.tableCRC else { throw failure }
            return (header, table)
        }
        let (primary, table) = try checkedCopy(primary: true)
        let (backup, backupTable) = try checkedCopy(primary: false)
        guard backup.first == primary.first, backup.last == primary.last, backup.diskID == primary.diskID,
              backup.count == primary.count, backup.entrySize == primary.entrySize, backupTable == table else {
            throw Failure.guidCheck(.conflictingCopies)
        }
        var layout: [(index: Int, kind: PartitionKind, range: Range<UInt64>, details: Partition.GUIDEntry)] = []
        var identifiers = Set<UUID>()
        for entry in 0..<primary.count {
            let offset = entry * primary.entrySize
            guard let type = table.guid(at: offset) else { continue }
            let first = table.little(offset + 32, as: UInt64.self), last = table.little(offset + 40, as: UInt64.self)
            guard let id = table.guid(at: offset + 16), identifiers.insert(id).inserted,
                  first >= primary.first, first <= last, last <= primary.last else { throw Failure.invalidLayout }
            let kind = partitionTypes[table.subdata(in: offset..<(offset + 16))] ?? .other
            let details = Partition.GUIDEntry(type: type, identity: id, name: table.partitionName(at: offset + 56))
            layout.append((entry + 1, kind, (first * sector)..<((last + 1) * sector), details))
        }
        layout.sort { $0.range.lowerBound < $1.range.lowerBound }
        guard zip(layout, layout.dropFirst()).allSatisfy({ $0.range.upperBound <= $1.range.lowerBound }) else {
            throw Failure.invalidLayout
        }
        var checkpointBytes = 2 << 20, fatMetadataBytes = 2 << 20
        let partitions = try layout.map { entry in
            let container = try entry.kind == .apfs ? apfsHeader(in: entry.range, remaining: &checkpointBytes, read: bytes) : nil
            let allowsFAT = entry.kind == .basicData || entry.kind == .efi
            let fat32 = try allowsFAT
                ? fat32BootRecord(in: entry.range, sector: sector, remaining: &fatMetadataBytes, read: bytes) : nil
            let fat16 = try allowsFAT && fat32 == nil
                ? fat16BootRecord(in: entry.range, sector: sector, remaining: &fatMetadataBytes, read: bytes) : nil
            let exFAT = try entry.kind == .basicData
                ? exFATBootRecord(in: entry.range, sector: sector, remaining: &fatMetadataBytes, read: bytes) : nil
            let ntfs = try entry.kind == .basicData && fat32 == nil && fat16 == nil && exFAT == nil
                ? ntfsBootRecord(in: entry.range, sector: sector, read: bytes) : nil
            let hfs = try entry.kind == .macOSExtended ? hfsVolumeHeader(in: entry.range, read: bytes) : nil
            let ext4 = try entry.kind == .linuxData ? ext4Superblock(in: entry.range, read: bytes) : nil
            return Partition(id: entry.index, kind: entry.kind, bytes: entry.range, guidEntry: entry.details, apfsHeader: container,
                             fat16BootRecord: fat16, fat32BootRecord: fat32, exFATBootRecord: exFAT, ntfsBootRecord: ntfs,
                             hfsVolumeHeader: hfs, ext4Superblock: ext4)
        }
        let usable = (primary.first * sector)..<((primary.last + 1) * sector)
        return .init(byteCount: byteCount, imageFormat: .raw, scheme: .guid, logicalSectorBytes: size, partitions: partitions,
                     diskGUID: primary.diskID, guidUsableBytes: usable)
    }

    private static func hasProtectiveMBR(_ mbr: Data, lastLBA: UInt64) -> Bool {
        guard mbr[510] == 0x55, mbr[511] == 0xaa else { return false }
        let used = stride(from: 446, through: 494, by: 16).filter { mbr[$0 + 4] != 0 }
        guard used.count == 1, let protective = used.first else { return false }
        return mbr[protective + 4] == 0xee && mbr.little(protective + 8, as: UInt32.self) == 1
            && mbr.little(protective + 12, as: UInt32.self) == UInt32(clamping: lastLBA)
    }

    /// Apple Driver Descriptor and uniform Apple partition records. Older
    /// optical maps with mixed block sizes have a different addressing scheme.
    private static func readAppleMap(_ descriptor: Data, byteCount: UInt64,
                                     read: (UInt64, Int) throws -> Data) throws -> Self {
        let sector = UInt64(descriptor.big(2, as: UInt16.self))
        let blocks = UInt64(descriptor.big(4, as: UInt32.self))
        guard [512, 1_024, 2_048, 4_096].contains(sector) else { throw Failure.unsupported }
        guard blocks > 2, blocks * sector == byteCount else { throw Failure.invalidLayout }
        if sector == 2_048, try read(512, 2).big(0, as: UInt16.self) == 0x504d {
            throw Failure.unsupported
        }
        let first = try read(sector, 512)
        let count = UInt64(first.big(4, as: UInt32.self))
        guard (1...128).contains(count), count < blocks else { throw Failure.invalidLayout }
        var mapSeen = false
        var layout: [(id: Int, kind: PartitionKind, range: Range<UInt64>)] = []
        for index in 1...count {
            try Task.checkCancellation()
            let record = try index == 1 ? first : read(index * sector, 512)
            let start = UInt64(record.big(8, as: UInt32.self))
            let length = UInt64(record.big(12, as: UInt32.self))
            let type = record[48..<80].prefix(while: { $0 != 0 })
            guard record.big(0, as: UInt16.self) == 0x504d,
                  record.big(4, as: UInt32.self) == count, start > 0, length > 0, start + length <= blocks,
                  !type.isEmpty, type.allSatisfy({ (32...126).contains($0) })
            else { throw Failure.invalidLayout }
            let kind: PartitionKind
            switch String(decoding: type, as: UTF8.self).lowercased() {
            case "apple_partition_map":
                guard !mapSeen, start == 1, length >= count else { throw Failure.invalidLayout }
                mapSeen = true
                kind = .partitionMap
            case "apple_hfs", "apple_hfsx": kind = .appleHFS
            case "apple_free": kind = .freeSpace
            default: kind = .other
            }
            layout.append((Int(index), kind, (start * sector)..<((start + length) * sector)))
        }
        layout.sort { $0.range.lowerBound < $1.range.lowerBound }
        guard mapSeen, zip(layout, layout.dropFirst()).allSatisfy({ $0.range.upperBound <= $1.range.lowerBound })
        else { throw Failure.invalidLayout }
        let partitions = try layout.map { entry in
            let hfs = try entry.kind == .appleHFS ? hfsVolumeHeader(in: entry.range, read: read) : nil
            return Partition(id: entry.id, kind: entry.kind, bytes: entry.range, guidEntry: nil,
                apfsHeader: nil, fat16BootRecord: nil, fat32BootRecord: nil, exFATBootRecord: nil, ntfsBootRecord: nil,
                hfsVolumeHeader: hfs, ext4Superblock: nil)
        }
        return .init(byteCount: byteCount, imageFormat: .raw, scheme: .applePartitionMap, logicalSectorBytes: Int(sector),
                     partitions: partitions)
    }

    private static func readVolumeOnly(_ boot: Data, byteCount: UInt64, sectorSizes: [Int],
                                       read: (UInt64, Int) throws -> Data) throws -> Self {
        try requireNoPartitionEntries(in: boot)
        let range = 0..<byteCount, isExFAT = boot[3..<11].elementsEqual("EXFAT   ".utf8)
        let isFAT16 = !isExFAT && boot[54..<62].elementsEqual("FAT16   ".utf8)
        let size: Int
        if isExFAT {
            let shift = Int(boot[108])
            guard (9...12).contains(shift) else { throw Failure.invalidLayout }
            size = 1 << shift
        } else {
            size = Int(boot.little(11, as: UInt16.self))
        }
        guard sectorSizes.contains(size) else { throw Failure.invalidLayout }
        var fatMetadataBytes = 2 << 20
        let fat16 = isFAT16 ? try fat16BootRecord(in: range, sector: UInt64(size), remaining: &fatMetadataBytes, read: read) : nil
        let fat32 = isExFAT || isFAT16 ? nil : try fat32BootRecord(in: range, sector: UInt64(size), remaining: &fatMetadataBytes, read: read)
        let exFAT = isExFAT ? try exFATBootRecord(in: range, sector: UInt64(size), remaining: &fatMetadataBytes, read: read) : nil
        let kind: PartitionKind
        switch (isExFAT, isFAT16) {
        case (true, _):
            guard exFAT?.capacity == byteCount else { throw Failure.invalidLayout }
            kind = .exFAT
        case (false, true):
            guard fat16?.capacity == byteCount, boot.little(28, as: UInt32.self) == 0 else { throw Failure.invalidLayout }
            kind = .fat16
        case (false, false):
            guard fat32?.capacity == byteCount, boot.little(28, as: UInt32.self) == 0 else { throw Failure.invalidLayout }
            kind = .fat32
        }
        let volume = Partition(id: 1, kind: kind, bytes: range, guidEntry: nil, apfsHeader: nil,
                               fat16BootRecord: fat16, fat32BootRecord: fat32, exFATBootRecord: exFAT, ntfsBootRecord: nil,
                               hfsVolumeHeader: nil, ext4Superblock: nil)
        return .init(byteCount: byteCount, imageFormat: .raw, scheme: .volumeOnly, logicalSectorBytes: size, partitions: [volume])
    }

    private static func requireNoPartitionEntries(in boot: Data) throws {
        // A copied volume must occupy the complete image with no competing MBR interpretation.
        for offset in stride(from: 446, through: 494, by: 16) {
            if (boot[offset] == 0 || boot[offset] == 0x80), boot[offset + 4] != 0,
               boot.little(offset + 8, as: UInt32.self) > 0, boot.little(offset + 12, as: UInt32.self) > 0 {
                throw Failure.invalidLayout
            }
        }
    }

    private struct MBRPartition {
        let id: Int
        let type: UInt8
        let start: UInt64
        let sectors: UInt64

        var end: UInt64 { start + sectors }
        var isExtended: Bool { Self.isExtended(type) }
        static func isExtended(_ type: UInt8) -> Bool { type == 0x05 || type == 0x0f || type == 0x85 }
    }

    /// Standard two-entry extended boot records, with link offsets relative
    /// to the container and each data extent relative to its own record.
    private static func logicalMBRPartitions(in container: MBRPartition, sector: UInt64,
                                            read: (UInt64, Int) throws -> Data,
                                            observing: ((UInt64, Data) -> Bool)? = nil) throws -> [MBRPartition]? {
        let extents = container.start..<container.end
        var current = container.start, recordLimit = container.end
        var records: Set<UInt64> = [], partitions: [MBRPartition] = []
        for id in 5...20 {
            guard extents.contains(current), records.insert(current).inserted,
                  !partitions.contains(where: { ($0.start..<$0.end).contains(current) }) else { return nil }
            try Task.checkCancellation()
            let table = try read(current * sector, 512)
            guard table.count == 512, table[510] == 0x55, table[511] == 0xaa, table[478..<510].allSatisfy({ $0 == 0 }),
                  observing?(current * sector, table) != false else { return nil }
            let type = table[450], relative = UInt64(table.little(454, as: UInt32.self))
            let length = UInt64(table.little(458, as: UInt32.self))
            guard type != 0, type != 0xee, !MBRPartition.isExtended(type), table[446] == 0 || table[446] == 0x80,
                  relative > 0, length > 0 else { return nil }
            let data = MBRPartition(id: id, type: type, start: current + relative, sectors: length)
            guard data.end <= recordLimit, partitions.allSatisfy({ data.end <= $0.start || $0.end <= data.start }) else { return nil }
            partitions.append(data)
            let linkType = table[466]
            if linkType == 0 {
                guard table[462..<478].allSatisfy({ $0 == 0 }),
                      partitions.allSatisfy({ part in !records.contains(where: { (part.start..<part.end).contains($0) }) })
                else { return nil }
                return partitions
            }
            let next = UInt64(table.little(470, as: UInt32.self)), nextLength = UInt64(table.little(474, as: UInt32.self))
            guard MBRPartition.isExtended(linkType), table[462] == 0, next > 0, nextLength > 0,
                  next < container.sectors, nextLength <= container.sectors - next else { return nil }
            current = container.start + next
            recordLimit = current + nextLength
        }
        return nil
    }

    private static func primaryMBREntries(_ mbr: Data) throws -> [MBRPartition] {
        guard mbr[510] == 0x55, mbr[511] == 0xaa else { throw Failure.unsupported }
        var entries: [MBRPartition] = []
        for index in 0..<4 {
            let offset = 446 + 16 * index
            let type = mbr[offset + 4]
            guard type != 0 else { continue }
            let start = UInt64(mbr.little(offset + 8, as: UInt32.self)), sectors = UInt64(mbr.little(offset + 12, as: UInt32.self))
            guard start > 0, sectors > 0, type != 0xee, mbr[offset] == 0 || mbr[offset] == 0x80 else { throw Failure.invalidLayout }
            entries.append(.init(id: index + 1, type: type, start: start, sectors: sectors))
        }
        return entries
    }

    enum BootRepairVolume {
        case fat32, exFAT

        func matchesBootSignature(_ boot: Data) -> Bool {
            switch self {
            case .fat32: boot[82..<90].elementsEqual("FAT32   ".utf8)
            case .exFAT: boot[3..<11].elementsEqual("EXFAT   ".utf8)
            }
        }

        func admitsMBRType(_ value: UInt8) -> Bool {
            switch self {
            case .fat32: value == 0x0b || value == 0x0c
            case .exFAT: value == 0x07
            }
        }
    }

    static func bootRepairExtents(for volume: BootRepairVolume, byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws
        -> (scheme: Scheme, sector: Int?, ranges: [Range<UInt64>]) {
        let boot = try read(0, 512)
        guard boot.count == 512 else { throw Failure.changed }
        let sectors = [512, 4_096]
        if volume.matchesBootSignature(boot) { return (.volumeOnly, nil, [0..<byteCount]) }
        if boot.allSatisfy({ $0 == 0 }),
           try !sectors.contains(where: { sector in try read(byteCount - UInt64(sector), 8).elementsEqual("EFI PART".utf8) }) {
            // The caller checks the complete erased slot and requires a valid
            // standalone volume after projecting the surviving copy.
            return (.volumeOnly, nil, [0..<byteCount])
        }
        if (0..<4).contains(where: { boot[450 + $0 * 16] == 0xee }) {
            let image = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
            guard image.scheme == .guid, image.imageFormat == .raw, let sector = image.logicalSectorBytes, sectors.contains(sector),
                  image.opticalVolume == nil,
                  !image.hasUnverifiedEmbeddedMap, !image.hasUnverifiedExtendedPartition else { throw Failure.unsupported }
            return (.guid, sector, image.partitions.filter { $0.kind == .basicData }.map(\.bytes))
        }
        // One missing boot region can hide a drive's only recognized MBR
        // volume. Validate the exact primary slots again through the projection.
        let entries = try primaryMBREntries(boot).sorted { $0.start < $1.start }
        guard !entries.isEmpty, entries.allSatisfy({ !$0.isExtended && $0.end <= byteCount / 512 }),
              zip(entries, entries.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw Failure.unsupported }
        return (.masterBootRecord, 512, entries.filter { volume.admitsMBRType($0.type) }.map { ($0.start * 512)..<($0.end * 512) })
    }

    private static func readMBR(_ mbr: Data, byteCount: UInt64, sectorSizes: [Int],
                                read: (UInt64, Int) throws -> Data) throws -> Self {
        var entries = try primaryMBREntries(mbr)
        func marksFAT16(_ type: UInt8) -> Bool { type == 0x04 || type == 0x06 || type == 0x0e }
        func marksFAT32(_ type: UInt8) -> Bool { type == 0x0b || type == 0x0c }
        let hasFAT = entries.contains { marksFAT16($0.type) || marksFAT32($0.type) }
        let extended = entries.filter(\.isExtended)
        guard hasFAT || !extended.isEmpty || entries.contains(where: { [0x07, 0x83, 0xaf].contains($0.type) }) else {
            throw Failure.unsupported
        }
        entries.sort { $0.start < $1.start }
        guard zip(entries, entries.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw Failure.invalidLayout }
        var candidates: [Self] = []
        for size in sectorSizes {
            let sector = UInt64(size), end = byteCount / sector
            guard entries.allSatisfy({ $0.end <= end }) else { continue }
            var decoded = entries, unverified = false
            if let container = extended.first {
                let logical: [MBRPartition]?
                do {
                    logical = extended.count == 1 ? try logicalMBRPartitions(in: container, sector: sector, read: read) : nil
                } catch Failure.unsupportedImageEncoding { logical = nil }
                if let logical {
                    decoded = (entries.filter { !$0.isExtended } + logical).sorted { $0.start < $1.start }
                } else { unverified = true }
            }
            var fatMetadataBytes = 2 << 20
            let partitions = try decoded.map { entry in
                let range = (entry.start * sector)..<(entry.end * sector)
                let fat32 = try marksFAT32(entry.type)
                    ? fat32BootRecord(in: range, sector: sector, remaining: &fatMetadataBytes, read: read) : nil
                let fat16 = try marksFAT16(entry.type)
                    ? fat16BootRecord(in: range, sector: sector, remaining: &fatMetadataBytes, read: read) : nil
                let exFAT = try entry.type == 0x07
                    ? exFATBootRecord(in: range, sector: sector, remaining: &fatMetadataBytes, read: read) : nil
                let ntfs = try entry.type == 0x07 && exFAT == nil ? ntfsBootRecord(in: range, sector: sector, read: read) : nil
                let ext4 = try entry.type == 0x83 ? ext4Superblock(in: range, read: read) : nil
                let hfs = try entry.type == 0xaf ? hfsVolumeHeader(in: range, read: read) : nil
                let kind: PartitionKind = if marksFAT32(entry.type) { .fat32 }
                    else if marksFAT16(entry.type) { .fat16 }
                    else if entry.type == 0xef { .efi }
                    else if exFAT != nil || ntfs != nil { .basicData }
                    else if ext4 != nil { .linuxData }
                    else if entry.type == 0xaf { .macOSExtended }
                    else { .other }
                return Partition(id: entry.id, kind: kind, bytes: range, guidEntry: nil, apfsHeader: nil,
                    fat16BootRecord: fat16, fat32BootRecord: fat32, exFATBootRecord: exFAT, ntfsBootRecord: ntfs,
                    hfsVolumeHeader: hfs, ext4Superblock: ext4)
            }
            guard partitions.contains(where: {
                $0.fat16BootRecord != nil || $0.fat32BootRecord != nil || $0.exFATBootRecord != nil
                    || $0.ntfsBootRecord != nil || $0.ext4Superblock != nil || $0.hfsVolumeHeader != nil
            })
            else { continue }
            candidates.append(.init(byteCount: byteCount, imageFormat: .raw, scheme: .masterBootRecord, logicalSectorBytes: size,
                partitions: partitions, hasUnverifiedExtendedPartition: unverified))
        }
        if candidates.isEmpty, !hasFAT, extended.isEmpty { throw Failure.unsupported }
        guard candidates.count == 1, let result = candidates.first else { throw Failure.invalidLayout }
        return result
    }

    private static func ntfsBootRecord(in range: Range<UInt64>, sector: UInt64,
                                       read: (UInt64, Int) throws -> Data) throws -> NTFSBootRecord? {
        try inspectNTFS(in: range, sector: sector, read: read)?.boot
    }

    static func checkedNTFSVolumeLabel(in range: Range<UInt64>,
                                       read: (UInt64, Int) throws -> Data) throws -> NTFSVolumeLabel? {
        try inspectNTFS(in: range, sector: 512, checkingLabel: true, read: read)?.label
    }

    private static func inspectNTFS(in range: Range<UInt64>, sector: UInt64, checkingLabel: Bool = false,
                                    read: (UInt64, Int) throws -> Data) throws -> (boot: NTFSBootRecord, label: NTFSVolumeLabel?)? {
        let partitionSectors = (range.upperBound - range.lowerBound) / sector
        guard partitionSectors > 16 else { return nil }
        let boot = try read(range.lowerBound, 512)
        guard boot[3..<11].elementsEqual("NTFS    ".utf8), boot[510] == 0x55, boot[511] == 0xaa,
              boot[0] == 0xe9 || boot[0] == 0xeb && boot[2] == 0x90,
              boot.little(11, as: UInt16.self) == sector, boot[14..<21].allSatisfy({ $0 == 0 }),
              boot.little(22, as: UInt16.self) == 0, boot.little(32, as: UInt32.self) == 0 else { return nil }
        let rawCluster = boot[13]
        let clusterSectors: UInt64
        if (0xf4...0xff).contains(rawCluster) {
            clusterSectors = 1 << (256 - Int(rawCluster))
        } else {
            guard (1...128).contains(rawCluster), rawCluster.nonzeroBitCount == 1 else { return nil }
            clusterSectors = UInt64(rawCluster)
        }
        let cluster = clusterSectors * sector
        let sectors = boot.little(40, as: UInt64.self)
        guard cluster <= 2 << 20, sectors >= 16, sectors < partitionSectors else { return nil }
        let dataBytes = sectors * sector
        let mft = boot.little(48, as: UInt64.self), mirror = boot.little(56, as: UInt64.self)
        guard mft > 0, mirror > 0, mft != mirror, max(mft, mirror) <= sectors / clusterSectors else { return nil }
        func recordSize(_ code: UInt8) -> Int? {
            let signed = Int(Int8(bitPattern: code))
            guard (-16...128).contains(signed), signed != 0 else { return nil }
            let length = signed < 0 ? 1 << -signed : signed * Int(cluster)
            guard (512...65_536).contains(length), length.nonzeroBitCount == 1 else { return nil }
            return length
        }
        guard let record = recordSize(boot[64]), let index = recordSize(boot[68]),
              UInt64(record) <= dataBytes - max(mft, mirror) * cluster,
              UInt64(record) <= (max(mft, mirror) - min(mft, mirror)) * cluster else { return nil }
        // The reserved final logical sector can carry a full-sector copy or only its final 512 bytes.
        let backupStart = range.lowerBound + dataBytes, capacity = dataBytes + sector
        let backupOffsets = sector == 512 ? [backupStart] : [backupStart, backupStart + sector - 512]
        for offset in backupOffsets {
            let backup = try read(offset, 512)
            if backup[3..<84] == boot[3..<84], backup[510] == 0x55, backup[511] == 0xaa {
                let serial = boot.little(72, as: UInt64.self), hidden = boot.little(28, as: UInt32.self)
                let exactBoot = sector == 512 && boot == backup && boot.little(80, as: UInt32.self) == 0 && serial != 0
                let matchesLocation = range.lowerBound.isMultiple(of: sector) && (hidden == 0 || UInt64(hidden) == range.lowerBound / sector)
                let permitsLabel = checkingLabel && exactBoot && matchesLocation && capacity == range.upperBound - range.lowerBound
                let volume = try ntfsVolumeMetadata(start: range.lowerBound, dataBytes: dataBytes, cluster: cluster,
                    mft: mft, mirror: mirror, recordBytes: record, checkingLabel: permitsLabel, read: read)
                let metadata = volume?.metadata
                let copySerial = exactBoot && metadata?.majorVersion == 3 && metadata?.minorVersion == 1
                    && metadata?.markedDirty == false ? serial : nil
                return (.init(clusterBytes: Int(cluster), fileRecordBytes: record, indexRecordBytes: index, capacity: capacity,
                              volumeMetadata: metadata, hiddenSectors: hidden, checkedCopySerial: copySerial), volume?.label)
            }
        }
        return nil
    }

    private static func ntfsVolumeMetadata(start: UInt64, dataBytes: UInt64, cluster: UInt64, mft: UInt64, mirror: UInt64,
                                           recordBytes: Int, checkingLabel: Bool,
                                           read: (UInt64, Int) throws -> Data) throws
        -> (metadata: NTFSBootRecord.VolumeMetadata, label: NTFSVolumeLabel?)? {
        // $Volume is the fourth record. Only follow the unnamed $Mft stream's
        // checked first allocation run. No file, index or attribute list traversal.
        guard recordBytes <= 4_096 else { return nil }
        let first = mft * cluster, second = mirror * cluster, checkedBytes = UInt64(4 * recordBytes)
        guard checkedBytes <= dataBytes - max(first, second), checkedBytes <= max(first, second) - min(first, second),
              let table = try NTFSFileRecord(read(start + first, recordBytes), number: 0, name: "$MFT"),
              table.mapsFirstRecords(at: mft, cluster: cluster, dataBytes: dataBytes, checkedBytes: checkedBytes) else { return nil }
        let offset = UInt64(3 * recordBytes), primaryOffset = start + first + offset, mirrorOffset = start + second + offset
        let raw = try read(primaryOffset, recordBytes), mirrorBytes = try read(mirrorOffset, recordBytes)
        guard let primary = NTFSFileRecord(raw, number: 3, name: "$Volume"), let facts = primary.volumeFacts,
              facts == NTFSFileRecord(mirrorBytes, number: 3, name: "$Volume")?.volumeFacts else { return nil }
        let metadata = NTFSBootRecord.VolumeMetadata(label: facts.displayLabel, majorVersion: facts.major,
            minorVersion: facts.minor, markedDirty: facts.flags & 1 != 0)
        let label = checkingLabel && facts.major == 3 && facts.minor == 1 && facts.flags == 0 && raw == mirrorBytes
            ? primary.labelEdit(raw: raw, offsets: [primaryOffset, mirrorOffset], facts: facts) : nil
        return (metadata, label)
    }

    struct NTFSVolumeLabel: Equatable, Sendable {
        let name: String
        fileprivate let offsets: [UInt64]
        fileprivate let raw: Data
        fileprivate let logical: Data
        fileprivate let lengthOffset: Int
        fileprivate let valueRange: Range<Int>

        var maximumUTF16Units: Int { min(32, valueRange.count / 2) }

        func volumeName(_ proposed: String) -> String? {
            let name = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.utf16.count <= maximumUTF16Units,
                  !name.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
                          || #"/\:*?"<>|"#.unicodeScalars.contains($0)
                  }) else { return nil }
            return name
        }

        func replacements(with label: String) throws -> [DiskImageCopyLayout.Replacement] {
            guard volumeName(label) == label, let encoded = label.data(using: .utf16LittleEndian) else { throw Failure.invalidLayout }
            var result = logical
            result.writeLittle(UInt32(encoded.count), at: lengthOffset)
            var value = Data(count: valueRange.count)
            value.replaceSubrange(0..<encoded.count, with: encoded)
            result.replaceSubrange(valueRange, with: value)

            // Reapply the multisector protection after editing the logical record.
            let array = Int(result.little(4, as: UInt16.self)), count = Int(result.little(6, as: UInt16.self))
            let oldStamp = result.little(array, as: UInt16.self)
            let stamp: UInt16 = oldStamp == UInt16.max - 1 ? 1 : oldStamp + 1
            result.writeLittle(stamp, at: array)
            for index in 1..<count {
                let trailer = 512 * index - 2
                let original = result.little(trailer, as: UInt16.self)
                result.writeLittle(original, at: array + 2 * index)
                result.writeLittle(stamp, at: trailer)
            }
            return offsets.sorted().map { .init(offset: $0, expecting: raw, bytes: result) }
        }
    }

    private struct NTFSFileRecord {
        private struct Attribute {
            let type: UInt32
            let offset: Int
            let bytes: Data
        }

        struct VolumeFacts: Equatable {
            let label: Data?
            let major: UInt8
            let minor: UInt8
            let flags: UInt16

            var displayLabel: String? {
                guard let label, let text = String(data: label, encoding: .utf16LittleEndian),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
                else { return nil }
                return text
            }
        }

        private let attributes: [Attribute]
        private let logical: Data

        init?(_ raw: Data, number: UInt32, name: String) {
            let block = 512
            guard raw.count >= block, raw.count % block == 0, raw.starts(with: "FILE".utf8) else { return nil }
            let usa = Int(raw.little(4, as: UInt16.self)), fixups = Int(raw.little(6, as: UInt16.self))
            let begin = Int(raw.little(20, as: UInt16.self)), used = Int(raw.little(24, as: UInt32.self))
            let flag = raw.little(22, as: UInt16.self)
            guard [42, 48].contains(usa), fixups == 1 + raw.count / block, usa + 2 * fixups <= min(begin, block - 2),
                  begin % 8 == 0, begin + 4 <= used, used <= raw.count, raw.little(28, as: UInt32.self) == raw.count,
                  raw.little(32, as: UInt64.self) == 0, flag & 3 == 1, raw.little(16, as: UInt16.self) != 0,
                  usa == 42 || raw.little(44, as: UInt32.self) == number else { return nil }
            let stamp = raw.little(usa, as: UInt16.self)
            guard stamp > 0, stamp < UInt16.max else { return nil }
            var bytes = raw
            for blockNumber in 1..<fixups {
                let trailer = blockNumber * block - 2, original = usa + blockNumber * 2
                guard raw.little(trailer, as: UInt16.self) == stamp else { return nil }
                bytes.replaceSubrange(trailer..<(trailer + 2), with: raw[original..<(original + 2)])
            }
            var offset = begin, found: [Attribute] = []
            while offset + 4 <= used {
                let type = bytes.little(offset, as: UInt32.self)
                if type == UInt32.max { break }
                guard offset + 16 <= used, type > 0, type != 0x20 else { return nil }
                let length = Int(bytes.little(offset + 4, as: UInt32.self)), nonresident = bytes[offset + 8]
                guard nonresident <= 1, length >= (nonresident == 0 ? 24 : 64), length % 8 == 0, length <= used - offset
                else { return nil }
                found.append(.init(type: type, offset: offset, bytes: Data(bytes[offset..<(offset + length)])))
                offset += length
            }
            guard offset + 4 <= used, bytes.little(offset, as: UInt32.self) == UInt32.max,
                  found.filter({ $0.type == 0x30 }).contains(where: {
                      guard let value = Self.residentValue($0), value.count >= 66 else { return false }
                      let size = 2 * Int(value[64])
                      return 66 + size == value.count && value[66...].elementsEqual(name.utf16.flatMap {
                          [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)]
                      })
                  }) else { return nil }
            attributes = found
            logical = bytes
        }

        func mapsFirstRecords(at mft: UInt64, cluster: UInt64, dataBytes: UInt64, checkedBytes: UInt64) -> Bool {
            let matches = attributes.filter { $0.type == 0x80 && $0.bytes[9] == 0 }
            guard matches.count == 1, let bytes = matches.first?.bytes, bytes[8] == 1,
                  bytes.little(12, as: UInt16.self) == 0, bytes.little(16, as: UInt64.self) == 0 else { return false }
            let last = bytes.little(24, as: UInt64.self), run = Int(bytes.little(32, as: UInt16.self))
            let allocated = bytes.little(40, as: UInt64.self), size = bytes.little(48, as: UInt64.self)
            let initialized = bytes.little(56, as: UInt64.self)
            guard checkedBytes <= initialized, initialized <= size, size <= allocated, allocated <= dataBytes, last < dataBytes / cluster,
                  run >= 64, run < bytes.count else { return false }
            let lengthWidth = Int(bytes[run] & 0xf), locationWidth = Int(bytes[run] >> 4)
            let cursor = run + 1 + lengthWidth
            guard (1...8).contains(lengthWidth), (1...8).contains(locationWidth), cursor + locationWidth < bytes.count,
                  bytes[cursor + locationWidth - 1] & 0x80 == 0 else { return false }
            func number(at start: Int, width: Int) -> UInt64 {
                (0..<width).reduce(UInt64.zero) { $0 | UInt64(bytes[start + $1]) << (8 * $1) }
            }
            let count = number(at: run + 1, width: lengthWidth)
            return number(at: cursor, width: locationWidth) == mft && count <= last + 1 && count <= dataBytes / cluster - mft
                && checkedBytes <= count * cluster
        }

        var volumeFacts: VolumeFacts? {
            let names = attributes.filter { $0.type == 0x60 }, information = attributes.filter { $0.type == 0x70 }
            guard names.count <= 1, information.count == 1, let entry = information.first,
                  let info = Self.residentValue(entry), info.count == 12, info[8] == 3, info[9] <= 1 else { return nil }
            var label: Data?
            if let name = names.first {
                guard let value = Self.residentValue(name), value.count <= 256, value.count % 2 == 0 else { return nil }
                label = value
            }
            return .init(label: label, major: info[8], minor: info[9], flags: info.little(10, as: UInt16.self))
        }

        func labelEdit(raw: Data, offsets: [UInt64], facts: VolumeFacts) -> NTFSVolumeLabel? {
            guard let name = facts.displayLabel, let label = facts.label, label.count <= 64,
                  name.data(using: .utf16LittleEndian) == label,
                  let attribute = attributes.first(where: { $0.type == 0x60 }),
                  attribute.bytes.little(20, as: UInt16.self) == 24, attribute.bytes[22] == 0, attribute.bytes[23] == 0,
                  attribute.bytes[(24 + label.count)...].allSatisfy({ $0 == 0 }) else { return nil }
            return .init(name: name, offsets: offsets, raw: raw, logical: logical, lengthOffset: attribute.offset + 16,
                         valueRange: (attribute.offset + 24)..<(attribute.offset + attribute.bytes.count))
        }

        private static func residentValue(_ attr: Attribute) -> Data? {
            let bytes = attr.bytes
            guard bytes[8] == 0, bytes[9] == 0, bytes.little(12, as: UInt16.self) == 0 else { return nil }
            let length = Int(bytes.little(16, as: UInt32.self)), start = Int(bytes.little(20, as: UInt16.self))
            guard start >= 24, start <= bytes.count, length <= bytes.count - start else { return nil }
            return Data(bytes[start..<(start + length)])
        }
    }

    private static func fat16BootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
                                        read: (UInt64, Int) throws -> Data) throws -> FATBootRecord? {
        let partitionSectors = (range.upperBound - range.lowerBound) / sector
        guard partitionSectors > 4_085 else { return nil }
        let boot = try read(range.lowerBound, 512)
        let total16 = UInt64(boot.little(19, as: UInt16.self)), total32 = UInt64(boot.little(32, as: UInt32.self))
        let total = total16 == 0 ? total32 : total16
        let reserved = UInt64(boot.little(14, as: UInt16.self))
        let entries = UInt64(boot.little(17, as: UInt16.self))
        let cluster = UInt64(boot[13]), table = UInt64(boot.little(22, as: UInt16.self)), copies = UInt64(boot[16])
        let media = boot[21]
        guard boot[0] == 0xe9 || boot[0] == 0xeb && boot[2] == 0x90,
              boot[510] == 0x55, boot[511] == 0xaa, boot.little(11, as: UInt16.self) == sector,
              total16 == 0 || total32 == 0, total <= partitionSectors, reserved > 0,
              entries > 0, entries * 32 % sector == 0, (1...2).contains(copies), table > 0,
              cluster.nonzeroBitCount == 1, cluster * sector <= 32_768, media == 0xf0 || media >= 0xf8
        else { return nil }
        let firstData = reserved + table * copies + entries * 32 / sector
        guard total > firstData else { return nil }
        let clusters = (total - firstData) / cluster
        guard (4_085...65_524).contains(clusters), (clusters + 2) * 2 <= table * sector else { return nil }

        let firstFAT = range.lowerBound + reserved * sector
        let mirror = copies == 2 ? firstFAT + table * sector : nil
        let allocation: Result<FATBootRecord.Allocation, FATBootRecord.AllocationIssue>
        do {
            allocation = try fat16Allocation(at: firstFAT, mirror: mirror, media: media, clusters: clusters,
                clusterBytes: cluster * sector, remaining: &remaining, read: read)
        } catch Failure.unsupportedImageEncoding {
            allocation = .failure(.unavailable)
        }
        return .init(clusterBytes: Int(cluster * sector), capacity: total * sector,
                     volumeLabel: fatBootLabel(boot, signature: 38, at: 43), allocationCheck: allocation)
    }

    private static func fat16Allocation(at firstFAT: UInt64, mirror: UInt64?, media: UInt8, clusters: UInt64,
                                        clusterBytes: UInt64, remaining: inout Int,
                                        read: (UInt64, Int) throws -> Data) throws -> Result<FATBootRecord.Allocation, FATBootRecord.AllocationIssue> {
        // Reserved cluster identifiers cannot contribute to the free counter.
        guard clusters + 1 < 0xfff0 else { return .failure(.unverifiedEntries) }
        let bytes = Int((clusters + 2) * 2), copies = mirror == nil ? 1 : 2
        guard bytes <= remaining / copies else { return .failure(.inspectionLimit) }
        remaining -= bytes * copies
        var free: UInt64 = 0, bad: UInt64 = 0
        let chunkBytes = 64 << 10
        for start in stride(from: 0, to: bytes, by: chunkBytes) {
            try Task.checkCancellation()
            let length = min(chunkBytes, bytes - start)
            let table = try read(firstFAT + UInt64(start), length)
            guard table.count == length else { throw Failure.invalidLayout }
            if let mirror, try read(mirror + UInt64(start), length) != table { return .failure(.disagreeingCopies) }
            if start == 0 {
                guard table.little(0, as: UInt16.self) == 0xff00 | UInt16(media),
                      table.little(2, as: UInt16.self) == UInt16.max else { return .failure(.unverifiedEntries) }
            }
            for offset in stride(from: start == 0 ? 4 : 0, to: length, by: 2) {
                if offset.isMultiple(of: 8_192) { try Task.checkCancellation() }
                let entry = table.little(offset, as: UInt16.self)
                if entry == 0 { free += 1 }
                else if entry == 0xfff7 { bad += 1 }
                else if entry < 0xfff8, !(2...clusters + 1).contains(UInt64(entry)) { return .failure(.unverifiedEntries) }
            }
        }
        return .success(.init(freeBytes: free * clusterBytes, badClusters: bad, checkedMirror: mirror != nil))
    }

    private static func fatBootLabel(_ boot: Data, signature: Int, at offset: Int) -> String? {
        let bytes = boot[offset..<(offset + 11)]
        guard boot[signature] == 0x29, bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let label = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " "))
        return label.isEmpty || label == "NO NAME" ? nil : label
    }

    private static func fat32BootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
                                        read: (UInt64, Int) throws -> Data) throws -> FAT32BootRecord? {
        let partitionSectors = (range.upperBound - range.lowerBound) / sector
        guard partitionSectors >= 65_525 else { return nil }
        let boot = try read(range.lowerBound, 512)
        let total = UInt64(boot.little(32, as: UInt32.self)), reserved = UInt64(boot.little(14, as: UInt16.self))
        let cluster = UInt64(boot[13]), table = UInt64(boot.little(36, as: UInt32.self)), copies = UInt64(boot[16])
        let root = UInt64(boot.little(44, as: UInt32.self)), flags = boot.little(40, as: UInt16.self)
        guard boot[0] == 0xe9 || boot[0] == 0xeb && boot[2] == 0x90, boot[510] == 0x55, boot[511] == 0xaa,
              boot.little(11, as: UInt16.self) == sector,
              boot.little(17, as: UInt16.self) == 0, boot.little(19, as: UInt16.self) == 0,
              boot.little(22, as: UInt16.self) == 0, boot.little(42, as: UInt16.self) == 0,
              reserved > 0, (1...2).contains(copies), table > 0, total <= partitionSectors,
              (1...128).contains(cluster), cluster.nonzeroBitCount == 1, cluster * sector <= 32_768,
              flags & 0x0080 == 0 || UInt64(flags & 0x000f) < copies
        else { return nil }
        let firstData = reserved + table * copies
        guard total > firstData else { return nil }
        let clusters = (total - firstData) / cluster
        guard (65_525...0x0fff_ffee).contains(clusters), root >= 2, root <= clusters + 1,
              (clusters + 2) * 4 <= table * sector else { return nil }
        let mirrored = flags & 0x0080 == 0
        let firstFAT = range.lowerBound + reserved * sector
        let active = firstFAT + (mirrored ? 0 : UInt64(flags & 0x000f) * table * sector)
        let mirror = mirrored && copies == 2 ? firstFAT + table * sector : nil
        let allocation: Result<FATBootRecord.Allocation, FATBootRecord.AllocationIssue>
        do {
            allocation = try fat32Allocation(at: active, mirror: mirror, media: boot[21], root: root,
                clusters: clusters, clusterBytes: cluster * sector, remaining: &remaining, read: read)
        } catch Failure.unsupportedImageEncoding {
            allocation = .failure(.unavailable)
        }
        return .init(clusterBytes: Int(cluster * sector), capacity: total * sector,
                     volumeLabel: fatBootLabel(boot, signature: 66, at: 71), allocationCheck: allocation)
    }

    /// Count the active table entries. FSInfo may contain a stale free count.
    private static func fat32Allocation(at active: UInt64, mirror: UInt64?, media: UInt8, root: UInt64, clusters: UInt64,
                                        clusterBytes: UInt64, remaining: inout Int,
                                        read: (UInt64, Int) throws -> Data) throws -> Result<FATBootRecord.Allocation, FATBootRecord.AllocationIssue> {
        let requiredBytes = (clusters + 2) * 4
        let copies = mirror == nil ? 1 : 2
        guard media == 0xf0 || media >= 0xf8 else { return .failure(.unverifiedEntries) }
        guard requiredBytes <= UInt64(remaining / copies) else { return .failure(.inspectionLimit) }

        let mask: UInt32 = 0x0fff_ffff, bad: UInt32 = 0x0fff_fff7, eoc: UInt32 = 0x0fff_fff8
        var free: UInt64 = 0, damaged: UInt64 = 0
        var offset: UInt64 = 0
        while offset < requiredBytes {
            try Task.checkCancellation()
            let count = Int(min(64 << 10, requiredBytes - offset))
            remaining -= count * copies
            let bytes = try read(active + offset, count)
            let duplicate = try mirror.map { try read($0 + offset, count) }
            guard bytes.count == count, duplicate.map({ $0.count == count }) != false else { return .failure(.unavailable) }
            for index in stride(from: 0, to: count, by: 4) {
                let entry = bytes.little(index, as: UInt32.self) & mask
                guard duplicate.map({ $0.little(index, as: UInt32.self) & mask == entry }) != false else {
                    return .failure(.disagreeingCopies)
                }
                switch offset / 4 + UInt64(index / 4) {
                case 0:
                    guard entry == 0x0fff_ff00 | UInt32(media) else { return .failure(.unverifiedEntries) }
                case 1:
                    guard entry == mask else { return .failure(.unverifiedEntries) }
                case root:
                    guard entry >= eoc || (2...clusters + 1).contains(UInt64(entry)) && UInt64(entry) != root else {
                        return .failure(.unverifiedEntries)
                    }
                default:
                    if entry == 0 { free += 1 }
                    else if entry == bad { damaged += 1 }
                    else if entry < eoc, !(2...clusters + 1).contains(UInt64(entry)) { return .failure(.unverifiedEntries) }
                }
            }
            offset += UInt64(count)
        }
        return .success(.init(freeBytes: free * clusterBytes, badClusters: damaged, checkedMirror: mirror != nil))
    }

    static func exFATLabelSlot(in range: Range<UInt64>, sector: Int,
                              read: (UInt64, Int) throws -> Data) throws -> ExFATRootDirectory.EntrySlot? {
        var metadataBudget = 2 << 20
        var slot: ExFATRootDirectory.EntrySlot?
        guard let volume = try exFATBootRecord(in: range, sector: UInt64(sector), remaining: &metadataBudget,
                                               reportingLabel: { slot = $0 }, read: read),
              volume.capacity == UInt64(range.count), !volume.markedDirty, !volume.reportsMediaFailure,
              let slot, slot.offset >= range.lowerBound, slot.offset <= range.upperBound - 32 else { return nil }
        return slot
    }

    private static func exFATBootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
                                        reportingLabel: ((ExFATRootDirectory.EntrySlot) -> Void)? = nil,
                                        read: (UInt64, Int) throws -> Data) throws -> ExFATBootRecord? {
        let extent = range.upperBound - range.lowerBound
        guard extent >= 1 << 20 else { return nil }
        let probe = try read(range.lowerBound, 512)
        guard probe[3..<11].elementsEqual("EXFAT   ".utf8) else { return nil }
        let regionBytes = 12 * Int(sector)
        let main = try read(range.lowerBound, regionBytes)
        let backup = try read(range.lowerBound + UInt64(regionBytes), regionBytes)
        guard main.prefix(512) == probe, checkedExFATRegion(main, sector: Int(sector)),
              checkedExFATRegion(backup, sector: Int(sector)),
              main[64..<106].elementsEqual(backup[64..<106]), main[108..<112].elementsEqual(backup[108..<112])
        else { return nil }

        let shift = Int(main[108]), clusterShift = Int(main[109]), copies = UInt64(main[110])
        let start = main.little(64, as: UInt64.self), total = main.little(72, as: UInt64.self)
        let fatStart = UInt64(main.little(80, as: UInt32.self)), fatLength = UInt64(main.little(84, as: UInt32.self))
        let heap = UInt64(main.little(88, as: UInt32.self)), clusters = UInt64(main.little(92, as: UInt32.self))
        let root = UInt64(main.little(96, as: UInt32.self)), flags = main.little(106, as: UInt16.self)
        guard (9...12).contains(shift), UInt64(1) << shift == sector, (0...(25 - shift)).contains(clusterShift),
              main.little(104, as: UInt16.self) == 0x0100, (1...2).contains(copies), UInt64(flags & 1) < copies,
              start == 0 || start == range.lowerBound / sector, ((1 << 20) / sector...extent / sector).contains(total),
              fatStart >= 24, fatStart + fatLength * copies <= heap, (1...0xffff_fff5).contains(clusters),
              (clusters + 2) * 4 <= fatLength * sector, root >= 2, root <= clusters + 1
        else { return nil }
        let clusterSectors = UInt64(1) << clusterShift
        guard heap < total, clusters == min((total - heap) / clusterSectors, 0xffff_fff5) else { return nil }
        let clusterBytes = Int(sector * clusterSectors)
        var metadata: ExFATBootRecord.RootMetadata?
        if copies == 1, flags & 6 == 0 {
            do {
                metadata = try ExFATRootDirectory(fat: range.lowerBound + fatStart * sector, heap: range.lowerBound + heap * sector,
                    clusterBytes: clusterBytes, clusterCount: clusters).inspect(root: root, remaining: &remaining,
                                                                              reportingLabel: reportingLabel, read: read)
            } catch Failure.unsupportedImageEncoding {
                // Preserve independently checked boot geometry when the optional read reaches the image budget.
            }
        }
        return .init(clusterBytes: clusterBytes, capacity: total * sector,
                     markedDirty: flags & 0x0002 != 0, reportsMediaFailure: flags & 0x0004 != 0, rootMetadata: metadata)
    }

    static func checkedExFATRegion(_ region: Data, sector: Int) -> Bool {
        guard region.count == sector * 12, region.prefix(3).elementsEqual([UInt8(0xeb), 0x76, 0x90]),
              region[3..<11].elementsEqual("EXFAT   ".utf8), region[11..<64].allSatisfy({ $0 == 0 }),
              region[510] == 0x55, region[511] == 0xaa,
              (1...8).allSatisfy({ region.little(($0 + 1) * sector - 4, as: UInt32.self) == 0xaa55_0000 })
        else { return false }
        let offset = 11 * sector
        let checksum = exFATBootChecksum(region, before: offset)
        return stride(from: offset, to: region.count, by: 4).allSatisfy { region.little($0, as: UInt32.self) == checksum }
    }

    static func exFATBootChecksum(_ region: Data, before end: Int) -> UInt32 {
        var checksum: UInt32 = 0
        for index in 0..<end where index != 106 && index != 107 && index != 112 {
            checksum = ((checksum >> 1) | (checksum << 31)) &+ UInt32(region[index])
        }
        return checksum
    }

    /// The alternate header binds the geometry. Its dynamic counters can lag
    /// the primary header, which provides the free-space figure displayed here.
    private static func hfsVolumeHeader(in range: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> HFSVolumeHeader? {
        let size = range.upperBound - range.lowerBound
        guard size >= 4_096 else { return nil }
        let header = try read(range.lowerBound + 1_024, 512)
        let format: HFSVolumeHeader.Format
        switch header.big(0, as: UInt32.self) {
        case 0x482b_0004: format = .hfsPlus
        case 0x4858_0005: format = .hfsX
        default: return nil
        }
        let blockBytes = UInt64(header.big(40, as: UInt32.self)), blocks = UInt64(header.big(44, as: UInt32.self))
        let free = UInt64(header.big(48, as: UInt32.self)), journalInfo = UInt64(header.big(12, as: UInt32.self))
        let journal = header.big(4, as: UInt32.self) & (1 << 13) != 0
        guard blockBytes >= 512, blockBytes.nonzeroBitCount == 1, blocks > 1,
              blocks == size / blockBytes, free < blocks, !journal || (1..<blocks).contains(journalInfo) else { return nil }
        let alternate = try read(range.upperBound - 1_024, 512)
        guard alternate[0..<4].elementsEqual(header[0..<4]), alternate[40..<48].elementsEqual(header[40..<48]) else { return nil }
        var comparison: HFSVolumeHeader.CatalogComparison? = nil
        if format == .hfsX, header[272..<296].elementsEqual(alternate[272..<296]) {
            do { comparison = try hfsCatalogComparison(header, in: range, blockBytes: blockBytes, blocks: blocks, read: read) }
            catch Failure.unsupportedImageEncoding { comparison = nil }
        }
        let catalog: HFSVolumeHeader.CheckedCatalog?
        if !journal, header[8..<12].elementsEqual("Trv1".utf8) || header[8..<12].elementsEqual("Trv2".utf8),
           let checked = try HFSImageVolume.inspectLabel(in: range, read: read) {
            catalog = .init(volumeLabel: checked.name, fileCount: checked.fileCount)
        } else { catalog = nil }
        return .init(format: format, blockBytes: Int(blockBytes), capacity: blockBytes * blocks,
                     reportedFreeBytes: blockBytes * free, reportsJournal: journal, catalogComparison: comparison,
                     checkedCatalog: catalog)
    }

    /// Inspect the HFSX catalog header and its offset table. No catalog records
    /// or other extents are followed.
    private static func hfsCatalogComparison(_ header: Data, in range: Range<UInt64>, blockBytes: UInt64, blocks: UInt64,
        read: (UInt64, Int) throws -> Data) throws -> HFSVolumeHeader.CatalogComparison? {
        let logicalSize = header.big(272, as: UInt64.self)
        let allocated = UInt64(header.big(284, as: UInt32.self))
        let first = UInt64(header.big(288, as: UInt32.self)), extent = UInt64(header.big(292, as: UInt32.self))
        guard allocated > 0, allocated < blocks, first > 0, first < blocks, extent > 0, extent <= allocated,
              extent < blocks - first, logicalSize >= 4_096, logicalSize <= allocated * blockBytes,
              first * blockBytes >= 1_536, extent * blockBytes >= 4_096 else { return nil }
        let start = range.lowerBound + first * blockBytes
        let record = try read(start, 56)
        let node = UInt64(record.big(32, as: UInt16.self)), total = UInt64(record.big(36, as: UInt32.self))
        let root = UInt64(record.big(16, as: UInt32.self))
        let firstLeaf = UInt64(record.big(24, as: UInt32.self)), lastLeaf = UInt64(record.big(28, as: UInt32.self))
        guard record.big(4, as: UInt32.self) == 0, record[8] == 1, record[9] == 0, record.big(10, as: UInt16.self) == 3,
              (4_096...32_768).contains(node), node.nonzeroBitCount == 1, node <= extent * blockBytes, total > 1,
              total <= logicalSize / node, UInt64(record.big(40, as: UInt32.self)) < total, UInt64(record.big(0, as: UInt32.self)) < total,
              (1..<total).contains(root), (1..<total).contains(firstLeaf), (1..<total).contains(lastLeaf),
              record.big(14, as: UInt16.self) > 0, record.big(20, as: UInt32.self) > 0,
              record.big(34, as: UInt16.self) == 516, record[50] == 0,
              record.big(52, as: UInt32.self) & 2 != 0 else { return nil }
        let offsets = try read(start + node - 8, 8)
        guard offsets.big(0, as: UInt16.self) == UInt16(node - 8), offsets.big(2, as: UInt16.self) == 248,
              offsets.big(4, as: UInt16.self) == 120, offsets.big(6, as: UInt16.self) == 14 else { return nil }
        switch record[51] {
        case 0xbc: return .caseSensitive
        case 0xcf: return .caseInsensitive
        default: return nil
        }
    }

    /// Geometry from one primary ext4 superblock with a valid metadata checksum.
    private static func ext4Superblock(in range: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> Ext4Superblock? {
        let extent = range.upperBound - range.lowerBound
        guard extent >= 1 << 20 else { return nil }
        let body = try read(range.lowerBound + 1_024, 1_024)
        let compatible = body.little(0x5c, as: UInt32.self), incompatible = body.little(0x60, as: UInt32.self)
        let readOnlyCompatible = body.little(0x64, as: UInt32.self), exponent = body.little(0x18, as: UInt32.self)
        guard body.little(0x38, as: UInt16.self) == 0xef53, body.little(0x4c, as: UInt32.self) == 1,
              body.little(0x5a, as: UInt16.self) == 0, body[0x175] == 1, incompatible & 0x40 != 0,
              readOnlyCompatible & 0x0400 != 0, readOnlyCompatible & 0x0200 == 0, exponent <= 6,
              body.little(0x1c, as: UInt32.self) == exponent else { return nil }

        guard body.little(0x3fc, as: UInt32.self) == Ext4Checksum.compute(body.prefix(0x3fc)) else { return nil }

        let block: UInt64 = 1 << (10 + exponent), first = UInt64(body.little(0x14, as: UInt32.self))
        let perGroup = UInt64(body.little(0x20, as: UInt32.self)), inodesPerGroup = UInt64(body.little(0x28, as: UInt32.self))
        let inodes = UInt64(body.little(0, as: UInt32.self)), freeInodes = UInt64(body.little(0x10, as: UInt32.self))
        let inodeBytes = UInt64(body.little(0x58, as: UInt16.self))
        let uses64Bit = incompatible & 0x80 != 0
        let descriptorBytes = UInt64(body.little(0xfe, as: UInt16.self))
        guard first == (exponent == 0 ? 1 : 0), (1...block * 8).contains(perGroup),
              body.little(0x24, as: UInt32.self) == perGroup, (1...block * 8).contains(inodesPerGroup),
              (128...block).contains(inodeBytes), inodeBytes.nonzeroBitCount == 1, freeInodes <= inodes,
              !uses64Bit || ((64...block).contains(descriptorBytes) && descriptorBytes.nonzeroBitCount == 1) else { return nil }
        func count(low: Int, high: Int) -> UInt64 {
            UInt64(body.little(low, as: UInt32.self)) | (uses64Bit ? UInt64(body.little(high, as: UInt32.self)) << 32 : 0)
        }
        let blocks = count(low: 0x4, high: 0x150), free = count(low: 0xc, high: 0x158)
        guard blocks > first, blocks <= extent / block, free <= blocks - first,
              count(low: 0x8, high: 0x154) < blocks else { return nil }
        let groups = (blocks - first - 1) / perGroup + 1
        guard inodes % inodesPerGroup == 0, groups == inodes / inodesPerGroup else { return nil }
        let label = body.utf8VolumeLabel(in: 0x78..<0x88)
        return .init(volumeLabel: label, uuid: body.wireUUID(at: 0x68), blockBytes: Int(block),
                     capacity: blocks * block, reportedFreeBytes: free * block,
                     reportsJournal: compatible & 4 != 0, reportsErrors: body.little(0x3a, as: UInt16.self) & 2 != 0,
                     needsJournalRecovery: incompatible & 4 != 0, markedReadOnly: readOnlyCompatible & 0x1000 != 0)
    }

    private static let partitionTypes: [Data: PartitionKind] = [
        Data([0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b]): .efi,
        Data([0xef, 0x57, 0x34, 0x7c, 0x00, 0x00, 0xaa, 0x11, 0xaa, 0x11, 0x00, 0x30, 0x65, 0x43, 0xec, 0xac]): .apfs,
        Data([0x00, 0x53, 0x46, 0x48, 0x00, 0x00, 0xaa, 0x11, 0xaa, 0x11, 0x00, 0x30, 0x65, 0x43, 0xec, 0xac]): .macOSExtended,
        Data([0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7]): .basicData,
        Data([0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4]): .linuxData,
    ]

    struct APFSVolumeLabelBlock: Equatable, Sendable {
        let offset: UInt64
        let bytes: Data

        func rename(to label: String, at time: Date) throws -> DiskImageCopyLayout.Replacement {
            guard BlankDiskImageOptions.normalizedVolumeLabel(label, for: .volumeAPFS) == label,
                  let timestamp = UInt64(exactly: (time.timeIntervalSince1970 * 1_000_000_000).rounded(.down)),
                  timestamp >= bytes.little(256, as: UInt64.self),
                  timestamp >= bytes.little(352, as: UInt64.self) else { throw Failure.unsupported }
            var revised = bytes
            func write(_ value: UInt64, at offset: Int) {
                var little = value.littleEndian
                withUnsafeBytes(of: &little) { revised.replaceSubrange(offset..<(offset + 8), with: $0) }
            }
            // APFS keeps eight 48-byte modification records, newest first.
            revised.replaceSubrange(368..<704, with: bytes[320..<656])
            revised.resetBytes(in: 320..<368)
            let author = "Traverse image label 1".utf8
            revised.replaceSubrange(320..<(320 + author.count), with: author)
            write(timestamp, at: 256)
            write(timestamp, at: 352)
            write(bytes.little(16, as: UInt64.self), at: 360)
            revised.resetBytes(in: 704..<960)
            revised.replaceSubrange(704..<(704 + label.utf8.count), with: label.utf8)
            write(revised.apfsChecksum, at: 0)
            return .init(offset: offset, expecting: bytes, bytes: revised)
        }
    }

    static func checkedAPFSVolumeLabelBlock(in image: Self, partitionID: Int,
                                            read: (UInt64, Int) throws -> Data) throws -> APFSVolumeLabelBlock? {
        let fixedGUID = image.imageFormat == .fixedVHD && image.scheme == .guid && image.logicalSectorBytes == 512
        guard image.imageFormat == .raw || fixedGUID, let partition = image.partitions.first(where: { $0.id == partitionID }),
              image.canVerifyAPFSImage || image.canVerifyAPFSPartition(partition.id),
              let container = partition.apfsHeader, container.blockBytes == 4_096,
              let volumes = container.volumes, volumes.count == 1, let volume = volumes.first,
              volume.reportedSnapshots == 0, volume.name != nil, volume.space != nil else { return nil }
        var label: APFSVolumeLabelBlock?, budget = 2 << 20
        let resolved = try apfsHeader(in: partition.bytes, remaining: &budget, observeVolume: { offset, bytes in
            // A data volume label needs no sealed, dataless, rolling-key or read-only features.
            guard bytes.little(48, as: UInt64.self) == 0,
                  bytes.little(56, as: UInt64.self) & ~UInt64(0x09) == 0,
                  bytes.little(264, as: UInt64.self) == 1,
                  bytes[704..<960].contains(0) else { return }
            label = .init(offset: offset, bytes: bytes)
        }, read: read)
        guard resolved == container else { throw Failure.changed }
        return label
    }

    private static func apfsHeader(in range: Range<UInt64>, remaining: inout Int,
        observeVolume: ((UInt64, Data) -> Void)? = nil, read: (UInt64, Int) throws -> Data) throws -> Container? {
        let size = range.upperBound - range.lowerBound
        guard size >= 4_096 else { return nil }
        let prefix = try read(range.lowerBound, 48)
        guard prefix[32..<36].elementsEqual("NXSB".utf8), prefix.little(8, as: UInt64.self) == 1,
              prefix.little(24, as: UInt32.self) & 0xffff == 1 else { return nil }
        let block = UInt64(prefix.little(36, as: UInt32.self)), count = prefix.little(40, as: UInt64.self)
        guard (4_096...65_536).contains(block), block.nonzeroBitCount == 1, count > 0, count <= size / block else { return nil }
        let body = try read(range.lowerBound, Int(block))
        guard body.prefix(prefix.count) == prefix, body.little(0, as: UInt64.self) == body.apfsChecksum else { return nil }
        let checkpoint = try apfsCheckpoint(from: body, partitionStart: range.lowerBound, block: Int(block),
                                            blocks: count, remaining: &remaining, read: read)
        let volumes = try checkpoint.flatMap {
            try apfsVolumes(in: $0, partitionStart: range.lowerBound, block: Int(block), blocks: count,
                            remaining: &remaining, observeVolume: observeVolume, read: read)
        }
        return .init(blockBytes: Int(block), capacity: count * block, uuid: body.wireUUID(at: 72),
                     checkpoint: checkpoint?.observation, volumes: volumes,
                     hasSinglePhysicalStore: body.little(64, as: UInt64.self) == 2 && body[0x500..<0x510].allSatisfy { $0 == 0 })
    }

    private struct APFSCheckpoint {
        let observation: Container.Checkpoint
        let objectMap: UInt64
        let slots: [(index: Int, object: UInt64)]
    }

    private enum APFSCheckpointDescriptor {
        case map(transaction: UInt64, last: Bool)
        case header(start: Int, length: Int, checkpoint: APFSCheckpoint)
    }

    /// Apple File System Reference, `nx_superblock_t` and `checkpoint_map_phys_t`.
    /// Check a contiguous descriptor ring without resolving checkpoint data objects.
    private static func apfsCheckpoint(from primary: Data, partitionStart: UInt64, block: Int, blocks: UInt64,
        remaining: inout Int, read: (UInt64, Int) throws -> Data) throws -> APFSCheckpoint? {
        let descriptorCount = Int(primary.little(104, as: UInt32.self))
        let base = primary.little(112, as: UInt64.self)
        let id = primary.subdata(in: 72..<88)
        guard primary.little(56, as: UInt64.self) == 0, primary.little(64, as: UInt64.self) == 2,
              id.contains(where: { $0 != 0 }), (2...256).contains(descriptorCount),
              descriptorCount <= remaining / block, UInt64(descriptorCount) < blocks,
              base > 0, base <= blocks - UInt64(descriptorCount) else { return nil }
        let length = descriptorCount * block
        remaining -= length
        var descriptors: [APFSCheckpointDescriptor?] = []
        descriptors.reserveCapacity(descriptorCount)
        for index in 0..<descriptorCount {
            try Task.checkCancellation()
            let descriptor = try read(partitionStart + (base + UInt64(index)) * UInt64(block), block)
            descriptors.append(apfsDescriptor(descriptor, index: index, ringBase: base, ringCount: descriptorCount, primary: primary))
        }
        var newest: APFSCheckpoint?, ambiguous = false
        for (index, descriptor) in descriptors.enumerated() {
            guard case .header(let start, let length, let candidate) = descriptor,
                  (start + length - 1) % descriptorCount == index else { continue }
            let hasAllMaps = (0..<(length - 1)).allSatisfy { offset in
                if case .map(let transaction, let last) = descriptors[(start + offset) % descriptorCount] {
                    return transaction == candidate.observation.transaction && last == (offset == length - 2)
                }
                return false
            }
            guard hasAllMaps else { continue }
            if candidate.observation.transaction == newest?.observation.transaction { ambiguous = true }
            else if newest.map({ candidate.observation.transaction > $0.observation.transaction }) ?? true {
                newest = candidate
                ambiguous = false
            }
        }
        return ambiguous ? nil : newest
    }

    private static func apfsDescriptor(_ bytes: Data, index: Int, ringBase: UInt64, ringCount: Int,
                                       primary: Data) -> APFSCheckpointDescriptor? {
        let transaction = bytes.little(16, as: UInt64.self)
        let kind = bytes.little(24, as: UInt32.self)
        guard transaction > 0, kind == 0x8000_0001 || kind == 0x4000_000c,
              bytes.little(28, as: UInt32.self) == 0, bytes.little(0, as: UInt64.self) == bytes.apfsChecksum else { return nil }
        if kind == 0x4000_000c {
            let flags = bytes.little(32, as: UInt32.self)
            let count = Int(bytes.little(36, as: UInt32.self))
            guard bytes.little(8, as: UInt64.self) == ringBase + UInt64(index), flags <= 1,
                  (1...((bytes.count - 40) / 40)).contains(count) else { return nil }
            return .map(transaction: transaction, last: flags == 1)
        }
        let start = Int(bytes.little(136, as: UInt32.self)), length = Int(bytes.little(140, as: UInt32.self))
        let slots = Int(bytes.little(180, as: UInt32.self))
        guard bytes.little(8, as: UInt64.self) == 1, bytes[32..<48] == primary[32..<48],
              bytes[56..<88] == primary[56..<88], bytes[0x500..<0x510] == primary[0x500..<0x510], bytes[104..<108] == primary[104..<108],
              bytes[112..<120] == primary[112..<120],
              (0..<ringCount).contains(start), (2...ringCount).contains(length), (1...100).contains(slots),
              Int(bytes.little(128, as: UInt32.self)) == (index + 1) % ringCount else { return nil }
        let references = (0..<100).compactMap { slot -> (index: Int, object: UInt64)? in
            let object = bytes.little(184 + 8 * slot, as: UInt64.self)
            return object == 0 ? nil : (slot, object)
        }
        guard references.allSatisfy({ $0.index < slots }), Set(references.map(\.object)).count == references.count else { return nil }
        return .header(start: start, length: length, checkpoint: APFSCheckpoint(
            observation: .init(transaction: transaction, volumeReferences: references.count),
            objectMap: bytes.little(160, as: UInt64.self), slots: references))
    }

    private struct APFSObjectMapRecord {
        let transaction: UInt64
        let flags: UInt32
        let size: UInt32
        let address: UInt64
    }

    /// Bind volume superblocks to the latest checked checkpoint through its physical object map.
    private static func apfsVolumes(in checkpoint: APFSCheckpoint, partitionStart: UInt64, block: Int, blocks: UInt64,
        remaining: inout Int, observeVolume: ((UInt64, Data) -> Void)?, read: (UInt64, Int) throws -> Data) throws -> [Container.Volume]? {
        guard !checkpoint.slots.isEmpty else { return [] }
        let volumeCount = checkpoint.slots.count
        guard volumeCount <= 8, volumeCount + 2 <= remaining / block else { return nil }
        var seen = Set<UInt64>()
        func at(_ address: UInt64) throws -> Data? {
            try Task.checkCancellation()
            guard address > 0, address < blocks, remaining >= block, seen.insert(address).inserted else { return nil }
            remaining -= block
            return try read(partitionStart + address * UInt64(block), block)
        }
        func validates(_ data: Data, object: UInt64, type: UInt32, subtype: UInt32) -> Bool {
            data.little(8, as: UInt64.self) == object && data.little(24, as: UInt32.self) == type
                && data.little(28, as: UInt32.self) == subtype && data.little(0, as: UInt64.self) == data.apfsChecksum
        }
        guard let map = try at(checkpoint.objectMap) else { return nil }
        let mapTransaction = map.little(16, as: UInt64.self), treeAddress = map.little(48, as: UInt64.self)
        guard validates(map, object: checkpoint.objectMap, type: 0x4000_000b, subtype: 0),
              mapTransaction > 0, mapTransaction <= checkpoint.observation.transaction,
              map.little(32, as: UInt32.self) <= 1, map.little(40, as: UInt32.self) == 0x4000_0002,
              map.little(72, as: UInt64.self) == 0, map.little(80, as: UInt64.self) == 0,
              let tree = try at(treeAddress) else { return nil }
        let treeTransaction = tree.little(16, as: UInt64.self)
        let maximumNodes = min(64, 1 + remaining / block - volumeCount)
        guard validates(tree, object: treeAddress, type: 0x4000_0002, subtype: 11),
              treeTransaction > 0, treeTransaction <= mapTransaction,
              let mapped = try apfsVolumeRecords(in: tree, transaction: treeTransaction,
                wanted: Set(checkpoint.slots.map(\.object)), maximumNodes: maximumNodes, readChild: { address in
                    guard let node = try at(address), validates(node, object: address, type: 0x4000_0003, subtype: 11) else { return nil }
                    return node
                })
        else { return nil }
        var volumes: [Container.Volume] = []
        for slot in checkpoint.slots {
            guard let entry = mapped[slot.object], entry.flags == 0, entry.size == UInt32(block),
                  let volume = try at(entry.address) else { return nil }
            guard validates(volume, object: slot.object, type: 13, subtype: 0),
                  volume.little(16, as: UInt64.self) == entry.transaction, volume[32..<36].elementsEqual("APSB".utf8),
                  volume.little(36, as: UInt32.self) == UInt32(slot.index), let uuid = volume.wireUUID(at: 240)
            else { return nil }
            let encoded = volume[704..<960]
            let name: String? = encoded.firstIndex(of: 0).flatMap { String(bytes: encoded[..<$0], encoding: .utf8) }.flatMap { name in
                name.isEmpty || name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? nil : name
            }
            let caseSensitive = volume.little(56, as: UInt64.self) & 1 == 0
            let reserve = volume.little(72, as: UInt64.self), quota = volume.little(80, as: UInt64.self)
            let allocated = volume.little(88, as: UInt64.self), blockBytes = UInt64(block)
            let role = Container.Volume.Role(volume.little(964, as: UInt16.self))
            let grouped = volume.little(40, as: UInt64.self) & 0x10 != 0 && (role == .system || role == .data)
            let volumeGroup = grouped ? volume.wireUUID(at: 1_008) : nil
            let space: Container.Volume.Space? = if reserve <= blocks, quota <= blocks, allocated <= blocks, quota == 0 || reserve <= quota {
                .init(allocatedBytes: allocated * blockBytes, reserveBytes: reserve * blockBytes, quotaBytes: quota * blockBytes)
            } else { nil }
            observeVolume?(partitionStart + entry.address * blockBytes, volume)
            volumes.append(.init(id: slot.index, name: name, uuid: uuid, role: role, volumeGroup: volumeGroup, caseSensitive: caseSensitive,
                encryptionFlags: .init(volume.little(264, as: UInt64.self)),
                reportedFiles: volume.little(184, as: UInt64.self), reportedSnapshots: volume.little(216, as: UInt64.self), space: space))
        }
        return volumes
    }

    private struct APFSObjectMapKey: Comparable {
        let object: UInt64
        let transaction: UInt64

        static func < (left: Self, right: Self) -> Bool {
            (left.object, left.transaction) < (right.object, right.transaction)
        }
    }

    /// Apple File System Reference, physical fixed-width B-tree and omap_key_t.
    /// Walk the bounded map in key order to resolve each requested object's latest record.
    private static func apfsVolumeRecords(in root: Data, transaction: UInt64, wanted: Set<UInt64>, maximumNodes: Int,
        readChild: (UInt64) throws -> Data?) throws -> [UInt64: APFSObjectMapRecord]? {
        let info = root.count - 40, level = Int(root.little(34, as: UInt16.self))
        let flags = root.little(info, as: UInt32.self)
        let keyCount = root.little(info + 24, as: UInt64.self), nodeCount = root.little(info + 32, as: UInt64.self)
        guard level <= 4, maximumNodes >= 1, (1...UInt64(maximumNodes)).contains(nodeCount),
              (1...nodeCount * UInt64(root.count / 36)).contains(keyCount),
              flags == 0x10 || flags == 0x12, root.little(info + 4, as: UInt32.self) == UInt32(root.count),
              root.little(info + 8, as: UInt32.self) == 16, root.little(info + 12, as: UInt32.self) == 16
        else { return nil }
        var priorLeaf = APFSObjectMapKey(object: 0, transaction: 0)
        var visited: UInt64 = 0, leafKeys: UInt64 = 0
        var records: [UInt64: APFSObjectMapRecord] = [:]

        func walk(_ node: Data, level: Int, newestTransaction: UInt64, firstExpected: APFSObjectMapKey? = nil) throws -> Bool {
            try Task.checkCancellation()
            let isRoot = firstExpected == nil, isLeaf = level == 0
            let version = node.little(16, as: UInt64.self)
            let expectedFlags: UInt16 = 4 + (isRoot ? 1 : 0) + (isLeaf ? 2 : 0)
            guard visited < nodeCount, version > 0, version <= newestTransaction,
                  node.little(32, as: UInt16.self) == expectedFlags, node.little(34, as: UInt16.self) == UInt16(level),
                  let entries = apfsMapEntries(in: node, transaction: version, root: isRoot, leaf: isLeaf),
                  firstExpected.map({ entries.first?.key == $0 }) != false else { return false }
            visited += 1
            for entry in entries {
                let offset = entry.value
                if isLeaf {
                    guard leafKeys < keyCount, priorLeaf < entry.key else { return false }
                    priorLeaf = entry.key
                    leafKeys += 1
                    if wanted.contains(entry.key.object) {
                        records[entry.key.object] = .init(transaction: entry.key.transaction,
                            flags: node.little(offset, as: UInt32.self), size: node.little(offset + 4, as: UInt32.self),
                            address: node.little(offset + 8, as: UInt64.self))
                    }
                } else {
                    guard visited < nodeCount, let child = try readChild(node.little(offset, as: UInt64.self)),
                          try walk(child, level: level - 1, newestTransaction: version, firstExpected: entry.key)
                    else { return false }
                }
            }
            return true
        }
        guard try walk(root, level: level, newestTransaction: transaction), visited == nodeCount, leafKeys == keyCount else { return nil }
        return records
    }

    private static func apfsMapEntries(in node: Data, transaction: UInt64, root: Bool, leaf: Bool)
        -> [(key: APFSObjectMapKey, value: Int)]? {
        let end = node.count - (root ? 40 : 0), count = Int(node.little(36, as: UInt32.self))
        let table = 56 + Int(node.little(40, as: UInt16.self)), tableLength = Int(node.little(42, as: UInt16.self))
        let keys = table + tableLength, free = keys + Int(node.little(44, as: UInt16.self))
        let values = free + Int(node.little(46, as: UInt16.self)), valueSize = leaf ? 16 : 8
        guard (1...(end - 56) / (4 + 16 + valueSize)).contains(count), tableLength >= count * 4, values <= end else { return nil }
        var previous = APFSObjectMapKey(object: 0, transaction: 0)
        var keyRanges: [Range<Int>] = [], valueRanges: [Range<Int>] = []
        var entries: [(APFSObjectMapKey, Int)] = []
        entries.reserveCapacity(count)
        for slot in 0..<count {
            let item = table + 4 * slot
            let key = keys + Int(node.little(item, as: UInt16.self)), value = end - Int(node.little(item + 2, as: UInt16.self))
            guard key + 16 <= free, value >= values, value + valueSize <= end else { return nil }
            keyRanges.append(key..<(key + 16))
            valueRanges.append(value..<(value + valueSize))
            let record = APFSObjectMapKey(object: node.little(key, as: UInt64.self), transaction: node.little(key + 8, as: UInt64.self))
            guard record.object > 0, record.transaction > 0, record.transaction <= transaction, previous < record else { return nil }
            previous = record
            entries.append((record, value))
        }
        func disjoint(_ ranges: [Range<Int>]) -> Bool {
            let ordered = ranges.sorted { $0.lowerBound < $1.lowerBound }
            return zip(ordered, ordered.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound }
        }
        return disjoint(keyRanges) && disjoint(valueRanges) ? entries : nil
    }

    static func read(_ fd: Int32, offset: UInt64, length: Int) throws -> Data {
        var result = Data(count: length)
        var consumed = 0
        while consumed < length {
            try Task.checkCancellation()
            let amount = result.withUnsafeMutableBytes { buffer in
                pread(fd, buffer.baseAddress?.advanced(by: consumed), length - consumed, off_t(offset) + off_t(consumed))
            }
            if amount < 0, errno == EINTR { continue }
            guard amount > 0 else { throw Failure.changed }
            consumed += amount
        }
        return result
    }
}

private extension Data {
    mutating func writeLittle<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) {
            replaceSubrange(offset..<(offset + $0.count), with: $0)
        }
    }

    mutating func updateProtectiveEnd(_ lastLBA: UInt64, entry: Int) {
        let track = lastLBA / 63, cylinder = track / 255
        let endCHS: [UInt8] = cylinder > 1023 ? [0xff, 0xff, 0xff]
            : [UInt8(track % 255), UInt8((lastLBA % 63 + 1) | (cylinder >> 2 & 0xc0)), UInt8(truncatingIfNeeded: cylinder)]
        replaceSubrange((entry + 5)..<(entry + 8), with: endCHS)
        writeLittle(UInt32(clamping: lastLBA), at: entry + 12)
    }

    mutating func updateGUIDHeaderCRC() {
        writeLittle(UInt32(0), at: 16)
        writeLittle(prefix(92).crc, at: 16)
    }

    func guid(at offset: Int) -> UUID? {
        let bytes = self[offset..<(offset + 16)]
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        let ordered = [3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)
        let network = Data(ordered.map { bytes[offset + $0] })
        return network.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    func partitionName(at offset: Int) -> String? {
        let end = stride(from: offset, to: offset + 72, by: 2).first { little($0, as: UInt16.self) == 0 } ?? offset + 72
        guard end > offset, let name = String(data: self[offset..<end], encoding: .utf16LittleEndian),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
        else { return nil }
        return name
    }

    func utf8VolumeLabel(in range: Range<Int>) -> String? {
        let bytes = self[range].prefix { $0 != 0 }
        guard let label = String(bytes: bytes, encoding: .utf8),
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              })
        else { return nil }
        return label
    }

    func wireUUID(at offset: Int) -> UUID? {
        guard self[offset..<(offset + 16)].contains(where: { $0 != 0 }) else { return nil }
        return withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: offset, as: uuid_t.self)) }
    }

    func little<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    func big<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    var crc: UInt32 {
        withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(count))) }
    }

}

extension Data {
    var apfsChecksum: UInt64 {
        let modulus: UInt64 = 0xffff_ffff
        var first: UInt64 = 0, second: UInt64 = 0
        for offset in stride(from: 8, to: count, by: 4) {
            first = (first + UInt64(little(offset, as: UInt32.self))) % modulus
            second = (second + first) % modulus
        }
        let low = modulus - ((first + second) % modulus)
        let high = modulus - ((first + low) % modulus)
        return high << 32 | low
    }
}
