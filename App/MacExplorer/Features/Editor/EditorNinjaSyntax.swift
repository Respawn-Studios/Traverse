import Foundation

/// Colors the draft and locates its written targets. Includes and command
/// bindings are text. Variable expansions are never evaluated.
enum EditorNinjaSyntax {
    private static let statements: Set<String> = ["build", "rule", "pool", "default", "include", "subninja"]

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        var entries: [EditorDocumentOutline.Entry] = []
        let unavailable = EditorDocumentOutline(availability: .limited, entries: [])
        guard !cancelled() else { return (.plain(.cancelled), unavailable) }
        return withoutActuallyEscaping(cancelled) { check in
            var c = EditorLexicalCursor(units, cancelled: check)
            var continuation = false, limited = false
            do {
                while c.index < units.count {
                    let line = c.index
                    let first = try c.horizontalEnd(line)
                    while c.index < units.count, !c.at(c.index, 10), !c.at(c.index, 13) { try c.advance() }
                    let end = c.index
                    if first < end, !continuation, c.at(first, 35) {
                        try c.emit(first, .comment, end: end)
                    } else if first < end {
                        if !continuation {
                            let entry = try header(from: first, through: end, topLevel: first == line, lines: lines, cursor: &c)
                            if let entry {
                                if entries.count < EditorDocumentOutline.maximumEntries { entries.append(entry) }
                                else { limited = true }
                            }
                        }
                        try substitutions(from: first, through: end, cursor: &c)
                    }
                    let fullComment = !continuation && first < end && c.at(first, 35)
                    var marker = end
                    while marker > first, c.at(marker - 1, 36) { marker -= 1; try c.poll() }
                    continuation = !fullComment && (end - marker) % 2 == 1
                    if c.at(c.index, 13) { try c.advance() }
                    if c.at(c.index, 10) { try c.advance() }
                }
                let syntax = c.finish()
                guard case .tokens = syntax else { return (syntax, unavailable) }
                return (syntax, .init(availability: limited ? .limited : .ready, entries: entries))
            } catch let limit as EditorLexicalStop { return (limit.result, unavailable) }
            catch { return (.plain(.cancelled), unavailable) }
        }
    }

    private static func header(from start: Int, through end: Int, topLevel: Bool, lines: EditorLineIndex?,
                               cursor c: inout EditorLexicalCursor) throws -> EditorDocumentOutline.Entry? {
        let wordEnd = try nameEnd(start, end, cursor: &c)
        guard wordEnd > start, wordEnd - start <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let next = try c.horizontalEnd(wordEnd)
        if next < end, c.at(next, 61) {
            try c.emit(start, .property, end: wordEnd)
            return nil
        }
        let word = String(decoding: c.units[start..<wordEnd], as: UTF16.self)
        guard topLevel, next > wordEnd, next < end, statements.contains(word) else { return nil }
        try c.emit(start, .keyword, end: wordEnd)
        guard let lines, let position = lines.location(at: next) else { return nil }
        let kind: EditorDocumentOutline.Entry.Kind
        let titleEnd: Int
        switch word {
        case "rule", "pool":
            kind = word == "rule" ? .function : .type
            titleEnd = try nameEnd(next, end, cursor: &c)
            guard try c.horizontalEnd(titleEnd) == end else { return nil }
        case "build":
            kind = .heading
            titleEnd = try firstPathEnd(next, end, cursor: &c)
            guard let separator = try buildSeparator(from: titleEnd, through: end, cursor: &c) else { return nil }
            let rule = try c.horizontalEnd(separator + 1)
            guard rule < end, try nameEnd(rule, end, cursor: &c) > rule else { return nil }
        default: return nil
        }
        guard titleEnd > next, titleEnd - next <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let title = String(decoding: c.units[next..<titleEnd], as: UTF16.self)
        return .init(title: title, line: position.line, offset: next, depth: 0, kind: kind)
    }

    private static func nameEnd(_ start: Int, _ end: Int, cursor c: inout EditorLexicalCursor) throws -> Int {
        var index = start
        while index < end, acceptsName(c.units[index], dots: true) { index += 1; try c.poll() }
        return index
    }

    private static func acceptsName(_ unit: UInt16, dots: Bool) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || dots && unit == 46
    }

    private static func firstPathEnd(_ first: Int, _ end: Int, cursor c: inout EditorLexicalCursor) throws -> Int {
        var index = first
        while index < end {
            let value = c.units[index]
            if EditorLexicalCursor.horizontal(value) || value == 58 || value == 124 { break }
            index += value == 36 && index + 1 < end ? 2 : 1
            try c.poll()
        }
        return index
    }

    private static func buildSeparator(from start: Int, through end: Int, cursor c: inout EditorLexicalCursor) throws -> Int? {
        var index = start
        while index < end {
            if c.at(index, 58) { return index }
            index += c.at(index, 36) && index + 1 < end ? 2 : 1
            try c.poll()
        }
        return nil
    }

    private static func substitutions(from start: Int, through end: Int, cursor c: inout EditorLexicalCursor) throws {
        var index = start
        while index < end {
            try c.poll()
            guard c.at(index, 36) else { index += 1; continue }
            let marker = index
            index += 1
            if index == end { try c.emit(marker, .punctuation, end: index); break }
            if [UInt16(32), 36, 58].contains(c.units[index]) {
                index += 1
                try c.emit(marker, .punctuation, end: index)
                continue
            }
            let braced = c.at(index, 123)
            if braced { index += 1 }
            let name = index
            while index < end, acceptsName(c.units[index], dots: braced) { index += 1; try c.poll() }
            guard index > name, !braced || index < end && c.at(index, 125) else { continue }
            if braced { index += 1 }
            try c.emit(marker, .property, end: index)
        }
    }
}
