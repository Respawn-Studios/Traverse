import Foundation

/// Display the authored Java Properties record, including its escapes.
/// This reader draws token ranges and never loads application settings.
enum EditorJavaPropertiesSyntax {
    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < cursor.units.count {
                    try skipSpace(&cursor, continuing: false)
                    guard cursor.index < cursor.units.count else { break }
                    let start = cursor.index
                    let unit = cursor.units[start]
                    if newline(unit) {
                        try cursor.advance()
                    } else if unit == 35 || unit == 33 {
                        while cursor.index < cursor.units.count && !newline(cursor.units[cursor.index]) { try cursor.advance() }
                        try cursor.emit(start, .comment)
                    } else {
                        try readRecord(from: start, cursor: &cursor)
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop {
                return stop.result
            } catch {
                return .plain(.cancelled)
            }
        }
    }

    private static func readRecord(from start: Int, cursor: inout EditorLexicalCursor) throws {
        try consume(&cursor, stopping: { space($0) || $0 == 61 || $0 == 58 })
        let separator = cursor.index
        try cursor.emit(start, .property)
        try skipSpace(&cursor, continuing: true)
        if cursor.at(cursor.index, 61) || cursor.at(cursor.index, 58) {
            try cursor.advance()
            try skipSpace(&cursor, continuing: true)
        }
        try cursor.emit(separator, .punctuation)
        let value = cursor.index
        try consume(&cursor, stopping: { _ in false })
        try cursor.emit(value, .string)
    }

    private static func consume(_ cursor: inout EditorLexicalCursor, stopping: (UInt16) -> Bool) throws {
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if newline(unit) || stopping(unit) { return }
            try cursor.advance()
            guard unit == 92, cursor.index < cursor.units.count else { continue }
            let escaped = cursor.units[cursor.index]
            try cursor.advance()
            if escaped == 13 && cursor.at(cursor.index, 10) { try cursor.advance() }
            if newline(escaped) { try skipSpace(&cursor, continuing: false) }
        }
    }

    private static func newline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }
    private static func space(_ unit: UInt16) -> Bool { EditorLexicalCursor.horizontal(unit) || unit == 12 }

    private static func skipSpace(_ cursor: inout EditorLexicalCursor, continuing: Bool) throws {
        while cursor.index < cursor.units.count {
            if space(cursor.units[cursor.index]) {
                try cursor.advance()
            } else if continuing, cursor.at(cursor.index, 92), cursor.index + 1 < cursor.units.count,
                      newline(cursor.units[cursor.index + 1]) {
                let prefix = cursor.at(cursor.index + 1, 13) && cursor.at(cursor.index + 2, 10) ? 3 : 2
                try cursor.advance(prefix)
            } else { break }
        }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var diagnostic: EditorDiagnostic?
        var index = 0
        while index < tokens.count {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let key = tokens[index]
            index += 1
            guard key.kind == .property || key.kind == .punctuation,
                  let line = lines.location(at: key.range.location)?.line else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else {
                return .init(availability: .limited, entries: entries, scopes: scopes, diagnostic: diagnostic)
            }
            var end = NSMaxRange(key.range)
            if tokens.indices.contains(index), tokens[index].kind == .punctuation, tokens[index].range.location == end {
                end = NSMaxRange(tokens[index].range)
                index += 1
            }
            let title = key.kind == .punctuation ? "Empty key" : EditorDocumentOutline.title(source,
                start: key.range.location, length: key.range.length)
                    .replacingOccurrences(of: "\r\n", with: "↵")
                    .replacingOccurrences(of: "\n", with: "↵")
                    .replacingOccurrences(of: "\r", with: "↵")
            var entry = EditorDocumentOutline.Entry(title: title, line: line, offset: key.range.location, depth: 0, kind: .property)
            var value: NSRange?
            if tokens.indices.contains(index), tokens[index].kind == .string, tokens[index].range.location == end {
                value = tokens[index].range
                end = NSMaxRange(tokens[index].range)
                entry.valueRange = tokens[index].range.location..<end
                index += 1
            }
            entries.append(entry)
            if let last = lines.location(at: end - 1), last.line > line {
                let boundary = lines.start(ofLine: last.line + 1) ?? end
                scopes.append(.init(entry: entry, end: boundary, contentStartsAfterLine: line))
            }
            if diagnostic == nil {
                let field = key.kind == .property ? invalidUnicodeEscape(in: source, range: key.range, cancelled: cancelled) : nil
                let problem = field ?? value.flatMap { invalidUnicodeEscape(in: source, range: $0, cancelled: cancelled) }
                if cancelled() { return .init(availability: .limited, entries: []) }
                if let problem, let position = lines.location(at: problem) {
                    diagnostic = .init(offset: problem, line: position.line, column: position.column,
                        message: "Use four hexadecimal digits after a Unicode escape.")
                }
            }
        }
        return .init(availability: .ready, entries: entries, scopes: scopes, diagnostic: diagnostic)
    }

    /// Check the escape after joining only escaped line endings. Keep its
    /// physical offset so the editor can jump to the authored backslash.
    private static func invalidUnicodeEscape(in source: NSString, range: NSRange,
                                            cancelled: @Sendable () -> Bool) -> Int? {
        let end = NSMaxRange(range)
        var offset = range.location, nextPoll = offset
        var remaining = 0, escape = offset
        func shouldStop() -> Bool {
            guard offset >= nextPoll else { return false }
            nextPoll = offset + 256
            return cancelled()
        }
        while offset < end {
            if shouldStop() { return nil }
            let unit = source.character(at: offset)
            if unit == 92, offset + 1 < end, newline(source.character(at: offset + 1)) {
                let carriageReturn = source.character(at: offset + 1) == 13
                offset += 2
                if carriageReturn, offset < end, source.character(at: offset) == 10 { offset += 1 }
                while offset < end, space(source.character(at: offset)) {
                    if shouldStop() { return nil }
                    offset += 1
                }
                continue
            }
            if remaining > 0 {
                guard EditorLexicalCursor.digit(unit) || (65...70).contains(unit) || (97...102).contains(unit) else { return escape }
                remaining -= 1
            } else if unit == 92, offset + 1 < end {
                if source.character(at: offset + 1) == 117 {
                    escape = offset
                    remaining = 4
                }
                offset += 1
            }
            offset += 1
        }
        return remaining > 0 ? escape : nil
    }
}
