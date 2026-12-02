import Foundation
import zlib

/// A single uncompressed read-only UDIF segment. The guest sectors keep
/// their raw offsets, followed by the checksummed map and the koly trailer.
package struct UDIFImageFooter: Sendable {
    private static let sectorBytes = 512
    private static let runBytes = 1 << 20
    static let trailerBytes = 512
    package static let maximumPropertyListBytes = 1 << 20
    private let guestBytes: UInt64
    private let identifier: UUID
    private let blockMap: Data
    private let propertyListBytes: Int

    var byteCount: UInt64 { UInt64(propertyListBytes + Self.trailerBytes) }

    package init(guestBytes: UInt64) throws {
        guard (64...1_024).contains(guestBytes / UInt64(Self.runBytes)),
              guestBytes.isMultiple(of: UInt64(Self.runBytes)) else { throw FileOperationFailure.invalidRequest }
        self.guestBytes = guestBytes
        identifier = UUID()
        let records = Int(guestBytes / UInt64(Self.runBytes))
        var map = Data(count: 204 + (records + 1) * 40)
        map.replaceSubrange(0..<4, with: "mish".utf8)
        map.writeBigEndian(UInt32(1), at: 4)
        map.writeBigEndian(guestBytes / UInt64(Self.sectorBytes), at: 16)
        map.writeBigEndian(Int32(-2), at: 36)
        map.writeBigEndian(UInt32(records + 1), at: 200)
        for index in 0...records {
            let record = 204 + index * 40
            let offset = UInt64(index * Self.runBytes)
            let end = index == records
            map.writeBigEndian(end ? UInt32.max : 1, at: record)
            map.writeBigEndian(offset / UInt64(Self.sectorBytes), at: record + 8)
            map.writeBigEndian(end ? UInt64(0) : UInt64(Self.runBytes / Self.sectorBytes), at: record + 16)
            map.writeBigEndian(offset, at: record + 24)
            map.writeBigEndian(end ? UInt64(0) : UInt64(Self.runBytes), at: record + 32)
        }
        blockMap = map
        propertyListBytes = try Self.propertyList(map).count
    }

    package func encode(crc: UInt32) throws -> Data {
        var map = blockMap
        Self.writeChecksum(crc, to: &map, at: 64)
        var data = try Self.propertyList(map)
        guard data.count == propertyListBytes else { throw FileOperationFailure.invalidRequest }

        var trailer = Data(count: Self.trailerBytes)
        trailer.replaceSubrange(0..<4, with: "koly".utf8)
        trailer.writeBigEndian(UInt32(4), at: 4)
        trailer.writeBigEndian(UInt32(Self.trailerBytes), at: 8)
        trailer.writeBigEndian(UInt32(1), at: 12)
        trailer.writeBigEndian(guestBytes, at: 32)
        trailer.writeBigEndian(UInt32(1), at: 56)
        trailer.writeBigEndian(UInt32(1), at: 60)
        withUnsafeBytes(of: identifier.uuid) { trailer.replaceSubrange(64..<80, with: $0) }
        Self.writeChecksum(crc, to: &trailer, at: 80)
        trailer.writeBigEndian(guestBytes, at: 216)
        trailer.writeBigEndian(UInt64(propertyListBytes), at: 224)
        var checksum = Data(count: 4)
        checksum.writeBigEndian(crc, at: 0)
        Self.writeChecksum(Self.checksum(checksum, updating: 0), to: &trailer, at: 352)
        trailer.writeBigEndian(UInt32(2), at: 488)
        trailer.writeBigEndian(guestBytes / UInt64(Self.sectorBytes), at: 492)
        data.append(trailer)
        return data
    }

    package static func checksum(_ data: Data, updating previous: UInt32) -> UInt32 {
        data.withUnsafeBytes { bytes in
            UInt32(crc32(uLong(previous), bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)))
        }
    }

    static func appendix(_ bytes: Data, covers guestBytes: UInt64, checksum: UInt32) -> Bool {
        guard bytes.count > trailerBytes else { return false }
        let trailer = bytes.suffix(trailerBytes)
        func field<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
            trailer.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
        }
        return trailer.starts(with: "koly".utf8) && field(4, UInt32.self) == 4
            && field(8, UInt32.self) == UInt32(trailerBytes)
            && field(24, UInt64.self) == 0 && field(32, UInt64.self) == guestBytes
            && field(56, UInt32.self) == 1 && field(60, UInt32.self) == 1
            && field(80, UInt32.self) == 2 && field(84, UInt32.self) == 32 && field(88, UInt32.self) == checksum
            && field(216, UInt64.self) == guestBytes && field(224, UInt64.self) == UInt64(bytes.count - trailerBytes)
            && field(488, UInt32.self) == 2 && field(492, UInt64.self) == guestBytes / UInt64(sectorBytes)
    }

    private static func writeChecksum(_ value: UInt32, to buffer: inout Data, at offset: Int) {
        buffer.writeBigEndian(UInt32(2), at: offset)
        buffer.writeBigEndian(UInt32(32), at: offset + 4)
        buffer.writeBigEndian(value, at: offset + 8)
    }

    private static func propertyList(_ map: Data) throws -> Data {
        var partitionList = Data(count: 1_032)
        partitionList.writeBigEndian(UInt32(0x00010001), at: 516)
        let resources: [String: Any] = ["resource-fork": [
            "blkx": [["Attributes": "0x0050", "CFName": "whole disk", "Data": map, "ID": "-1", "Name": "whole disk"]],
            "plst": [["Attributes": "0x0050", "Data": partitionList, "ID": "0", "Name": ""]]
        ]]
        return try PropertyListSerialization.data(fromPropertyList: resources, format: .xml, options: 0)
    }
}

extension Data {
    mutating func writeBigEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.bigEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
