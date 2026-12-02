import BoundedArchiveCodecs
import Compression
import CryptoKit
import FileOperations
import Foundation
import zlib

/// The portion of a single-segment UDIF needed to inspect its partition map.
/// Offsets in the block table are untrusted. A read never leaves the data fork.
struct UDIFDiskImage {
    typealias Read = (UInt64, Int) throws -> Data
    private typealias Failure = RawDiskImageLayout.Failure
    private static let sectorBytes: UInt64 = 512
    private static let maximumBlockCount = 12_000
    private static let maximumCompressedBlock = 4 << 20
    private static let maximumDecodedBytes = 16 << 20

    private enum Codec: UInt32 {
        case zlib = 0x8000_0005
        case bzip2 = 0x8000_0006
        case lzfse = 0x8000_0007
    }

    private struct Block {
        enum Storage { case zero, raw(UInt64), compressed(UInt64, Int, Codec) }
        let logical: Range<UInt64>
        let storage: Storage
        let tableIndex: Int

        var usesCompression: Bool {
            if case .compressed = storage { return true }
            return false
        }

        var stored: Range<UInt64>? {
            switch storage {
            case .zero: nil
            case .raw(let address): address..<(address + (logical.upperBound - logical.lowerBound))
            case .compressed(let address, let length, _): address..<(address + UInt64(length))
            }
        }
    }

    struct ContiguousEvidence: Equatable, Sendable {
        let checksum: UInt32
        let envelopeSHA256: Data
    }

    struct CompressedEvidence: Equatable, Sendable {
        let packedCRC32: UInt32
        let decodedTableCRC32: [UInt32]
        let envelopeSHA256: Data
    }

    let byteCount: UInt64
    let contiguousEvidence: ContiguousEvidence?
    let compressedEvidence: CompressedEvidence?
    private let blocks: [Block]
    private var decoded: [Int: Data] = [:]
    private var decodedBytes = 0

    static func open(fileBytes: UInt64, checkingContiguousPayload: Bool = false,
                     checkingCompressedPayload: Bool = false, read: Read) throws -> Self? {
        guard fileBytes >= sectorBytes else { return nil }
        let end = fileBytes - sectorBytes
        let trailer = try exactRead(read, at: end, length: Int(sectorBytes))
        guard trailer.starts(with: "koly".utf8) else { return nil }
        guard trailer.big(4, as: UInt32.self) == 4, trailer.big(8, as: UInt32.self) == UInt32(sectorBytes),
              trailer.big(56, as: UInt32.self) == 1, trailer.big(60, as: UInt32.self) == 1,
              trailer.big(16, as: UInt64.self) == 0, trailer.big(48, as: UInt64.self) == 0 else {
            throw Failure.unsupportedImageEncoding
        }
        let forkStart = trailer.big(24, as: UInt64.self), forkLength = trailer.big(32, as: UInt64.self)
        let xmlStart = trailer.big(216, as: UInt64.self), xmlLength = trailer.big(224, as: UInt64.self)
        let sectors = trailer.big(492, as: UInt64.self)
        guard forkStart <= xmlStart, forkLength <= xmlStart - forkStart, xmlStart < end, xmlLength > 0, xmlLength <= end - xmlStart,
              sectors > 0, sectors <= UInt64(Int64.max) / sectorBytes else { throw Failure.invalidLayout }
        guard xmlLength <= UInt64(UDIFImageFooter.maximumPropertyListBytes) else { throw Failure.unsupportedImageEncoding }

        let xml = try exactRead(read, at: xmlStart, length: Int(xmlLength))
        let tables = try UDIFBlockTableXML.decode(xml)
        let fork = forkStart..<(forkStart + forkLength)
        var blocks: [Block] = []
        for (index, table) in tables.enumerated() {
            try Task.checkCancellation()
            try appendBlocks(in: table, index: index, sectors: sectors, fork: fork, to: &blocks)
        }
        blocks.sort { $0.logical.lowerBound < $1.logical.lowerBound }
        let stored = blocks.compactMap(\.stored).sorted { $0.lowerBound < $1.lowerBound }
        let size = sectors * sectorBytes
        guard blocks.first?.logical.lowerBound == 0, blocks.last?.logical.upperBound == size,
              zip(blocks, blocks.dropFirst()).allSatisfy({ $0.logical.upperBound == $1.logical.lowerBound }),
              zip(stored, stored.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound })
        else { throw Failure.invalidLayout }
        let contiguous: ContiguousEvidence?
        if checkingContiguousPayload, forkStart == 0, forkLength == size, xmlStart == size, xmlLength == end - xmlStart,
           tables.count == 1, blocks.allSatisfy({
               guard case .raw(let position) = $0.storage else { return false }
               return $0.logical.lowerBound == position
           }), let table = tables.first {
            contiguous = contiguousEvidence(trailer, xml: xml, table: table, sectors: sectors)
        } else { contiguous = nil }
        let compressed: CompressedEvidence?
        let orderedStorage = checkingCompressedPayload ? blocks.compactMap(\.stored) : []
        if checkingCompressedPayload, forkStart == 0, forkLength > 0, xmlStart == forkLength, xmlLength == end - xmlStart,
           orderedStorage.first?.lowerBound == 0,
           orderedStorage.last?.upperBound == forkLength,
           zip(orderedStorage, orderedStorage.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound }),
           blocks.contains(where: \.usesCompression) {
            compressed = compressedEvidence(trailer, xml: xml, tables: tables, sectors: sectors)
        } else { compressed = nil }
        return .init(byteCount: size, contiguousEvidence: contiguous, compressedEvidence: compressed, blocks: blocks)
    }

    private static func contiguousEvidence(_ trailer: Data, xml: Data, table: Data, sectors: UInt64) -> ContiguousEvidence? {
        let expected = trailer.big(88, as: UInt32.self)
        guard trailer.big(40, as: UInt64.self) == 0, trailer.big(488, as: UInt32.self) == 2,
              trailer.big(80, as: UInt32.self) == 2, trailer.big(84, as: UInt32.self) == 32,
              trailer.big(352, as: UInt32.self) == 2, trailer.big(356, as: UInt32.self) == 32,
              table.big(8, as: UInt64.self) == 0, table.big(16, as: UInt64.self) == sectors, table.big(24, as: UInt64.self) == 0,
              table.big(64, as: UInt32.self) == 2, table.big(68, as: UInt32.self) == 32,
              table.big(72, as: UInt32.self) == expected else { return nil }
        let packed = trailer[88..<92]
        let master = packed.withUnsafeBytes { bytes in
            UInt32(crc32(0, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count)))
        }
        guard trailer.big(360, as: UInt32.self) == master else { return nil }
        var exact = SHA256()
        exact.update(data: xml)
        exact.update(data: trailer)
        return .init(checksum: expected, envelopeSHA256: Data(exact.finalize()))
    }

    private static func compressedEvidence(_ trailer: Data, xml: Data, tables: [Data], sectors: UInt64) -> CompressedEvidence? {
        let variant = trailer.big(488, as: UInt32.self)
        guard trailer.big(12, as: UInt32.self) == 1, trailer.big(40, as: UInt64.self) == 0,
              trailer.big(80, as: UInt32.self) == 2, trailer.big(84, as: UInt32.self) == 32,
              trailer.big(352, as: UInt32.self) == 2, trailer.big(356, as: UInt32.self) == 32 else { return nil }
        if variant == 2 {
            guard tables.count == 1, let table = tables.first,
                  table.big(8, as: UInt64.self) == 0, table.big(16, as: UInt64.self) == sectors,
                  table.big(24, as: UInt64.self) == 0 else { return nil }
        } else if variant != 1 { return nil }
        guard tables.allSatisfy({ table in
            table.big(16, as: UInt64.self) > 0
                && table.big(64, as: UInt32.self) == 2 && table.big(68, as: UInt32.self) == 32
        }) else { return nil }
        // The master checksum uses property-list table order and big-endian
        // checksum words. Output uses guest-sector order.
        let listedChecksums = tables.reduce(into: Data()) { $0.append($1[72..<76]) }
        guard trailer.big(360, as: UInt32.self) == UDIFImageFooter.checksum(listedChecksums, updating: 0) else { return nil }
        var exact = SHA256()
        exact.update(data: xml)
        exact.update(data: trailer)
        return .init(packedCRC32: trailer.big(88, as: UInt32.self),
                     decodedTableCRC32: tables.map { $0.big(72, as: UInt32.self) }, envelopeSHA256: Data(exact.finalize()))
    }

    private static func appendBlocks(in table: Data, index tableIndex: Int, sectors: UInt64,
                                     fork: Range<UInt64>, to blocks: inout [Block]) throws {
        let headerBytes = 204, recordBytes = 40
        guard table.count >= headerBytes + recordBytes, table.starts(with: "mish".utf8),
              table.big(4, as: UInt32.self) == 1 else { throw Failure.invalidLayout }
        let start = table.big(8, as: UInt64.self), count = table.big(16, as: UInt64.self)
        let base = table.big(24, as: UInt64.self)
        let recordCount = Int(table.big(200, as: UInt32.self))
        let forkLength = fork.upperBound - fork.lowerBound
        guard recordCount > 0, recordCount <= maximumBlockCount - blocks.count, table.count == headerBytes + recordCount * recordBytes,
              start <= sectors, count <= sectors - start, base <= forkLength else { throw Failure.invalidLayout }
        var nextSector: UInt64 = 0
        for index in 0..<recordCount {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            let offset = headerBytes + index * recordBytes
            let type = table.big(offset, as: UInt32.self)
            let first = table.big(offset + 8, as: UInt64.self), length = table.big(offset + 16, as: UInt64.self)
            let position = table.big(offset + 24, as: UInt64.self), bytes = table.big(offset + 32, as: UInt64.self)
            if type == 0xffff_ffff {
                guard index == recordCount - 1, first == count, nextSector == count, length == 0, bytes == 0
                else { throw Failure.invalidLayout }
                return
            }
            if type == 0x7fff_fffe, length == 0, bytes == 0 { continue }
            guard first == nextSector, length > 0, length <= count - nextSector else { throw Failure.invalidLayout }
            nextSector += length
            let sectorRange = (start + first)..<(start + nextSector)
            let logical = (sectorRange.lowerBound * sectorBytes)..<(sectorRange.upperBound * sectorBytes)
            let storage: Block.Storage
            if type == 0 || type == 2 {
                guard bytes == 0 else { throw Failure.invalidLayout }
                storage = .zero
            } else {
                guard position <= forkLength - base, bytes <= forkLength - base - position else { throw Failure.invalidLayout }
                let physical = fork.lowerBound + base + position
                if type == 1 {
                    guard bytes == length * sectorBytes else { throw Failure.invalidLayout }
                    storage = .raw(physical)
                } else {
                    guard let codec = Codec(rawValue: type) else { throw Failure.unsupportedImageEncoding }
                    guard bytes > 0 else { throw Failure.invalidLayout }
                    guard bytes <= UInt64(maximumCompressedBlock), length * sectorBytes <= UInt64(maximumCompressedBlock) else {
                        throw Failure.unsupportedImageEncoding
                    }
                    storage = .compressed(physical, Int(bytes), codec)
                }
            }
            blocks.append(.init(logical: logical, storage: storage, tableIndex: tableIndex))
        }
        throw Failure.invalidLayout
    }

    /// A filesystem may request a complete allocation table. Assemble that
    /// bounded metadata in the decoder's regular 64 KiB reads.
    mutating func readMetadata(at start: UInt64, length: Int, read: Read) throws -> Data {
        guard (0...1 << 20).contains(length), start <= byteCount, UInt64(length) <= byteCount - start
        else { throw Failure.invalidLayout }
        if length <= 64 << 10 { return try readBytes(at: start, length: length, read: read) }
        var result = Data()
        result.reserveCapacity(length)
        for offset in stride(from: 0, to: length, by: 64 << 10) {
            let count = min(64 << 10, length - offset)
            result.append(try readBytes(at: start + UInt64(offset), length: count, read: read))
        }
        return result
    }

    mutating func readBytes(at start: UInt64, length: Int, read: Read) throws -> Data {
        guard length >= 0, length <= 64 << 10, start <= byteCount, UInt64(length) <= byteCount - start
        else { throw Failure.invalidLayout }
        let end = start + UInt64(length)
        var offset = start, result = Data()
        result.reserveCapacity(length)
        while offset < end {
            try Task.checkCancellation()
            guard let index = block(containing: offset) else { throw Failure.invalidLayout }
            let block = blocks[index]
            let count = Int(min(block.logical.upperBound, end) - offset)
            let relative = offset - block.logical.lowerBound
            switch block.storage {
            case .zero:
                result.append(Data(count: count))
            case .raw(let address):
                result.append(try Self.exactRead(read, at: address + relative, length: count))
            case .compressed(let address, let compressedBytes, let codec):
                let bytes = try decodeBlock(index, at: address, compressedBytes: compressedBytes, codec: codec, read: read)
                result.append(bytes[Int(relative)..<(Int(relative) + count)])
            }
            offset += UInt64(count)
        }
        return result
    }

    /// The conversion path consumes every packed byte in logical block order.
    /// Only one decoded block is retained, independently of the inspection cache.
    mutating func streamCompressedPayload(read: Read, check: () throws -> Void,
        consume: (Data) throws -> Void) throws -> (packedSHA256: Data, guestCRC32: UInt32) {
        guard let evidence = compressedEvidence else { throw Failure.unsupportedImageEncoding }
        decoded.removeAll()
        decodedBytes = 0
        let chunkBytes = 64 << 10, zero = Data(count: chunkBytes)
        var packedCRC: UInt32 = 0, decodedCRC: UInt32 = 0, packedHash = SHA256()
        var tableCRC = [UInt32](repeating: 0, count: evidence.decodedTableCRC32.count)
        func stored(at offset: UInt64, count: Int) throws -> Data {
            let bytes = try Self.exactRead(read, at: offset, length: count)
            packedCRC = UDIFImageFooter.checksum(bytes, updating: packedCRC)
            packedHash.update(data: bytes)
            return bytes
        }
        for block in blocks {
            try check()
            let size = block.logical.upperBound - block.logical.lowerBound
            let expanded: Data?
            if case .compressed(let offset, let count, let codec) = block.storage {
                expanded = try Self.decodePayload(stored(at: offset, count: count), codec: codec, bytes: Int(size))
            } else { expanded = nil }
            var start: UInt64 = 0
            while start < size {
                try check()
                let count = Int(min(size - start, UInt64(chunkBytes)))
                let bytes: Data
                switch block.storage {
                case .zero:
                    bytes = count == chunkBytes ? zero : Data(zero.prefix(count))
                case .raw(let offset):
                    bytes = try stored(at: offset + start, count: count)
                case .compressed:
                    guard let expanded else { throw Failure.invalidLayout }
                    bytes = Data(expanded[Int(start)..<(Int(start) + count)])
                }
                tableCRC[block.tableIndex] = UDIFImageFooter.checksum(bytes, updating: tableCRC[block.tableIndex])
                if tableCRC.count > 1 { decodedCRC = UDIFImageFooter.checksum(bytes, updating: decodedCRC) }
                try consume(bytes)
                start += UInt64(count)
            }
        }
        guard packedCRC == evidence.packedCRC32, tableCRC == evidence.decodedTableCRC32 else { throw Failure.invalidLayout }
        return (Data(packedHash.finalize()), tableCRC.count == 1 ? tableCRC[0] : decodedCRC)
    }

    private func block(containing offset: UInt64) -> Int? {
        var low = 0, high = blocks.count
        while low < high {
            let index = low + (high - low) / 2
            let logical = blocks[index].logical
            if logical.contains(offset) { return index }
            if offset < logical.lowerBound { high = index }
            else { low = index + 1 }
        }
        return nil
    }

    private mutating func decodeBlock(_ index: Int, at address: UInt64, compressedBytes: Int, codec: Codec, read: Read) throws -> Data {
        if let cached = decoded[index] { return cached }
        let logical = blocks[index].logical
        let count = Int(logical.upperBound - logical.lowerBound)
        guard count <= Self.maximumDecodedBytes - decodedBytes else { throw Failure.unsupportedImageEncoding }
        let packed = try Self.exactRead(read, at: address, length: compressedBytes)
        let output = try Self.decodePayload(packed, codec: codec, bytes: count)
        decodedBytes += count
        decoded[index] = output
        return output
    }

    private static func decodePayload(_ packed: Data, codec: Codec, bytes count: Int) throws -> Data {
        let output: Data
        switch codec {
        case .zlib:
            output = try Self.decodeZlib(packed, bytes: count)
        case .bzip2:
            output = try Self.decodeBzip2(packed, bytes: count)
        case .lzfse:
            try Self.requireLZFSEFrame(packed, expandsTo: count)
            do {
                output = try BoundedCompressionStream.decode(packed, algorithm: COMPRESSION_LZFSE,
                                                             maximumBytes: count, check: { try Task.checkCancellation() })
            } catch is BoundedCompressionStream.Failure {
                throw Failure.invalidLayout
            }
            guard output.count == count else { throw Failure.invalidLayout }
        }
        try Task.checkCancellation()
        return output
    }

    /// Apple's stream decoder can accept bytes after the end marker. Walk the
    /// reference format's block lengths before giving the frame to the decoder.
    private static func requireLZFSEFrame(_ packed: Data, expandsTo count: Int) throws {
        var position = 0, remaining = count
        for step in 0..<Self.maximumBlockCount {
            if step.isMultiple(of: 128) { try Task.checkCancellation() }
            let available = packed.count - position
            guard available >= 4 else { break }
            let magic = packed.little(position, as: UInt32.self)
            if magic == 0x2478_7662 { // bvx$
                guard available == 4, remaining == 0 else { break }
                return
            }
            guard available >= 8 else { break }
            let rawBytes = Int(packed.little(position + 4, as: UInt32.self))
            guard rawBytes > 0, rawBytes <= remaining else { break }
            let header: Int, payload: Int
            switch magic {
            case 0x2d78_7662: // bvx-
                header = 8
                payload = rawBytes
            case 0x6e78_7662: // bvxn
                guard available >= 12 else { throw Failure.invalidLayout }
                header = 12
                payload = Int(packed.little(position + 8, as: UInt32.self))
            case 0x3178_7662: // bvx1
                guard available >= 772 else { throw Failure.invalidLayout }
                header = 772
                payload = Int(packed.little(position + 24, as: UInt32.self))
                    + Int(packed.little(position + 28, as: UInt32.self))
                guard payload == Int(packed.little(position + 8, as: UInt32.self)) else { throw Failure.invalidLayout }
            case 0x3278_7662: // bvx2
                guard available >= 32 else { throw Failure.invalidLayout }
                header = Int(packed.little(position + 24, as: UInt32.self))
                guard (32...752).contains(header) else { throw Failure.invalidLayout }
                let literals = packed.little(position + 8, as: UInt64.self)
                let matches = packed.little(position + 16, as: UInt64.self)
                payload = Int((literals >> 20) & 0xf_ffff) + Int((matches >> 40) & 0xf_ffff)
            default:
                throw Failure.invalidLayout
            }
            guard header <= available, payload > 0, payload <= available - header else { break }
            remaining -= rawBytes
            position += header + payload
        }
        throw Failure.invalidLayout
    }

    private static func decodeZlib(_ packed: Data, bytes count: Int) throws -> Data {
        var output = Data(count: count)
        var consumed = uLong(packed.count), produced = uLongf(count)
        let status = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                zlib.uncompress2(target.bindMemory(to: Bytef.self).baseAddress, &produced,
                                 source.bindMemory(to: Bytef.self).baseAddress, &consumed)
            }
        }
        guard status == Z_OK, consumed == packed.count, produced == count else { throw Failure.invalidLayout }
        return output
    }

    private static func decodeBzip2(_ packed: Data, bytes count: Int) throws -> Data {
        var output = Data(count: count)
        let status = output.withUnsafeMutableBytes { target in
            packed.withUnsafeBytes { source in
                tr_bzip2_decode_block(source.bindMemory(to: UInt8.self).baseAddress, UInt32(source.count),
                    target.bindMemory(to: UInt8.self).baseAddress, UInt32(target.count), { _ in Task.isCancelled ? 1 : 0 }, nil)
            }
        }
        try Task.checkCancellation()
        guard status == TR_CODEC_OK else { throw Failure.invalidLayout }
        return output
    }

    private static func exactRead(_ read: Read, at offset: UInt64, length: Int) throws -> Data {
        let result = try read(offset, length)
        guard result.count == length else { throw Failure.changed }
        return result
    }
}

/// Read only resource-fork / blkx / Data from the bounded XML property list.
/// Unknown plist values stay opaque, and the parser cannot resolve entities.
private final class UDIFBlockTableXML: NSObject, XMLParserDelegate {
    private enum Role { case plist, root, resources, tableList, record, key, data, ignored }
    private struct Node {
        let role: Role
        var keys: Set<String> = []
        var nextKey: String?
        var bytes = Data()
    }

    private var nodes: [Node] = []
    private var tables: [Data] = []
    private var elementCount = 0
    private var failed = false

    static func decode(_ bytes: Data) throws -> [Data] {
        let binder = UDIFBlockTableXML()
        let parser = XMLParser(data: bytes)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = true
        parser.delegate = binder
        let finished = parser.parse()
        try Task.checkCancellation()
        guard finished, !binder.failed, binder.nodes.isEmpty, !binder.tables.isEmpty else { throw RawDiskImageLayout.Failure.invalidLayout }
        return binder.tables
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        elementCount += 1
        guard nodes.count < 24, elementCount < 8_192,
              !Task.isCancelled, namespaceURI?.isEmpty != false else { stop(parser); return }
        guard let index = nodes.indices.last else {
            guard elementCount == 1, element == "plist", attributes == ["version": "1.0"] else { stop(parser); return }
            nodes.append(.init(role: .plist))
            return
        }
        let parent = nodes[index].role
        let role: Role
        switch parent {
        case .plist:
            guard elementCount == 2, element == "dict" else { stop(parser); return }
            role = .root
        case .root, .resources, .record:
            if element == "key", nodes[index].nextKey == nil {
                role = .key
            } else {
                guard let key = nodes[index].nextKey else { stop(parser); return }
                nodes[index].nextKey = nil
                switch (parent, key) {
                case (.root, "resource-fork"):
                    guard element == "dict" else { stop(parser); return }
                    role = .resources
                case (.resources, "blkx"):
                    guard element == "array" else { stop(parser); return }
                    role = .tableList
                case (.record, "Data"):
                    guard element == "data" else { stop(parser); return }
                    role = .data
                default: role = .ignored
                }
            }
        case .tableList:
            guard element == "dict", tables.count < 128 else { stop(parser); return }
            role = .record
        case .key, .data:
            stop(parser)
            return
        case .ignored:
            role = .ignored
        }
        guard role == .ignored || attributes.isEmpty else { stop(parser); return }
        nodes.append(.init(role: role))
    }

    func parser(_ parser: XMLParser, foundCharacters value: String) {
        guard let index = nodes.indices.last else { return }
        switch nodes[index].role {
        case .key:
            guard nodes[index].bytes.count + value.utf8.count <= 128 else { stop(parser); return }
            nodes[index].bytes.append(contentsOf: value.utf8)
        case .data:
            for unit in value.utf8 {
                if [UInt8(9), 10, 13, 32].contains(unit) { continue }
                guard (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit)
                        || unit == 43 || unit == 47 || unit == 61 else { stop(parser); return }
                nodes[index].bytes.append(unit)
            }
        case .ignored: break
        default:
            if !value.utf8.allSatisfy({ [9, 10, 13, 32].contains($0) }) { stop(parser) }
        }
    }

    func parser(_ parser: XMLParser, didEndElement _: String, namespaceURI _: String?, qualifiedName _: String?) {
        guard let node = nodes.popLast() else { stop(parser); return }
        guard node.nextKey == nil else { stop(parser); return }
        switch node.role {
        case .key:
            guard let index = nodes.indices.last, let key = String(data: node.bytes, encoding: .utf8), !key.isEmpty,
                  nodes[index].keys.insert(key).inserted else { stop(parser); return }
            nodes[index].nextKey = key
        case .data:
            guard let table = Data(base64Encoded: node.bytes), !table.isEmpty else { stop(parser); return }
            tables.append(table)
        case .record:
            if !node.keys.contains("Data") { stop(parser) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCDATA _: Data) {
        if nodes.last?.role != .ignored { stop(parser) }
    }
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName _: String, value _: String?) { stop(parser) }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?) {
        stop(parser)
    }
    private func stop(_ parser: XMLParser) {
        failed = true
        parser.abortParsing()
    }
}

private extension Data {
    func little<T: FixedWidthInteger>(_ offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    func big<T: FixedWidthInteger>(_ offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
