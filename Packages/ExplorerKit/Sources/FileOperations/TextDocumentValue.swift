import Foundation

// Shared bounded text value. No file URL, I/O, persistence or index authority.
public enum TextDocumentFailure: Error, Equatable, Sendable {
    case invalidUTF8, invalidUTF16, invalidUTF32, embeddedNUL, mixedLineEndings, unsupportedLineEnding
    case ambiguousLeadingByteOrderMark
    case tooLarge, tooManyLines, lineTooLong, staleEdit, validationPending
    case saveInProgress, reviewRequired, invalidReceipt, needsDestination, closed
}

public struct TextDocumentFormat: Equatable, Sendable {
    public enum Encoding: Equatable, Sendable {
        case utf8, utf16LittleEndian, utf16BigEndian, utf32LittleEndian, utf32BigEndian
    }
    public enum LineEnding: Int, CaseIterable, Sendable { case lf, crlf }
    public let bom: Bool
    public let lineEnding: LineEnding
    public let encoding: Encoding

    public init(bom: Bool, lineEnding: LineEnding, encoding: Encoding = .utf8) {
        self.bom = bom
        self.lineEnding = lineEnding
        self.encoding = encoding
    }
}

public struct TextDocumentValue: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumBytes = 16_777_216
    public static let maximumLines = 200_000
    public static let maximumLineBytes = 262_144
    private static let utf32LEMarker: [UInt8] = [0xff, 0xfe, 0, 0]
    private static let utf32BEMarker: [UInt8] = [0, 0, 0xfe, 0xff]
    public let text: String                 // Canonical native editor text uses LF.
    public let encoded: Data               // Original encoding/newline profile.
    public let format: TextDocumentFormat
    public let lines: Int
    public let utf16Count: Int
    public var description: String { "<validated text document>" }
    public var debugDescription: String { description }

    private init(text: String, encoded: Data, format: TextDocumentFormat, lines: Int, utf16Count: Int) {
        self.text = text; self.encoded = encoded; self.format = format
        self.lines = lines; self.utf16Count = utf16Count
    }

    public static func original(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw TextDocumentFailure.tooLarge }
        let bom = data.starts(with: [0xef, 0xbb, 0xbf])
        let bytes = bom ? data.dropFirst(3) : data[...]
        guard String(data: bytes, encoding: .utf8) != nil else { throw TextDocumentFailure.invalidUTF8 }
        // Foundation's encoding initializer may consume a leading BOM. Decode
        // only after strict validation so a second literal U+FEFF is preserved.
        let source = String(decoding: bytes, as: UTF8.self)
        let canonical = try canonicalize(source, requireUniform: true)
        let value = try make(canonical.text, format: .init(bom: bom, lineEnding: canonical.crlf ? .crlf : .lf))
        guard value.encoded == data else { throw TextDocumentFailure.invalidUTF8 }
        return value
    }

    /// The local reader accepts UTF-16 and UTF-32 with a byte-order mark.
    /// Protocol-specific document readers continue to use `original`.
    public static func originalLocal(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw TextDocumentFailure.tooLarge }
        if data.starts(with: utf32LEMarker) { return try originalUTF32(data, littleEndian: true) }
        if data.starts(with: utf32BEMarker) { return try originalUTF32(data, littleEndian: false) }
        let littleEndian = data.starts(with: [0xff, 0xfe])
        guard littleEndian || data.starts(with: [0xfe, 0xff]) else { return try original(data) }
        guard data.count.isMultiple(of: 2) else { throw TextDocumentFailure.invalidUTF16 }
        let units = data.withUnsafeBytes { buffer in
            stride(from: 2, to: buffer.count, by: 2).map { offset in
                let value = buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                return littleEndian ? UInt16(littleEndian: value) : UInt16(bigEndian: value)
            }
        }
        let source = String(decoding: units, as: UTF16.self)
        guard source.utf16.elementsEqual(units) else { throw TextDocumentFailure.invalidUTF16 }
        let canonical = try canonicalize(source, requireUniform: true)
        let encoding: TextDocumentFormat.Encoding = littleEndian ? .utf16LittleEndian : .utf16BigEndian
        let value = try make(canonical.text, format: .init(bom: true, lineEnding: canonical.crlf ? .crlf : .lf, encoding: encoding))
        guard value.encoded == data else { throw TextDocumentFailure.invalidUTF16 }
        return value
    }

    private static func originalUTF32(_ data: Data, littleEndian: Bool) throws -> Self {
        guard data.count.isMultiple(of: 4) else { throw TextDocumentFailure.invalidUTF32 }
        let source = try data.withUnsafeBytes { buffer in
            var scalars = String.UnicodeScalarView()
            for offset in stride(from: 4, to: buffer.count, by: 4) {
                let value = buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let scalar = littleEndian ? UInt32(littleEndian: value) : UInt32(bigEndian: value)
                guard let character = Unicode.Scalar(scalar) else { throw TextDocumentFailure.invalidUTF32 }
                scalars.append(character)
            }
            return String(scalars)
        }
        let canonical = try canonicalize(source, requireUniform: true)
        let encoding: TextDocumentFormat.Encoding = littleEndian ? .utf32LittleEndian : .utf32BigEndian
        let value = try make(canonical.text, format: .init(bom: true, lineEnding: canonical.crlf ? .crlf : .lf, encoding: encoding))
        guard value.encoded == data else { throw TextDocumentFailure.invalidUTF32 }
        return value
    }

    public static func edited(_ text: String, format: TextDocumentFormat) throws -> Self {
        let canonical = try canonicalize(text, requireUniform: false)
        return try make(canonical.text, format: format)
    }

    /// Rejects an unmarked leading U+FEFF that would be read as a byte-order mark on reopen.
    public static func editedForSave(_ text: String, format: TextDocumentFormat) throws -> Self {
        let value = try edited(text, format: format)
        guard format.bom || value.text.unicodeScalars.first?.value != 0xfeff else {
            throw TextDocumentFailure.ambiguousLeadingByteOrderMark
        }
        return value
    }

    private static func canonicalize(_ text: String, requireUniform: Bool) throws -> (text: String, crlf: Bool) {
        // The native view may supply a CRLF paste into LF editor text. That
        // explicit edit conversion differs from admitting a mixed original.
        guard text.utf8.count <= maximumBytes else { throw TextDocumentFailure.tooLarge }
        let input = Array(text.utf8)
        var result: [UInt8] = []; result.reserveCapacity(input.count)
        var index = 0, lf = 0, crlf = 0
        while index < input.count {
            let byte = input[index]
            if byte == 0 { throw TextDocumentFailure.embeddedNUL }
            if byte == 0xc2 && index + 1 < input.count && input[index + 1] == 0x85
                || byte == 0xe2 && index + 2 < input.count && input[index + 1] == 0x80
                    && (input[index + 2] == 0xa8 || input[index + 2] == 0xa9) {
                throw TextDocumentFailure.unsupportedLineEnding
            }
            if byte == 13 {
                guard index + 1 < input.count, input[index + 1] == 10 else { throw TextDocumentFailure.unsupportedLineEnding }
                crlf += 1; result.append(10); index += 2
            } else {
                if byte == 10 { lf += 1 }
                result.append(byte); index += 1
            }
        }
        guard !requireUniform || lf == 0 || crlf == 0 else { throw TextDocumentFailure.mixedLineEndings }
        return (String(decoding: result, as: UTF8.self), crlf > 0)
    }

    private static func make(_ text: String, format: TextDocumentFormat) throws -> Self {
        switch format.encoding {
        case .utf8:
            return try make(text, format: format, units: text.utf8, unitBytes: 1, marker: [0xef, 0xbb, 0xbf]) { unit, output in
                output.append(unit)
            }
        case .utf16LittleEndian, .utf16BigEndian:
            let littleEndian = format.encoding == .utf16LittleEndian
            let marker: [UInt8] = littleEndian ? [0xff, 0xfe] : [0xfe, 0xff]
            return try make(text, format: format, units: text.utf16, unitBytes: 2, marker: marker) { unit, output in
                let low = UInt8(truncatingIfNeeded: unit), high = UInt8(unit >> 8)
                output.append(littleEndian ? low : high)
                output.append(littleEndian ? high : low)
            }
        case .utf32LittleEndian, .utf32BigEndian:
            let littleEndian = format.encoding == .utf32LittleEndian
            let marker = littleEndian ? utf32LEMarker : utf32BEMarker
            let units = text.unicodeScalars.lazy.map(\.value)
            return try make(text, format: format, units: units, unitBytes: 4, marker: marker) { unit, output in
                var serialized = littleEndian ? unit.littleEndian : unit.bigEndian
                withUnsafeBytes(of: &serialized) { output.append(contentsOf: $0) }
            }
        }
    }

    private static func make<Units: Collection>(_ text: String, format: TextDocumentFormat, units: Units, unitBytes: Int,
                                                marker: [UInt8], append: (Units.Element, inout Data) -> Void) throws -> Self
        where Units.Element: FixedWidthInteger {
        var encoded = Data(format.bom ? marker : [])
        encoded.reserveCapacity(min(maximumBytes, units.count * unitBytes + encoded.count))
        var lines = 1, currentLine = 0
        for unit in units {
            if unit == 10 {
                lines += 1; currentLine = 0
                guard lines <= maximumLines else { throw TextDocumentFailure.tooManyLines }
                if format.lineEnding == .crlf { append(13, &encoded) }
            } else {
                currentLine += unitBytes
                guard currentLine <= maximumLineBytes else { throw TextDocumentFailure.lineTooLong }
            }
            append(unit, &encoded)
            guard encoded.count <= maximumBytes else { throw TextDocumentFailure.tooLarge }
        }
        return Self(text: text, encoded: encoded, format: format, lines: lines, utf16Count: text.utf16.count)
    }
}
