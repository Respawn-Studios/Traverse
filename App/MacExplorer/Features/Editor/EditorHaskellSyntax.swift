import Foundation

enum EditorHaskellSyntax {
    private static let keywords: Set<String> = [
        "as", "case", "class", "data", "default", "deriving", "do", "else", "family", "forall", "foreign", "hiding", "if",
        "import", "in", "infix", "infixl", "infixr", "instance", "let", "module", "newtype", "of", "qualified", "role",
        "safe", "then", "type", "unsafe", "where",
    ]
    private static let typeDeclarations: Set<String> = ["class", "data", "module", "newtype", "type"]
    private static let symbols = Set("!#$%&*+./<=>?@\\^|-~:".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if cursor.at(start, 123), cursor.at(start + 1, 45) {
                        try skipBlockComment(&cursor)
                        try cursor.emit(start, .comment)
                    } else if (unit == 45 && beginsLineComment(at: start, end: units.count, unit: { units[$0] }))
                                || (start == 0 && unit == 35 && cursor.at(1, 33)) {
                        while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
                        try cursor.emit(start, .comment)
                    } else if unit == 34 {
                        try skipString(&cursor)
                        try cursor.emit(start, .string)
                    } else if unit == 39, let end = characterEnd(at: start, in: units) {
                        try cursor.advance(end - start)
                        try cursor.emit(start, .string)
                    } else if identifierStart(unit) {
                        try cursor.advance()
                        while cursor.index < units.count, identifierBody(units[cursor.index]) { try cursor.advance() }
                        if stylesWords, cursor.index - start <= 96 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            if keywords.contains(word) { try cursor.emit(start, .keyword) }
                            else if word == "True" || word == "False" { try cursor.emit(start, .literal) }
                            else if word.first?.isUppercase == true { try cursor.emit(start, .type) }
                        }
                    } else if EditorLexicalCursor.digit(unit) {
                        let valid = try skipNumber(&cursor)
                        if stylesWords, valid { try cursor.emit(start, .number) }
                    } else {
                        try cursor.advance()
                        if isSymbol(unit) {
                            while cursor.index < units.count, isSymbol(units[cursor.index]) { try cursor.advance() }
                            try cursor.emit(start, .punctuation)
                        } else if [40, 41, 44, 59, 91, 93, 96, 123, 125].contains(unit) {
                            try cursor.emit(start, .punctuation)
                        }
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    // A run of dashes introduces a comment only at the start of a lexeme
    // and when the next character cannot continue a symbolic operator.
    static func beginsLineComment(at start: Int, end: Int, unit: (Int) -> UInt16) -> Bool {
        guard start + 1 < end, unit(start) == 45, unit(start + 1) == 45 else { return false }
        var next = start + 2
        while next < end, unit(next) == 45 { next += 1 }
        return next == end || !isSymbol(unit(next))
    }

    private static func isSymbol(_ unit: UInt16) -> Bool {
        if unit < 128 { return symbols.contains(unit) }
        guard let scalar = Unicode.Scalar(unit) else { return false }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: return true
        default: return false
        }
    }

    private static func identifierStart(_ unit: UInt16) -> Bool {
        if unit < 128 { return EditorLexicalCursor.asciiIdentifierStart(unit) }
        return Unicode.Scalar(unit)?.properties.isAlphabetic == true
    }
    private static func identifierBody(_ unit: UInt16) -> Bool {
        identifierStart(unit) || EditorLexicalCursor.digit(unit) || unit == 39 || Unicode.Scalar(unit)?.properties.numericType == .decimal
    }

    private static func skipBlockComment(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance(2)
        var depth = 1
        while cursor.index < cursor.units.count, depth > 0 {
            let index = cursor.index
            if cursor.at(index, 123), cursor.at(index + 1, 45) {
                depth += 1
                try cursor.advance(2)
            } else if cursor.at(index, 45), cursor.at(index + 1, 125) {
                depth -= 1
                try cursor.advance(2)
            } else { try cursor.advance() }
        }
    }

    private static func skipString(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let index = cursor.index
            if cursor.at(index, 10) || cursor.at(index, 13) { return }
            try cursor.advance()
            if cursor.at(index, 34) { return }
            guard cursor.at(index, 92), cursor.index < cursor.units.count else { continue }
            if isSpace(cursor.units[cursor.index]) {
                while cursor.index < cursor.units.count, isSpace(cursor.units[cursor.index]) { try cursor.advance() }
                guard cursor.at(cursor.index, 92) else { return }
            }
            try cursor.advance()
        }
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        if unit < 128 { return EditorLexicalCursor.white(unit) || unit == 11 || unit == 12 }
        return Unicode.Scalar(unit)?.properties.isWhitespace == true
    }

    private static func characterEnd(at start: Int, in units: [UInt16]) -> Int? {
        let first = start + 1
        guard first < units.count, ![10, 13, 39].contains(units[first]) else { return nil }
        var next = first + 1
        if units[first] == 92 {
            guard next < units.count, !EditorLexicalCursor.white(units[next]), units[next] != 38 else { return nil }
            let lead = units[next]
            next += 1
            if lead != 39, lead != 34, lead != 92 {
                while next < min(first + 16, units.count), EditorLexicalCursor.asciiIdentifierContinuation(units[next]) { next += 1 }
            }
        } else if (0xD800...0xDBFF).contains(units[first]), next < units.count, (0xDC00...0xDFFF).contains(units[next]) {
            next += 1
        }
        return next < units.count && units[next] == 39 ? next + 1 : nil
    }

    private static func skipNumber(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        let radix: Int = if cursor.at(start, 48), cursor.at(start + 1, 111) || cursor.at(start + 1, 79) { 8 }
            else if cursor.at(start, 48), cursor.at(start + 1, 120) || cursor.at(start + 1, 88) { 16 }
            else { 10 }
        if radix != 10 { try cursor.advance(2) }
        func digits(_ cursor: inout EditorLexicalCursor) throws -> Bool {
            let begin = cursor.index
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                guard (48..<(48 + UInt16(min(radix, 10)))).contains(unit)
                      || radix == 16 && ((65...70).contains(unit) || (97...102).contains(unit)) else { break }
                try cursor.advance()
            }
            return cursor.index > begin
        }
        var valid = try digits(&cursor)
        let following = cursor.index + 1
        if radix == 10, cursor.at(cursor.index, 46), following < cursor.units.count, EditorLexicalCursor.digit(cursor.units[following]) {
            try cursor.advance()
            _ = try digits(&cursor)
        }
        if radix == 10, cursor.at(cursor.index, 101) || cursor.at(cursor.index, 69) {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            let exponent = try digits(&cursor)
            valid = valid && exponent
        }
        let end = cursor.index
        while cursor.index < cursor.units.count, identifierBody(cursor.units[cursor.index]) { try cursor.advance() }
        return valid && end == cursor.index
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var columns: [Int] = [], handledLine = 0
        for token in tokens where token.kind == .keyword || token.kind == .punctuation {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range)
            let declaration = token.kind == .keyword && typeDeclarations.contains(word)
            guard declaration || word == "::" || word == "=",
                  let location = lines.location(at: token.range.location), location.line != handledLine, location.column <= 384
            else { continue }
            let lineStart = token.range.location - location.column + 1
            var start = lineStart
            while start < token.range.location, EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
            let offset = start
            if declaration {
                guard start == token.range.location else { continue }
                start = NSMaxRange(token.range)
                while start < source.length, EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
            }
            let limit = min(source.length, start + EditorDocumentOutline.maximumTitleUnits + 1)
            guard start < limit, identifierStart(source.character(at: start)),
                  declaration || start < token.range.location else { continue }
            var end = start + 1
            while end < limit {
                let unit = source.character(at: end)
                guard identifierBody(unit) || word == "module" && unit == 46 else { break }
                end += 1
            }
            let name = source.substring(with: .init(location: start, length: end - start))
            guard end < limit || end == source.length && name.utf16.count <= EditorDocumentOutline.maximumTitleUnits,
                  name.first?.isUppercase == declaration, name != "_", !keywords.contains(name) else { continue }
            handledLine = location.line
            let column = offset - lineStart
            while let last = columns.last, last >= column { columns.removeLast() }
            if entries.last?.title == name, entries.last?.depth == columns.count {
                columns.append(column)
                continue
            }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries) }
            entries.append(.init(title: name, line: location.line, offset: offset, depth: columns.count,
                kind: declaration ? .type : .function))
            columns.append(column)
        }
        return .init(availability: .ready, entries: entries)
    }
}
