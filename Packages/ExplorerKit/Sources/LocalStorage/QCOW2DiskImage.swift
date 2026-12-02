import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// Read-only projection for a clean, self-contained Qcow2 image with
/// standard, uncompressed clusters and 16-bit reference counts.
struct QCOW2DiskImage: Sendable, Equatable {
    private typealias Failure = RawDiskImageLayout.Failure
    private static let maximumClusters = 1 << 20
    private static let maximumCapacity: UInt64 = 64 << 30
    private static let offsetBits: UInt64 = 0x00ff_ffff_ffff_fe00
    private static let copied: UInt64 = 1 << 63
    private static let compressed: UInt64 = 1 << 62
    private static let zero: UInt64 = 1

    let capacity: UInt64
    private let clusterBytes: UInt64
    // Zero represents an unallocated or explicitly zero-filled guest cluster.
    private let guestOffsets: [UInt64]

    init(fileBytes: UInt64, check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws {
        func fetch(_ offset: UInt64, _ length: Int) throws -> Data {
            try check()
            guard length >= 0, offset <= fileBytes, UInt64(length) <= fileBytes - offset else { throw Failure.invalidLayout }
            let data = try read(offset, length)
            guard data.count == length else { throw Failure.invalidLayout }
            return data
        }
        let prefix = try fetch(0, 104)
        guard prefix.qcowInteger(0, as: UInt32.self) == 0x5146_49fb else { throw Failure.unsupportedImageEncoding }
        let version = prefix.qcowInteger(4, as: UInt32.self)
        let bits = prefix.qcowInteger(20, as: UInt32.self)
        guard (2...3).contains(version), (12...20).contains(bits),
              prefix.qcowInteger(8, as: UInt64.self) == 0, prefix.qcowInteger(16, as: UInt32.self) == 0,
              prefix.qcowInteger(32, as: UInt32.self) == 0, prefix.qcowInteger(60, as: UInt32.self) == 0,
              prefix.qcowInteger(64, as: UInt64.self) == 0 else { throw Failure.unsupportedImageEncoding }
        let cluster: UInt64 = 1 << bits
        let size = prefix.qcowInteger(24, as: UInt64.self)
        guard (512...Self.maximumCapacity).contains(size), size.isMultiple(of: 512),
              (cluster...Self.maximumCapacity).contains(fileBytes) else { throw Failure.unsupportedImageEncoding }
        let hostClusters = Self.units(fileBytes, per: cluster), guestClusters = Self.units(size, per: cluster)
        guard hostClusters <= Self.maximumClusters, guestClusters <= Self.maximumClusters else { throw Failure.unsupportedImageEncoding }

        let header = try fetch(0, Int(cluster))
        guard header.prefix(prefix.count).elementsEqual(prefix) else { throw Failure.changed }
        try Self.checkHeaderExtensions(header, version: version)

        let entriesPerL2 = Int(cluster / 8), expectedL1 = Self.units(UInt64(guestClusters), per: UInt64(entriesPerL2))
        let l1Count = Int(prefix.qcowInteger(36, as: UInt32.self))
        let l1Offset = prefix.qcowInteger(40, as: UInt64.self)
        let tableOffset = prefix.qcowInteger(48, as: UInt64.self)
        let tableLength = UInt64(prefix.qcowInteger(56, as: UInt32.self)) * cluster
        guard l1Count == expectedL1, (cluster...1 << 20).contains(tableLength) else { throw Failure.unsupportedImageEncoding }

        var occupied = [UInt8](repeating: 0, count: hostClusters)
        var used = 0
        func reserve(_ offset: UInt64, bytes: UInt64) throws {
            guard bytes > 0, offset.isMultiple(of: cluster), offset < fileBytes, bytes <= fileBytes - offset
            else { throw Failure.invalidLayout }
            let first = Int(offset / cluster), count = Self.units(bytes, per: cluster)
            for index in first..<(first + count) {
                guard occupied[index] == 0 else { throw Failure.invalidLayout }
                occupied[index] = 1
                used += 1
            }
        }
        try reserve(0, bytes: cluster)
        try reserve(l1Offset, bytes: UInt64(l1Count * 8))
        try reserve(tableOffset, bytes: tableLength)

        let refcountsPerBlock = Int(cluster / 2)
        let neededBlocks = Self.units(UInt64(hostClusters), per: UInt64(refcountsPerBlock))
        let table = try fetch(tableOffset, Int(tableLength))
        guard neededBlocks <= table.count / 8 else { throw Failure.invalidLayout }
        var referenceBlocks: [(firstCluster: Int, offset: UInt64)] = []
        for index in 0..<(table.count / 8) {
            if index.isMultiple(of: 256) { try check() }
            let offset = table.qcowInteger(8 * index, as: UInt64.self)
            if offset == 0 { continue }
            guard index < neededBlocks else { throw Failure.invalidLayout }
            try reserve(offset, bytes: cluster)
            referenceBlocks.append((index * refcountsPerBlock, offset))
        }

        let l1 = try fetch(l1Offset, l1Count * 8)
        var offsets = [UInt64](repeating: 0, count: guestClusters)
        for index in 0..<l1Count {
            try check()
            let word = l1.qcowInteger(8 * index, as: UInt64.self)
            if word == 0 { continue }
            let tableAddress = word & Self.offsetBits
            guard word & ~(Self.offsetBits | Self.copied) == 0, tableAddress != 0 else { throw Failure.invalidLayout }
            try reserve(tableAddress, bytes: cluster)
            let l2 = try fetch(tableAddress, Int(cluster))
            for slot in 0..<entriesPerL2 {
                if slot.isMultiple(of: 256) { try check() }
                let entry = l2.qcowInteger(8 * slot, as: UInt64.self)
                if entry == 0 { continue }
                let guest = index * entriesPerL2 + slot
                guard guest < guestClusters else { throw Failure.invalidLayout }
                if entry & Self.compressed != 0 { throw Failure.unsupportedImageEncoding }
                let zeroFlag: UInt64 = version == 3 ? Self.zero : 0
                guard entry & ~(Self.offsetBits | Self.copied | zeroFlag) == 0 else { throw Failure.invalidLayout }
                let address = entry & Self.offsetBits
                let isZero = entry & zeroFlag != 0
                if address == 0 {
                    guard isZero, entry & Self.copied == 0 else { throw Failure.invalidLayout }
                    continue
                }
                let guestLength = min(cluster, size - UInt64(guest) * cluster)
                try reserve(address, bytes: isZero ? 1 : guestLength)
                if !isZero { offsets[guest] = address }
            }
        }

        var confirmed = 0
        for (first, offset) in referenceBlocks {
            let block = try fetch(offset, Int(cluster))
            for index in 0..<refcountsPerBlock {
                if index.isMultiple(of: 256) { try check() }
                let slot = first + index
                let expected = slot < occupied.count ? occupied[slot] : 0
                guard block.qcowInteger(2 * index, as: UInt16.self) == UInt16(expected) else { throw Failure.invalidLayout }
                confirmed += Int(expected)
            }
        }
        guard confirmed == used else { throw Failure.invalidLayout }
        capacity = size
        clusterBytes = cluster
        guestOffsets = offsets
    }

    private static func checkHeaderExtensions(_ header: Data, version: UInt32) throws {
        let end: Int
        if version == 2 {
            end = 72
        } else {
            guard header.qcowInteger(72, as: UInt64.self) == 0,
                  header.qcowInteger(80, as: UInt64.self) & ~UInt64(1) == 0,
                  header.qcowInteger(88, as: UInt64.self) == 0,
                  header.qcowInteger(96, as: UInt32.self) == 4 else { throw Failure.unsupportedImageEncoding }
            end = Int(header.qcowInteger(100, as: UInt32.self))
            guard (104...(header.count - 8)).contains(end), end.isMultiple(of: 8), header[104..<end].allSatisfy({ $0 == 0 })
            else { throw Failure.unsupportedImageEncoding }
        }
        var next = end, sawFeatures = false
        while next <= header.count - 8 {
            let type = header.qcowInteger(next, as: UInt32.self)
            let bytes = Int(header.qcowInteger(next + 4, as: UInt32.self))
            next += 8
            if type == 0 {
                guard bytes == 0 else { throw Failure.invalidLayout }
                return
            }
            // This extension lists feature names. It does not enable features.
            guard type == 0x6803_f857, !sawFeatures, (48...4_096).contains(bytes), bytes.isMultiple(of: 48),
                  bytes <= header.count - next else { throw Failure.unsupportedImageEncoding }
            sawFeatures = true
            next += bytes
        }
        throw Failure.invalidLayout
    }

    func readGuest(at offset: UInt64, count: Int, from read: (UInt64, Int) throws -> Data) throws -> Data {
        guard (0...8 << 20).contains(count), offset <= capacity, UInt64(count) <= capacity - offset
        else { throw Failure.invalidLayout }
        var result = Data(count: count), done = 0
        while done < count {
            let cursor = offset + UInt64(done), index = Int(cursor / clusterBytes), local = cursor % clusterBytes
            let length = min(count - done, Int(clusterBytes - local))
            if guestOffsets[index] != 0 {
                let bytes = try read(guestOffsets[index] + local, length)
                guard bytes.count == length else { throw Failure.invalidLayout }
                result.replaceSubrange(done..<(done + length), with: bytes)
            }
            done += length
        }
        return result
    }

    private static func units(_ bytes: UInt64, per unit: UInt64) -> Int {
        Int((bytes + unit - 1) / unit)
    }

    var rawCopyLayout: DiskImageCopyLayout {
        .init(qcow2VirtualBytes: capacity, clusterBytes: clusterBytes, guestOffsets: guestOffsets.map { $0 == 0 ? nil : $0 })
    }
}

@_spi(ApplicationOwnership)
public struct QCOW2Conversion: Sendable, Equatable, CustomReflectable {
    private enum Source: Sendable, Equatable {
        case raw(RawDiskImageLayout)
        case qcow2(QCOW2DiskImage)
    }

    private let source: Source
    private let sourceBytes: UInt64
    public var capacity: UInt64 {
        switch source {
        case .raw(let layout): layout.byteCount
        case .qcow2(let image): image.capacity
        }
    }
    public var sourceIsQCOW2: Bool { if case .qcow2 = source { true } else { false } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func supports(_ row: FileEntry) -> Bool {
        guard RawDiskImageLayout.supports(row), let length = row.byteCount else { return false }
        switch row.url.pathExtension.lowercased() {
        case "qcow2": return (4 << 10...1 << 30).contains(length)
        case "img", "raw":
            return length >= 1 << 20 && length.isMultiple(of: 512) && AuthoredLayout(capacity: UInt64(length)) != nil
        default: return false
        }
    }

    public static func acceptsNewQCOW2Name(_ name: String) -> Bool { DiskImageCopyLayout.OutputFormat.qcow2.accepts(name) }

    public static func inspect(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> QCOW2Conversion {
        guard supports(row) else { throw RawDiskImageLayout.Failure.unsupported }
        let isQCOW2 = row.url.pathExtension.lowercased() == "qcow2"
        return try await RawDiskImageLayout.inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            try observe(byteCount: count, qcow2: isQCOW2, check: { try Task.checkCancellation() }) {
                try RawDiskImageLayout.read(fd, offset: $0, length: $1)
            }
        }
    }

    private static func observe(byteCount: UInt64, qcow2: Bool, check: () throws -> Void, read: (UInt64, Int) throws -> Data)
        throws -> QCOW2Conversion {
        guard (4 << 10...1 << 30).contains(byteCount) else { throw RawDiskImageLayout.Failure.unsupported }
        if qcow2 {
            let map = try QCOW2DiskImage(fileBytes: byteCount, check: check, read: read)
            guard map.capacity <= 1 << 30 else { throw RawDiskImageLayout.Failure.unsupported }
            return .init(source: .qcow2(map), sourceBytes: byteCount)
        }
        guard byteCount >= 1 << 20, byteCount.isMultiple(of: 512), AuthoredLayout(capacity: byteCount) != nil,
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw RawDiskImageLayout.Failure.unsupported }
        let layout = try RawDiskImageLayout.readImage(byteCount: byteCount, checkingOpticalVolume: true) { offset, length in
            try check()
            return try read(offset, length)
        }
        guard layout.imageFormat == .raw, layout.opticalVolume == nil, layout.logicalSectorBytes == 512,
              !layout.hasUnverifiedEmbeddedMap, !layout.hasUnverifiedExtendedPartition, !layout.partitions.isEmpty
        else { throw RawDiskImageLayout.Failure.unsupported }
        switch layout.scheme {
        case .guid, .masterBootRecord, .volumeOnly: break
        case .applePartitionMap: try RawDiskImageLayout.checkAppleMapWrapperInput(byteCount: byteCount, read: read)
        default: throw RawDiskImageLayout.Failure.unsupported
        }
        return .init(source: .raw(layout), sourceBytes: byteCount)
    }

    public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
        excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
        guard Self.supports(row), row.byteCount == Int64(sourceBytes),
              (row.url.pathExtension.lowercased() == "qcow2") == sourceIsQCOW2 else { throw FileOperationFailure.invalidRequest }
        let layout: DiskImageCopyLayout
        let checkOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
        switch source {
        case .qcow2(let map):
            layout = map.rawCopyLayout
            checkOutput = nil
        case .raw(let original):
            guard let authored = AuthoredLayout(capacity: capacity) else { throw FileOperationFailure.invalidRequest }
            let metadata = authored.metadata
            layout = authored.copying(with: metadata)
            checkOutput = { descriptor, count, check in
                func read(_ offset: UInt64, _ length: Int) throws -> Data {
                    try check()
                    return try RawDiskImageLayout.read(descriptor, offset: offset, length: length)
                }
                guard count == authored.fileBytes else { throw FileOperationFailure.destinationChanged }
                for region in metadata {
                    guard try read(region.offset, region.bytes.count) == region.bytes else { throw FileOperationFailure.destinationChanged }
                }
                let parsed = try QCOW2DiskImage(fileBytes: count, check: check, read: read)
                let guest = try RawDiskImageLayout.readImage(byteCount: parsed.capacity) { offset, length in
                    try parsed.readGuest(at: offset, count: length, from: read)
                }
                guard guest == original else { throw FileOperationFailure.destinationChanged }
            }
        }
        do {
            return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                outputFormat: sourceIsQCOW2 ? .raw : .qcow2, checkingOutput: checkOutput) { fd, count, check in
                    let fresh = try Self.observe(byteCount: UInt64(count), qcow2: sourceIsQCOW2, check: check) {
                        try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                    }
                    guard fresh == self else { throw FileOperationFailure.sourceChanged }
                    return layout
                }
        } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
        catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
        catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
        catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
    }

    struct AuthoredLayout: Sendable {
        private static let clusterBytes: UInt64 = 64 << 10
        private static let exclusive: UInt64 = 1 << 63
        private let capacity: UInt64
        private let guestClusters: Int
        private var cluster: UInt64 { Self.clusterBytes }
        private var entriesPerTable: Int { Int(cluster / 8) }
        private var tableCount: Int { (guestClusters + entriesPerTable - 1) / entriesPerTable }
        private var dataOffset: UInt64 { UInt64(4 + tableCount) * cluster }
        var fileBytes: UInt64 { dataOffset + UInt64(guestClusters) * cluster }

        init?(capacity: UInt64) {
            guard (1 << 20...1 << 30).contains(capacity), capacity.isMultiple(of: 512) else { return nil }
            self.capacity = capacity
            guestClusters = Int((capacity + Self.clusterBytes - 1) / Self.clusterBytes)
            guard fileBytes <= 1 << 30, fileBytes / cluster <= cluster / 2 else { return nil }
        }

        var metadata: [DiskImageCopyLayout.Replacement] {
            var header = Data(count: Int(cluster)), refTable = header, refBlock = header, l1 = header
            header.storeQCOW(UInt32(0x5146_49fb), at: 0)
            header.storeQCOW(UInt32(3), at: 4)
            header.storeQCOW(UInt32(16), at: 20)
            header.storeQCOW(capacity, at: 24)
            header.storeQCOW(UInt32(tableCount), at: 36)
            header.storeQCOW(3 * cluster, at: 40)
            header.storeQCOW(cluster, at: 48)
            header.storeQCOW(UInt32(1), at: 56)
            header.storeQCOW(UInt32(4), at: 96)
            header.storeQCOW(UInt32(104), at: 100)
            refTable.storeQCOW(2 * cluster, at: 0)
            for index in 0..<Int(fileBytes / cluster) { refBlock.storeQCOW(UInt16(1), at: 2 * index) }
            for index in 0..<tableCount { l1.storeQCOW(Self.exclusive | UInt64(4 + index) * cluster, at: 8 * index) }
            var regions = [header, refTable, refBlock, l1]
            for table in 0..<tableCount {
                var l2 = Data(count: Int(cluster))
                let first = table * entriesPerTable, length = min(entriesPerTable, guestClusters - first)
                for slot in 0..<length {
                    l2.storeQCOW(Self.exclusive | (dataOffset + UInt64(first + slot) * cluster), at: 8 * slot)
                }
                regions.append(l2)
            }
            return regions.enumerated().map { .init(offset: UInt64($0.offset) * cluster, bytes: $0.element) }
        }

        func copying(with metadata: [DiskImageCopyLayout.Replacement]) -> DiskImageCopyLayout {
            .init(range: 0..<capacity, outputByteCount: fileBytes, outputOffset: dataOffset, replacements: metadata)
        }
    }
}

private extension Data {
    func qcowInteger<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    mutating func storeQCOW<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        var bytes = value.bigEndian
        Swift.withUnsafeBytes(of: &bytes) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
