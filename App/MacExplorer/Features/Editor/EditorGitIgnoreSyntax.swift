import Foundation

/// Classifies the opened draft's rules in source order. Git owns matching,
/// inherited ignore files, and the meaning of a rule for a particular path.
enum EditorGitIgnoreSyntax {
    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < units.count {
                    let start = cursor.index
                    let kind: TextSyntaxToken.Kind = switch units[start] {
                    case 35: .comment
                    case 33: .keyword
                    default: .property
                    }
                    var hasContent = false
                    while cursor.index < units.count && !cursor.at(cursor.index, 10) {
                        if !cursor.at(cursor.index, 32) && !cursor.at(cursor.index, 13) { hasContent = true }
                        try cursor.advance()
                    }
                    let end = cursor.at(cursor.index - 1, 13) ? cursor.index - 1 : cursor.index
                    if hasContent { try cursor.emit(start, kind, end: end) }
                    if cursor.index < units.count { try cursor.advance() }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        for rule in tokens where rule.kind != .comment {
            if cancelled() { return .init(availability: .limited, entries: []) }
            if entries.count == EditorDocumentOutline.maximumEntries {
                return .init(availability: .limited, entries: entries)
            }
            let start = rule.range.location
            guard let line = lines.location(at: start)?.line else { continue }
            let label = EditorDocumentOutline.title(source, start: start, length: rule.range.length)
            entries.append(.init(title: label, line: line, offset: start, depth: 0, kind: .property))
        }
        return .init(availability: .ready, entries: entries)
    }
}
