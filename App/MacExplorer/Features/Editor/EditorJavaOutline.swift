import Foundation

/// Java sources share the definition entries and delimiter proof used by the
/// C-family outline. These headers are bounded observations of the live draft.
enum EditorJavaOutline {
    private static let introducers: Set<String> = ["class", "interface", "enum", "record"]
    private static let modifiers: Set<Substring> = ["abstract", "default", "final", "native", "non-sealed", "private",
        "protected", "public", "sealed", "static", "strictfp", "synchronized", "transient", "volatile"]
    private static let statements: Set<Substring> = ["assert", "case", "else", "return", "throw", "new", "yield", "this", "super"]

    static func declaration(for token: TextSyntaxToken, in source: NSString, lines: EditorLineIndex,
                            pairs: EditorDelimiterWalk.MatchIndex?) -> EditorCFamilyOutline.Declaration? {
        guard token.kind == .keyword || token.kind == .function || token.kind == .type,
              token.range.length <= 128, let location = lines.location(at: token.range.location),
              location.column <= 257 else { return nil }
        let word = source.substring(with: token.range)
        let start = token.range.location + 1 - location.column
        let prefix = source.substring(with: .init(location: start, length: location.column - 1))
        let indent = prefix.utf16.prefix { $0 == 32 || $0 == 9 }.count
        let remainder = withoutModifiers(prefix)
        let end = NSMaxRange(token.range)
        let limit = min(end + 2_048, source.length)
        if introducers.contains(word), remainder.isEmpty || word == "interface" && remainder == "@" {
            guard end < limit, EditorLexicalCursor.white(source.character(at: end)) else { return nil }
            let tail = source.substring(with: .init(location: end, length: limit - end)).drop(while: \.isWhitespace)
            guard let name = identifier(tail), !introducers.contains(String(name)) else { return nil }
            var headerStart = limit - tail.utf16.count + name.utf16.count
            if word == "record" {
                let suffix = tail[name.endIndex...]
                guard let opening = suffix.firstIndex(of: "("), typeSpelling(suffix[..<opening]),
                      let after = afterParameters(at: headerStart + suffix[..<opening].utf16.count, through: limit, pairs: pairs) else { return nil }
                headerStart = after
            }
            guard let terminal = headerEnd(after: headerStart, through: limit, in: source), terminal.mark == "{",
                  typeSpelling(terminal.tail) else { return nil }
            return .init(name: String(name), kind: .type, line: location.line, indent: indent,
                         bodyOpening: verifiedBody(terminal.offset, in: pairs))
        }

        guard token.kind != .keyword, identifier(word[...]) == word[...], !statements.contains(word[...]),
              !remainder.split(whereSeparator: \.isWhitespace).contains(where: statements.contains),
              typeSpelling(remainder[...]), !remainder.hasSuffix("."),
              let opening = firstCode(after: end, through: limit, in: source), source.character(at: opening) == 40,
              let after = afterParameters(at: opening, through: limit, pairs: pairs),
              let terminal = headerEnd(after: after, through: limit, in: source) else { return nil }
        // A bare call with a semicolon has no return type and is not an
        // abstract declaration. A constructor is recognizable by its body.
        if remainder.isEmpty && (word.first?.isUppercase != true || terminal.mark != "{") { return nil }
        let tail = terminal.tail.drop(while: \.isWhitespace)
        guard tail.isEmpty || tail.hasPrefix("throws ") && typeSpelling(tail.dropFirst(7)) else { return nil }
        return .init(name: word, kind: .function, line: location.line, indent: indent,
            bodyOpening: terminal.mark == "{" ? verifiedBody(terminal.offset, in: pairs) : nil,
            parametersOffset: remainder.isEmpty ? nil : opening)
    }

    /// A fixed argument has a type and a regular binding. Type annotations and
    /// explicit receivers are left to signature display.
    static func argumentBinding(_ parameter: String) -> (name: String, variadic: Bool)? {
        var pieces = parameter.split(whereSeparator: \.isWhitespace)[...]
        if pieces.first == "final" { pieces = pieces.dropFirst() }
        guard pieces.count >= 2, var name = pieces.last else { return nil }
        let hasTrailingBrackets = name.hasSuffix("[]")
        while name.hasSuffix("[]") { name = name.dropLast(2) }
        var type = pieces.dropLast().joined(separator: " ")[...]
        let variadic = type.hasSuffix("...")
        if variadic { type = type.dropLast(3) }
        let base = type.drop(while: \.isWhitespace).prefix { !"<.[".contains($0) && !$0.isWhitespace }
        guard identifier(name) == name, identifier(base) == base, name != "_", name != "this", base != "void",
              !statements.contains(name), typeSpelling(type), !type.contains("..."), !variadic || !hasTrailingBrackets else { return nil }
        return (String(name), variadic)
    }

    private static func withoutModifiers(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.drop(while: { word in
            if modifiers.contains(word) { return true }
            return word.first == "@" && word.dropFirst().split(separator: ".", omittingEmptySubsequences: false).allSatisfy { identifier($0) == $0 }
                && word.count > 1
        }).joined(separator: " ")
    }

    private static func afterParameters(at offset: Int, through limit: Int, pairs: EditorDelimiterWalk.MatchIndex?) -> Int? {
        guard let match = pairs?.matchingOffsets(at: .init(location: offset, length: 1)),
              match.1 > offset, match.1 < limit else { return nil }
        return match.1 + 1
    }

    private static func verifiedBody(_ offset: Int, in pairs: EditorDelimiterWalk.MatchIndex?) -> Int? {
        guard let bounds = pairs?.matchingOffsets(at: .init(location: offset, length: 1)), bounds.1 > offset else { return nil }
        return offset
    }

    private static func headerEnd(after offset: Int, through limit: Int, in source: NSString)
        -> (tail: Substring, mark: Character, offset: Int)? {
        guard offset < limit else { return nil }
        let text = source.substring(with: .init(location: offset, length: limit - offset))
        guard let terminal = text.firstIndex(where: { "{;=}".contains($0) }), "{;".contains(text[terminal]) else { return nil }
        return (text[..<terminal], text[terminal], offset + text[..<terminal].utf16.count)
    }

    private static func firstCode(after start: Int, through limit: Int, in source: NSString) -> Int? {
        var offset = start
        while offset < limit, EditorLexicalCursor.white(source.character(at: offset)) { offset += 1 }
        return offset < limit ? offset : nil
    }

    private static func typeSpelling(_ text: Substring) -> Bool {
        text.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.isXIDContinue || "$<>,.?[]&".unicodeScalars.contains($0) }
    }

    private static func identifier(_ text: Substring) -> Substring? {
        guard let first = text.unicodeScalars.first, first == "_" || first == "$" || first.properties.isXIDStart else { return nil }
        let letters = text.unicodeScalars.prefix { $0 == "_" || $0 == "$" || $0.properties.isXIDContinue }
        return text[..<letters.endIndex]
    }
}
