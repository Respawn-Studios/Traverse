import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct PartitionResize: Sendable {
        public enum Format: Equatable, Sendable { case fat16, fat32, exFAT, ext4 }

        public struct Choice: Sendable {
            public let partition: Partition
            public let sizesMiB: ClosedRange<Int>
            public var fileCount: Int? { source.fileCount }
            public var formatName: String {
                switch source.format {
                case .fat16: "FAT16"
                case .fat32: "FAT32"
                case .exFAT: "exFAT"
                case .ext4: "ext4"
                }
            }
            fileprivate let source: PartitionVolumeResizeSource
        }

        fileprivate let table: PartitionAddition.Table
        fileprivate let fixedVHD: DetachedFixedVHD?
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        let direction: ExFATVolumeResize.Direction
        public let choices: [Choice]
        public var scheme: Scheme { table.layout.scheme }
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var sourceIsDMG: Bool { readOnlyDMG != nil }

        public func prepareCopy(of row: FileEntry, partition id: Int, sizeMiB: Int, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            let originalLayout = table.layout
            let suffix = row.url.pathExtension.lowercased()
            guard row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? originalLayout.byteCount),
                  (suffix == "vhd") == isFixedVHD, (mapped != nil) == MappedGUIDImage.supports(row),
                  mapped.map({ $0.fileExtension == suffix }) != false,
                  sourceIsDMG == supportsReadOnlyDMGPartitionEdit(row),
                  let selected = choices.first(where: { $0.partition.id == id }), selected.sizesMiB.contains(sizeMiB),
                  supportsPartitionResize(row, format: selected.source.format, direction: direction)
            else { throw FileOperationFailure.invalidRequest }
            let bytes = UInt64(sizeMiB) << 20
            let original = selected.partition.bytes
            let end = original.lowerBound + bytes
            let sector = table.resizeSector
            let map = try table.resizing(selected.partition, endingAt: end)

            @Sendable func verifyOutput(_ byteCount: UInt64, reading read: (UInt64, Int) throws -> Data) throws {
                let output = try checkedPartitionTable(byteCount: byteCount, read: read).layout
                try PartitionAddition.requireUnchangedLayout(output, except: id, in: originalLayout)
                guard let partition = output.partitions.first(where: { $0.id == id }),
                      partition.kind == selected.partition.kind, partition.guidEntry == selected.partition.guidEntry,
                      partition.bytes == original.lowerBound..<end,
                      try map.allSatisfy({ try read($0.offset, $0.bytes.count) == $0.bytes }),
                      try selected.source.preservesVolume(in: partition, sector: sector, direction: direction, read: read)
                else { throw Failure.invalidLayout }
            }

            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table, observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                checkingOutput: { fd, count, check in
                    try verifyOutput(fixedVHD?.capacity ?? count) { offset, length in
                        try check()
                        return try read(fd, offset: offset, length: length)
                    }
                }) { readSource, _ in
                    guard try PartitionVolumeResizeSource.read(selected.partition, format: selected.source.format,
                        sector: sector, direction: direction, read: readSource) == selected.source
                    else { throw FileOperationFailure.sourceChanged }
                    let volume = try selected.source.projection(to: bytes, at: original.lowerBound, direction: direction) { offset, length in
                        try readSource(original.lowerBound + offset, length)
                    }
                    guard readOnlyDMG == nil || volume.relocating == nil else { throw FileOperationFailure.unsupported }
                    let volumeChange = DiskImageCopyLayout.PartitionVolumeResize(format: selected.source.format.copyLayoutFormat,
                        table: scheme == .guid ? .guid : .primaryMBR, sector: UInt64(sector), original: original, end: end,
                        relocating: volume.relocating)
                    let layout = DiskImageCopyLayout(range: 0..<originalLayout.byteCount,
                        replacements: (map + volume.patches).sorted { $0.offset < $1.offset },
                        partitionSource: .resizePartition(volumeChange))
                    try verifyOutput(originalLayout.byteCount) { offset, length in
                        try layout.readProjection(at: offset, count: length, readingSource: readSource)
                    }
                    return layout
                }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsPartitionResize(_ row: FileEntry, format: PartitionResize.Format? = nil,
                                               direction: ExFATVolumeResize.Direction? = nil) -> Bool {
        let minimum = Int64((format == .fat16 ? 4 : format == .ext4 ? 64 : 65) << 20)
        if let direction {
            if supportsReadOnlyDMGPartitionEdit(row) {
                // These growth paths can retain guest blocks at their original offsets.
                return direction == .shrink || format == .fat16 || format == .ext4
            }
            if MappedGUIDImage.supports(row) { return row.byteCount.map { $0 <= (1 << 30) + 512 } == true }
            if supports(row), row.url.pathExtension.lowercased() == "vhd" {
                return row.byteCount.map { (minimum + 512...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
            }
        }
        return supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (minimum...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectPartitionResize(_ row: FileEntry, format: PartitionResize.Format,
        direction: ExFATVolumeResize.Direction, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PartitionResize {
        try await inspectPartitionResize(row, formats: [format], direction: direction, excluding: roots, retaining: access)
    }

    @_spi(ApplicationOwnership)
    public static func inspectFATPartitionResize(_ row: FileEntry, direction: ExFATVolumeResize.Direction,
        excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> PartitionResize {
        try await inspectPartitionResize(row, formats: [.fat16, .fat32], direction: direction, excluding: roots, retaining: access)
    }

    private static func inspectPartitionResize(_ row: FileEntry, formats: [PartitionResize.Format],
        direction: ExFATVolumeResize.Direction, excluding roots: [URL], retaining access: (any Sendable)?)
        async throws -> PartitionResize {
        let supported = formats.filter { supportsPartitionResize(row, format: $0, direction: direction) }
        guard !supported.isEmpty else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            let fixedVHD = suffix == "vhd" ? try DetachedFixedVHD(fileBytes: count, read: readFile) : nil
            let mapped = if MappedGUIDImage.supports(row) {
                try MappedGUIDImage(extension: suffix, fileBytes: count, check: { try Task.checkCancellation() }, read: readFile)
            } else { nil as MappedGUIDImage? }
            let dmg = try supportsReadOnlyDMGPartitionEdit(row)
                ? checkedReadOnlyDMGCapacity(fileBytes: count, read: readFile) : nil
            let readOnlyDMG = dmg?.1
            var decoded = try readOnlyDMG?.reopen(fd, check: { try Task.checkCancellation() })
            let projection = mapped?.layout
            func readSource(_ offset: UInt64, _ length: Int) throws -> Data {
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: readFile) }
                if let projection { return try projection.readProjection(at: offset, count: length, readingSource: readFile) }
                if let bytes = try decoded?.readMetadata(at: offset, length: length, read: readFile) { return bytes }
                return try readFile(offset, length)
            }
            let table: PartitionAddition.Table = if let dmg { .guid(dmg.0) }
                else { try checkedPartitionTable(byteCount: fixedVHD?.capacity ?? mapped?.capacity ?? count, read: readSource) }
            if let virtualSector = mapped?.logicalSectorBytes ?? (fixedVHD == nil ? nil : UInt64(512)) {
                guard let sector = table.layout.logicalSectorBytes,
                      virtualSector == UInt64(exactly: sector) else { throw Failure.unsupported }
            }
            let gaps = try table.resizeGaps()
            var choices: [PartitionResize.Choice] = []
            for partition in table.layout.partitions {
                guard let format = supported.first(where: { $0.admits(partition) }) else { continue }
                let gap = gaps.first { $0.lowerBound == partition.bytes.upperBound }
                if case .grow = direction, gap.map({ $0.count >= 1 << 20 }) != true { continue }
                do {
                    _ = try table.resizing(partition, endingAt: partition.bytes.upperBound)
                    let volume = try PartitionVolumeResizeSource.read(partition, format: format, sector: table.resizeSector,
                        direction: direction, read: readSource)
                    let limit = gap.map { table.maximumResizeBytes(in: $0, for: partition) }
                    let sizes = try volume.sizes(direction: direction, maximumBytes: limit)
                    if let sizes {
                        choices.append(.init(partition: partition, sizesMiB: sizes, source: volume))
                    }
                } catch Failure.unsupported { continue }
                catch FileOperationFailure.unsupported { continue }
            }
            guard !choices.isEmpty else { throw Failure.unsupported }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG, direction: direction, choices: choices)
        }
    }
}

private extension RawDiskImageLayout.PartitionResize.Format {
    var copyLayoutFormat: DiskImageCopyLayout.PartitionVolumeResize.Format {
        switch self { case .fat16: .fat16; case .fat32: .fat32; case .exFAT: .exFAT; case .ext4: .ext4 }
    }

    func admits(_ partition: RawDiskImageLayout.Partition) -> Bool {
        switch self {
        case .fat16: return partition.fat16BootRecord != nil && [.basicData, .fat16].contains(partition.kind)
        case .fat32: return partition.fat32BootRecord != nil && [.basicData, .fat32].contains(partition.kind)
        case .exFAT: return partition.exFATBootRecord != nil && [.basicData, .fat32].contains(partition.kind)
        case .ext4: return partition.ext4Superblock != nil && partition.kind == .linuxData
        }
    }
}

private extension RawDiskImageLayout.PartitionAddition.Table {
    var resizeSector: Int { layout.logicalSectorBytes ?? 512 }

    func maximumResizeBytes(in gap: Range<UInt64>, for partition: RawDiskImageLayout.Partition) -> UInt64 {
        let bytes = gap.upperBound - partition.bytes.lowerBound
        guard case .primaryMBR(_, let map) = self, map[446 + (partition.id - 1) * 16 + 4] == 0x04 else { return bytes }
        return min(bytes, UInt64(UInt16.max) * 512)
    }

    func resizeGaps() throws -> [Range<UInt64>] {
        switch self {
        case .guid(let image):
            guard let gaps = image.geometry.guidUnallocatedRanges else { throw RawDiskImageLayout.Failure.unsupported }
            return gaps
        case .primaryMBR(let image, let sector):
            guard sector[..<440].allSatisfy({ $0 == 0 }), sector[444..<446].allSatisfy({ $0 == 0 }),
                  stride(from: 446, through: 494, by: 16).allSatisfy({ sector[$0] == 0 })
            else { throw RawDiskImageLayout.Failure.unsupported }
            return image.unallocatedRanges(in: 512..<image.byteCount)
        case .appleMap: throw RawDiskImageLayout.Failure.unsupported
        }
    }

    func resizing(_ partition: RawDiskImageLayout.Partition, endingAt end: UInt64) throws -> [DiskImageCopyLayout.Replacement] {
        switch self {
        case .guid(let image):
            return RawDiskImageLayout.PartitionAddition.resizingGUIDPartition(partition, to: end, in: image)
        case .primaryMBR(_, let sector):
            return [try DiskImageCopyLayout.resizePrimaryMBRPartition(partition.bytes, endingAt: end, slot: partition.id, in: sector)]
        case .appleMap: throw RawDiskImageLayout.Failure.unsupported
        }
    }
}

fileprivate enum PartitionVolumeResizeSource: Equatable, Sendable {
    typealias Layout = RawDiskImageLayout
    typealias Direction = Layout.ExFATVolumeResize.Direction
    typealias Format = Layout.PartitionResize.Format
    typealias Read = (UInt64, Int) throws -> Data
    case fat16(FAT16ResizeSource), fat32(FAT32ResizeSource), exFAT(ExFATResizeSource), ext4(Ext4ImageVolume.SingleGroup)

    var format: Format {
        switch self { case .fat16: .fat16; case .fat32: .fat32; case .exFAT: .exFAT; case .ext4: .ext4 }
    }

    var fileCount: Int? {
        switch self {
        case .fat16, .fat32: nil
        case .exFAT(let volume): volume.allocation.fileCount
        case .ext4(let volume): volume.fileCount
        }
    }

    static func read(_ partition: Layout.Partition, format: Format, sector: Int, direction: Direction, read: Read) throws -> Self {
        switch format {
        case .fat16: .fat16(try FAT16ResizeSource.readPartition(partition, sector: sector, read: read))
        case .fat32: .fat32(try FAT32ResizeSource.readPartition(partition, sector: sector,
            direction: direction == .grow ? .grow : .shrink, read: read))
        case .exFAT: .exFAT(try ExFATResizeSource.readPartition(partition, sector: sector, read: read))
        case .ext4: .ext4(try RawDiskImageLayout.inspectExt4Volume(in: partition, reading: read))
        }
    }

    func sizes(direction: Direction, maximumBytes: UInt64?) throws -> ClosedRange<Int>? {
        switch (self, direction) {
        case (.fat16(let volume), .shrink): return try volume.sizes()
        case (.fat16(let volume), .grow): return maximumBytes.flatMap { volume.growthSizes(within: $0) }
        case (.fat32(let volume), .shrink): return try volume.shrinkingSizes()
        case (.fat32(let volume), .grow): return try maximumBytes.map { try volume.growthSizes(within: $0) }
        case (.exFAT(let volume), .shrink): return volume.shrinkingSizesMiB
        case (.exFAT(let volume), .grow): return maximumBytes.flatMap { volume.growingSizesMiB(within: $0) }
        case (.ext4(let volume), .grow):
            guard let maximumBytes else { return nil }
            let minimum = max(volume.sizesMiB.lowerBound, Int(volume.byteCount >> 20) + 1)
            let maximum = min(volume.sizesMiB.upperBound, Int(maximumBytes >> 20))
            return minimum <= maximum ? minimum...maximum : nil
        case (.ext4(let volume), .shrink):
            let minimum = volume.sizesMiB.lowerBound
            let maximum = Int((volume.byteCount - 1) >> 20)
            return minimum <= maximum ? minimum...maximum : nil
        }
    }

    func projection(to bytes: UInt64, at start: UInt64, direction: Direction, read: Read) throws
        -> (patches: [DiskImageCopyLayout.Replacement], relocating: DiskImageCopyLayout.PartitionVolumeResize.Relocation?) {
        switch (self, direction) {
        case (.fat16(let volume), .shrink):
            return ([.init(offset: start, expecting: volume.boot, bytes: try volume.shrinking(to: bytes).boot)], nil)
        case (.fat16(let volume), .grow):
            return ([.init(offset: start, expecting: volume.boot, bytes: try volume.growing(to: bytes, read: read))], nil)
        case (.fat32(let volume), .shrink):
            return (try volume.shrunkVolume(to: bytes, at: start).patches, nil)
        case (.fat32(let volume), .grow):
            let growth = try volume.grownVolume(to: bytes, at: start, read: read)
            return (growth.patches, .init(originalData: growth.oldData, destination: growth.newDataOffset))
        case (.exFAT(let volume), .shrink):
            return (try volume.shrunkVolumePatches(to: bytes, at: start), nil)
        case (.exFAT(let volume), .grow):
            let growth = try volume.grownVolume(to: bytes, at: start, read: read)
            return (growth.patches, .init(originalData: growth.oldHeap, destination: growth.newHeapOffset))
        case (.ext4(let volume), _):
            return (try volume.resizePatches(to: Int(bytes >> 20), startingAt: start), nil)
        }
    }

    func preservesVolume(in partition: Layout.Partition, sector: Int, direction: Direction, read: Read) throws -> Bool {
        let result = try Self.read(partition, format: format, sector: sector, direction: direction, read: read)
        switch (self, result) {
        case (.fat16(let previous), .fat16(let current)):
            return try previous.preservesVolume(in: current, direction: direction)
        case (.fat32(let previous), .fat32(let current)):
            return try previous.preservesVolume(in: current, direction: direction == .grow ? .grow : .shrink) { offset, length in
                try read(partition.bytes.lowerBound + offset, length)
            }
        case (.exFAT(let previous), .exFAT(let current)):
            return previous.preservesVolume(in: current, direction: direction)
        case (.ext4(let previous), .ext4(let current)):
            return previous.preservesContents(in: current)
        default: return false
        }
    }
}
