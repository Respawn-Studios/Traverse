import Foundation

enum EditorDartSyntax {
    private static let introductions: Set<String> = ["class", "mixin", "enum", "extension", "typedef"]
    private static let typeModifiers: Set<Substring> = ["abstract", "base", "final", "interface", "sealed", "mixin"]

    /// Identify named top-level declarations and direct methods in checked type bodies.
    /// Interpolations and comments stay opaque.
    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        delimiters: EditorDelimiterWalk.Capture?, cancelled: () -> Bool) -> EditorDocumentOutline {
        guard let delimiters else { return .init(availability: .limited, entries: []) }
        let opaqueEnds = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .string || $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        let braces = delimiters.pairs.filter { $0.openingUnit == 123 }.sorted { $0.opening < $1.opening }
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var brace = 0
        var enclosing: [EditorDelimiterWalk.Pair] = []
        var typeBodies = Set<Int>()
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 64), cancelled() { return .init(availability: .limited, entries: []) }
            guard token.kind == .keyword || token.kind == .function, token.range.length <= EditorDocumentOutline.maximumTitleUnits,
                  let location = lines.location(at: token.range.location), location.column <= 257 else { continue }
            let offset = token.range.location
            while brace < braces.count, braces[brace].opening < offset {
                let pair = braces[brace]
                while let last = enclosing.last, last.closing < pair.opening { enclosing.removeLast() }
                enclosing.append(pair)
                brace += 1
            }
            while let last = enclosing.last, last.closing < offset { enclosing.removeLast() }
            let insideType = enclosing.count == 1 && enclosing.first.map { typeBodies.contains($0.opening) } == true
            guard enclosing.isEmpty || insideType else { continue }
            let lineStart = offset + 1 - location.column
            let prefixStart = insideType ? max(lineStart, enclosing[0].opening + 1) : lineStart
            let prefix = source.substring(with: NSRange(location: prefixStart, length: offset - prefixStart))
            let word = source.substring(with: token.range)
            let start = NSMaxRange(token.range)
            let limit = min(source.length, start + 2_048)
            var next = start
            func unit() -> UInt16? { next < limit ? source.character(at: next) : nil }
            func trivia() {
                while let value = unit() {
                    if EditorLexicalCursor.white(value) { next += 1 }
                    else if let end = opaqueEnds[next], end <= limit, value == 47 { next = end }
                    else { break }
                }
            }
            func identifier() -> String? {
                let offset = next
                guard let first = unit(), EditorLexicalCursor.asciiIdentifierStart(first) || first == 36 else { return nil }
                next += 1
                while let value = unit(), EditorLexicalCursor.asciiIdentifierContinuation(value) || value == 36 { next += 1 }
                return source.substring(with: NSRange(location: offset, length: next - offset))
            }
            func skipPair() -> Bool {
                guard let pair = delimiters.matches.matchingOffsets(at: .init(location: next, length: 1)),
                      next < pair.1, pair.1 < limit else { return false }
                next = pair.1 + 1
                return true
            }
            func typeBody() -> Int? {
                while next < limit {
                    trivia()
                    switch unit() {
                    case 123: return next
                    case 40, 91:
                        guard skipPair() else { return nil }
                    case 44, 46, 60, 62, 63: next += 1
                    default:
                        guard let name = identifier(), !introductions.contains(name) else { return nil }
                    }
                }
                return nil
            }

            trivia()
            let name: String
            let kind: EditorDocumentOutline.Entry.Kind
            var bodyOpening: Int?
            var parameters: Int?
            if !insideType, token.kind == .keyword, introductions.contains(word),
               prefix.split(whereSeparator: \.isWhitespace).allSatisfy(typeModifiers.contains) {
                guard let first = identifier() else { continue }
                if word == "extension", first == "type" {
                    trivia()
                    guard let extensionType = identifier() else { continue }
                    name = extensionType
                } else { name = first }
                guard !introductions.contains(name), name != "on" else { continue }
                kind = .type
                bodyOpening = typeBody()
                if word == "typedef" { guard bodyOpening == nil, unit() == 61 else { continue } }
                else { guard bodyOpening != nil || word == "class" && unit() == 61 else { continue } }
            } else if token.kind == .function, supportsFunctionPrefix(prefix), unit() == 40 {
                parameters = next
                guard skipPair() else { continue }
                name = word
                kind = .function
                trivia()
                if let modifier = identifier() {
                    guard modifier == "async" || modifier == "sync" else { continue }
                    trivia()
                    if unit() == 42 { next += 1; trivia() }
                }
                if unit() == 123 { bodyOpening = next }
                else {
                    guard unit() == 61, next + 1 < limit, source.character(at: next + 1) == 62 else { continue }
                }
            } else { continue }
            if entries.count == EditorDocumentOutline.maximumEntries {
                return .init(availability: .limited, entries: entries, scopes: scopes)
            }
            let entry = EditorDocumentOutline.Entry(title: String(name.prefix(EditorDocumentOutline.maximumTitleUnits)),
                line: location.line, offset: offset, depth: insideType ? 1 : 0,
                kind: kind, parametersOffset: parameters, bodyOpening: bodyOpening)
            entries.append(entry)
            if let opening = bodyOpening,
               let pair = delimiters.matches.matchingOffsets(at: .init(location: opening, length: 1)), pair.1 > opening {
                if kind == .type { typeBodies.insert(opening) }
                scopes.append(.init(entry: entry, end: pair.1 + 1, contentStartsAfterLine: lines.location(at: opening)?.line,
                    openingOffset: opening))
            }
        }
        return cancelled() ? .init(availability: .limited, entries: []) : .init(availability: .ready, entries: entries, scopes: scopes)
    }

    private static func supportsFunctionPrefix(_ prefix: String) -> Bool {
        let words = prefix.split(whereSeparator: \.isWhitespace)
        let expressions: Set<Substring> = ["return", "throw", "yield", "new", "const", "final", "var", "type", "operator", "get", "set"]
        return !words.contains(where: { expressions.contains($0) || introductions.contains(String($0)) })
            && !prefix.trimmingCharacters(in: .whitespaces).hasSuffix(".")
            && prefix.utf8.allSatisfy { byte in byte == 36 || EditorLexicalCursor.asciiIdentifierContinuation(UInt16(byte))
                || [9, 32, 44, 46, 60, 62, 63].contains(byte) }
    }

    /// Resolve the source signature for an explicit `this` call in a checked
    /// class body. Inherited methods, extensions and unsupported headers stay out.
    static func instanceMethod(named name: String, at offset: Int, in source: NSString,
                               outline: EditorDocumentOutline) -> (entry: EditorDocumentOutline.Entry, owner: Range<Int>)? {
        guard outline.availability == .ready,
              let caller = outline.scope(containing: .init(location: offset, length: 0)),
              caller.entry.kind == .function, caller.entry.depth == 1,
              let body = caller.openingOffset, body < offset,
              let owner = outline.scope(containing: .init(location: caller.entry.offset, length: 0), includesStart: false),
              owner.entry.kind == .type, let opening = owner.openingOffset, caller.end < owner.end,
              (6...512).contains(opening - owner.entry.offset),
              source.substring(with: .init(location: owner.entry.offset, length: 5)) == "class",
              EditorLexicalCursor.white(source.character(at: owner.entry.offset + 5)) else { return nil }

        func instanceHeader(_ entry: EditorDocumentOutline.Entry) -> Bool {
            guard entry.title != owner.entry.title, opening < entry.offset else { return false }
            let boundary = max(opening, entry.offset - 512)
            var start = entry.offset
            while start > boundary {
                let unit = source.character(at: start - 1)
                if [59, 123, 125].contains(unit) { break }
                guard EditorLexicalCursor.white(unit) || EditorLexicalCursor.asciiIdentifierContinuation(unit)
                    || [36, 44, 46, 60, 62, 63].contains(unit) else { return false }
                start -= 1
            }
            guard start > boundary else { return false }
            let header = source.substring(with: .init(location: start, length: entry.offset - start))
            let words = header.split(whereSeparator: \.isWhitespace)
            return !words.isEmpty && !words.contains(where: { ["static", "factory", "external"].contains($0) })
        }
        guard instanceHeader(caller.entry) else { return nil }
        let matches = outline.entries.filter { entry in
            entry.kind == .function && entry.depth == 1 && entry.parametersOffset != nil
                && entry.title.utf16.elementsEqual(name.utf16)
                && outline.scope(containing: .init(location: entry.offset, length: 0), includesStart: false)?.entry == owner.entry
        }
        guard matches.count == 1, let method = matches.first, instanceHeader(method) else { return nil }
        return (method, owner.entry.offset..<owner.end)
    }
}

extension EditorDartSyntax {
    struct Formal {
        enum Kind: Equatable { case positional, optionalPositional, requiredNamed, optionalNamed }

        let name: String
        let declaration: String
        let kind: Kind

        var isNamed: Bool { kind == .requiredNamed || kind == .optionalNamed }
    }

    /// Recognize plain formals in an already matched declaration. Nested
    /// delimiters and opaque literals in defaults cannot split an argument.
    static func formals(in source: NSString, arguments: Range<Int>, tokens: [TextSyntaxToken]) -> [Formal]? {
        guard !arguments.isEmpty else { return [] }
        let trivia = tokens.lazy.filter { arguments.contains($0.range.location) && [.comment, .string].contains($0.kind) }
        guard !trivia.contains(where: { $0.kind == .comment }) else { return nil }
        let literalEnds = Dictionary(uniqueKeysWithValues: trivia.map { ($0.range.location, NSMaxRange($0.range)) })
        func pieces(_ enclosing: Range<Int>) -> [Range<Int>]? {
            var result: [Range<Int>] = [], cursor = enclosing.lowerBound, start = cursor
            var closers: [UInt16] = []
            var angleDepth = 0, defaulted = false
            while cursor < enclosing.upperBound {
                if let end = literalEnds[cursor] {
                    guard end <= enclosing.upperBound else { return nil }
                    cursor = end
                    continue
                }
                let unit = source.character(at: cursor)
                switch unit {
                case 40, 91, 123: closers.append(unit == 40 ? 41 : unit == 91 ? 93 : 125)
                case 41, 93, 125:
                    guard closers.popLast() == unit else { return nil }
                case 60 where closers.isEmpty, 62 where closers.isEmpty:
                    guard !defaulted else { return nil }
                    angleDepth += unit == 60 ? 1 : -1
                    guard (0...8).contains(angleDepth) else { return nil }
                case 61 where closers.isEmpty && angleDepth == 0: defaulted = true
                case 44 where closers.isEmpty && angleDepth == 0:
                    guard start < cursor, result.count < 32 else { return nil }
                    result.append(start..<cursor)
                    start = cursor + 1
                    defaulted = false
                default: break
                }
                cursor += 1
            }
            guard closers.isEmpty, angleDepth == 0 else { return nil }
            if !string(start..<cursor).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(start..<cursor) }
            return result
        }
        func string(_ range: Range<Int>) -> String {
            source.substring(with: .init(location: range.lowerBound, length: range.count))
        }
        var names = Set<String>()
        func formal(_ range: Range<Int>, optionalGroup: UInt16?) -> Formal? {
            let declaration = string(range).trimmingCharacters(in: .whitespacesAndNewlines)
            let components = declaration.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let left = components.first else { return nil }
            var words = left.split(whereSeparator: \.isWhitespace)
            let required = words.first == "required"
            let named = optionalGroup == 123
            if required { words.removeFirst() }
            guard let identifier = words.popLast(), identifier != "required", identifier != "_",
                  EditorDocumentOutline.isIdentifier(String(identifier), language: .dart), names.insert(String(identifier)).inserted,
                  words.allSatisfy({ $0.utf16.allSatisfy { EditorLexicalCursor.asciiIdentifierContinuation($0)
                      || [36, 44, 46, 60, 62, 63].contains($0) } }), !words.contains("required"),
                  !required || named, components.count == 1 || optionalGroup != nil && !required
                    && components[1].contains(where: { !$0.isWhitespace }) else { return nil }
            let kind: Formal.Kind = if named { required ? .requiredNamed : .optionalNamed }
                else { optionalGroup == 91 ? .optionalPositional : .positional }
            return .init(name: String(identifier), declaration: declaration, kind: kind)
        }
        guard let root = pieces(arguments) else { return nil }
        var result = [Formal]()
        for (index, range) in root.enumerated() {
            var start = range.lowerBound, end = range.upperBound
            while start < end, EditorLexicalCursor.white(source.character(at: start)) { start += 1 }
            while end > start, EditorLexicalCursor.white(source.character(at: end - 1)) { end -= 1 }
            guard start < end else { return nil }
            let opener = source.character(at: start)
            if opener == 123 || opener == 91 {
                guard index == root.count - 1, end - start >= 2, source.character(at: end - 1) == (opener == 123 ? 125 : 93),
                      let subranges = pieces((start + 1)..<(end - 1)), !subranges.isEmpty else { return nil }
                for subrange in subranges {
                    guard let argument = formal(subrange, optionalGroup: opener) else { return nil }
                    result.append(argument)
                }
            } else {
                guard let argument = formal(range, optionalGroup: nil) else { return nil }
                result.append(argument)
            }
        }
        return result
    }
}
