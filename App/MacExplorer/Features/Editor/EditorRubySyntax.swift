import Foundation

/// Syntax presentation for the draft. Literal bodies remain opaque to outline
/// navigation, including source-looking text inside supported here documents.
enum EditorRubySyntax {
    private struct HereDocument {
        let end: Int
        let delimiter: [UInt16]
        let allowsIndent: Bool
    }

    private struct Delimiter {
        let opening: UInt16
        let closing: UInt16
        let interpolates: Bool
        var regularExpression = false
    }

    private static let keywords: Set<String> = [
        "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end",
        "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry", "return",
        "self", "super", "then", "undef", "unless", "until", "when", "while", "yield",
    ]
    private static let allowsValue: Set<String> = ["and", "case", "if", "in", "not", "or", "return", "then", "unless", "when", "yield"]
    private static let paired: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125, 60: 62]
    private static let percentKinds: Set<UInt16> = [113, 81, 119, 87, 105, 73, 114, 115, 120]
    private static let interpolatingPercentKinds: Set<UInt16> = [81, 87, 73, 114, 120]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var cursor = EditorLexicalCursor(units, cancelled: cancelled)
        var rowStart = 0, startsExpression = true
        var pending: [HereDocument] = []
        do {
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                switch unit {
                case 10, 13:
                    try consumeNewline(&cursor)
                    rowStart = cursor.index
                    for document in pending { try consume(document, cursor: &cursor) }
                    pending.removeAll(keepingCapacity: true)
                    rowStart = cursor.index
                    startsExpression = true
                case 9, 32: try cursor.advance()
                case 35:
                    try consumeLine(&cursor)
                    try cursor.emit(start, .comment)
                case 61 where start == rowStart && lineMarker(Array("=begin".utf16), at: start, in: cursor):
                    try consumeBlockComment(&cursor)
                    try cursor.emit(start, .comment)
                    rowStart = cursor.index
                case 95 where start == rowStart && lineMarker(Array("__END__".utf16), at: start, in: cursor, allowsSuffix: false):
                    try cursor.emit(start, .comment, end: units.count)
                    return cursor.finish()
                default:
                    if unit == 60, cursor.at(start + 1, 60),
                       let document = hereDocument(at: start, in: cursor, startsExpression: startsExpression) {
                        guard pending.count < 8 else { return .plain(.stringNesting) }
                        pending.append(document)
                        try cursor.advance(document.end - start)
                        try cursor.emit(start, .string)
                        startsExpression = false
                    } else if try consumeValue(in: &cursor, allowsUnprefixedLiteral: startsExpression, depth: 0) {
                        try cursor.emit(start, .string)
                        startsExpression = false
                    } else if unit == 58, !cursor.at(start - 1, 58), !cursor.at(start + 1, 58),
                              start + 1 < units.count, isNameStart(units[start + 1]) {
                        try cursor.advance()
                        try consumeName(&cursor)
                        try cursor.emit(start, .literal)
                        startsExpression = false
                    } else if isNameStart(unit) {
                        try consumeName(&cursor)
                        let name = cursor.index - start <= 20 ? String(decoding: units[start..<cursor.index], as: UTF16.self) : ""
                        if stylesWords {
                            if keywords.contains(name) { try cursor.emit(start, .keyword) }
                            else if ["true", "false", "nil"].contains(name) { try cursor.emit(start, .literal) }
                            else if (65...90).contains(unit) { try cursor.emit(start, .type) }
                        }
                        startsExpression = allowsValue.contains(name)
                    } else if EditorLexicalCursor.digit(unit) {
                        try cursor.advance()
                        while cursor.index < units.count, EditorLexicalCursor.asciiIdentifierContinuation(units[cursor.index]) {
                            try cursor.advance()
                        }
                        if stylesWords { try cursor.emit(start, .number) }
                        startsExpression = false
                    } else {
                        try cursor.advance()
                        startsExpression = [33, 38, 40, 42, 43, 44, 45, 58, 59, 60, 61, 62, 91, 94, 123, 124].contains(unit)
                        if [40, 41, 44, 59, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                    }
                }
            }
            return cursor.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch let fallback as TextSyntaxResult.Fallback { return .plain(fallback) }
        catch { return .plain(.cancelled) }
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var indents: [Int] = []
        let method = #"^(?:(?:self|[\p{Lu}][\p{L}\p{N}_]*)\.)?[\p{L}_][\p{L}\p{N}_]*[!?=]?"#
        let type = #"^(?:::)?[\p{Lu}][\p{L}\p{N}_]*(?:::[\p{Lu}][\p{L}\p{N}_]*)*"#
        for token in tokens where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range)
            guard ["class", "module", "def"].contains(word), let position = lines.location(at: token.range.location),
                  position.column <= 257, let line = lines.contentRange(at: position.line - 1),
                  source.substring(with: .init(location: line.location, length: position.column - 1))
                    .unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains) else { continue }
            let head = NSMaxRange(token.range), end = NSMaxRange(line)
            guard head < end, EditorLexicalCursor.horizontal(source.character(at: head)) else { continue }
            var nameStart = head
            while nameStart < end, EditorLexicalCursor.horizontal(source.character(at: nameStart)) { nameStart += 1 }
            let suffix = source.substring(with: .init(location: nameStart, length: min(200, end - nameStart)))
            guard let name = suffix.range(of: word == "def" ? method : type, options: .regularExpression),
                  suffix[name].utf16.count <= 180 else { continue }
            let indent = position.column - 1
            while let last = indents.last, last > indent { indents.removeLast() }
            if indents.last != indent {
                guard indents.count < 32 else { return .init(availability: .limited, entries: entries) }
                indents.append(indent)
            }
            guard entries.count < EditorDocumentOutline.maximumEntries else { return .init(availability: .limited, entries: entries) }
            let title = String(suffix[name])
            let parameters: Int?
            if word == "def", indent == 0,
               title.range(of: #"^[a-z_][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil {
                var opener = nameStart + title.utf16.count
                while opener < end, EditorLexicalCursor.horizontal(source.character(at: opener)) { opener += 1 }
                parameters = opener < end && source.character(at: opener) == 40 ? opener : nil
            } else { parameters = nil }
            entries.append(.init(title: title, line: position.line, offset: token.range.location,
                depth: indents.count - 1, kind: word == "def" ? .function : .type, parametersOffset: parameters))
        }
        return .init(availability: .ready, entries: entries)
    }

    static func callParameter(formals: [String], arguments: [String], position: Int?) -> String? {
        guard let position, position > 0, let current = arguments.last,
              !arguments.contains(where: { $0.hasPrefix("*") || $0 == "..." || $0.contains("=>") }) else { return nil }
        if let label = keywordLabel(current) {
            let options = formals.filter { keywordLabel($0) == label }
            return options.count == 1 ? options[0] : nil
        }
        guard !current.hasPrefix("&"), !arguments.dropLast().contains(where: { keywordLabel($0) != nil || $0.hasPrefix("&") })
        else { return nil }
        let positional = formals.prefix { keywordLabel($0) == nil && !$0.hasPrefix("**") && !$0.hasPrefix("&") }
        let hasRequiredAfterDefault = positional.drop(while: { !$0.contains("=") }).contains { !$0.contains("=") }
        guard positional.indices.contains(position - 1),
              !positional.contains(where: { $0.hasPrefix("*") || $0.hasPrefix("(") || $0 == "..." }),
              !hasRequiredAfterDefault else { return nil }
        return positional[position - 1]
    }

    static func requiredArguments(_ formals: [String]) -> [(prefix: String, name: String)]? {
        var arguments: [(String, String)] = []
        var names = Set<String>()
        var sawDefault = false, sawKeyword = false
        for formal in formals {
            let name = formal.prefix { $0.asciiValue.map { EditorLexicalCursor.asciiIdentifierContinuation(UInt16($0)) } == true }
            guard let first = name.utf16.first, first == 95 || (97...122).contains(first),
                  !keywords.contains(String(name)), !["true", "false", "nil"].contains(name), names.insert(String(name)).inserted else {
                return nil
            }
            let remainder = formal[name.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.hasPrefix(":"), !remainder.hasPrefix("::") {
                sawKeyword = true
                if remainder == ":" { arguments.append((name + ": ", String(name))) }
            } else if !sawKeyword, remainder.hasPrefix("="), !remainder.hasPrefix("=="), !remainder.hasPrefix("=>"), remainder.count > 1 {
                sawDefault = true
            } else if !sawKeyword, !sawDefault, remainder.isEmpty {
                arguments.append(("", String(name)))
            } else { return nil }
        }
        return arguments
    }

    static func hasSimpleMethodEnd(after signature: Int, before call: Int, in source: NSString,
                                  tokens: [TextSyntaxToken]) -> Bool {
        let signatureLine = source.lineRange(for: .init(location: signature, length: 0))
        let body = NSMaxRange(signatureLine)
        guard signature + 1 < body, body < call,
              source.substring(with: .init(location: signature + 1, length: body - signature - 1))
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let blocked: Set<String> = ["alias", "begin", "case", "class", "def", "do", "else", "elsif", "ensure", "for", "if",
                                    "module", "rescue", "then", "undef", "unless", "until", "when", "while"]
        var closing: NSRange?
        for token in tokens where token.kind == .keyword && (body..<call).contains(token.range.location) {
            let word = source.substring(with: token.range)
            if blocked.contains(word) { return false }
            if word == "end" {
                guard closing == nil, source.lineRange(for: token.range).location == token.range.location else { return false }
                closing = token.range
            }
        }
        guard let closing, NSMaxRange(closing) < call else { return false }
        return source.substring(with: .init(location: NSMaxRange(closing), length: call - NSMaxRange(closing)))
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && source.lineRange(for: .init(location: call, length: 0)).location == call
    }

    private static func keywordLabel(_ text: String) -> Substring? {
        guard let colon = text.firstIndex(of: ":"), !text[colon...].hasPrefix("::"),
              text[..<colon].range(of: #"^[a-z_][a-zA-Z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
        return text[..<colon]
    }

    private static func isNameStart(_ unit: UInt16) -> Bool { EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 }

    private static func consumeName(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count,
              isNameStart(cursor.units[cursor.index]) || EditorLexicalCursor.digit(cursor.units[cursor.index]) {
            try cursor.advance()
        }
        if cursor.at(cursor.index, 33) || cursor.at(cursor.index, 63) { try cursor.advance() }
    }

    private static func consumeLine(_ cursor: inout EditorLexicalCursor) throws {
        while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) { try cursor.advance() }
    }

    private static func consumeNewline(_ cursor: inout EditorLexicalCursor) throws {
        if cursor.at(cursor.index, 13) { try cursor.advance() }
        if cursor.at(cursor.index, 10) { try cursor.advance() }
    }

    private static func lineMarker(_ marker: [UInt16], at index: Int, in cursor: EditorLexicalCursor,
                                   allowsSuffix: Bool = true) -> Bool {
        let end = index + marker.count
        guard end <= cursor.units.count, cursor.units[index..<end].elementsEqual(marker) else { return false }
        return end == cursor.units.count || cursor.at(end, 10) || cursor.at(end, 13)
            || (allowsSuffix && EditorLexicalCursor.horizontal(cursor.units[end]))
    }

    private static func consumeBlockComment(_ cursor: inout EditorLexicalCursor) throws {
        let endMarker = Array("=end".utf16)
        try consumeLine(&cursor)
        try consumeNewline(&cursor)
        while cursor.index < cursor.units.count {
            let ends = lineMarker(endMarker, at: cursor.index, in: cursor)
            try consumeLine(&cursor)
            try consumeNewline(&cursor)
            if ends { return }
        }
    }

    private static func hereDocument(at start: Int, in cursor: EditorLexicalCursor, startsExpression: Bool) -> HereDocument? {
        var index = start + 2
        let indented = cursor.at(index, 45) || cursor.at(index, 126)
        if indented { index += 1 }
        guard index < cursor.units.count else { return nil }
        let quote = [34, 39, 96].contains(cursor.units[index]) ? cursor.units[index] : nil
        if quote != nil { index += 1 }
        guard index < cursor.units.count, EditorLexicalCursor.asciiIdentifierStart(cursor.units[index]),
              startsExpression || indented || quote != nil
                || (start > 0 && EditorLexicalCursor.horizontal(cursor.units[start - 1]) && (65...90).contains(cursor.units[index]))
        else { return nil }
        let first = index
        while index < cursor.units.count, index - first < 128, EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[index]) {
            index += 1
        }
        guard index - first < 128 else { return nil }
        let delimiter = Array(cursor.units[first..<index])
        if let quote {
            guard cursor.at(index, quote) else { return nil }
            index += 1
        }
        return .init(end: index, delimiter: delimiter, allowsIndent: indented)
    }

    private static func consume(_ document: HereDocument, cursor: inout EditorLexicalCursor) throws {
        let start = cursor.index
        while cursor.index < cursor.units.count {
            let first = document.allowsIndent ? try cursor.horizontalEnd(cursor.index) : cursor.index
            try consumeLine(&cursor)
            let matches = cursor.units[first..<cursor.index].elementsEqual(document.delimiter)
            try consumeNewline(&cursor)
            if matches { break }
        }
        try cursor.emit(start, .string)
    }

    private static func consumeValue(in cursor: inout EditorLexicalCursor, allowsUnprefixedLiteral: Bool, depth: Int) throws -> Bool {
        guard cursor.index < cursor.units.count else { return false }
        let unit = cursor.units[cursor.index]
        let delimiter: Delimiter
        if [34, 39, 96].contains(unit) {
            delimiter = .init(opening: unit, closing: unit, interpolates: unit != 39)
            try cursor.advance()
        } else if unit == 37 {
            let type = cursor.index + 1
            guard type < cursor.units.count else { return false }
            let explicit = percentKinds.contains(cursor.units[type])
            let opening = type + (explicit ? 1 : 0)
            guard (explicit || allowsUnprefixedLiteral), opening < cursor.units.count else { return false }
            let character = cursor.units[opening]
            guard (33...126).contains(character), !EditorLexicalCursor.asciiIdentifierContinuation(character) else { return false }
            delimiter = .init(opening: character, closing: paired[character] ?? character,
                interpolates: !explicit || interpolatingPercentKinds.contains(cursor.units[type]),
                regularExpression: explicit && cursor.units[type] == 114)
            try cursor.advance(opening + 1 - cursor.index)
        } else if unit == 47, allowsUnprefixedLiteral {
            delimiter = .init(opening: unit, closing: unit, interpolates: true, regularExpression: true)
            try cursor.advance()
        } else { return false }
        try consumeDelimited(delimiter, in: &cursor, depth: depth)
        return true
    }

    private static func consumeDelimited(_ delimiter: Delimiter, in cursor: inout EditorLexicalCursor, depth: Int) throws {
        guard depth < 16 else { throw TextSyntaxResult.Fallback.stringNesting }
        var localDepth = 1, insideSet = false
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if unit == 92 { try cursor.advance(min(2, cursor.units.count - cursor.index)); continue }
            if delimiter.interpolates, unit == 35, cursor.at(cursor.index + 1, 123) {
                try cursor.advance(2)
                try consumeInterpolation(&cursor, depth: depth + 1)
                continue
            }
            try cursor.advance()
            if delimiter.regularExpression, delimiter.opening != 91, unit == 91 { insideSet = true; continue }
            if insideSet { if unit == 93 { insideSet = false }; continue }
            if unit == delimiter.closing {
                localDepth -= 1
                if localDepth == 0 {
                    if delimiter.regularExpression {
                        while cursor.index < cursor.units.count, [101, 105, 109, 110, 111, 115, 117, 120].contains(cursor.units[cursor.index]) {
                            try cursor.advance()
                        }
                    }
                    return
                }
            } else if unit == delimiter.opening {
                localDepth += 1
                guard localDepth <= 32 else { throw TextSyntaxResult.Fallback.stringNesting }
            }
        }
    }

    private static func consumeInterpolation(_ cursor: inout EditorLexicalCursor, depth: Int) throws {
        var braces = 1
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if unit == 35 { try consumeLine(&cursor); continue }
            if try consumeValue(in: &cursor, allowsUnprefixedLiteral: false, depth: depth) { continue }
            if unit == 123 { braces += 1 }
            if unit == 125 { braces -= 1 }
            try cursor.advance()
            if braces == 0 { return }
            guard braces <= 32 else { throw TextSyntaxResult.Fallback.stringNesting }
        }
    }
}
