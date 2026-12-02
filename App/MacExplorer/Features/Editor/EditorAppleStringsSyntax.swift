import Foundation

/// The quoted, UTF-8 form of Apple's .strings tables. Keep authored escapes
/// and source offsets; this is a structure check of the open draft.
enum EditorAppleStringsSyntax {
    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            var expectsValue = false
            do {
                while cursor.index < units.count {
                    let start = cursor.index
                    let unit = units[start]
                    if EditorLexicalCursor.white(unit) || unit == 11 || unit == 12 || (start == 0 && unit == 0xFEFF) {
                        try cursor.advance()
                    } else if unit == 47 && cursor.at(start + 1, 47) {
                        try cursor.advance(2)
                        while cursor.index < units.count && !cursor.at(cursor.index, 10) && !cursor.at(cursor.index, 13) {
                            try cursor.advance()
                        }
                        try cursor.emit(start, .comment)
                    } else if unit == 47 && cursor.at(start + 1, 42) {
                        try cursor.advance(2)
                        while cursor.index < units.count {
                            if cursor.at(cursor.index, 42) && cursor.at(cursor.index + 1, 47) {
                                try cursor.advance(2)
                                break
                            }
                            try cursor.advance()
                        }
                        try cursor.emit(start, .comment)
                    } else if unit == 34 {
                        let closed = try consumeString(&cursor)
                        try cursor.emit(start, closed ? (expectsValue ? .string : .property) : .literal)
                    } else {
                        if unit == 61 || unit == 59 { expectsValue = unit == 61 }
                        try cursor.advance()
                        try cursor.emit(start, .punctuation)
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop {
                return stop.result
            } catch { return .plain(.cancelled) }
        }
    }

    private static func consumeString(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            try cursor.advance()
            if unit == 34 { return true }
            if unit == 92 && cursor.index < cursor.units.count { try cursor.advance() }
        }
        return false
    }

    private enum Expected {
        case key, separator(TextSyntaxToken), value(TextSyntaxToken), terminator(TextSyntaxToken, TextSyntaxToken)

        var message: String {
            switch self {
            case .key: "Put double quotes around the localization key."
            case .separator: "Add = followed by a quoted value, or end the key with a semicolon."
            case .value: "Add a quoted value after =."
            case .terminator: "End this entry with a semicolon."
            }
        }

        var completeEntry: (key: TextSyntaxToken, value: TextSyntaxToken?)? {
            switch self {
            case .separator(let key): (key, nil)
            case .terminator(let key, let value): (key, value)
            case .key, .value: nil
            }
        }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var expected = Expected.key
        var entries: [EditorDocumentOutline.Entry] = []
        func incomplete(_ offset: Int, _ message: String) -> EditorDocumentOutline {
            let issue = lines.location(at: offset).map {
                EditorDiagnostic(offset: offset, line: $0.line, column: $0.column, message: message)
            }
            return .init(availability: .limited, entries: entries, diagnostic: issue)
        }
        for token in tokens {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let start = token.range.location
            let end = NSMaxRange(token.range)
            if token.kind == .comment {
                if source.character(at: start + 1) == 42,
                   token.range.length < 4 || source.character(at: end - 2) != 42 || source.character(at: end - 1) != 47 {
                    return incomplete(start, "Close this comment with */.")
                }
                continue
            }
            if token.kind == .literal { return incomplete(start, "Close this string with double quotes.") }
            let mark = token.kind == .punctuation ? source.character(at: start) : 0
            if mark == 59, let (key, value) = expected.completeEntry {
                guard entries.count < EditorDocumentOutline.maximumEntries,
                      let line = lines.location(at: key.range.location)?.line else {
                    return .init(availability: .limited, entries: entries)
                }
                let name = EditorDocumentOutline.title(source, start: key.range.location + 1, length: key.range.length - 2)
                var entry = EditorDocumentOutline.Entry(title: name.isEmpty ? "Empty key" : name,
                    line: line, offset: key.range.location, depth: 0, kind: .property)
                if let value { entry.valueRange = (value.range.location + 1)..<(NSMaxRange(value.range) - 1) }
                entries.append(entry)
                expected = .key
                continue
            }
            switch expected {
            case .key where token.kind == .property: expected = .separator(token)
            case .separator(let key) where mark == 61: expected = .value(key)
            case .value(let key) where token.kind == .string: expected = .terminator(key, token)
            default: return incomplete(start, expected.message)
            }
        }
        if case .key = expected { return .init(availability: .ready, entries: entries) }
        return incomplete(source.length, expected.message)
    }
}
