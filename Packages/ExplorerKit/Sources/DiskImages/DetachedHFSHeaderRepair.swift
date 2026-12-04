import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct HFSHeaderRepair: Sendable, Equatable, CustomReflectable {
        public enum Side: Sendable, Equatable { case primary, alternate }

        public let side: Side
        public let format: HFSVolumeHeader.Format
        public let volumeLabel: String
        public let partitionID: Int?
        fileprivate let projected: RawDiskImageLayout
        fileprivate let proof: Data
        fileprivate let mutation: DiskImageCopyLayout
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsHFSHeaderRepair(row), row.byteCount == Int64(projected.byteCount) else {
                throw FileOperationFailure.sourceChanged
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots) {
                    fd, count, check in
                    let fresh = try RawDiskImageLayout.hfsHeaderRepair(byteCount: UInt64(count)) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard fresh == self else { throw FileOperationFailure.sourceChanged }
                    return fresh.mutation
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable, ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsHFSHeaderRepair(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw", "hfs", "hfsx"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(60 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 4_096) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectHFSHeaderRepair(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> HFSHeaderRepair {
        guard supportsHFSHeaderRepair(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try hfsHeaderRepair(byteCount: bytes) { offset, length in try read(fd, offset: offset, length: length) }
        }
    }

    private static func hfsHeaderRepair(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> HFSHeaderRepair {
        guard (60 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 4_096) else { throw Failure.unsupported }
        var metadata = SHA256()
        func observed(_ offset: UInt64, _ length: Int) throws -> Data {
            try Task.checkCancellation()
            guard offset <= byteCount, length >= 0, UInt64(length) <= byteCount - offset else { throw Failure.invalidLayout }
            let bytes = try read(offset, length)
            guard bytes.count == length else { throw Failure.changed }
            var position = offset.littleEndian, count = UInt64(length).littleEndian
            withUnsafeBytes(of: &position) { metadata.update(bufferPointer: $0) }
            withUnsafeBytes(of: &count) { metadata.update(bufferPointer: $0) }
            metadata.update(data: bytes)
            return bytes
        }
        let footer = try observed(byteCount - 512, 8)
        guard !footer.starts(with: "koly".utf8), !footer.elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        let original: RawDiskImageLayout?
        do { original = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: observed) }
        catch Failure.unsupported { original = nil }

        let candidates: [(id: Int?, bytes: Range<UInt64>)]
        if let original {
            guard original.imageFormat == .raw, original.opticalVolume == nil, !original.hasUnverifiedEmbeddedMap,
                  original.scheme == .guid || original.scheme == .applePartitionMap else { throw Failure.unsupported }
            let kind: PartitionKind = original.scheme == .guid ? .macOSExtended : .appleHFS
            candidates = original.partitions.filter { $0.kind == kind && $0.hfsVolumeHeader == nil }.map { ($0.id, $0.bytes) }
        } else { candidates = [(nil, 0..<byteCount)] }

        let blank = Data(count: 512)
        let repairs: [(id: Int?, bytes: Range<UInt64>, side: HFSHeaderRepair.Side, replacement: DiskImageCopyLayout.Replacement)]
        repairs = try candidates.compactMap { id, span in
            let length = span.upperBound - span.lowerBound
            guard (60 << 20...1 << 30).contains(length), length.isMultiple(of: 4_096), span.lowerBound.isMultiple(of: 4_096)
            else { return nil }
            let start = span.lowerBound + 1_024, end = span.upperBound - 1_024
            let primary = try observed(start, 512), alternate = try observed(end, 512)
            guard (primary == blank) != (alternate == blank) else { return nil }
            let side: HFSHeaderRepair.Side = primary == blank ? .primary : .alternate
            let survivor = side == .primary ? alternate : primary
            guard survivor[8..<12].elementsEqual("Trv1".utf8) || survivor[8..<12].elementsEqual("Trv2".utf8) else { return nil }
            let replacement = DiskImageCopyLayout.Replacement(offset: side == .primary ? start : end,
                expecting: blank, bytes: survivor)
            return (id, span, side, replacement)
        }
        guard repairs.count == 1, let target = repairs.first else { throw Failure.unsupported }
        let mutation = DiskImageCopyLayout(range: 0..<byteCount, replacements: [target.replacement])
        let projected = try readImage(byteCount: byteCount, checkingOpticalVolume: true) {
            try mutation.readProjection(at: $0, count: $1, readingSource: observed)
        }
        let otherPartitions = original?.partitions.filter { $0.id != target.id } ?? []
        guard projected.imageFormat == .raw, projected.opticalVolume == nil, !projected.hasUnverifiedEmbeddedMap,
              projected.scheme == (original?.scheme ?? .volumeOnly), projected.diskGUID == original?.diskGUID,
              projected.logicalSectorBytes == original?.logicalSectorBytes,
              projected.partitions.filter({ $0.bytes != target.bytes }) == otherPartitions,
              let repaired = projected.partitions.first(where: { $0.bytes == target.bytes }),
              repaired.id == (target.id ?? 1), repaired.guidEntry == original?.partitions.first(where: { $0.id == target.id })?.guidEntry,
              let hfs = repaired.hfsVolumeHeader, hfs.capacity == UInt64(target.bytes.count),
              !hfs.reportsJournal, let catalog = hfs.checkedCatalog else { throw Failure.invalidLayout }
        // The checked catalog reconstructs the clean Traverse header, special
        // file extents, catalog records, and allocation bitmap before admission.
        return .init(side: target.side, format: hfs.format, volumeLabel: catalog.volumeLabel, partitionID: target.id,
                     projected: projected, proof: Data(metadata.finalize()), mutation: mutation)
    }
}
