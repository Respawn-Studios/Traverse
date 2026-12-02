import Foundation

/// Elixir source presentation without evaluating modules, templates or sigils.
enum EditorElixirSyntax {
    private static let modules: Set<String> = ["defmodule", "defprotocol", "defimpl"]
    private static let functions: Set<String> = ["def", "defp", "defmacro", "defmacrop", "defguard", "defguardp", "defdelegate"]
    private static let keywords = Set([
        "after", "alias", "and", "case", "catch", "cond", "do", "else", "end", "fn", "for", "if",
        "import", "in", "not", "or", "quote", "raise", "receive", "require", "rescue", "super", "try",
        "unless", "unquote", "unquote_splicing", "use", "when", "with",
    ]).union(modules).union(functions)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        do {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                if unit == 35 {
                    try comment(&cursor)
                    try cursor.emit(start, .comment)
                } else if try string(&cursor, depth: 0) {
                    try cursor.emit(start, .string)
                } else if unit == 63 {
                    try character(&cursor)
                    try cursor.emit(start, .string)
                } else if unit == 58, !cursor.at(start + 1, 58) {
                    try cursor.advance()
                    if try string(&cursor, depth: 0) {
                        try cursor.emit(start, .string)
                    } else if cursor.index < units.count, startsName(units[cursor.index]) {
                        try name(&cursor)
                        try cursor.emit(start, .literal)
                    } else {
                        try cursor.emit(start, .punctuation)
                    }
                } else if unit == 58 {
                    try cursor.advance(2)
                    try cursor.emit(start, .punctuation)
                } else if startsName(unit) {
                    try name(&cursor)
                    guard stylesWords, cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else { continue }
                    let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                    if ["true", "false", "nil"].contains(word) { try cursor.emit(start, .literal) }
                    else if cursor.at(cursor.index, 58), !cursor.at(cursor.index + 1, 58) { try cursor.emit(start, .property) }
                    else if keywords.contains(word) { try cursor.emit(start, .keyword) }
                    else if (65...90).contains(unit) { try cursor.emit(start, .type) }
                    else { try cursor.emit(start, cursor.at(cursor.index, 40) ? .function : .property) }
                } else if EditorLexicalCursor.digit(unit) {
                    let valid = try number(&cursor)
                    if valid, stylesWords { try cursor.emit(start, .number) }
                } else {
                    try cursor.advance()
                    if [40, 41, 44, 46, 59, 64, 91, 93, 123, 125].contains(unit) {
                        try cursor.emit(start, .punctuation)
                    }
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch { return .plain(.cancelled) }
    }

    private static func startsName(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128
    }

    private static func name(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            guard startsName(unit) || EditorLexicalCursor.digit(unit) else { break }
            try cursor.advance()
        }
        if cursor.at(cursor.index, 33) || cursor.at(cursor.index, 63) { try cursor.advance() }
    }

    private static func comment(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
            try cursor.advance()
        }
    }

    private static func character(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        guard cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) else { return }
        if cursor.at(cursor.index, 92) {
            try cursor.advance()
            guard cursor.index < cursor.units.count else { return }
            if (cursor.at(cursor.index, 117) || cursor.at(cursor.index, 120)), cursor.at(cursor.index + 1, 123) {
                let end = min(cursor.units.count, cursor.index + 9)
                try cursor.advance(2)
                while cursor.index < end {
                    let unit = cursor.units[cursor.index]
                    guard EditorLexicalCursor.digit(unit) || (65...70).contains(unit) || (97...102).contains(unit) else { break }
                    try cursor.advance()
                }
                if cursor.at(cursor.index, 125) { try cursor.advance() }
                return
            }
        }
        let isPair = cursor.index + 1 < cursor.units.count && (0xD800...0xDBFF).contains(cursor.units[cursor.index])
            && (0xDC00...0xDFFF).contains(cursor.units[cursor.index + 1])
        try cursor.advance(isPair ? 2 : 1)
    }

    /// Quoted values and sigils share one opaque scan, including interpolation
    /// that can contain its own quoted literals, sigils and nested maps.
    private static func string(_ cursor: inout EditorLexicalCursor, depth: Int) throws -> Bool {
        var opening = cursor.index
        var canInterpolate = true
        let sigil = cursor.at(opening, 126)
        if sigil {
            opening += 1
            guard opening < cursor.units.count else { return false }
            let first = cursor.units[opening]
            if (97...122).contains(first) { opening += 1 }
            else if (65...90).contains(first) {
                canInterpolate = false
                while opening < cursor.units.count, (65...90).contains(cursor.units[opening]) {
                    opening += 1
                    try cursor.poll()
                }
            } else { return false }
        }
        guard opening < cursor.units.count else { return false }
        let introducer = cursor.units[opening]
        let closer: UInt16 = switch introducer {
        case 34, 39: introducer
        case 40 where sigil: 41
        case 91 where sigil: 93
        case 123 where sigil: 125
        case 60 where sigil: 62
        case 47 where sigil, 124 where sigil: introducer
        default: 0
        }
        guard closer != 0 else { return false }
        guard depth < 32 else { throw EditorLexicalStop.tokenBudget }
        let multiline = (closer == 34 || closer == 39) && cursor.at(opening + 1, closer) && cursor.at(opening + 2, closer)
        try cursor.advance(opening - cursor.index + (multiline ? 3 : 1))
        var atIndent = false
        while cursor.index < cursor.units.count {
            let offset = cursor.index, unit = cursor.units[offset]
            if unit == closer && (!multiline || atIndent && cursor.at(offset + 1, closer) && cursor.at(offset + 2, closer)) {
                try cursor.advance(multiline ? 3 : 1)
                break
            }
            if unit == 10 || unit == 13 {
                atIndent = true
                try cursor.advance()
                continue
            }
            if !EditorLexicalCursor.horizontal(unit) { atIndent = false }
            if unit == 92, offset + 1 < cursor.units.count, canInterpolate || cursor.at(offset + 1, closer) {
                try cursor.advance(2)
            } else if canInterpolate && unit == 35 && cursor.at(offset + 1, 123) {
                try cursor.advance(2)
                try interpolation(&cursor, depth: depth + 1)
            } else { try cursor.advance() }
        }
        if sigil {
            while cursor.index < cursor.units.count, (97...122).contains(cursor.units[cursor.index]) {
                try cursor.advance()
            }
        }
        return true
    }

    private static func interpolation(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        var braces = 1
        while cursor.index < cursor.units.count, braces > 0 {
            let unit = cursor.units[cursor.index]
            if unit == 35 { try comment(&cursor) }
            else if try string(&cursor, depth: depth) { continue }
            else if startsName(unit) { try name(&cursor) }
            else if unit == 63 { try character(&cursor) }
            else {
                if unit == 123 { braces += 1 }
                if unit == 125 { braces -= 1 }
                try cursor.advance()
            }
        }
    }

    private static func number(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        func digits(_ cursor: inout EditorLexicalCursor, radix: Int) throws -> Bool {
            func isDigit(_ unit: UInt16) -> Bool {
                (48..<(48 + UInt16(min(radix, 10)))).contains(unit)
                    || radix == 16 && ((65...70).contains(unit) || (97...102).contains(unit))
            }
            let start = cursor.index
            while cursor.index < cursor.units.count {
                if isDigit(cursor.units[cursor.index]) { try cursor.advance() }
                else if cursor.index > start, cursor.at(cursor.index, 95), cursor.index + 1 < cursor.units.count,
                        isDigit(cursor.units[cursor.index + 1]) { try cursor.advance() }
                else { break }
            }
            return cursor.index > start
        }
        if cursor.at(cursor.index, 48), cursor.index + 1 < cursor.units.count {
            let radix = switch cursor.units[cursor.index + 1] {
            case 98: 2
            case 111: 8
            case 120: 16
            default: 0
            }
            if radix != 0 {
                try cursor.advance(2)
                return try digits(&cursor, radix: radix)
            }
        }
        _ = try digits(&cursor, radix: 10)
        if cursor.at(cursor.index, 46), cursor.index + 1 < cursor.units.count,
           EditorLexicalCursor.digit(cursor.units[cursor.index + 1]) {
            try cursor.advance()
            _ = try digits(&cursor, radix: 10)
        }
        if cursor.at(cursor.index, 101) || cursor.at(cursor.index, 69) {
            try cursor.advance()
            if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
            return try digits(&cursor, radix: 10)
        }
        return true
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries = [EditorDocumentOutline.Entry]()
        var blocks = 0
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            guard token.kind == .keyword else { continue }
            let word = source.substring(with: token.range)
            if word == "do" || word == "fn" { blocks += 1 }
            if word == "end" { blocks = max(0, blocks - 1) }
            if blocks > 64 { return .init(availability: .limited, entries: entries) }
            guard (modules.contains(word) || functions.contains(word)),
                  let location = lines.location(at: token.range.location), tokens.indices.contains(index + 1) else { continue }
            // Ignore a qualified call such as Kernel.defmodule(...) and
            // declarations assembled dynamically through unquote.
            if index > 0, tokens[index - 1].kind == .punctuation,
               source.character(at: tokens[index - 1].range.location) == 46 { continue }
            let member = tokens[index + 1]
            guard lines.location(at: member.range.location)?.line == location.line else { continue }
            let heading: String
            if modules.contains(word), member.kind == .type {
                var last = index + 1
                while tokens.indices.contains(last + 2), tokens[last + 1].kind == .punctuation,
                      source.character(at: tokens[last + 1].range.location) == 46, tokens[last + 2].kind == .type,
                      member.range.location + EditorDocumentOutline.maximumTitleUnits >= NSMaxRange(tokens[last + 2].range),
                      lines.location(at: tokens[last + 2].range.location)?.line == location.line { last += 2 }
                let range = NSRange(location: member.range.location, length: NSMaxRange(tokens[last].range) - member.range.location)
                heading = source.substring(with: range).replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
            } else if functions.contains(word), member.kind == .function || member.kind == .property {
                heading = source.substring(with: member.range)
                guard EditorDocumentOutline.isIdentifier(heading, language: .elixir) else { continue }
            } else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else { return .init(availability: .limited, entries: entries) }
            entries.append(.init(title: heading, line: location.line, offset: token.range.location, depth: blocks,
                kind: modules.contains(word) ? .type : .function))
        }
        return cancelled() ? .init(availability: .limited, entries: []) : .init(availability: .ready, entries: entries)
    }
}
