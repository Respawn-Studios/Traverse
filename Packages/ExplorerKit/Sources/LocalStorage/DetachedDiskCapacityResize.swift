import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct CapacityResize: Sendable {
        fileprivate enum Input: Equatable, Sendable {
            case raw(UInt64), fixedVHD(DetachedFixedVHD), mapped(MappedGUIDImage)

            init(byteCount: UInt64, suffix: String, check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws {
                switch suffix {
                case "img", "raw": self = .raw(byteCount)
                case "vhd": self = .fixedVHD(try .init(fileBytes: byteCount, read: read))
                case "vhdx", "qcow2": self = .mapped(try .init(extension: suffix, fileBytes: byteCount, check: check, read: read))
                default: throw Failure.unsupported
                }
            }

            var byteCount: UInt64 {
                switch self {
                case .raw(let size): size
                case .fixedVHD(let envelope): envelope.fileBytes
                case .mapped(let image): image.sourceBytes
                }
            }

            var guestCapacity: UInt64 {
                switch self {
                case .raw(let size): size
                case .fixedVHD(let envelope): envelope.capacity
                case .mapped(let image): image.capacity
                }
            }

            var isFixedVHD: Bool {
                if case .fixedVHD = self { return true }
                return false
            }

            var isMapped: Bool {
                if case .mapped = self { return true }
                return false
            }

            func matches(_ row: FileEntry) -> Bool {
                guard row.byteCount == Int64(byteCount) else { return false }
                let suffix = row.url.pathExtension.lowercased()
                switch self {
                case .raw: return supportsFlatCapacityResize(row)
                case .fixedVHD: return suffix == "vhd" && supportsGUIDPartitionNaming(row)
                case .mapped(let image): return suffix == image.fileExtension && MappedGUIDImage.supports(row)
                }
            }

            func readGuest(at offset: UInt64, count: Int, using read: (UInt64, Int) throws -> Data) throws -> Data {
                guard count >= 0, offset <= guestCapacity, UInt64(count) <= guestCapacity - offset else { throw Failure.invalidLayout }
                if case .mapped(let image) = self {
                    return try image.layout.readProjection(at: offset, count: count, readingSource: read)
                }
                return try read(offset, count)
            }

            func checkedGUID(read: (UInt64, Int) throws -> Data) throws -> GUIDImageResize {
                switch self {
                case .raw(let size): try checkedGUIDImage(byteCount: size, read: read)
                case .fixedVHD(let envelope): try checkedGUIDResize(in: envelope, read: read)
                case .mapped(let image): try checkedGUIDResize(in: image, read: read)
                }
            }
        }

        fileprivate enum Source: Sendable {
            case guid(GUIDImageResize)
            case readOnlyDMG(GUIDImageResize, PartitionAddition.CheckedReadOnlyDMG)
            case primaryMBR(Input, RawDiskImageLayout, sector: Data)
            case appleMap(Input, AppleMapCapacity)
        }

        fileprivate let source: Source
        public let sizesMiB: ClosedRange<Int>
        public var byteCount: UInt64 {
            switch source {
            case .guid(let image), .readOnlyDMG(let image, _): image.byteCount
            case .primaryMBR(_, let layout, _): layout.byteCount
            case .appleMap(_, let image): image.layout.byteCount
            }
        }
        public var partitionCount: Int {
            switch source {
            case .guid(let image), .readOnlyDMG(let image, _): image.partitionCount
            case .primaryMBR(_, let layout, _): layout.partitions.count
            case .appleMap(_, let image): image.layout.partitions.count { $0.kind == .appleHFS }
            }
        }
        public var isFixedVHD: Bool {
            switch source {
            case .guid(let image): image.isFixedVHD
            case .readOnlyDMG: false
            case .primaryMBR(let input, _, _): input.isFixedVHD
            case .appleMap(let input, _): input.isFixedVHD
            }
        }
        public var savesRawFromWrapper: Bool {
            switch source {
            case .guid(let image): image.rawSourceFormat != nil
            case .readOnlyDMG: true
            case .primaryMBR(let input, _, _): input.isMapped
            case .appleMap(let input, _): input.isMapped
            }
        }
        public var scheme: Scheme {
            switch source {
            case .guid, .readOnlyDMG: .guid
            case .primaryMBR: .masterBootRecord
            case .appleMap: .applePartitionMap
            }
        }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard sizesMiB.contains(sizeMiB) else { throw FileOperationFailure.invalidRequest }
            switch source {
            case .guid(let image):
                return try await image.prepareCopy(of: row, sizeMiB: sizeMiB, named: name, observing: selection,
                    excluding: roots, using: operations)
            case .readOnlyDMG(let image, let wrapper):
                return try await image.prepareReadOnlyDMGCapacityCopy(wrapper, of: row, sizeMiB: sizeMiB, named: name,
                    observing: selection, excluding: roots, using: operations)
            case .appleMap(let input, let image):
                return try await image.prepareCopy(of: row, in: input, to: UInt64(sizeMiB) << 20, named: name,
                    observing: selection, excluding: roots, using: operations)
            case .primaryMBR(let input, let original, let sector):
                let capacity = UInt64(sizeMiB) << 20
                guard input.matches(row) else { throw FileOperationFailure.invalidRequest }
                let suffix = row.url.pathExtension.lowercased()
                do {
                    let footer = input.isFixedVHD ? try FixedVHDFooter.make(capacity: capacity) : nil
                    return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                        outputFormat: input.isFixedVHD ? .resizedFixedVHD : .raw,
                        checkingOutput: { fd, bytes, check in
                            guard bytes == capacity + UInt64(footer?.count ?? 0) else { throw FileOperationFailure.destinationChanged }
                            if let footer, try read(fd, offset: capacity, length: footer.count) != footer {
                                throw FileOperationFailure.destinationChanged
                            }
                            func readOutput(_ offset: UInt64, _ length: Int) throws -> Data {
                                try check()
                                return try read(fd, offset: offset, length: length)
                            }
                            guard case .primaryMBR(let result, let outputSector) = try checkedPartitionTable(byteCount: capacity, read: readOutput),
                                  outputSector == sector, result.partitions == original.partitions,
                                  try hasInactivePrimaryMBRHFS(result, read: readOutput)
                            else { throw FileOperationFailure.destinationChanged }
                        }) { descriptor, count, check in
                            func readSource(_ offset: UInt64, _ length: Int) throws -> Data {
                                try check()
                                return try read(descriptor, offset: offset, length: length)
                            }
                            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                                try input.readGuest(at: offset, count: length, using: readSource)
                            }
                            guard count == Int(input.byteCount),
                                  try Input(byteCount: UInt64(count), suffix: suffix, check: check, read: readSource) == input,
                                  case .primaryMBR(let live, let currentSector) = try checkedPartitionTable(byteCount: input.guestCapacity, read: readGuest),
                                  live == original, currentSector == sector, try hasInactivePrimaryMBRHFS(live, read: readGuest)
                            else { throw FileOperationFailure.sourceChanged }
                            let changed = try DiskImageCopyLayout.resizingPrimaryMBRMedia(byteCount: input.guestCapacity,
                                to: capacity, retaining: sector)
                            if case .mapped(let image) = input { return try image.layout.applyingMappedCapacityChange(changed) }
                            return try footer.map(changed.appendingResizedFixedVHDFooter) ?? changed
                        }
                } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
                catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
                catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
                catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
                catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsCapacityResize(_ row: FileEntry, shrinking: Bool) -> Bool {
        supportsReadOnlyDMGPartitionEdit(row) || (shrinking ? supportsGUIDShrink(row) : supportsGUIDGrowth(row))
    }

    @_spi(ApplicationOwnership)
    public static func inspectCapacityResize(_ row: FileEntry, shrinking: Bool, excluding roots: [URL],
                                            retaining access: (any Sendable)? = nil) async throws -> CapacityResize {
        guard supportsCapacityResize(row, shrinking: shrinking) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { descriptor, count in
            func readSource(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(descriptor, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (image, wrapper) = try checkedReadOnlyDMGCapacity(fileBytes: count, read: readSource)
                let range = shrinking ? image.smallerSizesMiB : image.growthSizesMiB
                guard let range else { throw Failure.unsupported }
                return .init(source: .readOnlyDMG(image, wrapper), sizesMiB: range)
            }
            let input = try CapacityResize.Input(byteCount: count, suffix: suffix, check: { try Task.checkCancellation() }, read: readSource)
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                try input.readGuest(at: offset, count: length, using: readSource)
            }
            let sector = try readGuest(0, 512)
            guard sector.count == 512 else { throw Failure.changed }
            let hasGUID = stride(from: 446, to: 510, by: 16).contains { sector[$0 + 4] == 0xee }
            if !hasGUID {
                if case .mapped(let image) = input, image.logicalSectorBytes != 512 { throw Failure.unsupported }
                let capacity = input.guestCapacity
                let table = try checkedPartitionTable(byteCount: capacity, read: readGuest)
                if case .appleMap = table {
                    let image = try AppleMapCapacity(table, read: readGuest)
                    return .init(source: .appleMap(input, image),
                        sizesMiB: try image.sizes(shrinking: shrinking, fixedVHDFooter: input.isFixedVHD))
                }
                guard case .primaryMBR(let original, let primary) = table,
                      try hasInactivePrimaryMBRHFS(original, read: readGuest),
                      let end = original.partitions.map(\.bytes.upperBound).max() else { throw Failure.unsupported }
                let first = shrinking ? Int((end + (1 << 20) - 1) >> 20) : Int(capacity >> 20) + 1
                let minimum = max(BlankDiskImageOptions.Size.minimumMiB, first)
                let maximum = shrinking ? Int((capacity - 1) >> 20) : GUIDImageResize.maximumSizeMiB - (input.isFixedVHD ? 1 : 0)
                guard minimum <= maximum else { throw Failure.unsupported }
                do {
                    _ = try DiskImageCopyLayout.resizingPrimaryMBRMedia(byteCount: capacity, to: UInt64(minimum) << 20, retaining: primary)
                } catch { throw Failure.unsupported }
                return .init(source: .primaryMBR(input, original, sector: primary), sizesMiB: minimum...maximum)
            }
            let image = try input.checkedGUID(read: readSource)
            let range = shrinking ? image.smallerSizesMiB : image.growthSizesMiB
            guard let range else { throw Failure.unsupported }
            return .init(source: .guid(image), sizesMiB: range)
        }
    }

    private static func hasInactivePrimaryMBRHFS(_ layout: RawDiskImageLayout, read: (UInt64, Int) throws -> Data) throws -> Bool {
        for partition in layout.partitions where partition.kind == .macOSExtended {
            guard try convertibleHFSFormat(partition, read: read) != nil else { return false }
        }
        return true
    }

    /// Wrapped APM copies use the same inert HFS and explicit-free-space
    /// contract as the capacity editor. No wrapper gains a device workflow.
    static func checkAppleMapWrapperInput(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws {
        _ = try AppleMapCapacity(checkedPartitionTable(byteCount: byteCount, read: read), read: read)
    }
}

fileprivate struct AppleMapCapacity: Sendable, Equatable {
    let layout: RawDiskImageLayout
    let descriptor: Data
    let entries: Data
    let free: RawDiskImageLayout.Partition

    init(_ table: RawDiskImageLayout.PartitionAddition.Table, read: (UInt64, Int) throws -> Data) throws {
        guard case .appleMap(let layout, let descriptor, let entries) = table,
              let map = layout.partitions.first, map.kind == .partitionMap, map.bytes.lowerBound == 512,
              let tail = layout.partitions.last, tail.kind == .freeSpace, tail.bytes.upperBound == layout.byteCount,
              layout.partitions.contains(where: { $0.kind == .appleHFS }),
              zip(layout.partitions, layout.partitions.dropFirst()).allSatisfy({ $0.bytes.upperBound == $1.bytes.lowerBound })
        else { throw RawDiskImageLayout.Failure.unsupported }
        for item in layout.partitions {
            let record = RawDiskImageLayout.PartitionAddition.appleMapRecord(entries, at: item.id)
            let plain = RawDiskImageLayout.PartitionAddition.hasPlainAppleMapData(record, bytes: item.bytes)
            guard plain, record.prefix(4).elementsEqual([0x50, 0x4d, 0, 0])
            else { throw RawDiskImageLayout.Failure.unsupported }
            switch item.kind {
            case .partitionMap:
                guard field(record, at: 88) == 0x33,
                      record[48..<80] == RawDiskImageLayout.PartitionAddition.appleMapType("Apple_partition_map")
                else { throw RawDiskImageLayout.Failure.unsupported }
            case .freeSpace:
                guard RawDiskImageLayout.PartitionAddition.isPlainAppleMapFreeSpace(record, bytes: item.bytes)
                else { throw RawDiskImageLayout.Failure.unsupported }
            case .appleHFS:
                guard [0x33, 0x37].contains(field(record, at: 88)), item.hfsVolumeHeader?.checkedCatalog != nil,
                      let format = try RawDiskImageLayout.convertibleHFSFormat(item, read: read),
                      record[48..<80] == RawDiskImageLayout.PartitionAddition.appleMapType(format == .hfsX ? "Apple_HFSX" : "Apple_HFS")
                else { throw RawDiskImageLayout.Failure.unsupported }
            default: throw RawDiskImageLayout.Failure.unsupported
            }
        }
        self.layout = layout; self.descriptor = descriptor; self.entries = entries; self.free = tail
    }

    func sizes(shrinking: Bool, fixedVHDFooter: Bool) throws -> ClosedRange<Int> {
        let capacity = layout.byteCount
        let first = shrinking ? Int(free.bytes.lowerBound >> 20) + 1 : Int(capacity >> 20) + 1
        let minimum = max(BlankDiskImageOptions.Size.minimumMiB, first)
        let maximum = shrinking ? Int((capacity - 1) >> 20)
            : RawDiskImageLayout.GUIDImageResize.maximumSizeMiB - (fixedVHDFooter ? 1 : 0)
        guard minimum <= maximum else { throw RawDiskImageLayout.Failure.unsupported }
        _ = try copyLayout(to: UInt64(minimum) << 20)
        return minimum...maximum
    }

    func prepareCopy(of row: FileEntry, in input: RawDiskImageLayout.CapacityResize.Input,
        to capacity: UInt64, named name: String, observing selection: FileOperationSelection,
        excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
        guard input.matches(row) else { throw FileOperationFailure.invalidRequest }
        let suffix = row.url.pathExtension.lowercased()
        let footer = input.isFixedVHD ? try FixedVHDFooter.make(capacity: capacity) : nil
        let raw = try copyLayout(to: capacity)
        return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
            outputFormat: input.isFixedVHD ? .resizedFixedVHD : .raw,
            checkingOutput: { fd, bytes, check in
                func read(_ offset: UInt64, _ length: Int) throws -> Data {
                    try check()
                    return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                }
                guard bytes == capacity + UInt64(footer?.count ?? 0) else { throw FileOperationFailure.destinationChanged }
                if let footer, try read(capacity, footer.count) != footer { throw FileOperationFailure.destinationChanged }
                let checked = try Self(RawDiskImageLayout.checkedPartitionTable(byteCount: capacity, read: read), read: read)
                guard checked.free.id == free.id, checked.free.bytes == free.bytes.lowerBound..<capacity,
                      checked.layout.partitions.filter({ $0.id != free.id }) == layout.partitions.filter({ $0.id != free.id })
                else { throw FileOperationFailure.destinationChanged }
            }) { fd, count, check in
                func readSource(_ offset: UInt64, _ length: Int) throws -> Data {
                    try check()
                    return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                }
                func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                    try input.readGuest(at: offset, count: length, using: readSource)
                }
                do {
                    guard UInt64(count) == input.byteCount,
                          try RawDiskImageLayout.CapacityResize.Input(byteCount: UInt64(count), suffix: suffix, check: check, read: readSource) == input,
                          try Self(RawDiskImageLayout.checkedPartitionTable(byteCount: input.guestCapacity, read: readGuest), read: readGuest) == self
                    else { throw FileOperationFailure.sourceChanged }
                    if case .mapped(let image) = input { return try image.layout.applyingMappedCapacityChange(raw) }
                    return try footer.map(raw.appendingResizedFixedVHDFooter) ?? raw
                } catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
                catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            }
    }

    private func copyLayout(to capacity: UInt64) throws -> DiskImageCopyLayout {
        let record = RawDiskImageLayout.PartitionAddition.appleMapRecord(entries, at: free.id)
        return try DiskImageCopyLayout.resizingAppleMapMedia(byteCount: layout.byteCount, to: capacity,
            descriptor: descriptor, free: free.bytes, freeSlot: free.id, freeRecord: record)
    }
}

private func field(_ bytes: Data, at offset: Int) -> UInt32 {
    bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
}
