import CryptoKit
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
import zlib

/// A checked on-disk partition map. It has no attachment or format authority.

extension Data {
    mutating func writeLittle<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.littleEndian) {
            replaceSubrange(offset..<(offset + $0.count), with: $0)
        }
    }

    mutating func updateProtectiveEnd(_ lastLBA: UInt64, entry: Int) {
        let track = lastLBA / 63, cylinder = track / 255
        let endCHS: [UInt8] = cylinder > 1023 ? [0xff, 0xff, 0xff]
            : [UInt8(track % 255), UInt8((lastLBA % 63 + 1) | (cylinder >> 2 & 0xc0)), UInt8(truncatingIfNeeded: cylinder)]
        replaceSubrange((entry + 5)..<(entry + 8), with: endCHS)
        writeLittle(UInt32(clamping: lastLBA), at: entry + 12)
    }

    mutating func updateGUIDHeaderCRC() {
        writeLittle(UInt32(0), at: 16)
        writeLittle(prefix(92).crc, at: 16)
    }

    func guid(at offset: Int) -> UUID? {
        let bytes = self[offset..<(offset + 16)]
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        let ordered = [3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)
        let network = Data(ordered.map { bytes[offset + $0] })
        return network.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    func partitionName(at offset: Int) -> String? {
        let end = stride(from: offset, to: offset + 72, by: 2).first { little($0, as: UInt16.self) == 0 } ?? offset + 72
        guard end > offset, let name = String(data: self[offset..<end], encoding: .utf16LittleEndian),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
        else { return nil }
        return name
    }

    func utf8VolumeLabel(in range: Range<Int>) -> String? {
        let bytes = self[range].prefix { $0 != 0 }
        guard let label = String(bytes: bytes, encoding: .utf8),
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              })
        else { return nil }
        return label
    }

    func wireUUID(at offset: Int) -> UUID? {
        guard self[offset..<(offset + 16)].contains(where: { $0 != 0 }) else { return nil }
        return withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: offset, as: uuid_t.self)) }
    }

    func little<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    func big<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }

    var crc: UInt32 {
        withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(count))) }
    }

}

extension Data {
    var apfsChecksum: UInt64 {
        let modulus: UInt64 = 0xffff_ffff
        var first: UInt64 = 0, second: UInt64 = 0
        for offset in stride(from: 8, to: count, by: 4) {
            first = (first + UInt64(little(offset, as: UInt32.self))) % modulus
            second = (second + first) % modulus
        }
        let low = modulus - ((first + second) % modulus)
        let high = modulus - ((first + low) % modulus)
        return high << 32 | low
    }
}
