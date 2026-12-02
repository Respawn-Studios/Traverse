import Foundation

/// A presentation pass for ordinary LaTeX source. Macro expansion and
/// package-defined category codes stay with the typesetter.
enum EditorLaTeXSyntax {
    private static let literalEnvironments: Set<String> = ["verbatim", "verbatim*", "comment"]
    private static let headingRank = ["\\part": 0, "\\chapter": 1, "\\section": 2, "\\subsection": 3,
        "\\subsubsection": 4, "\\paragraph": 5, "\\subparagraph": 6]
    private static let begin = Array("begin".utf16)
    private static let verb = Array("verb".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index
                let unit = units[start]
                try cursor.advance()
                switch unit {
                case 37: // %
                    while cursor.index < units.count && !isNewline(units[cursor.index]) { try cursor.advance() }
                    try cursor.emit(start, .comment)
                case 92: // \
                    guard cursor.index < units.count, !isNewline(units[cursor.index]) else { continue }
                    if !isCommandLetter(units[cursor.index]) {
                        try cursor.advance(scalarLength(at: cursor.index, in: units))
                        try cursor.emit(start, .string)
                        continue
                    }
                    while cursor.index < units.count && isCommandLetter(units[cursor.index]) { try cursor.advance() }
                    let name = units[(start + 1)..<cursor.index]
                    if name.elementsEqual(verb) {
                        try readInlineLiteral(&cursor)
                        try cursor.emit(start, .string)
                        continue
                    }
                    if stylesWords { try cursor.emit(start, .keyword) }
                    if name.elementsEqual(begin), let environment = environmentName(after: cursor.index, in: units),
                       literalEnvironments.contains(environment.name) {
                        let opening = cursor.index
                        try cursor.advance(environment.end - opening)
                        if stylesWords { try cursor.emit(opening, .type) }
                        let literal = cursor.index
                        let closing = Array("\\end{\(environment.name)}".utf16)
                        while cursor.index < units.count && !matches(closing, at: cursor.index, in: units) { try cursor.advance() }
                        try cursor.emit(literal, environment.name == "comment" ? .comment : .string)
                    }
                case 35, 36, 38, 40, 41, 91, 93, 94, 95, 123, 125:
                    if stylesWords { try cursor.emit(start, .punctuation) }
                default: break
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.tokenBudget) }
    }

    private static func readInlineLiteral(_ cursor: inout EditorLexicalCursor) throws {
        if cursor.at(cursor.index, 42) { try cursor.advance() }
        let units = cursor.units
        guard cursor.index < units.count, !isNewline(units[cursor.index]) else { return }
        let delimiterWidth = scalarLength(at: cursor.index, in: units)
        let delimiter = Array(units[cursor.index..<(cursor.index + delimiterWidth)])
        try cursor.advance(delimiterWidth)
        while cursor.index < units.count && !isNewline(units[cursor.index]) {
            if matches(delimiter, at: cursor.index, in: units) {
                try cursor.advance(delimiterWidth)
                return
            }
            try cursor.advance()
        }
    }

    private static func scalarLength(at offset: Int, in units: [UInt16]) -> Int {
        if (0xD800...0xDBFF).contains(units[offset]), offset + 1 < units.count,
           (0xDC00...0xDFFF).contains(units[offset + 1]) { return 2 }
        return 1
    }

    private static func isNewline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }
    private static func isCommandLetter(_ unit: UInt16) -> Bool {
        (65...90).contains(unit) || (97...122).contains(unit) || unit == 64
    }

    private static func matches(_ pattern: [UInt16], at offset: Int, in units: [UInt16]) -> Bool {
        pattern.count <= units.count - offset && units[offset..<(offset + pattern.count)].elementsEqual(pattern)
    }

    private static func environmentName(after offset: Int, in units: [UInt16]) -> (name: String, end: Int)? {
        let limit = min(units.count, offset + 96)
        var start = offset
        while start < limit && EditorLexicalCursor.white(units[start]) { start += 1 }
        guard start < limit, units[start] == 123 else { return nil }
        var end = start + 1
        while end < limit, isCommandLetter(units[end]) || EditorLexicalCursor.digit(units[end])
                || units[end] == 42 || units[end] == 45 { end += 1 }
        guard end > start + 1, end < limit, units[end] == 125 else { return nil }
        return (String(decoding: units[(start + 1)..<end], as: UTF16.self), end + 1)
    }

    static func openingEnvironment(in input: NSString, from contentStart: Int, to caret: Int) -> String? {
        guard caret <= EditorIndentation.lexicalInputLimit, caret - contentStart >= 8 else { return nil }
        let prefix = input.substring(to: caret)
        let units = Array(prefix.utf16)
        let introducer = Array("\\begin".utf16)
        guard matches(introducer, at: contentStart, in: units),
              let environment = environmentName(after: contentStart + introducer.count, in: units),
              !literalEnvironments.contains(environment.name),
              units[environment.end...].allSatisfy(EditorLexicalCursor.horizontal),
              case .tokens(let tokens) = color(units, stylesWords: true, cancelled: { Task.isCancelled }),
              tokens.contains(where: { $0.kind == .keyword && $0.range == .init(location: contentStart, length: introducer.count) })
        else { return nil }
        return environment.name
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        typealias Entry = EditorDocumentOutline.Entry
        typealias Scope = EditorDocumentOutline.Scope
        var entries: [Entry] = [], scopes: [Scope] = []
        var open: [(rank: Int, entry: Entry, titleEnd: Int)] = []
        var braceDepth = 0
        var limited = false
        for token in tokens {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let offset = token.range.location
            if token.kind == .punctuation {
                switch source.character(at: offset) {
                case 123: braceDepth += 1
                case 125: braceDepth = max(0, braceDepth - 1)
                default: break
                }
            }
            guard token.kind == .keyword, braceDepth == 0, token.range.length <= 16,
                  let rank = headingRank[source.substring(with: token.range)],
                  let line = lines.location(at: offset)?.line,
                  let title = headingTitle(after: NSMaxRange(token.range), in: source) else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; break }
            while let last = open.last, last.rank >= rank {
                open.removeLast()
                scopes.append(.init(entry: last.entry, end: offset, contentStartsAfterLine: last.titleEnd))
            }
            let entry = Entry(title: title.text, line: line, offset: offset, depth: open.count, kind: .heading)
            entries.append(entry)
            open.append((rank, entry, lines.location(at: title.end)?.line ?? line))
        }
        scopes += open.map { .init(entry: $0.entry, end: source.length, contentStartsAfterLine: $0.titleEnd) }
        return .init(availability: limited ? .limited : .ready, entries: entries,
            scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
    }

    private static func headingTitle(after offset: Int, in source: NSString) -> (text: String, end: Int)? {
        let limit = min(source.length, offset + 1024)
        func contentStart(after start: Int) -> Int {
            var position = start
            while position < limit && EditorLexicalCursor.white(source.character(at: position)) { position += 1 }
            return position
        }
        var start = contentStart(after: offset)
        if start < limit, source.character(at: start) == 42 { start = contentStart(after: start + 1) }
        if start < limit, source.character(at: start) == 91 {
            guard let short = group(at: start, closing: 93, in: source, limit: limit) else { return nil }
            start = contentStart(after: short.end)
        }
        guard start < limit, source.character(at: start) == 123,
              let title = group(at: start, closing: 125, in: source, limit: limit) else { return nil }
        let normalized = title.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let abbreviated = String(normalized.prefix(EditorDocumentOutline.maximumTitleUnits))
        return abbreviated.isEmpty ? nil : (abbreviated, title.end)
    }

    private static func group(at start: Int, closing: UInt16, in source: NSString, limit: Int) -> (text: String, end: Int)? {
        var index = start + 1, copiedFrom = index, depth = 0
        var text = ""
        while index < limit {
            let unit = source.character(at: index)
            if unit == closing && depth == 0 {
                text += source.substring(with: .init(location: copiedFrom, length: index - copiedFrom))
                return (text, index + 1)
            }
            switch unit {
            case 92:
                index += 2
                continue
            case 37:
                text += source.substring(with: .init(location: copiedFrom, length: index - copiedFrom))
                while index < limit, !isNewline(source.character(at: index)) { index += 1 }
                while index < limit, EditorLexicalCursor.white(source.character(at: index)) { index += 1 }
                copiedFrom = index
                continue
            case 123: depth += 1
            case 125:
                guard depth > 0 else { return nil }
                depth -= 1
            default: break
            }
            index += 1
        }
        return nil
    }
}
