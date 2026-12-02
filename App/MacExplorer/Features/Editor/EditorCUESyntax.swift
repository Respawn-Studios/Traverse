import Foundation

/// Source presentation for CUE. Keeps imports, constraints and attributes
/// inert and collects only directly named fields in the current buffer.
enum EditorCUESyntax {
    private static let keywords: Set<String> = ["package", "import", "let", "for", "if", "in"]
    private static let literals: Set<String> = ["true", "false", "null"]
    private static let types: Set<String> = ["_", "bool", "bytes", "string", "number", "int", "float",
        "int8", "int16", "int32", "int64", "int128", "uint", "uint8", "uint16", "uint32", "uint64", "uint128",
        "float32", "float64"]

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancel in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancel), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                let outline = EditorDocumentOutline(availability: scanner.limited || !scanner.scopes.isEmpty ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.folds.sorted { $0.entry.offset < $1.entry.offset })
                return (syntax, outline)
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch let stop as TextSyntaxResult.Fallback {
                return (.plain(stop), .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Scope {
        let closer: UInt16
        let opening: Int
        let entry: EditorDocumentOutline.Entry?
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var folds: [EditorDocumentOutline.Scope] = []
        var scopes: [Scope] = []
        var limited = false
        private var atFieldStart = true
        private var pending: (opening: Int, entry: EditorDocumentOutline.Entry)?

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                switch unit {
                case 9, 32: try cursor.advance(); continue
                case 10, 13:
                    atFieldStart = true
                    try cursor.advance()
                    continue
                case 44:
                    atFieldStart = true
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    continue
                case 47 where cursor.at(start + 1, 47):
                    try cursor.consumeLineComment()
                    try cursor.emit(start, .comment)
                    continue
                default: break
                }
                if let quote = try EditorHashDelimitedString.opening(&cursor, dialect: .cue) {
                    let quoted = try EditorHashDelimitedString.consume(quote, in: &cursor, dialect: .cue)
                    let plainLabel = quoted && quote.mark == 34 && quote.hashes == 0 && quote.width == 1
                    let title = (start + 1)..<max(start + 1, cursor.index - 1)
                    if !quoted { limited = true }
                    if plainLabel && canRecord && cursor.units[title].allSatisfy({ $0 != 92 }),
                       try recordField(title, kind: .property) {
                        try cursor.emit(start, .property)
                    } else { try cursor.emit(start, .string) }
                } else if try readIdentifier() {
                    // The identifier reader emitted its own token when it has a style.
                } else if EditorLexicalCursor.digit(unit) {
                    try readNumber()
                    try cursor.emit(start, .number)
                } else if unit == 123 || unit == 91 || unit == 40 {
                    guard scopes.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                    let closing: UInt16 = unit == 123 ? 125 : unit == 91 ? 93 : 41
                    scopes.append(.init(closer: closing, opening: start, entry: pending?.opening == start ? pending?.entry : nil))
                    pending = nil
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    atFieldStart = unit == 123
                    continue
                } else {
                    try cursor.advance()
                    if unit == 125 || unit == 93 || unit == 41 { finishScope(at: start, closing: unit) }
                    if [125, 93, 41, 58, 63, 33, 61, 124, 38, 60, 62, 46, 43, 45, 42, 47].contains(unit) {
                        try cursor.emit(start, .punctuation)
                    }
                }
                atFieldStart = false
            }
        }

        private var canRecord: Bool { atFieldStart && (scopes.last?.closer ?? 125) == 125 }

        private mutating func readIdentifier() throws -> Bool {
            let start = cursor.index
            if cursor.at(start, 95), cursor.at(start + 1, 124), cursor.at(start + 2, 95) {
                try cursor.advance(3)
                try cursor.emit(start, .literal)
                return true
            }
            let attribute = cursor.at(start, 64)
            let definition = cursor.at(start, 35) || cursor.at(start, 95) && cursor.at(start + 1, 35)
            let head = definition && cursor.at(start, 95) ? start + 2 : attribute || definition ? start + 1 : start
            let wordEnd = try identifierEnd(at: head)
            guard wordEnd > head else { return false }
            try cursor.advance(wordEnd - start)
            let word = wordEnd - start <= 12 ? String(decoding: cursor.units[start..<wordEnd], as: UTF16.self) : ""
            if attribute { try cursor.emit(start, .type); return true }
            let reserved = EditorCUESyntax.literals.contains(word) || ["let", "for", "if", "in"].contains(word)
            if canRecord, !reserved, try recordField(start..<wordEnd, kind: definition ? .type : .property) {
                try cursor.emit(start, definition ? .type : .property)
            } else if EditorCUESyntax.keywords.contains(word) {
                try cursor.emit(start, .keyword)
                if word == "let" && canRecord { try recordLet() }
            } else if definition || EditorCUESyntax.types.contains(word) { try cursor.emit(start, .type) }
            else if EditorCUESyntax.literals.contains(word) { try cursor.emit(start, .literal) }
            return true
        }

        private mutating func identifierEnd(at start: Int) throws -> Int {
            let first = letterLength(at: start)
            guard first > 0 else { return start }
            var end = start + first
            while end < cursor.units.count {
                let width = EditorLexicalCursor.digit(cursor.units[end]) ? 1 : letterLength(at: end)
                guard width > 0 else { break }
                end += width
                try cursor.poll(width)
            }
            return end
        }

        private func letterLength(at offset: Int) -> Int {
            guard offset < cursor.units.count else { return 0 }
            let unit = cursor.units[offset]
            if unit < 128 { return unit == 36 || EditorLexicalCursor.asciiIdentifierStart(unit) ? 1 : 0 }
            let value: UInt32, width: Int
            if (0xd800...0xdbff).contains(unit), offset + 1 < cursor.units.count,
               (0xdc00...0xdfff).contains(cursor.units[offset + 1]) {
                value = 0x1_0000 + (UInt32(unit) - 0xd800) * 0x400 + UInt32(cursor.units[offset + 1]) - 0xdc00
                width = 2
            } else { value = UInt32(unit); width = 1 }
            guard let category = Unicode.Scalar(value)?.properties.generalCategory else { return 0 }
            switch category {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return width
            default: return 0
            }
        }

        private mutating func recordField(_ label: Range<Int>, kind: EditorDocumentOutline.Entry.Kind) throws -> Bool {
            var mark = try cursor.horizontalEnd(cursor.index)
            if cursor.at(mark, 63) || cursor.at(mark, 33) { mark = try cursor.horizontalEnd(mark + 1) }
            guard cursor.at(mark, 58) else { return false }
            try record(label, kind: kind, after: mark)
            return true
        }

        private mutating func recordLet() throws {
            let start = try cursor.horizontalEnd(cursor.index)
            let end = try identifierEnd(at: start)
            guard end > start else { return }
            let equals = try cursor.horizontalEnd(end)
            guard cursor.at(equals, 61), !cursor.at(equals + 1, 61) else { return }
            try record(start..<end, kind: .property, after: equals)
        }

        private mutating func record(_ label: Range<Int>, kind: EditorDocumentOutline.Entry.Kind, after separator: Int) throws {
            guard !label.isEmpty, label.count <= EditorDocumentOutline.maximumTitleUnits,
                  entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            guard let line = lines.location(at: label.lowerBound) else { return }
            let name = String(decoding: cursor.units[label], as: UTF16.self)
            let entry = EditorDocumentOutline.Entry(title: name, line: line.line, offset: label.lowerBound,
                depth: scopes.count, kind: kind)
            entries.append(entry)
            let opening = try cursor.horizontalEnd(separator + 1)
            if cursor.at(opening, 123) || cursor.at(opening, 91) { pending = (opening, entry) }
        }

        private mutating func finishScope(at offset: Int, closing: UInt16) {
            guard let scope = scopes.last, scope.closer == closing else { limited = true; return }
            scopes.removeLast()
            if let entry = scope.entry, let ends = lines.location(at: offset), ends.line > entry.line {
                folds.append(.init(entry: entry, end: cursor.index, openingOffset: scope.opening))
            }
        }

        private mutating func readNumber() throws {
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                let previous = cursor.units[cursor.index - 1]
                let exponentSign = (unit == 43 || unit == 45) && (previous == 69 || previous == 101)
                    && cursor.index + 1 < cursor.units.count && EditorLexicalCursor.digit(cursor.units[cursor.index + 1])
                guard EditorLexicalCursor.asciiIdentifierContinuation(unit)
                    || unit == 46 && !cursor.at(cursor.index + 1, 46) || exponentSign else { break }
                try cursor.advance()
            }
        }
    }
}
