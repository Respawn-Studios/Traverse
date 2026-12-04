import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct Ext4SuperblockRepair: Sendable, Equatable, CustomReflectable {
        public let group: Int
        public let volumeLabel: String
        public let partitionID: Int?
        public var rawSourceFormat: String? { mapped?.formatName }
        fileprivate let byteCount: UInt64
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let proof: SHA256.Digest
        fileprivate let mutation: DiskImageCopyLayout
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            guard RawDiskImageLayout.supportsExt4SuperblockRepair(row), row.byteCount == Int64(mapped?.sourceBytes ?? byteCount),
                  (mapped != nil) == MappedGUIDImage.supports(row), mapped.map({ $0.fileExtension == suffix }) != false else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.checkedExt4SuperblockRepair(suffix: suffix, fileBytes: UInt64(count), check: check) {
                        offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard fresh == self else { throw FileOperationFailure.sourceChanged }
                    if let mapped { return try mapped.layout.applyingMappedPartitionEdit(fresh.mutation) }
                    return fresh.mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable, ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsExt4SuperblockRepair(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) {
            return row.byteCount.map { $0 > Int64(Ext4ImageVolume.groupBytes) && $0 <= (1 << 30) + 512 } == true
        }
        return supports(row) && ["img", "raw", "ext4"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { $0 > Int64(Ext4ImageVolume.groupBytes) && $0 <= 1 << 30 && $0.isMultiple(of: 4_096) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectExt4SuperblockRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> Ext4SuperblockRepair {
        guard supportsExt4SuperblockRepair(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try checkedExt4SuperblockRepair(suffix: suffix, fileBytes: bytes, check: { try Task.checkCancellation() }) { offset, length in
                try read(fd, offset: offset, length: length)
            }
        }
    }

    private static func checkedExt4SuperblockRepair(suffix: String, fileBytes: UInt64, check: () throws -> Void,
        read: (UInt64, Int) throws -> Data) throws -> Ext4SuperblockRepair {
        if suffix == "vhdx" || suffix == "qcow2" {
            let mapped = try MappedGUIDImage(extension: suffix, fileBytes: fileBytes, check: check, read: read)
            let guest = mapped.layout
            return try ext4SuperblockRepair(byteCount: mapped.capacity, mapped: mapped, check: check) {
                try guest.readProjection(at: $0, count: $1, readingSource: read)
            }
        }
        return try ext4SuperblockRepair(byteCount: fileBytes, mapped: nil, check: check, read: read)
    }

    private struct Ext4ErasedSuperblock {
        let group: Int
        let partitionID: Int?
        let span: Range<UInt64>
        let patch: DiskImageCopyLayout.Replacement
    }

    private static func ext4SuperblockRepair(byteCount: UInt64, mapped: MappedGUIDImage?, check: () throws -> Void,
        read: (UInt64, Int) throws -> Data) throws -> Ext4SuperblockRepair {
        guard byteCount > Ext4ImageVolume.groupBytes, byteCount <= 1 << 30, byteCount.isMultiple(of: 4_096)
        else { throw Failure.unsupported }
        var metadata = SHA256()
        func observed(_ offset: UInt64, _ length: Int) throws -> Data {
            try check()
            guard offset <= byteCount, length >= 0, UInt64(length) <= byteCount - offset else { throw Failure.invalidLayout }
            let bytes = try read(offset, length)
            guard bytes.count == length else { throw Failure.changed }
            var position = offset.littleEndian, count = UInt64(length).littleEndian
            withUnsafeBytes(of: &position) { metadata.update(bufferPointer: $0) }
            withUnsafeBytes(of: &count) { metadata.update(bufferPointer: $0) }
            metadata.update(data: bytes)
            return bytes
        }
        let original: Self?
        if let mapped {
            let checked = try checkedGUIDImage(byteCount: byteCount, read: observed)
            guard UInt64(checked.sector) == mapped.logicalSectorBytes else { throw Failure.unsupported }
            original = checked.geometry
        } else {
            do { original = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: observed) }
            catch Failure.unsupported { original = nil }
        }
        let candidates: [(id: Int?, span: Range<UInt64>)]
        if let original {
            guard original.imageFormat == .raw, original.opticalVolume == nil, !original.hasUnverifiedEmbeddedMap else { throw Failure.unsupported }
            switch original.scheme {
            case .volumeOnly:
                guard original.partitions.count == 1, original.partitions.first?.kind == .ext4 else { throw Failure.unsupported }
                candidates = [(nil, 0..<byteCount)]
            case .guid:
                candidates = original.partitions.filter { $0.kind == .linuxData }.map { ($0.id, $0.bytes) }
            default: throw Failure.unsupported
            }
        } else {
            // A standalone image with an erased primary has no recognized
            // filesystem yet. Its reserved boot area must still be blank.
            guard try observed(0, 1_024) == Data(count: 1_024) else { throw Failure.unsupported }
            candidates = [(nil, 0..<byteCount)]
        }
        let repairs = try candidates.compactMap { id, span in try erasedExt4Superblock(in: span, partition: id, read: observed) }
        guard repairs.count == 1, let target = repairs.first else { throw Failure.unsupported }
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [target.patch],
            partitionSource: .rebuildExt4Superblock(target.span, group: target.group))
        func projected(_ offset: UInt64, _ length: Int) throws -> Data {
            try mutation.readProjection(at: offset, count: length, readingSource: observed)
        }
        let layout = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: projected)
        let oldPartition = original?.partitions.first { $0.bytes == target.span }
        guard layout.scheme == (original?.scheme ?? .volumeOnly), layout.imageFormat == .raw, layout.opticalVolume == nil,
              !layout.hasUnverifiedEmbeddedMap, layout.diskGUID == original?.diskGUID, layout.logicalSectorBytes == original?.logicalSectorBytes,
              layout.partitions.filter({ $0.bytes != target.span }) == (original?.partitions.filter { $0.bytes != target.span } ?? []),
              let repaired = layout.partitions.first(where: { $0.bytes == target.span }),
              repaired.id == (target.partitionID ?? 1), repaired.guidEntry == oldPartition?.guidEntry,
              let volume = repaired.ext4Superblock, let label = volume.volumeLabel, let uuid = volume.uuid,
              volume.capacity == UInt64(target.span.count) else { throw Failure.invalidLayout }
        do {
            try Ext4ImageVolume.checkSuperblockRecoveryLayout(byteCount: volume.capacity, name: label, volumeID: uuid) { offset, length in
                guard offset <= volume.capacity, length >= 0, UInt64(length) <= volume.capacity - offset else { throw Failure.invalidLayout }
                return try projected(target.span.lowerBound + offset, length)
            }
        } catch FileOperationFailure.unsupported { throw Failure.invalidLayout }
        return .init(group: target.group, volumeLabel: label, partitionID: target.partitionID, byteCount: byteCount,
                     mapped: mapped, proof: metadata.finalize(), mutation: mutation)
    }

    private static func erasedExt4Superblock(in span: Range<UInt64>, partition: Int?,
                                             read: (UInt64, Int) throws -> Data) throws -> Ext4ErasedSuperblock? {
        let start = span.lowerBound, length = UInt64(span.count)
        guard start.isMultiple(of: 4_096), length.isMultiple(of: 4_096), length > Ext4ImageVolume.groupBytes else { return nil }
        let positions: [(group: Int, offset: UInt64)] = Ext4ImageVolume.sparseSuperblockGroups.compactMap { group in
            guard let offset = Ext4ImageVolume.superblockOffset(in: group), offset + 1_024 <= length else { return nil }
            return (group, start + offset)
        }
        let copies = try positions.map { try read($0.offset, 1_024) }
        let blank = Data(count: 1_024)
        let empty = copies.indices.filter { copies[$0] == blank }
        guard empty.count == 1, let erased = empty.first, let survivor = copies.first(where: { $0 != blank }) else { return nil }
        func superblock(for group: Int) -> Data {
            var block = survivor
            block[0x5a] = UInt8(group)
            block[0x5b] = 0
            let checksum = Ext4Checksum.compute(block.prefix(0x3fc)).littleEndian
            withUnsafeBytes(of: checksum) { block.replaceSubrange(0x3fc..<0x400, with: $0) }
            return block
        }
        guard copies.indices.allSatisfy({ $0 == erased || copies[$0] == superblock(for: positions[$0].group) }) else { return nil }
        let (group, offset) = positions[erased]
        return .init(group: group, partitionID: partition, span: span,
            patch: .init(offset: offset, expecting: blank, bytes: superblock(for: group)))
    }
}
