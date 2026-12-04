import CryptoKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    struct CheckedCompressedDMG: Equatable, Sendable {
        let fileBytes: UInt64
        let guestBytes: UInt64
        let envelope: UDIFDiskImage.CompressedEvidence
        let packedSHA256: Data
        let payload: DiskImageCopyLayout.PayloadIntegrity

        init(inspecting image: inout UDIFDiskImage, fileBytes: UInt64, read: UDIFDiskImage.Read) throws {
            guard (1 << 20...1 << 30).contains(image.byteCount), let envelope = image.compressedEvidence else {
                throw Failure.unsupportedImageEncoding
            }
            var hash = SHA256()
            let verified = try image.streamCompressedPayload(read: read, check: { try Task.checkCancellation() }) {
                hash.update(data: $0)
            }
            self.fileBytes = fileBytes
            guestBytes = image.byteCount
            self.envelope = envelope
            packedSHA256 = verified.packedSHA256
            payload = .init(crc32: verified.guestCRC32, sha256: Data(hash.finalize()))
        }

        func readImage(_ fd: Int32, check: @Sendable () throws -> Void) throws -> UDIFDiskImage {
            guard let image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingCompressedPayload: true, read: {
                try check()
                return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
            }), image.compressedEvidence == envelope, image.byteCount == guestBytes else {
                throw FileOperationFailure.sourceChanged
            }
            return image
        }

        func prepareRawCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations,
            prepareEdit: (@Sendable (Int32, @Sendable () throws -> Void) throws -> UDIFCopyEdit)? = nil
        ) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.isDMGSuffix(row), row.byteCount == Int64(fileBytes) else {
                throw FileOperationFailure.sourceChanged
            }
            return try await operations.prepareUDIFPayloadCopy(row, named: name, observing: selection,
                chosenCloudRoots: roots, guestBytes: guestBytes, guestSHA256: payload.sha256,
                validateEnvelope: { fd, check in
                    do { _ = try readImage(fd, check: check) }
                    catch is Failure { throw FileOperationFailure.sourceChanged }
                }, readPayload: { fd, check, consume in
                    do {
                        var image = try readImage(fd, check: check)
                        let verified = try image.streamCompressedPayload(read: { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }, check: check, consume: consume)
                        guard verified.packedSHA256 == packedSHA256, verified.guestCRC32 == payload.crc32
                        else { throw FileOperationFailure.sourceChanged }
                    } catch is Failure { throw FileOperationFailure.sourceChanged }
                }, prepareEdit: prepareEdit)
        }
    }

    @_spi(ApplicationOwnership)
    public struct ReadOnlyDMGConversion: Sendable, CustomReflectable {
        fileprivate let inspected: RawDiskImageLayout
        fileprivate let envelope: UDIFDiskImage.ContiguousEvidence?
        fileprivate let compressed: CheckedCompressedDMG?
        fileprivate let inputSize: UInt64
        fileprivate let payload: DiskImageCopyLayout.PayloadIntegrity
        public var sourceIsDMG: Bool { envelope != nil || compressed != nil }
        public var byteCount: UInt64 { inspected.byteCount }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsReadOnlyDMGConversion(row), row.byteCount == Int64(inputSize),
                  RawDiskImageLayout.isDMGSuffix(row) == sourceIsDMG else { throw FileOperationFailure.sourceChanged }
            do {
                if let compressed {
                    return try await compressed.prepareRawCopy(of: row, named: name, observing: selection,
                        excluding: roots, using: operations)
                }
                let footer: Data? = try sourceIsDMG ? nil : UDIFImageFooter(guestBytes: byteCount).encode(crc: payload.crc32)
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: sourceIsDMG ? .raw : .readOnlyDMG) { fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard UInt64(count) == inputSize else { throw FileOperationFailure.sourceChanged }
                    let current = try RawDiskImageLayout.checkedReadOnlyDMGSource(byteCount: inputSize, dmg: sourceIsDMG, read: read)
                    guard current.geometry == inspected, current.envelope == envelope else { throw FileOperationFailure.sourceChanged }
                    let outputBytes = byteCount + UInt64(footer?.count ?? 0)
                    let patches: [DiskImageCopyLayout.Replacement] = footer.map { [.init(offset: byteCount, bytes: $0)] } ?? []
                    let copy = DiskImageCopyLayout(range: 0..<byteCount, outputByteCount: outputBytes,
                        replacements: patches, sourcePayloadIntegrity: payload)
                    if footer != nil {
                        let projected = try RawDiskImageLayout.checkedReadOnlyDMGSource(byteCount: outputBytes, dmg: true) { offset, length in
                            try copy.readProjection(at: offset, count: length, readingSource: read)
                        }
                        guard projected.geometry == inspected, projected.envelope?.checksum == payload.crc32
                        else { throw RawDiskImageLayout.Failure.invalidLayout }
                    }
                    return copy
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    private static func isDMGSuffix(_ row: FileEntry) -> Bool { ["dmg", "udif"].contains(row.url.pathExtension.lowercased()) }

    @_spi(ApplicationOwnership)
    public static func supportsReadOnlyDMGConversion(_ row: FileEntry) -> Bool {
        guard supports(row), let bytes = row.byteCount, bytes <= 1 << 30 else { return false }
        if isDMGSuffix(row) { return true }
        return ["img", "raw"].contains(row.url.pathExtension.lowercased())
            && (64...1_023).contains(bytes >> 20) && bytes.isMultiple(of: 1 << 20)
    }

    @_spi(ApplicationOwnership)
    public static func inspectReadOnlyDMGConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ReadOnlyDMGConversion {
        guard supportsReadOnlyDMGConversion(row) else { throw Failure.unsupported }
        let sourceIsDMG = isDMGSuffix(row)
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            if sourceIsDMG, var image = try UDIFDiskImage.open(fileBytes: count, checkingCompressedPayload: true, read: read),
               image.compressedEvidence != nil {
                guard (1 << 20...1 << 30).contains(image.byteCount) else { throw Failure.unsupported }
                let geometry = try readImage(byteCount: image.byteCount, checkingOpticalVolume: true) { offset, length in
                    try image.readBytes(at: offset, length: length, read: read)
                }
                try requireConvertibleDMGGeometry(geometry)
                let compressed = try CheckedCompressedDMG(inspecting: &image, fileBytes: count, read: read)
                return .init(inspected: geometry, envelope: nil, compressed: compressed, inputSize: count, payload: compressed.payload)
            }
            let source = try checkedReadOnlyDMGSource(byteCount: count, dmg: sourceIsDMG, read: read)
            // CRC is part of the envelope. SHA-256 binds the bytes reviewed
            // here to the payload the publisher later reads from the source.
            let payload = try contiguousImageIntegrity(guestBytes: source.geometry.byteCount,
                expecting: source.envelope?.checksum, read: read)
            return .init(inspected: source.geometry, envelope: source.envelope, compressed: nil, inputSize: count, payload: payload)
        }
    }

    static func contiguousImageIntegrity(guestBytes: UInt64, expecting checksum: UInt32?,
        read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout.PayloadIntegrity {
        var crc: UInt32 = 0, hash = SHA256()
        var offset: UInt64 = 0
        while offset < guestBytes {
            let length = Int(min(64 << 10, guestBytes - offset))
            let data = try read(offset, length)
            guard data.count == length else { throw Failure.changed }
            crc = UDIFImageFooter.checksum(data, updating: crc)
            hash.update(data: data)
            offset += UInt64(length)
        }
        guard checksum.map({ $0 == crc }) ?? true else { throw Failure.invalidLayout }
        return .init(crc32: crc, sha256: Data(hash.finalize()))
    }

    private static func checkedReadOnlyDMGSource(byteCount: UInt64, dmg: Bool,
        read: (UInt64, Int) throws -> Data) throws -> (geometry: Self, envelope: UDIFDiskImage.ContiguousEvidence?) {
        guard (1 << 20...1 << 30).contains(byteCount) else { throw Failure.unsupported }
        let geometry: Self, envelope: UDIFDiskImage.ContiguousEvidence?
        if dmg {
            guard let image = try UDIFDiskImage.open(fileBytes: byteCount, checkingContiguousPayload: true, read: read),
                  let known = image.contiguousEvidence,
                  image.byteCount <= byteCount else { throw Failure.unsupportedImageEncoding }
            geometry = try readImage(byteCount: image.byteCount, checkingOpticalVolume: true) { offset, length in
                guard offset <= image.byteCount, length >= 0, UInt64(length) <= image.byteCount - offset else { throw Failure.invalidLayout }
                return try read(offset, length)
            }
            envelope = known
        } else {
            guard try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupportedImageEncoding }
            geometry = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
            guard geometry.byteCount == byteCount else { throw Failure.invalidLayout }
            envelope = nil
        }
        try requireConvertibleDMGGeometry(geometry)
        return (geometry, envelope)
    }

    private static func requireConvertibleDMGGeometry(_ geometry: Self) throws {
        guard geometry.imageFormat == .raw, geometry.opticalVolume == nil, !geometry.hasUnverifiedEmbeddedMap,
              !geometry.hasUnverifiedExtendedPartition, geometry.byteCount >= 1 << 20,
              geometry.logicalSectorBytes == 512 || geometry.logicalSectorBytes == nil && geometry.scheme == .volumeOnly,
              geometry.scheme == .guid || geometry.scheme == .masterBootRecord || geometry.scheme == .volumeOnly
        else { throw Failure.unsupported }
    }
}
