import Foundation

/// Reading and navigation for Typst source in the current buffer.
enum EditorTypstSyntax {
    private static let statements: Set<String> = ["context", "include", "import", "let", "set", "show"]
    private static let keywords = statements.union([
        "as", "break", "continue", "else", "for", "if", "in", "not", "and", "or", "return", "while",
    ])
    private static let literals: Set<String> = ["auto", "false", "none", "true"]

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scan = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: lines)
            do {
                try scan.read()
                let syntax = scan.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                let scopes = EditorOutlineScopes.sectionScopes(scan.entries, end: scan.limited ? nil : lines.length)
                return (syntax, .init(availability: scan.limited ? .limited : .ready, entries: scan.entries, scopes: scopes))
            } catch let failure as EditorLexicalStop {
                return (failure.result, .init(availability: .limited, entries: []))
            } catch let failure as TextSyntaxResult.Fallback {
                return (.plain(failure), .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private enum Mode { case markup, code, math }
    private enum Inline { case expression, statement }
    private struct Frame {
        let base: Mode
        var closer: UInt16? = nil
        var inline: Inline? = nil
        var mode: Mode { inline == nil ? base : .code }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var limited = false
        private var frames: [Frame] = [.init(base: .markup)]
        private var leading = true

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start], top = frames.count - 1
                let mode = frames[top].mode
                if EditorLexicalCursor.white(unit) {
                    if unit == 10 || unit == 13 { leading = true; frames[top].inline = nil }
                    else if frames[top].inline == .expression { frames[top].inline = nil }
                    try cursor.advance()
                    continue
                }
                defer { leading = false }
                if frames[top].closer == unit {
                    frames.removeLast()
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    continue
                }
                switch unit {
                case 61 where leading && mode == .markup && frames.count == 1:
                    try heading(at: start)
                case 92:
                    try cursor.advance(min(2, cursor.units.count - start))
                    try cursor.emit(start, .punctuation)
                case 47 where cursor.at(start + 1, 47) || cursor.at(start + 1, 42):
                    try comment()
                    try cursor.emit(start, .comment)
                case 96:
                    try raw()
                    try cursor.emit(start, .string)
                case 34 where mode != .markup:
                    try quoted()
                    try cursor.emit(start, .string)
                case 36:
                    try open(.math, closing: 36)
                case 35 where mode != .code:
                    try sigil(at: top)
                case _ where mode == .code && [40, 91, 123].contains(unit):
                    let child: Mode = unit == 91 ? .markup : .code
                    try open(child, closing: unit == 40 ? 41 : unit == 91 ? 93 : 125)
                case 59 where mode == .code:
                    if frames[top].base != .code { frames[top].inline = nil }
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                case _ where mode != .code && [60, 64].contains(unit):
                    try reference(unit)
                case 104 where mode == .markup:
                    try linkOrText()
                case _ where mode == .code && Self.nameStart(unit):
                    _ = try word(at: start)
                case _ where mode == .code && EditorLexicalCursor.digit(unit):
                    try cursor.advance()
                    while cursor.index < cursor.units.count, EditorLexicalCursor.digit(cursor.units[cursor.index]) {
                        try cursor.advance()
                    }
                    try cursor.emit(start, .number)
                default: try cursor.advance()
                }
            }
            limited = limited || frames.count > 1
        }

        private mutating func open(_ mode: Mode, closing: UInt16) throws {
            guard frames.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
            let start = cursor.index
            frames.append(.init(base: mode, closer: closing))
            try cursor.advance()
            try cursor.emit(start, .punctuation)
        }

        private mutating func add(_ entry: EditorDocumentOutline.Entry) {
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            entries.append(entry)
        }

        private mutating func heading(at start: Int) throws {
            while cursor.at(cursor.index, 61) { try cursor.advance() }
            let count = cursor.index - start
            guard cursor.index < cursor.units.count, EditorLexicalCursor.horizontal(cursor.units[cursor.index]),
                  let location = lines.location(at: start), let line = lines.contentRange(at: location.line - 1)
            else { return }
            let first = try cursor.horizontalEnd(cursor.index), limit = NSMaxRange(line)
            guard first < limit else { return }
            try cursor.emit(start, .keyword)
            let title = String(decoding: cursor.units[first..<min(limit, first + EditorDocumentOutline.maximumTitleUnits)], as: UTF16.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !title.hasPrefix("//"), !title.hasPrefix("/*") else { return }
            var entry = EditorDocumentOutline.Entry(title: title, line: location.line, offset: start, depth: min(7, count - 1), kind: .heading)
            if limit - first <= EditorDocumentOutline.maximumTitleUnits { entry.valueRange = first..<limit }
            add(entry)
        }

        private mutating func word(at start: Int) throws -> String {
            try cursor.advance()
            while cursor.index < cursor.units.count, Self.namePart(cursor.units[cursor.index]) { try cursor.advance() }
            guard cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else { return "" }
            let spelling = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
            let kind: TextSyntaxToken.Kind? = if EditorTypstSyntax.literals.contains(spelling) { .literal }
                else if EditorTypstSyntax.keywords.contains(spelling) { .keyword }
                else if cursor.at(cursor.index, 40) { .function }
                else { nil }
            if let kind { try cursor.emit(start, kind) }
            return spelling
        }

        private mutating func sigil(at frame: Int) throws {
            let start = cursor.index
            try cursor.advance()
            try cursor.emit(start, .punctuation)
            let next = cursor.index
            guard next < cursor.units.count else { return }
            if [34, 40, 91, 123].contains(cursor.units[next]) {
                frames[frame].inline = .expression
            } else if Self.nameStart(cursor.units[next]) {
                let spelling = try word(at: next)
                frames[frame].inline = EditorTypstSyntax.statements.contains(spelling) ? .statement : .expression
                if spelling == "let" { try namedBinding(after: cursor.index) }
            }
        }

        private mutating func namedBinding(after keyword: Int) throws {
            let start = try cursor.horizontalEnd(keyword)
            guard start > keyword, start < cursor.units.count, Self.nameStart(cursor.units[start]) else { return }
            var end = start + 1
            while end < cursor.units.count, Self.namePart(cursor.units[end]) { end += 1; try cursor.poll() }
            guard end - start <= EditorDocumentOutline.maximumTitleUnits, let line = lines.location(at: start)?.line else { return }
            let rest = try cursor.horizontalEnd(end)
            guard cursor.at(rest, 61) || cursor.at(rest, 40) else { return }
            add(.init(title: String(decoding: cursor.units[start..<end], as: UTF16.self),
                line: line, offset: start, depth: frames.count - 1, kind: cursor.at(rest, 40) ? .function : .property))
        }

        private mutating func reference(_ prefix: UInt16) throws {
            let start = cursor.index
            try cursor.advance()
            if prefix == 64, start > 0, Self.namePart(cursor.units[start - 1]) { return }
            let name = cursor.index
            guard name < cursor.units.count, Self.nameStart(cursor.units[name]) else { return }
            while cursor.index < cursor.units.count, Self.namePart(cursor.units[cursor.index]) { try cursor.advance() }
            if prefix == 60 {
                guard cursor.at(cursor.index, 62) else { return }
                try cursor.advance()
            }
            try cursor.emit(start, .type)
        }

        private mutating func linkOrText() throws {
            let start = cursor.index
            let end = min(cursor.units.count, start + 8)
            let prefix = String(decoding: cursor.units[start..<end], as: UTF16.self)
            guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://") else { try cursor.advance(); return }
            while cursor.index < cursor.units.count, !EditorLexicalCursor.white(cursor.units[cursor.index]),
                  ![60, 62, 93].contains(cursor.units[cursor.index]) { try cursor.advance() }
            try cursor.emit(start, .type)
        }

        private mutating func quoted() throws {
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                if unit == 34 { try cursor.advance(); return }
                try cursor.advance(unit == 92 ? min(2, cursor.units.count - cursor.index) : 1)
            }
            limited = true
        }

        private mutating func raw() throws {
            let start = cursor.index
            while cursor.at(cursor.index, 96) { try cursor.advance() }
            let fence = cursor.index - start
            if fence == 2 { return }
            while cursor.index < cursor.units.count {
                let part = cursor.index
                if cursor.at(part, 96) {
                    while cursor.at(cursor.index, 96) { try cursor.advance() }
                    if cursor.index - part == fence { return }
                } else { try cursor.advance() }
            }
            limited = true
        }

        private mutating func comment() throws {
            let line = cursor.at(cursor.index + 1, 47)
            try cursor.advance(2)
            if line {
                while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
                return
            }
            var level = 1
            while cursor.index < cursor.units.count {
                let part = cursor.index
                if cursor.at(part, 42), cursor.at(part + 1, 47) {
                    try cursor.advance(2)
                    level -= 1
                    if level == 0 { return }
                } else if cursor.at(part, 47), cursor.at(part + 1, 42) {
                    guard level < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                    try cursor.advance(2)
                    level += 1
                } else { try cursor.advance() }
            }
            limited = true
        }

        private static func nameStart(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.asciiIdentifierStart(unit) || Unicode.Scalar(unit)?.properties.isXIDStart == true
        }
        private static func namePart(_ unit: UInt16) -> Bool {
            unit == 45 || EditorLexicalCursor.asciiIdentifierContinuation(unit) || Unicode.Scalar(unit)?.properties.isXIDContinue == true
        }
    }
}
