import Foundation

enum EditorGitAttributesSyntax {
    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < units.count {
                    if EditorLexicalCursor.white(units[cursor.index]) { try cursor.advance(); continue }
                    let start = cursor.index
                    if units[start] == 35 {
                        try consumeRestOfLine(&cursor)
                        try cursor.emit(start, .comment)
                        continue
                    }
                    if units[start] == 34 {
                        try consumeQuotedPattern(&cursor)
                        try cursor.emit(start, .string)
                    } else {
                        while cursor.index < units.count, !EditorLexicalCursor.white(units[cursor.index]) { try cursor.advance() }
                        let macro = units[start..<cursor.index].starts(with: "[attr]".utf16)
                        try cursor.emit(start, macro ? .keyword : .type)
                    }
                    cursor.index = try cursor.horizontalEnd(cursor.index)
                    let attributes = cursor.index
                    try consumeRestOfLine(&cursor)
                    try cursor.emit(attributes, .property)
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        for (index, pattern) in tokens.enumerated() where pattern.kind != .comment && pattern.kind != .property {
            if cancelled() { return .init(availability: .limited, entries: []) }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries) }
            let start = pattern.range.location
            guard let line = lines.location(at: start)?.line else { continue }
            let label = EditorDocumentOutline.title(source, start: start, length: pattern.range.length)
            var entry = EditorDocumentOutline.Entry(title: label, line: line, offset: start, depth: 0, kind: .property)
            if tokens.indices.contains(index + 1), tokens[index + 1].kind == .property {
                let attributes = tokens[index + 1].range
                entry.valueRange = attributes.location..<NSMaxRange(attributes)
            }
            entries.append(entry)
        }
        return .init(availability: .ready, entries: entries)
    }

    private static func consumeRestOfLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, !isLineEnd(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func consumeQuotedPattern(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        while cursor.index < cursor.units.count, !isLineEnd(cursor.units[cursor.index]) {
            let unit = cursor.units[cursor.index]
            try cursor.advance()
            if unit == 34 { return }
            if unit == 92, cursor.index < cursor.units.count, !isLineEnd(cursor.units[cursor.index]) { try cursor.advance() }
        }
    }

    private static func isLineEnd(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }
}
