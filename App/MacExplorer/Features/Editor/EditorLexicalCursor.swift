import Foundation

/// Shared mechanics for the presentation-only language passes. Offsets are
/// canonical UTF-16 units; every scan retains the same token/cancellation bounds.
enum EditorLexicalStop: Error {
    case cancelled, tokenBudget
    var result: TextSyntaxResult {
        switch self {
        case .cancelled: .plain(.cancelled)
        case .tokenBudget: .plain(.tokenBudget)
        }
    }
}

struct EditorLexicalCursor {
    let units: [UInt16]
    let cancelled: @Sendable () -> Bool
    var index = 0
    private var checked = 0
    private(set) var tokens: [TextSyntaxToken] = []

    init(_ units: [UInt16], cancelled: @escaping @Sendable () -> Bool) {
        self.units = units; self.cancelled = cancelled
        tokens.reserveCapacity(min(2048, units.count / 4))
    }
    func at(_ offset: Int, _ unit: UInt16) -> Bool {
        offset >= 0 && offset < units.count && units[offset] == unit
    }
    static func horizontal(_ unit: UInt16) -> Bool { unit == 9 || unit == 32 }
    static func white(_ unit: UInt16) -> Bool { horizontal(unit) || unit == 10 || unit == 13 }
    static func digit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
    static func asciiIdentifierStart(_ unit: UInt16) -> Bool {
        unit == 95 || (65...90).contains(unit) || (97...122).contains(unit)
    }
    static func asciiIdentifierContinuation(_ unit: UInt16) -> Bool { asciiIdentifierStart(unit) || digit(unit) }
    static func name(_ unit: UInt16) -> Bool {
        unit == 95 || unit == 45 || (65...90).contains(unit) || (97...122).contains(unit) || unit >= 128
    }
    mutating func poll(_ amount: Int = 1) throws {
        checked += amount
        if checked >= 256 {
            checked = 0
            if cancelled() { throw EditorLexicalStop.cancelled }
        }
    }
    mutating func advance(_ amount: Int = 1) throws {
        index += amount
        try poll(amount)
    }
    mutating func emit(_ start: Int, _ kind: TextSyntaxToken.Kind, end: Int? = nil) throws {
        let finish = end ?? index
        guard finish > start else { return }
        guard tokens.count < TextSyntax.maximumTokens else { throw EditorLexicalStop.tokenBudget }
        tokens.append(.init(range: .init(location: start, length: finish - start), kind: kind))
    }
    mutating func horizontalEnd(_ start: Int) throws -> Int {
        var end = start
        while end < units.count && Self.horizontal(units[end]) { end += 1; try poll() }
        return end
    }
    func finish() -> TextSyntaxResult { cancelled() ? .plain(.cancelled) : .tokens(tokens) }

    mutating func consumeIdentifier(allowsDollar: Bool = false) throws -> Bool {
        func width(at offset: Int, continuing: Bool) -> Int {
            guard offset < units.count else { return 0 }
            let first = units[offset]
            if first < 128 {
                let allowed = continuing ? Self.asciiIdentifierContinuation(first) : Self.asciiIdentifierStart(first)
                return allowed || allowsDollar && first == 36 ? 1 : 0
            }
            let scalar: Unicode.Scalar?
            let count: Int
            if (0xd800...0xdbff).contains(first), offset + 1 < units.count, (0xdc00...0xdfff).contains(units[offset + 1]) {
                scalar = Unicode.Scalar(0x10000 + (UInt32(first) - 0xd800) * 0x400 + UInt32(units[offset + 1]) - 0xdc00)
                count = 2
            } else {
                scalar = Unicode.Scalar(UInt32(first))
                count = 1
            }
            guard let scalar else { return 0 }
            return (continuing ? scalar.properties.isXIDContinue : scalar.properties.isXIDStart) ? count : 0
        }
        let first = width(at: index, continuing: false)
        guard first > 0 else { return false }
        try advance(first)
        var next = width(at: index, continuing: true)
        while next > 0 {
            try advance(next)
            next = width(at: index, continuing: true)
        }
        return true
    }

    mutating func consumeLineComment() throws {
        while index < units.count, !at(index, 10), !at(index, 13) { try advance() }
    }

    mutating func consumeNestedBlockComment() throws -> Bool {
        try advance(2)
        var depth = 1
        while index < units.count {
            if at(index, 47), at(index + 1, 42) {
                guard depth < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                depth += 1
                try advance(2)
            } else if at(index, 42), at(index + 1, 47) {
                depth -= 1
                try advance(2)
                if depth == 0 { return true }
            } else { try advance() }
        }
        return false
    }

    mutating func consumeBacktickIdentifier() throws -> Bool {
        try advance()
        while index < units.count, !at(index, 10), !at(index, 13) {
            if at(index, 96) { try advance(); return true }
            try advance()
        }
        return false
    }

    static func scriptNumberEnd(_ units: [UInt16], at start: Int, allowsBinary: Bool, allowsOctal: Bool = false,
                                cancelled: () -> Bool) -> Int? {
        var next = start
        func unit(_ offset: Int) -> UInt16? { units.indices.contains(offset) ? units[offset] : nil }
        func consumeDigits(_ accepts: (UInt16) -> Bool) -> Bool {
            while let value = unit(next) {
                if accepts(value) { next += 1 }
                else if value == 95, next > start, unit(next - 1).map(accepts) == true,
                        unit(next + 1).map(accepts) == true { next += 1 }
                else { break }
                if next.isMultiple(of: 256), cancelled() { return false }
            }
            return true
        }
        func hexDigit(_ value: UInt16) -> Bool { digit(value) || (65...70).contains(value) || (97...102).contains(value) }
        func binaryDigit(_ value: UInt16) -> Bool { value == 48 || value == 49 }
        func octalDigit(_ value: UInt16) -> Bool { (48...55).contains(value) }
        if unit(next) == 48, let marker = unit(next + 1), let first = unit(next + 2) {
            let accepts: ((UInt16) -> Bool)? = if marker == 120 || marker == 88 { hexDigit }
                else if allowsBinary, marker == 98 || marker == 66 { binaryDigit }
                else if allowsOctal, marker == 111 || marker == 79 { octalDigit }
                else { nil }
            if let accepts, accepts(first) {
                next += 2
                return consumeDigits(accepts) ? next : nil
            }
        }
        guard consumeDigits(digit) else { return nil }
        if unit(next) == 46, unit(next + 1).map(digit) == true {
            next += 1
            guard consumeDigits(digit) else { return nil }
        }
        if unit(next) == 101 || unit(next) == 69 {
            let marker = next
            next += 1
            if unit(next) == 43 || unit(next) == 45 { next += 1 }
            if unit(next).map(digit) == true {
                guard consumeDigits(digit) else { return nil }
            } else { next = marker }
        }
        return next
    }

    /// Complete simple decimal lexemes only; no valid-looking prefix on 12oops,
    /// dates, units or incomplete exponents. A second linear pass is bounded.
    mutating func decimal(_ start: Int, _ end: Int) throws -> Bool {
        var next = start
        if at(next, 43) || at(next, 45) { next += 1; try poll() }
        let integer = next
        while next < end && Self.digit(units[next]) { next += 1; try poll() }
        guard next > integer else { return false }
        if next < end && at(next, 46) {
            next += 1; try poll()
            let fraction = next
            while next < end && Self.digit(units[next]) { next += 1; try poll() }
            guard next > fraction else { return false }
        }
        if next < end && (at(next, 69) || at(next, 101)) {
            next += 1; try poll()
            if next < end && (at(next, 43) || at(next, 45)) { next += 1; try poll() }
            let exponent = next
            while next < end && Self.digit(units[next]) { next += 1; try poll() }
            guard next > exponent else { return false }
        }
        return next == end
    }
}

/// CUE and Pkl use matching hash-delimited quotes and parenthesized
/// interpolation. Treat the entire literal as opaque editor context.
enum EditorHashDelimitedString {
    enum Dialect { case cue, pkl }

    struct Quote {
        let mark: UInt16
        let hashes: Int
        let width: Int
    }

    static func opening(_ cursor: inout EditorLexicalCursor, dialect: Dialect) throws -> Quote? {
        let start = cursor.index
        var offset = start
        while cursor.at(offset, 35) {
            guard offset - start < 16 else { throw TextSyntaxResult.Fallback.stringNesting }
            offset += 1
            try cursor.poll()
        }
        guard cursor.at(offset, 34) || dialect == .cue && cursor.at(offset, 39) else { return nil }
        let mark = cursor.units[offset]
        let triple = cursor.at(offset + 1, mark) && cursor.at(offset + 2, mark)
        return .init(mark: mark, hashes: offset - start, width: triple ? 3 : 1)
    }

    static func consume(_ quote: Quote, in cursor: inout EditorLexicalCursor, dialect: Dialect, depth: Int = 0) throws -> Bool {
        guard depth < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
        try cursor.advance(quote.hashes + quote.width)
        while cursor.index < cursor.units.count {
            let start = cursor.index
            if matches(quote.mark, at: start, count: quote.width, in: cursor),
               matches(35, at: start + quote.width, count: quote.hashes, in: cursor) {
                try cursor.advance(quote.width + quote.hashes)
                return true
            }
            if quote.width == 1 && (cursor.at(start, 10) || cursor.at(start, 13)) { return false }
            if cursor.at(start, 92), matches(35, at: start + 1, count: quote.hashes, in: cursor) {
                try cursor.advance(quote.hashes + 1)
                if cursor.at(cursor.index, 40) {
                    guard try interpolation(&cursor, dialect: dialect, depth: depth + 1) else { return false }
                } else if cursor.index < cursor.units.count { try cursor.advance() }
            } else { try cursor.advance() }
        }
        return false
    }

    private static func matches(_ unit: UInt16, at offset: Int, count: Int, in cursor: EditorLexicalCursor) -> Bool {
        (0..<count).allSatisfy { cursor.at(offset + $0, unit) }
    }

    private static func interpolation(_ cursor: inout EditorLexicalCursor, dialect: Dialect, depth: Int) throws -> Bool {
        guard depth < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let start = cursor.index
            if cursor.at(start, 41) { try cursor.advance(); return true }
            if cursor.at(start, 40) {
                guard try interpolation(&cursor, dialect: dialect, depth: depth + 1) else { return false }
            } else if let quote = try opening(&cursor, dialect: dialect) {
                guard try consume(quote, in: &cursor, dialect: dialect, depth: depth + 1) else { return false }
            } else if cursor.at(start, 47), cursor.at(start + 1, 47) {
                try cursor.consumeLineComment()
            } else if dialect == .pkl && cursor.at(start, 47) && cursor.at(start + 1, 42) {
                guard try cursor.consumeNestedBlockComment() else { return false }
            } else if dialect == .pkl && cursor.at(start, 96) {
                guard try cursor.consumeBacktickIdentifier() else { return false }
            } else { try cursor.advance() }
        }
        return false
    }
}
