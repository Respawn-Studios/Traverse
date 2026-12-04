import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// Geometry recorded in a detached VHDX. Guest reads use a separate checked
/// block allocation table from the same regular file.
@_spi(ApplicationOwnership)
public struct VHDXDiskImage: Equatable, Sendable {
    public enum Failure: Error, Equatable, Sendable { case invalidMetadata, unsupportedMetadata, pendingLog, changed }
    public enum Allocation: Equatable, Sendable { case fixed, dynamic, differencing }

    public let allocation: Allocation
    public let capacity: UInt64
    public let logicalSectorBytes: UInt32
    public let physicalSectorBytes: UInt32
    public let blockBytes: UInt32
    public let diskID: UUID
    public let validHeaderCopies: Int
    public let agreeingRegionCopies: Int

    private static let mebibyte: UInt64 = 1 << 20
    private static let tableBytes = 64 << 10
    private static let batID = UUID(uuidString: "2DC27766-F623-4200-9D64-115E9BFD4A08")!
    private static let metadataID = UUID(uuidString: "8B7CA206-4790-4B9A-B8FE-575F050F886E")!

    public static func supports(_ entry: FileEntry) -> Bool {
        entry.kind == .file && !entry.isDataless && entry.listedIdentity != nil
            && entry.url.pathExtension.lowercased() == "vhdx" && entry.byteCount.map { $0 >= Int64(mebibyte * 3) } == true
    }

    public static func inspect(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil) async throws -> Self {
        guard supports(entry) else { throw RawDiskImageLayout.Failure.unavailable }
        return try await RawDiskImageLayout.inspectImageFile(entry, excluding: roots, retaining: access) { fd, count in
            try read(byteCount: count) { offset, length in try RawDiskImageLayout.read(fd, offset: offset, length: length) }
        }
    }

    public var canInspectGuestLayout: Bool {
        allocation != .differencing && capacity <= 1 << 30 && validHeaderCopies == 2 && agreeingRegionCopies == 2
    }

    public func inspectGuestLayout(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> RawDiskImageLayout {
        guard canInspectGuestLayout, Self.supportsRawCopy(entry) else { throw Failure.unsupportedMetadata }
        return try await RawDiskImageLayout.inspectImageFile(entry, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            let source = try Self.rawCopy(byteCount: count, reading: read)
            guard source.metadata == self else { throw Failure.changed }
            let layout = try RawDiskImageLayout.readImage(byteCount: capacity, checkingOpticalVolume: true) {
                try source.layout.readProjection(at: $0, count: $1, readingSource: read)
            }
            guard layout.imageFormat == .raw, layout.byteCount == capacity,
                  layout.logicalSectorBytes.map({ $0 == Int(logicalSectorBytes) }) != false else { throw Failure.unsupportedMetadata }
            guard try Self.rawCopy(byteCount: count, reading: read) == source else { throw Failure.changed }
            return layout
        }
    }

    static func read(byteCount: UInt64, reading: (UInt64, Int) throws -> Data) throws -> Self {
        try checked(byteCount: byteCount, includingPayload: false, reading: reading).metadata
    }

    public struct RawCopy: Sendable, Equatable {
        public let metadata: VHDXDiskImage
        let sourceBytes: UInt64
        fileprivate let headers: [Data]
        let layout: DiskImageCopyLayout

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard VHDXDiskImage.supportsRawCopy(row), row.byteCount == Int64(sourceBytes) else {
                throw FileOperationFailure.invalidRequest
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try VHDXDiskImage.rawCopy(byteCount: UInt64(count)) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard self == fresh else { throw FileOperationFailure.sourceChanged }
                    return fresh.layout
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    public static func supportsRawCopy(_ entry: FileEntry) -> Bool {
        supports(entry) && entry.byteCount.map { $0 <= 1 << 30 } == true
    }

    public static func inspectRawCopy(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> RawCopy {
        guard supportsRawCopy(entry) else { throw Failure.unsupportedMetadata }
        return try await RawDiskImageLayout.inspectImageFile(entry, excluding: roots, retaining: access) { fd, count in
            try rawCopy(byteCount: count) { offset, length in try RawDiskImageLayout.read(fd, offset: offset, length: length) }
        }
    }

    public struct FixedCopy: Sendable {
        fileprivate let source: RawDiskImageLayout
        fileprivate let header: FixedHeader
        public var capacity: UInt64 { source.byteCount }
        public var logicalSectorBytes: Int { header.sectorBytes }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard VHDXDiskImage.supportsFixedCopy(row), row.byteCount == Int64(capacity) else {
                throw FileOperationFailure.invalidRequest
            }
            do {
                let layout = header.layout
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: .fixedVHDX, checkingOutput: { fd, count, check in
                        let result = try VHDXDiskImage.rawCopy(byteCount: count) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard header.matches(result) else { throw FileOperationFailure.destinationChanged }
                    }) { fd, count, check in
                        let fresh = try VHDXDiskImage.checkedRawInput(byteCount: UInt64(count)) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard fresh == source else { throw FileOperationFailure.sourceChanged }
                        return layout
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    public static func acceptsFixedCopyName(_ name: String) -> Bool {
        DiskImageCopyLayout.OutputFormat.fixedVHDX.accepts(name)
    }

    public static func supportsFixedCopy(_ entry: FileEntry) -> Bool {
        RawDiskImageLayout.supportsPartitionCopy(entry) && ["img", "raw"].contains(entry.url.pathExtension.lowercased())
            && entry.byteCount.map { (Int64(mebibyte)...Int64((1 << 30) - 4 * mebibyte)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    public static func inspectFixedCopy(_ entry: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> FixedCopy {
        guard supportsFixedCopy(entry) else { throw RawDiskImageLayout.Failure.unsupported }
        return try await RawDiskImageLayout.inspectImageFile(entry, excluding: roots, retaining: access) { fd, bytes in
            let source = try checkedRawInput(byteCount: bytes) { offset, length in
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            guard let logical = source.logicalSectorBytes else { throw RawDiskImageLayout.Failure.unsupported }
            return .init(source: source, header: .init(capacity: bytes, sectorBytes: logical))
        }
    }

    private static func checkedRawInput(byteCount: UInt64, reading: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
        guard (mebibyte...((1 << 30) - 4 * mebibyte)).contains(byteCount), byteCount.isMultiple(of: 512),
              try !reading(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw RawDiskImageLayout.Failure.unsupported }
        let checked = try RawDiskImageLayout.readImage(byteCount: byteCount, checkingOpticalVolume: true, read: reading)
        guard checked.imageFormat == .raw, checked.opticalVolume == nil, !checked.hasUnverifiedEmbeddedMap,
              !checked.hasUnverifiedExtendedPartition, let logical = checked.logicalSectorBytes, [512, 4_096].contains(logical),
              byteCount.isMultiple(of: UInt64(logical)), !checked.partitions.isEmpty
        else { throw RawDiskImageLayout.Failure.unsupported }
        switch checked.scheme {
        case .guid, .masterBootRecord, .volumeOnly: break
        case .applePartitionMap: try RawDiskImageLayout.checkAppleMapWrapperInput(byteCount: byteCount, read: reading)
        default: throw RawDiskImageLayout.Failure.unsupported
        }
        return checked
    }

    static func canAuthorStandalone(capacity: UInt64, logicalSectorBytes: UInt64) -> Bool {
        (64 * mebibyte...(1 << 30) - 4 * mebibyte).contains(capacity)
            && [512, 4_096].contains(logicalSectorBytes) && capacity.isMultiple(of: logicalSectorBytes)
    }

    struct FixedHeader: Sendable {
        let capacity: UInt64
        let sectorBytes: Int
        private let diskID = UUID()
        private let fileWriteID = UUID()
        private let dataWriteID = UUID()
        private var payload: UInt64 { 4 * mebibyte }
        private var blockCount: UInt64 { (capacity - 1) / mebibyte + 1 }
        private var offsets: [UInt64?] { (0..<blockCount).map { payload + $0 * mebibyte } }
        private var fileBytes: UInt64 { payload + blockCount * mebibyte }

        var layout: DiskImageCopyLayout {
            var identifier = Data(count: 520)
            identifier.replaceSubrange(0..<8, with: "vhdxfile".utf8)
            for (index, unit) in "Traverse".utf16.enumerated() {
                identifier.storeVHDX(unit, at: 8 + index * 2)
            }
            let regions = regionTable()
            let (metadata, values) = metadataRegion()
            var bat = Data(count: Int(blockCount * 8))
            for block in 0..<blockCount {
                bat.storeVHDX((payload + block * mebibyte) | 6, at: Int(block * 8))
            }
            // Within the 1 GiB bound, no sector-bitmap slot is needed for
            // these 1 MiB payload blocks at either logical sector size.
            return .init(range: 0..<capacity, outputByteCount: fileBytes, outputOffset: payload, replacements: [
                .init(offset: 0, bytes: identifier),
                .init(offset: 64 << 10, bytes: header(sequence: 1)),
                .init(offset: 128 << 10, bytes: header(sequence: 2)),
                .init(offset: 192 << 10, bytes: regions),
                .init(offset: 256 << 10, bytes: regions),
                .init(offset: 2 * mebibyte, bytes: bat),
                .init(offset: 3 * mebibyte, bytes: metadata),
                .init(offset: 3 * mebibyte + UInt64(tableBytes), bytes: values),
            ])
        }

        func matches(_ checked: RawCopy) -> Bool {
            let info = checked.metadata
            return checked.sourceBytes == fileBytes && info.diskID == diskID && info.allocation == .fixed
                && info.capacity == capacity && info.blockBytes == UInt32(mebibyte)
                && info.logicalSectorBytes == UInt32(sectorBytes) && info.physicalSectorBytes == 4_096
                && checked.layout == .init(virtualBytes: capacity, blockBytes: mebibyte, backingOffsets: offsets)
                && checked.headers == [header(sequence: 1), header(sequence: 2)]
        }

        private func header(sequence: UInt64) -> Data {
            var bytes = Data(count: 4_096)
            bytes.replaceSubrange(0..<4, with: "head".utf8)
            bytes.storeVHDX(sequence, at: 8)
            bytes.replaceSubrange(16..<32, with: fileWriteID.vhdxBytes)
            bytes.replaceSubrange(32..<48, with: dataWriteID.vhdxBytes)
            bytes.storeVHDX(UInt16(1), at: 66)
            bytes.storeVHDX(UInt32(mebibyte), at: 68)
            bytes.storeVHDX(mebibyte, at: 72)
            bytes.storeVHDX(VHDXDiskImage.checksum(bytes), at: 4)
            return bytes
        }

        private func regionTable() -> Data {
            var table = Data(count: tableBytes)
            table.replaceSubrange(0..<4, with: "regi".utf8)
            table.storeVHDX(UInt32(2), at: 8)
            for (index, id) in [batID, metadataID].enumerated() {
                let offset = 16 + index * 32
                table.replaceSubrange(offset..<offset + 16, with: id.vhdxBytes)
                table.storeVHDX(UInt64(index + 2) * mebibyte, at: offset + 16)
                table.storeVHDX(UInt32(mebibyte), at: offset + 24)
                table.storeVHDX(UInt32(1), at: offset + 28)
            }
            table.storeVHDX(VHDXDiskImage.checksum(table), at: 4)
            return table
        }

        private func metadataRegion() -> (Data, Data) {
            var table = Data(count: tableBytes), values = Data(), parameters = Data(count: 8)
            table.replaceSubrange(0..<8, with: "metadata".utf8)
            parameters.storeVHDX(UInt32(mebibyte), at: 0)
            parameters.storeVHDX(UInt32(1), at: 4)
            let items: [(KnownItem, UInt32, Data)] = [
                (.parameters, 4, parameters), (.size, 6, .vhdxInteger(capacity)), (.identifier, 6, Data(diskID.vhdxBytes)),
                (.logical, 6, .vhdxInteger(UInt32(sectorBytes))), (.physical, 6, .vhdxInteger(UInt32(4_096))),
            ]
            table.storeVHDX(UInt16(items.count), at: 10)
            for (index, item) in items.enumerated() {
                let offset = 32 + index * 32
                let (kind, flags, content) = item
                let id = UUID(uuidString: kind.rawValue)!
                table.replaceSubrange(offset..<offset + 16, with: id.vhdxBytes)
                table.storeVHDX(UInt32(tableBytes + values.count), at: offset + 16)
                table.storeVHDX(UInt32(content.count), at: offset + 20)
                table.storeVHDX(flags, at: offset + 24)
                values.append(content)
            }
            return (table, values)
        }
    }

    static func rawCopy(byteCount: UInt64, reading: (UInt64, Int) throws -> Data) throws -> RawCopy {
        guard let result = try checked(byteCount: byteCount, includingPayload: true, reading: reading).raw else {
            throw Failure.unsupportedMetadata
        }
        return result
    }

    private static func checked(byteCount: UInt64, includingPayload: Bool, reading: (UInt64, Int) throws -> Data)
        throws -> (metadata: Self, raw: RawCopy?) {
        func readExact(_ offset: UInt64, _ length: Int) throws -> Data {
            try Task.checkCancellation()
            guard offset <= byteCount, length > 0, UInt64(length) <= byteCount - offset else { throw Failure.invalidMetadata }
            let data = try reading(offset, length)
            guard data.count == length else { throw Failure.invalidMetadata }
            return data.startIndex == 0 ? data : Data(data)
        }
        guard try readExact(0, 8).elementsEqual("vhdxfile".utf8) else { throw Failure.invalidMetadata }
        let firstHeader = try readExact(64 << 10, 4096)
        let secondHeader = try readExact(128 << 10, 4096)
        let headers = [firstHeader, secondHeader].filter { checksummed($0, signature: "head") }
        guard let active = headers.max(by: { $0.vhdxLittle(at: 8, as: UInt64.self) < $1.vhdxLittle(at: 8, as: UInt64.self) }),
              headers.count == 1 || firstHeader.vhdxLittle(at: 8, as: UInt64.self) != secondHeader.vhdxLittle(at: 8, as: UInt64.self)
        else { throw Failure.invalidMetadata }
        guard active.vhdxLittle(at: 66, as: UInt16.self) == 1 else { throw Failure.unsupportedMetadata }
        guard active[48..<64].allSatisfy({ $0 == 0 }) else { throw Failure.pendingLog }
        let logLength = UInt64(active.vhdxLittle(at: 68, as: UInt32.self))
        let logOffset = active.vhdxLittle(at: 72, as: UInt64.self)
        let log: Range<UInt64>?
        if logLength == 0 {
            log = nil
        } else {
            log = try alignedRegion(offset: logOffset, length: logLength, byteCount: byteCount)
        }

        let first = try readRegions(readExact(192 << 10, tableBytes), byteCount: byteCount, log: log)
        let second = try readRegions(readExact(256 << 10, tableBytes), byteCount: byteCount, log: log)
        guard let regions = first ?? second, first == nil || second == nil || first == second,
              let metadata = regions[metadataID]?.extent, let bat = regions[batID]?.extent else { throw Failure.invalidMetadata }
        let entries = try readMetadataTable(readExact(metadata.lowerBound, tableBytes), length: metadata.count64)
        func item(_ key: KnownItem, length: Int) throws -> Data {
            guard let extent = entries[key], extent.count64 == UInt64(length) else { throw Failure.invalidMetadata }
            return try readExact(metadata.lowerBound + extent.lowerBound, length)
        }
        let parameters = try item(.parameters, length: 8)
        let blockBytes = parameters.vhdxLittle(at: 0, as: UInt32.self)
        let flags = parameters.vhdxLittle(at: 4, as: UInt32.self)
        let capacity = try item(.size, length: 8).vhdxLittle(at: 0, as: UInt64.self)
        let diskID = try item(.identifier, length: 16).vhdxGUID(at: 0)
        let logical = try item(.logical, length: 4).vhdxLittle(at: 0, as: UInt32.self)
        let physical = try item(.physical, length: 4).vhdxLittle(at: 0, as: UInt32.self)
        guard ((1 << 20)...(256 << 20)).contains(blockBytes), blockBytes.nonzeroBitCount == 1,
              flags & ~UInt32(3) == 0, [512, 4096].contains(logical), [512, 4096].contains(physical),
              capacity > 0, capacity <= 64 << 40, capacity % UInt64(logical) == 0 else { throw Failure.invalidMetadata }
        let hasParent = flags & 2 != 0
        guard !hasParent || (entries[.parent]?.count64 ?? 0) >= 20 else { throw Failure.invalidMetadata }
        let allocation: Allocation = hasParent ? .differencing : flags & 1 == 0 ? .dynamic : .fixed
        let blocks = (capacity - 1) / UInt64(blockBytes) + 1
        let chunkRatio = (UInt64(1) << 23) * UInt64(logical) / UInt64(blockBytes)
        let tableEntries = hasParent ? ((blocks - 1) / chunkRatio + 1) * (chunkRatio + 1) : blocks + (blocks - 1) / chunkRatio
        guard tableEntries * 8 <= bat.count64 else { throw Failure.invalidMetadata }
        let details = Self(allocation: allocation, capacity: capacity, logicalSectorBytes: logical, physicalSectorBytes: physical,
            blockBytes: blockBytes, diskID: diskID, validHeaderCopies: headers.count, agreeingRegionCopies: first != nil && second != nil ? 2 : 1)
        let copy: RawCopy?
        if includingPayload {
            guard byteCount <= 1 << 30, capacity <= 1 << 30, !hasParent, entries[.parent] == nil,
                  details.validHeaderCopies == 2, details.agreeingRegionCopies == 2,
                  regions[metadataID]?.required == true, regions[batID]?.required == true,
                  active.vhdxLittle(at: 64, as: UInt16.self) == 0 else { throw Failure.unsupportedMetadata }
            let bytes = try readExact(bat.lowerBound, Int(tableEntries * 8))
            let reserved = regions.values.map(\.extent) + (log.map { [$0] } ?? [])
            let offsets = try backingOffsets(in: bytes, blocks: blocks, ratio: chunkRatio, blockBytes: UInt64(blockBytes),
                fileBytes: byteCount, allocation: allocation, excluding: reserved)
            let layout = DiskImageCopyLayout(virtualBytes: capacity, blockBytes: UInt64(blockBytes), backingOffsets: offsets)
            copy = .init(metadata: details, sourceBytes: byteCount, headers: [firstHeader, secondHeader], layout: layout)
        } else { copy = nil }
        guard try readExact(64 << 10, 4096) == firstHeader, try readExact(128 << 10, 4096) == secondHeader else { throw Failure.changed }
        return (details, copy)
    }

    private static func backingOffsets(in table: Data, blocks: UInt64, ratio: UInt64, blockBytes: UInt64, fileBytes: UInt64,
                                       allocation: Allocation, excluding reserved: [Range<UInt64>]) throws -> [UInt64?] {
        var offsets: [UInt64?] = [], occupied = reserved
        for block in 0..<blocks {
            let slot = block + block / ratio
            if block > 0 && block.isMultiple(of: ratio) {
                guard table.vhdxLittle(at: Int((slot - 1) * 8), as: UInt64.self) == 0 else { throw Failure.invalidMetadata }
            }
            let entry = table.vhdxLittle(at: Int(slot * 8), as: UInt64.self)
            if entry == 0 || entry == 2 {
                // The specification permits zero-filled reads for unallocated blocks.
                // Only canonical empty entries are accepted in this dynamic reader.
                guard allocation == .dynamic else { throw Failure.unsupportedMetadata }
                offsets.append(nil)
                continue
            }
            guard entry % mebibyte == 6 else { throw Failure.unsupportedMetadata }
            let offset = entry - 6
            let extent = try alignedRegion(offset: offset, length: blockBytes, byteCount: fileBytes)
            occupied.append(extent)
            offsets.append(offset)
        }
        guard nonoverlapping(occupied) else { throw Failure.invalidMetadata }
        return offsets
    }

    private struct Region: Equatable {
        let extent: Range<UInt64>
        let required: Bool
    }

    private static func alignedRegion(offset: UInt64, length: UInt64, byteCount: UInt64) throws -> Range<UInt64> {
        guard offset >= mebibyte, offset % mebibyte == 0, length >= mebibyte, length % mebibyte == 0,
              offset <= byteCount, length <= byteCount - offset else { throw Failure.invalidMetadata }
        return offset..<offset + length
    }

    private static func readRegions(_ table: Data, byteCount: UInt64, log: Range<UInt64>?) throws -> [UUID: Region]? {
        guard checksummed(table, signature: "regi") else { return nil }
        let count = Int(table.vhdxLittle(at: 8, as: UInt32.self))
        guard (2...2047).contains(count) else { throw Failure.invalidMetadata }
        var regions: [UUID: Region] = [:]
        for index in 0..<count {
            let start = 16 + index * 32
            let id = table.vhdxGUID(at: start)
            let offset = table.vhdxLittle(at: start + 16, as: UInt64.self)
            let length = UInt64(table.vhdxLittle(at: start + 24, as: UInt32.self))
            let required = table.vhdxLittle(at: start + 28, as: UInt32.self)
            guard regions[id] == nil, required <= 1 else { throw Failure.invalidMetadata }
            if required == 1, id != batID, id != metadataID { throw Failure.unsupportedMetadata }
            let extent = try alignedRegion(offset: offset, length: length, byteCount: byteCount)
            regions[id] = .init(extent: extent, required: required == 1)
        }
        guard nonoverlapping(regions.values.map(\.extent) + (log.map { [$0] } ?? [])) else { throw Failure.invalidMetadata }
        return regions
    }

    private enum KnownItem: String {
        case parameters = "CAA16737-FA36-4D43-B3B6-33F0AA44E76B"
        case size = "2FA54224-CD1B-4876-B211-5DBED83BF4B8"
        case identifier = "BECA12AB-B2E6-4523-93EF-C309E000C746"
        case logical = "8141BF1D-A96F-4709-BA47-F233A8FAAB5F"
        case physical = "CDA348C7-445D-4471-9CC9-E9885251C556"
        case parent = "A8D35F2D-B30B-454D-ABF7-D3D84834AB0C"
    }

    private struct MetadataKey: Hashable {
        let id: UUID
        let isUser: Bool
    }

    private static func readMetadataTable(_ table: Data, length: UInt64) throws -> [KnownItem: Range<UInt64>] {
        guard table.prefix(8).elementsEqual("metadata".utf8), table[8..<10].allSatisfy({ $0 == 0 }),
              table[12..<32].allSatisfy({ $0 == 0 }) else { throw Failure.invalidMetadata }
        let count = Int(table.vhdxLittle(at: 10, as: UInt16.self))
        guard (5...2047).contains(count) else { throw Failure.invalidMetadata }
        var seen: Set<MetadataKey> = [], items: [KnownItem: Range<UInt64>] = [:], extents: [Range<UInt64>] = []
        var users = 0
        for index in 0..<count {
            let start = 32 + index * 32
            let id = table.vhdxGUID(at: start)
            let offset = UInt64(table.vhdxLittle(at: start + 16, as: UInt32.self))
            let itemLength = UInt64(table.vhdxLittle(at: start + 20, as: UInt32.self))
            let flags = table.vhdxLittle(at: start + 24, as: UInt32.self)
            let isUser = flags & 1 != 0
            guard flags <= 7, table.vhdxLittle(at: start + 28, as: UInt32.self) == 0,
                  seen.insert(.init(id: id, isUser: isUser)).inserted else { throw Failure.invalidMetadata }
            if isUser { users += 1 }
            let kind = isUser ? nil : KnownItem(rawValue: id.uuidString)
            if kind == nil, flags & 4 != 0 { throw Failure.unsupportedMetadata }
            if itemLength == 0 {
                guard offset == 0, kind == nil else { throw Failure.invalidMetadata }
                continue
            }
            guard offset >= UInt64(tableBytes), offset <= length, itemLength <= min(mebibyte, length - offset)
            else { throw Failure.invalidMetadata }
            let extent = offset..<offset + itemLength
            extents.append(extent)
            if let kind {
                let knownFlags: UInt32 = kind == .parameters || kind == .parent ? 4 : 6
                guard flags == knownFlags else { throw Failure.invalidMetadata }
                items[kind] = extent
            }
        }
        guard users <= 1024, nonoverlapping(extents) else { throw Failure.invalidMetadata }
        return items
    }

    private static func nonoverlapping(_ extents: [Range<UInt64>]) -> Bool {
        let ordered = extents.sorted { $0.lowerBound < $1.lowerBound }
        return zip(ordered, ordered.dropFirst()).allSatisfy { $0.0.upperBound <= $0.1.lowerBound }
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { remainder, _ in
            remainder >> 1 ^ (remainder & 1 == 0 ? 0 : 0x82f63b78)
        }
    }

    private static func checksummed(_ bytes: Data, signature: String) -> Bool {
        bytes.prefix(4).elementsEqual(signature.utf8) && checksum(bytes) == bytes.vhdxLittle(at: 4, as: UInt32.self)
    }

    private static func checksum(_ bytes: Data) -> UInt32 {
        var crc = UInt32.max
        for (index, byte) in bytes.enumerated() {
            let value = (4..<8).contains(index) ? 0 : UInt32(byte)
            crc = crc >> 8 ^ crcTable[Int((crc ^ value) & 0xff)]
        }
        return ~crc
    }
}

private extension Data {
    static func vhdxInteger<T: FixedWidthInteger>(_ value: T) -> Data {
        Swift.withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    mutating func storeVHDX<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange(offset..<offset + $0.count, with: $0) }
    }

    func vhdxLittle<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    func vhdxGUID(at offset: Int) -> UUID {
        UUID(uuid: (self[offset + 3], self[offset + 2], self[offset + 1], self[offset],
            self[offset + 5], self[offset + 4], self[offset + 7], self[offset + 6],
            self[offset + 8], self[offset + 9], self[offset + 10], self[offset + 11],
            self[offset + 12], self[offset + 13], self[offset + 14], self[offset + 15]))
    }
}

private extension UUID {
    var vhdxBytes: [UInt8] {
        var bytes = withUnsafeBytes(of: uuid) { Array($0) }
        bytes.swapAt(0, 3)
        bytes.swapAt(1, 2)
        bytes.swapAt(4, 5)
        bytes.swapAt(6, 7)
        return bytes
    }
}

private extension Range where Bound == UInt64 {
    var count64: UInt64 { upperBound - lowerBound }
}
