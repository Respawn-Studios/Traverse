import Foundation

/// Lexical presentation of the current draft. Only literal proc and
/// namespace eval commands contribute declarations.
enum EditorTclSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let commands: Set<String> = [
        "after", "append", "apply", "array", "break", "catch", "concat", "continue", "dict", "error", "eval",
        "expr", "for", "foreach", "format", "global", "if", "incr", "lappend", "lassign", "lindex", "list",
        "llength", "lmap", "namespace", "package", "proc", "puts", "return", "set", "source", "string",
        "switch", "try", "unset", "uplevel", "upvar", "variable", "while",
    ]
    private static let maximumScriptDepth = 12

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var scanner = Scanner(cursor: .init(units, cancelled: check), lines: lines, stylesWords: stylesWords)
            do {
                try scanner.script(end: units.count, closesBracket: false, nesting: 0, declarationDepth: 0, visible: true)
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, .init(availability: scanner.isLimited ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.scopes.sorted { $0.entry.offset < $1.entry.offset }))
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch let fallback as TextSyntaxResult.Fallback { return (.plain(fallback), limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private struct Word {
        enum Form { case bare, braced, quoted }
        let form: Form
        let range: Range<Int>
        let complete: Bool
        let dynamic: Bool
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex?
        let stylesWords: Bool
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var isLimited = false

        private func delimiter(_ unit: UInt16, closesBracket: Bool) -> Bool {
            unit == 59 || unit == 10 || unit == 13 || closesBracket && unit == 93
        }

        private func continuation(at start: Int, end: Int) -> Bool {
            return start + 1 < end && cursor.at(start, 92)
                && (cursor.at(start + 1, 10) || cursor.at(start + 1, 13))
        }

        private mutating func skipContinuation(end: Int) throws {
            try cursor.advance(2)
            if cursor.index < end, cursor.at(cursor.index - 1, 13), cursor.at(cursor.index, 10) { try cursor.advance() }
            while cursor.index < end, EditorLexicalCursor.horizontal(cursor.units[cursor.index]) { try cursor.advance() }
        }

        private mutating func skipWordSpace(end: Int) throws {
            while cursor.index < end {
                let unit = cursor.units[cursor.index]
                if EditorLexicalCursor.horizontal(unit) || unit == 11 || unit == 12 { try cursor.advance() }
                else if continuation(at: cursor.index, end: end) { try skipContinuation(end: end) }
                else { break }
            }
        }

        mutating func script(end: Int, closesBracket: Bool, nesting: Int, declarationDepth: Int?, visible: Bool) throws {
            guard nesting <= maximumScriptDepth else { throw TextSyntaxResult.Fallback.stringNesting }
            while cursor.index < end {
                try skipWordSpace(end: end)
                guard cursor.index < end else { break }
                let start = cursor.index, unit = cursor.units[start]
                if closesBracket, unit == 93 {
                    try cursor.advance()
                    if visible { try cursor.emit(start, .punctuation) }
                    return
                }
                if delimiter(unit, closesBracket: closesBracket) {
                    try cursor.advance()
                } else if unit == 35 {
                    while cursor.index < end, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                        if continuation(at: cursor.index, end: end) { try skipContinuation(end: end) }
                        else if cursor.at(cursor.index, 92), cursor.index + 1 < end { try cursor.advance(2) }
                        else { try cursor.advance() }
                    }
                    if visible { try cursor.emit(start, .comment) }
                } else {
                    try command(end: end, closesBracket: closesBracket, nesting: nesting,
                                declarationDepth: declarationDepth, visible: visible)
                }
            }
            if closesBracket { isLimited = true }
        }

        private mutating func command(end: Int, closesBracket: Bool, nesting: Int,
                                      declarationDepth: Int?, visible: Bool) throws {
            var head: String?, second: Word?, third: Word?
            var wordIndex = 0
            var validBoundary = true
            while cursor.index < end, !delimiter(cursor.units[cursor.index], closesBracket: closesBracket) {
                let word = try readWord(end: end, closesBracket: closesBracket, nesting: nesting, visible: visible)
                let lexicalEnd = cursor.index
                try skipWordSpace(end: end)
                let atEnd = cursor.index == end || delimiter(cursor.units[cursor.index], closesBracket: closesBracket)
                if !word.complete || lexicalEnd == cursor.index && !atEnd && word.form != .bare {
                    isLimited = true
                    validBoundary = false
                }
                switch wordIndex {
                case 0:
                    if let name = literalName(word) { head = name.hasPrefix("::") ? String(name.dropFirst(2)) : name }
                    if visible, stylesWords, let head, commands.contains(head) {
                        try cursor.emit(word.range.lowerBound, .keyword, end: word.range.upperBound)
                    } else if visible { try highlightLiteral(word) }
                case 1:
                    second = word
                    if visible, stylesWords, head == "namespace", literalName(word) == "eval" {
                        try cursor.emit(word.range.lowerBound, .keyword, end: word.range.upperBound)
                    } else { try highlightName(word, isName: head == "proc", kind: .function, visible: visible) }
                case 2:
                    third = word
                    try highlightName(word, isName: head == "namespace" && second.flatMap(literalName) == "eval",
                                      kind: .type, visible: visible)
                case 3 where atEnd && validBoundary && word.form == .braced && !word.dynamic:
                    let isNamespace = head == "namespace" && second.flatMap(literalName) == "eval"
                    if (head == "proc" || isNamespace), let name = isNamespace ? third : second,
                       let title = literalName(name) {
                        let resume = cursor.index
                        try scriptBody(word, name: name, title: title, isNamespace: isNamespace, nesting: nesting,
                                       declarationDepth: declarationDepth, visible: visible)
                        cursor.index = resume
                    } else if visible { try highlightLiteral(word) }
                default:
                    if visible { try highlightLiteral(word) }
                }
                wordIndex += 1
            }
        }

        private mutating func scriptBody(_ word: Word, name: Word, title: String, isNamespace: Bool, nesting: Int,
                                         declarationDepth: Int?, visible: Bool) throws {
            let opening = word.range.lowerBound, closing = word.range.upperBound - 1
            let entry: EditorDocumentOutline.Entry?
            if let declarationDepth, let place = lines?.location(at: name.range.lowerBound) {
                if entries.count < EditorDocumentOutline.maximumEntries {
                    let value = EditorDocumentOutline.Entry(title: title, line: place.line, offset: name.range.lowerBound,
                        depth: declarationDepth, kind: isNamespace ? .type : .function, bodyOpening: opening)
                    entries.append(value)
                    entry = value
                } else {
                    isLimited = true
                    entry = nil
                }
            } else { entry = nil }
            if visible { try cursor.emit(opening, .punctuation, end: opening + 1) }
            cursor.index = opening + 1
            try script(end: closing, closesBracket: false, nesting: nesting + 1,
                       declarationDepth: isNamespace ? declarationDepth.map { $0 + 1 } : nil, visible: visible)
            if visible { try cursor.emit(closing, .punctuation, end: closing + 1) }
            if let entry {
                scopes.append(.init(entry: entry, end: closing + 1, contentStartsAfterLine: lines?.location(at: opening)?.line,
                                    openingOffset: opening))
            }
        }

        private mutating func readWord(end: Int, closesBracket: Bool, nesting: Int, visible: Bool) throws -> Word {
            let start = cursor.index
            let expansion = cursor.at(start, 123) && start + 3 < end && cursor.at(start + 1, 42) && cursor.at(start + 2, 125)
                && !wordEnd(at: start + 3, end: end, closesBracket: closesBracket)
            if expansion { try cursor.advance(3) }
            if cursor.at(cursor.index, 123) {
                var depth = 1
                try cursor.advance()
                while cursor.index < end, depth > 0 {
                    let unit = cursor.units[cursor.index]
                    if unit == 123 { depth += 1 }
                    if unit == 125 { depth -= 1 }
                    try cursor.advance(unit == 92 && cursor.index + 1 < end ? 2 : 1)
                }
                return .init(form: .braced, range: start..<cursor.index, complete: depth == 0, dynamic: expansion)
            }
            let quoted = cursor.at(cursor.index, 34)
            var dynamic = expansion
            if quoted { try cursor.advance() }
            while cursor.index < end {
                let index = cursor.index, unit = cursor.units[index]
                if quoted, unit == 34 {
                    try cursor.advance()
                    return .init(form: .quoted, range: start..<cursor.index, complete: true, dynamic: dynamic)
                }
                if !quoted && wordEnd(at: index, end: end, closesBracket: closesBracket) { break }
                switch unit {
                case 92:
                    dynamic = true
                    try cursor.advance(index + 1 < end ? 2 : 1)
                case 91:
                    dynamic = true
                    try bracket(end: end, nesting: nesting, visible: visible && !quoted)
                case 36:
                    dynamic = true
                    try variable(end: end, nesting: nesting)
                    if visible, !quoted, stylesWords, cursor.index > index + 1 { try cursor.emit(index, .property) }
                default:
                    try cursor.advance()
                }
            }
            return .init(form: quoted ? .quoted : .bare, range: start..<cursor.index, complete: !quoted, dynamic: dynamic)
        }

        private func wordEnd(at index: Int, end: Int, closesBracket: Bool) -> Bool {
            let unit = cursor.units[index]
            return delimiter(unit, closesBracket: closesBracket) || unit == 11 || unit == 12
                || EditorLexicalCursor.horizontal(unit) || continuation(at: index, end: end)
        }

        private mutating func bracket(end: Int, nesting: Int, visible: Bool) throws {
            let start = cursor.index
            try cursor.advance()
            if visible { try cursor.emit(start, .punctuation) }
            try script(end: end, closesBracket: true, nesting: nesting + 1, declarationDepth: nil, visible: visible)
        }

        private mutating func variable(end: Int, nesting: Int) throws {
            guard nesting <= maximumScriptDepth else { throw TextSyntaxResult.Fallback.stringNesting }
            try cursor.advance()
            let start = cursor.index
            if cursor.index < end, cursor.at(cursor.index, 123) {
                try cursor.advance()
                while cursor.index < end, !cursor.at(cursor.index, 125) { try cursor.advance() }
                if cursor.index < end { try cursor.advance() } else { isLimited = true }
                return
            }
            while cursor.index < end {
                let unit = cursor.units[cursor.index]
                if EditorLexicalCursor.asciiIdentifierContinuation(unit) { try cursor.advance() }
                else if unit == 58, cursor.index + 1 < end, cursor.at(cursor.index + 1, 58) { try cursor.advance(2) }
                else { break }
            }
            guard cursor.index > start, cursor.index < end, cursor.at(cursor.index, 40) else { return }
            try cursor.advance()
            while cursor.index < end, !cursor.at(cursor.index, 41) {
                switch cursor.units[cursor.index] {
                case 92: try cursor.advance(cursor.index + 1 < end ? 2 : 1)
                case 91: try bracket(end: end, nesting: nesting, visible: false)
                case 36: try variable(end: end, nesting: nesting + 1)
                default: try cursor.advance()
                }
            }
            if cursor.index < end { try cursor.advance() } else { isLimited = true }
        }

        private func literalName(_ word: Word) -> String? {
            guard word.complete, !word.dynamic else { return nil }
            let inset = word.form == .bare ? 0 : 1
            let start = word.range.lowerBound + inset, end = word.range.upperBound - inset
            guard (1...EditorDocumentOutline.maximumTitleUnits).contains(end - start) else { return nil }
            let text = String(decoding: cursor.units[start..<end], as: UTF16.self)
            return text.unicodeScalars.allSatisfy { $0.properties.isXIDContinue || $0 == ":" || $0 == "-" || $0 == "." }
                ? text : nil
        }

        private mutating func highlightLiteral(_ word: Word) throws {
            if word.form == .quoted || word.form == .braced {
                try cursor.emit(word.range.lowerBound, .string, end: word.range.upperBound)
            } else if stylesWords, !word.dynamic,
                      try cursor.decimal(word.range.lowerBound, word.range.upperBound) {
                try cursor.emit(word.range.lowerBound, .number, end: word.range.upperBound)
            }
        }

        private mutating func highlightName(_ word: Word, isName: Bool, kind: TextSyntaxToken.Kind, visible: Bool) throws {
            guard visible else { return }
            if stylesWords, isName, literalName(word) != nil {
                try cursor.emit(word.range.lowerBound, kind, end: word.range.upperBound)
            } else { try highlightLiteral(word) }
        }
    }
}
