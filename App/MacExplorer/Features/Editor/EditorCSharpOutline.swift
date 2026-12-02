import Foundation

enum EditorCSharpOutline {
    private static let types: Set<String> = ["class", "struct", "interface", "enum", "record"]
    private static let modifiers: Set<Substring> = ["abstract", "async", "extern", "file", "internal", "new", "override",
        "partial", "private", "protected", "public", "readonly", "ref", "required", "sealed", "static", "unsafe", "virtual"]
    private static let statements: Set<Substring> = ["await", "break", "case", "catch", "else", "for", "foreach", "if",
        "lock", "new", "return", "switch", "throw", "using", "var", "while", "yield"]
    private enum MemberBody {
        case block(Int), inline
        var opening: Int? { if case .block(let offset) = self { offset } else { nil } }
    }

    struct ArgumentBinding {
        let name: String
        let prefix: String
        let optional: Bool
        let variadic: Bool
    }

    static func argumentBinding(_ parameter: String) -> ArgumentBinding? {
        let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let declaration = parts.first else { return nil }
        let words = declaration.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, let name = words.last, identifier(name) == name else { return nil }
        var type = words.dropLast()
        if type.first == "scoped" { type = type.dropFirst() }
        let variadic = type.first == "params"
        let prefix: String
        switch type.first {
        case "ref":
            type = type.dropFirst()
            if type.first == "readonly" { prefix = "in "; type = type.dropFirst() }
            else { prefix = "ref " }
        case "out": prefix = "out "; type = type.dropFirst()
        case "in": prefix = ""; type = type.dropFirst()
        case "params": prefix = ""; type = type.dropFirst()
        default: prefix = ""
        }
        guard !type.isEmpty, type.allSatisfy(typeSpelling), !type.contains(where: {
            ["this", "scoped", "ref", "out", "in", "readonly", "params", "void"].contains($0)
        }) else { return nil }
        let optional = parts.count == 2
        if optional {
            guard parts[1].contains(where: { !$0.isWhitespace }), !variadic, prefix.isEmpty else { return nil }
        }
        return .init(name: String(name), prefix: prefix, optional: optional, variadic: variadic)
    }

    static func hasNamespaceIntroducer(at offset: Int, in source: NSString) -> Bool {
        offset + 9 < source.length && source.substring(with: .init(location: offset, length: 9)) == "namespace"
            && EditorLexicalCursor.white(source.character(at: offset + 9))
    }

    static func argumentLabel(in prefix: Substring) -> String? {
        let word = prefix.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        guard identifier(word) == word else { return nil }
        return word.hasPrefix("@") ? String(word.dropFirst()) : String(word)
    }

    static func isStaticMember(at offset: Int, in source: NSString) -> Bool {
        let start = source.lineRange(for: .init(location: offset, length: 0)).location
        return source.substring(with: .init(location: start, length: offset - start)).split(whereSeparator: \.isWhitespace)
            .prefix(while: modifiers.contains).contains("static")
    }

    static func plainConstructorTypeName(_ scope: EditorDocumentOutline.Scope, in source: NSString) -> NSRange? {
        let start = scope.entry.offset
        guard let opening = scope.openingOffset, (1...512).contains(opening - start),
              !scope.entry.title.isEmpty else { return nil }
        let prefix = linePrefix(before: start, in: source)
        guard prefix.allSatisfy({ ["public", "internal", "sealed", "file"].contains($0) }) else { return nil }
        let header = source.substring(with: .init(location: start, length: opening - start)).split(whereSeparator: \.isWhitespace)
        guard header.count == 2, ["class", "struct"].contains(header[0]),
              header[1].utf16.elementsEqual(scope.entry.title.utf16) else { return nil }
        let name = source.range(of: scope.entry.title, options: .literal,
            range: .init(location: start + header[0].utf16.count, length: opening - start - header[0].utf16.count))
        return name.location == NSNotFound ? nil : name
    }

    static func isPublicInstanceConstructor(_ entry: EditorDocumentOutline.Entry, in source: NSString) -> Bool {
        linePrefix(before: entry.offset, in: source) == ["public"] && entry.bodyOpening != nil
    }

    private static func linePrefix(before offset: Int, in source: NSString) -> [Substring] {
        let start = source.lineRange(for: .init(location: offset, length: 0)).location
        return source.substring(with: .init(location: start, length: offset - start)).split(whereSeparator: \.isWhitespace)
    }

    static func declaration(for token: TextSyntaxToken, in source: NSString, lines: EditorLineIndex,
                            pairs: EditorDelimiterWalk.MatchIndex?) -> EditorCFamilyOutline.Declaration? {
        guard [.keyword, .type, .function, .property].contains(token.kind), token.range.length <= 128,
              let location = lines.location(at: token.range.location), location.column <= 257 else { return nil }
        let beginning = token.range.location + 1 - location.column
        let prefix = source.substring(with: .init(location: beginning, length: token.range.location - beginning))
        let indent = prefix.utf16.prefix(while: { EditorLexicalCursor.horizontal($0) }).count
        let words = prefix.split(whereSeparator: \.isWhitespace)
        let returnType = words.drop(while: modifiers.contains)
        let word = source.substring(with: token.range)
        let after = NSMaxRange(token.range)
        let limit = min(source.length, after + 768)
        if token.kind == .keyword {
            guard returnType.isEmpty else { return nil }
            if word == "namespace", let namespace = namespaceName(after: after, through: limit, in: source, pairs: pairs) {
                return .init(name: namespace.name, kind: .type, line: location.line, indent: indent, bodyOpening: namespace.opening,
                             fileScoped: namespace.fileScoped)
            }
            guard types.contains(word), let type = typeName(word, after: after, through: limit, in: source, pairs: pairs) else { return nil }
            return .init(name: type.name, kind: .type, line: location.line, indent: indent, bodyOpening: type.opening)
        }
        guard identifier(word[...]) == word[...], !statements.contains(word[...]),
              !returnType.contains(where: statements.contains), returnType.allSatisfy(typeSpelling),
              !returnType.contains(where: { types.contains(String($0)) || $0 == "namespace" || $0 == "delegate" }),
              returnType.last?.hasSuffix(".") != true,
              let first = firstCode(after: after, through: limit, in: source) else { return nil }
        let mark = source.character(at: first)
        if !returnType.isEmpty, mark == 123 || mark == 61,
           let property = propertyBody(at: first, through: limit, in: source, pairs: pairs) {
            return .init(name: word, kind: .property, line: location.line, indent: indent, bodyOpening: property.opening)
        }
        let parameters: Int?
        if mark == 40 { parameters = first }
        else if mark == 60 { parameters = genericParameters(after: first, through: limit, in: source) }
        else { parameters = nil }
        guard let parameters, let end = matchedEnd(at: parameters, through: limit, in: pairs) else { return nil }
        let constructor = returnType.isEmpty
        guard !constructor || word.first?.isUppercase == true,
              let header = memberEnd(after: end, through: limit, in: source, pairs: pairs, constructor: constructor) else { return nil }
        return .init(name: word, kind: .function, line: location.line, indent: indent, bodyOpening: header.opening,
                     parametersOffset: parameters)
    }

    private static func namespaceName(after offset: Int, through limit: Int, in source: NSString, pairs: EditorDelimiterWalk.MatchIndex?)
        -> (name: String, opening: Int?, fileScoped: Bool)? {
        guard let terminal = terminal(after: offset, through: limit, in: source), "{;".contains(terminal.mark) else { return nil }
        let segments = terminal.tail.split(separator: ".", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !segments.isEmpty, segments.allSatisfy({ identifier($0[...]) == $0[...] }) else { return nil }
        let name = segments.joined(separator: ".")
        guard name.utf16.count <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        if terminal.mark == ";" { return (name, nil, true) }
        let opening = matchedEnd(at: terminal.offset, in: pairs) == nil ? nil : terminal.offset
        return (name, opening, false)
    }

    private static func typeName(_ introducer: String, after offset: Int, through limit: Int, in source: NSString,
                                 pairs: EditorDelimiterWalk.MatchIndex?) -> (name: String, opening: Int?)? {
        guard offset < limit, EditorLexicalCursor.white(source.character(at: offset)) else { return nil }
        var tail = source.substring(with: .init(location: offset, length: limit - offset)).drop(while: \.isWhitespace)
        if introducer == "record", let word = identifier(tail), word == "class" || word == "struct" {
            tail = tail[word.endIndex...].drop(while: \.isWhitespace)
        }
        guard let name = identifier(tail), !types.contains(String(name)) else { return nil }
        var headerStart = limit - tail.utf16.count + name.utf16.count
        let suffix = tail[name.endIndex...]
        if let params = suffix.firstIndex(where: { "({;".contains($0) }), suffix[params] == "(" {
            guard typeSpelling(suffix[..<params]),
                  let end = matchedEnd(at: headerStart + suffix[..<params].utf16.count, through: limit, in: pairs) else { return nil }
            headerStart = end
        }
        guard let terminal = terminal(after: headerStart, through: limit, in: source),
              terminal.mark == "{" || introducer == "record" && terminal.mark == ";",
              typeSpelling(terminal.tail) else { return nil }
        let opening = terminal.mark == "{" && matchedEnd(at: terminal.offset, in: pairs) != nil ? terminal.offset : nil
        return (String(name), opening)
    }

    private static func propertyBody(at offset: Int, through limit: Int, in source: NSString, pairs: EditorDelimiterWalk.MatchIndex?)
        -> MemberBody? {
        if source.character(at: offset) == 61 {
            return offset + 1 < limit && source.character(at: offset + 1) == 62 ? .inline : nil
        }
        guard let end = matchedEnd(at: offset, in: pairs), let first = firstCode(after: offset + 1, through: end, in: source) else { return nil }
        let adjacent = source.substring(with: .init(location: first, length: min(end - first, 35)))
        let words = adjacent.split { $0.isWhitespace || ";{=".contains($0) }
        guard words.drop(while: modifiers.contains).first.map({ ["get", "set", "init"].contains($0) }) == true else { return nil }
        return .block(offset)
    }

    private static func memberEnd(after offset: Int, through limit: Int, in source: NSString, pairs: EditorDelimiterWalk.MatchIndex?,
                                  constructor: Bool) -> MemberBody? {
        var headerStart = offset
        if constructor, let first = firstCode(after: offset, through: limit, in: source), source.character(at: first) == 58 {
            let tail = source.substring(with: .init(location: first + 1, length: limit - first - 1))
                .drop(while: \.isWhitespace)
            guard let name = identifier(tail), name == "base" || name == "this",
                  let opening = firstCode(after: limit - tail.utf16.count + name.utf16.count, through: limit, in: source),
                  source.character(at: opening) == 40,
                  let end = matchedEnd(at: opening, through: limit, in: pairs) else { return nil }
            headerStart = end
        }
        guard let terminal = terminal(after: headerStart, through: limit, in: source) else { return nil }
        let header = terminal.tail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard header.isEmpty || !constructor && header.hasPrefix("where ") && typeSpelling(header[...]) else { return nil }
        if terminal.mark == "{", matchedEnd(at: terminal.offset, in: pairs) != nil { return .block(terminal.offset) }
        if !constructor && terminal.mark == ";" { return .inline }
        return terminal.mark == "=" && terminal.offset + 1 < limit && source.character(at: terminal.offset + 1) == 62 ? .inline : nil
    }

    private static func genericParameters(after offset: Int, through limit: Int, in source: NSString) -> Int? {
        let text = source.substring(with: .init(location: offset, length: limit - offset))
        guard let opening = text.firstIndex(of: "(") else { return nil }
        let generic = text[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)
        guard generic.last == ">", typeSpelling(generic[...]) else { return nil }
        return offset + text[..<opening].utf16.count
    }

    private static func terminal(after offset: Int, through limit: Int, in source: NSString)
        -> (tail: Substring, mark: Character, offset: Int)? {
        guard offset < limit else { return nil }
        let text = source.substring(with: .init(location: offset, length: limit - offset))
        guard let last = text.firstIndex(where: { "{;=}".contains($0) }), text[last] != "}" else { return nil }
        return (text[..<last], text[last], offset + text[..<last].utf16.count)
    }

    private static func firstCode(after start: Int, through limit: Int, in source: NSString) -> Int? {
        var offset = start
        while offset < limit, EditorLexicalCursor.white(source.character(at: offset)) { offset += 1 }
        return offset < limit ? offset : nil
    }

    private static func matchedEnd(at offset: Int, through limit: Int = .max, in pairs: EditorDelimiterWalk.MatchIndex?) -> Int? {
        guard let match = pairs?.matchingOffsets(at: .init(location: offset, length: 1)), match.1 > offset, match.1 < limit else { return nil }
        return match.1 + 1
    }

    private static func typeSpelling(_ text: Substring) -> Bool {
        text.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.isXIDContinue || "@<>,.:?[]*&".unicodeScalars.contains($0) }
    }

    private static func identifier(_ text: Substring) -> Substring? {
        let letters = text.first == "@" ? text.dropFirst() : text
        guard let first = letters.unicodeScalars.first, first == "_" || first.properties.isXIDStart else { return nil }
        let name = letters.unicodeScalars.prefix { $0 == "_" || $0.properties.isXIDContinue }
        return text[..<name.endIndex]
    }
}
