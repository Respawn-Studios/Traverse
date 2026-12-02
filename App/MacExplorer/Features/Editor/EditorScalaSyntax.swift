import Foundation

/// Scala presentation works entirely on the current buffer. Lexical
/// islands keep nested comments and interpolated braces out of navigation.
enum EditorScalaSyntax {
    private static let typeWords: Set<String> = ["class", "trait", "object", "enum", "type"]
    private static let declarations = typeWords.union(["package", "def", "val", "var", "given", "extension"])
    private static let modifiers: Set<String> = ["abstract", "case", "final", "implicit", "infix", "inline", "lazy", "opaque",
        "open", "override", "private", "protected", "sealed", "transparent"]
    private static let keywords = declarations.union(modifiers).union(["catch", "derives", "do", "else", "end", "export", "extends",
        "finally", "for", "if", "import", "match", "new", "return", "super", "then", "this", "throw", "try", "using", "while", "with", "yield"])
    private static let literals: Set<String> = ["true", "false", "null"]

    static func identifierPart(_ unit: UInt16) -> Bool { identifierLead(unit) || EditorLexicalCursor.digit(unit) }
    private static func identifierLead(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit) || unit == 36 || unit >= 128
    }

    static func beginsXML(in units: [UInt16], at offset: Int) -> Bool {
        guard offset + 1 < units.count else { return false }
        if offset > 0 {
            let prior = units[offset - 1]
            guard EditorLexicalCursor.white(prior) || prior == 40 || prior == 123 else { return false }
        }
        let next = units[offset + 1]
        return identifierLead(next) || next == 33 || next == 58 || next == 63
    }

    /// An ordinary character or legacy Scala symbol has a finite lexical
    /// form. Macro quotations and ambiguous apostrophes withhold structure.
    static func apostropheEnd(in units: [UInt16], at offset: Int) -> Int? {
        let start = offset + 1
        guard start < units.count, units[start] != 10, units[start] != 13 else { return nil }
        var close = start + 1
        if units[start] == 92, close < units.count {
            if units[close] == 117 {
                while close < units.count, units[close] == 117, close - start <= 16 { close += 1 }
                guard close + 4 < units.count, units[close..<(close + 4)].allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { return nil }
                close += 4
            } else { close += 1 }
        }
        if close < units.count, units[close] == 39 { return close + 1 }
        guard identifierLead(units[start]) else { return nil }
        var end = start + 1
        while end < units.count, identifierPart(units[end]) {
            guard end - start <= EditorDocumentOutline.maximumTitleUnits else { return nil }
            end += 1
        }
        return end
    }

    static func backtickEnd(in units: [UInt16], at offset: Int, cancelled: () -> Bool) -> Int? {
        var at = offset + 1
        while at < units.count {
            if at.isMultiple(of: 256), cancelled() { return nil }
            switch units[at] {
            case 96: return at + 1
            case 10, 13: return nil
            case 92 where at + 1 < units.count && units[at + 1] != 10 && units[at + 1] != 13: at += 2
            default: at += 1
            }
        }
        return nil
    }

    static func color(_ text: String, stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var scan = Scanner(cursor: .init(Array(text.utf16), cancelled: check), stylesWords: stylesWords)
            do { return try scan.read() }
            catch let stop as EditorLexicalStop { return stop.result }
            catch let reason as TextSyntaxResult.Fallback { return .plain(reason) }
            catch { return .plain(.cancelled) }
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let stylesWords: Bool

        mutating func read() throws -> TextSyntaxResult {
            if cursor.at(0, 35), cursor.at(1, 33) { try lineComment(from: 0) }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                switch unit {
                case 9, 10, 13, 32, 0xfeff:
                    try cursor.advance()
                case 47 where cursor.at(start + 1, 47):
                    try lineComment(from: start)
                case 47 where cursor.at(start + 1, 42):
                    try blockComment(from: start)
                case 34:
                    let end = try EditorInterpolatedString.end(in: cursor.units, startingAt: start, dialect: .scala,
                        cancelled: cursor.cancelled).get()
                    try cursor.advance(end - start)
                    try cursor.emit(start, .string)
                case 39, 96:
                    let end = unit == 39 ? apostropheEnd(in: cursor.units, at: start)
                        : backtickEnd(in: cursor.units, at: start, cancelled: cursor.cancelled)
                    guard let end else { throw cursor.cancelled() ? TextSyntaxResult.Fallback.cancelled : .ambiguousScalaStructure }
                    try cursor.advance(end - start)
                    try cursor.emit(start, .string)
                case 60 where beginsXML(in: cursor.units, at: start):
                    throw TextSyntaxResult.Fallback.ambiguousScalaStructure
                case 92 where cursor.at(start + 1, 117):
                    // Older Scala sources can use escapes outside ordinary quotes.
                    throw TextSyntaxResult.Fallback.ambiguousScalaStructure
                case _ where identifierLead(unit):
                    try word(from: start)
                case 48...57:
                    try number(from: start)
                default:
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                }
            }
            return cursor.finish()
        }

        private mutating func word(from start: Int) throws {
            try cursor.advance()
            while cursor.index < cursor.units.count, identifierPart(cursor.units[cursor.index]) { try cursor.advance() }
            guard stylesWords, cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else { return }
            let word = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
            if keywords.contains(word) { try cursor.emit(start, .keyword) }
            else if literals.contains(word) { try cursor.emit(start, .literal) }
            else if word.first?.isUppercase == true { try cursor.emit(start, .type) }
            else {
                let next = try cursor.horizontalEnd(cursor.index)
                if cursor.at(next, 40) { try cursor.emit(start, .function) }
            }
        }

        private mutating func number(from start: Int) throws {
            while cursor.index < cursor.units.count {
                let position = cursor.index, unit = cursor.units[position]
                let fraction = unit == 46 && position + 1 < cursor.units.count && EditorLexicalCursor.digit(cursor.units[position + 1])
                if !EditorLexicalCursor.asciiIdentifierContinuation(unit) && !fraction { break }
                try cursor.advance()
            }
            if stylesWords { try cursor.emit(start, .number) }
        }

        private mutating func lineComment(from start: Int) throws {
            while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
            try cursor.emit(start, .comment)
        }

        private mutating func blockComment(from start: Int) throws {
            try cursor.advance(2)
            var nesting = 1
            while cursor.index < cursor.units.count, nesting > 0 {
                let at = cursor.index
                if cursor.at(at, 47), cursor.at(at + 1, 42) {
                    guard nesting < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                    nesting += 1
                    try cursor.advance(2)
                } else if cursor.at(at, 42), cursor.at(at + 1, 47) {
                    nesting -= 1
                    try cursor.advance(2)
                } else { try cursor.advance() }
            }
            try cursor.emit(start, .comment)
        }
    }

    private struct Line {
        let number: Int
        let start: Int
        let first: Int
        let last: Int

        var indent: Range<Int> { start..<first }
    }

    private struct Declaration {
        let word: String
        let name: String
        let at: Int
        let afterName: Int
        let kind: EditorDocumentOutline.Entry.Kind
    }

    private struct ActiveScope {
        let entry: EditorDocumentOutline.Entry
        let closing: Int?
        let opening: Int?
        let childIndent: Range<Int>?
        var enclosingBraceEnd: Int? = nil
    }

    static func outline(_ text: String, tokens: [TextSyntaxToken], lines: EditorLineIndex,
                        delimiters: EditorDelimiterWalk.Capture, cancelled: () -> Bool) -> EditorDocumentOutline {
        let source = Array(text.utf16)
        var code = source
        let words = Set(tokens.lazy.filter { $0.kind == .keyword }.map(\.range.location))
        let backticks = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .string && source[$0.range.location] == 96 }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        for token in tokens where token.kind == .comment || token.kind == .string {
            if cancelled() { return .init(availability: .limited, entries: []) }
            for offset in token.range.location..<NSMaxRange(token.range) {
                if offset.isMultiple(of: 256), cancelled() { return .init(availability: .limited, entries: []) }
                if code[offset] != 10 && code[offset] != 13 { code[offset] = 32 }
            }
            if token.kind == .string {
                code[token.range.location] = backticks[token.range.location] == nil ? 36 : 96
            }
        }
        var used: [Line] = []
        for index in 0..<lines.contentLineCount {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            guard let range = lines.contentRange(at: index),
                  let first = code[range.location..<NSMaxRange(range)].firstIndex(where: { !EditorLexicalCursor.white($0) }),
                  let last = code[first..<NSMaxRange(range)].lastIndex(where: { !EditorLexicalCursor.white($0) }) else { continue }
            used.append(.init(number: index + 1, start: range.location, first: first, last: last))
        }
        let lexicalBraces = delimiters.pairs.filter { $0.openingUnit == 123 }.sorted { $0.opening < $1.opening }
        let braces = Dictionary(grouping: lexicalBraces.filter { !$0.insideExpression }) {
            lines.location(at: $0.opening)?.line ?? 0
        }
        var active: [ActiveScope] = [], entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var openBraces: [EditorDelimiterWalk.Pair] = [], nextBrace = 0
        func finish(_ scope: ActiveScope, at end: Int, keeping: Bool = true) {
            guard keeping else { return }
            scopes.append(.init(entry: scope.entry, end: scope.closing.map { $0 + 1 } ?? end,
                contentStartsAfterLine: scope.closing == nil ? scope.entry.line : nil, openingOffset: scope.opening))
        }
        for (index, row) in used.enumerated() {
            if cancelled() { return .init(availability: .limited, entries: []) }
            while nextBrace < lexicalBraces.count, lexicalBraces[nextBrace].opening < row.first {
                let pair = lexicalBraces[nextBrace]
                while let earlier = openBraces.last, earlier.closing <= pair.opening { openBraces.removeLast() }
                if pair.closing > row.first { openBraces.append(pair) }
                nextBrace += 1
            }
            while let earlier = openBraces.last, earlier.closing <= row.first { openBraces.removeLast() }
            while let scope = active.last {
                if let closing = scope.closing {
                    guard row.first >= closing else { break }
                    finish(active.removeLast(), at: row.start)
                } else if let boundary = scope.enclosingBraceEnd, row.first >= boundary {
                    finish(active.removeLast(), at: row.start)
                } else if let child = scope.childIndent {
                    guard !source[row.indent].starts(with: source[child]) else { break }
                    finish(active.removeLast(), at: row.start, keeping: source[child].starts(with: source[row.indent]))
                } else { break }
            }
            guard source[row.indent].allSatisfy(EditorLexicalCursor.horizontal),
                  let declaration = declaration(on: row, source: source, code: code, words: words, backticks: backticks)
            else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else {
                return .init(availability: .limited, entries: entries, scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
            }
            let entry = EditorDocumentOutline.Entry(title: declaration.name, line: row.number, offset: declaration.at,
                depth: active.count, kind: declaration.kind)
            entries.append(entry)
            if let body = braces[row.number]?.filter({ $0.opening >= declaration.afterName }).min(by: { $0.opening < $1.opening }),
               !code[declaration.afterName..<body.opening].contains(59) {
                if body.closing > row.last { active.append(.init(entry: entry, closing: body.closing, opening: body.opening, childIndent: nil)) }
                else { finish(.init(entry: entry, closing: body.closing, opening: body.opening, childIndent: nil), at: row.start) }
            } else if index + 1 < used.count, startsIndentedBody(declaration, on: row, code: code) {
                let child = used[index + 1]
                if child.indent.count > row.indent.count, source[child.indent].allSatisfy(EditorLexicalCursor.horizontal),
                   source[child.indent].starts(with: source[row.indent]) {
                    active.append(.init(entry: entry, closing: nil, opening: nil, childIndent: child.indent,
                        enclosingBraceEnd: openBraces.last?.closing))
                }
            }
        }
        for scope in active { finish(scope, at: source.count) }
        return .init(availability: .ready, entries: entries, scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
    }

    private static func declaration(on row: Line, source: [UInt16], code: [UInt16], words: Set<Int>,
                                    backticks: [Int: Int]) -> Declaration? {
        var at = row.first
        func skipSpace() { while at <= row.last, EditorLexicalCursor.horizontal(code[at]) { at += 1 } }
        func identifier() -> String? {
            let first = at
            if let end = backticks[at], end <= row.last + 1, (2...EditorDocumentOutline.maximumTitleUnits).contains(end - at) {
                at = end
            } else {
                guard at <= row.last, identifierLead(code[at]) else { return nil }
                while at <= row.last, identifierPart(code[at]), at - first <= EditorDocumentOutline.maximumTitleUnits { at += 1 }
            }
            guard at - first <= EditorDocumentOutline.maximumTitleUnits else { return nil }
            let name = String(decoding: source[first..<at], as: UTF16.self)
            return name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }) ? nil : name
        }
        while at <= row.last, words.contains(at) {
            let start = at
            guard let word = identifier() else { return nil }
            skipSpace()
            if modifiers.contains(word) { continue }
            guard declarations.contains(word), at <= row.last else { return nil }
            if word == "extension" {
                guard code[at] == 40 || code[at] == 91 else { return nil }
                return .init(word: word, name: word, at: start, afterName: at, kind: .heading)
            }
            guard var name = identifier(), name != "_", !keywords.contains(name) else { return nil }
            if word == "package" {
                while at < row.last, code[at] == 46 {
                    at += 1
                    guard let component = identifier(), !keywords.contains(component) else { return nil }
                    name += "." + component
                    guard name.utf16.count <= EditorDocumentOutline.maximumTitleUnits else { return nil }
                }
            }
            let afterName = at
            skipSpace()
            if ["val", "var", "given"].contains(word) {
                guard at <= row.last, code[at] == 58 || word != "given" && code[at] == 61 else { return nil }
            }
            let kind: EditorDocumentOutline.Entry.Kind = typeWords.contains(word) ? .type
                : word == "def" ? .function : word == "package" ? .heading : .property
            return .init(word: word, name: name, at: start, afterName: afterName, kind: kind)
        }
        return nil
    }

    private static func startsIndentedBody(_ declaration: Declaration, on row: Line, code: [UInt16]) -> Bool {
        switch declaration.word {
        case "class", "object", "trait", "enum", "package": return code[row.last] == 58
        case "def", "val", "var": return code[row.last] == 61
        case "extension": return code[row.last] == 41
        case "given":
            let from = row.last - 3
            return from > declaration.afterName && EditorLexicalCursor.horizontal(code[from - 1])
                && code[from...row.last].elementsEqual("with".utf16)
        default: return false
        }
    }
}
