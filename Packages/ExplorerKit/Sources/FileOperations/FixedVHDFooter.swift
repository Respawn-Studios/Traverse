import Foundation

/// Microsoft VHD 1.0 footer for a flat disk extent followed by one 512-byte record.
/// No dynamic or differencing block map is opened.
package struct FixedVHDFooter: Sendable {
    package enum Failure: Error { case unsupported, invalid }

    package static let size = 512
    private static let heads = 16, sectors = 32
    package static let exactGeometryAlignment = UInt64(heads * sectors * size)
    private static let cookie = Data("conectix".utf8)
    private static let formatVersion: UInt32 = 0x0001_0000
    private static let checksumRange = 64..<68
    private static let idOffset = 68
    package let capacity: UInt64
    package let identity: UUID

    package init(checking data: Data, fileBytes: UInt64) throws {
        let footer = Data(data)
        guard footer.count == Self.size, footer.prefix(Self.cookie.count) == Self.cookie else { throw Failure.unsupported }
        let type = footer.vhdBigEndian(at: 60, as: UInt32.self)
        guard type == 2, footer.vhdBigEndian(at: 12, as: UInt32.self) == Self.formatVersion else { throw Failure.unsupported }
        let features = footer.vhdBigEndian(at: 8, as: UInt32.self)
        let original = footer.vhdBigEndian(at: 40, as: UInt64.self)
        let current = footer.vhdBigEndian(at: 48, as: UInt64.self)
        let cylinders = UInt64(footer.vhdBigEndian(at: 56, as: UInt16.self))
        let heads = UInt64(footer[58]), sectors = UInt64(footer[59])
        guard (2...3).contains(features), footer.vhdBigEndian(at: 16, as: UInt64.self) == .max,
              fileBytes > UInt64(Self.size), current == fileBytes - UInt64(Self.size),
              original > 0, original % 512 == 0, current % 512 == 0,
              cylinders > 0, heads > 0, sectors > 0, cylinders * heads * sectors <= current / 512,
              footer[84] <= 1, footer.dropFirst(85).allSatisfy({ $0 == 0 }),
              footer[Self.idOffset..<(Self.idOffset + 16)].contains(where: { $0 != 0 }),
              footer.vhdBigEndian(at: Self.checksumRange.lowerBound, as: UInt32.self) == Self.checksum(of: footer)
        else { throw Failure.invalid }
        capacity = current
        identity = footer.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: Self.idOffset, as: uuid_t.self)) }
    }

    package static func make(capacity: UInt64, identifier: UUID = UUID(), created: Date = Date()) throws -> Data {
        // An exact legacy geometry keeps CHS-based readers from trimming
        // sectors that may contain the backup GPT.
        guard capacity > 0, capacity.isMultiple(of: exactGeometryAlignment),
              let cylinders = UInt16(exactly: capacity / exactGeometryAlignment)
        else { throw Failure.invalid }
        var footer = Data(count: size)
        footer.replaceSubrange(0..<cookie.count, with: cookie)
        footer.writeVHDBigEndian(UInt32(2), at: 8)
        footer.writeVHDBigEndian(formatVersion, at: 12)
        footer.writeVHDBigEndian(UInt64.max, at: 16)
        let seconds = created.timeIntervalSince1970 - 946_684_800
        footer.writeVHDBigEndian(UInt32(max(0, min(Double(UInt32.max), seconds))), at: 24)
        footer.replaceSubrange(28..<32, with: "Trvs".utf8)
        footer.writeVHDBigEndian(formatVersion, at: 32)
        footer.replaceSubrange(36..<40, with: "Mac ".utf8)
        footer.writeVHDBigEndian(capacity, at: 40)
        footer.writeVHDBigEndian(capacity, at: 48)
        footer.writeVHDBigEndian(cylinders, at: 56)
        footer[58] = UInt8(heads)
        footer[59] = UInt8(sectors)
        footer.writeVHDBigEndian(UInt32(2), at: 60)
        withUnsafeBytes(of: identifier.uuid) { footer.replaceSubrange(idOffset..<(idOffset + 16), with: $0) }
        footer.writeVHDBigEndian(checksum(of: footer), at: checksumRange.lowerBound)
        return footer
    }

    private static func checksum(of footer: Data) -> UInt32 {
        let sum = footer.enumerated().reduce(UInt32(0)) { sum, item in
            checksumRange.contains(item.offset) ? sum : sum + UInt32(item.element)
        }
        return ~sum
    }

}

private extension Data {
    func vhdBigEndian<T: FixedWidthInteger>(at offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    mutating func writeVHDBigEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        Swift.withUnsafeBytes(of: value.bigEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
