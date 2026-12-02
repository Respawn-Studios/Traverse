import Foundation

enum EditorNixSyntax {
    private enum Stop: Error { case nesting }
    private static let keywords: Set<String> = ["assert", "else", "if", "in", "inherit", "let", "or", "rec", "then", "with"]
    private static let literals: Set<String> = ["false", "null", "true"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                if try consumeComment(&cursor) {
                    try cursor.emit(start, .comment)
                } else if unit == 34 || isIndentedString(cursor) {
                    try consumeString(&cursor, depth: 0)
                    try cursor.emit(start, .string)
                } else if isInterpolation(cursor) {
                    try consumeInterpolation(&cursor, depth: 0)
                    try cursor.emit(start, .string)
                } else if unit == 47, cursor.at(start + 1, 47) {
                    try cursor.advance(2)
                } else if isPathStart(cursor) {
                    try consumePath(&cursor)
                    try cursor.emit(start, .string)
                } else if unit == 60, let end = try searchPathEnd(&cursor) {
                    try cursor.advance(end - start)
                    try cursor.emit(start, .string)
                } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                    repeat { try cursor.advance() }
                    while cursor.index < units.count && identifierUnit(units[cursor.index])
                    if isPathStart(cursor) && cursor.at(cursor.index, 47) {
                        try consumePath(&cursor)
                        try cursor.emit(start, .string)
                    } else if stylesWords {
                        let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        let after = try cursor.horizontalEnd(cursor.index)
                        if keywords.contains(word) { try cursor.emit(start, .keyword) }
                        else if literals.contains(word) { try cursor.emit(start, .literal) }
                        else if cursor.at(after, 61), !cursor.at(after + 1, 61) { try cursor.emit(start, .property) }
                    }
                } else if EditorLexicalCursor.digit(unit) {
                    try consumeNumber(&cursor)
                    if stylesWords { try cursor.emit(start, .number) }
                } else {
                    try cursor.advance()
                    if [40, 41, 46, 59, 61, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.stringNesting) }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var depth = 0, limited = false
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            let start = token.range.location
            if token.kind == .punctuation {
                if source.character(at: start) == 123 { depth += 1 }
                else if source.character(at: start) == 125 { depth = max(0, depth - 1) }
            } else if token.kind == .property, let first = attributeStart(in: source, endingAt: start),
                      let location = lines.location(at: first) {
                guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; break }
                let title = EditorDocumentOutline.title(source, start: first, length: NSMaxRange(token.range) - first)
                entries.append(.init(title: title, line: location.line, offset: first, depth: max(0, depth - 1), kind: .property))
            }
        }
        return .init(availability: limited || depth != 0 ? .limited : .ready, entries: entries)
    }

    private static func attributeStart(in source: NSString, endingAt lastPart: Int) -> Int? {
        let lower = max(0, lastPart - 512)
        var start = lastPart
        while start > lower {
            var dot = start - 1
            while dot >= lower, EditorLexicalCursor.horizontal(source.character(at: dot)) { dot -= 1 }
            guard dot >= lower, source.character(at: dot) == 46 else { return start }
            var end = dot
            while end > lower, EditorLexicalCursor.horizontal(source.character(at: end - 1)) { end -= 1 }
            var previous = end
            while previous > lower, identifierUnit(source.character(at: previous - 1)) { previous -= 1 }
            guard previous < end, EditorLexicalCursor.asciiIdentifierStart(source.character(at: previous)) else { return nil }
            start = previous
        }
        return lower == 0 ? start : nil
    }

    private static func identifierUnit(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || unit == 39
    }

    private static func consumeComment(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        if cursor.at(cursor.index, 35) {
            while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                try cursor.advance()
            }
            return true
        }
        guard cursor.at(cursor.index, 47), cursor.at(cursor.index + 1, 42) else { return false }
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, 47) { try cursor.advance(2); break }
            try cursor.advance()
        }
        return true
    }

    private static func isIndentedString(_ cursor: EditorLexicalCursor) -> Bool {
        cursor.at(cursor.index, 39) && cursor.at(cursor.index + 1, 39)
    }

    private static func isInterpolation(_ cursor: EditorLexicalCursor) -> Bool {
        cursor.at(cursor.index, 36) && cursor.at(cursor.index + 1, 123)
    }

    private static func consumeString(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        guard depth < 24 else { throw Stop.nesting }
        let indented = isIndentedString(cursor)
        try cursor.advance(indented ? 2 : 1)
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if indented, isIndentedString(cursor) {
                try cursor.advance(2)
                if cursor.at(cursor.index, 39) || cursor.at(cursor.index, 36) { try cursor.advance() }
                else if cursor.at(cursor.index, 92) { try cursor.advance(min(2, cursor.units.count - cursor.index)) }
                else { return }
            } else if !indented, unit == 34 {
                try cursor.advance()
                return
            } else if !indented, unit == 92 {
                try cursor.advance(min(2, cursor.units.count - cursor.index))
            } else if isInterpolation(cursor) {
                try consumeInterpolation(&cursor, depth: depth + 1)
            } else { try cursor.advance() }
        }
    }

    private static func consumeInterpolation(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        guard depth < 24 else { throw Stop.nesting }
        try cursor.advance(2)
        var braces = 1
        while cursor.index < cursor.units.count, braces > 0 {
            if try consumeComment(&cursor) { continue }
            if cursor.at(cursor.index, 34) || isIndentedString(cursor) {
                try consumeString(&cursor, depth: depth + 1)
                continue
            }
            if EditorLexicalCursor.asciiIdentifierStart(cursor.units[cursor.index]) {
                repeat { try cursor.advance() }
                while cursor.index < cursor.units.count && identifierUnit(cursor.units[cursor.index])
                continue
            }
            if cursor.at(cursor.index, 123) { braces += 1 }
            else if cursor.at(cursor.index, 125) { braces -= 1 }
            guard braces <= 64 else { throw Stop.nesting }
            try cursor.advance()
        }
    }

    private static func pathCharacter(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || [43, 45, 46, 47].contains(unit)
    }

    private static func isPathStart(_ cursor: EditorLexicalCursor) -> Bool {
        let start = cursor.index
        let slash: Int
        if cursor.at(start, 47) { slash = start }
        else if cursor.at(start, 46), cursor.at(start + 1, 46) { slash = start + 2 }
        else if cursor.at(start, 46) || cursor.at(start, 126) { slash = start + 1 }
        else { return false }
        return cursor.at(slash, 47) && slash + 1 < cursor.units.count && !cursor.at(slash + 1, 47)
            && (pathCharacter(cursor.units[slash + 1]) || (cursor.at(slash + 1, 36) && cursor.at(slash + 2, 123)))
    }

    private static func consumePath(_ cursor: inout EditorLexicalCursor) throws {
        if cursor.at(cursor.index, 126) { try cursor.advance() }
        while cursor.index < cursor.units.count {
            if isInterpolation(cursor) { try consumeInterpolation(&cursor, depth: 0) }
            else if pathCharacter(cursor.units[cursor.index]) { try cursor.advance() }
            else { return }
        }
    }

    private static func searchPathEnd(_ cursor: inout EditorLexicalCursor) throws -> Int? {
        var end = cursor.index + 1
        let limit = min(cursor.units.count, end + 512)
        while end < limit, pathCharacter(cursor.units[end]) { end += 1; try cursor.poll() }
        return end > cursor.index + 1 && cursor.at(end, 62) ? end + 1 : nil
    }

    private static func consumeNumber(_ cursor: inout EditorLexicalCursor) throws {
        func digits(_ cursor: inout EditorLexicalCursor) throws {
            while cursor.index < cursor.units.count, EditorLexicalCursor.digit(cursor.units[cursor.index]) { try cursor.advance() }
        }
        try digits(&cursor)
        if cursor.at(cursor.index, 46), cursor.index + 1 < cursor.units.count,
           EditorLexicalCursor.digit(cursor.units[cursor.index + 1]) { try cursor.advance(); try digits(&cursor) }
        if cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101) {
            let sign = cursor.at(cursor.index + 1, 43) || cursor.at(cursor.index + 1, 45)
            let start = cursor.index + (sign ? 2 : 1)
            if start < cursor.units.count, EditorLexicalCursor.digit(cursor.units[start]) {
                try cursor.advance(start - cursor.index)
                try digits(&cursor)
            }
        }
    }
}
