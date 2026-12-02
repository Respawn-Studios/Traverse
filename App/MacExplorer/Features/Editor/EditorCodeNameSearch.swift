import Foundation

/// Exact identifier spelling in a prepared buffer. The syntax map omits
/// comments and strings without assigning a declaration to each match.
struct EditorCodeNameSearch: Sendable {
    static let maximumMatches = 128
    static let maximumSelectedMatches = 64
    private static let maximumNameLength = 180

    static func supports(_ language: TextSyntaxLanguage) -> Bool {
        switch language {
        case .swift, .python, .gdScript, .javascript, .typescript, .rust, .go, .kotlin, .java, .dart, .lua, .elixir,
             .c, .cpp, .objectiveC, .objectiveCPP, .csharp: true
        default: false
        }
    }

    struct Match: Sendable {
        let offset: Int
        let line: Int
        let column: Int
        let excerpt: String
    }

    struct Result: Sendable {
        let name: String
        let matches: [Match]
        let isPartial: Bool
    }

    struct Index: Sendable {
        let language: TextSyntaxLanguage
        let tokens: [TextSyntaxToken]
        let lines: EditorLineIndex
    }

    struct ScopeSelection: Sendable {
        let query: EditorCodeNameSearch
        let name: String
        let range: NSRange
        let descendants: [NSRange]
    }

    let language: TextSyntaxLanguage
    let origin: NSRange
    let tokens: [TextSyntaxToken]
    let lines: EditorLineIndex

    func scoped(to scope: EditorDocumentOutline.Scope, in outline: EditorDocumentOutline, source: NSString)
        -> ScopeSelection? {
        let start = scope.entry.offset
        guard scope.entry.kind == .function, start < scope.end else { return nil }
        let descendants = outline.scopes.compactMap { child -> NSRange? in
            let offset = child.entry.offset
            guard start < offset, offset < child.end, child.end <= scope.end else { return nil }
            return .init(location: offset, length: child.end - offset)
        }
        if language == .kotlin || language == .lua {
            let nested = Set(descendants.map(\.location))
            let declarations: Set<String> = language == .kotlin ? ["fun", "class", "interface", "object", "typealias"] : ["function"]
            guard !tokens.contains(where: {
                $0.kind == .keyword && (start + 1..<scope.end).contains($0.range.location)
                    && !nested.contains($0.range.location) && declarations.contains(source.substring(with: $0.range))
            }) else { return nil }
        }
        return .init(query: self, name: scope.entry.title, range: .init(location: start, length: scope.end - start), descendants: descendants)
    }

    static func identifier(in source: NSString, at selection: NSRange, language: TextSyntaxLanguage,
                           tokens: [TextSyntaxToken] = []) -> NSRange? {
        guard supports(language), source.length <= 131_072, (0...maximumNameLength).contains(selection.length),
              selection.location >= 0, selection.location <= source.length - selection.length else { return nil }
        if language == .elixir {
            // The lexer distinguishes a call name's trailing ! or ? from
            // a prefix operator, an atom or a character literal.
            let span = tokens.first { token in
                let range = token.range
                let atName = selection == range || selection.length == 0
                    && (NSLocationInRange(selection.location, range) || selection.location == NSMaxRange(range))
                return atName && isElixirCodeName(token, in: source)
            }?.range
            guard let span, (1...maximumNameLength).contains(span.length),
                  EditorDocumentOutline.isIdentifier(source.substring(with: span), language: .elixir) else { return nil }
            return span
        }
        var start = selection.location
        var end = NSMaxRange(selection)
        if selection.length == 0 {
            while let prior = scalar(before: start, in: source),
                  belongsToName(prior.value, language: language) {
                start -= prior.units
                if end - start > maximumNameLength { return nil }
            }
            while let next = scalar(at: end, in: source),
                  belongsToName(next.value, language: language) {
                end += next.units
                if end - start > maximumNameLength { return nil }
            }
        }
        let range = NSRange(location: start, length: end - start)
        guard range.length > 0, hasWordBoundaries(range, in: source, language: language),
              acceptsName(source.substring(with: range), language: language) else { return nil }
        if language == .csharp, tokens.contains(where: {
            blocksNameSearch($0, language: language) && NSIntersectionRange(range, $0.range).length > 0
        }) { return nil }
        return range
    }

    func find(in text: String, within scope: NSRange? = nil, excluding descendants: [NSRange] = [], limit: Int = Self.maximumMatches,
              cancelled: () -> Bool) -> Result? {
        let source = text as NSString
        guard !cancelled(), lines.length == source.length,
              Self.identifier(in: source, at: origin, language: language, tokens: tokens) == origin,
              scope.map({ span in
                  span.location >= 0 && span.location <= origin.location && span.length > 0
                      && span.length <= source.length - span.location && NSMaxRange(origin) <= NSMaxRange(span)
              }) != false,
              !tokens.contains(where: {
                  Self.blocksNameSearch($0, language: language) && NSIntersectionRange(origin, $0.range).length > 0
              }) else { return nil }
        let name = source.substring(with: origin)
        return Self.occurrences(of: name, in: text, using: .init(language: language, tokens: tokens, lines: lines),
            limit: limit, within: scope, excluding: descendants, cancelled: cancelled)
    }

    static func occurrences(of name: String, in text: String, using index: Index, limit: Int, within scope: NSRange? = nil,
                            excluding descendants: [NSRange] = [], cancelled: () -> Bool) -> Result? {
        let source = text as NSString
        guard !cancelled(), limit > 0, (1...maximumNameLength).contains(name.utf16.count),
              index.lines.length == source.length, source.length <= 131_072, supports(index.language),
              acceptsName(name, language: index.language) else { return nil }
        let search = scope ?? .init(location: 0, length: source.length)
        guard search.location >= 0, search.location <= source.length, search.length >= 0,
              search.length <= source.length - search.location else { return nil }
        let searchEnd = NSMaxRange(search)
        guard descendants.allSatisfy({ $0.location >= search.location && $0.location < searchEnd &&
            (1...(searchEnd - $0.location)).contains($0.length) }) else { return nil }
        var nested = descendants.sorted { $0.location < $1.location }.makeIterator()
        var excluded = nested.next()
        var protected = index.tokens.lazy.filter { blocksNameSearch($0, language: index.language) }.makeIterator()
        var hidden = protected.next()
        var elixirNames = index.tokens.lazy.filter { isElixirCodeName($0, in: source) }.makeIterator()
        var nextElixirName = index.language == .elixir ? elixirNames.next() : nil
        var matches: [Match] = []
        var cursor = search.location
        while cursor < searchEnd {
            if cancelled() { return nil }
            let candidate = source.range(of: name, options: .literal,
                range: .init(location: cursor, length: searchEnd - cursor))
            guard candidate.location != NSNotFound else { break }
            cursor = NSMaxRange(candidate)
            while let scope = excluded, NSMaxRange(scope) <= candidate.location { excluded = nested.next() }
            if let scope = excluded, scope.location < cursor {
                cursor = max(cursor, NSMaxRange(scope))
                continue
            }
            while let token = hidden, NSMaxRange(token.range) <= candidate.location { hidden = protected.next() }
            if let token = hidden, token.range.location < cursor {
                cursor = max(cursor, NSMaxRange(token.range))
                continue
            }
            if index.language == .elixir {
                while let token = nextElixirName, NSMaxRange(token.range) <= candidate.location { nextElixirName = elixirNames.next() }
                guard nextElixirName?.range == candidate else { continue }
            } else if !hasWordBoundaries(candidate, in: source, language: index.language) { continue }
            guard let location = index.lines.location(at: candidate.location),
                  let line = index.lines.contentRange(at: location.line - 1) else { continue }
            if matches.count == limit {
                return .init(name: name, matches: matches, isPartial: true)
            }
            let start = max(line.location, candidate.location - 28)
            let end = min(NSMaxRange(line), cursor + 52)
            let content = source.substring(with: .init(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let excerpt = (start > line.location ? "…" : "") + content + (end < NSMaxRange(line) ? "…" : "")
            matches.append(.init(offset: candidate.location, line: location.line, column: location.column, excerpt: excerpt))
        }
        return cancelled() ? nil : .init(name: name, matches: matches, isPartial: false)
    }

    private static func isElixirCodeName(_ token: TextSyntaxToken, in source: NSString) -> Bool {
        guard token.kind == .function || token.kind == .property || token.kind == .type,
              token.range.location >= 0, token.range.length > 0, token.range.length <= source.length,
              token.range.location <= source.length - token.range.length else { return false }
        let end = NSMaxRange(token.range)
        // A keyword key is an atom too. A double colon introduces a type.
        return end == source.length || source.character(at: end) != 58
            || end + 1 < source.length && source.character(at: end + 1) == 58
    }

    private static func hasWordBoundaries(_ range: NSRange, in source: NSString, language: TextSyntaxLanguage) -> Bool {
        if let prior = scalar(before: range.location, in: source),
           belongsToName(prior.value, language: language) { return false }
        if let next = scalar(at: NSMaxRange(range), in: source),
           belongsToName(next.value, language: language) { return false }
        return true
    }

    private static func belongsToName(_ scalar: Unicode.Scalar, language: TextSyntaxLanguage) -> Bool {
        // Keep a verbatim prefix or an unsupported escape with the spelling,
        // so search cannot mistake a fragment of either for an identifier.
        EditorDocumentOutline.isIdentifierContinuation(scalar, language: language)
            || language == .csharp && (scalar == "@" || scalar == "\\" || scalar.properties.generalCategory == .format)
    }

    private static func acceptsName(_ name: String, language: TextSyntaxLanguage) -> Bool {
        if language == .csharp { return EditorCSharpSyntax.acceptsCodeName(name) }
        return EditorDocumentOutline.isIdentifier(name, language: language)
    }

    private static func blocksNameSearch(_ token: TextSyntaxToken, language: TextSyntaxLanguage) -> Bool {
        token.kind == .string || token.kind == .comment || language == .csharp && token.kind == .keyword
    }

    private static func scalar(before offset: Int, in source: NSString) -> (value: Unicode.Scalar, units: Int)? {
        guard offset > 0 else { return nil }
        let previous = offset - 1
        let start = (0xDC00...0xDFFF).contains(source.character(at: previous)) ? previous - 1 : previous
        guard let scalar = scalar(at: start, in: source), start + scalar.units == offset else { return nil }
        return scalar
    }

    private static func scalar(at offset: Int, in source: NSString) -> (value: Unicode.Scalar, units: Int)? {
        guard (0..<source.length).contains(offset) else { return nil }
        let first = UInt32(source.character(at: offset))
        if let value = Unicode.Scalar(first) { return (value, 1) }
        guard (0xD800...0xDBFF).contains(first), offset + 1 < source.length else { return nil }
        let second = UInt32(source.character(at: offset + 1))
        guard (0xDC00...0xDFFF).contains(second),
              let value = Unicode.Scalar(0x10000 + ((first - 0xD800) << 10) + second - 0xDC00) else { return nil }
        return (value, 2)
    }
}
