import Compression
import Foundation
import zlib

/// Wrap independently encoded LZMA2 blocks in one checked XZ stream.
/// The native buffer encoder supplies the compressed blocks. It emits no data check.
internal final class CheckedXZEncoder {
    private static let blockBytes = 1 << 20
    private static let magic = Data([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0])
    private static let flags = Data([0, 1])
    private var raw = Data(capacity: blockBytes)
    private var encoded = Data(count: blockBytes * 2 + 8192)
    private var index = Data()
    private var blocks: UInt64 = 0
    private var consumed: UInt64 = 0
    private var emitted: UInt64 = 0
    private let maximumRaw: UInt64
    private let maximumEncoded: UInt64
    private let check: @Sendable () throws -> Void
    private let output: (UnsafeRawBufferPointer) throws -> Void

    init(maximumRaw: UInt64, maximumEncoded: UInt64, check: @escaping @Sendable () throws -> Void,
         output: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
        self.maximumRaw = maximumRaw
        self.maximumEncoded = maximumEncoded
        self.check = check
        self.output = output
        try emit(Self.magic + Self.flags + Self.checksum(Self.flags))
    }

    func write(_ data: Data) throws {
        guard UInt64(data.count) <= maximumRaw - consumed else { throw TAROutputStream.Failure.limit }
        consumed += UInt64(data.count)
        var offset = data.startIndex
        while offset < data.endIndex {
            try check()
            let end = offset + min(Self.blockBytes - raw.count, data.endIndex - offset)
            raw.append(contentsOf: data[offset..<end])
            offset = end
            if raw.count == Self.blockBytes { try writeBlock() }
        }
    }

    func finish(rawBytes: UInt64, encodedBytes: () -> UInt64) throws {
        if !raw.isEmpty { try writeBlock() }
        guard rawBytes == consumed, blocks > 0 else { throw TAROutputStream.Failure.mismatch }
        var fields = Data([0])
        Self.appendVLI(blocks, to: &fields)
        fields.append(index)
        fields.append(contentsOf: repeatElement(UInt8(0), count: (4 - fields.count % 4) % 4))
        fields.append(Self.checksum(fields))
        let footer = Self.littleEndian(UInt32(fields.count / 4 - 1)) + Self.flags
        try emit(fields)
        try emit(Self.checksum(footer) + footer + Data([0x59, 0x5a]))
        guard emitted == encodedBytes() else { throw TAROutputStream.Failure.mismatch }
    }

    private func writeBlock() throws {
        try check()
        guard blocks < 4096 else { throw TAROutputStream.Failure.limit }
        let length = encoded.withUnsafeMutableBytes { destination in
            raw.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, destination.count,
                    source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZMA)
            }
        }
        try check()
        let block = try Self.nativeBlock(in: encoded.prefix(length), rawBytes: raw.count)
        try emit(encoded[block.extent])
        try emit(Self.checksum(raw))
        Self.appendVLI(block.unpadded + 4, to: &index)
        Self.appendVLI(UInt64(raw.count), to: &index)
        raw.removeAll(keepingCapacity: true)
        blocks += 1
    }

    private func emit(_ bytes: Data) throws {
        try check()
        guard UInt64(bytes.count) <= maximumEncoded - emitted else { throw TAROutputStream.Failure.limit }
        try bytes.withUnsafeBytes(output)
        emitted += UInt64(bytes.count)
    }

    /// Admit the current native encoder's one unchecked block only. The common
    /// checked XZ reader verifies the completed output before publication.
    private static func nativeBlock(in stream: Data, rawBytes: Int) throws -> (extent: Range<Int>, unpadded: UInt64) {
        let size = stream.count
        guard size >= 36, size % 4 == 0, stream.starts(with: magic + Data([0, 0])),
              stream.suffix(4).elementsEqual([0, 0, 0x59, 0x5a]),
              checksum(stream[6..<8]).elementsEqual(stream[8..<12]),
              checksum(stream[(size - 8)..<(size - 2)]).elementsEqual(stream[(size - 12)..<(size - 8)]) else {
            throw TAROutputStream.Failure.mismatch
        }
        let backward = stream[(size - 8)..<(size - 4)].enumerated().reduce(UInt32(0)) {
            $0 | UInt32($1.element) << ($1.offset * 8)
        }
        let indexBytes = (Int(backward) + 1) * 4
        let start = size - 12 - indexBytes
        let end = size - 16
        guard indexBytes >= 8, start > 12, stream[start] == 0, stream[start + 1] == 1,
              checksum(stream[start..<end]).elementsEqual(stream[end..<(size - 12)]) else {
            throw TAROutputStream.Failure.mismatch
        }
        var offset = start + 2
        guard let unpadded = readVLI(in: stream, offset: &offset, end: end),
              unpadded > 0, unpadded <= UInt64(start - 12),
              readVLI(in: stream, offset: &offset, end: end) == UInt64(rawBytes),
              end - offset <= 3, stream[offset..<end].allSatisfy({ $0 == 0 }),
              12 + (Int(unpadded) + 3) / 4 * 4 == start,
              stream[(12 + Int(unpadded))..<start].allSatisfy({ $0 == 0 }) else {
            throw TAROutputStream.Failure.mismatch
        }
        return (12..<start, unpadded)
    }

    private static func readVLI(in data: Data, offset: inout Int, end: Int) -> UInt64? {
        var number: UInt64 = 0
        for shift in stride(from: 0, through: 56, by: 7) {
            guard offset < end else { return nil }
            let byte = data[offset]; offset += 1
            number |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return shift == 0 || byte != 0 ? number : nil }
        }
        return nil
    }

    private static func appendVLI(_ number: UInt64, to output: inout Data) {
        var remaining = number
        while remaining >= 128 {
            output.append(UInt8(remaining & 0x7f) | 0x80)
            remaining >>= 7
        }
        output.append(UInt8(remaining))
    }

    private static func checksum(_ data: Data) -> Data {
        let value = data.withUnsafeBytes { zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        return littleEndian(UInt32(truncatingIfNeeded: value))
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        var bytes = value.littleEndian
        return withUnsafeBytes(of: &bytes) { Data($0) }
    }
}
