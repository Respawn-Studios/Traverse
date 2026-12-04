@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// A checked flat VHD extent and its exact footer for separate image edits.
struct DetachedFixedVHD: Sendable, Equatable {
    let footer: Data
    let capacity: UInt64
    var fileBytes: UInt64 { capacity + UInt64(footer.count) }

    init(fileBytes: UInt64, read: (UInt64, Int) throws -> Data) throws {
        let footerLength = UInt64(FixedVHDFooter.size)
        guard (UInt64(1 << 20) + footerLength...UInt64(1 << 30)).contains(fileBytes), fileBytes.isMultiple(of: 512)
        else { throw RawDiskImageLayout.Failure.unsupported }
        let bytes = try read(fileBytes - footerLength, FixedVHDFooter.size)
        guard bytes.count == FixedVHDFooter.size, bytes[84] == 0 else { throw RawDiskImageLayout.Failure.unsupported }
        do {
            let checked = try FixedVHDFooter(checking: bytes, fileBytes: fileBytes)
            footer = bytes
            capacity = checked.capacity
        } catch FixedVHDFooter.Failure.unsupported { throw RawDiskImageLayout.Failure.unsupportedImageEncoding }
        catch FixedVHDFooter.Failure.invalid { throw RawDiskImageLayout.Failure.invalidLayout }
    }

    func readGuest(at offset: UInt64, count: Int, using read: (UInt64, Int) throws -> Data) throws -> Data {
        guard count >= 0, offset <= capacity, UInt64(count) <= capacity - offset else { throw RawDiskImageLayout.Failure.invalidLayout }
        return try read(offset, count)
    }

    func checkOutput(_ descriptor: Int32, fileBytes: UInt64, check: () throws -> Void) throws {
        try check()
        guard fileBytes == self.fileBytes, try RawDiskImageLayout.read(descriptor, offset: capacity, length: footer.count) == footer
        else { throw FileOperationFailure.destinationChanged }
    }
}
