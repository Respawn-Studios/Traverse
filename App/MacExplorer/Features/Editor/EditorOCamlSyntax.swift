import Foundation

enum EditorOCamlSyntax {
    private static let keywords: Set<String> = [
        "and", "as", "assert", "begin", "class", "constraint", "do", "done", "downto", "effect", "else", "end",
        "exception", "external", "for", "fun", "function", "functor", "if", "in", "include", "inherit", "initializer",
        "lazy", "let", "match", "method", "module", "mutable", "new", "nonrec", "object", "of", "open", "or",
        "private", "rec", "sig", "struct", "then", "to", "try", "type", "val", "virtual", "when", "while", "with",
    ]
    private static let primitiveTypes: Set<String> = ["bool", "bytes", "char", "exn", "float", "int", "int32", "int64",
        "list", "nativeint", "option", "result", "string", "unit"]
    private static let typeDeclarations: Set<String> = ["class", "exception", "module", "type"]
    private static let valueDeclarations: Set<String> = ["external", "let", "method", "val"]
    private static let symbolUnits = Set("!$%&*+-./:<=>?@^|~".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if unit == 40 && cursor.at(start + 1, 42) {
                        try skipComment(&cursor)
                        try cursor.emit(start, .comment)
                    } else if start == 0 && unit == 35 && cursor.at(1, 33) {
                        while cursor.index < units.count, !cursor.at(cursor.index, 10) { try cursor.advance() }
                        try cursor.emit(start, .comment)
                    } else if unit == 34 {
                        try skipString(&cursor)
                        try cursor.emit(start, .string)
                    } else if unit == 123, let tag = try quotedTag(in: &cursor) {
                        try skipQuoted(tag, in: &cursor)
                        try cursor.emit(start, .string)
                    } else if unit == 39, let end = characterEnd(at: start, in: units) {
                        try cursor.advance(end - start)
                        try cursor.emit(start, .string)
                    } else if unit == 39 && start + 1 < units.count && identifierStart(units[start + 1]) {
                        try cursor.advance(2)
                        try skipIdentifierTail(&cursor)
                        if stylesWords { try cursor.emit(start, .type) }
                    } else if identifierStart(unit) {
                        try cursor.advance()
                        try skipIdentifierTail(&cursor)
                        if stylesWords && cursor.index - start <= 96 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            if keywords.contains(word) { try cursor.emit(start, .keyword) }
                            else if word == "true" || word == "false" { try cursor.emit(start, .literal) }
                            else if primitiveTypes.contains(word) || word.first?.isUppercase == true { try cursor.emit(start, .type) }
                        }
                    } else if EditorLexicalCursor.digit(unit) {
                        let valid = try skipNumber(&cursor)
                        if stylesWords && valid { try cursor.emit(start, .number) }
                    } else {
                        try cursor.advance()
                        if symbolUnits.contains(unit) {
                            while cursor.index < units.count, symbolUnits.contains(units[cursor.index]) { try cursor.advance() }
                            try cursor.emit(start, .punctuation)
                        } else if [40, 41, 44, 59, 91, 93, 96, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func identifierStart(_ unit: UInt16) -> Bool {
        unit < 128 ? EditorLexicalCursor.asciiIdentifierStart(unit) : Unicode.Scalar(unit)?.properties.isAlphabetic == true
    }
    private static func identifierPart(_ unit: UInt16) -> Bool {
        identifierStart(unit) || EditorLexicalCursor.digit(unit) || unit == 39
            || Unicode.Scalar(unit)?.properties.generalCategory == .nonspacingMark
    }
    private static func skipIdentifierTail(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, identifierPart(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func skipComment(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance(2)
        var depth = 1
        while cursor.index < cursor.units.count, depth > 0 {
            let index = cursor.index
            if cursor.at(index, 40), cursor.at(index + 1, 42) {
                depth += 1
                try cursor.advance(2)
            } else if cursor.at(index, 42), cursor.at(index + 1, 41) {
                depth -= 1
                try cursor.advance(2)
            } else if cursor.at(index, 34) { try skipString(&cursor) }
            else if cursor.at(index, 39), let end = characterEnd(at: index, in: cursor.units) { try cursor.advance(end - index) }
            else if cursor.at(index, 123), let tag = try quotedTag(in: &cursor) { try skipQuoted(tag, in: &cursor) }
            else { try cursor.advance() }
        }
    }

    private static func skipString(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let index = cursor.index
            try cursor.advance()
            if cursor.at(index, 34) { return }
            if cursor.at(index, 92), cursor.index < cursor.units.count { try cursor.advance() }
        }
    }

    private static func quotedTag(in cursor: inout EditorLexicalCursor) throws -> Range<Int>? {
        let start = cursor.index + 1
        var end = start
        while end < cursor.units.count {
            let unit = cursor.units[end]
            guard unit == 95 || (97...122).contains(unit) || unit >= 128 && Unicode.Scalar(unit)?.properties.isLowercase == true else { break }
            end += 1
            try cursor.poll()
        }
        return cursor.at(end, 124) ? start..<end : nil
    }

    private static func skipQuoted(_ tag: Range<Int>, in cursor: inout EditorLexicalCursor) throws {
        try cursor.advance(tag.upperBound + 1 - cursor.index)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 124) {
                let candidate = cursor.index + 1
                if cursor.at(candidate + tag.count, 125) {
                    var length = 0
                    while length < tag.count, cursor.units[candidate + length] == cursor.units[tag.lowerBound + length] {
                        length += 1
                        try cursor.poll()
                    }
                    if length == tag.count { try cursor.advance(tag.count + 2); return }
                }
            }
            try cursor.advance()
        }
    }

    private static func characterEnd(at start: Int, in units: [UInt16]) -> Int? {
        let first = start + 1
        guard first < units.count, ![10, 13, 39].contains(units[first]) else { return nil }
        var next = first + 1
        if units[first] == 92 {
            guard next < units.count, !EditorLexicalCursor.white(units[next]) else { return nil }
            let escape = units[next]
            next += 1
            if (48...57).contains(escape) || escape == 120 { next += 2 }
            else if escape == 111 { next += 3 }
        }
        return next < units.count && units[next] == 39 ? next + 1 : nil
    }

    private static func skipNumber(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        let radix: Int = if cursor.at(start, 48), cursor.at(start + 1, 120) || cursor.at(start + 1, 88) { 16 }
            else if cursor.at(start, 48), cursor.at(start + 1, 111) || cursor.at(start + 1, 79) { 8 }
            else if cursor.at(start, 48), cursor.at(start + 1, 98) || cursor.at(start + 1, 66) { 2 }
            else { 10 }
        if radix != 10 { try cursor.advance(2) }
        var valid = try skipDigits(radix, in: &cursor)
        let fractional = (radix == 10 || radix == 16) && cursor.at(cursor.index, 46) && !cursor.at(cursor.index + 1, 46)
        if fractional { try cursor.advance(); _ = try skipDigits(radix, in: &cursor) }
        let exponent = radix == 10 && (cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101))
            || radix == 16 && (cursor.at(cursor.index, 80) || cursor.at(cursor.index, 112))
        if exponent {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            let complete = try skipDigits(10, in: &cursor)
            valid = valid && complete
        } else if !fractional, cursor.index < cursor.units.count, [76, 108, 110].contains(cursor.units[cursor.index]) {
            try cursor.advance()
        }
        let end = cursor.index
        try skipIdentifierTail(&cursor)
        return valid && end == cursor.index
    }

    private static func skipDigits(_ radix: Int, in cursor: inout EditorLexicalCursor) throws -> Bool {
        var sawDigit = false
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            let digit = (48..<(48 + UInt16(min(radix, 10)))).contains(unit)
                || radix == 16 && ((65...70).contains(unit) || (97...102).contains(unit))
            guard digit || sawDigit && unit == 95 else { break }
            sawDigit = sawDigit || digit
            try cursor.advance()
        }
        return sawDigit
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = [], columns: [Int] = []
        for token in tokens where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range), isType = typeDeclarations.contains(word)
            guard isType || valueDeclarations.contains(word),
                  let location = lines.location(at: token.range.location), location.column <= 384 else { continue }
            let lineStart = token.range.location - location.column + 1
            guard (lineStart..<token.range.location).allSatisfy({ EditorLexicalCursor.horizontal(source.character(at: $0)) }),
                  let name = declarationName(after: NSMaxRange(token.range), word: word, in: source) else { continue }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries) }
            while let previous = columns.last, previous >= location.column { columns.removeLast() }
            entries.append(.init(title: name, line: location.line, offset: token.range.location, depth: columns.count,
                kind: isType ? .type : .function))
            columns.append(location.column)
        }
        return .init(availability: .ready, entries: entries)
    }

    private static func declarationName(after start: Int, word: String, in source: NSString) -> String? {
        let limit = min(source.length, start + 384)
        var offset = start
        func skipSpace() {
            while offset < limit, EditorLexicalCursor.horizontal(source.character(at: offset)) { offset += 1 }
        }
        func readName() -> String? {
            guard offset < limit, identifierStart(source.character(at: offset)) else { return nil }
            let first = offset
            offset += 1
            while offset < limit, identifierPart(source.character(at: offset)) { offset += 1 }
            guard offset < limit || limit == source.length, offset - first <= EditorDocumentOutline.maximumTitleUnits else { return nil }
            return source.substring(with: .init(location: first, length: offset - first))
        }
        skipSpace()
        if word == "type", offset < limit, source.character(at: offset) == 40 {
            offset += 1
            while offset < limit {
                let unit = source.character(at: offset)
                guard EditorLexicalCursor.horizontal(unit) || unit == 44 || identifierPart(unit) else { break }
                offset += 1
            }
            guard offset < limit, source.character(at: offset) == 41 else { return nil }
            offset += 1
            skipSpace()
        }
        if word == "type", offset < limit, source.character(at: offset) == 39 {
            offset += 1
            guard readName() != nil else { return nil }
            skipSpace()
        }
        var name = readName()
        while let modifier = name, ["nonrec", "private", "rec", "type", "virtual"].contains(modifier) {
            skipSpace()
            name = readName()
        }
        guard let name, name != "_", !keywords.contains(name) else { return nil }
        return name
    }
}
