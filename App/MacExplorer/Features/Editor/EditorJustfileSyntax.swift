import Foundation

/// A source-only view of literal Just declarations. Recipe bodies remain
/// interpreter text. Includes, backticks and interpolation are never evaluated.
enum EditorJustfileSyntax {
    private enum Kind: Equatable { case word, literal, colon, assignment, comment, punctuation(UInt16), unrecognized }

    private struct Part {
        let range: Range<Int>
        let kind: Kind
        var style: TextSyntaxToken.Kind?
    }

    private struct Quote {
        let unit: UInt16
        let width: Int
    }

    private struct Recipe {
        let entry: EditorDocumentOutline.Entry
        var endOfBody: Int?
    }

    private static let directives: Set<String> = ["alias", "export", "import", "mod", "set"]
    private static let keywords = directives.union(["if", "else", "true", "false", "assert", "error"])
    private static let delimiterClosings: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125]

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { prepareDraft(text, lines: lines, cancelled: $0) }
    }

    private static func prepareDraft(_ text: String, lines: EditorLineIndex, cancelled: @escaping @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        let empty = EditorDocumentOutline(availability: .limited, entries: [])
        guard !cancelled() else { return (.plain(.cancelled), empty) }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return (.plain(.tokenBudget), empty) }
        var cursor = EditorLexicalCursor(Array(text.utf16), cancelled: cancelled)
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var recipe: Recipe?, quote: Quote?, delimiters: [UInt16] = []
        var limited = false

        func finishRecipe() {
            if let recipe, let end = recipe.endOfBody {
                scopes.append(.init(entry: recipe.entry, end: end, contentStartsAfterLine: recipe.entry.line))
            }
            recipe = nil
        }

        do {
            for index in 0..<lines.contentLineCount {
                if cancelled() { throw EditorLexicalStop.cancelled }
                guard let row = lines.contentRange(at: index) else { break }
                let start = row.location, newline = NSMaxRange(row)
                let end = newline > start && cursor.at(newline - 1, 13) ? newline - 1 : newline
                let first = min(try cursor.horizontalEnd(start), end)
                if recipe != nil {
                    if first == end { continue }
                    if first > start {
                        recipe?.endOfBody = min(newline + 1, lines.length)
                        try readBody(&cursor, from: first, end: end)
                        continue
                    }
                    finishRecipe()
                }
                let standalone = first == start && quote == nil && delimiters.isEmpty
                var tokens = try readLine(&cursor, from: first, end: end, quote: &quote, delimiters: &delimiters)
                if standalone, quote == nil, delimiters.isEmpty,
                   let entry = declaration(&tokens, in: cursor.units, line: index + 1) {
                    if entries.count < EditorDocumentOutline.maximumEntries {
                        entries.append(entry)
                        if entry.kind == .function { recipe = .init(entry: entry) }
                    } else { limited = true }
                }
                for part in tokens {
                    if let style = part.style { try cursor.emit(part.range.lowerBound, style, end: part.range.upperBound) }
                }
            }
            finishRecipe()
        } catch let stop as EditorLexicalStop {
            return (stop.result, empty)
        } catch { return (.plain(.tokenBudget), empty) }
        let syntax = cursor.finish()
        guard case .tokens = syntax else { return (syntax, empty) }
        return (syntax, .init(availability: limited || quote != nil || !delimiters.isEmpty ? .limited : .ready,
                              entries: entries, scopes: scopes))
    }

    private static func readLine(_ cursor: inout EditorLexicalCursor, from first: Int, end: Int,
                                 quote: inout Quote?, delimiters: inout [UInt16]) throws -> [Part] {
        cursor.index = first
        var parts: [Part] = []
        while cursor.index < end {
            let start = cursor.index, unit = cursor.units[start]
            let part: (Kind, TextSyntaxToken.Kind?)
            if quote != nil || [UInt16(34), 39, 96].contains(unit) {
                try readQuoted(&cursor, end: end, quote: &quote)
                part = (.literal, .string)
            } else if EditorLexicalCursor.horizontal(unit) {
                try cursor.advance()
                continue
            } else if unit == 35 {
                try cursor.advance(end - start)
                part = (.comment, .comment)
            } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                try cursor.advance()
                while cursor.index < end && isNameTail(cursor.units[cursor.index]) { try cursor.advance() }
                let word = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
                part = (.word, keywords.contains(word) ? .keyword : nil)
            } else if unit > 127 {
                repeat { try cursor.advance() } while cursor.index < end && cursor.units[cursor.index] > 127
                part = (.unrecognized, nil)
            } else if unit == 58 && delimiters.isEmpty {
                try cursor.advance()
                if cursor.index < end && cursor.at(cursor.index, 61) {
                    try cursor.advance()
                    part = (.assignment, .punctuation)
                } else if cursor.index < end && cursor.at(cursor.index, 58) {
                    try cursor.advance()
                    part = (.punctuation(unit), .punctuation)
                } else { part = (.colon, .punctuation) }
            } else {
                try cursor.advance()
                if let close = delimiterClosings[unit] {
                    guard delimiters.count < 128 else { throw EditorLexicalStop.tokenBudget }
                    delimiters.append(close)
                } else if delimiters.last == unit { delimiters.removeLast() }
                part = (.punctuation(unit), .punctuation)
            }
            guard parts.count < TextSyntax.maximumTokens else { throw EditorLexicalStop.tokenBudget }
            parts.append(.init(range: start..<cursor.index, kind: part.0, style: part.1))
        }
        return parts
    }

    private static func readQuoted(_ cursor: inout EditorLexicalCursor, end: Int, quote: inout Quote?) throws {
        if quote == nil {
            let unit = cursor.units[cursor.index]
            let width = cursor.index + 2 < end && cursor.at(cursor.index + 1, unit) && cursor.at(cursor.index + 2, unit) ? 3 : 1
            quote = .init(unit: unit, width: width)
            try cursor.advance(width)
        }
        guard let style = quote else { return }
        while cursor.index < end {
            if cursor.at(cursor.index, style.unit), cursor.index + style.width <= end,
               (1..<style.width).allSatisfy({ cursor.at(cursor.index + $0, style.unit) }) {
                try cursor.advance(style.width)
                quote = nil
                return
            }
            let escaped = style.unit == 34 && cursor.at(cursor.index, 92) && cursor.index + 1 < end
            try cursor.advance(escaped ? 2 : 1)
        }
    }

    private static func readBody(_ cursor: inout EditorLexicalCursor, from first: Int, end: Int) throws {
        cursor.index = first
        while cursor.index + 1 < end {
            guard cursor.at(cursor.index, 123), cursor.at(cursor.index + 1, 123) else { try cursor.advance(); continue }
            let opening = cursor.index
            if opening + 3 < end && cursor.at(opening + 2, 123) && cursor.at(opening + 3, 123) {
                try cursor.advance(4)
                continue
            }
            try cursor.advance(2)
            let start = try cursor.horizontalEnd(cursor.index)
            // A complex expression can contain its own quotes and braces.
            // Leave the rest of that recipe line to the interpreter's syntax.
            guard start < end, EditorLexicalCursor.asciiIdentifierStart(cursor.units[start]) else { return }
            cursor.index = start
            while cursor.index < end && isNameTail(cursor.units[cursor.index]) { try cursor.advance() }
            let finish = cursor.index, close = try cursor.horizontalEnd(finish)
            guard close + 1 < end && cursor.at(close, 125) && cursor.at(close + 1, 125) else { return }
            try cursor.emit(opening, .punctuation, end: opening + 2)
            try cursor.emit(start, .property, end: finish)
            try cursor.emit(close, .punctuation, end: close + 2)
            cursor.index = close + 2
        }
    }

    private static func isNameTail(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45
    }

    private static func declaration(_ parts: inout [Part], in units: [UInt16], line: Int) -> EditorDocumentOutline.Entry? {
        guard !parts.isEmpty else { return nil }
        let first = parts[0].kind == .punctuation(64) ? 1 : 0
        guard parts.indices.contains(first), parts[first].kind == .word else { return nil }
        func value(_ index: Int) -> String { String(decoding: units[parts[index].range], as: UTF16.self) }
        let leading = value(first)
        let end = parts.firstIndex { $0.kind == .comment } ?? parts.count
        guard end > first else { return nil }
        let next = first + 1
        var title = leading, at = first, tail = next
        let kind: EditorDocumentOutline.Entry.Kind

        let separator = (next..<end).first { parts[$0].kind == .assignment || parts[$0].kind == .colon }
        if let separator, parts[separator].kind == .colon {
            let parameterStarts: [Kind] = [.word, .punctuation(36), .punctuation(42), .punctuation(43)]
            guard separator == next || parameterStarts.contains(parts[next].kind) else { return nil }
            kind = .function
        } else if first == 0, directives.contains(leading) {
            let optional = next < end && parts[next].kind == .punctuation(63) && (leading == "mod" || leading == "import")
            let symbol = optional ? next + 1 : next
            if symbol < end, parts[symbol].kind == .word, leading != "import",
               leading != "alias" && leading != "export" || separator == symbol + 1 {
                at = symbol
                title += " " + value(symbol)
                tail = symbol + 1
                kind = .property
            } else if leading == "import", symbol == end || parts[symbol].kind == .literal {
                tail = symbol
                kind = .property
            } else if separator == next {
                kind = .property
            } else { return nil }
        } else if first == 0, let separator,
                  separator == next || parts[next].kind == .punctuation(40) {
            kind = .property
        } else { return nil }

        guard title.utf16.count <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        parts[at].style = kind == .function ? .function : leading == "import" ? .keyword : .property
        var entry = EditorDocumentOutline.Entry(title: title, line: line, offset: parts[at].range.lowerBound, depth: 0, kind: kind)
        if tail < end { entry.valueRange = parts[tail].range.lowerBound..<parts[end - 1].range.upperBound }
        return entry
    }
}
