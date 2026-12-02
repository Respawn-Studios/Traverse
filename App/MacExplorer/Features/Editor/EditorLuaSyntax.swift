import Foundation

/// A presentation pass for Lua source, with comments and strings opaque to
/// bracket navigation and the function outline.
enum EditorLuaSyntax {
    private static let keywords: Set<String> = [
        "and", "break", "do", "else", "elseif", "end", "for", "function", "global", "goto", "if",
        "in", "local", "not", "or", "repeat", "return", "then", "until", "while",
    ]
    private static let literals: Set<String> = ["false", "nil", "true"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                if start == 0 && unit == 35 && cursor.at(1, 33) {
                    try consumeLine(&cursor)
                    try cursor.emit(start, .comment)
                } else if unit == 45 && cursor.at(start + 1, 45) {
                    try cursor.advance(2)
                    if let delimiter = try longOpening(&cursor) { try consumeLong(delimiter, cursor: &cursor) }
                    else { try consumeLine(&cursor) }
                    try cursor.emit(start, .comment)
                } else if unit == 91, let delimiter = try longOpening(&cursor) {
                    try consumeLong(delimiter, cursor: &cursor)
                    try cursor.emit(start, .string)
                } else if unit == 34 || unit == 39 {
                    try consumeQuoted(unit, cursor: &cursor)
                    try cursor.emit(start, .string)
                } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                    try cursor.advance()
                    while cursor.index < units.count, EditorLexicalCursor.asciiIdentifierContinuation(units[cursor.index]) {
                        try cursor.advance()
                    }
                    if stylesWords, cursor.index - start <= 8 {
                        let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        if keywords.contains(word) { try cursor.emit(start, .keyword) }
                        if literals.contains(word) { try cursor.emit(start, .literal) }
                    }
                } else if EditorLexicalCursor.digit(unit) || unit == 46 && start + 1 < units.count
                            && EditorLexicalCursor.digit(units[start + 1]) {
                    let valid = try consumeNumber(&cursor)
                    if stylesWords && valid { try cursor.emit(start, .number) }
                } else {
                    try cursor.advance()
                    if unit == 46 && cursor.at(cursor.index, 46) {
                        try cursor.advance()
                        if cursor.at(cursor.index, 46) { try cursor.advance() }
                    }
                    switch unit {
                    case 40, 41, 44, 46, 58, 59, 91, 93, 123, 125: try cursor.emit(start, .punctuation)
                    default: break
                    }
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.cancelled) }
    }

    private static func isNewline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }
    private static func isWhitespace(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.horizontal(unit) || (10...13).contains(unit)
    }

    // Return the closing level and leave the cursor at the body on success.
    private static func longOpening(_ cursor: inout EditorLexicalCursor) throws -> Int? {
        let start = cursor.index
        guard cursor.at(start, 91) else { return nil }
        var end = start + 1
        while cursor.at(end, 61) { end += 1; try cursor.poll() }
        guard cursor.at(end, 91) else { return nil }
        try cursor.advance(end + 1 - start)
        return end - start - 1
    }

    private static func consumeLong(_ level: Int, cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count {
            let start = cursor.index
            try cursor.advance()
            guard cursor.at(start, 93) else { continue }
            while cursor.at(cursor.index, 61) { try cursor.advance() }
            if cursor.index - start - 1 == level, cursor.at(cursor.index, 93) {
                try cursor.advance()
                return
            }
        }
    }

    private static func consumeLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, !isNewline(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func consumeQuoted(_ quote: UInt16, cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if isNewline(unit) { return }
            try cursor.advance()
            if unit == quote { return }
            guard unit == 92, cursor.index < cursor.units.count else { continue }
            let escaped = cursor.units[cursor.index]
            try cursor.advance()
            if escaped == 122 {
                while cursor.index < cursor.units.count, isWhitespace(cursor.units[cursor.index]) { try cursor.advance() }
            } else if isNewline(escaped), cursor.at(cursor.index, escaped == 13 ? 10 : 13) {
                try cursor.advance()
            }
        }
    }

    private static func consumeNumber(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let hexadecimal = cursor.at(cursor.index, 48) && (cursor.at(cursor.index + 1, 120) || cursor.at(cursor.index + 1, 88))
        if hexadecimal { try cursor.advance(2) }
        func digit(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.digit(unit) || hexadecimal && ((65...70).contains(unit) || (97...102).contains(unit))
        }
        let start = cursor.index
        while cursor.index < cursor.units.count, digit(cursor.units[cursor.index]) { try cursor.advance() }
        var digits = cursor.index - start
        if cursor.at(cursor.index, 46) {
            try cursor.advance()
            let fraction = cursor.index
            while cursor.index < cursor.units.count, digit(cursor.units[cursor.index]) { try cursor.advance() }
            digits += cursor.index - fraction
        }
        var valid = digits > 0
        if cursor.at(cursor.index, hexadecimal ? 112 : 101) || cursor.at(cursor.index, hexadecimal ? 80 : 69) {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            let exponent = cursor.index
            while cursor.index < cursor.units.count, EditorLexicalCursor.digit(cursor.units[cursor.index]) { try cursor.advance() }
            valid = valid && cursor.index > exponent
        }
        while cursor.index < cursor.units.count,
              EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) || cursor.at(cursor.index, 46) {
            try cursor.advance()
            valid = false
        }
        return valid
    }

    private enum Block {
        case loopHeader, closedByEnd, closedByUntil
        case namedFunction(EditorDocumentOutline.Entry, headerLine: Int?)
    }

    static func indentationHeader(in draft: String, currentLine: Int) -> Int? {
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .lua)
        guard case .tokens(let tokens) = syntax, let last = tokens.last,
              NSMaxRange(last.range) == source.length else { return nil }
        let terminal = source.substring(with: last.range)
        if last.kind == .keyword, last.range.location >= currentLine, ["then", "do", "else", "repeat"].contains(terminal) {
            return currentLine
        }
        guard last.kind == .punctuation, terminal == ")",
              let brackets = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .lua, cancelled: { false }),
              let (_, opening) = brackets.matches.matchingOffsets(at: last.range),
              let index = tokens.lastIndex(where: { token in
                  token.range.location < opening && token.kind == .keyword && source.substring(with: token.range) == "function"
              }), functionHeader(after: index, in: source, tokens: tokens)?.opening == opening else { return nil }
        return source.lineRange(for: .init(location: tokens[index].range.location, length: 0)).location
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        brackets: EditorDelimiterWalk.MatchIndex?, cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var blocks: [Block] = []
        func outline(_ availability: EditorDocumentOutline.Availability) -> EditorDocumentOutline {
            .init(availability: availability, entries: entries, scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
        }
        for (index, token) in tokens.enumerated() where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            switch source.substring(with: token.range) {
            case "function":
                if let declaration = functionHeader(after: index, in: source, tokens: tokens),
                   let line = lines.location(at: token.range.location)?.line {
                    guard entries.count < EditorDocumentOutline.maximumEntries else { return outline(.limited) }
                    let parameters = brackets?.matchingOffsets(at: .init(location: declaration.opening, length: 1))
                    let headerLine = parameters.flatMap { lines.location(at: $0.1)?.line }
                    let entry = EditorDocumentOutline.Entry(title: declaration.name, line: line,
                        offset: token.range.location, depth: blocks.count, kind: .function,
                        parametersOffset: parameters == nil ? nil : declaration.opening)
                    entries.append(entry)
                    blocks.append(.namedFunction(entry, headerLine: headerLine))
                } else { blocks.append(.closedByEnd) }
            case "if": blocks.append(.closedByEnd)
            case "while", "for": blocks.append(.loopHeader)
            case "do":
                if case .loopHeader? = blocks.last { blocks.removeLast() }
                blocks.append(.closedByEnd)
            case "repeat": blocks.append(.closedByUntil)
            case "end":
                switch blocks.last {
                case .closedByEnd?: blocks.removeLast()
                case let .namedFunction(entry, headerLine)?:
                    blocks.removeLast()
                    let end = NSMaxRange(token.range)
                    if let headerLine, let closingLine = lines.location(at: token.range.location)?.line, headerLine < closingLine {
                        scopes.append(.init(entry: entry, end: end, contentStartsAfterLine: headerLine))
                    }
                default: break
                }
            case "until":
                if case .closedByUntil? = blocks.last { blocks.removeLast() }
            default: break
            }
            if blocks.count > 32 { return outline(.limited) }
        }
        return cancelled() ? .init(availability: .limited, entries: []) : outline(.ready)
    }

    static func positionalFormals(_ parameters: [String]) -> [String]? {
        let names = parameters.last == "..." ? Array(parameters.dropLast()) : parameters
        guard Set(names).count == names.count, names.allSatisfy({ name in
            name.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true
                && name.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation)
                && !keywords.contains(name) && !literals.contains(name)
        }) else { return nil }
        return names
    }

    private static func functionHeader(after index: Int, in source: NSString, tokens: [TextSyntaxToken]) -> (name: String, opening: Int)? {
        var cursor = NSMaxRange(tokens[index].range), following = index + 1
        let limit = min(source.length, cursor + 512)
        var name = "", colon = false
        func skipTrivia() {
            while cursor < limit {
                while following < tokens.count, NSMaxRange(tokens[following].range) <= cursor { following += 1 }
                if isWhitespace(source.character(at: cursor)) { cursor += 1 }
                else if following < tokens.count, tokens[following].range.location == cursor, tokens[following].kind == .comment {
                    cursor = NSMaxRange(tokens[following].range)
                } else { break }
            }
        }
        while cursor < limit {
            skipTrivia()
            let start = cursor
            guard start < limit, EditorLexicalCursor.asciiIdentifierStart(source.character(at: start)) else { return nil }
            cursor += 1
            while cursor < limit, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: cursor)) { cursor += 1 }
            let word = source.substring(with: .init(location: start, length: cursor - start))
            guard !keywords.contains(word), !literals.contains(word) else { return nil }
            name += word
            guard name.utf16.count <= EditorDocumentOutline.maximumTitleUnits else { return nil }
            skipTrivia()
            guard cursor < limit else { return nil }
            let unit = source.character(at: cursor)
            if unit == 40 { return (name, cursor) }
            guard !colon, unit == 46 || unit == 58 else { return nil }
            colon = unit == 58
            name += colon ? ":" : "."
            cursor += 1
        }
        return nil
    }
}
