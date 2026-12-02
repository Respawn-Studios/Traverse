import Foundation

/// Lexical presentation of the opened R buffer. R is never invoked.
enum EditorRSyntax {
    private static let keywords: Set<String> = ["break", "else", "for", "function", "if", "in", "next", "repeat", "while"]
    private static let literals: Set<String> = ["FALSE", "Inf", "NA", "NaN", "NULL", "TRUE", "NA_integer_", "NA_real_",
                                                "NA_complex_", "NA_character_"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(units, cancelled: cancelled), stylesWords: stylesWords)
            do {
                try scanner.read()
                return scanner.cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ text: String, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        delimiters: EditorDelimiterWalk.Capture?, cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        let limited = EditorDocumentOutline(availability: .limited, entries: [])
        guard let delimiters = delimiters ?? EditorDelimiterWalk.capture(in: text, syntax: .tokens(tokens), language: .r,
                                                                         cancelled: cancelled) else { return limited }
        let source = text as NSString
        let pairs = Dictionary(uniqueKeysWithValues: delimiters.pairs.map { ($0.opening, $0) })
        let comments = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        let quoted = Dictionary(uniqueKeysWithValues: tokens.lazy.filter {
            $0.kind == .string && $0.range.length >= 2 && source.character(at: $0.range.location) == 96
        }.map { (NSMaxRange($0.range), $0.range) })
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []

        func skipTrivia(_ start: Int, limit: Int) -> Int {
            var index = start
            while index < limit {
                if let end = comments[index] { index = end }
                else if EditorLexicalCursor.white(source.character(at: index)) { index += 1 }
                else { break }
            }
            return index
        }

        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return limited }
            let introducer = token.kind == .keyword && token.range.length == 8 && source.substring(with: token.range) == "function"
            let shorthand = token.kind == .punctuation && token.range.length == 1 && source.character(at: token.range.location) == 92
            guard introducer || shorthand,
                  let name = assignedName(before: token.range.location, in: source, quoted: quoted),
                  let position = lines.location(at: name.location) else { continue }
            let lineStart = name.location + 1 - position.column
            guard name.location - lineStart <= 2_048,
                  source.substring(with: .init(location: lineStart, length: name.location - lineStart)).utf16
                      .allSatisfy(EditorLexicalCursor.horizontal) else { continue }
            let limit = min(source.length, token.range.location + 2_048)
            let opening = skipTrivia(NSMaxRange(token.range), limit: limit)
            guard let parameters = pairs[opening], parameters.openingUnit == 40, !parameters.insideExpression else { continue }
            if entries.count == EditorDocumentOutline.maximumEntries {
                return .init(availability: .limited, entries: entries, scopes: scopes)
            }
            let body = skipTrivia(parameters.closing + 1, limit: limit)
            let brace = pairs[body].flatMap { $0.openingUnit == 123 && !$0.insideExpression ? $0 : nil }
            let entry = EditorDocumentOutline.Entry(title: source.substring(with: name), line: position.line,
                offset: name.location, depth: scopes.count { $0.end > name.location }, kind: .function,
                signatureLine: position.line, parametersOffset: opening, bodyOpening: brace?.opening)
            entries.append(entry)
            if let brace { scopes.append(.init(entry: entry, end: brace.closing + 1, openingOffset: brace.opening)) }
        }
        return cancelled() ? limited : .init(availability: .ready, entries: entries, scopes: scopes)
    }

    static func directCallName(before opening: Int, in source: NSString, commentsEndingAt: [Int: Int]) -> String? {
        directCallNameRange(before: opening, in: source, commentsEndingAt: commentsEndingAt).map { source.substring(with: $0) }
    }

    static func directCallNameRange(before opening: Int, in source: NSString, commentsEndingAt: [Int: Int]) -> NSRange? {
        let floor = max(0, opening - 512)
        func beforeTrivia(_ start: Int) -> Int {
            var index = start
            while index > floor {
                if EditorLexicalCursor.white(source.character(at: index - 1)) { index -= 1 }
                else if let comment = commentsEndingAt[index], comment >= floor { index = comment }
                else { break }
            }
            return index
        }
        let end = beforeTrivia(opening)
        var start = end
        while start > floor, word(source.character(at: start - 1)) { start -= 1 }
        guard (1...EditorDocumentOutline.maximumTitleUnits).contains(end - start),
              start > floor || floor == 0,
              start == 0 || source.character(at: start - 1) < 128 else { return nil }
        let previous = beforeTrivia(start)
        guard (previous > floor || floor == 0),
              previous == 0 || ![36, 58, 64, 96].contains(source.character(at: previous - 1)) else { return nil }
        let range = NSRange(location: start, length: end - start)
        return symbol(source.substring(with: range)[...]) ? range : nil
    }

    static func callParameter(formals: [String], arguments: [String], active: Int) -> String? {
        guard arguments.indices.contains(active) else { return nil }
        var byName: [Data: String] = [:]
        var positionalNames: [Data] = []
        let dots = Data("...".utf8)
        for formal in formals {
            let (name, rest) = leadingSymbol(formal)
            let key = Data(name.utf8)
            guard symbol(name), rest.isEmpty || (name != "..." && rest.hasPrefix("=") && !rest.hasPrefix("==")),
                  byName.updateValue(formal, forKey: key) == nil else { return nil }
            if byName[dots] == nil { positionalNames.append(key) }
        }
        var assigned: Set<Data> = []
        var taggedActive: Data?
        var ordinal = 0
        for (index, argument) in arguments.enumerated() {
            let (name, rest) = leadingSymbol(argument)
            guard name != "..." else { return nil }
            if name.isEmpty, let first = rest.first, ["\"", "'", "`"].contains(first), rest.contains("=") { return nil }
            if rest.hasPrefix("="), !rest.hasPrefix("==") {
                let tag = Data(name.utf8)
                // Partial tags and arguments forwarded through dots require R's evaluator.
                guard byName[tag] != nil, assigned.insert(tag).inserted else { return nil }
                if index == active { taggedActive = tag }
            } else if index <= active { ordinal += 1 }
        }
        if let taggedActive { return byName[taggedActive] }
        let unmatched = positionalNames.filter { !assigned.contains($0) }
        guard unmatched.indices.contains(ordinal - 1) else { return nil }
        return byName[unmatched[ordinal - 1]]
    }

    static func requiredArgumentNames(_ formals: [String]) -> [String]? {
        var seen = Set<Data>()
        var required: [String] = []
        for formal in formals {
            let (name, suffix) = leadingSymbol(formal)
            guard symbol(name), seen.insert(Data(name.utf8)).inserted else { return nil }
            if name == "..." {
                guard suffix.isEmpty else { return nil }
            } else if name.hasPrefix(".."), !name.dropFirst(2).isEmpty, name.dropFirst(2).utf16.allSatisfy(EditorLexicalCursor.digit) {
                return nil
            } else if suffix.isEmpty {
                required.append(String(name))
            } else {
                guard suffix.first == "=", !suffix.hasPrefix("=="),
                      suffix.dropFirst().contains(where: { !$0.isWhitespace }) else { return nil }
            }
        }
        return required
    }

    private static func leadingSymbol(_ value: String) -> (Substring, Substring) {
        func skipTrivia(_ input: Substring) -> Substring {
            var tail = input.drop(while: \.isWhitespace)
            while tail.first == "#" { tail = tail.drop(while: { !$0.isNewline }).drop(while: \.isWhitespace) }
            return tail
        }
        let text = skipTrivia(value[...])
        let name = text.prefix(while: { $0.utf16.allSatisfy(word) })
        return (name, skipTrivia(text[name.endIndex...]))
    }

    private static func symbol(_ value: Substring) -> Bool {
        guard let first = value.utf16.first, first != 95, !number(first, next: value.utf16.dropFirst().first ?? 0),
              value.utf16.allSatisfy(word) else { return false }
        return !keywords.contains(String(value)) && !literals.contains(String(value))
    }

    private static func assignedName(before offset: Int, in source: NSString, quoted: [Int: NSRange]) -> NSRange? {
        let floor = max(0, offset - 2_048)
        var index = offset
        func trim() {
            while index > floor, EditorLexicalCursor.white(source.character(at: index - 1)) { index -= 1 }
        }
        trim()
        if index > floor, source.character(at: index - 1) == 61 { index -= 1 }
        else if index >= floor + 2, source.character(at: index - 2) == 60, source.character(at: index - 1) == 45 { index -= 2 }
        else { return nil }
        trim()
        if let range = quoted[index], range.location >= floor, range.length <= EditorDocumentOutline.maximumTitleUnits,
           source.character(at: index - 1) == 96 { return range }
        let end = index
        while index > floor, word(source.character(at: index - 1)) { index -= 1 }
        let length = end - index
        guard (1...EditorDocumentOutline.maximumTitleUnits).contains(length),
              index > floor || floor == 0, !number(source.character(at: index), next: length > 1 ? source.character(at: index + 1) : 0),
              source.character(at: index) != 95 else { return nil }
        let range = NSRange(location: index, length: length)
        let name = source.substring(with: range)
        return !keywords.contains(name) && !literals.contains(name) ? range : nil
    }

    private static func word(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 46
            || unit >= 128 && Unicode.Scalar(unit).map(CharacterSet.letters.contains) == true
    }

    private static func number(_ unit: UInt16, next: UInt16) -> Bool {
        EditorLexicalCursor.digit(unit) || unit == 46 && EditorLexicalCursor.digit(next)
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let stylesWords: Bool
        private var units: [UInt16] { cursor.units }

        mutating func read() throws {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                switch unit {
                case 35:
                    while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
                    try cursor.emit(start, .comment)
                case 34, 39, 96:
                    try quoted(unit, at: start)
                case 82, 114:
                    if try raw(at: start) { continue }
                    try identifier(at: start)
                case 37: // R's user-defined infix operators cannot cross a line.
                    var end = start + 1
                    while end < units.count, units[end] != 37, units[end] != 10, units[end] != 13 {
                        end += 1
                        try cursor.poll()
                    }
                    if cursor.at(end, 37) {
                        try cursor.advance(end + 1 - start)
                        try cursor.emit(start, .property)
                    } else { try cursor.advance() }
                case _ where number(unit, next: start + 1 < units.count ? units[start + 1] : 0):
                    try readNumber(at: start)
                case _ where word(unit):
                    try identifier(at: start)
                case 40, 41, 44, 59, 91, 92, 93, 123, 125:
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                default: try cursor.advance()
                }
            }
        }

        private mutating func identifier(at start: Int) throws {
            try cursor.advance()
            while cursor.index < units.count, word(units[cursor.index]) { try cursor.advance() }
            guard stylesWords, cursor.index - start <= 16 else { return }
            let value = String(decoding: units[start..<cursor.index], as: UTF16.self)
            if keywords.contains(value) { try cursor.emit(start, .keyword) }
            else if literals.contains(value) { try cursor.emit(start, .literal) }
        }

        private mutating func readNumber(at start: Int) throws {
            try digits()
            if cursor.at(cursor.index, 46) { try cursor.advance(); try digits() }
            if cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101) {
                try cursor.advance()
                if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
                let exponent = cursor.index
                try digits()
                guard exponent < cursor.index else { return }
            }
            if cursor.at(cursor.index, 76) || cursor.at(cursor.index, 105) { try cursor.advance() }
            if stylesWords, cursor.index == units.count || !word(units[cursor.index]) { try cursor.emit(start, .number) }
        }

        private mutating func digits() throws {
            while cursor.index < units.count, EditorLexicalCursor.digit(units[cursor.index]) { try cursor.advance() }
        }

        private mutating func quoted(_ quote: UInt16, at start: Int) throws {
            try cursor.advance()
            while cursor.index < units.count, !cursor.at(cursor.index, quote) {
                try cursor.advance(cursor.at(cursor.index, 92) && cursor.index + 1 < units.count ? 2 : 1)
            }
            if cursor.at(cursor.index, quote) { try cursor.advance() }
            try cursor.emit(start, .string)
        }

        private mutating func raw(at start: Int) throws -> Bool {
            guard start + 2 < units.count, units[start + 1] == 34 || units[start + 1] == 39 else { return false }
            var opening = start + 2
            while cursor.at(opening, 45) {
                opening += 1
                guard opening - start <= 66 else { throw EditorLexicalStop.tokenBudget }
                try cursor.poll()
            }
            guard opening < units.count else { return false }
            let end: UInt16
            switch units[opening] {
            case 40: end = 41
            case 91: end = 93
            case 123: end = 125
            default: return false
            }
            let dashes = opening - start - 2, quote = units[start + 1]
            try cursor.advance(opening + 1 - start)
            while cursor.index < units.count {
                let at = cursor.index, after = at + dashes + 1
                if cursor.at(at, end), cursor.at(after, quote), units[(at + 1)..<after].allSatisfy({ $0 == 45 }) {
                    try cursor.advance(after + 1 - at)
                    break
                }
                try cursor.advance()
            }
            try cursor.emit(start, .string)
            return true
        }
    }
}
