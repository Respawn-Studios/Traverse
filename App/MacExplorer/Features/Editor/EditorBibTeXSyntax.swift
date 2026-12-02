import Foundation

enum EditorBibTeXSyntax {
    private static let directives: Set<String> = ["comment", "preamble", "string"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index
                if cursor.at(start, 64) {
                    try entry(&cursor, styling: stylesWords)
                } else {
                    while cursor.index < units.count && !cursor.at(cursor.index, 64) {
                        if cursor.at(cursor.index, 37) { try endOfLine(&cursor) }
                        else { try cursor.advance() }
                    }
                    try cursor.emit(start, .comment)
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.tokenBudget) }
    }

    private static func entry(_ cursor: inout EditorLexicalCursor, styling: Bool) throws {
        let start = cursor.index
        try cursor.advance()
        let name = cursor.index
        let startsWithLetter = cursor.index < cursor.units.count && asciiLetter(cursor.units[cursor.index])
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 else { break }
            try cursor.advance()
        }
        let nameEnd = cursor.index
        try skipWhitespace(&cursor)
        guard startsWithLetter, nameEnd - name <= 64, cursor.index < cursor.units.count,
              let closing = closer(for: cursor.units[cursor.index]) else {
            try cursor.emit(start, .comment)
            return
        }
        let kind = String(decoding: cursor.units[name..<nameEnd], as: UTF16.self).lowercased()
        let delimiter = cursor.units[cursor.index]
        if kind == "comment" {
            try group(&cursor, opening: delimiter, closing: closing)
            try cursor.emit(start, .comment)
            return
        }
        if styling { try cursor.emit(start, .keyword, end: nameEnd) }
        try punctuation(&cursor, styling: styling)
        try skipWhitespace(&cursor)
        if !directives.contains(kind) {
            let start = cursor.index
            while cursor.index < cursor.units.count && isWord(cursor.units[cursor.index]) { try cursor.advance() }
            let end = cursor.index
            try skipWhitespace(&cursor)
            if styling, cursor.at(cursor.index, 44) || cursor.at(cursor.index, closing) { try cursor.emit(start, .type, end: end) }
        }
        while cursor.index < cursor.units.count {
            let start = cursor.index
            let unit = cursor.units[start]
            if unit == closing { try punctuation(&cursor, styling: styling); return }
            if unit == 64 { return }
            switch unit {
            case 37:
                try endOfLine(&cursor)
                try cursor.emit(start, .comment)
            case 34, 123:
                try group(&cursor, opening: unit, closing: unit == 34 ? 34 : 125)
                try cursor.emit(start, .string)
            case 35, 44, 61, 40, 41, 125:
                try punctuation(&cursor, styling: styling)
            default:
                if EditorLexicalCursor.white(unit) { try skipWhitespace(&cursor) }
                else { try word(&cursor, styling: styling) }
            }
        }
    }

    private static func group(_ cursor: inout EditorLexicalCursor, opening: UInt16, closing: UInt16) throws {
        try cursor.advance()
        let quoted = opening == 34
        var depth = quoted ? 0 : 1
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if quoted, unit == 125, depth == 0 { return }
            try cursor.advance()
            if quoted {
                if unit == closing && depth == 0 { return }
                if unit == 123 { depth += 1 }
                if unit == 125 { depth -= 1 }
            } else {
                if unit == opening { depth += 1 }
                if unit == closing {
                    depth -= 1
                    if depth == 0 { return }
                }
            }
        }
    }

    private static func word(_ cursor: inout EditorLexicalCursor, styling: Bool) throws {
        let start = cursor.index
        var numeric = true
        repeat {
            numeric = numeric && EditorLexicalCursor.digit(cursor.units[cursor.index])
            try cursor.advance()
        } while cursor.index < cursor.units.count && isWord(cursor.units[cursor.index])
        let end = cursor.index
        try skipWhitespace(&cursor)
        if styling {
            let kind: TextSyntaxToken.Kind = cursor.at(cursor.index, 61) ? .property : numeric ? .number : .literal
            try cursor.emit(start, kind, end: end)
        }
    }

    private static func asciiLetter(_ unit: UInt16) -> Bool { (65...90).contains(unit) || (97...122).contains(unit) }

    private static func isWord(_ unit: UInt16) -> Bool {
        switch unit {
        case 34, 35, 37, 40, 41, 44, 61, 64, 123, 125: false
        default: !EditorLexicalCursor.white(unit)
        }
    }

    private static func closer(for unit: UInt16) -> UInt16? {
        switch unit { case 123: 125; case 40: 41; default: nil }
    }

    private static func skipWhitespace(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count && EditorLexicalCursor.white(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func endOfLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count && !cursor.at(cursor.index, 10) && !cursor.at(cursor.index, 13) { try cursor.advance() }
    }

    private static func punctuation(_ cursor: inout EditorLexicalCursor, styling: Bool) throws {
        let offset = cursor.index
        try cursor.advance()
        if styling { try cursor.emit(offset, .punctuation) }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        typealias Entry = EditorDocumentOutline.Entry
        typealias Scope = EditorDocumentOutline.Scope
        var entries: [Entry] = [], scopes: [Scope] = []
        var active: (entry: Entry, opener: Int, closer: UInt16)?
        for (index, token) in tokens.enumerated() {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let offset = token.range.location
            if token.kind == .keyword {
                if let previous = active { scopes.append(.init(entry: previous.entry, end: offset, openingOffset: previous.opener)) }
                active = nil
                guard index + 2 < tokens.count, tokens[index + 1].kind == .punctuation else { continue }
                let opener = tokens[index + 1].range.location, key = tokens[index + 2]
                guard key.kind == .type, key.range.length <= EditorDocumentOutline.maximumTitleUnits,
                      let closing = closer(for: source.character(at: opener)), let line = lines.location(at: offset)?.line else { continue }
                if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries, scopes: scopes) }
                var entry = Entry(title: source.substring(with: key.range), line: line, offset: offset, depth: 0, kind: .heading)
                entry.valueRange = key.range.location..<NSMaxRange(key.range)
                entries.append(entry)
                active = (entry, opener, closing)
            } else if let current = active, token.kind == .punctuation, source.character(at: offset) == current.closer {
                scopes.append(.init(entry: current.entry, end: NSMaxRange(token.range), openingOffset: current.opener))
                active = nil
            }
        }
        if let active { scopes.append(.init(entry: active.entry, end: source.length, openingOffset: active.opener)) }
        return .init(availability: .ready, entries: entries, scopes: scopes)
    }

    static func openingEntry(in input: NSString, from contentStart: Int, to caret: Int) -> UInt16? {
        guard contentStart < caret, caret <= EditorIndentation.lexicalInputLimit, input.character(at: contentStart) == 64,
              case .tokens(let tokens) = color(Array(input.substring(to: caret).utf16), stylesWords: true, cancelled: { Task.isCancelled })
        else { return nil }
        let header = tokens.suffix(4)
        guard header.map(\.kind) == [.keyword, .punctuation, .type, .punctuation], let first = header.first,
              first.range.location == contentStart, let last = header.last, input.character(at: last.range.location) == 44 else { return nil }
        return closer(for: input.character(at: header[header.startIndex + 1].range.location))
    }
}
