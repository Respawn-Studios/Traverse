import Foundation

/// Byte ranges from the original text, including comments and unmodified
/// scalar spellings. Formatting and diagnostics use the same token boundaries.
public enum JSONTextTokens {
    public enum Kind: Equatable {
        case symbol(UInt8), value, lineComment, blockComment
    }

    public struct Token {
        public let range: Range<Int>
        public let kind: Kind
    }

    public struct Incomplete: Error {
        public let offset: Int
        public let comment: Bool
    }

    public static func next(_ input: [UInt8], cursor: inout Int, allowsComments: Bool, allowsJSON5: Bool = false,
                            cancelled: () -> Bool = { Task.isCancelled }) throws -> Token? {
        while cursor < input.count {
            if cursor & 1023 == 0, cancelled() { throw CancellationError() }
            let width = spaceWidth(input, at: cursor, allowsJSON5: allowsJSON5)
            guard width > 0 else { break }
            cursor += width
        }
        guard cursor < input.count else { return nil }
        let start = cursor
        let first = input[cursor]
        cursor += 1
        if isSymbol(first) { return .init(range: start..<cursor, kind: .symbol(first)) }
        if first == 34 || allowsJSON5 && first == 39 {
            var escaped = false
            while cursor < input.count {
                if cursor & 1023 == 0, cancelled() { throw CancellationError() }
                let value = input[cursor]
                cursor += 1
                if escaped { escaped = false }
                else if value == 92 { escaped = true }
                else if value == first { return .init(range: start..<cursor, kind: .value) }
            }
            throw Incomplete(offset: start, comment: false)
        }
        if allowsComments && first == 47 && cursor < input.count {
            if input[cursor] == 47 {
                cursor += 1
                while cursor < input.count && input[cursor] != 10 && input[cursor] != 13
                    && (!allowsJSON5 || !startsUnicodeLineBreak(input, at: cursor)) {
                    if cursor & 1023 == 0, cancelled() { throw CancellationError() }
                    cursor += 1
                }
                return .init(range: start..<cursor, kind: .lineComment)
            }
            if input[cursor] == 42 {
                cursor += 1
                while cursor < input.count {
                    if cursor & 1023 == 0, cancelled() { throw CancellationError() }
                    if input[cursor] == 42 && cursor + 1 < input.count && input[cursor + 1] == 47 {
                        cursor += 2
                        return .init(range: start..<cursor, kind: .blockComment)
                    }
                    cursor += 1
                }
                throw Incomplete(offset: start, comment: true)
            }
        }
        while cursor < input.count && !isSymbol(input[cursor])
            && spaceWidth(input, at: cursor, allowsJSON5: allowsJSON5) == 0 {
            if cursor & 1023 == 0, cancelled() { throw CancellationError() }
            if allowsComments && input[cursor] == 47 && cursor + 1 < input.count
                && (input[cursor + 1] == 47 || input[cursor + 1] == 42) { break }
            cursor += 1
        }
        return .init(range: start..<cursor, kind: .value)
    }

    private static func startsUnicodeLineBreak(_ bytes: [UInt8], at index: Int) -> Bool {
        index + 2 < bytes.count && bytes[index] == 0xe2 && bytes[index + 1] == 0x80
            && (bytes[index + 2] == 0xa8 || bytes[index + 2] == 0xa9)
    }

    private static func spaceWidth(_ bytes: [UInt8], at index: Int, allowsJSON5: Bool) -> Int {
        let first = bytes[index]
        if first == 32 || first == 9 || first == 10 || first == 13 { return 1 }
        guard allowsJSON5 else { return 0 }
        if first == 11 || first == 12 { return 1 }
        if first == 0xc2, index + 1 < bytes.count, bytes[index + 1] == 0xa0 { return 2 }
        guard first >= 0xe0, index + 2 < bytes.count else { return 0 }
        let second = bytes[index + 1], third = bytes[index + 2]
        switch (first, second, third) {
        case (0xe1, 0x9a, 0x80), (0xe1, 0xa0, 0x8e), (0xe2, 0x80, 0x80...0x8a),
             (0xe2, 0x80, 0xa8...0xa9), (0xe2, 0x80, 0xaf), (0xe2, 0x81, 0x9f),
             (0xe3, 0x80, 0x80), (0xef, 0xbb, 0xbf): return 3
        default: return 0
        }
    }
    private static func isSymbol(_ byte: UInt8) -> Bool {
        switch byte {
        case 123, 125, 91, 93, 44, 58: true
        default: false
        }
    }
}
