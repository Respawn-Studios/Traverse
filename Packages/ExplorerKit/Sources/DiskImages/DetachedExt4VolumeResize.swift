import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct Ext4VolumeResize: Sendable {
        fileprivate let volume: Ext4ImageVolume.SingleGroup
        public var sizesMiB: ClosedRange<Int> { volume.sizesMiB }
        public var byteCount: UInt64 { volume.byteCount }
        public var fileCount: Int { volume.fileCount }

        public func prepareCopy(of row: FileEntry, sizeMiB: Int, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsExt4VolumeResize(row), row.byteCount == Int64(byteCount),
                  sizesMiB.contains(sizeMiB), UInt64(sizeMiB) << 20 != byteCount else { throw FileOperationFailure.invalidRequest }
            let target = UInt64(sizeMiB) << 20
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, count, check in
                        guard count == target else { throw FileOperationFailure.destinationChanged }
                        let checked = try RawDiskImageLayout.checkedExt4Volume(byteCount: count) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard volume.preservesContents(in: checked) else { throw FileOperationFailure.destinationChanged }
                    }) { fd, count, check in
                        func readSource(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        let original = try RawDiskImageLayout.checkedExt4Volume(byteCount: UInt64(count), read: readSource)
                        guard original == volume else { throw FileOperationFailure.sourceChanged }
                        let resized = try original.resizing(to: sizeMiB)
                        let projected = try RawDiskImageLayout.checkedExt4Volume(byteCount: target) { offset, length in
                            try resized.readProjection(at: offset, count: length, readingSource: readSource)
                        }
                        guard original.preservesContents(in: projected) else { throw Failure.invalidLayout }
                        return resized
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch Failure.unsupported { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsExt4VolumeResize(_ row: FileEntry) -> Bool {
        supports(row) && ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(16 << 20)...Int64(128 << 20)).contains($0) && $0.isMultiple(of: 4_096) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectExt4VolumeResize(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> Ext4VolumeResize {
        guard supportsExt4VolumeResize(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            let volume = try checkedExt4Volume(byteCount: count) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            return .init(volume: volume)
        }
    }

    private static func checkedExt4Volume(byteCount: UInt64, read: (UInt64, Int) throws -> Data) throws -> Ext4ImageVolume.SingleGroup {
        let layout = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard layout.imageFormat == .raw, layout.scheme == .volumeOnly, !layout.hasUnverifiedEmbeddedMap,
              layout.opticalVolume == nil, layout.partitions.count == 1,
              let partition = layout.partitions.first, partition.bytes == 0..<byteCount else { throw Failure.unsupported }
        return try inspectExt4Volume(in: partition, reading: read)
    }

    static func inspectExt4Volume(in partition: Partition, reading read: (UInt64, Int) throws -> Data) throws -> Ext4ImageVolume.SingleGroup {
        let start = partition.bytes.lowerBound, length = UInt64(partition.bytes.count)
        guard let ext4 = partition.ext4Superblock, ext4.capacity == length,
              let label = ext4.volumeLabel, let volumeID = ext4.uuid else { throw Failure.unsupported }
        return try Ext4ImageVolume.inspectSingleGroup(byteCount: length, name: label, volumeID: volumeID) { offset, count in
            guard offset <= length, count >= 0, UInt64(count) <= length - offset else { throw Failure.invalidLayout }
            return try read(start + offset, count)
        }
    }
}
