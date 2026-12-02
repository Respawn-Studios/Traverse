import Foundation

/// Presentation of C# source in UTF-16 coordinates. Interpolation remains part
/// of its literal so braces inside it do not become editor navigation targets.
enum EditorCSharpSyntax {
    private static let keywords: Set<String> = [
        "abstract", "as", "async", "await", "base", "break", "case", "catch", "checked", "class", "const",
        "continue", "default", "delegate", "do", "else", "enum", "event", "explicit", "extern", "file",
        "finally", "fixed", "for", "foreach", "from", "get", "global", "goto", "if", "implicit", "in",
        "init", "interface", "internal", "is", "join", "let", "lock", "namespace", "new", "operator",
        "out", "override", "params", "partial", "private", "protected", "public", "readonly", "record",
        "ref", "required", "return", "scoped", "sealed", "select", "set", "sizeof", "stackalloc", "static",
        "struct", "switch", "this", "throw", "try", "typeof", "unchecked", "unsafe", "using", "var",
        "virtual", "volatile", "when", "where", "while", "with", "yield",
    ]
    private static let types: Set<String> = [
        "bool", "byte", "char", "decimal", "double", "dynamic", "float", "int", "long", "nint", "nuint",
        "object", "sbyte", "short", "string", "uint", "ulong", "ushort", "void",
    ]
    private static let literals: Set<String> = ["false", "null", "true"]
    private static let punctuation: Set<UInt16> = [33, 35, 37, 38, 40, 41, 42, 43, 44, 45, 46, 47, 58, 59,
        60, 61, 62, 63, 91, 93, 94, 123, 124, 125, 126]
    private static let maximumStringNesting = 24
    private static let maximumDelimiter = 32

    static func acceptsCodeName(_ spelling: String) -> Bool {
        let name = spelling.hasPrefix("@") ? String(spelling.dropFirst()) : spelling
        guard EditorDocumentOutline.isIdentifier(name, language: .csharp),
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else { return false }
        return spelling.hasPrefix("@") || (!keywords.contains(name) && !types.contains(name) && !literals.contains(name))
    }

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do { return try scan(&cursor, stylesWords: stylesWords) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func scan(_ cursor: inout EditorLexicalCursor, stylesWords: Bool) throws -> TextSyntaxResult {
        var firstOnLine = true
        while cursor.index < cursor.units.count {
            let start = cursor.index, unit = cursor.units[start]
            if whitespace(unit) {
                if newline(unit) { firstOnLine = true }
                try cursor.advance()
                continue
            }
            if firstOnLine && unit == 35 {
                try cursor.advance()
                let word = try cursor.horizontalEnd(cursor.index)
                try cursor.advance(word - cursor.index)
                while cursor.index < cursor.units.count, EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) {
                    try cursor.advance()
                }
                if stylesWords { try cursor.emit(start, .keyword) }
                let arguments = cursor.index
                while cursor.index < cursor.units.count, !newline(cursor.units[cursor.index]) { try cursor.advance() }
                try cursor.emit(arguments, .comment)
                firstOnLine = false
                continue
            }
            firstOnLine = false
            if try comment(&cursor) { try cursor.emit(start, .comment); continue }
            if try literal(&cursor, depth: 0) { try cursor.emit(start, .string); continue }
            if identifierStart(unit) || unit == 64 && start + 1 < cursor.units.count && identifierStart(cursor.units[start + 1]) {
                try cursor.advance()
                while cursor.index < cursor.units.count, identifierContinuation(cursor.units[cursor.index]) { try cursor.advance() }
                if stylesWords, cursor.index - start <= 128 {
                    let word = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
                    if keywords.contains(word) { try cursor.emit(start, .keyword) }
                    else if literals.contains(word) { try cursor.emit(start, .literal) }
                    else if types.contains(word) { try cursor.emit(start, .type) }
                    else {
                        let next = try cursor.horizontalEnd(cursor.index)
                        if cursor.at(next, 40) { try cursor.emit(start, .function) }
                        else if (65...90).contains(unit) { try cursor.emit(start, .type) }
                        else if cursor.at(next, 123) || cursor.at(next, 61) && cursor.at(next + 1, 62) {
                            try cursor.emit(start, .property)
                        }
                    }
                }
                continue
            }
            if EditorLexicalCursor.digit(unit) || unit == 46 && start + 1 < cursor.units.count
                && EditorLexicalCursor.digit(cursor.units[start + 1]) {
                try number(&cursor)
                if stylesWords { try cursor.emit(start, .number) }
                continue
            }
            try cursor.advance()
            if punctuation.contains(unit) { try cursor.emit(start, .punctuation) }
        }
        return cursor.finish()
    }

    private static func newline(_ unit: UInt16) -> Bool {
        unit == 10 || unit == 13 || unit == 0x85 || unit == 0x2028 || unit == 0x2029
    }

    private static func whitespace(_ unit: UInt16) -> Bool {
        newline(unit) || (9...12).contains(unit) || unit == 32
            || (unit >= 128 && Unicode.Scalar(unit)?.properties.generalCategory == .spaceSeparator)
    }
    private static func identifierStart(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 && !whitespace(unit)
    }
    private static func identifierContinuation(_ unit: UInt16) -> Bool { identifierStart(unit) || EditorLexicalCursor.digit(unit) }

    private static func comment(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        guard cursor.at(cursor.index, 47) else { return false }
        if cursor.at(cursor.index + 1, 47) {
            try cursor.advance(2)
            while cursor.index < cursor.units.count, !newline(cursor.units[cursor.index]) { try cursor.advance() }
            return true
        }
        guard cursor.at(cursor.index + 1, 42) else { return false }
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, 47) { try cursor.advance(2); break }
            try cursor.advance()
        }
        return true
    }

    private static func count(_ unit: UInt16, at offset: Int, in cursor: inout EditorLexicalCursor) throws -> Int {
        var length = 0
        while cursor.at(offset + length, unit) {
            length += 1
            try cursor.poll()
        }
        return length
    }

    private static func literal(_ cursor: inout EditorLexicalCursor, depth: Int) throws -> Bool {
        let start = cursor.index
        var quote = start, dollars = 0
        let verbatim: Bool
        if cursor.at(quote, 64) {
            verbatim = true
            quote += 1
            if cursor.at(quote, 36) { dollars = 1; quote += 1 }
        } else {
            dollars = try count(36, at: quote, in: &cursor)
            if dollars > maximumDelimiter { throw EditorLexicalStop.tokenBudget }
            quote += dollars
            verbatim = dollars == 1 && cursor.at(quote, 64)
            if verbatim { quote += 1 }
        }
        let character = quote == start && cursor.at(start, 39)
        guard character || cursor.at(quote, 34) else { return false }
        guard depth <= maximumStringNesting else { throw EditorLexicalStop.tokenBudget }
        let quotes = !character && !verbatim ? try count(34, at: quote, in: &cursor) : 1
        guard quotes <= maximumDelimiter, quotes >= 3 || dollars <= 1 else { throw EditorLexicalStop.tokenBudget }
        let raw = quotes >= 3
        try cursor.advance(quote - start + (raw ? quotes : 1))
        if raw {
            try rawText(&cursor, quotes: quotes, openBraces: dollars, depth: depth)
        } else {
            try quotedText(&cursor, closing: character ? 39 : 34, verbatim: verbatim, interpolated: dollars == 1, depth: depth)
        }
        if !character, dollars == 0, cursor.at(cursor.index, 117), cursor.at(cursor.index + 1, 56),
           cursor.index + 2 == cursor.units.count || !identifierContinuation(cursor.units[cursor.index + 2]) {
            try cursor.advance(2)
        }
        return true
    }

    private static func rawText(_ cursor: inout EditorLexicalCursor, quotes: Int, openBraces: Int, depth: Int) throws {
        let tail = try cursor.horizontalEnd(cursor.index)
        let multiline = tail < cursor.units.count && newline(cursor.units[tail])
        var leadingWhitespace = false
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if unit == 34 {
                let width = try count(34, at: cursor.index, in: &cursor)
                try cursor.advance(width)
                if width == quotes, !multiline || leadingWhitespace { return }
            } else if openBraces > 0, unit == 123 {
                let width = try count(123, at: cursor.index, in: &cursor)
                try cursor.advance(width)
                if width >= openBraces { try interpolation(&cursor, closing: openBraces, depth: depth + 1) }
            } else { try cursor.advance() }
            if newline(unit) { leadingWhitespace = true }
            else if !EditorLexicalCursor.horizontal(unit) { leadingWhitespace = false }
        }
    }

    private static func quotedText(_ cursor: inout EditorLexicalCursor, closing: UInt16, verbatim: Bool,
                                   interpolated: Bool, depth: Int) throws {
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if !verbatim, newline(unit) { return }
            if unit == closing {
                try cursor.advance()
                if verbatim, cursor.at(cursor.index, closing) { try cursor.advance(); continue }
                return
            }
            if !verbatim, unit == 92 {
                try cursor.advance()
                if cursor.index < cursor.units.count, !newline(cursor.units[cursor.index]) { try cursor.advance() }
            } else if interpolated, unit == 123 {
                try cursor.advance()
                if cursor.at(cursor.index, 123) { try cursor.advance() }
                else { try interpolation(&cursor, closing: 1, depth: depth + 1) }
            } else { try cursor.advance() }
        }
    }

    private static func interpolation(_ cursor: inout EditorLexicalCursor, closing: Int, depth: Int) throws {
        guard depth <= maximumStringNesting else { throw EditorLexicalStop.tokenBudget }
        var braces = 0, groups = 0
        var formatting = false
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if unit == 125, braces == 0, (0..<closing).allSatisfy({ cursor.at(cursor.index + $0, 125) }) {
                try cursor.advance(closing)
                return
            }
            if formatting { try cursor.advance(); continue }
            if try comment(&cursor) || literal(&cursor, depth: depth) { continue }
            if unit == 58, braces == 0, groups == 0, !cursor.at(cursor.index - 1, 58), !cursor.at(cursor.index + 1, 58) {
                formatting = true
            } else {
                switch unit {
                case 123: braces += 1
                case 125 where braces > 0: braces -= 1
                case 40, 91: groups += 1
                case 41, 93: groups = max(0, groups - 1)
                default: break
                }
            }
            try cursor.advance()
        }
    }

    private static func number(_ cursor: inout EditorLexicalCursor) throws {
        let start = cursor.index
        let prefixed = cursor.at(start, 48) && start + 1 < cursor.units.count && [66, 88, 98, 120].contains(cursor.units[start + 1])
        if prefixed {
            let binary = cursor.at(start + 1, 66) || cursor.at(start + 1, 98)
            try cursor.advance(2)
            try digits(&cursor, radix: binary ? 2 : 16)
        } else {
            try digits(&cursor, radix: 10)
            let next = cursor.index
            if cursor.at(next, 46), next + 1 < cursor.units.count, EditorLexicalCursor.digit(cursor.units[next + 1]) {
                try cursor.advance()
                try digits(&cursor, radix: 10)
            }
            if cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101) {
                var exponent = cursor.index + 1
                if cursor.at(exponent, 43) || cursor.at(exponent, 45) { exponent += 1 }
                if exponent < cursor.units.count, EditorLexicalCursor.digit(cursor.units[exponent]) {
                    try cursor.advance(exponent - cursor.index)
                    try digits(&cursor, radix: 10)
                }
            }
        }
        guard cursor.index < cursor.units.count else { return }
        let suffix = cursor.units[cursor.index]
        if !prefixed, [68, 70, 77, 100, 102, 109].contains(suffix) {
            try cursor.advance()
        } else if suffix == 76 || suffix == 108 {
            try cursor.advance()
            if cursor.at(cursor.index, 85) || cursor.at(cursor.index, 117) { try cursor.advance() }
        } else if suffix == 85 || suffix == 117 {
            try cursor.advance()
            if cursor.at(cursor.index, 76) || cursor.at(cursor.index, 108) { try cursor.advance() }
        }
    }

    private static func digits(_ cursor: inout EditorLexicalCursor, radix: Int) throws {
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            let valid = switch radix {
            case 2: unit == 48 || unit == 49
            case 16: EditorLexicalCursor.digit(unit) || (65...70).contains(unit) || (97...102).contains(unit)
            default: EditorLexicalCursor.digit(unit)
            }
            guard valid || unit == 95 else { return }
            try cursor.advance()
        }
    }
}
