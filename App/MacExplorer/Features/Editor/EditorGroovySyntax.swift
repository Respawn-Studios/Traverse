import Foundation

/// Source-only Groovy presentation. Interpolation and quoted strings retain
/// their complete ranges so their braces cannot become editing targets.
enum EditorGroovySyntax {
    private static let keywords: Set<String> = ["abstract", "as", "assert", "break", "case", "catch", "class", "const",
        "continue", "def", "default", "do", "else", "enum", "extends", "final", "finally", "for", "goto", "if", "implements",
        "import", "in", "instanceof", "interface", "native", "new", "non-sealed", "package", "permits", "private", "protected",
        "public", "record", "return", "sealed", "static", "strictfp", "super", "switch", "synchronized", "this", "throw",
        "throws", "trait", "transient", "try", "var", "volatile", "while", "yield"]
    private static let types: Set<String> = ["boolean", "byte", "char", "double", "float", "int", "long", "short", "void"]
    private static let literals: Set<String> = ["false", "null", "true"]
    private static let typeHeaders: Set<String> = ["class", "enum", "interface", "record", "trait"]
    private static let modifiers: Set<String> = ["abstract", "final", "non-sealed", "private", "protected", "public",
        "sealed", "static", "synchronized"]

    static func color(_ text: String, stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancel in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancel), stylesWords: stylesWords)
            do {
                try scanner.read()
                return scanner.cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch let reason as TextSyntaxResult.Fallback { return .plain(reason) }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ text: String, tokens: [TextSyntaxToken], lines: EditorLineIndex,
                        delimiters: EditorDelimiterWalk.Capture, cancelled: () -> Bool) -> EditorDocumentOutline {
        let pairs = Dictionary(uniqueKeysWithValues: delimiters.pairs.map { ($0.opening, $0) })
        let quoted = Dictionary(uniqueKeysWithValues: tokens.filter { $0.kind == .string }.map { ($0.range.location, $0.range) })
        var reader = Outline(source: text as NSString, lines: lines, pairs: pairs, quoted: quoted)
        return reader.read(tokens, cancelled: cancelled)
    }

    private static func identifierStart(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit) || unit == 36 || unit >= 128
    }

    private static func identifierPart(_ unit: UInt16) -> Bool { identifierStart(unit) || EditorLexicalCursor.digit(unit) }

    private enum Quote: Equatable {
        case single, double, tripleSingle, tripleDouble, slashy, dollarSlashy

        var width: Int {
            switch self {
            case .single, .double, .slashy: 1
            case .dollarSlashy: 2
            case .tripleSingle, .tripleDouble: 3
            }
        }
        var interpolates: Bool { self != .single && self != .tripleSingle }
    }

    private struct RegexPosition {
        var allowsLiteral = true
        private var groups: [UInt16] = []

        mutating func newline() {
            if groups.last != 40 && groups.last != 91 { allowsLiteral = true }
        }

        mutating func punctuation(_ unit: UInt16, repeatedSign: Bool) {
            switch unit {
            case 40, 91, 123: groups.append(unit)
            case 41, 93, 125: _ = groups.popLast()
            default: break
            }
            allowsLiteral = !repeatedSign && unit != 41 && unit != 93 && unit != 125
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let stylesWords: Bool

        mutating func read() throws {
            var regex = RegexPosition()
            if cursor.at(0, 35), cursor.at(1, 33) {
                try lineComment()
                try cursor.emit(0, .comment)
            }
            while cursor.index < cursor.units.count {
                try readUnit(regex: &regex, depth: 0, emit: true)
            }
        }

        private mutating func readUnit(regex: inout RegexPosition, depth: Int, emit: Bool) throws {
            let start = cursor.index, unit = cursor.units[start]
            if EditorLexicalCursor.white(unit) {
                if unit == 10 || unit == 13 { regex.newline() }
                try cursor.advance()
            } else if try comment() {
                if emit { try cursor.emit(start, .comment) }
            } else if let quote = quote(at: start, allowsSlashy: regex.allowsLiteral) {
                try readString(quote, depth: depth)
                if emit { try cursor.emit(start, .string) }
                regex.allowsLiteral = false
            } else if EditorGroovySyntax.identifierStart(unit) {
                let value = try word()
                if emit && stylesWords { try style(value, from: start) }
                regex.allowsLiteral = value != "this" && (keywords.contains(value) || types.contains(value))
            } else if EditorLexicalCursor.digit(unit) {
                try number()
                if emit && stylesWords { try cursor.emit(start, .number) }
                regex.allowsLiteral = false
            } else {
                let repeatedSign = (unit == 43 || unit == 45) && cursor.at(start + 1, unit)
                try cursor.advance(repeatedSign ? 2 : 1)
                regex.punctuation(unit, repeatedSign: repeatedSign)
                if emit { try cursor.emit(start, .punctuation) }
            }
        }

        private mutating func word() throws -> String {
            let start = cursor.index
            while cursor.index < cursor.units.count, EditorGroovySyntax.identifierPart(cursor.units[cursor.index]) {
                try cursor.advance()
            }
            guard cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else { return "" }
            return String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
        }

        private mutating func style(_ value: String, from start: Int) throws {
            if keywords.contains(value) { try cursor.emit(start, .keyword) }
            else if literals.contains(value) { try cursor.emit(start, .literal) }
            else if types.contains(value) || value.first?.isUppercase == true { try cursor.emit(start, .type) }
            else if value == "task" { try cursor.emit(start, .function) }
            else if !value.isEmpty {
                let offset = try cursor.horizontalEnd(cursor.index)
                if cursor.at(offset, 40) { try cursor.emit(start, .function) }
            }
        }

        private mutating func number() throws {
            while cursor.index < cursor.units.count {
                let at = cursor.index, unit = cursor.units[at]
                if EditorLexicalCursor.asciiIdentifierContinuation(unit)
                    || (unit == 46 && at + 1 < cursor.units.count && EditorLexicalCursor.digit(cursor.units[at + 1]))
                    || ((unit == 43 || unit == 45) && (cursor.at(at - 1, 101) || cursor.at(at - 1, 69))) {
                    try cursor.advance()
                } else { return }
            }
        }

        private mutating func lineComment() throws {
            while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                try cursor.advance()
            }
        }

        private mutating func comment() throws -> Bool {
            let start = cursor.index
            guard cursor.at(start, 47) else { return false }
            if cursor.at(start + 1, 47) { try lineComment(); return true }
            guard cursor.at(start + 1, 42) else { return false }
            try cursor.advance(2)
            while cursor.index < cursor.units.count {
                if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, 47) { try cursor.advance(2); break }
                try cursor.advance()
            }
            return true
        }

        private func quote(at start: Int, allowsSlashy: Bool) -> Quote? {
            if cursor.at(start, 34) { return cursor.at(start + 1, 34) && cursor.at(start + 2, 34) ? .tripleDouble : .double }
            if cursor.at(start, 39) { return cursor.at(start + 1, 39) && cursor.at(start + 2, 39) ? .tripleSingle : .single }
            if cursor.at(start, 36), cursor.at(start + 1, 47) { return .dollarSlashy }
            if allowsSlashy, cursor.at(start, 47) { return .slashy }
            return nil
        }

        private func closes(_ quote: Quote, at offset: Int) -> Bool {
            switch quote {
            case .single: cursor.at(offset, 39)
            case .double: cursor.at(offset, 34)
            case .tripleSingle: (0..<3).allSatisfy { cursor.at(offset + $0, 39) }
            case .tripleDouble: (0..<3).allSatisfy { cursor.at(offset + $0, 34) }
            case .slashy: cursor.at(offset, 47)
            case .dollarSlashy: cursor.at(offset, 47) && cursor.at(offset + 1, 36)
            }
        }

        private mutating func readString(_ quote: Quote, depth: Int) throws {
            guard depth < 32 else { throw TextSyntaxResult.Fallback.stringNesting }
            try cursor.advance(quote.width)
            while cursor.index < cursor.units.count {
                let at = cursor.index, unit = cursor.units[at]
                if closes(quote, at: at) { try cursor.advance(quote.width); return }
                if (quote == .single || quote == .double), unit == 10 || unit == 13 { return }
                if quote == .dollarSlashy, unit == 36, cursor.at(at + 1, 36) || cursor.at(at + 1, 47) {
                    try cursor.advance(2)
                } else if unit == 92, quote != .dollarSlashy, quote != .slashy || cursor.at(at + 1, 47) {
                    try cursor.advance(min(2, cursor.units.count - at))
                } else if quote.interpolates, unit == 36, cursor.at(at + 1, 123) {
                    try cursor.advance(2)
                    try interpolation(depth: depth + 1)
                } else { try cursor.advance() }
            }
        }

        private mutating func interpolation(depth: Int) throws {
            guard depth < 32 else { throw TextSyntaxResult.Fallback.stringNesting }
            var level = 1
            var regex = RegexPosition()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                if unit == 123 { level += 1 }
                if unit == 125 { level -= 1 }
                guard level <= 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                try readUnit(regex: &regex, depth: depth, emit: false)
                if level == 0 { return }
            }
        }
    }

    private struct Outline {
        let source: NSString
        let lines: EditorLineIndex
        let pairs: [Int: EditorDelimiterWalk.Pair]
        let quoted: [Int: NSRange]
        private var entries: [EditorDocumentOutline.Entry] = []
        private var scopes: [EditorDocumentOutline.Scope] = []
        private var namedOpenings: Set<Int> = []

        init(source: NSString, lines: EditorLineIndex, pairs: [Int: EditorDelimiterWalk.Pair], quoted: [Int: NSRange]) {
            self.source = source
            self.lines = lines
            self.pairs = pairs
            self.quoted = quoted
        }

        mutating func read(_ tokens: [TextSyntaxToken], cancelled: () -> Bool) -> EditorDocumentOutline {
            var depths = [(closing: UInt16, named: Bool)](), namedDepth = 0, boundary = 0
            for (index, token) in tokens.enumerated() {
                if index.isMultiple(of: 256), cancelled() { return .init(availability: .limited, entries: []) }
                let offset = token.range.location
                if token.kind == .punctuation, token.range.length == 1, let character = unit(at: offset) {
                    switch character {
                    case 40, 91, 123:
                        let named = namedOpenings.contains(offset)
                        depths.append((character == 40 ? 41 : character == 91 ? 93 : 125, named))
                        if named { namedDepth += 1 }
                        if character == 123 { boundary = offset + 1 }
                    case 41, 93, 125:
                        guard let last = depths.popLast(), last.closing == character else { return result(limited: true) }
                        if last.named { namedDepth -= 1 }
                        if character == 125 { boundary = offset + 1 }
                    case 59: boundary = offset + 1
                    default: break
                    }
                    continue
                }
                guard token.kind == .keyword || token.kind == .function, token.range.length <= 16,
                      depths.last == nil || depths.last?.closing == 125 else { continue }
                let word = source.substring(with: token.range)
                guard typeHeaders.contains(word) || ["def", "task", "stage", "register", "create"].contains(word),
                      let location = lines.location(at: offset) else { continue }
                let start = max(boundary, offset + 1 - location.column)
                guard offset >= start, offset - start <= 256 else { continue }
                let prefix = source.substring(with: .init(location: start, length: offset - start)).trimmingCharacters(in: .whitespaces)
                let end = NSMaxRange(token.range)
                if entries.count >= EditorDocumentOutline.maximumEntries { return result(limited: true) }
                if typeHeaders.contains(word) || word == "def" || word == "task" {
                    guard prefix.split(whereSeparator: \.isWhitespace).allSatisfy({ modifiers.contains(String($0)) }) else { continue }
                    recordDeclaration(word, after: end, line: location.line, depth: namedDepth)
                } else {
                    guard word == "stage" ? prefix.isEmpty : gradleReceiver(prefix) else { continue }
                    recordCall(word, after: end, line: location.line, depth: namedDepth)
                }
            }
            return result(limited: !depths.isEmpty)
        }

        private func result(limited: Bool) -> EditorDocumentOutline {
            .init(availability: limited ? .limited : .ready, entries: entries, scopes: scopes)
        }

        private mutating func recordDeclaration(_ word: String, after end: Int, line: Int, depth: Int) {
            let start = skipSpace(end)
            guard start > end, let name = identifier(at: start) else { return }
            let suffix = skipSpace(NSMaxRange(name))
            let isType = typeHeaders.contains(word)
            var opening: Int
            if isType {
                if word == "record", let fields = pairs[suffix], fields.openingUnit == 40 {
                    opening = typeBody(after: fields.closing + 1)
                } else { opening = typeBody(after: suffix) }
            } else if let parameters = pairs[suffix], parameters.openingUnit == 40 {
                opening = skipSpace(parameters.closing + 1)
            } else if word == "task" {
                opening = suffix
            } else { return }
            guard let body = pairs[opening], body.openingUnit == 123 else { return }
            append(name, kind: isType ? .type : .function, line: line, depth: depth, body: body)
        }

        private mutating func recordCall(_ word: String, after end: Int, line: Int, depth: Int) {
            let opening = skipSpace(end)
            guard let parameters = pairs[opening], parameters.openingUnit == 40 else { return }
            let start = skipSpace(opening + 1)
            guard let literal = quoted[start], literal.length > 2, literal.length <= EditorDocumentOutline.maximumTitleUnits + 2,
                  let delimiter = unit(at: start), delimiter == 34 || delimiter == 39, unit(at: NSMaxRange(literal) - 1) == delimiter,
                  NSMaxRange(literal) <= parameters.closing else { return }
            let name = NSRange(location: start + 1, length: literal.length - 2)
            let title = source.substring(with: name)
            guard !title.isEmpty, title == title.trimmingCharacters(in: .whitespaces),
                  title.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }),
                  !title.contains("$"), !title.contains("\\"), !title.contains("\""), !title.contains("'") else { return }
            let next = skipSpace(NSMaxRange(literal))
            let body = pairs[skipSpace(parameters.closing + 1)].flatMap { $0.openingUnit == 123 ? $0 : nil }
            if word == "stage" {
                guard next == parameters.closing, body != nil else { return }
            } else {
                guard next == parameters.closing || unit(at: next) == 44 else { return }
            }
            append(name, kind: .function, line: line, depth: depth, body: body)
        }

        private mutating func append(_ name: NSRange, kind: EditorDocumentOutline.Entry.Kind, line: Int, depth: Int,
                                     body: EditorDelimiterWalk.Pair?) {
            let entry = EditorDocumentOutline.Entry(title: source.substring(with: name), line: line, offset: name.location,
                depth: depth, kind: kind, bodyOpening: body?.opening)
            entries.append(entry)
            if let body {
                namedOpenings.insert(body.opening)
                scopes.append(.init(entry: entry, end: body.closing + 1, openingOffset: body.opening))
            }
        }

        private func gradleReceiver(_ prefix: String) -> Bool {
            if prefix == "tasks." { return true }
            let words = prefix.split(whereSeparator: \.isWhitespace)
            guard words.count == 4, words[0] == "def", words[2] == "=", words[3] == "tasks.",
                  let first = words[1].utf16.first, identifierStart(first) else { return false }
            return words[1].utf16.allSatisfy(identifierPart)
        }

        private func typeBody(after start: Int) -> Int {
            var offset = start
            while offset - start < 512, let value = unit(at: offset),
                  identifierPart(value) || EditorLexicalCursor.white(value) || [38, 44, 46, 60, 62, 63].contains(value) {
                offset += 1
            }
            return offset
        }

        private func identifier(at start: Int) -> NSRange? {
            guard let first = unit(at: start), identifierStart(first) else { return nil }
            var end = start + 1
            while end - start <= EditorDocumentOutline.maximumTitleUnits, let value = unit(at: end), identifierPart(value) { end += 1 }
            guard end - start <= EditorDocumentOutline.maximumTitleUnits else { return nil }
            let range = NSRange(location: start, length: end - start)
            return keywords.contains(source.substring(with: range)) ? nil : range
        }

        private func skipSpace(_ start: Int) -> Int {
            var end = start
            while end - start < 256, let value = unit(at: end), EditorLexicalCursor.white(value) { end += 1 }
            return end
        }

        private func unit(at offset: Int) -> UInt16? { (0..<source.length).contains(offset) ? source.character(at: offset) : nil }
    }
}
