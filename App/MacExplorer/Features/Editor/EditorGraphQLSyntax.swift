import Foundation

enum EditorGraphQLSyntax {
    private static let operations: Set<String> = ["query", "mutation", "subscription", "fragment"]
    private static let types: Set<String> = ["schema", "scalar", "type", "interface", "union", "enum", "input", "directive"]
    private static let bodyDefinitions = operations.union(["schema", "type", "interface", "enum", "input"])
    private static let keywords = operations.union(types).union(["extend", "implements", "on", "repeatable"])
    private static let scalars: Set<String> = ["Int", "Float", "String", "Boolean", "ID"]
    private static let punctuators: Set<UInt16> = [33, 36, 38, 40, 41, 46, 58, 61, 64, 91, 93, 123, 124, 125]

    private static func nameStart(_ unit: UInt16) -> Bool {
        unit == 95 || (65...90).contains(unit) || (97...122).contains(unit)
    }

    private static func nameUnit(_ unit: UInt16) -> Bool { nameStart(unit) || EditorLexicalCursor.digit(unit) }

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    try cursor.advance()
                    switch unit {
                    case 35:
                        while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                            try cursor.advance()
                        }
                        try cursor.emit(start, .comment)
                    case 34:
                        try string(startingAt: start, cursor: &cursor)
                        try cursor.emit(start, .string)
                    case _ where nameStart(unit):
                        while cursor.index < units.count && nameUnit(units[cursor.index]) { try cursor.advance() }
                        if cursor.index - start <= 12 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            if keywords.contains(word) { try cursor.emit(start, .keyword) }
                            else if scalars.contains(word) { try cursor.emit(start, .type) }
                            else if ["true", "false", "null"].contains(word) { try cursor.emit(start, .literal) }
                        }
                    case 45, 48...57:
                        while cursor.index < units.count {
                            let next = units[cursor.index]
                            guard nameUnit(next) || next == 46 || next == 43 || next == 45 else { break }
                            try cursor.advance()
                        }
                        let integer = start + (unit == 45 ? 1 : 0)
                        let leadingZero = cursor.at(integer, 48) && integer + 1 < cursor.index
                            && EditorLexicalCursor.digit(units[integer + 1])
                        if !leadingZero, try cursor.decimal(start, cursor.index) { try cursor.emit(start, .number) }
                    case _ where punctuators.contains(unit): try cursor.emit(start, .punctuation)
                    default: break
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func string(startingAt start: Int, cursor: inout EditorLexicalCursor) throws {
        let block = tripleQuote(at: start, in: cursor)
        if block { try cursor.advance(2) }
        while cursor.index < cursor.units.count {
            let position = cursor.index
            if block {
                if cursor.at(position, 92), tripleQuote(at: position + 1, in: cursor) { try cursor.advance(4); continue }
                if tripleQuote(at: position, in: cursor) { try cursor.advance(3); return }
            } else {
                if cursor.at(position, 10) || cursor.at(position, 13) { return }
                if cursor.at(position, 34) { try cursor.advance(); return }
                if cursor.at(position, 92), position + 1 < cursor.units.count,
                   !cursor.at(position + 1, 10), !cursor.at(position + 1, 13) {
                    try cursor.advance(2); continue
                }
            }
            try cursor.advance()
        }
    }

    private static func tripleQuote(at start: Int, in cursor: EditorLexicalCursor) -> Bool {
        cursor.at(start, 34) && cursor.at(start + 1, 34) && cursor.at(start + 2, 34)
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> (entries: [EditorDocumentOutline.Entry], scopes: [EditorDocumentOutline.Scope], limited: Bool) {
        typealias Entry = EditorDocumentOutline.Entry
        typealias Scope = EditorDocumentOutline.Scope
        let commentEnds = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        var entries: [Entry] = [], scopes: [Scope] = []
        var stack: [UInt16] = []
        var nextBody: Entry?
        var body: (entry: Entry, opening: Int)?
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], [], true) }
            let offset = token.range.location
            if token.kind == .punctuation {
                let unit = source.character(at: offset)
                switch unit {
                case 40, 91, 123:
                    guard stack.count < 256 else { return (entries, scopes, true) }
                    if stack.isEmpty && unit == 123 {
                        body = nextBody.map { ($0, offset) }
                        nextBody = nil
                    }
                    stack.append(unit == 40 ? 41 : unit == 91 ? 93 : 125)
                case 41, 93, 125:
                    guard stack.popLast() == unit else { return (entries, scopes, true) }
                    if stack.isEmpty, let completed = body {
                        scopes.append(.init(entry: completed.entry, end: offset + 1, openingOffset: completed.opening))
                        body = nil
                    }
                default: break
                }
                continue
            }
            guard stack.isEmpty, token.kind == .keyword, let location = lines.location(at: offset), location.column <= 257 else { continue }
            let keyword = source.substring(with: token.range)
            guard operations.contains(keyword) || types.contains(keyword) else { continue }
            let prefix = source.substring(with: .init(location: offset - location.column + 1, length: location.column - 1))
                .trimmingCharacters(in: .whitespaces)
            guard prefix.isEmpty || prefix == "extend" && types.contains(keyword) else { continue }
            nextBody = nil
            let title = keyword == "schema" ? keyword : declarationName(after: NSMaxRange(token.range), in: source,
                commentEnds: commentEnds, directive: keyword == "directive")
            guard let title, keyword != "fragment" || title != "on" else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else {
                return (entries, scopes, true)
            }
            let entry = Entry(title: title, line: location.line, offset: offset, depth: 0,
                              kind: operations.contains(keyword) ? .function : .type)
            entries.append(entry)
            if bodyDefinitions.contains(keyword) { nextBody = entry }
        }
        return (entries, scopes, false)
    }

    private static func declarationName(after start: Int, in source: NSString, commentEnds: [Int: Int],
                                        directive: Bool) -> String? {
        var offset = start
        let end = min(source.length, start + 512)
        func skipTrivia() {
            while offset < end {
                if let comment = commentEnds[offset], comment <= end { offset = comment; continue }
                let unit = source.character(at: offset)
                guard EditorLexicalCursor.white(unit) || unit == 44 || unit == 0xFEFF else { return }
                offset += 1
            }
        }
        skipTrivia()
        if directive {
            guard offset < end, source.character(at: offset) == 64 else { return nil }
            offset += 1
            skipTrivia()
        }
        let name = offset
        guard offset < end, nameStart(source.character(at: offset)) else { return nil }
        while offset < end && nameUnit(source.character(at: offset)) { offset += 1 }
        guard offset < end || offset == source.length, (1...180).contains(offset - name) else { return nil }
        return source.substring(with: .init(location: name, length: offset - name))
    }
}

extension EditorGraphQLSyntax {
    private struct FragmentOccurrence {
        let name: String
        let range: NSRange
        let ellipsis: NSRange?

        func contains(_ offset: Int) -> Bool {
            NSLocationInRange(offset, range) || offset == NSMaxRange(range)
                || ellipsis.map { NSLocationInRange(offset, $0) } == true
        }
    }

    static func findFragment(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                             cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let partial = "Traverse couldn’t check the complete GraphQL draft."
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes,
              case .tokens(let tokens) = TextSyntax.color(draft, language: .graphql, cancelled: cancelled) else {
            return .unavailable(partial)
        }
        let source = draft as NSString, lines = EditorLineIndex(draft)
        let structure = outline(source, lines: lines, tokens: tokens, cancelled: cancelled)
        guard !structure.limited, !cancelled() else { return .unavailable(partial) }
        let comments = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        let selectionSets = Set(structure.scopes.lazy.filter { $0.entry.kind == .function }.compactMap(\.openingOffset))

        func skipIgnored(_ start: Int, before end: Int) -> Int {
            var location = start
            while location < end {
                if let commentEnd = comments[location], commentEnd <= end {
                    location = commentEnd
                    continue
                }
                let unit = source.character(at: location)
                guard [9, 10, 13, 32, 44, 0xFEFF].contains(unit) else { break }
                location += 1
            }
            return location
        }

        func name(after start: Int, before end: Int) -> NSRange? {
            let nameStartOffset = skipIgnored(start, before: end)
            guard nameStartOffset < end, nameStart(source.character(at: nameStartOffset)) else { return nil }
            var offset = nameStartOffset + 1
            while offset < end && nameUnit(source.character(at: offset)) { offset += 1 }
            guard offset - nameStartOffset <= 180,
                  offset < end || offset == source.length || !nameUnit(source.character(at: offset)) else { return nil }
            return .init(location: nameStartOffset, length: offset - nameStartOffset)
        }

        let names: [FragmentOccurrence] = structure.scopes.compactMap { scope in
            let offset = scope.entry.offset
            let word = NSRange(location: offset, length: 8)
            guard let body = scope.openingOffset, body >= NSMaxRange(word), source.substring(with: word) == "fragment",
                  let fragment = name(after: NSMaxRange(word), before: body),
                  let condition = name(after: NSMaxRange(fragment), before: body), source.substring(with: condition) == "on",
                  let type = name(after: NSMaxRange(condition), before: body) else { return nil }
            let tail = skipIgnored(NSMaxRange(type), before: body)
            guard tail == body || source.character(at: tail) == 64 else { return nil }
            let title = source.substring(with: fragment)
            return title == "on" ? nil : .init(name: title, range: fragment, ellipsis: nil)
        }
        var spreads: [FragmentOccurrence] = []
        var delimiters: [(end: UInt16, selection: Bool)] = []
        var previousRootBodyEnd = 0
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable(partial) }
            guard token.kind == .punctuation else { continue }
            let offset = token.range.location
            let unit = source.character(at: offset)
            switch unit {
            case 40: delimiters.append((41, false))
            case 91: delimiters.append((93, false))
            case 123:
                let selection = delimiters.last?.selection ?? (selectionSets.contains(offset)
                    || skipIgnored(previousRootBodyEnd, before: offset) == offset)
                delimiters.append((125, selection))
            case 41, 93, 125:
                guard delimiters.popLast()?.end == unit else { return .unavailable(partial) }
                if unit == 125 && delimiters.isEmpty { previousRootBodyEnd = offset + 1 }
            case 46 where delimiters.last?.selection == true:
                let dots = NSRange(location: offset, length: 3)
                guard NSMaxRange(dots) <= source.length, source.substring(with: dots) == "...",
                      offset == 0 || source.character(at: offset - 1) != 46,
                      let spread = name(after: NSMaxRange(dots), before: min(source.length, offset + 512)) else { continue }
                let title = source.substring(with: spread)
                if title != "on" { spreads.append(.init(name: title, range: spread, ellipsis: dots)) }
            default: break
            }
        }
        guard delimiters.isEmpty, !cancelled() else { return .unavailable(partial) }
        let selected = spreads.first(where: { $0.contains(caret) }) ?? (direction == .references
            ? names.first(where: { $0.contains(caret) }) : nil)
        guard let selected else {
            return .unavailable(direction == .target ? "Place the caret on a named GraphQL fragment spread."
                : "Place the caret on a GraphQL fragment name or its spread.")
        }
        let definitions = names.filter { $0.name == selected.name }
        guard definitions.count == 1, let definition = definitions.first else {
            return .unavailable(definitions.isEmpty ? "This fragment has no checked declaration in the current draft."
                : "More than one fragment in this draft uses this name.")
        }
        let targets = direction == .target ? [definition.range] : spreads.filter { $0.name == selected.name }.map(\.range)
        guard !targets.isEmpty else { return .unavailable("This fragment has no named spreads in the current draft.") }
        return .locations(targets, named: selected.name, in: draft)
    }
}
