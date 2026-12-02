import Foundation

/// Lexical presentation for stylesheets. The editor treats interpolation as
/// opaque text and never evaluates expressions or follows stylesheet URLs.
enum EditorCSSSyntax {
    static func color(_ units: [UInt16], language: TextSyntaxLanguage, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        // The cursor is strictly local to this synchronous call. Preserve the
        // public nonescaping cancellation API without retaining its callback.
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&cursor, language: language) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func escape(_ c: inout EditorLexicalCursor) throws {
        try c.advance() // backslash
        guard c.index < c.units.count else { return }
        func hex(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.digit(unit) || (65...70).contains(unit) || (97...102).contains(unit)
        }
        if hex(c.units[c.index]) {
            var count = 0
            while c.index < c.units.count && count < 6 && hex(c.units[c.index]) {
                try c.advance(); count += 1
            }
            if c.index == c.units.count || !EditorLexicalCursor.white(c.units[c.index]) { return }
        }
        let crlf = c.at(c.index, 13) && c.at(c.index + 1, 10)
        try c.advance(crlf ? 2 : 1)
    }

    private static func name(_ c: inout EditorLexicalCursor) throws {
        while c.index < c.units.count {
            let unit = c.units[c.index]
            if unit == 92 { try escape(&c) }
            else if EditorLexicalCursor.name(unit) || EditorLexicalCursor.digit(unit) { try c.advance() }
            else { break }
        }
    }

    private static func comment(_ c: inout EditorLexicalCursor, hasLineComments: Bool) throws -> Bool {
        guard c.at(c.index, 47) else { return false }
        if c.at(c.index + 1, 42) {
            try c.advance(2)
            while c.index < c.units.count {
                if c.at(c.index, 42) && c.at(c.index + 1, 47) { try c.advance(2); break }
                try c.advance()
            }
            return true
        }
        guard hasLineComments && c.at(c.index + 1, 47) else { return false }
        while c.index < c.units.count && !c.at(c.index, 10) && !c.at(c.index, 13) { try c.advance() }
        return true
    }

    private static func quoted(_ c: inout EditorLexicalCursor, mark: UInt16,
                               language: TextSyntaxLanguage, depth: Int = 0) throws {
        try c.advance()
        while c.index < c.units.count, !c.at(c.index, 10), !c.at(c.index, 13) {
            if c.at(c.index, 92) { try escape(&c); continue }
            if c.at(c.index, mark) { try c.advance(); break }
            if try interpolation(&c, language: language, depth: depth) { continue }
            try c.advance()
        }
    }

    private static func interpolation(_ c: inout EditorLexicalCursor, language: TextSyntaxLanguage,
                                      depth: Int = 0) throws -> Bool {
        let sass = language == .scss && c.at(c.index, 35)
        let less = language == .less && (c.at(c.index, 64) || c.at(c.index, 36))
        guard (sass || less) && c.at(c.index + 1, 123) else { return false }
        guard depth < 24 else { throw EditorLexicalStop.tokenBudget }
        try c.advance(2)
        var braces = 1
        while c.index < c.units.count && braces > 0 {
            if try comment(&c, hasLineComments: true) { continue }
            let unit = c.units[c.index]
            if unit == 34 || unit == 39 {
                try quoted(&c, mark: unit, language: language, depth: depth + 1)
                continue
            }
            if unit == 92 { try escape(&c); continue }
            if unit == 123 {
                guard braces < 64 else { throw EditorLexicalStop.tokenBudget }
                braces += 1
            } else if unit == 125 { braces -= 1 }
            try c.advance()
        }
        return true
    }

    /// Distinguish ordinary declarations from nested type:pseudo selectors.
    /// This lookahead visits a statement once, with the same cancellation bound.
    /// Custom-property brace token streams intentionally have no semantic model.
    private static func declaration(after colon: Int, cursor c: EditorLexicalCursor,
                                    language: TextSyntaxLanguage) throws -> Bool {
        var look = c, parentheses = 0
        look.index = colon + 1
        while look.index < look.units.count {
            if try comment(&look, hasLineComments: parentheses == 0 && language != .css) { continue }
            if try interpolation(&look, language: language) { continue }
            let unit = look.units[look.index]
            if unit == 34 || unit == 39 { try quoted(&look, mark: unit, language: language); continue }
            if unit == 92 { try escape(&look); continue }
            if unit == 40 || unit == 91 { parentheses += 1 }
            else if unit == 41 || unit == 93 { parentheses = max(0, parentheses - 1) }
            else if parentheses == 0 {
                if unit == 123 { return false }
                if unit == 59 || unit == 125 { return true }
            }
            try look.advance()
        }
        return true // an incomplete declaration remains useful while typing
    }

    private static func scan(_ c: inout EditorLexicalCursor, language: TextSyntaxLanguage) throws -> TextSyntaxResult {
        if c.cancelled() { throw EditorLexicalStop.cancelled }
        var declarationBlocks: [Bool] = []
        var grouping = 0
        var first = true, value = false, propertyColon = false, nextBlockDeclarations = true
        let ruleContainers: Set<String> = ["media", "supports", "container", "layer", "scope", "document", "starting-style", "keyframes", "-webkit-keyframes"]
        while c.index < c.units.count {
            let start = c.index, unit = c.units[c.index]
            if EditorLexicalCursor.white(unit) { try c.advance(); continue }
            if try comment(&c, hasLineComments: language != .css) {
                try c.emit(start, .comment); continue
            }
            if try interpolation(&c, language: language) {
                try c.emit(start, .string); first = false; continue
            }
            if unit == 34 || unit == 39 {
                try quoted(&c, mark: unit, language: language)
                try c.emit(start, .string); first = false; continue
            }
            // Hashes are selectors or value lexemes in CSS, never comments.
            if unit == 35 {
                try c.advance(); try name(&c)
                try c.emit(start, value ? .literal : .type); first = false; continue
            }
            if unit == 64 || unit == 36 && language == .scss {
                try c.advance(); let word = c.index; try name(&c)
                let after = try c.horizontalEnd(c.index)
                let variable = unit == 36 || language == .less && (value || first && c.at(after, 58))
                if variable {
                    let isProperty = first && c.at(after, 58)
                    propertyColon = isProperty
                    try c.emit(start, isProperty ? .property : .literal)
                    first = false; continue
                }
                if c.index - word <= 32 {
                    nextBlockDeclarations = !ruleContainers.contains(String(decoding: c.units[word..<c.index], as: UTF16.self).lowercased())
                } else { nextBlockDeclarations = true }
                try c.emit(start, .keyword); first = false; continue
            }
            let signedNumber = (unit == 43 || unit == 45) && (c.index + 1 < c.units.count && EditorLexicalCursor.digit(c.units[c.index + 1]) || c.at(c.index + 1, 46) && c.index + 2 < c.units.count && EditorLexicalCursor.digit(c.units[c.index + 2]))
            if EditorLexicalCursor.digit(unit) || signedNumber || unit == 46 && c.index + 1 < c.units.count && EditorLexicalCursor.digit(c.units[c.index + 1]) {
                if unit == 43 || unit == 45 { try c.advance() }
                while c.index < c.units.count && EditorLexicalCursor.digit(c.units[c.index]) { try c.advance() }
                if c.at(c.index, 46) && c.index + 1 < c.units.count && EditorLexicalCursor.digit(c.units[c.index + 1]) {
                    try c.advance()
                    while c.index < c.units.count && EditorLexicalCursor.digit(c.units[c.index]) { try c.advance() }
                }
                var exponent = c.index + 1
                if c.at(exponent, 43) || c.at(exponent, 45) { exponent += 1 }
                if (c.at(c.index, 69) || c.at(c.index, 101)) && exponent < c.units.count && EditorLexicalCursor.digit(c.units[exponent]) {
                    try c.advance(exponent - c.index)
                    while c.index < c.units.count && EditorLexicalCursor.digit(c.units[c.index]) { try c.advance() }
                }
                // CSS dimensions/percentages are one lexeme (12px, .5em).
                try name(&c)
                if c.at(c.index, 37) { try c.advance() }
                try c.emit(start, .number); first = false; continue
            }
            if EditorLexicalCursor.name(unit) || unit == 92 {
                try name(&c)
                let after = try c.horizontalEnd(c.index)
                let inDeclarations = declarationBlocks.last == true
                var property = false
                if grouping == 0 && first && inDeclarations && c.at(after, 58) {
                    let custom = c.index - start > 2 && c.at(start, 45) && c.at(start + 1, 45)
                    property = custom ? true : try declaration(after: after, cursor: c, language: language)
                }
                propertyColon = property
                let kind: TextSyntaxToken.Kind = property ? .property : value ? (c.at(after, 40) ? .function : .literal) : .type
                let url = c.index - start == 3 && [85, 117].contains(c.units[start])
                    && [82, 114].contains(c.units[start + 1]) && [76, 108].contains(c.units[start + 2])
                try c.emit(start, kind); first = false
                if url && c.at(c.index, 40) {
                    let opening = c.index
                    try c.advance(); try c.emit(opening, .punctuation)
                    grouping += 1
                    while c.index < c.units.count && EditorLexicalCursor.white(c.units[c.index]) { try c.advance() }
                    if !c.at(c.index, 34) && !c.at(c.index, 39) {
                        // An unquoted URL is one opaque lexical value. Delimiters
                        // inside it cannot start comments or declarations. This
                        // never parses a URL or invokes any resource operation.
                        let body = c.index
                        while c.index < c.units.count && !c.at(c.index, 41) {
                            if c.at(c.index, 92) { try escape(&c) } else { try c.advance() }
                        }
                        try c.emit(body, .string)
                    }
                }
                continue
            }
            try c.advance()
            if unit == 40 || unit == 91 {
                grouping += 1
            } else if unit == 41 || unit == 93 {
                grouping = max(0, grouping - 1)
            }
            if grouping > 0 || unit == 41 || unit == 93 {
                if [40, 41, 91, 93].contains(unit) { try c.emit(start, .punctuation) }
                continue
            }
            if unit == 123 {
                try c.emit(start, .punctuation)
                declarationBlocks.append(nextBlockDeclarations)
                first = true; value = false; propertyColon = false; nextBlockDeclarations = true
            } else if unit == 125 {
                try c.emit(start, .punctuation)
                if !declarationBlocks.isEmpty { declarationBlocks.removeLast() }
                first = true; value = false; propertyColon = false; nextBlockDeclarations = true
            } else if unit == 59 {
                try c.emit(start, .punctuation)
                first = true; value = false; propertyColon = false; nextBlockDeclarations = true
            } else {
                if [44, 58, 61, 62, 43, 126, 46, 38, 42, 124].contains(unit) { try c.emit(start, .punctuation) }
                if unit == 58 && propertyColon { value = true; propertyColon = false }
                // Selector prefixes do not consume a potential declaration name.
                if ![46, 38, 42].contains(unit) { first = false }
            }
        }
        return c.finish()
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> (entries: [EditorDocumentOutline.Entry], scopes: [EditorDocumentOutline.Scope], limited: Bool) {
        typealias Entry = EditorDocumentOutline.Entry
        typealias Scope = EditorDocumentOutline.Scope
        struct Frame {
            let statement: TextSyntaxToken?
            let entry: Entry?
            let opening: Int
        }
        var entries: [Entry] = [], scopes: [Scope] = [], frames: [Frame] = [], groups: [UInt16] = []
        var start: TextSyntaxToken?
        func result(limited: Bool) -> ([Entry], [Scope], Bool) {
            (entries, scopes.sorted { $0.entry.offset < $1.entry.offset }, limited)
        }
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], [], true) }
            guard token.kind != .comment else { continue }
            let offset = token.range.location
            guard token.kind == .punctuation else { if start == nil { start = token }; continue }
            let unit = source.character(at: offset)
            switch unit {
            case 40, 91:
                guard groups.count < 64 else { return result(limited: true) }
                groups.append(unit == 40 ? 41 : 93)
            case 41, 93:
                guard groups.popLast() == unit else { return result(limited: true) }
            default: break
            }
            guard groups.isEmpty else {
                if start == nil { start = token }
                continue
            }
            switch unit {
            case 123:
                guard frames.count < 64 else { return result(limited: true) }
                var entry: Entry?
                if frames.last.map({ $0.entry != nil }) ?? true,
                   let start, start.kind != .property,
                   let line = lines.location(at: start.range.location)?.line {
                    let length = offset - start.range.location
                    if length > 0 {
                        guard entries.count < EditorDocumentOutline.maximumEntries else { return result(limited: true) }
                        let header = EditorDocumentOutline.title(source, start: start.range.location, length: length)
                        let title = header.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                        let row = Entry(title: title, line: line, offset: start.range.location,
                            depth: frames.count, kind: start.kind == .keyword ? .heading : .type, bodyOpening: offset)
                        entries.append(row); entry = row
                    }
                }
                frames.append(.init(statement: start, entry: entry, opening: offset)); start = nil
            case 125:
                guard let frame = frames.popLast() else { return result(limited: true) }
                if let entry = frame.entry {
                    scopes.append(.init(entry: entry, end: offset + 1,
                        contentStartsAfterLine: lines.location(at: frame.opening)?.line, openingOffset: frame.opening))
                }
                start = frame.entry == nil ? frame.statement : nil
            case 59: start = nil
            default: if start == nil { start = token }
            }
        }
        return cancelled() ? ([], [], true) : result(limited: !frames.isEmpty || !groups.isEmpty)
    }
}
