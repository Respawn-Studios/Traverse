import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    /// Rebuild just the block-zero locator of a detached APFS data container
    /// from its surviving, independently checked checkpoint records.
    @_spi(ApplicationOwnership)
    public struct APFSHeaderRepair: Sendable, Equatable, CustomReflectable {
        public let partitionID: Int?
        public let transaction: UInt64
        public let volumeCount: Int
        public var rawSourceFormat: String? { mapped?.formatName }
        public var usesAppleFileSystemCheck: Bool { extent.count >= 64 << 20 }
        fileprivate let byteCount: UInt64
        fileprivate let mapped: MappedGUIDImage?
        fileprivate let projected: RawDiskImageLayout
        fileprivate let extent: Range<UInt64>
        fileprivate let proof: Data
        fileprivate let header: DiskImageCopyLayout.Replacement
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations,
                                apfsVerificationDirectory: URL? = nil) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            guard RawDiskImageLayout.supportsAPFSHeaderRepair(row), row.byteCount == Int64(mapped?.sourceBytes ?? byteCount),
                  suffix != "apfs" || partitionID == nil, (mapped != nil) == MappedGUIDImage.supports(row),
                  mapped.map({ $0.fileExtension == suffix }) != false else {
                throw FileOperationFailure.sourceChanged
            }
            let filesystemCheck: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
            if usesAppleFileSystemCheck {
                guard extent == 0..<byteCount || apfsVerificationDirectory != nil else { throw FileOperationFailure.unavailable }
                filesystemCheck = { fd, count, check in
                    guard count == byteCount else { throw FileOperationFailure.destinationChanged }
                    let verified: Bool
                    if extent == 0..<count { verified = try APFSImageVolume.verifyReadOnly(fd, check: check) }
                    else if let apfsVerificationDirectory {
                        verified = try APFSImageVolume.verifyReadOnlyPartition(fd, extent: extent,
                            scratchDirectory: apfsVerificationDirectory, excluding: roots, check: check)
                    } else { throw FileOperationFailure.unavailable }
                    guard verified else { throw FileOperationFailure.unsupported }
                }
            } else { filesystemCheck = nil }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, count, check in
                        try verifyOutput(byteCount: count) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                    }, checkingReadOnlyOutput: filesystemCheck) { fd, count, check in
                    let fresh = try RawDiskImageLayout.checkedAPFSHeaderRepair(suffix: suffix, fileBytes: UInt64(count), check: check) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard fresh == self else { throw FileOperationFailure.sourceChanged }
                    let mutation = RawDiskImageLayout.rebuildingAPFSHeader(fresh.header, in: fresh.extent, byteCount: fresh.byteCount)
                    if let mapped { return try mapped.layout.applyingMappedPartitionEdit(mutation) }
                    return mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }

        private func verifyOutput(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws {
            guard byteCount == self.byteCount,
                  try read(header.offset, header.bytes.count) == header.bytes,
                  try RawDiskImageLayout.readLayout(byteCount: byteCount, read: read) == projected
            else { throw FileOperationFailure.destinationChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsAPFSHeaderRepair(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) { return row.byteCount.map { $0 <= (1 << 30) + 512 } == true }
        return supports(row) && ["img", "raw", "apfs"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(1 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectAPFSHeaderRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> APFSHeaderRepair {
        guard supportsAPFSHeaderRepair(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try checkedAPFSHeaderRepair(suffix: suffix, fileBytes: bytes, check: { try Task.checkCancellation() }) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    private static let repairAPFSBlock = 4_096

    private static func rebuildingAPFSHeader(_ patch: DiskImageCopyLayout.Replacement, in extent: Range<UInt64>,
        byteCount: UInt64) -> DiskImageCopyLayout {
        .init(range: 0..<byteCount, replacements: [patch], partitionSource: .rebuildAPFSHeader(extent))
    }

    private static func checkedAPFSHeaderRepair(suffix: String, fileBytes: UInt64, check: () throws -> Void,
        read: (UInt64, Int) throws -> Data) throws -> APFSHeaderRepair {
        if suffix == "vhdx" || suffix == "qcow2" {
            let mapped = try MappedGUIDImage(extension: suffix, fileBytes: fileBytes, check: check, read: read)
            let guest = mapped.layout
            return try apfsHeaderRepair(byteCount: mapped.capacity, bare: false, mapped: mapped, check: check) { offset, length in
                try guest.readProjection(at: offset, count: length, readingSource: read)
            }
        }
        // Authored standalone images usually end in .img. A fully erased
        // first block can be considered a standalone locator only when no
        // primary or backup map survives and the checkpoint covers the file.
        let bare = try suffix == "apfs" || fileBytes >= 64 << 20 && fileBytes.isMultiple(of: UInt64(repairAPFSBlock))
            && read(0, repairAPFSBlock).allSatisfy({ $0 == 0 })
        return try apfsHeaderRepair(byteCount: fileBytes, bare: bare, mapped: nil, check: check, read: read)
    }

    private static func apfsHeaderRepair(byteCount: UInt64, bare: Bool, mapped: MappedGUIDImage?,
        check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws -> APFSHeaderRepair {
        let block = UInt64(repairAPFSBlock)
        guard (1 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8),
              try !read(byteCount - 512, 4).elementsEqual("koly".utf8) else { throw Failure.unsupported }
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
        let layout: Self?, target: Partition?, span: Range<UInt64>
        if bare {
            for size in [UInt64(512), 1_024, 2_048, 4_096] where byteCount.isMultiple(of: size) {
                guard try !observed(size, 8).elementsEqual("EFI PART".utf8),
                      try !observed(byteCount - size, 8).elementsEqual("EFI PART".utf8) else { throw Failure.unsupported }
            }
            guard try iso9660Volume(byteCount: byteCount, read: observed) == nil else { throw Failure.unsupported }
            layout = nil; target = nil; span = 0..<byteCount
        } else {
            let image: Self
            if let mapped {
                let checked = try checkedGUIDImage(byteCount: byteCount, read: observed)
                guard UInt64(checked.sector) == mapped.logicalSectorBytes else { throw Failure.unsupported }
                image = checked.geometry
            } else {
                image = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: observed)
            }
            guard image.imageFormat == .raw, image.scheme == .guid, image.opticalVolume == nil,
                  !image.hasUnverifiedEmbeddedMap, [512, 4_096].contains(image.logicalSectorBytes ?? 0) else {
                throw Failure.unsupported
            }
            let candidates = image.partitions.filter { $0.kind == .apfs && $0.apfsHeader == nil }
            guard candidates.count == 1, let missing = candidates.first else { throw Failure.unsupported }
            layout = image; target = missing; span = missing.bytes
        }
        let length = span.upperBound - span.lowerBound
        guard length >= 1 << 20, length.isMultiple(of: block), span.lowerBound.isMultiple(of: block) else {
            throw Failure.unsupported
        }
        func readBlock(_ index: UInt64) throws -> Data {
            guard index < length / block else { throw Failure.invalidLayout }
            return try observed(span.lowerBound + index * block, repairAPFSBlock)
        }
        let erased = try readBlock(0)
        guard erased.allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
        let latest = try recoveryCheckpoint(blocks: length / block, readBlock: readBlock)
        let transaction = latest.word(16, UInt64.self)
        try checkRecoveryCheckpointData(latest, blocks: length / block, readBlock: readBlock)
        var primary = latest
        // These six descriptor/data indices have no meaning at block zero.
        primary.resetBytes(in: 128..<152)
        var checksum = primary.apfsChecksum.littleEndian
        withUnsafeBytes(of: &checksum) { primary.replaceSubrange(0..<8, with: $0) }
        let patch = DiskImageCopyLayout.Replacement(offset: span.lowerBound, expecting: erased, bytes: primary)
        let mutation = rebuildingAPFSHeader(patch, in: span, byteCount: byteCount)
        let projected = try readLayout(byteCount: byteCount) {
            try mutation.readProjection(at: $0, count: $1, readingSource: observed)
        }
        let unchanged = layout?.partitions.filter { $0.id != target?.id } ?? []
        guard projected.scheme == (bare ? .volumeOnly : .guid), projected.diskGUID == layout?.diskGUID,
              !projected.hasUnverifiedEmbeddedMap,
              bare || projected.logicalSectorBytes == layout?.logicalSectorBytes
                  && projected.guidUnallocatedRanges == layout?.guidUnallocatedRanges,
              projected.partitions.count == (layout?.partitions.count ?? 1),
              projected.partitions.filter({ $0.bytes != span }) == unchanged,
              let repaired = projected.partitions.first(where: { $0.bytes == span }), repaired.kind == .apfs,
              repaired.guidEntry == target?.guidEntry, let container = repaired.apfsHeader,
              container.blockBytes == repairAPFSBlock, container.capacity == length, container.hasSinglePhysicalStore,
              let checkpoint = container.checkpoint, checkpoint.transaction == transaction,
              let volumes = container.volumes, (1...8).contains(volumes.count), volumes.count == checkpoint.volumeReferences,
              Set(volumes.map(\.uuid)).count == volumes.count,
              volumes.allSatisfy({ $0.role == .unassigned && $0.volumeGroup == nil && $0.encryptionFlags == .unencrypted })
        else { throw Failure.invalidLayout }
        return .init(partitionID: target?.id, transaction: transaction, volumeCount: volumes.count, byteCount: byteCount,
                     mapped: mapped, projected: projected, extent: span, proof: Data(metadata.finalize()), header: patch)
    }

    private static func recoveryCheckpoint(blocks: UInt64, readBlock: (UInt64) throws -> Data) throws -> Data {
        var latest: Data?, transactions = Set<UInt64>()
        // The repair admits the contiguous descriptor ring starting at block 1.
        // Scan only its bounded possible extent and require one agreeing geometry.
        for address in 1...min(256, blocks - 1) {
            let body = try readBlock(address)
            guard body[32..<36].elementsEqual("NXSB".utf8), body.word(8, UInt64.self) == 1,
                  body.word(24, UInt32.self) == 0x8000_0001, body.word(28, UInt32.self) == 0,
                  body.word(0, UInt64.self) == body.apfsChecksum else { continue }
            let descriptorCount = UInt64(body.word(104, UInt32.self))
            let first = UInt64(body.word(136, UInt32.self)), length = UInt64(body.word(140, UInt32.self))
            let transaction = body.word(16, UInt64.self)
            guard body.word(36, UInt32.self) == UInt32(repairAPFSBlock), body.word(40, UInt64.self) == blocks,
                  body.word(56, UInt64.self) == 0, body.word(64, UInt64.self) == 2,
                  !body[72..<88].allSatisfy({ $0 == 0 }), body[0x500..<0x510].allSatisfy({ $0 == 0 }),
                  body.word(112, UInt64.self) == 1, (2...256).contains(descriptorCount), descriptorCount < blocks,
                  address <= descriptorCount, (2...descriptorCount).contains(length), first < descriptorCount,
                  (first + length - 1) % descriptorCount == address - 1,
                  UInt64(body.word(128, UInt32.self)) == address % descriptorCount,
                  transaction > 0, transactions.insert(transaction).inserted else { throw Failure.invalidLayout }
            if let existing = latest {
                guard existing[32..<88] == body[32..<88], existing[104..<128] == body[104..<128] else {
                    throw Failure.invalidLayout
                }
                if existing.word(16, UInt64.self) > transaction { continue }
            }
            latest = body
        }
        guard let latest else { throw Failure.unsupported }
        return latest
    }

    private static func checkRecoveryCheckpointData(_ header: Data, blocks: UInt64, readBlock: (UInt64) throws -> Data) throws {
        let descriptors = UInt64(header.word(104, UInt32.self))
        let descriptorIndex = UInt64(header.word(136, UInt32.self)), descriptorLength = UInt64(header.word(140, UInt32.self))
        let dataBlocks = UInt64(header.word(108, UInt32.self)), dataBase = header.word(120, UInt64.self)
        let dataIndex = UInt64(header.word(144, UInt32.self)), dataLength = UInt64(header.word(148, UInt32.self))
        let transaction = header.word(16, UInt64.self)
        guard dataBlocks > 0, dataBase > descriptors, dataBase < blocks, dataBlocks <= blocks - dataBase,
              dataIndex < dataBlocks, (1...min(64, dataBlocks)).contains(dataLength),
              UInt64(header.word(132, UInt32.self)) == (dataIndex + dataLength) % dataBlocks
        else { throw Failure.invalidLayout }
        let expected = Set((0..<dataLength).map { dataBase + (dataIndex + $0) % dataBlocks })
        let volumes = Set((0..<100).map { header.word(184 + 8 * $0, UInt64.self) }.filter { $0 != 0 })
        let required: [(object: UInt64, type: UInt32)] = [
            (header.word(152, UInt64.self), 0x8000_0005), (header.word(168, UInt64.self), 0x8000_0011),
        ]
        var addresses = Set<UInt64>(), objects = Set<UInt64>(), found = Set<UInt64>()
        for offset in 0..<(descriptorLength - 1) {
            let address = 1 + (descriptorIndex + offset) % descriptors
            let map = try readBlock(address)
            let count = Int(map.word(36, UInt32.self))
            guard map.word(8, UInt64.self) == address, map.word(16, UInt64.self) == transaction,
                  map.word(24, UInt32.self) == 0x4000_000c, map.word(28, UInt32.self) == 0,
                  map.word(0, UInt64.self) == map.apfsChecksum,
                  map.word(32, UInt32.self) == (offset == descriptorLength - 2 ? 1 : 0),
                  (1...min(Int(dataLength), (map.count - 40) / 40)).contains(count) else { throw Failure.invalidLayout }
            for index in 0..<count {
                let row = 40 + 40 * index
                let type = map.word(row, UInt32.self), subtype = map.word(row + 4, UInt32.self)
                let volume = map.word(row + 16, UInt64.self), oid = map.word(row + 24, UInt64.self), target = map.word(row + 32, UInt64.self)
                guard type & 0xc000_0000 == 0x8000_0000, map.word(row + 8, UInt32.self) == UInt32(repairAPFSBlock),
                      map.word(row + 12, UInt32.self) == 0, volume == 0 || volumes.contains(volume),
                      oid > 0, objects.insert(oid).inserted, expected.contains(target), addresses.insert(target).inserted
                else { throw Failure.invalidLayout }
                let record = try readBlock(target)
                guard record.word(0, UInt64.self) == record.apfsChecksum, record.word(8, UInt64.self) == oid,
                      record.word(16, UInt64.self) == transaction, record.word(24, UInt32.self) == type,
                      record.word(28, UInt32.self) == subtype else { throw Failure.invalidLayout }
                if volume == 0, subtype == 0, required.contains(where: { $0.object == oid && $0.type == type }) { found.insert(oid) }
            }
        }
        guard addresses == expected, found.count == required.count else { throw Failure.invalidLayout }
    }
}

private extension Data {
    func word<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
