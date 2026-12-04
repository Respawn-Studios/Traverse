import Foundation

enum EditorSQLStatements {
    struct Statement: Sendable {
        let range: NSRange
        let line: Int
        let title: String
    }

    enum Report: Sendable {
        case statements([Statement], hasMore: Bool)
        case unavailable
    }

    private static let statementLimit = 128
    private static let clientCommands: Set<String> = ["copy", "declare", "delimiter", "go"]

    static func read(_ draft: String, cancelled: @Sendable () -> Bool) -> Report {
        guard draft.utf16.prefix(131_073).count <= 131_072, !cancelled(),
              case .tokens(let tokens) = TextSyntax.closedSQLTokens(draft, cancelled: cancelled) else { return .unavailable }
        let source = draft as NSString
        // Normalize bare CRs for line numbering without shifting selection offsets.
        let lines = EditorLineIndex(draft.replacingOccurrences(of: "\\r(?!\\n)", with: "\n", options: .regularExpression))
        var result: [Statement] = [], groups: [unichar] = []
        var start: Int?, end = 0, count = 0
        func finish(at end: Int) {
            guard let first = start, let line = lines.location(at: first)?.line else { return }
            count += 1
            if result.count < statementLimit {
                let lineEnd = NSMaxRange(source.lineRange(for: .init(location: first, length: 0)))
                let preview = source.substring(with: .init(location: first, length: min(end - first, lineEnd - first, 120)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(.init(range: .init(location: first, length: end - first), line: line, title: preview))
            }
            start = nil
        }
        for (index, token) in tokens.enumerated() where token.kind != .comment {
            if index.isMultiple(of: 128), cancelled() { return .unavailable }
            let offset = token.range.location
            if token.kind == .punctuation {
                switch source.character(at: offset) {
                case 40, 91:
                    guard groups.count < 64 else { return .unavailable }
                    groups.append(source.character(at: offset) == 40 ? 41 : 93)
                case 41, 93:
                    guard groups.popLast() == source.character(at: offset) else { return .unavailable }
                case 59 where groups.isEmpty:
                    finish(at: NSMaxRange(token.range))
                    continue
                case 35, 92, 96: return .unavailable // Dialect-specific comments, client commands, or quoted identifiers.
                default: break
                }
            } else if groups.isEmpty, [.keyword, .property, .function].contains(token.kind), token.range.length <= 32 {
                let word = source.substring(with: token.range).lowercased()
                if word == "begin" || word == "standard_conforming_strings"
                    || start == nil && clientCommands.contains(word)
                    || word == "go" && source.lineRange(for: token.range).location == offset {
                    // A procedural block or client directive can change where semicolons terminate commands.
                    return .unavailable
                }
            }
            if start == nil { start = offset }
            end = NSMaxRange(token.range)
        }
        guard groups.isEmpty, !cancelled() else { return .unavailable }
        finish(at: end)
        return .statements(result, hasMore: count > result.count)
    }
}

/// Navigation for common CREATE headers in the captured draft. The SQL lexer
/// keeps strings, quoted identifiers and comments opaque to statement matching.
enum EditorSQLOutline {
    private static let modifiers: Set<String> = ["temp", "temporary", "unlogged", "unique"]

    private struct Header {
        let source: NSString
        let tokens: [TextSyntaxToken]
        var index: Int

        var next: TextSyntaxToken? { tokens.indices.contains(index) ? tokens[index] : nil }

        mutating func advance() {
            index += 1
            while next?.kind == .comment { index += 1 }
        }

        var keyword: String? {
            guard let next, next.kind == .keyword, next.range.length <= 16 else { return nil }
            return source.substring(with: next.range).lowercased()
        }

        mutating func take(_ word: String) -> Bool {
            guard keyword == word else { return false }
            advance()
            return true
        }

        mutating func takeName() -> String? {
            guard let next, [.property, .function].contains(next.kind), (1...180).contains(next.range.length) else { return nil }
            let name = source.substring(with: next.range)
            if name.hasPrefix("\"") && (name.utf16.count <= 2 || !name.hasSuffix("\"")) { return nil }
            advance()
            return name
        }

        mutating func definition(lines: EditorLineIndex) -> EditorDocumentOutline.Entry? {
            guard take("create") else { return nil }
            if take("or"), !take("replace") { return nil }
            if let keyword, EditorSQLOutline.modifiers.contains(keyword) { advance() }
            if take("materialized"), keyword != "view" { return nil }
            let kind: EditorDocumentOutline.Entry.Kind
            switch keyword {
            case "function", "procedure": kind = .function
            case "index", "schema", "table", "type", "view": kind = .type
            default: return nil
            }
            let indexDeclaration = keyword == "index"
            advance()
            if indexDeclaration { _ = take("concurrently") }
            if take("if") {
                guard take("not"), take("exists") else { return nil }
            }
            guard let offset = next?.range.location, let line = lines.location(at: offset)?.line,
                  var name = takeName() else { return nil }
            var components = 1
            while let dot = next, dot.kind == .punctuation, source.character(at: dot.range.location) == 46 {
                advance()
                guard components < 3, let part = takeName() else { return nil }
                name += "." + part
                components += 1
            }
            guard name.utf16.count <= 180 else { return nil }
            return .init(title: name, line: line, offset: offset, depth: 0, kind: kind)
        }
    }

    static func read(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                     cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var groups: [UInt16] = []
        var atStatementStart = true
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            if token.kind == .comment { continue }
            if atStatementStart, token.kind == .keyword {
                var header = Header(source: source, tokens: tokens, index: index)
                if let entry = header.definition(lines: lines) {
                    guard entries.count < EditorDocumentOutline.maximumEntries else { return .init(availability: .limited, entries: entries) }
                    entries.append(entry)
                }
            }
            atStatementStart = false
            guard token.kind == .punctuation else { continue }
            let unit = source.character(at: token.range.location)
            switch unit {
            case 40, 91:
                guard groups.count < 64 else { return .init(availability: .limited, entries: entries) }
                groups.append(unit == 40 ? 41 : 93)
            case 41, 93:
                guard groups.popLast() == unit else { return .init(availability: .limited, entries: entries) }
            case 59: atStatementStart = groups.isEmpty
            default: break
            }
        }
        guard !cancelled() else { return .init(availability: .limited, entries: []) }
        return .init(availability: .ready, entries: entries)
    }
}

/// A limited navigation pass for direct CTE references in one WITH statement.
/// It reads the draft without consulting a database.
enum EditorSQLCTENavigation {
    private static let queryStarts: Set<String> = ["select", "values", "insert", "update", "delete"]

    private struct Statement {
        let tokens: [TextSyntaxToken]
        let source: NSString
        let range: Range<Int>
        let depthAtReference: Int
        let groups: [Int: Int]

        init?(tokens: [TextSyntaxToken], source: NSString, reference: Int, cancelled: () -> Bool) {
            var start = 0, end = tokens.count, depth: Int?, opaqueIdentifier = false
            var open: [Int] = [], groups: [Int: Int] = [:]
            for (index, token) in tokens.enumerated() {
                if index.isMultiple(of: 128), cancelled() { return nil }
                if index == reference { depth = open.count }
                guard token.kind == .punctuation else { continue }
                switch source.character(at: token.range.location) {
                case 40:
                    guard open.count < 64 else { return nil }
                    open.append(index)
                case 41:
                    guard let match = open.popLast() else { return nil }
                    groups[match] = index
                case 59 where open.isEmpty:
                    if depth != nil { end = index; break }
                    start = index + 1
                    groups.removeAll(keepingCapacity: true)
                    opaqueIdentifier = false
                case 91, 93, 96:
                    // Bracket and backtick quoting vary by SQL dialect.
                    opaqueIdentifier = true
                default: break
                }
                if end != tokens.count { break }
            }
            guard !opaqueIdentifier, open.isEmpty, let depth, depth <= 1, (start..<end).contains(reference) else { return nil }
            self.tokens = tokens
            self.source = source
            self.range = start..<end
            self.depthAtReference = depth
            self.groups = groups
        }

        func keyword(_ index: Int) -> String? {
            guard range.contains(index), tokens[index].kind == .keyword, tokens[index].range.length <= 16 else { return nil }
            return source.substring(with: tokens[index].range).lowercased()
        }

        func punctuation(_ index: Int, _ unit: UInt16) -> Bool {
            range.contains(index) && tokens[index].kind == .punctuation && source.character(at: tokens[index].range.location) == unit
        }

        func identifier(_ index: Int) -> Identifier? {
            guard range.contains(index) else { return nil }
            return Identifier(source, at: tokens[index])
        }

        func readsCTE(at index: Int, queryStart: Int, binding: Binding) -> Bool {
            switch keyword(index - 1) {
            case "from":
                return keyword(queryStart) != "delete"
            case "join":
                return true
            case "using":
                let producer = keyword(binding.body.lowerBound)
                return (producer == "select" || producer == "values")
                    && isDeleteUsing(index - 1, queryStart: queryStart)
            default:
                return false
            }
        }

        private func isDeleteUsing(_ clause: Int, queryStart: Int) -> Bool {
            // Match only the first USING source after a simple DELETE target.
            guard keyword(queryStart) == "delete", keyword(queryStart + 1) == "from",
                  let table = identifier(queryStart + 2), table.spelling.lowercased() != "only" else { return false }
            var end = queryStart + 3
            if punctuation(end, 46) {
                guard identifier(end + 1) != nil else { return false }
                end += 2
            }
            if keyword(end) == "as" {
                guard identifier(end + 1) != nil else { return false }
                end += 2
            }
            return end == clause
        }

        func declarations() -> (bindings: [Binding], main: Int, recursive: Bool)? {
            var position = range.lowerBound
            guard keyword(position) == "with" else { return nil }
            position += 1
            let recursive = keyword(position) == "recursive"
            if recursive { position += 1 }
            var names = Set<Data>(), bindings: [Binding] = []
            repeat {
                guard bindings.count < 32, let name = identifier(position), names.insert(name.folded).inserted else { return nil }
                let spelling = tokens[position].range
                position += 1
                if let lastColumn = groups[position] {
                    var column = position + 1
                    guard column < lastColumn else { return nil }
                    while column < lastColumn {
                        guard identifier(column) != nil else { return nil }
                        column += 1
                        if column == lastColumn { break }
                        guard punctuation(column, 44), column + 1 < lastColumn else { return nil }
                        column += 1
                    }
                    position = lastColumn + 1
                }
                guard keyword(position) == "as" else { return nil }
                position += 1
                if keyword(position) == "not" {
                    position += 1
                    guard keyword(position) == "materialized" else { return nil }
                }
                if keyword(position) == "materialized" { position += 1 }
                guard let close = groups[position], position + 2 < close, let query = keyword(position + 1), queryStarts.contains(query)
                else { return nil }
                bindings.append(.init(name: name, spelling: spelling, body: (position + 1)..<close))
                position = close + 1
                if !punctuation(position, 44) { break }
                position += 1
            } while true
            guard let query = keyword(position), queryStarts.contains(query) else { return nil }
            return (bindings, position, recursive)
        }
    }

    private struct Identifier {
        let key: Data
        let folded: Data
        let spelling: String

        init?(_ source: NSString, at token: TextSyntaxToken) {
            guard [.property, .function].contains(token.kind), (1...128).contains(token.range.length) else { return nil }
            let spelling = source.substring(with: token.range)
            let value: String
            if spelling.hasPrefix("\"") {
                guard spelling.hasSuffix("\""), spelling.count >= 3 else { return nil }
                value = String(spelling.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
                guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            } else {
                func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 }
                guard let first = spelling.utf8.first, letter(first),
                      spelling.utf8.dropFirst().allSatisfy({ letter($0) || (48...57).contains($0) || $0 == 36 }) else { return nil }
                value = spelling.lowercased()
            }
            guard (1...63).contains(value.utf8.count) else { return nil }
            self.key = Data(value.utf8)
            self.folded = Data(value.lowercased().utf8)
            self.spelling = spelling
        }
    }

    private struct Binding {
        let name: Identifier
        let spelling: NSRange
        let body: Range<Int>
    }

    static func declaration(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard !cancelled(), draft.utf8.count <= EditorDocumentPreview.maximumBytes,
              case .tokens(let syntax) = TextSyntax.color(draft, language: .sql, cancelled: cancelled) else {
            return .unavailable("Traverse couldn’t check this SQL draft. Navigation supports up to 128 KiB.")
        }
        let tokens = syntax.filter { $0.kind != .comment }, source = draft as NSString
        let missing = EditorDraftReferenceResult.unavailable("Place the insertion point on a direct reference to a CTE.")
        guard let index = tokens.firstIndex(where: { caret >= $0.range.location && caret <= NSMaxRange($0.range) }),
              let name = Identifier(source, at: tokens[index]),
              let statement = Statement(tokens: tokens, source: source, reference: index, cancelled: cancelled),
              let clause = statement.keyword(index - 1), clause == "from" || clause == "join" || clause == "using",
              statement.keyword(index - 2) != "distinct", !statement.punctuation(index + 1, 46),
              !statement.punctuation(index + 1, 40),
              let catalog = statement.declarations(), let target = catalog.bindings.firstIndex(where: { $0.name.key == name.key }) else { return missing }
        let queryStart: Int
        if index < catalog.main {
            guard statement.depthAtReference == 1, let owner = catalog.bindings.firstIndex(where: { $0.body.contains(index) }),
                  target < owner || target == owner && catalog.recursive else { return missing }
            queryStart = catalog.bindings[owner].body.lowerBound
        } else {
            guard statement.depthAtReference == 0 else { return missing }
            queryStart = catalog.main
        }
        let binding = catalog.bindings[target]
        guard statement.readsCTE(at: index, queryStart: queryStart, binding: binding), !cancelled() else { return missing }
        return .locations([binding.spelling], named: name.spelling, in: draft)
    }
}
