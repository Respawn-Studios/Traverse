import Foundation

/// Source presentation for PHP regions in scripts and mixed templates.
enum EditorPHPSyntax {
    private static let types: Set<String> = ["class", "enum", "interface", "trait"]
    private static let literals: Set<String> = ["false", "null", "true"]
    private static let keywords: Set<String> = types.union([
        "abstract", "and", "array", "as", "break", "callable", "case", "catch", "clone", "const", "continue",
        "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor", "endforeach",
        "endif", "endswitch", "endwhile", "eval", "exit", "extends", "final", "finally", "fn", "for", "foreach",
        "function", "global", "goto", "if", "implements", "include", "include_once", "instanceof", "insteadof",
        "isset", "list", "match", "namespace", "new", "or", "print", "private", "protected", "public", "readonly",
        "require", "require_once", "return", "static", "switch", "throw", "try", "unset", "use", "var", "while",
        "xor", "yield",
    ])
    private static let primitiveTypes: Set<String> = ["bool", "float", "int", "iterable", "mixed", "never", "object", "string", "void"]
    private static let punctuation = Set("!%&()*+,-./:;<=>?@[\\]^{|}~".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            var insidePHP = false
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if !insidePHP {
                        let width = openingWidth(at: start, in: cursor)
                        if width == 0 { try cursor.advance(); continue }
                        try cursor.advance(width)
                        try cursor.emit(start, .punctuation)
                        insidePHP = true
                    } else if isClosingTag(at: start, in: cursor) {
                        try cursor.advance(2)
                        try cursor.emit(start, .punctuation)
                        insidePHP = false
                    } else if unit == 47, cursor.at(start + 1, 42) {
                        try skipBlockComment(&cursor)
                        try cursor.emit(start, .comment)
                    } else if unit == 47 && cursor.at(start + 1, 47) || unit == 35 && !cursor.at(start + 1, 91) {
                        try skipLine(&cursor, stopsAtClosingTag: true)
                        try cursor.emit(start, .comment)
                    } else if unit == 34 || unit == 39 || unit == 96 {
                        try skipQuoted(unit, in: &cursor, depth: 0)
                        try cursor.emit(start, .string)
                    } else if unit == 60, cursor.at(start + 1, 60), cursor.at(start + 2, 60), try skipHeredoc(&cursor) {
                        try cursor.emit(start, .string)
                    } else if unit == 36, start + 1 < units.count, nameStart(units[start + 1]) {
                        try cursor.advance(2)
                        try skipName(&cursor)
                        if stylesWords { try cursor.emit(start, .property) }
                    } else if nameStart(unit) {
                        try skipName(&cursor)
                        if stylesWords, cursor.index - start <= 20 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self).lowercased()
                            if keywords.contains(word) { try cursor.emit(start, .keyword) }
                            else if literals.contains(word) { try cursor.emit(start, .literal) }
                            else if primitiveTypes.contains(word) { try cursor.emit(start, .type) }
                        }
                    } else if EditorLexicalCursor.digit(unit) || unit == 46 && start + 1 < units.count
                                  && EditorLexicalCursor.digit(units[start + 1]) {
                        let valid = try skipNumber(&cursor)
                        if stylesWords && valid { try cursor.emit(start, .number) }
                    } else {
                        try cursor.advance()
                        if punctuation.contains(unit) || unit == 35 { try cursor.emit(start, .punctuation) }
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.stringNesting) }
        }
    }

    private static func openingWidth(at start: Int, in cursor: EditorLexicalCursor) -> Int {
        guard cursor.at(start, 60), cursor.at(start + 1, 63) else { return 0 }
        if cursor.at(start + 2, 61) { return 3 }
        guard start + 5 < cursor.units.count, EditorLexicalCursor.white(cursor.units[start + 5]),
              cursor.units[start + 2] | 32 == 112, cursor.units[start + 3] | 32 == 104,
              cursor.units[start + 4] | 32 == 112 else { return 0 }
        return 5
    }

    private static func isClosingTag(at offset: Int, in cursor: EditorLexicalCursor) -> Bool {
        cursor.at(offset, 63) && cursor.at(offset + 1, 62)
    }

    private static func nameStart(_ unit: UInt16) -> Bool { unit >= 128 || EditorLexicalCursor.asciiIdentifierStart(unit) }
    private static func namePart(_ unit: UInt16) -> Bool { nameStart(unit) || EditorLexicalCursor.digit(unit) }

    private static func skipName(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, namePart(cursor.units[cursor.index]) { try cursor.advance() }
    }

    private static func skipLine(_ cursor: inout EditorLexicalCursor, stopsAtClosingTag: Bool = false) throws {
        while cursor.index < cursor.units.count {
            let offset = cursor.index
            if cursor.at(offset, 10) || cursor.at(offset, 13) || stopsAtClosingTag && isClosingTag(at: offset, in: cursor) { return }
            try cursor.advance()
        }
    }

    private static func skipBlockComment(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, 47) { try cursor.advance(2); return }
            try cursor.advance()
        }
    }

    private static func skipQuoted(_ quote: UInt16, in cursor: inout EditorLexicalCursor, depth: Int) throws {
        guard depth < 24 else { throw TextSyntaxResult.Fallback.stringNesting }
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let offset = cursor.index, unit = cursor.units[offset]
            try cursor.advance()
            if unit == quote { return }
            if unit == 92, cursor.index < cursor.units.count { try cursor.advance() }
            else if quote != 39, unit == 123 && cursor.at(offset + 1, 36) || unit == 36 && cursor.at(offset + 1, 123) {
                try cursor.advance()
                try skipInterpolation(&cursor, depth: depth + 1)
            }
        }
    }

    private static func skipInterpolation(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        var braces = 1
        while cursor.index < cursor.units.count, braces > 0 {
            let offset = cursor.index, unit = cursor.units[offset]
            switch unit {
            case 34, 39, 96: try skipQuoted(unit, in: &cursor, depth: depth)
            case 47 where cursor.at(offset + 1, 42): try skipBlockComment(&cursor)
            case 47 where cursor.at(offset + 1, 47): try skipLine(&cursor)
            case 35 where !cursor.at(offset + 1, 91): try skipLine(&cursor)
            default:
                if unit == 123 { braces += 1 }
                if unit == 125 { braces -= 1 }
                try cursor.advance()
            }
        }
    }

    private static func skipHeredoc(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        var labelStart = try cursor.horizontalEnd(cursor.index + 3)
        let quote = cursor.at(labelStart, 39) || cursor.at(labelStart, 34) ? cursor.units[labelStart] : nil
        if quote != nil { labelStart += 1 }
        guard labelStart < cursor.units.count, nameStart(cursor.units[labelStart]) else { return false }
        var labelEnd = labelStart + 1
        while labelEnd < cursor.units.count, namePart(cursor.units[labelEnd]) { labelEnd += 1; try cursor.poll() }
        if let quote, !cursor.at(labelEnd, quote) { return false }
        var lineEnd = try cursor.horizontalEnd(labelEnd + (quote == nil ? 0 : 1))
        guard cursor.at(lineEnd, 10) || cursor.at(lineEnd, 13) else { return false }
        if cursor.at(lineEnd, 13), cursor.at(lineEnd + 1, 10) { lineEnd += 1 }
        try cursor.advance(lineEnd + 1 - cursor.index)
        let label = cursor.units[labelStart..<labelEnd]
        while cursor.index < cursor.units.count {
            let start = try cursor.horizontalEnd(cursor.index)
            let end = start + label.count
            if end <= cursor.units.count, (end == cursor.units.count || !namePart(cursor.units[end])),
               cursor.units[start..<end].elementsEqual(label) {
                try cursor.advance(end - cursor.index)
                return true
            }
            try skipLine(&cursor)
            if cursor.at(cursor.index, 13) { try cursor.advance() }
            if cursor.at(cursor.index, 10) { try cursor.advance() }
        }
        return true
    }

    private static func skipNumber(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        let prefix = start + 1 < cursor.units.count ? cursor.units[start + 1] | 32 : 0
        let radix = cursor.at(start, 48) ? (prefix == 120 ? 16 : prefix == 98 ? 2 : prefix == 111 ? 8 : 10) : 10
        if radix != 10 { try cursor.advance(2) }
        var valid = try skipDigits(radix, in: &cursor)
        if radix == 10, cursor.at(cursor.index, 46), !cursor.at(cursor.index + 1, 46) {
            try cursor.advance()
            let fraction = try skipDigits(10, in: &cursor)
            valid = valid || fraction
        }
        if radix == 10, cursor.at(cursor.index, 101) || cursor.at(cursor.index, 69) {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            let exponent = try skipDigits(10, in: &cursor)
            valid = valid && exponent
        }
        let end = cursor.index
        try skipName(&cursor)
        return valid && cursor.index == end
    }

    private static func skipDigits(_ radix: Int, in cursor: inout EditorLexicalCursor) throws -> Bool {
        func digit(_ unit: UInt16) -> Bool {
            (48..<(48 + UInt16(min(radix, 10)))).contains(unit) || radix == 16 && (97...102).contains(unit | 32)
        }
        let start = cursor.index
        while cursor.index < cursor.units.count {
            if digit(cursor.units[cursor.index]) { try cursor.advance(); continue }
            guard cursor.index > start, cursor.at(cursor.index, 95), cursor.index + 1 < cursor.units.count,
                  digit(cursor.units[cursor.index + 1]) else { break }
            try cursor.advance(2)
        }
        return cursor.index > start
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = [], braces = 0, fileNamespace = false
        for token in tokens {
            if cancelled() { return .init(availability: .limited, entries: []) }
            if token.kind == .punctuation, token.range.length == 1 {
                let character = source.character(at: token.range.location)
                if character == 123 { braces += 1 }
                if character == 125 { braces = max(0, braces - 1) }
            }
            guard token.kind == .keyword else { continue }
            let word = source.substring(with: token.range).lowercased()
            guard word == "namespace" || word == "function" || types.contains(word),
                  let declaration = declaredName(after: token.range, word: word, in: source),
                  let location = lines.location(at: declaration.range.location) else { continue }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries) }
            if word == "namespace" { fileNamespace = false }
            entries.append(.init(title: source.substring(with: declaration.range), line: location.line,
                offset: declaration.range.location, depth: min(32, braces + (fileNamespace ? 1 : 0)),
                kind: word == "function" ? .function : .type, parametersOffset: word == "function" ? declaration.followingOffset : nil))
            if word == "namespace", declaration.following == 59 { fileNamespace = true }
        }
        return .init(availability: .ready, entries: entries)
    }

    private static func declaredName(after keyword: NSRange, word: String, in source: NSString)
        -> (range: NSRange, following: UInt16, followingOffset: Int)? {
        let end = NSMaxRange(keyword), limit = min(source.length, end + 384)
        func unit(_ offset: Int) -> UInt16 { offset >= 0 && offset < limit ? source.character(at: offset) : 0 }
        // A member expression or qualified name cannot introduce a declaration.
        var before = keyword.location - 1
        while before >= max(0, keyword.location - 128), EditorLexicalCursor.white(unit(before)) { before -= 1 }
        if unit(before) == 92 || unit(before) == 58 && unit(before - 1) == 58 || unit(before) == 62 && unit(before - 1) == 45 {
            return nil
        }
        var start = end
        while EditorLexicalCursor.white(unit(start)) { start += 1 }
        if word == "function", unit(start) == 38 {
            start += 1
            while EditorLexicalCursor.white(unit(start)) { start += 1 }
        } else if start == end { return nil }
        guard nameStart(unit(start)) else { return nil }
        var next = start + 1
        while namePart(unit(next)) || word == "namespace" && unit(next) == 92 && nameStart(unit(next + 1)) { next += 1 }
        let range = NSRange(location: start, length: next - start)
        guard range.length <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let name = source.substring(with: range).lowercased()
        if word != "function", keywords.contains(name) || literals.contains(name) { return nil }
        while EditorLexicalCursor.white(unit(next)) { next += 1 }
        let following = unit(next)
        if word == "function", following != 40 { return nil }
        if word == "namespace", following != 59 && following != 123 { return nil }
        return (range, following, next)
    }
}
