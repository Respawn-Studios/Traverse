import Foundation

/// The editor keeps quoted text and its interpolations opaque to navigation.
enum EditorPowerShellSyntax {
    private static let keywords: Set<String> = [
        "begin", "break", "catch", "class", "clean", "configuration", "continue", "data", "do", "dynamicparam",
        "else", "elseif", "end", "enum", "exit", "filter", "finally", "for", "foreach", "from", "function",
        "if", "in", "param", "process", "return", "switch", "throw", "trap", "try", "until", "using", "var",
        "while", "workflow",
    ]
    private static let operators: Set<String> = [
        "-and", "-as", "-band", "-bnot", "-bor", "-bxor", "-contains", "-eq", "-f", "-ge", "-gt", "-in",
        "-is", "-isnot", "-join", "-le", "-like", "-lt", "-match", "-ne", "-not", "-notcontains", "-notin",
        "-notlike", "-notmatch", "-or", "-replace", "-shl", "-shr", "-split", "-xor",
    ]
    private static let functions: Set<String> = ["filter", "function", "workflow"]
    private static let types: Set<String> = ["class", "configuration", "enum"]
    private static let numericMultipliers: Set<String> = ["kb", "mb", "gb", "tb", "pb"]
    private static let integerSuffixes: Set<String> = ["", "y", "uy", "s", "us", "l", "u", "ul", "n"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if try comment(&cursor) { try cursor.emit(start, .comment); continue }
                    if try quoted(&cursor, depth: 0) { try cursor.emit(start, .string); continue }
                    if unit == 96 {
                        try escape(&cursor)
                        try cursor.emit(start, .string)
                        continue
                    }
                    if (unit == 36 || unit == 64), try variable(&cursor) {
                        let word = cursor.index - start <= 16 ? String(decoding: units[start..<cursor.index], as: UTF16.self).lowercased() : ""
                        try cursor.emit(start, ["$true", "$false", "$null"].contains(word) ? .literal : .property)
                        continue
                    }
                    if identifierStart(unit) || unit == 45 && cursor.index + 1 < units.count && identifierStart(units[start + 1]) {
                        try cursor.advance()
                        while cursor.index < units.count, wordUnit(units[cursor.index]) { try cursor.advance() }
                        if stylesWords, cursor.index - start <= 128 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            let lower = word.lowercased()
                            if keywords.contains(lower) || operators.contains(lower)
                                || (lower.hasPrefix("-i") || lower.hasPrefix("-c")) && operators.contains("-" + lower.dropFirst(2)) {
                                try cursor.emit(start, .keyword)
                            } else if unit == 45 { try cursor.emit(start, .property) }
                            else if cursor.at(start - 1, 91), cursor.at(cursor.index, 93) { try cursor.emit(start, .type) }
                            else if word.contains("-") { try cursor.emit(start, .function) }
                        }
                        continue
                    }
                    if EditorLexicalCursor.digit(unit) || unit == 46 && start + 1 < units.count && EditorLexicalCursor.digit(units[start + 1]) {
                        let valid = try number(&cursor)
                        if stylesWords, valid { try cursor.emit(start, .number) }
                        continue
                    }
                    try cursor.advance()
                    switch unit {
                    case 33, 38, 40, 41, 42, 43, 44, 45, 46, 47, 58, 59, 61, 63, 91, 93, 123, 124, 125:
                        try cursor.emit(start, .punctuation)
                    default: break
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func wordUnit(_ unit: UInt16) -> Bool {
        identifierStart(unit) || EditorLexicalCursor.digit(unit) || unit == 45
    }

    private static func identifierStart(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 && quoteFamily(unit) == nil
    }

    private static func newline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }

    private static func number(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        let radix: Int
        if cursor.at(start, 48), cursor.at(start + 1, 88) || cursor.at(start + 1, 120) { radix = 16 }
        else if cursor.at(start, 48), cursor.at(start + 1, 66) || cursor.at(start + 1, 98) { radix = 2 }
        else { radix = 10 }
        if radix != 10 { try cursor.advance(2) }
        func digits() throws -> Bool {
            let beginning = cursor.index
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                let valid = switch radix {
                case 2: unit == 48 || unit == 49
                case 16: EditorLexicalCursor.digit(unit) || (65...70).contains(unit) || (97...102).contains(unit)
                default: EditorLexicalCursor.digit(unit)
                }
                guard valid else { break }
                try cursor.advance()
            }
            return cursor.index > beginning
        }
        var valid = try digits()
        var real = false
        if radix == 10 {
            let next = cursor.index + 1
            if cursor.at(cursor.index, 46), next < cursor.units.count,
               EditorLexicalCursor.digit(cursor.units[next]) || cursor.at(next, 69) || cursor.at(next, 101) {
                real = true
                try cursor.advance()
                let fraction = try digits()
                valid = valid || fraction
            }
            if cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101) {
                real = true
                try cursor.advance()
                if cursor.at(cursor.index, 43) || cursor.at(cursor.index, 45) { try cursor.advance() }
                let exponent = try digits()
                valid = valid && exponent
            }
        }
        let end = cursor.index
        while cursor.index < cursor.units.count,
              EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) { try cursor.advance() }
        guard valid, cursor.index - end <= 4 else { return false }
        var suffix = String(decoding: cursor.units[end..<cursor.index], as: UTF16.self).lowercased()
        if suffix.count >= 2, numericMultipliers.contains(String(suffix.suffix(2))) { suffix.removeLast(2) }
        if real { return suffix.isEmpty || suffix == "d" || suffix == "l" }
        return integerSuffixes.contains(suffix) || radix == 10 && suffix == "d"
    }

    private static func quoteFamily(_ unit: UInt16) -> UInt16? {
        switch unit {
        case 39, 0x2018...0x201B: 39
        case 34, 0x201C...0x201F: 34
        default: nil
        }
    }

    private static func escape(_ cursor: inout EditorLexicalCursor) throws {
        try cursor.advance()
        if cursor.index < cursor.units.count {
            let crlf = cursor.at(cursor.index, 13) && cursor.at(cursor.index + 1, 10)
            try cursor.advance(crlf ? 2 : 1)
        }
    }

    private static func comment(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        if cursor.at(start, 35), start == 0 || !wordUnit(cursor.units[start - 1]) {
            while cursor.index < cursor.units.count, !newline(cursor.units[cursor.index]) { try cursor.advance() }
            return true
        }
        guard cursor.at(start, 60), cursor.at(start + 1, 35) else { return false }
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 35), cursor.at(cursor.index + 1, 62) { try cursor.advance(2); break }
            try cursor.advance()
        }
        return true
    }

    private static func variable(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index, next = start + 1
        let dollar = cursor.at(start, 36)
        if dollar, cursor.at(next, 123) {
            try cursor.advance(2)
            while cursor.index < cursor.units.count {
                if cursor.at(cursor.index, 96) { try escape(&cursor); continue }
                let closed = cursor.at(cursor.index, 125)
                try cursor.advance()
                if closed { break }
            }
            return true
        }
        guard next < cursor.units.count else { return false }
        let first = cursor.units[next]
        if dollar, [36, 63, 94].contains(first) { try cursor.advance(2); return true }
        guard identifierStart(first) || EditorLexicalCursor.digit(first) else { return false }
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            guard identifierStart(unit) || EditorLexicalCursor.digit(unit) || unit == 58 else { break }
            try cursor.advance()
        }
        return true
    }

    private static func quoted(_ cursor: inout EditorLexicalCursor, depth: Int) throws -> Bool {
        let start = cursor.index
        let here = cursor.at(start, 64)
        let mark = start + (here ? 1 : 0)
        guard mark < cursor.units.count, let quote = quoteFamily(cursor.units[mark]) else { return false }
        guard depth <= 24 else { throw EditorLexicalStop.tokenBudget }
        if here {
            let beforeNewline = try cursor.horizontalEnd(mark + 1)
            guard beforeNewline < cursor.units.count, newline(cursor.units[beforeNewline]) else { return false }
            try cursor.advance(beforeNewline - start)
        } else { try cursor.advance() }
        while cursor.index < cursor.units.count {
            let offset = cursor.index, unit = cursor.units[offset]
            if quoteFamily(unit) == quote {
                if here {
                    if offset > 0, newline(cursor.units[offset - 1]), cursor.at(offset + 1, 64) {
                        try cursor.advance(2)
                        return true
                    }
                } else {
                    try cursor.advance()
                    guard cursor.index < cursor.units.count, quoteFamily(cursor.units[cursor.index]) == quote else { return true }
                    try cursor.advance()
                    continue
                }
            }
            if quote == 34, unit == 96 { try escape(&cursor) }
            else if quote == 34, unit == 36, cursor.at(offset + 1, 40) {
                try cursor.advance(2)
                try subexpression(&cursor, depth: depth + 1)
            } else if quote == 34, unit == 36, try variable(&cursor) { continue }
            else { try cursor.advance() }
        }
        return true
    }

    private static func subexpression(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        var nesting = 1
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if try comment(&cursor) || quoted(&cursor, depth: depth) { continue }
            if unit == 96 { try escape(&cursor); continue }
            if unit == 36, try variable(&cursor) { continue }
            try cursor.advance()
            if unit == 40 { nesting += 1 }
            if unit == 41 { nesting -= 1 }
            if nesting == 0 { return }
        }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        delimiters: EditorDelimiterWalk.Capture?, cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        guard let delimiters else { return .init(availability: .limited, entries: []) }
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var parents: [Int] = []
        for token in tokens where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range).lowercased()
            guard functions.contains(word) || types.contains(word),
                  let location = lines.location(at: token.range.location), location.column <= 257 else { continue }
            let beginning = token.range.location + 1 - location.column
            let prefix = source.substring(with: .init(location: beginning, length: token.range.location - beginning))
                .trimmingCharacters(in: .whitespaces)
            guard prefix.isEmpty || prefix.last == "{" || prefix.last == ";",
                  let header = declaration(after: NSMaxRange(token.range), in: source, matches: delimiters.matches) else { continue }
            while let end = parents.last, end <= token.range.location { parents.removeLast() }
            guard entries.count < EditorDocumentOutline.maximumEntries else { return .init(availability: .limited, entries: entries, scopes: scopes) }
            let entry = EditorDocumentOutline.Entry(title: header.name, line: location.line, offset: token.range.location,
                depth: parents.count, kind: functions.contains(word) ? .function : .type,
                parametersOffset: header.parameters, bodyOpening: header.opening)
            entries.append(entry)
            if let end = delimiters.matches.matchingOffsets(at: .init(location: header.opening, length: 1))?.1 {
                parents.append(end + 1)
                scopes.append(.init(entry: entry, end: end + 1, openingOffset: header.opening))
            }
        }
        return .init(availability: .ready, entries: entries, scopes: scopes)
    }

    private struct Parameter {
        let name: String
        let declaration: String
        let mandatory: Bool
    }

    private static func command(in row: NSRange, source: NSString) -> NSRange? {
        guard row.length <= 1_024 else { return nil }
        var start = row.location
        let end = NSMaxRange(row)
        while start < end, [9, 32].contains(source.character(at: start)) { start += 1 }
        guard start < end, EditorLexicalCursor.asciiIdentifierStart(source.character(at: start)) else { return nil }
        var nameEnd = start + 1
        while nameEnd < end, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: nameEnd))
            || source.character(at: nameEnd) == 45 { nameEnd += 1 }
        guard nameEnd == end || EditorLexicalCursor.white(source.character(at: nameEnd)),
              nameEnd - start <= 128 else { return nil }
        return .init(location: start, length: nameEnd - start)
    }

    static func emptyCommand(in source: NSString, at caret: Int, lines: EditorLineIndex)
        -> (command: NSRange, arguments: NSRange)? {
        guard let position = lines.location(at: caret), let row = lines.contentRange(at: position.line - 1),
              let command = command(in: row, source: source) else { return nil }
        let nameEnd = NSMaxRange(command), end = NSMaxRange(row)
        guard (nameEnd...end).contains(caret), (nameEnd..<end).allSatisfy({ EditorLexicalCursor.horizontal(source.character(at: $0)) })
        else { return nil }
        return (command, .init(location: nameEnd, length: end - nameEnd))
    }

    static func callParameters(_ query: EditorCallParameterQuery, in source: NSString,
                               preparingInsertion: Bool, cancelled: @Sendable () -> Bool) -> EditorCallParameterQuery.Result? {
        let lines = EditorLineIndex(query.text)
        guard let position = lines.location(at: query.caret), let row = lines.contentRange(at: position.line - 1),
              let command = command(in: row, source: source), query.caret >= command.location, !cancelled() else { return nil }
        let start = command.location, nameEnd = NSMaxRange(command)
        let arguments: NSRange?
        if preparingInsertion {
            guard let bare = emptyCommand(in: source, at: query.caret, lines: lines) else { return nil }
            arguments = bare.arguments
            if position.line > 1, let previous = lines.contentRange(at: position.line - 2) {
                let comment = query.tokens.first { $0.kind == .comment && NSIntersectionRange($0.range, previous).length > 0 }
                let end = max(previous.location, min(NSMaxRange(previous), comment?.range.location ?? NSMaxRange(previous)))
                if let last = source.substring(with: .init(location: previous.location, length: end - previous.location))
                    .trimmingCharacters(in: .whitespaces).last, ["|", "&", ",", "\u{60}"].contains(last) { return nil }
            }
        } else { arguments = nil }
        let name = source.substring(with: command)
        guard !keywords.contains(name.lowercased()), source.range(of: "--%", options: .literal, range: row).location == NSNotFound,
              !query.tokens.contains(where: { token in
                  let span = token.range
                  if token.kind == .comment || token.kind == .string {
                      if NSLocationInRange(start, span) || token.kind == .comment && NSLocationInRange(query.caret, span) { return true }
                      return span.location < row.location && NSMaxRange(span) == row.location
                          && token.kind == .string && source.character(at: span.location) == 96
                  }
                  return token.kind == .punctuation && span.length == 1 && span.location >= nameEnd
                      && span.location < query.caret && [59, 124].contains(source.character(at: span.location))
              }) else { return nil }
        let commands = query.outline.entries.filter { entry in
            entry.kind == .function && entry.title.split(separator: ":").last?.lowercased() == name.lowercased()
        }
        guard commands.count == 1, let entry = commands.first, entry.depth == 0,
              entry.title.caseInsensitiveCompare(name) == .orderedSame, entry.offset < start,
              let body = entry.bodyOpening, let capture = EditorDelimiterWalk.capture(in: query.text, syntax: .tokens(query.tokens),
                  language: .powershell, cancelled: cancelled),
              let bodyEnd = capture.matches.matchingOffsets(at: .init(location: body, length: 1))?.1,
              bodyEnd < start, !capture.pairs.contains(where: { $0.opening < start && start <= $0.closing }) else { return nil }
        if preparingInsertion {
            guard body - entry.offset >= 8,
                  source.substring(with: .init(location: entry.offset, length: 8)).lowercased() == "function",
                  !query.tokens.contains(where: { $0.kind == .keyword && $0.range.location > body
                      && NSMaxRange($0.range) < bodyEnd && source.substring(with: $0.range).lowercased() == "dynamicparam" })
            else { return nil }
        }
        let matches = capture.matches
        let opaque = Dictionary(uniqueKeysWithValues: query.tokens.lazy.filter { $0.kind == .comment || $0.kind == .string }
            .map { ($0.range.location, $0) })
        let opening: Int
        if let explicit = entry.parametersOffset { opening = explicit }
        else {
            let limit = min(bodyEnd, body + 1_024)
            var cursor = firstParameterUnit(after: body + 1, before: limit, in: source, matches: matches, opaque: opaque)
            guard cursor + 5 < limit, source.substring(with: .init(location: cursor, length: 5)).lowercased() == "param" else { return nil }
            if preparingInsertion {
                let first = firstParameterUnit(after: body + 1, before: cursor, in: source,
                    matches: matches, opaque: opaque, skippingAttributes: false)
                if first < cursor {
                    let prefix = source.substring(with: .init(location: first, length: cursor - first))
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard prefix == "[cmdletbinding()]" else { return nil }
                }
            }
            cursor = firstParameterUnit(after: cursor + 5, before: limit, in: source, matches: matches, opaque: opaque, skippingAttributes: false)
            guard cursor < limit, source.character(at: cursor) == 40 else { return nil }
            opening = cursor
        }
        guard let closing = matches.matchingOffsets(at: .init(location: opening, length: 1))?.1,
              closing > opening, closing - opening <= 512, !cancelled(),
              let parameters = parameters(in: source, from: opening + 1, to: closing, matches: matches, opaque: opaque,
                                          preparingInsertion: preparingInsertion)
        else { return nil }
        let selected = query.tokens.first { token in
            (token.kind == .property || token.kind == .keyword) && token.range.location >= nameEnd
                && token.range.location <= query.caret && query.caret <= NSMaxRange(token.range)
                && source.character(at: token.range.location) == 45
        }.map { source.substring(with: $0.range).dropFirst().lowercased() }
        let parameter = parameters.first { $0.name.lowercased() == selected }?.declaration
        let signature = entry.title + " (" + parameters.map(\.declaration).joined(separator: ", ") + ")"
        let template = preparingInsertion ? EditorArgumentTemplate(powerShell: parameters.filter(\.mandatory).map(\.name)) : nil
        guard !preparingInsertion || template != nil else { return nil }
        return .init(name: entry.title, argument: nil,
            candidates: [.init(signature: signature, parameter: parameter, entry: entry, argumentTemplate: template)],
            hasMore: false, emptyArguments: arguments)
    }

    private static func firstParameterUnit(after start: Int, before end: Int, in source: NSString,
        matches: EditorDelimiterWalk.MatchIndex, opaque: [Int: TextSyntaxToken], skippingAttributes: Bool = true) -> Int {
        var cursor = start
        while cursor < end {
            let unit = source.character(at: cursor)
            if EditorLexicalCursor.white(unit) { cursor += 1 }
            else if let token = opaque[cursor], token.kind == .comment { cursor = NSMaxRange(token.range) }
            else if skippingAttributes, unit == 91, let closing = matches.matchingOffsets(at: .init(location: cursor, length: 1))?.1, closing < end {
                cursor = closing + 1
            } else { break }
        }
        return min(cursor, end)
    }

    private static func parameters(in source: NSString, from start: Int, to end: Int,
        matches: EditorDelimiterWalk.MatchIndex, opaque: [Int: TextSyntaxToken], preparingInsertion: Bool) -> [Parameter]? {
        var segments: [Range<Int>] = []
        var cursor = start, member = start
        while cursor < end {
            if let token = opaque[cursor] { cursor = NSMaxRange(token.range); continue }
            let unit = source.character(at: cursor)
            if [40, 91, 123].contains(unit) {
                guard let closing = matches.matchingOffsets(at: .init(location: cursor, length: 1))?.1, closing < end else { return nil }
                cursor = closing + 1
                continue
            }
            if unit == 44 {
                guard segments.count < 32 else { return nil }
                segments.append(member..<cursor)
                member = cursor + 1
            }
            cursor += 1
        }
        segments.append(member..<end)
        var result: [Parameter] = [], names = Set<String>()
        for segment in segments {
            let start = firstParameterUnit(after: segment.lowerBound, before: segment.upperBound, in: source,
                matches: matches, opaque: opaque)
            if start == segment.upperBound, segments.count == 1 { return [] }
            guard start + 1 < segment.upperBound, source.character(at: start) == 36,
                  EditorLexicalCursor.asciiIdentifierStart(source.character(at: start + 1)) else { return nil }
            var nameEnd = start + 2
            while nameEnd < segment.upperBound, EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: nameEnd)) { nameEnd += 1 }
            let next = firstParameterUnit(after: nameEnd, before: segment.upperBound, in: source,
                matches: matches, opaque: opaque, skippingAttributes: false)
            guard next == segment.upperBound || source.character(at: next) == 61 else { return nil }
            let name = source.substring(with: .init(location: start + 1, length: nameEnd - start - 1))
            guard names.insert(name.lowercased()).inserted else { return nil }
            let declaration = source.substring(with: .init(location: segment.lowerBound, length: segment.count))
                .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            let mandatory: Bool
            if preparingInsertion {
                guard let role = staticRequirement(segment.lowerBound..<start, in: source, matches: matches,
                    opaque: opaque, hasDefault: next != segment.upperBound) else { return nil }
                mandatory = role
            } else { mandatory = false }
            result.append(.init(name: name, declaration: declaration, mandatory: mandatory))
        }
        return result
    }

    private static let staticParameterTypes: Set<String> = [
        "array", "bool", "byte", "char", "datetime", "decimal", "double", "float", "guid", "hashtable", "int",
        "int16", "int32", "int64", "long", "object", "sbyte", "short", "single", "string", "switch", "uint",
        "uint16", "uint32", "uint64", "ulong", "ushort",
    ]

    /// Lay out one declared parameter set only. A value-dependent attribute,
    /// a competing set, or a mandatory switch with no value withholds insertion.
    private static func staticRequirement(_ prefix: Range<Int>, in source: NSString, matches: EditorDelimiterWalk.MatchIndex,
        opaque: [Int: TextSyntaxToken], hasDefault: Bool) -> Bool? {
        var cursor = prefix.lowerBound
        var mandatory: Bool?
        var type: String?
        while cursor < prefix.upperBound {
            cursor = firstParameterUnit(after: cursor, before: prefix.upperBound, in: source,
                matches: matches, opaque: opaque, skippingAttributes: false)
            if cursor == prefix.upperBound { break }
            guard source.character(at: cursor) == 91,
                  let closing = matches.matchingOffsets(at: .init(location: cursor, length: 1))?.1,
                  closing < prefix.upperBound else { return nil }
            let declaration = source.substring(with: .init(location: cursor + 1, length: closing - cursor - 1))
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if declaration.hasPrefix("parameter("), declaration.hasSuffix(")") {
                guard mandatory == nil, let requirement = requirement(in: declaration.dropFirst(10).dropLast())
                else { return nil }
                mandatory = requirement
            } else {
                let spelling = declaration.hasSuffix("[]") ? String(declaration.dropLast(2)) : declaration
                let simple = spelling.hasPrefix("system.") ? String(spelling.dropFirst(7)) : spelling
                guard type == nil, staticParameterTypes.contains(simple), simple != "switch" || declaration == "switch"
                else { return nil }
                type = simple
            }
            cursor = closing + 1
        }
        let required = mandatory == true
        return required && (type == "switch" || hasDefault) ? nil : required
    }

    private static func requirement(in arguments: Substring) -> Bool? {
        if arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        var required = false
        var seen = Set<String>()
        for part in arguments.split(separator: ",", omittingEmptySubsequences: false) {
            let fields = part.split(separator: "=", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let key = fields.first, seen.insert(key).inserted else { return nil }
            switch key {
            case "mandatory":
                guard fields.count == 1 || fields.count == 2 && ["$true", "$false"].contains(fields[1]) else { return nil }
                required = fields.last != "$false"
            case "position":
                guard fields.count == 2, let integer = Int(fields[1]), (0...31).contains(integer) else { return nil }
            default: return nil
            }
        }
        return required
    }

    private static func declaration(after offset: Int, in source: NSString, matches: EditorDelimiterWalk.MatchIndex)
        -> (name: String, parameters: Int?, opening: Int)? {
        let limit = min(source.length, offset + 1024)
        var cursor = offset
        func whitespace() {
            while cursor < limit, EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
        }
        guard cursor < limit, EditorLexicalCursor.white(source.character(at: cursor)) else { return nil }
        whitespace()
        let start = cursor
        guard start < limit, identifierStart(source.character(at: start)) else { return nil }
        while cursor < limit, wordUnit(source.character(at: cursor)) { cursor += 1 }
        if cursor < limit, source.character(at: cursor) == 58 {
            let scope = source.substring(with: .init(location: start, length: cursor - start)).lowercased()
            guard ["global", "local", "private", "script"].contains(scope) else { return nil }
            cursor += 1
            guard cursor < limit, identifierStart(source.character(at: cursor)) else { return nil }
            while cursor < limit, wordUnit(source.character(at: cursor)) { cursor += 1 }
        }
        guard cursor - start <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let name = source.substring(with: .init(location: start, length: cursor - start))
        whitespace()
        var parameters: Int?
        if cursor < limit, source.character(at: cursor) == 40 {
            guard let closing = matches.matchingOffsets(at: .init(location: cursor, length: 1))?.1, closing < limit else { return nil }
            parameters = cursor
            cursor = closing + 1
            whitespace()
        }
        if parameters == nil, cursor < limit, source.character(at: cursor) == 58 {
            cursor += 1
            while cursor < limit {
                let unit = source.character(at: cursor)
                guard wordUnit(unit) || EditorLexicalCursor.white(unit) || unit == 44 || unit == 46 || unit == 91 || unit == 93 else { break }
                cursor += 1
            }
        }
        guard cursor < limit, source.character(at: cursor) == 123 else { return nil }
        return (name, parameters, cursor)
    }
}
