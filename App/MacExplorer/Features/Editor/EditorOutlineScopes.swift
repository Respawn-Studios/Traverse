import Foundation

/// Scope boundaries are prepared from lexical structure before presentation.
enum EditorOutlineScopes {
    typealias Entry = EditorDocumentOutline.Entry
    typealias Scope = EditorDocumentOutline.Scope

    static func build(entries: [Entry], source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                      language: TextSyntaxLanguage, preparedPairs: [EditorDelimiterWalk.Pair]?,
                      inspectingPythonStatements: ((Range<Int>, Int) -> Void)? = nil, cancelled: () -> Bool) -> [Scope] {
        guard !entries.isEmpty || inspectingPythonStatements != nil, !cancelled() else { return [] }
        let cFamily = EditorCFamilyOutline.languages.contains(language)
        let script = language == .javascript || language == .typescript
        switch language {
        case .ini, .editorConfig, .systemdUnit, .desktopEntry, .patch: return sectionScopes(entries, end: source.length)
        case .yaml: return yamlScopes(entries, source: source, lines: lines, tokens: tokens, cancelled: cancelled)
        case .python, .starlark, .gdScript:
            guard let preparedPairs else { return [] }
            return indentedDeclarationScopes(entries, source: source, lines: lines, tokens: tokens, pairs: preparedPairs,
                gdScript: language == .gdScript, visitStatement: inspectingPythonStatements, cancelled: cancelled)
        case .json, .jsonc, .swift, .rust, .go, .kotlin, .javascript, .typescript: break
        case _ where cFamily: break
        default: return []
        }
        let json = language == .json || language == .jsonc
        let propertyOwners = json ? propertyBraces(entries, source: source, tokens: tokens, cancelled: cancelled) : [:]
        // The outline entry always points to the declaration keyword.
        let declarations = json || cFamily ? [:] : Dictionary(grouping: entries) { $0.signatureLine ?? $0.line }
        var knownBodies: [Int: Entry] = [:]
        if cFamily {
            for entry in entries {
                if let opening = entry.bodyOpening { knownBodies[opening] = entry }
            }
        }
        let functionParameters: [Int: Entry] = cFamily ? [:] : Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.parametersOffset.map { ($0, entry) }
        })
        let comments = functionParameters.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        var functionBodies: [Int: Entry] = [:]
        var scopes: [Int: (opening: Int, scope: Scope)] = [:]
        func record(_ pair: EditorDelimiterWalk.Pair) {
            if pair.openingUnit == 40, !pair.insideExpression, let entry = functionParameters[pair.opening],
               let opening = functionBody(after: pair.closing, startingAt: entry.offset, in: source,
                                          language: language, comments: comments) {
                functionBodies[opening] = entry
            }
            let owner: Entry?
            if json {
                owner = propertyOwners[pair.opening]
            } else if cFamily {
                owner = pair.openingUnit == 123 ? knownBodies[pair.opening] : nil
            } else if pair.openingUnit == 123, !pair.insideExpression,
                      let line = lines.location(at: pair.opening)?.line {
                owner = functionBodies[pair.opening] ?? declarations[line]?.last { entry in
                    let length = pair.opening - entry.offset
                    guard (1...2_048).contains(length) else { return false }
                    let header = source.substring(with: .init(location: entry.offset, length: length))
                    let word = header.prefix { !$0.isWhitespace }
                    if script { return entry.kind == .type && supportsScriptType(header, named: entry.title, language: language) }
                    if language == .go {
                        let last = header.split(whereSeparator: \.isWhitespace).last
                        let beginsUnnamedType = last == "struct" || last == "interface"
                        return !header.contains(";") && (entry.kind == .type ? beginsUnnamedType : !beginsUnnamedType)
                    }
                    if language == .kotlin, entry.kind != .type || header.contains("=") { return false }
                    return !header.contains(";") && !["typealias", "associatedtype", "type"].contains(word)
                }
            } else { owner = nil }
            if let owner, scopes[owner.offset].map({ pair.opening < $0.opening }) ?? true {
                scopes[owner.offset] = (pair.opening, Scope(entry: owner, end: pair.closing + 1, openingOffset: pair.opening))
            }
        }
        if let preparedPairs {
            for pair in preparedPairs {
                if cancelled() { return [] }
                record(pair)
            }
        } else {
            let completion = EditorDelimiterWalk.pairs(in: source, tokens: tokens, cancelled: cancelled) { pair in
                record(pair)
                return true
            }
            guard case .complete = completion else { return [] }
        }
        let ordered = scopes.values.map(\.scope).sorted { $0.entry.offset < $1.entry.offset }
        if language == .rust, let preparedPairs {
            return rustMethodScopes(ordered, entries: entries, in: source, tokens: tokens, pairs: preparedPairs, cancelled: cancelled)
        }
        return ordered
    }

    private static func rustMethodScopes(_ scopes: [Scope], entries: [Entry], in source: NSString,
        tokens: [TextSyntaxToken], pairs: [EditorDelimiterWalk.Pair], cancelled: () -> Bool) -> [Scope] {
        let potentialImpls = Dictionary(uniqueKeysWithValues: scopes.compactMap { scope -> (Int, Int)? in
            guard scope.entry.kind == .type, let opening = scope.openingOffset,
                  (1...512).contains(opening - scope.entry.offset) else { return nil }
            let header = source.substring(with: .init(location: scope.entry.offset, length: opening - scope.entry.offset))
            let words = header.split(whereSeparator: \.isWhitespace)
            // Rust's outline displays the complete impl heading.
            guard words.count == 2, words[0] == "impl",
                  ("impl " + String(words[1])).utf16.elementsEqual(scope.entry.title.utf16),
                  words[1].utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true,
                  words[1].utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation) else { return nil }
            return (scope.entry.offset, opening)
        })
        guard !potentialImpls.isEmpty else { return scopes }

        let byOpening = Dictionary(uniqueKeysWithValues: pairs.map { ($0.opening, $0) })
        let functionEntries = Set(entries.lazy.filter { $0.kind == .function }.map(\.offset))
        let functionScopes = Dictionary(uniqueKeysWithValues: scopes.filter { $0.entry.kind == .function }.map { ($0.entry.offset, $0) })
        var stack: [EditorDelimiterWalk.Pair] = []
        var implementations: Set<Int> = []
        var functions: [Int: [Int]] = [:]
        var children: [Int: [EditorDelimiterWalk.Pair]] = [:]
        var attributed: Set<Int> = []
        var macroOwners: Set<Int> = []
        var previous: UInt16?, earlier: UInt16?
        // Scope indentation alone cannot distinguish a direct method from a
        // nested item or a method written inside a macro token tree.
        let result = EditorDelimiterWalk.codeUnits(in: source, tokens: tokens, language: .rust, cancelled: cancelled) { offset, unit in
            guard !EditorLexicalCursor.white(unit) else { return nil }
            let parent = stack.last?.opening
            if let opening = potentialImpls[offset], parent == nil, previous == nil || previous == 59 || previous == 125 {
                implementations.insert(opening)
            }
            if functionEntries.contains(offset), let parent { functions[parent, default: []].append(offset) }
            if unit == 33, let parent { macroOwners.insert(parent) }
            switch unit {
            case 40, 91, 123:
                guard let pair = byOpening[offset], pair.openingUnit == unit else { return .stopped }
                if unit == 91, previous == 35 || (previous == 33 && earlier == 35) {
                    if let parent { attributed.insert(parent) }
                    else if previous == 33 { return .stopped }
                }
                if let parent { children[parent, default: []].append(pair) }
                stack.append(pair)
            case 41, 93, 125:
                guard stack.popLast()?.closing == offset else { return .stopped }
            default: break
            }
            earlier = previous
            previous = unit
            return nil
        }
        guard case .complete = result, stack.isEmpty, !cancelled() else { return scopes }

        var methods: [Int: Scope.RustMethod] = [:]
        for implementation in implementations {
            if cancelled() { return scopes }
            guard !attributed.contains(implementation), !macroOwners.contains(implementation) else { continue }
            let declarations = functions[implementation] ?? []
            let members = declarations.compactMap { functionScopes[$0] }
            let directBodies = Set((children[implementation] ?? []).lazy.filter { $0.openingUnit == 123 }.map(\.opening))
            guard members.count == declarations.count,
                  Set(members.compactMap(\.openingOffset)) == directBodies else { continue }
            for member in members {
                guard let body = member.openingOffset else { continue }
                let parameters = member.entry.parametersOffset.flatMap { byOpening[$0] }
                let hasReceiver = !attributed.contains(body) && parameters.map {
                    rustSimpleReceiver(in: source, opening: $0.opening, closing: $0.closing)
                } == true
                methods[member.entry.offset] = .init(implementation: implementation, hasReceiver: hasReceiver,
                    nested: (children[body] ?? []).map { $0.opening..<($0.closing + 1) })
            }
        }
        return scopes.map { scope in
            var checked = scope
            checked.rustMethod = methods[scope.entry.offset]
            return checked
        }
    }

    private static func rustSimpleReceiver(in source: NSString, opening: Int, closing: Int) -> Bool {
        let start = opening + 1, limit = min(start + 128, closing)
        guard start < limit else { return false }
        var end = start
        while end < limit, source.character(at: end) != 44 { end += 1 }
        guard end < limit || end == closing else { return false }
        let receiver = source.substring(with: .init(location: start, length: end - start))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if receiver == "self" { return true }
        guard receiver.first == "&" else { return false }
        let words = receiver.dropFirst().split(whereSeparator: \.isWhitespace)
        return words == ["self"] || words == ["mut", "self"]
    }

    private static func supportsScriptType(_ header: String, named name: String, language: TextSyntaxLanguage) -> Bool {
        let words = header.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, words[1].utf16.elementsEqual(name.utf16) else { return false }
        if words[0] == "class" {
            if words.count == 2 { return true }
            guard words.count == 4, words[2] == "extends" else { return false }
            return words[3].split(separator: ".", omittingEmptySubsequences: false)
                .allSatisfy { EditorDocumentOutline.isIdentifier(String($0), language: language) }
        }
        return language == .typescript && words.count == 2 && ["interface", "enum", "namespace"].contains(words[0])
    }

    /// A complete parameter pair already came from the shared delimiter walk.
    /// Admit the following brace only across trivia and a simple return type.
    private static func functionBody(after parameters: Int, startingAt declaration: Int, in source: NSString,
                                     language: TextSyntaxLanguage, comments: [Int: Int]) -> Int? {
        let limit = min(source.length, declaration + 2_048)
        var cursor = parameters + 1
        func unit(_ offset: Int = 0) -> UInt16? {
            cursor + offset < limit ? source.character(at: cursor + offset) : nil
        }
        func skipTrivia() {
            while let next = unit() {
                if EditorLexicalCursor.white(next) { cursor += 1 }
                else if let end = comments[cursor], end <= limit { cursor = end }
                else { return }
            }
        }
        func nameUnit(_ unit: UInt16) -> Bool {
            (unit != 45 && EditorLexicalCursor.name(unit)) || (language == .typescript && unit == 36)
        }
        func take(_ word: String) -> Bool {
            let count = word.utf16.count
            guard cursor + count <= limit,
                  source.substring(with: NSRange(location: cursor, length: count)) == word,
                  unit(count).map({ nameUnit($0) || EditorLexicalCursor.digit($0) }) != true else { return false }
            cursor += count
            skipTrivia()
            return true
        }
        func qualifiedType() -> Bool {
            repeat {
                guard unit().map(nameUnit) == true else { return false }
                while let next = unit(), nameUnit(next) || EditorLexicalCursor.digit(next) { cursor += 1 }
                if unit() != 46 { return true }
                cursor += 1
            } while true
        }
        skipTrivia()
        if language == .go || language == .javascript { return unit() == 123 ? cursor : nil }
        if language == .typescript {
            if unit() == 58 {
                cursor += 1
                skipTrivia()
                func simpleType(depth: Int) -> Bool {
                    guard depth <= 8, qualifiedType() else { return false }
                    skipTrivia()
                    if unit() == 60 {
                        repeat {
                            cursor += 1
                            skipTrivia()
                            guard simpleType(depth: depth + 1) else { return false }
                        } while unit() == 44
                        guard unit() == 62 else { return false }
                        cursor += 1
                        skipTrivia()
                    }
                    while unit() == 91, unit(1) == 93 { cursor += 2; skipTrivia() }
                    return true
                }
                while true {
                    guard simpleType(depth: 0) else { return nil }
                    guard unit() == 124 else { break }
                    cursor += 1
                    skipTrivia()
                }
            }
            return unit() == 123 ? cursor : nil
        }
        if language == .kotlin {
            if unit() == 58 {
                cursor += 1
                skipTrivia()
                guard qualifiedType() else { return nil }
                skipTrivia()
                if unit() == 60 {
                    var depth = 0
                    repeat {
                        skipTrivia()
                        guard let next = unit() else { return nil }
                        switch next {
                        case 60: depth += 1
                        case 62: depth -= 1
                        case 42, 44, 46, 63: break // star projection, separator, qualified name, nullable type
                        default:
                            guard nameUnit(next) || EditorLexicalCursor.digit(next) else { return nil }
                        }
                        cursor += 1
                    } while depth > 0
                    skipTrivia()
                }
                if unit() == 63 { cursor += 1; skipTrivia() }
            }
            return unit() == 123 ? cursor : nil
        }
        _ = take("async")
        if !take("throws") { _ = take("rethrows") }
        if unit() == 45, unit(1) == 62 {
            cursor += 2
            skipTrivia()
            if !take("some") { _ = take("any") }
            guard qualifiedType() else { return nil }
            if unit() == 63 || unit() == 33 { cursor += 1 }
            skipTrivia()
        }
        return unit() == 123 ? cursor : nil
    }

    static func sectionScopes(_ entries: [Entry], end: Int?, headerEnds: [Int: Int] = [:]) -> [Scope] {
        var active: [Entry] = []
        var scopes: [Scope] = []
        for heading in entries where heading.kind == .heading {
            while let prior = active.last, prior.depth >= heading.depth {
                let prior = active.removeLast()
                scopes.append(Scope(entry: prior, end: heading.offset, contentStartsAfterLine: headerEnds[prior.line] ?? prior.line))
            }
            active.append(heading)
        }
        if let end {
            for heading in active {
                scopes.append(Scope(entry: heading, end: end + 1, contentStartsAfterLine: headerEnds[heading.line] ?? heading.line))
            }
        }
        return scopes.sorted { $0.entry.offset < $1.entry.offset }
    }

    private static func yamlScopes(_ entries: [Entry], source: NSString, lines: EditorLineIndex,
                                   tokens: [TextSyntaxToken], cancelled: () -> Bool) -> [Scope] {
        struct Block {
            let entry: Entry
            let indent: Int
            let headerEnd: Int
            let acceptsIndentlessSequence: Bool
        }
        let keys = Dictionary(uniqueKeysWithValues: entries.map { ($0.offset, $0) })
        var headers: [Int: Block] = [:]
        for (index, key) in tokens.enumerated() where key.kind == .property {
            if cancelled() { return [] }
            guard let entry = keys[key.range.location], let line = lines.contentRange(at: entry.line - 1),
                  tokens.indices.contains(index + 1) else { continue }
            let colon = tokens[index + 1], end = NSMaxRange(line)
            guard colon.kind == .punctuation, colon.range.location < end,
                  source.character(at: colon.range.location) == 58 else { continue }
            var value = NSMaxRange(colon.range), valueToken = index + 2
            repeat {
                while value < end, EditorLexicalCursor.horizontal(source.character(at: value)) {
                    if value.isMultiple(of: 256), cancelled() { return [] }
                    value += 1
                }
                guard tokens.indices.contains(valueToken), tokens[valueToken].kind == .yamlAnchor,
                      tokens[valueToken].range.location == value else { break }
                value = NSMaxRange(tokens[valueToken].range)
                valueToken += 1
            } while value < end
            let empty = value == end || source.character(at: value) == 35
            let blockScalar = value < end && [124, 62].contains(source.character(at: value))
                && tokens.indices.contains(valueToken) && tokens[valueToken].kind == .punctuation
                && tokens[valueToken].range.location == value
            guard empty || blockScalar else { continue }
            headers[entry.line - 1] = .init(entry: entry, indent: key.range.location - line.location,
                headerEnd: lines.start(ofLine: entry.line + 1) ?? source.length, acceptsIndentlessSequence: empty)
        }
        guard !headers.isEmpty else { return [] }

        var active: [Block] = [], scopes: [Scope] = []
        var lastContentEnd = 0, tokenIndex = 0
        func finishBlock() {
            let block = active.removeLast()
            if lastContentEnd > block.headerEnd {
                scopes.append(.init(entry: block.entry, end: lastContentEnd, contentStartsAfterLine: block.entry.line))
            }
        }
        for row in 0..<lines.contentLineCount {
            if cancelled() { return [] }
            guard let line = lines.contentRange(at: row) else { break }
            let start = line.location, end = NSMaxRange(line)
            let nextLine = lines.start(ofLine: row + 2) ?? source.length
            while tokenIndex < tokens.count && NSMaxRange(tokens[tokenIndex].range) <= start { tokenIndex += 1 }
            let string = tokenIndex < tokens.count && tokens[tokenIndex].kind == .string ? tokens[tokenIndex].range : nil
            if let string, string.location < start {
                lastContentEnd = nextLine
                continue
            }
            var first = start
            while first < end && source.character(at: first) == 32 {
                if first.isMultiple(of: 256), cancelled() { return [] }
                first += 1
            }
            guard first < end else { continue }
            let indicator = source.character(at: first), indent = first - start
            // The lexer distinguishes a literal '# …' line in a block scalar
            // from a comment. Trailing comments stay outside a folded value.
            guard indicator != 35 || string?.location == start else { continue }
            let sequenceItem = indicator == 45 && (first + 1 == end || EditorLexicalCursor.horizontal(source.character(at: first + 1)))
            while let block = active.last, indent <= block.indent {
                if indent == block.indent && block.acceptsIndentlessSequence && sequenceItem { break }
                finishBlock()
            }
            if let header = headers[row] { active.append(header) }
            lastContentEnd = nextLine
        }
        while !active.isEmpty { finishBlock() }
        return scopes.sorted { $0.entry.offset < $1.entry.offset }
    }

    private static func indentedDeclarationScopes(_ entries: [Entry], source: NSString, lines: EditorLineIndex,
        tokens: [TextSyntaxToken], pairs: [EditorDelimiterWalk.Pair], gdScript: Bool,
        visitStatement: ((Range<Int>, Int) -> Void)?, cancelled: () -> Bool) -> [Scope] {
        typealias MethodDecorator = Scope.PythonDefinition.MethodDecorator
        struct Suite {
            let entry: Entry
            let indent: Int
            let headerLine: Int
            let headerEnd: Int
            var definition: Scope.PythonDefinition
            var bodyIndent: Int?
        }
        let declarations = Dictionary(grouping: gdScript ? entries.filter { $0.kind.isDeclaration } : entries, by: \.line)
        let continuation = Dictionary(uniqueKeysWithValues: pairs.map { ($0.opening, $0.closing) })
        let opaque = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .string || $0.kind == .comment }
            .map { ($0.range.location, $0) })
        var cursor = 0, priorEnd = 0, nextPoll = 0
        var active: [Suite] = [], scopes: [Scope] = []
        var decorators: (indent: Int, method: MethodDecorator?)?
        func finishSuite() {
            let suite = active.removeLast()
            if priorEnd > suite.headerEnd {
                scopes.append(.init(entry: suite.entry, end: priorEnd, contentStartsAfterLine: suite.headerLine,
                    pythonDefinition: gdScript ? nil : suite.definition))
            }
        }
        func sortedScopes() -> [Scope] { scopes.sorted { $0.entry.offset < $1.entry.offset } }
        func unit(at offset: Int) -> UInt16? { offset < source.length ? source.character(at: offset) : nil }
        func isLineBreak(at offset: Int) -> Bool { unit(at: offset) == 10 || gdScript && unit(at: offset) == 13 }
        func skipLineBreak() {
            if gdScript, unit(at: cursor) == 13 { cursor += 1 }
            if unit(at: cursor) == 10 { cursor += 1 }
        }
        while cursor < source.length {
            if cancelled() { return [] }
            var indent = 0
            if unit(at: cursor) == 12 { cursor += 1 }
            while let next = unit(at: cursor), EditorLexicalCursor.horizontal(next) {
                indent = next == 9 ? (indent / 8 + 1) * 8 : indent + 1
                cursor += 1
            }
            guard let first = unit(at: cursor) else { break }
            if isLineBreak(at: cursor) { skipLineBreak(); continue }
            if let comment = opaque[cursor], comment.kind == .comment { cursor = NSMaxRange(comment.range); continue }
            guard first != 12, let startLine = lines.location(at: cursor)?.line else { return sortedScopes() }
            while let suite = active.last, indent <= suite.indent { finishSuite() }
            if let owner = active.indices.last, active[owner].bodyIndent == nil {
                active[owner].bodyIndent = indent
                active[owner].definition.firstStatement = cursor
            }
            let directOwner = active.last.flatMap { $0.bodyIndent == indent ? $0.entry.offset : nil }
            let attached = decorators.flatMap { $0.indent == indent ? $0 : nil }
            let firstCode = cursor
            var lastCode = firstCode
            // A logical line can cross physical lines inside a string, a
            // matched expression, or an explicit backslash continuation.
            while let next = unit(at: cursor), !isLineBreak(at: cursor) {
                if cursor >= nextPoll {
                    if cancelled() { return [] }
                    nextPoll = cursor + 256
                }
                if let token = opaque[cursor] {
                    if token.kind == .string { lastCode = NSMaxRange(token.range) - 1 }
                    cursor = NSMaxRange(token.range)
                } else if next == 92 && isLineBreak(at: cursor + 1) {
                    cursor += 1
                    skipLineBreak()
                } else if next == 40 || next == 91 || next == 123 {
                    guard let end = continuation[cursor] else { return sortedScopes() }
                    lastCode = end
                    cursor = end + 1
                } else {
                    if next == 41 || next == 93 || next == 125 || next == 12 { return sortedScopes() }
                    if !EditorLexicalCursor.horizontal(next) { lastCode = cursor }
                    cursor += 1
                }
            }
            skipLineBreak()
            priorEnd = cursor
            visitStatement?(firstCode..<(lastCode + 1), active.count)
            if let candidates = declarations[startLine], candidates.count == 1, let entry = candidates.first,
               source.character(at: lastCode) == 58, let header = lines.location(at: lastCode)?.line {
                active.append(.init(entry: entry, indent: indent, headerLine: header, headerEnd: cursor,
                    definition: .init(directOwner: directOwner, hasDecorator: attached != nil,
                        methodDecorator: attached?.method, headerColon: lastCode)))
            }
            if !gdScript, first == 64 {
                let length = lastCode - firstCode
                let offset = firstCode + 1
                let method: MethodDecorator?
                if attached == nil, (11...12).contains(length),
                   let kind = MethodDecorator.Kind(rawValue: source.substring(with: .init(location: offset, length: length))) {
                    method = .init(kind: kind, offset: offset)
                } else { method = nil }
                decorators = (indent, method)
            } else {
                decorators = nil
            }
        }
        while !active.isEmpty { finishSuite() }
        return sortedScopes()
    }

    private static func propertyBraces(_ entries: [Entry], source: NSString, tokens: [TextSyntaxToken],
                                       cancelled: () -> Bool) -> [Int: Entry] {
        let properties = Dictionary(uniqueKeysWithValues: entries.map { ($0.offset, $0) })
        var owner: Entry?
        var sawColon = false
        var braces: [Int: Entry] = [:]
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return [:] }
            if token.kind == .comment { continue }
            if token.kind == .property {
                owner = properties[token.range.location]; sawColon = false
                continue
            }
            guard let pending = owner else { continue }
            if token.kind == .punctuation {
                let mark = source.character(at: token.range.location)
                if mark == 58, !sawColon { sawColon = true; continue }
                if sawColon, mark == 91 || mark == 123 { braces[token.range.location] = pending }
            }
            owner = nil
        }
        return braces
    }
}
