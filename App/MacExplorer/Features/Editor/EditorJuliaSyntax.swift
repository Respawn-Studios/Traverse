import Foundation

/// Lexical presentation and named blocks in the open buffer. Interpolations are inert.
enum EditorJuliaSyntax {
    private static let blockWords: Set<String> = [
        "baremodule", "begin", "do", "for", "function", "if", "let", "macro", "module", "quote", "struct", "try", "while",
    ]
    private static let keywords = blockWords.union([
        "abstract", "break", "catch", "const", "continue", "else", "elseif", "end", "export", "finally", "global",
        "import", "in", "local", "mutable", "outer", "primitive", "public", "return", "type", "using", "where",
    ])
    private static let literals: Set<String> = ["false", "true", "nothing", "missing", "Inf", "Inf32", "NaN", "NaN32"]
    private static let types: Set<String> = ["Any", "Array", "Bool", "Char", "Dict", "Float16", "Float32", "Float64",
        "Int", "Int8", "Int16", "Int32", "Int64", "Int128", "Nothing", "Number", "Real", "Set", "String", "Tuple",
        "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "UInt128", "Vector"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scan = Scanner(cursor: .init(units, cancelled: cancelled), stylesWords: stylesWords)
            do {
                try scan.read()
                return scan.cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch let stop as TextSyntaxResult.Fallback { return .plain(stop) }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ input: String, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        delimiters: EditorDelimiterWalk.Capture?, cancelled: @Sendable () -> Bool,
                        observingTopLevel: ((Int) -> Void)? = nil) -> EditorDocumentOutline {
        struct Block {
            let entry: EditorDocumentOutline.Entry?
            let headerLine: Int?
            let quotesCode: Bool
        }
        let source = input as NSString
        let pairs = Dictionary(uniqueKeysWithValues: (delimiters ?? EditorDelimiterWalk.capture(in: input,
            syntax: .tokens(tokens), language: .julia, cancelled: cancelled))?.pairs.map { ($0.opening, $0.closing) } ?? [])
        var brackets: [UInt16] = [], blocks: [Block] = []
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var expressionBodies: [Int: (entry: EditorDocumentOutline.Entry, headerLine: Int)] = [:]
        var limited = false

        func horizontalEnd(_ start: Int, limit: Int) -> Int {
            var end = start
            while end < limit, EditorLexicalCursor.horizontal(source.character(at: end)) { end += 1 }
            return end
        }
        func name(at start: Int, limit: Int) -> NSRange? {
            guard start < limit, nameStart(source.character(at: start)) else { return nil }
            var end = start + 1
            while end < limit, namePart(source.character(at: end)) { end += 1 }
            guard end < limit || end == source.length else { return nil }
            let range = NSRange(location: start, length: end - start)
            return keywords.contains(source.substring(with: range)) ? nil : range
        }
        func afterTypeWord(at start: Int, limit: Int) -> Int? {
            let type = horizontalEnd(start, limit: limit)
            guard type + 5 <= limit, source.substring(with: .init(location: type, length: 4)) == "type",
                  EditorLexicalCursor.horizontal(source.character(at: type + 4)) else { return nil }
            return type + 4
        }
        func namedEntry(_ symbol: NSRange, line: Int, kind: EditorDocumentOutline.Entry.Kind,
                        parameters: Int? = nil) -> EditorDocumentOutline.Entry {
            .init(title: source.substring(with: symbol), line: line, offset: symbol.location,
                  depth: blocks.reduce(0) { $0 + ($1.entry == nil ? 0 : 1) }, kind: kind,
                  signatureLine: parameters == nil ? nil : line, parametersOffset: parameters)
        }
        func declaration(after token: TextSyntaxToken, word: String) -> (EditorDocumentOutline.Entry?, Int?) {
            let callable = word == "function" || word == "macro"
            let typeIntroducer = word == "abstract" || word == "primitive"
            guard callable || typeIntroducer || ["module", "baremodule", "struct"].contains(word),
                  !blocks.contains(where: \.quotesCode), entries.count < EditorDocumentOutline.maximumEntries else {
                return (nil, nil)
            }
            let after = NSMaxRange(token.range)
            let limit = min(source.length, after + EditorDocumentOutline.maximumTitleUnits + 32)
            var start = horizontalEnd(after, limit: limit)
            if typeIntroducer {
                guard let type = afterTypeWord(at: start, limit: limit) else { return (nil, nil) }
                start = horizontalEnd(type, limit: limit)
            }
            guard start > after, let symbol = name(at: start, limit: limit),
                  symbol.length <= EditorDocumentOutline.maximumTitleUnits,
                  let location = lines.location(at: symbol.location) else { return (nil, nil) }
            let suffix = horizontalEnd(NSMaxRange(symbol), limit: limit)
            var parameters: Int?
            var headerLine: Int? = location.line
            if callable {
                guard suffix < source.length, source.character(at: suffix) == 40 else { return (nil, nil) }
                parameters = suffix
                headerLine = pairs[suffix].flatMap { lines.location(at: $0)?.line }
            }
            let entry = namedEntry(symbol, line: location.line, kind: callable ? .function : .type, parameters: parameters)
            return (entry, headerLine)
        }

        func expressionMethod(_ token: TextSyntaxToken) -> (entry: EditorDocumentOutline.Entry, body: Int, header: Int)? {
            let symbol = token.range, parameters = NSMaxRange(symbol)
            guard let position = lines.location(at: symbol.location),
                  horizontalEnd(symbol.location + 1 - position.column, limit: symbol.location) == symbol.location,
                  let close = pairs[parameters], let end = lines.location(at: close),
                  let line = lines.contentRange(at: end.line - 1) else { return nil }
            let limit = NSMaxRange(line), signatureLimit = min(limit, close + 512)
            var cursor = horizontalEnd(close + 1, limit: signatureLimit)
            if cursor + 2 < signatureLimit, source.character(at: cursor) == 58, source.character(at: cursor + 1) == 58 {
                let start = horizontalEnd(cursor + 2, limit: signatureLimit)
                guard let type = name(at: start, limit: signatureLimit) else { return nil }
                cursor = NSMaxRange(type)
                if cursor < signatureLimit, source.character(at: cursor) == 123 {
                    guard let end = pairs[cursor], end < signatureLimit else { return nil }
                    cursor = end + 1
                }
                cursor = horizontalEnd(cursor, limit: signatureLimit)
            }
            while cursor + 5 < signatureLimit, source.substring(with: .init(location: cursor, length: 5)) == "where",
                  EditorLexicalCursor.horizontal(source.character(at: cursor + 5)) {
                let start = horizontalEnd(cursor + 5, limit: signatureLimit)
                guard start < signatureLimit else { return nil }
                if source.character(at: start) == 123 {
                    guard let end = pairs[start], end < signatureLimit else { return nil }
                    cursor = end + 1
                } else {
                    guard let name = name(at: start, limit: signatureLimit) else { return nil }
                    cursor = NSMaxRange(name)
                }
                cursor = horizontalEnd(cursor, limit: signatureLimit)
            }
            guard cursor < signatureLimit, source.character(at: cursor) == 61,
                  cursor + 1 == limit || ![61, 62].contains(source.character(at: cursor + 1)) else { return nil }
            let body = horizontalEnd(cursor + 1, limit: limit)
            return (namedEntry(symbol, line: position.line, kind: .function, parameters: parameters), body, end.line)
        }

        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            if brackets.isEmpty, blocks.isEmpty { observingTopLevel?(token.range.location) }
            if token.kind == .punctuation && token.range.length == 1 {
                switch source.character(at: token.range.location) {
                case 40, 91, 123:
                    if brackets.count == 256 { limited = true; break }
                    let open = source.character(at: token.range.location)
                    brackets.append(open == 40 ? 41 : open == 91 ? 93 : 125)
                case 41, 93, 125:
                    if brackets.popLast() != source.character(at: token.range.location) { limited = true }
                default: break
                }
                if limited { break }
            }
            // Index endpoints, comprehensions and quoted expressions own their keywords.
            guard brackets.isEmpty else { continue }
            if token.kind == .function, !blocks.contains(where: \.quotesCode), let method = expressionMethod(token) {
                guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; break }
                entries.append(method.entry)
                expressionBodies[method.body] = (method.entry, method.header)
            }
            guard token.kind == .keyword else { continue }
            let word = source.substring(with: token.range)
            if word == "end" {
                guard let block = blocks.popLast(), let entry = block.entry else { continue }
                let location = lines.location(at: token.range.location)
                let closesOnOwnLine = location.map {
                    horizontalEnd(token.range.location + 1 - $0.column, limit: token.range.location) == token.range.location
                } ?? false
                scopes.append(.init(entry: entry, end: NSMaxRange(token.range),
                    contentStartsAfterLine: closesOnOwnLine ? block.headerLine : nil))
            } else if blockWords.contains(word) || word == "abstract" || word == "primitive" {
                let after = NSMaxRange(token.range)
                if (word == "abstract" || word == "primitive"),
                   afterTypeWord(at: after, limit: min(source.length, after + 32)) == nil { continue }
                guard blocks.count < 256 else { limited = true; break }
                if let method = expressionBodies.removeValue(forKey: token.range.location),
                   ["begin", "let", "if", "try", "quote"].contains(word) {
                    blocks.append(.init(entry: method.entry, headerLine: method.headerLine, quotesCode: word == "quote"))
                } else {
                    let (entry, header) = declaration(after: token, word: word)
                    if let entry {
                        if blocks.isEmpty { observingTopLevel?(entry.offset) }
                        entries.append(entry)
                    }
                    else if entries.count >= EditorDocumentOutline.maximumEntries { limited = true; break }
                    blocks.append(.init(entry: entry, headerLine: header, quotesCode: word == "quote"))
                }
            }
        }
        if cancelled() { return .init(availability: .limited, entries: []) }
        return .init(availability: limited ? .limited : .ready, entries: entries,
            scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
    }

    static func areTopLevel(_ offsets: Set<Int>, in text: String, tokens: [TextSyntaxToken], cancelled: @Sendable () -> Bool) -> Bool {
        var pending = offsets
        let inspection = outline(text, lines: .init(text), tokens: tokens, delimiters: nil, cancelled: cancelled) {
            pending.remove($0)
        }
        return inspection.availability == .ready && pending.isEmpty
    }

    static func directCallName(before opener: Int, in source: NSString) -> String? {
        var start = opener
        while start > 0, opener - start < 180, namePart(source.character(at: start - 1)) { start -= 1 }
        guard start < opener, nameStart(source.character(at: start)),
              start == 0 || !namePart(source.character(at: start - 1)) else { return nil }
        var prior = start
        while prior > 0, EditorLexicalCursor.horizontal(source.character(at: prior - 1)) { prior -= 1 }
        guard prior == 0 || ![36, 46, 58, 64].contains(source.character(at: prior - 1)) else { return nil }
        let name = source.substring(with: .init(location: start, length: opener - start))
        return keywords.contains(name) ? nil : name
    }

    /// There is no type dispatch. Within a known signature, only preceding
    /// positional arguments and exact keyword spellings can select a parameter.
    static func callParameter(formals: [String], keywordFormal: Int?, arguments: [String], keywordArgument: Int?, active: Int) -> String? {
        guard arguments.indices.contains(active) else { return nil }
        let positionalLimit = keywordFormal ?? formals.count
        var positional = Array(formals.prefix(positionalLimit)), named = Array(formals.dropFirst(positionalLimit))
        if positional == [""] || keywordFormal == nil && positional.last == "" { positional.removeLast() }
        if named.last == "" { named.removeLast() }
        guard !positional.contains(""), !named.contains("") else { return nil }

        func identifier(_ value: Substring) -> String? {
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let start = name.utf16.first, nameStart(start), name.utf16.allSatisfy(namePart),
                  !keywords.contains(name) else { return nil }
            return name
        }
        func explicitLabel(_ text: String) -> String? {
            guard let separator = text.firstIndex(of: "="), let name = identifier(text[..<separator]),
                  text.index(after: separator) == text.endIndex || !["=", ">"].contains(text[text.index(after: separator)]) else { return nil }
            return name
        }
        var seen = Set<Data>(), position = 0, activePosition: Int?, activeName: String?
        for (index, argument) in arguments.enumerated() {
            guard !argument.hasSuffix("...") else { return nil }
            let keyword = keywordArgument.map { index >= $0 } == true
            if argument.isEmpty {
                if index == active && !keyword { activePosition = position }
                continue
            }
            if let name = explicitLabel(argument) ?? (keyword ? identifier(argument[...]) : nil) {
                guard seen.insert(Data(name.utf8)).inserted else { return nil }
                if index == active { activeName = name }
            } else if keyword { return nil }
            else {
                if index == active { activePosition = position }
                position += 1
            }
        }
        if let activeName {
            let matching = named.filter { parameter in
                let name = identifier(parameter.prefix { $0 != ":" && $0 != "=" })
                return name?.utf8.elementsEqual(activeName.utf8) == true
            }
            return matching.count == 1 ? matching[0] : nil
        }
        guard let activePosition, positional.indices.contains(activePosition),
              !positional.prefix(activePosition + 1).contains(where: {
                  $0.hasSuffix("...") || $0.range(of: #"::\s*(?:Core\.)?Vararg\b"#, options: .regularExpression) != nil
              }) else { return nil }
        return positional[activePosition]
    }

    static func requiredArgumentNames(_ formals: [String], keywordStart: Int?, defaulted: Set<Int>)
        -> (positional: [String], named: [String])? {
        let boundary = keywordStart ?? formals.count
        var seen = Set<String>()
        var positional: [String] = [], named: [String] = []
        var optionalPosition = false, variadicPosition = false
        for (index, formal) in formals.enumerated() {
            if formal.isEmpty, index == formals.count - 1 || index == 0 && boundary == 1 { continue }
            let name = formal.prefix { $0.utf16.allSatisfy(namePart) }
            guard let initial = name.utf16.first, nameStart(initial),
                  !keywords.contains(String(name)), !literals.contains(String(name)),
                  !name.allSatisfy({ $0 == "_" }), seen.insert(String(name)).inserted else { return nil }
            let suffix = formal[name.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            let declaration = suffix.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let hasDefault = defaulted.contains(index)
            guard hasDefault == (declaration.count == 2), !hasDefault || declaration[1].contains(where: { !$0.isWhitespace })
            else { return nil }
            let spelling = (declaration.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let annotation = spelling.hasPrefix("::") ? spelling.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let variadic = spelling == "..." || annotation.hasSuffix("...")
                || annotation.range(of: #"^(Core\.)?Vararg\b"#, options: .regularExpression) != nil
            guard spelling.isEmpty || spelling == "..." || !annotation.isEmpty else { return nil }
            if index >= boundary {
                if variadic {
                    guard spelling == "...", !hasDefault, index == formals.count - 1
                        || index == formals.count - 2 && formals.last == "" else { return nil }
                } else if !hasDefault { named.append(String(name)) }
            } else {
                guard !variadicPosition, !variadic || !hasDefault else { return nil }
                variadicPosition = variadic
                if hasDefault { optionalPosition = true }
                else if !variadic {
                    guard !optionalPosition else { return nil }
                    positional.append(String(name))
                }
            }
        }
        return (positional, named)
    }

    private static func nameStart(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit)
            || unit >= 128 && Unicode.Scalar(unit).map(CharacterSet.letters.contains) == true
    }

    private static func namePart(_ unit: UInt16) -> Bool {
        nameStart(unit) || EditorLexicalCursor.digit(unit) || unit == 33
            || unit >= 128 && Unicode.Scalar(unit).map(CharacterSet.nonBaseCharacters.contains) == true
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
                    try comment()
                    try cursor.emit(start, .comment)
                case _ where unit == 34 || unit == 96 || unit == 39 && isCharacterQuote(at: start):
                    try quoted(nesting: 0)
                    try cursor.emit(start, .string)
                case _ where EditorLexicalCursor.digit(unit) || unit == 46 && digit(at: start + 1, base: 10):
                    try number()
                    if stylesWords { try cursor.emit(start, .number) }
                case _ where nameStart(unit):
                    try word(at: start)
                case 40, 41, 44, 59, 91, 93, 123, 125:
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                default: try cursor.advance()
                }
            }
        }

        private func isCharacterQuote(at index: Int) -> Bool {
            guard index > 0 else { return true }
            let before = units[index - 1]
            return !namePart(before) && ![34, 39, 41, 46, 93, 96, 125].contains(before)
        }

        private mutating func comment() throws {
            if cursor.at(cursor.index + 1, 61) {
                var depth = 1
                try cursor.advance(2)
                while cursor.index < units.count, depth > 0 {
                    let start = cursor.index
                    if cursor.at(start, 35), cursor.at(start + 1, 61) {
                        guard depth < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                        depth += 1
                        try cursor.advance(2)
                    } else if cursor.at(start, 61), cursor.at(start + 1, 35) {
                        depth -= 1
                        try cursor.advance(2)
                    } else { try cursor.advance() }
                }
            } else {
                while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
            }
        }

        private mutating func quoted(nesting: Int) throws {
            guard nesting < 64 else { throw TextSyntaxResult.Fallback.stringNesting }
            let start = cursor.index, mark = units[start]
            let long = mark != 39 && cursor.at(start + 1, mark) && cursor.at(start + 2, mark)
            let interpolates = mark != 39 && (start == 0 || !namePart(units[start - 1]))
            try cursor.advance(long ? 3 : 1)
            while cursor.index < units.count {
                let next = cursor.index, unit = units[next]
                if unit == mark, !long || cursor.at(next + 1, mark) && cursor.at(next + 2, mark) {
                    try cursor.advance(long ? 3 : 1)
                    return
                }
                if mark == 39 && (unit == 10 || unit == 13) { return }
                if unit == 92 {
                    try cursor.advance(min(2, units.count - next))
                } else if interpolates, unit == 36, cursor.at(next + 1, 40) {
                    try cursor.advance(2)
                    try interpolation(nesting: nesting + 1)
                } else { try cursor.advance() }
            }
        }

        private mutating func interpolation(nesting: Int) throws {
            var depth = 1
            while cursor.index < units.count, depth > 0 {
                let next = cursor.index
                let unit = units[next]
                switch unit {
                case _ where unit == 34 || unit == 96 || unit == 39 && isCharacterQuote(at: next):
                    try quoted(nesting: nesting)
                case 35: try comment()
                case 40:
                    guard depth < 256 else { throw TextSyntaxResult.Fallback.stringNesting }
                    depth += 1
                    try cursor.advance()
                case 41:
                    depth -= 1
                    try cursor.advance()
                default: try cursor.advance()
                }
            }
        }

        private mutating func word(at start: Int) throws {
            try cursor.advance()
            while cursor.index < units.count, namePart(units[cursor.index]),
                  !cursor.at(cursor.index, 33) || !cursor.at(cursor.index + 1, 61) { try cursor.advance() }
            guard stylesWords, cursor.index - start <= 64 else { return }
            let text = String(decoding: units[start..<cursor.index], as: UTF16.self)
            if start > 0, [46, 58, 64].contains(units[start - 1]) {
                if units[start - 1] != 46 { try cursor.emit(start, .property) }
            } else if keywords.contains(text) { try cursor.emit(start, .keyword) }
            else if literals.contains(text) { try cursor.emit(start, .literal) }
            else if types.contains(text) { try cursor.emit(start, .type) }
            else if cursor.at(cursor.index, 40) { try cursor.emit(start, .function) }
        }

        private func digit(at index: Int, base: Int) -> Bool {
            guard units.indices.contains(index) else { return false }
            let unit = units[index]
            if unit >= 48 && unit < 48 + base && unit <= 57 { return true }
            return base == 16 && ((65...70).contains(unit) || (97...102).contains(unit))
        }

        private mutating func digits(base: Int) throws {
            while digit(at: cursor.index, base: base) {
                try cursor.advance()
                if cursor.at(cursor.index, 95), digit(at: cursor.index + 1, base: base) { try cursor.advance() }
            }
        }

        private mutating func number() throws {
            let start = cursor.index
            var base = 10
            if cursor.at(start, 48), start + 2 < units.count {
                switch units[start + 1] {
                case 120: base = 16
                case 111: base = 8
                case 98: base = 2
                default: break
                }
                if base != 10, digit(at: start + 2, base: base) { try cursor.advance(2) }
                else { base = 10 }
            }
            try digits(base: base)
            if (base == 10 || base == 16), cursor.at(cursor.index, 46), digit(at: cursor.index + 1, base: base) {
                try cursor.advance()
                try digits(base: base)
            }
            let end = cursor.index
            if end < units.count, (base == 10 && [69, 101, 102].contains(units[end])
                || base == 16 && [80, 112].contains(units[end])) {
                let sign = cursor.at(end + 1, 43) || cursor.at(end + 1, 45)
                if digit(at: end + (sign ? 2 : 1), base: 10) {
                    try cursor.advance(sign ? 2 : 1)
                    try digits(base: 10)
                }
            }
        }
    }
}
