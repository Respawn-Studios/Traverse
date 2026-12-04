import CryptoKit
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
import zlib

/// A checked on-disk partition map. It has no attachment or format authority.

extension RawDiskImageLayout {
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

        let table: PartitionAddition.Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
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
        let table: PartitionAddition.Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        public var isFixedVHD: Bool { fixedVHD != nil }
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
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

    static func isZeroFilled(_ extent: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> Bool {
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

    static func checkedReadOnlyDMGPartitionTable(fileBytes: UInt64, read: UDIFDiskImage.Read)
        throws -> (PartitionAddition.Table, PartitionAddition.CheckedReadOnlyDMG) {
        try withoutActuallyEscaping(read) { source in
            try checkedReadOnlyDMGSource(fileBytes: fileBytes, read: source) { capacity, guest in
                let image = try checkedGUIDImage(byteCount: capacity, read: guest)
                guard image.sector == 512 else { throw Failure.unsupported }
                return .guid(image)
            }
        }
    }

    static func checkedReadOnlyDMGSource<Layout>(fileBytes: UInt64, read: @escaping UDIFDiskImage.Read,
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

    func apfsVerificationExtent(partitionID: Int?) -> Range<UInt64>? {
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

    func verifyUDIFAPFS(inputBytes: UInt64, extent: Range<UInt64>, in scratch: URL,
                                excluding roots: [URL], read: UDIFDiskImage.Read) throws -> Bool {
        guard let evidence = udifVerification,
              var image = try UDIFDiskImage.open(fileBytes: inputBytes, checkingContiguousPayload: true,
                checkingCompressedPayload: true, read: read),
              image.byteCount == byteCount, UDIFVerification(image) == evidence else { throw Failure.changed }
        return try Self.verifyUDIFAPFS(&image, extent: extent, in: scratch, excluding: roots, check: { try Task.checkCancellation() }, read: read)
    }

    static func verifyUDIFAPFS(_ image: inout UDIFDiskImage, extent: Range<UInt64>, in scratch: URL,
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

    func wrapped(as format: ImageFormat, fixedVHDIdentifier: UUID? = nil, verification: UDIFVerification? = nil) -> Self {
        .init(byteCount: byteCount, imageFormat: format, scheme: scheme, logicalSectorBytes: logicalSectorBytes, partitions: partitions,
              diskGUID: diskGUID, guidUsableBytes: guidUsableBytes, fixedVHDIdentifier: fixedVHDIdentifier, opticalVolume: opticalVolume,
              hasUnverifiedEmbeddedMap: hasUnverifiedEmbeddedMap, hasUnverifiedExtendedPartition: hasUnverifiedExtendedPartition,
              extendedMBRContainer: extendedMBRContainer, udifVerification: verification)
    }

    static func readImageLayout(byteCount: UInt64, checkingOpticalVolume: Bool,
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
                     hasUnverifiedEmbeddedMap: unverified, hasUnverifiedExtendedPartition: map?.hasUnverifiedExtendedPartition == true,
                     extendedMBRContainer: map?.extendedMBRContainer)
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

    static func checkedISO9660Primary(_ bytes: Data, descriptorEnd: UInt64, byteCount: UInt64) throws -> ISO9660Volume {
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

    struct Header {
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

    static func hasProtectiveMBR(_ mbr: Data, lastLBA: UInt64) -> Bool {
        guard mbr[510] == 0x55, mbr[511] == 0xaa else { return false }
        let used = stride(from: 446, through: 494, by: 16).filter { mbr[$0 + 4] != 0 }
        guard used.count == 1, let protective = used.first else { return false }
        return mbr[protective + 4] == 0xee && mbr.little(protective + 8, as: UInt32.self) == 1
            && mbr.little(protective + 12, as: UInt32.self) == UInt32(clamping: lastLBA)
    }

    /// Apple Driver Descriptor and uniform Apple partition records. Older
    /// optical maps with mixed block sizes have a different addressing scheme.
    static func readAppleMap(_ descriptor: Data, byteCount: UInt64,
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

    static func readVolumeOnly(_ boot: Data, byteCount: UInt64, sectorSizes: [Int],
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

    static func requireNoPartitionEntries(in boot: Data) throws {
        // A copied volume must occupy the complete image with no competing MBR interpretation.
        for offset in stride(from: 446, through: 494, by: 16) {
            if (boot[offset] == 0 || boot[offset] == 0x80), boot[offset + 4] != 0,
               boot.little(offset + 8, as: UInt32.self) > 0, boot.little(offset + 12, as: UInt32.self) > 0 {
                throw Failure.invalidLayout
            }
        }
    }

    struct MBRPartition {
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
    static func logicalMBRPartitions(in container: MBRPartition, sector: UInt64,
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

    static func primaryMBREntries(_ mbr: Data) throws -> [MBRPartition] {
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

    static func readMBR(_ mbr: Data, byteCount: UInt64, sectorSizes: [Int],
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
            var extendedContainer: MBRExtendedContainer?
            if let container = extended.first {
                let logical: [MBRPartition]?
                do {
                    logical = extended.count == 1 ? try logicalMBRPartitions(in: container, sector: sector, read: read) : nil
                } catch Failure.unsupportedImageEncoding { logical = nil }
                if let logical {
                    decoded = (entries.filter { !$0.isExtended } + logical).sorted { $0.start < $1.start }
                    extendedContainer = .init(primarySlot: container.id, bytes: (container.start * sector)..<(container.end * sector))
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
                partitions: partitions, hasUnverifiedExtendedPartition: unverified, extendedMBRContainer: extendedContainer))
        }
        if candidates.isEmpty, !hasFAT, extended.isEmpty { throw Failure.unsupported }
        guard candidates.count == 1, let result = candidates.first else { throw Failure.invalidLayout }
        return result
    }

    static func ntfsBootRecord(in range: Range<UInt64>, sector: UInt64,
                                       read: (UInt64, Int) throws -> Data) throws -> NTFSBootRecord? {
        try inspectNTFS(in: range, sector: sector, read: read)?.boot
    }

    static func checkedNTFSVolumeLabel(in range: Range<UInt64>,
                                       read: (UInt64, Int) throws -> Data) throws -> NTFSVolumeLabel? {
        try inspectNTFS(in: range, sector: 512, checkingLabel: true, read: read)?.label
    }

    static func inspectNTFS(in range: Range<UInt64>, sector: UInt64, checkingLabel: Bool = false,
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

    static func ntfsVolumeMetadata(start: UInt64, dataBytes: UInt64, cluster: UInt64, mft: UInt64, mirror: UInt64,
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
        let offsets: [UInt64]
        let raw: Data
        let logical: Data
        let lengthOffset: Int
        let valueRange: Range<Int>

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

    struct NTFSFileRecord {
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

    static func fat16BootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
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

    static func fat16Allocation(at firstFAT: UInt64, mirror: UInt64?, media: UInt8, clusters: UInt64,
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

    static func fatBootLabel(_ boot: Data, signature: Int, at offset: Int) -> String? {
        let bytes = boot[offset..<(offset + 11)]
        guard boot[signature] == 0x29, bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
        let label = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " "))
        return label.isEmpty || label == "NO NAME" ? nil : label
    }

    static func fat32BootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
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
    static func fat32Allocation(at active: UInt64, mirror: UInt64?, media: UInt8, root: UInt64, clusters: UInt64,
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

    static func exFATBootRecord(in range: Range<UInt64>, sector: UInt64, remaining: inout Int,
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
    static func hfsVolumeHeader(in range: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> HFSVolumeHeader? {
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
    static func hfsCatalogComparison(_ header: Data, in range: Range<UInt64>, blockBytes: UInt64, blocks: UInt64,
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
    static func ext4Superblock(in range: Range<UInt64>, read: (UInt64, Int) throws -> Data) throws -> Ext4Superblock? {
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

    static let partitionTypes: [Data: PartitionKind] = [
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

    static func apfsHeader(in range: Range<UInt64>, remaining: inout Int,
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

    struct APFSCheckpoint {
        let observation: Container.Checkpoint
        let objectMap: UInt64
        let slots: [(index: Int, object: UInt64)]
    }

    enum APFSCheckpointDescriptor {
        case map(transaction: UInt64, last: Bool)
        case header(start: Int, length: Int, checkpoint: APFSCheckpoint)
    }

    /// Apple File System Reference, `nx_superblock_t` and `checkpoint_map_phys_t`.
    /// Check a contiguous descriptor ring without resolving checkpoint data objects.
    static func apfsCheckpoint(from primary: Data, partitionStart: UInt64, block: Int, blocks: UInt64,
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

    static func apfsDescriptor(_ bytes: Data, index: Int, ringBase: UInt64, ringCount: Int,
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

    struct APFSObjectMapRecord {
        let transaction: UInt64
        let flags: UInt32
        let size: UInt32
        let address: UInt64
    }

    /// Bind volume superblocks to the latest checked checkpoint through its physical object map.
    static func apfsVolumes(in checkpoint: APFSCheckpoint, partitionStart: UInt64, block: Int, blocks: UInt64,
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

    struct APFSObjectMapKey: Comparable {
        let object: UInt64
        let transaction: UInt64

        static func < (left: Self, right: Self) -> Bool {
            (left.object, left.transaction) < (right.object, right.transaction)
        }
    }

    /// Apple File System Reference, physical fixed-width B-tree and omap_key_t.
    /// Walk the bounded map in key order to resolve each requested object's latest record.
    static func apfsVolumeRecords(in root: Data, transaction: UInt64, wanted: Set<UInt64>, maximumNodes: Int,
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

    static func apfsMapEntries(in node: Data, transaction: UInt64, root: Bool, leaf: Bool)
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
