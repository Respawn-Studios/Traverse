import Foundation

/// Highlight and outline the current Pkl draft without evaluating the module.
enum EditorPklSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let declarations: [String: EditorDocumentOutline.Entry.Kind] = [
        "module": .heading, "class": .type, "typealias": .type, "function": .function,
    ]
    private static let modifiers: Set<String> = ["abstract", "const", "external", "fixed", "hidden", "local", "open"]
    private static let keywords: Set<String> = [
        "amends", "as", "class", "else", "extends", "for", "function", "if", "import", "in",
        "is", "let", "module", "new", "nothing", "out", "outer", "read", "super", "this",
        "throw", "trace", "typealias", "unknown", "when",
    ]
    private static let literals: Set<String> = ["true", "false", "null", "NaN", "Infinity"]
    private static let types: Set<String> = [
        "Any", "Boolean", "Class", "DataSize", "Duration", "Dynamic", "Float", "Int", "List", "Listing",
        "Map", "Mapping", "Module", "Number", "Regex", "Set", "String", "Typed",
    ]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool,
                             cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var scanner = Scanner(cursor: .init(units, cancelled: check), lines: lines, stylesWords: stylesWords)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, .init(availability: scanner.limited || !scanner.closers.isEmpty ? .limited : .ready,
                    entries: scanner.entries))
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch let stop as TextSyntaxResult.Fallback { return (.plain(stop), limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex?
        let stylesWords: Bool
        var entries: [EditorDocumentOutline.Entry] = []
        var closers: [UInt16] = []
        var limited = false
        var beginsMember = true

        mutating func read() throws {
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if EditorLexicalCursor.white(unit) {
                    if unit == 10 || unit == 13 { beginsMember = true }
                    try cursor.advance()
                    continue
                }
                if unit == 47, cursor.at(start + 1, 47) {
                    try cursor.consumeLineComment()
                    try cursor.emit(start, .comment)
                    continue
                }
                if unit == 47, cursor.at(start + 1, 42) {
                    if try !cursor.consumeNestedBlockComment() { limited = true }
                    try cursor.emit(start, .comment)
                    continue
                }
                if let quote = try EditorHashDelimitedString.opening(&cursor, dialect: .pkl) {
                    if try !EditorHashDelimitedString.consume(quote, in: &cursor, dialect: .pkl) { limited = true }
                    try cursor.emit(start, .string)
                    beginsMember = false
                } else if unit == 96 {
                    if try !cursor.consumeBacktickIdentifier() { limited = true }
                    try cursor.emit(start, .string)
                    beginsMember = false
                } else if try cursor.consumeIdentifier(allowsDollar: true) {
                    try readWord(at: start)
                } else if EditorLexicalCursor.digit(unit) || unit == 46 && (start + 1 < cursor.units.count)
                            && EditorLexicalCursor.digit(cursor.units[start + 1]) {
                    guard let end = EditorLexicalCursor.scriptNumberEnd(cursor.units, at: start, allowsBinary: true,
                        allowsOctal: true, cancelled: cursor.cancelled) else { throw EditorLexicalStop.cancelled }
                    try cursor.advance(end - start)
                    if stylesWords { try cursor.emit(start, .number) }
                    beginsMember = false
                } else {
                    try punctuation(unit, at: start)
                }
            }
        }

        private mutating func readWord(at start: Int) throws {
            let word = cursor.index - start <= 32 ? String(decoding: cursor.units[start..<cursor.index], as: UTF16.self) : ""
            if stylesWords {
                if EditorPklSyntax.literals.contains(word) { try cursor.emit(start, .literal) }
                else if EditorPklSyntax.types.contains(word) { try cursor.emit(start, .type) }
                else if EditorPklSyntax.keywords.contains(word) || EditorPklSyntax.modifiers.contains(word) { try cursor.emit(start, .keyword) }
            }
            if beginsMember, (closers.last ?? 125) == 125,
               let kind = EditorPklSyntax.declarations[word], kind != .heading || closers.isEmpty {
                try declaredName(kind: kind)
            }
            if !EditorPklSyntax.modifiers.contains(word) { beginsMember = false }
        }

        private mutating func declaredName(kind: EditorDocumentOutline.Entry.Kind) throws {
            let start = try cursor.horizontalEnd(cursor.index)
            guard start > cursor.index else { return }
            try cursor.advance(start - cursor.index)
            let quoted = cursor.at(start, 96)
            let found = try quoted ? cursor.consumeBacktickIdentifier() : cursor.consumeIdentifier(allowsDollar: true)
            guard found else {
                if quoted { limited = true; try cursor.emit(start, .string) }
                return
            }
            if kind == .heading, !quoted {
                while cursor.at(cursor.index, 46) {
                    let dot = cursor.index
                    try cursor.advance()
                    guard try cursor.consumeIdentifier(allowsDollar: true) else { cursor.index = dot; break }
                }
            }
            if quoted { try cursor.emit(start, .string) }
            else if stylesWords { try cursor.emit(start, kind == .function ? .function : .type) }
            let title = (quoted ? start + 1 : start)..<(quoted ? cursor.index - 1 : cursor.index)
            guard let lines, !title.isEmpty else { return }
            guard title.count <= EditorDocumentOutline.maximumTitleUnits, entries.count < EditorDocumentOutline.maximumEntries
            else { limited = true; return }
            guard let position = lines.location(at: start) else { return }
            entries.append(.init(title: String(decoding: cursor.units[title], as: UTF16.self), line: position.line,
                offset: start, depth: closers.count, kind: kind))
        }

        private mutating func punctuation(_ unit: UInt16, at start: Int) throws {
            try cursor.advance()
            switch unit {
            case 40, 91, 123:
                guard closers.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                closers.append(unit == 40 ? 41 : unit == 91 ? 93 : 125)
            case 41, 93, 125:
                if closers.last == unit { closers.removeLast() }
                else { limited = true }
            default: break
            }
            if [33, 38, 40, 41, 42, 43, 44, 45, 46, 47, 58, 59, 60, 61, 62, 63, 64, 91, 93, 123, 124, 125].contains(unit) {
                try cursor.emit(start, .punctuation)
            }
            beginsMember = unit == 123 || unit == 59
        }
    }
}
