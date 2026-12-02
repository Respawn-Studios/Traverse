import Foundation

/// Presentation only. Nushell interpolation and raw strings own their complete
/// source ranges so their contents cannot open an outline or folding region.
enum EditorNushellSyntax {
    private enum Declaration: String {
        case def, extern, module, alias, type

        var kind: EditorDocumentOutline.Entry.Kind {
            switch self {
            case .def, .extern, .alias: .function
            case .module, .type: .type
            }
        }
    }

    private static let keywords: Set<String> = ["alias", "break", "catch", "const", "continue", "def", "else",
        "export", "extern", "for", "hide", "if", "in", "let", "loop", "match", "module", "mut", "return", "source",
        "try", "type", "use", "while"]
    private static let literals: Set<String> = ["true", "false", "null"]

    static func color(_ text: String, stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancel in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancel), stylesWords: stylesWords)
            do {
                try scanner.read()
                return scanner.cursor.finish()
            }
            catch let stop as EditorLexicalStop { return stop.result }
            catch let reason as TextSyntaxResult.Fallback { return .plain(reason) }
            catch { return .plain(.cancelled) }
        }
    }

    static func outline(_ text: String, tokens: [TextSyntaxToken], lines: EditorLineIndex,
                        delimiters: EditorDelimiterWalk.Capture, cancelled: () -> Bool) -> EditorDocumentOutline {
        let source = text as NSString
        let pairs = Dictionary(uniqueKeysWithValues: delimiters.pairs.map { ($0.opening, $0) })
        var parser = Outline(source: source, lines: lines, pairs: pairs)
        var containers: [(offset: Int, closing: UInt16)] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 256), cancelled() { return .init(availability: .limited, entries: []) }
            if token.kind == .punctuation, token.range.length == 1 {
                let offset = token.range.location
                switch source.character(at: offset) {
                case 40: containers.append((offset, 41))
                case 91: containers.append((offset, 93))
                case 123: containers.append((offset, 125))
                case let closing where closing == 41 || closing == 93 || closing == 125:
                    guard containers.popLast()?.closing == closing else {
                        return .init(availability: .limited, entries: parser.entries, scopes: parser.scopes)
                    }
                default: break
                }
                continue
            }
            guard token.kind == .keyword,
                  let declaration = Declaration(rawValue: source.substring(with: token.range)) else { continue }
            if parser.entries.count == EditorDocumentOutline.maximumEntries {
                return .init(availability: .limited, entries: parser.entries, scopes: parser.scopes)
            }
            parser.record(declaration, at: token.range, in: containers.last?.offset)
        }
        return .init(availability: containers.isEmpty ? .ready : .limited, entries: parser.entries, scopes: parser.scopes)
    }

    private struct Outline {
        let source: NSString
        let lines: EditorLineIndex
        let pairs: [Int: EditorDelimiterWalk.Pair]
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        private var bodies: [Int: Int] = [:]

        init(source: NSString, lines: EditorLineIndex, pairs: [Int: EditorDelimiterWalk.Pair]) {
            self.source = source
            self.lines = lines
            self.pairs = pairs
        }

        mutating func record(_ declaration: Declaration, at token: NSRange, in enclosing: Int?) {
            let offset = token.location
            let depth: Int
            if let enclosing {
                guard let enclosingDepth = bodies[enclosing] else { return }
                depth = enclosingDepth + 1
            } else { depth = 0 }
            guard let location = lines.location(at: offset) else { return }
            let lineStart = offset + 1 - location.column
            let start = max(lineStart, enclosing.map { $0 + 1 } ?? lineStart)
            guard offset - start <= 192 else { return }
            let prefix = source.substring(with: .init(location: start, length: offset - start))
            let introducer = prefix.trimmingCharacters(in: .whitespaces)
            guard introducer.isEmpty || introducer == "export" else { return }
            let after = NSMaxRange(token)
            var first = skipSpace(after)
            guard first > after else { return }
            if declaration == .def || declaration == .extern {
                let flags = ["--env", "--wrapped"]
                for _ in flags {
                    guard let flag = flags.first(where: { hasWord($0, at: first) }) else { break }
                    first = skipSpace(first + flag.utf16.count)
                }
            }
            guard let name = readName(at: first) else { return }
            let suffix = skipSpace(name.end)
            var body: EditorDelimiterWalk.Pair?
            switch declaration {
            case .def, .extern:
                guard let parameters = pairs[suffix], parameters.openingUnit == 91 else { return }
                if declaration == .def {
                    body = commandBody(after: parameters.closing + 1)
                    guard body != nil else { return }
                }
            case .module:
                guard let block = pairs[suffix], block.openingUnit == 123 else { return }
                body = block
            case .alias, .type:
                guard unit(at: suffix) == 61, let value = unit(at: skipSpace(suffix + 1)),
                      !EditorLexicalCursor.white(value), value != 35 else { return }
            }
            let entry = EditorDocumentOutline.Entry(title: name.text, line: location.line, offset: first, depth: depth,
                kind: declaration.kind, bodyOpening: body?.opening)
            entries.append(entry)
            if let body {
                bodies[body.opening] = depth
                scopes.append(.init(entry: entry, end: body.closing + 1, openingOffset: body.opening))
            }
        }

        private func commandBody(after parameters: Int) -> EditorDelimiterWalk.Pair? {
            var position = skipSpace(parameters)
            if unit(at: position) == 58 {
                position = skipSpace(position + 1)
                if let signature = pairs[position], signature.openingUnit == 91 {
                    position = skipSpace(signature.closing + 1)
                } else {
                    let end = min(source.length, position + 512)
                    while position < end, let unit = unit(at: position), Self.signatureUnit(unit) { position += 1 }
                }
            }
            return pairs[position].flatMap { $0.openingUnit == 123 ? $0 : nil }
        }

        private static func signatureUnit(_ value: UInt16) -> Bool {
            EditorLexicalCursor.asciiIdentifierContinuation(value) || EditorLexicalCursor.horizontal(value)
                || [44, 45, 58, 60, 62, 63].contains(value)
        }

        private func readName(at start: Int) -> (text: String, end: Int)? {
            let quote = unit(at: start).flatMap { [34, 39, 96].contains($0) ? $0 : nil }
            let begin = quote == nil ? start : start + 1
            var end = begin
            while let next = unit(at: end), end - begin < EditorDocumentOutline.maximumTitleUnits,
                  EditorLexicalCursor.name(next) || EditorLexicalCursor.digit(next) || quote != nil && next == 32 { end += 1 }
            guard end > begin, quote == nil || unit(at: end) == quote else { return nil }
            let text = source.substring(with: .init(location: begin, length: end - begin))
            guard text == text.trimmingCharacters(in: .whitespaces), !text.contains("  "),
                  !EditorLexicalCursor.digit(source.character(at: begin)), !keywords.contains(text) else { return nil }
            return (text, quote == nil ? end : end + 1)
        }

        private func unit(at offset: Int) -> UInt16? { offset < source.length ? source.character(at: offset) : nil }

        private func skipSpace(_ start: Int) -> Int {
            var end = start
            while end - start < 256, let unit = unit(at: end), EditorLexicalCursor.horizontal(unit) { end += 1 }
            return end
        }

        private func hasWord(_ word: String, at offset: Int) -> Bool {
            let length = word.utf16.count
            return offset + length < source.length && EditorLexicalCursor.horizontal(source.character(at: offset + length))
                && source.substring(with: .init(location: offset, length: length)) == word
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let stylesWords: Bool

        mutating func read() throws {
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if EditorLexicalCursor.white(unit) { try cursor.advance() }
                else if unit == 35 { try comment(); try cursor.emit(start, .comment) }
                else if try readString(depth: 0) { try cursor.emit(start, .string) }
                else if Self.punctuation(unit) { try cursor.advance(); try cursor.emit(start, .punctuation) }
                else { try word() }
            }
        }

        private static func punctuation(_ unit: UInt16) -> Bool {
            switch unit {
            case 40, 41, 44, 58, 59, 60, 61, 62, 91, 93, 123, 124, 125: true
            default: false
            }
        }

        private static func quote(_ unit: UInt16) -> Bool { unit == 34 || unit == 39 || unit == 96 }

        private mutating func word() throws {
            let start = cursor.index
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                guard !Self.punctuation(unit), !Self.quote(unit), !EditorLexicalCursor.white(unit) else { break }
                try cursor.advance()
            }
            guard stylesWords, cursor.index - start <= 128 else { return }
            let value = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
            if EditorNushellSyntax.keywords.contains(value) { try cursor.emit(start, .keyword) }
            else if EditorNushellSyntax.literals.contains(value) { try cursor.emit(start, .literal) }
            else if value.hasPrefix("$"), value.utf16.count > 1 { try cursor.emit(start, .property) }
            else if try cursor.decimal(start, cursor.index) { try cursor.emit(start, .number) }
        }

        private mutating func comment() throws {
            while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
        }

        /// Consume a complete quoted word, including paired quotes from the same
        /// word and nested syntax inside the two interpolation forms.
        private mutating func readString(depth: Int) throws -> Bool {
            let start = cursor.index
            if cursor.at(start, 114), cursor.at(start + 1, 35) {
                var next = start + 1
                while cursor.at(next, 35) {
                    guard next - start <= 64 else { throw TextSyntaxResult.Fallback.stringNesting }
                    next += 1
                }
                if cursor.at(next, 39) {
                    try cursor.advance(next + 1 - start)
                    try raw(hashes: next - start - 1)
                    return true
                }
            }
            let interpolates = cursor.at(start, 36) && (cursor.at(start + 1, 34) || cursor.at(start + 1, 39))
            let quote = start + (interpolates ? 1 : 0)
            guard quote < cursor.units.count, Self.quote(cursor.units[quote]) else { return false }
            guard depth < 64 else { throw TextSyntaxResult.Fallback.stringNesting }
            let delimiter = cursor.units[quote]
            try cursor.advance(quote + 1 - start)
            var inside = true
            while cursor.index < cursor.units.count {
                let next = cursor.units[cursor.index]
                if !inside, EditorLexicalCursor.white(next) || Self.punctuation(next) { break }
                if next == delimiter {
                    inside.toggle()
                    try cursor.advance()
                } else if inside, delimiter == 34, next == 92 {
                    try cursor.advance(min(2, cursor.units.count - cursor.index))
                } else if inside, interpolates, next == 40 {
                    try interpolation(depth: depth + 1)
                } else { try cursor.advance() }
            }
            return true
        }

        private mutating func raw(hashes: Int) throws {
            while cursor.index < cursor.units.count {
                if cursor.at(cursor.index, 39) {
                    var found = 0
                    while found < hashes, cursor.at(cursor.index + 1 + found, 35) { found += 1 }
                    if found == hashes { try cursor.advance(hashes + 1); return }
                }
                try cursor.advance()
            }
        }

        private mutating func interpolation(depth: Int) throws {
            guard depth < 64 else { throw TextSyntaxResult.Fallback.stringNesting }
            try cursor.advance()
            var wordBoundary = true
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                if unit == 41 { try cursor.advance(); return }
                if unit == 40 { try interpolation(depth: depth + 1) }
                else if wordBoundary, unit == 35 { try comment(); continue }
                else if try !readString(depth: depth + 1) { try cursor.advance() }
                wordBoundary = EditorLexicalCursor.white(unit) || Self.punctuation(unit)
            }
        }
    }
}
