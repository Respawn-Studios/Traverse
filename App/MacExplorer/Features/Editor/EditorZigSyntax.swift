import Foundation

enum EditorZigSyntax {
    private static let keywords: Set<String> = [
        "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "async", "await", "break", "callconv",
        "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export", "extern", "fn",
        "for", "if", "inline", "linksection", "noalias", "noinline", "nosuspend", "opaque", "or", "orelse", "packed",
        "pub", "resume", "return", "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable",
        "usingnamespace", "var", "volatile", "while",
    ]
    private static let literals: Set<String> = ["true", "false", "null", "undefined"]
    private static let builtInTypes: Set<String> = [
        "anyerror", "anyopaque", "bool", "c_char", "c_int", "c_long", "c_longdouble", "c_longlong", "c_short",
        "c_uint", "c_ulong", "c_ulonglong", "c_ushort", "comptime_float", "comptime_int", "f16", "f32", "f64", "f80",
        "f128", "isize", "noreturn", "type", "usize", "void",
    ]

    static func color(_ units: [UInt16], language: TextSyntaxLanguage, stylesWords: Bool,
                      cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                if cursor.at(start + 1, 47), unit == 47 {
                    try finishLine(&cursor)
                    try cursor.emit(start, .comment)
                } else if cursor.at(start + 1, 92), unit == 92 {
                    try finishLine(&cursor)
                    try cursor.emit(start, .string)
                } else if unit == 34 || unit == 39 || unit == 64 && cursor.at(start + 1, 34) {
                    if unit == 64 { try cursor.advance() }
                    try finishQuoted(&cursor)
                    try cursor.emit(start, .string)
                } else if unit == 64, start + 1 < units.count,
                          EditorLexicalCursor.asciiIdentifierStart(units[start + 1]) {
                    try cursor.advance()
                    try finishIdentifier(&cursor)
                    if stylesWords { try cursor.emit(start, .function) }
                } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                    try finishIdentifier(&cursor)
                    if stylesWords {
                        let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        let after = try cursor.horizontalEnd(cursor.index)
                        let kind: TextSyntaxToken.Kind?
                        if literals.contains(word) { kind = .literal }
                        else if language == .zig && keywords.contains(word) { kind = .keyword }
                        else if language == .zig && (builtInTypes.contains(word) || integerType(word)) { kind = .type }
                        else if start > 0, cursor.at(start - 1, 46), cursor.at(after, 61), !cursor.at(after + 1, 61) { kind = .property }
                        else if language == .zig && cursor.at(after, 40) { kind = .function }
                        else { kind = nil }
                        if let kind { try cursor.emit(start, kind) }
                    }
                } else if EditorLexicalCursor.digit(unit) {
                    try finishNumber(&cursor)
                    if stylesWords { try cursor.emit(start, .number) }
                } else {
                    try cursor.advance()
                    if [40, 41, 58, 61, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.tokenBudget) }
    }

    private static func finishLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, ![10, 13].contains(cursor.units[cursor.index]) {
            try cursor.advance()
        }
    }

    private static func finishQuoted(_ cursor: inout EditorLexicalCursor) throws {
        let quote = cursor.units[cursor.index]
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if unit == 10 || unit == 13 { return }
            try cursor.advance()
            if unit == quote { return }
            if unit == 92, cursor.index < cursor.units.count,
               !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
        }
    }

    private static func finishIdentifier(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) {
            try cursor.advance()
        }
    }

    private static func integerType(_ word: String) -> Bool {
        let bytes = word.utf8
        return (2...6).contains(bytes.count) && (bytes.first == 105 || bytes.first == 117)
            && bytes.dropFirst().allSatisfy { (48...57).contains($0) }
    }

    private static func finishNumber(_ cursor: inout EditorLexicalCursor) throws {
        let start = cursor.index
        var base: UInt16 = 10
        if cursor.at(start, 48) {
            if cursor.at(start + 1, 120) { base = 16 }
            else if cursor.at(start + 1, 111) { base = 8 }
            else if cursor.at(start + 1, 98) { base = 2 }
        }
        if base != 10 { try cursor.advance(2) }
        func digit(_ unit: UInt16, base: UInt16) -> Bool {
            (48..<(48 + base)).contains(unit) && unit <= 57 || base == 16 && ((65...70).contains(unit) || (97...102).contains(unit))
        }
        func consumeDigits(_ cursor: inout EditorLexicalCursor, base: UInt16) throws {
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                guard unit == 95 || digit(unit, base: base) else { break }
                try cursor.advance()
            }
        }
        try consumeDigits(&cursor, base: base)
        guard base == 10 || base == 16 else { return }
        if cursor.at(cursor.index, 46), cursor.index + 1 < cursor.units.count,
           digit(cursor.units[cursor.index + 1], base: base) {
            try cursor.advance()
            try consumeDigits(&cursor, base: base)
        }
        let exponent: [UInt16] = base == 16 ? [80, 112] : [69, 101]
        if cursor.index < cursor.units.count, exponent.contains(cursor.units[cursor.index]) {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            try consumeDigits(&cursor, base: 10)
        }
    }
}
