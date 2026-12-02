import Darwin
import Foundation

enum InlineWebAssembly {
    enum Failure: Error, Equatable {
        case header, unsupportedVersion, layout, limit
    }

    static let maximumBytes = 256 << 20
    private static let maximumSections = 128
    private static let maximumExportBytes = 16 << 10
    private static let maximumExports = 64
    private static let maximumExportNameBytes = 256
    private static let sectionOrder: [(id: UInt8, name: String)] = [
        (1, "Types"), (2, "Imports"), (3, "Functions"), (4, "Tables"), (5, "Memories"),
        (13, "Tags"), (6, "Globals"), (7, "Exports"), (8, "Start"), (9, "Elements"),
        (12, "Data count"), (10, "Code"), (11, "Data")
    ]
    private static let exportKinds = ["function", "table", "memory", "global", "tag"]

    static func summary(from descriptor: Int32, byteCount: Int, check: () throws -> Void) throws -> String {
        try summary(byteCount: byteCount, check: check) { offset, count in
            var bytes = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                try check()
                let amount = bytes.withUnsafeMutableBytes { buffer in
                    pread(descriptor, buffer.baseAddress?.advanced(by: filled), count - filled, off_t(offset + filled))
                }
                if amount < 0, errno == EINTR { continue }
                guard amount > 0 else { throw Failure.layout }
                filled += amount
            }
            return bytes
        }
    }

    /// Reads the module header, section envelopes and one bounded export list.
    /// Other section payloads are skipped by offset.
    static func summary(byteCount: Int, check: () throws -> Void,
                        read: (Int, Int) throws -> [UInt8]) throws -> String {
        try check()
        guard byteCount <= maximumBytes else { throw Failure.limit }
        guard byteCount >= 8 else { throw Failure.header }
        let header = try read(0, 8)
        guard header.count == 8, header.prefix(4).elementsEqual([0x00, 0x61, 0x73, 0x6d]) else {
            throw Failure.header
        }
        guard header.suffix(4).elementsEqual([0x01, 0, 0, 0]) else { throw Failure.unsupportedVersion }

        var sections: [String] = []
        var exports: [String]?
        var offset = 8
        var lastStandardSection = -1
        while offset < byteCount {
            try check()
            guard sections.count < maximumSections else { throw Failure.limit }
            let envelope = try read(offset, min(6, byteCount - offset))
            var cursor = Cursor(bytes: envelope)
            let id = try cursor.byte()
            let size = try cursor.unsigned()
            let payloadOffset = offset + cursor.offset
            guard payloadOffset <= byteCount, size <= byteCount - payloadOffset else { throw Failure.layout }
            let title: String
            if id == 0 {
                title = "Custom"
            } else {
                guard let rank = sectionOrder.firstIndex(where: { $0.id == id }), rank > lastStandardSection else {
                    throw Failure.layout
                }
                lastStandardSection = rank
                title = sectionOrder[rank].name
            }
            sections.append("\(title)  •  \(size) \(size == 1 ? "byte" : "bytes")  •  offset \(payloadOffset)")
            if id == 7 {
                exports = size <= maximumExportBytes
                    ? try exportLines(read(payloadOffset, size), check: check)
                    : ["Export declarations exceed the Preview limit."]
            }
            offset = payloadOffset + size
        }
        try check()
        var summary = ["WebAssembly core module · version 1", "", "Section layout"]
        summary += sections.isEmpty ? ["No sections"] : sections
        if let exports {
            summary += ["", "Export declarations"]
            summary += exports.isEmpty ? ["No exports"] : exports
        }
        return summary.joined(separator: "\n")
    }

    private static func exportLines(_ bytes: [UInt8], check: () throws -> Void) throws -> [String] {
        var cursor = Cursor(bytes: bytes)
        let count = try cursor.unsigned()
        guard count <= maximumExports else { return ["Export declarations exceed the Preview limit."] }
        var exports: [String] = []
        for _ in 0..<count {
            try check()
            let count = try cursor.unsigned()
            guard count <= bytes.count - cursor.offset else { throw Failure.layout }
            let end = cursor.offset + count
            guard let name = String(bytes: bytes[cursor.offset..<end], encoding: .utf8) else { throw Failure.layout }
            cursor.offset = end
            let kind = Int(try cursor.byte())
            guard exportKinds.indices.contains(kind) else { throw Failure.layout }
            let index = try cursor.unsigned()
            let label = count <= maximumExportNameBytes ? quoted(name) : "Export name · \(count) bytes"
            exports.append("\(label)  •  \(exportKinds[kind]) index \(index)")
        }
        guard cursor.offset == bytes.count else { throw Failure.layout }
        return exports
    }

    private static func quoted(_ name: String) -> String {
        var result = "\""
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                result += "\\u{\(String(scalar.value, radix: 16))}"
            default:
                if scalar == "\"" || scalar == "\\" { result += "\\" }
                result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw Failure.layout }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func unsigned() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                let next = try byte()
                guard shift < 28 || next <= 0x0f else { throw Failure.layout }
                value |= Int(next & 0x7f) << shift
                if next & 0x80 == 0 { return value }
            }
            throw Failure.layout
        }
    }
}
