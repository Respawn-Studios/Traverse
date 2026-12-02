import Foundation

enum EditorFSharpSyntax {
    private static let keywords: Set<String> = [
        "abstract", "and", "as", "assert", "base", "begin", "class", "default", "delegate", "do", "done", "downcast",
        "downto", "elif", "else", "end", "exception", "extern", "finally", "fixed", "for", "fun", "function", "global",
        "if", "in", "inherit", "inline", "interface", "internal", "lazy", "let", "match", "member", "module", "mutable",
        "namespace", "new", "of", "open", "or", "override", "private", "public", "rec", "return", "static", "struct",
        "then", "to", "try", "type", "upcast", "use", "val", "void", "when", "while", "with", "yield",
    ]
    private static let literals: Set<String> = ["null", "true", "false", "infinity", "infinityf", "nan", "nanf"]
    private static let typeDeclarations: Set<String> = ["namespace", "module", "type", "exception"]
    private static let valueDeclarations: Set<String> = ["let", "and", "val", "member", "override", "abstract", "default"]
    private static let modifiers: Set<String> = ["abstract", "default", "inline", "internal", "member", "mutable", "private", "public", "rec", "static"]
    private static let integerSuffixes: Set<String> = ["", "y", "uy", "s", "us", "l", "u", "ul", "n", "un", "L", "UL", "I"]
    private static let realSuffixes: Set<String> = ["", "f", "F", "m", "M"]
    private static let operatorUnits: Set<UInt16> = Set("!%&*+-./<=>?@^|~:".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if try skipComment(&cursor) { try cursor.emit(start, .comment); continue }
                    if unit == 35 && linePrefixIsWhite(before: start, units: units) {
                        try skipLine(&cursor)
                        try cursor.emit(start, start == 0 && cursor.at(1, 33) ? .comment : .keyword)
                        continue
                    }
                    if try skipQuoted(&cursor, depth: 0, interpolates: true) || skipQuotedIdentifier(&cursor) {
                        try cursor.emit(start, .string)
                        continue
                    }
                    if unit == 39 || unit == 94, cursor.index + 1 < units.count, identifierStart(units[cursor.index + 1]) {
                        try cursor.advance()
                        try skipIdentifier(&cursor)
                        if stylesWords { try cursor.emit(start, .type) }
                        continue
                    }
                    if identifierStart(unit) {
                        try skipIdentifier(&cursor)
                        if stylesWords, cursor.index - start <= 96 {
                            let name = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            if keywords.contains(name) { try cursor.emit(start, .keyword) }
                            else if literals.contains(name) { try cursor.emit(start, .literal) }
                            else if (65...90).contains(unit) { try cursor.emit(start, .type) }
                        }
                        continue
                    }
                    if EditorLexicalCursor.digit(unit) {
                        let valid = try skipNumber(&cursor)
                        if stylesWords, valid { try cursor.emit(start, .number) }
                        continue
                    }
                    try cursor.advance()
                    if operatorUnits.contains(unit) {
                        while cursor.index < units.count, operatorUnits.contains(units[cursor.index]),
                              !(cursor.at(cursor.index, 47) && cursor.at(cursor.index + 1, 47)) { try cursor.advance() }
                        try cursor.emit(start, .punctuation)
                    } else if [40, 41, 44, 59, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func identifierStart(_ unit: UInt16) -> Bool { EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 }
    private static func identifierBody(_ unit: UInt16) -> Bool { identifierStart(unit) || EditorLexicalCursor.digit(unit) || unit == 39 }

    private static func skipIdentifier(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        while cursor.index < cursor.units.count, identifierBody(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func linePrefixIsWhite(before offset: Int, units: [UInt16]) -> Bool {
        for index in (max(0, offset - 256)..<offset).reversed() {
            if units[index] == 10 || units[index] == 13 { return true }
            if !EditorLexicalCursor.horizontal(units[index]) { return false }
        }
        return offset <= 256
    }

    private static func skipLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
    }

    private static func skipComment(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        if cursor.at(start, 47), cursor.at(start + 1, 47) { try skipLine(&cursor); return true }
        guard cursor.at(start, 40), cursor.at(start + 1, 42), !cursor.at(start + 2, 41) else { return false }
        try cursor.advance(2)
        var depth = 1
        while cursor.index < cursor.units.count, depth > 0 {
            let index = cursor.index
            if try skipQuoted(&cursor, depth: 0, interpolates: false) { continue }
            if cursor.at(index, 40), cursor.at(index + 1, 42) {
                if cursor.at(index + 2, 41) { try cursor.advance(3) }
                else { depth += 1; try cursor.advance(2) }
            } else if cursor.at(index, 42), cursor.at(index + 1, 41) {
                depth -= 1
                try cursor.advance(2)
            } else { try cursor.advance() }
        }
        return true
    }

    private static func skipQuotedIdentifier(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        guard cursor.at(cursor.index, 96), cursor.at(cursor.index + 1, 96) else { return false }
        try cursor.advance(2)
        while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
            if cursor.at(cursor.index, 96), cursor.at(cursor.index + 1, 96) { try cursor.advance(2); break }
            try cursor.advance()
        }
        return true
    }

    private static func skipCharacter(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        guard cursor.at(start, 39), start + 1 < cursor.units.count, !EditorLexicalCursor.white(cursor.units[start + 1]) || cursor.at(start + 1, 32)
        else { return false }
        var close = start + 2
        if cursor.at(start + 1, 92), start + 2 < cursor.units.count {
            close = switch cursor.units[start + 2] {
            case 120: start + 5
            case 117: start + 7
            case 85: start + 11
            case 48...57: start + 5
            default: start + 3
            }
        }
        guard cursor.at(close, 39) else { return false }
        try cursor.advance(close - start + (cursor.at(close + 1, 66) ? 2 : 1))
        return true
    }

    private static func skipQuoted(_ cursor: inout EditorLexicalCursor, depth: Int, interpolates: Bool) throws -> Bool {
        if try skipCharacter(&cursor) { return true }
        var begin = cursor.index, braces = 0
        var verbatim = cursor.at(begin, 64)
        if verbatim { begin += 1 }
        if interpolates {
            while cursor.at(begin, 36), braces < 32 { begin += 1; braces += 1 }
            if !verbatim, braces == 1, cursor.at(begin, 64) { verbatim = true; begin += 1 }
        }
        guard cursor.at(begin, 34) else { return false }
        guard depth < 24 else { throw EditorLexicalStop.tokenBudget }
        let triple = cursor.at(begin + 1, 34) && cursor.at(begin + 2, 34)
        try cursor.advance(begin - cursor.index + (triple ? 3 : 1))
        while cursor.index < cursor.units.count {
            let index = cursor.index
            if !triple, !verbatim, cursor.at(index, 92) { try cursor.advance(min(2, cursor.units.count - index)); continue }
            if cursor.at(index, 34) {
                if triple, cursor.at(index + 1, 34), cursor.at(index + 2, 34) { try cursor.advance(3); break }
                if !triple {
                    if verbatim, cursor.at(index + 1, 34) { try cursor.advance(2); continue }
                    try cursor.advance()
                    break
                }
            }
            if braces > 0, cursor.at(index, 123) {
                if braces == 1, cursor.at(index + 1, 123) { try cursor.advance(2); continue }
                if (0..<braces).allSatisfy({ cursor.at(index + $0, 123) }) {
                    try cursor.advance(braces)
                    try skipInterpolation(&cursor, braces: braces, depth: depth + 1)
                    continue
                }
            }
            try cursor.advance()
        }
        if cursor.at(cursor.index, 66) { try cursor.advance() }
        return true
    }

    private static func skipInterpolation(_ cursor: inout EditorLexicalCursor, braces: Int, depth: Int) throws {
        var nested = 0
        while cursor.index < cursor.units.count {
            if try skipComment(&cursor) || skipQuoted(&cursor, depth: depth, interpolates: true) || skipQuotedIdentifier(&cursor) { continue }
            let index = cursor.index
            if identifierStart(cursor.units[index]) { try skipIdentifier(&cursor); continue }
            if cursor.at(index, 123) { nested += 1 }
            else if cursor.at(index, 125) {
                if nested > 0 { nested -= 1 }
                else if (0..<braces).allSatisfy({ cursor.at(index + $0, 125) }) { try cursor.advance(braces); return }
            }
            try cursor.advance()
        }
    }

    private static func skipNumber(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        let radix: Int = if cursor.at(start, 48), let unit = cursor.units.dropFirst(start + 1).first {
            switch unit { case 88, 120: 16; case 79, 111: 8; case 66, 98: 2; default: 10 }
        } else { 10 }
        if radix != 10 { try cursor.advance(2) }
        func digits(_ cursor: inout EditorLexicalCursor) throws -> Bool {
            let first = cursor.index
            var lastWasDigit = false
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                let valid = (48..<(48 + UInt16(min(radix, 10)))).contains(unit)
                    || radix == 16 && ((65...70).contains(unit) || (97...102).contains(unit))
                guard valid || unit == 95 && lastWasDigit else { break }
                lastWasDigit = valid
                try cursor.advance()
            }
            return cursor.index > first && lastWasDigit
        }
        var valid = try digits(&cursor), fractional = false
        let next = cursor.index + 1
        if radix == 10, cursor.at(cursor.index, 46), next < cursor.units.count, EditorLexicalCursor.digit(cursor.units[next]) {
            fractional = true
            try cursor.advance()
            let fraction = try digits(&cursor)
            valid = valid && fraction
        }
        if radix == 10, cursor.at(cursor.index, 101) || cursor.at(cursor.index, 69) {
            fractional = true
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            let exponent = try digits(&cursor)
            valid = valid && exponent
        }
        let end = cursor.index
        while cursor.index < cursor.units.count, identifierBody(cursor.units[cursor.index]) { try cursor.advance() }
        guard valid, cursor.index - end <= 3 else { return false }
        let suffix = String(decoding: cursor.units[end..<cursor.index], as: UTF16.self)
        if fractional { return realSuffixes.contains(suffix) }
        return integerSuffixes.contains(suffix) || radix == 10 && realSuffixes.contains(suffix) || radix == 16 && ["lf", "LF"].contains(suffix)
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken], cancelled: @Sendable () -> Bool)
        -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var indentation: [Int] = []
        for token in tokens where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range)
            let isType = typeDeclarations.contains(word)
            guard isType || valueDeclarations.contains(word), let position = lines.location(at: token.range.location),
                  position.column <= 257 else { continue }
            let lineStart = token.range.location + 1 - position.column
            let prefix = source.substring(with: .init(location: lineStart, length: token.range.location - lineStart))
            guard prefix.split(whereSeparator: { $0 == " " || $0 == "\t" }).allSatisfy({ $0 == "static" }),
                  let name = declarationName(after: NSMaxRange(token.range), in: source) else { continue }
            while let last = indentation.last, last >= position.column { indentation.removeLast() }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries) }
            entries.append(.init(title: name, line: position.line, offset: token.range.location, depth: indentation.count,
                kind: isType ? .type : .function))
            indentation.append(position.column)
        }
        return .init(availability: .ready, entries: entries)
    }

    private static func declarationName(after offset: Int, in source: NSString) -> String? {
        let limit = min(source.length, offset + 512)
        guard offset < limit, EditorLexicalCursor.horizontal(source.character(at: offset)) else { return nil }
        var cursor = offset
        func segment() -> String? {
            guard cursor < limit else { return nil }
            let start = cursor
            if cursor + 1 < limit, source.character(at: cursor) == 96, source.character(at: cursor + 1) == 96 {
                cursor += 2
                while cursor + 1 < limit, ![10, 13].contains(source.character(at: cursor)) {
                    if source.character(at: cursor) == 96, source.character(at: cursor + 1) == 96 {
                        cursor += 2
                        return source.substring(with: .init(location: start, length: cursor - start))
                    }
                    cursor += 1
                }
                return nil
            }
            guard identifierStart(source.character(at: cursor)) else { return nil }
            cursor += 1
            while cursor < limit, identifierBody(source.character(at: cursor)) { cursor += 1 }
            return source.substring(with: .init(location: start, length: cursor - start))
        }
        while cursor < limit {
            while cursor < limit, EditorLexicalCursor.horizontal(source.character(at: cursor)) { cursor += 1 }
            guard var name = segment() else { return nil }
            if modifiers.contains(name) { continue }
            while cursor < limit, source.character(at: cursor) == 46 {
                cursor += 1
                guard let next = segment() else { return nil }
                name += "." + next
            }
            return name != "_" && name.utf16.count <= EditorDocumentOutline.maximumTitleUnits ? name : nil
        }
        return nil
    }
}
