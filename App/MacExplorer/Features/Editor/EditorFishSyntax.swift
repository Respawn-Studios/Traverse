import Foundation

/// Source presentation for fish. Command substitutions stay opaque to the
/// outer block stack, including when they appear inside a double quote.
enum EditorFishSyntax {
    private static let blocks: Set<String> = ["begin", "for", "function", "if", "switch", "while"]
    private static let keywords = blocks.union(["and", "break", "case", "continue", "else", "end", "not", "or", "return"])

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancel in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancel), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.limited || !scanner.open.isEmpty ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.scopes.sorted { $0.entry.offset < $1.entry.offset }))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch let stop as TextSyntaxResult.Fallback {
                return (.plain(stop), .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Block {
        let declaration: EditorDocumentOutline.Entry?
        let opening: Int
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var open: [Block] = []
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var limited = false
        private var firstWord = true
        private var atBoundary = true

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                switch unit {
                case 10, 13, 38, 59, 124:
                    firstWord = true
                    atBoundary = true
                    try cursor.advance()
                    if unit != 10 && unit != 13 { try cursor.emit(start, .punctuation) }
                    continue
                case 60, 62:
                    try cursor.advance()
                    if cursor.at(cursor.index, 38), !cursor.at(cursor.index + 1, 124) { try cursor.advance() }
                    try cursor.emit(start, .punctuation)
                    firstWord = false
                    atBoundary = true
                    continue
                case 9, 32:
                    atBoundary = true
                    try cursor.advance()
                    continue
                case 35 where atBoundary:
                    try comment()
                    try cursor.emit(start, .comment)
                    continue
                case 92:
                    let continuation = cursor.at(start + 1, 10) || cursor.at(start + 1, 13)
                    try escaped()
                    try cursor.emit(start, .punctuation)
                    if continuation { continue }
                case 34, 39:
                    if try !quoted(unit, depth: 0) { limited = true }
                    try cursor.emit(start, .string)
                case _ where unit == 40 || unit == 36 && cursor.at(start + 1, 40):
                    if unit == 36 { try cursor.advance() }
                    if try !substitution(depth: 0) { limited = true }
                    try cursor.emit(start, .string)
                case 36:
                    try cursor.advance()
                    while cursor.index < cursor.units.count,
                          EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) { try cursor.advance() }
                    try cursor.emit(start, cursor.index > start + 1 ? .property : .punctuation)
                case _ where firstWord && atBoundary && EditorLexicalCursor.asciiIdentifierStart(unit):
                    try cursor.advance()
                    while cursor.index < cursor.units.count,
                          EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) { try cursor.advance() }
                    if cursor.index - start <= 8, boundary(at: cursor.index) {
                        let word = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
                        if EditorFishSyntax.keywords.contains(word) {
                            try cursor.emit(start, .keyword)
                            try record(word, at: start)
                            if word == "and" || word == "or" || word == "not" {
                                atBoundary = false
                                continue
                            }
                        }
                    }
                default: try cursor.advance()
                }
                firstWord = false
                atBoundary = false
            }
        }

        private func boundary(at index: Int) -> Bool {
            index == cursor.units.count || [9, 10, 13, 32, 38, 59, 60, 62, 124].contains(cursor.units[index])
        }

        private mutating func record(_ word: String, at offset: Int) throws {
            if EditorFishSyntax.blocks.contains(word) {
                guard open.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                let entry = word == "function" ? try functionEntry() : nil
                if let entry { entries.append(entry) }
                open.append(.init(declaration: entry, opening: offset))
            } else if word == "end" {
                guard let block = open.popLast() else { limited = true; return }
                if let entry = block.declaration, let closing = lines.location(at: offset), closing.line > entry.line {
                    scopes.append(.init(entry: entry, end: cursor.index, openingOffset: block.opening))
                }
            }
        }

        private mutating func functionEntry() throws -> EditorDocumentOutline.Entry? {
            let start = try cursor.horizontalEnd(cursor.index)
            guard start > cursor.index, start < cursor.units.count,
                  EditorLexicalCursor.asciiIdentifierStart(cursor.units[start]) else { return nil }
            var end = start + 1
            while end < cursor.units.count {
                let unit = cursor.units[end]
                guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 else { break }
                end += 1
                try cursor.poll()
            }
            guard end - start <= EditorDocumentOutline.maximumTitleUnits, boundary(at: end),
                  let location = lines.location(at: start) else { return nil }
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return nil }
            return .init(title: String(decoding: cursor.units[start..<end], as: UTF16.self),
                line: location.line, offset: start, depth: open.count, kind: .function)
        }

        private mutating func comment() throws {
            while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                try cursor.advance()
            }
        }

        private mutating func escaped() throws {
            let start = cursor.index
            let count = cursor.at(start + 1, 13) && cursor.at(start + 2, 10) ? 3 : 2
            try cursor.advance(min(count, cursor.units.count - start))
        }

        private mutating func quoted(_ quote: UInt16, depth: Int) throws -> Bool {
            guard depth < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let index = cursor.index
                if cursor.at(index, quote) { try cursor.advance(); return true }
                if cursor.at(index, 92), cursor.at(index + 1, quote) || cursor.at(index + 1, 92)
                    || quote == 34 && cursor.at(index + 1, 36) {
                    try escaped()
                } else if quote == 34, cursor.at(index, 36), cursor.at(index + 1, 40) {
                    try cursor.advance()
                    guard try substitution(depth: depth + 1) else { return false }
                } else { try cursor.advance() }
            }
            return false
        }

        private mutating func substitution(depth: Int) throws -> Bool {
            guard depth < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
            try cursor.advance()
            var boundary = true
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                switch unit {
                case 41: try cursor.advance(); return true
                case 40: guard try substitution(depth: depth + 1) else { return false }
                case 34, 39: guard try quoted(unit, depth: depth + 1) else { return false }
                case 92: try escaped()
                case 35 where boundary: try comment(); continue
                default: try cursor.advance()
                }
                boundary = EditorLexicalCursor.white(unit) || unit == 59 || unit == 124 || unit == 38
            }
            return false
        }
    }
}
