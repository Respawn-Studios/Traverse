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
                    if (unit == 60 || unit == 62), cursor.at(cursor.index, unit) {
                        while cursor.at(cursor.index, unit) { try cursor.advance() }
                        if cursor.index - start == 2 { try cursor.emit(start, .punctuation) }
                    } else if unit == 124, cursor.at(cursor.index, 62) {
                        try cursor.advance()
                        try cursor.emit(start, .punctuation)
                    } else if [38, 40, 41, 44, 46, 59, 64, 91, 93, 123, 125].contains(unit) {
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
            let parameters: Int? = if (word == "def" || word == "defp"), tokens.indices.contains(index + 2),
               tokens[index + 2].kind == .punctuation, source.substring(with: tokens[index + 2].range) == "(" {
                tokens[index + 2].range.location
            } else { nil }
            entries.append(.init(title: heading, line: location.line, offset: token.range.location, depth: blocks,
                kind: modules.contains(word) ? .type : .function, parametersOffset: parameters))
        }
        return cancelled() ? .init(availability: .limited, entries: []) : .init(availability: .ready, entries: entries)
    }

    private struct DelimitedGroup {
        let token: Int
        let closing: String
        let blockDepth: Int
        var commas: [Int] = []
    }
    private static let closingDelimiters = ["(": ")", "[": "]", "{": "}", "<<": ">>"]

    static func callParameters(_ query: EditorCallParameterQuery, in source: NSString,
                               cancelled: @Sendable () -> Bool) -> EditorCallParameterQuery.Result? {
        guard !query.tokens.contains(where: { $0.kind == .comment && NSLocationInRange(query.caret, $0.range) }) else { return nil }
        let code = query.tokens.filter { $0.kind != .comment }
        guard let definitions = localDefinitions(query.outline.entries, at: query.caret, in: source, tokens: code, cancelled: cancelled),
              !definitions.isEmpty else { return nil }
        let openings = Set(definitions.compactMap(\.parametersOffset))
        var signatures: [Int: [String]] = [:]
        var groups: [DelimitedGroup] = []
        var blockDepth = 0
        var selected: (token: Int, argument: Int)?
        for (index, item) in code.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return nil }
            if item.kind == .keyword {
                switch source.substring(with: item.range) {
                case "do", "fn": blockDepth += 1
                case "end": blockDepth = max(0, blockDepth - 1)
                default: break
                }
            }
            guard item.kind == .punctuation else { continue }
            let punctuation = source.substring(with: item.range)
            let offset = item.range.location
            switch punctuation {
            case "(", "[", "{", "<<":
                guard groups.count < 128, let close = closingDelimiters[punctuation] else { return nil }
                groups.append(.init(token: index, closing: close, blockDepth: blockDepth))
            case ",":
                guard let last = groups.indices.last, groups[last].blockDepth == blockDepth else { continue }
                if groups[last].commas.count < 33 { groups[last].commas.append(offset) }
            case ")", "]", "}", ">>":
                guard let group = groups.popLast(), group.closing == punctuation else { return nil }
                guard punctuation == ")", group.commas.count <= 32 else { continue }
                let start = code[group.token].range.location
                if openings.contains(start) {
                    let arguments = zip([start + 1] + group.commas.map { $0 + 1 }, group.commas + [offset]).map { lower, upper in
                        source.substring(with: .init(location: lower, length: upper - lower)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if arguments == [""] { signatures[start] = [] }
                    else if arguments.allSatisfy({ !$0.isEmpty }) { signatures[start] = arguments }
                }
                if selected == nil, start < query.caret, query.caret <= offset, group.token > 0,
                   code[group.token - 1].kind == .function, NSMaxRange(code[group.token - 1].range) == start {
                    selected = (group.token - 1, group.commas.prefix { $0 < query.caret }.count + 1)
                }
            default: break
            }
        }
        guard let selected, !cancelled(), !openings.contains(NSMaxRange(code[selected.token].range)) else { return nil }
        let prefix = selected.token > 0 ? source.substring(with: code[selected.token - 1].range) : ""
        guard ![".", "&", "@"].contains(prefix), !functions.contains(prefix) else { return nil }
        let name = source.substring(with: code[selected.token].range)
        let argument = selected.argument + (prefix == "|>" ? 1 : 0)
        var candidates: [EditorCallParameterQuery.Candidate] = []
        var hasMore = false
        for entry in definitions where entry.title.utf16.elementsEqual(name.utf16) {
            guard let open = entry.parametersOffset, let parameters = signatures[open], parameters.count >= argument
                || parameters.isEmpty && argument == 1 else { continue }
            let signature = name + "(" + parameters.joined(separator: ", ") + ")"
            guard signature.utf16.count <= 512 else { continue }
            if candidates.count == 8 { hasMore = true; break }
            candidates.append(.init(signature: signature, parameter: parameters.indices.contains(argument - 1) ? parameters[argument - 1] : nil,
                                    entry: entry, argumentTemplate: nil))
        }
        guard !candidates.isEmpty else { return nil }
        return .init(name: name, argument: argument, candidates: candidates, hasMore: hasMore, emptyArguments: nil)
    }

    private enum Block {
        case module(Int), ordinary, quoted, protocolBody
    }

    private static func localDefinitions(_ entries: [EditorDocumentOutline.Entry], at caret: Int, in source: NSString,
                                         tokens: [TextSyntaxToken], cancelled: () -> Bool) -> [EditorDocumentOutline.Entry]? {
        let declared = Dictionary(uniqueKeysWithValues: entries.filter { $0.parametersOffset != nil }.map { ($0.offset, $0) })
        var moduleOpenings: [Int: Block] = [:]
        var blocks: [Block] = []
        var ownerAtCaret: Int?
        var checkedCaret = false
        var local: [Int: [EditorDocumentOutline.Entry]] = [:]
        for (index, item) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return nil }
            if !checkedCaret, item.range.location >= caret {
                checkedCaret = true
                for block in blocks.reversed() {
                    if case .ordinary = block { continue }
                    if case .module(let owner) = block { ownerAtCaret = owner }
                    break
                }
            }
            guard item.kind == .keyword else { continue }
            let word = source.substring(with: item.range)
            if modules.contains(word) {
                // Require a literal, dotted module name followed by a block.
                var nameEnd = index + 1
                guard tokens.indices.contains(nameEnd), tokens[nameEnd].kind == .type else { return nil }
                while tokens.indices.contains(nameEnd + 2), tokens[nameEnd + 1].kind == .punctuation,
                      source.substring(with: tokens[nameEnd + 1].range) == ".", tokens[nameEnd + 2].kind == .type {
                    nameEnd += 2
                }
                let body = nameEnd + 1
                guard tokens.indices.contains(body), tokens[body].kind == .keyword, source.substring(with: tokens[body].range) == "do",
                      word != "defimpl" else { return nil }
                moduleOpenings[body] = word == "defmodule" ? .module(item.range.location) : .protocolBody
            } else if word == "do" || word == "fn" {
                let quote = word == "do" && index > 0 && tokens[index - 1].kind == .keyword
                    && source.substring(with: tokens[index - 1].range) == "quote"
                blocks.append(moduleOpenings[index] ?? (quote ? .quoted : .ordinary))
            } else if word == "end" {
                guard !blocks.isEmpty else { return nil }
                blocks.removeLast()
            } else if let entry = declared[item.range.location], case .module(let owner) = blocks.last {
                local[owner, default: []].append(entry)
            }
        }
        guard blocks.isEmpty, let ownerAtCaret else { return nil }
        return local[ownerAtCaret]
    }
}
