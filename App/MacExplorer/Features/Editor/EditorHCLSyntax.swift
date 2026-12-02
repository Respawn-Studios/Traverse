import Foundation

/// Bounded native HCL presentation for an open buffer. Templates are opaque
/// to the editor's bracket commands. Nothing evaluates the configuration.
enum EditorHCLSyntax {
    typealias Entry = EditorDocumentOutline.Entry
    typealias Scope = EditorDocumentOutline.Scope

    private static let blockLabels = [
        "terraform": 0, "locals": 0, "import": 0, "moved": 0, "removed": 0,
        "variable": 1, "output": 1, "provider": 1, "module": 1, "check": 1,
        "resource": 2, "data": 2, "ephemeral": 2
    ]
    private static let keywords = Set(blockLabels.keys).union(["for", "in", "if", "dynamic", "lifecycle"])
    private static let literals: Set<String> = ["true", "false", "null"]
    private static let punctuators = Set("!%&()*+,-./:<?=>[]{}|".utf16)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if try comment(&cursor) {
                        try cursor.emit(start, .comment)
                    } else if unit == 34 {
                        try quoted(&cursor, depth: 0)
                        try cursor.emit(start, .string)
                    } else if try heredoc(&cursor, depth: 0) {
                        try cursor.emit(start, .string)
                    } else if nameStart(unit) {
                        try cursor.advance()
                        while cursor.index < units.count && nameUnit(units[cursor.index]) { try cursor.advance() }
                        guard stylesWords else { continue }
                        let next = try cursor.horizontalEnd(cursor.index)
                        if cursor.at(next, 61), !cursor.at(next + 1, 61), !cursor.at(next + 1, 62) {
                            try cursor.emit(start, .property)
                        } else if cursor.index - start <= 12 {
                            let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                            if keywords.contains(word) { try cursor.emit(start, .keyword) }
                            else if literals.contains(word) { try cursor.emit(start, .literal) }
                        }
                    } else if EditorLexicalCursor.digit(unit) {
                        try cursor.advance()
                        while cursor.index < units.count {
                            let next = units[cursor.index]
                            guard nameUnit(next) || next == 46 || next == 43 else { break }
                            try cursor.advance()
                        }
                        if stylesWords, try cursor.decimal(start, cursor.index) { try cursor.emit(start, .number) }
                    } else {
                        try cursor.advance()
                        if punctuators.contains(unit) { try cursor.emit(start, .punctuation) }
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func nameStart(_ unit: UInt16) -> Bool { unit != 45 && EditorLexicalCursor.name(unit) }
    private static func nameUnit(_ unit: UInt16) -> Bool { EditorLexicalCursor.name(unit) || EditorLexicalCursor.digit(unit) }
    private static func newline(_ i: Int, in c: EditorLexicalCursor) -> Bool { c.at(i, 10) || c.at(i, 13) }

    private static func comment(_ c: inout EditorLexicalCursor) throws -> Bool {
        let start = c.index
        if c.at(start, 35) || c.at(start, 47) && c.at(start + 1, 47) {
            while c.index < c.units.count, !newline(c.index, in: c) { try c.advance() }
            return true
        }
        guard c.at(start, 47) && c.at(start + 1, 42) else { return false }
        try c.advance(2)
        while c.index < c.units.count {
            if c.at(c.index, 42) && c.at(c.index + 1, 47) { try c.advance(2); break }
            try c.advance()
        }
        return true
    }

    private static func quoted(_ c: inout EditorLexicalCursor, depth: Int) throws {
        guard depth < 32 else { throw EditorLexicalStop.tokenBudget }
        try c.advance()
        while c.index < c.units.count && !newline(c.index, in: c) {
            let offset = c.index
            if c.at(offset, 34) { try c.advance(); return }
            if c.at(offset, 92), offset + 1 < c.units.count, !newline(offset + 1, in: c) {
                try c.advance(2)
            } else if try !templateControl(&c, depth: depth) { try c.advance() }
        }
    }

    private static func heredoc(_ c: inout EditorLexicalCursor, depth: Int) throws -> Bool {
        let offset = c.index
        guard c.at(offset, 60), c.at(offset + 1, 60) else { return false }
        let indented = c.at(offset + 2, 45), start = offset + (indented ? 3 : 2)
        guard start < c.units.count, nameStart(c.units[start]) else { return false }
        var end = start + 1
        while end < c.units.count && nameUnit(c.units[end]) { end += 1; try c.poll() }
        guard newline(end, in: c) else { return false }
        guard end - start <= 180, depth < 32 else { throw EditorLexicalStop.tokenBudget }
        let name = start..<end
        try c.advance(end - offset + (c.at(end, 13) && c.at(end + 1, 10) ? 2 : 1))
        let body = c.index
        while c.index < c.units.count {
            if c.index == body || newline(c.index - 1, in: c) {
                let marker = indented ? try c.horizontalEnd(c.index) : c.index
                let after = marker + name.count
                if after <= c.units.count, after == c.units.count || newline(after, in: c),
                   c.units[marker..<after].elementsEqual(c.units[name]) {
                    try c.advance(after - c.index)
                    return true
                }
            }
            if try !templateControl(&c, depth: depth) { try c.advance() }
        }
        return true
    }

    private static func templateControl(_ c: inout EditorLexicalCursor, depth: Int) throws -> Bool {
        let offset = c.index, unit = c.units[offset]
        guard unit == 36 || unit == 37 else { return false }
        if c.at(offset + 1, unit), c.at(offset + 2, 123) { try c.advance(3); return true }
        guard c.at(offset + 1, 123) else { return false }
        try c.advance(2)
        var braces = 1
        while c.index < c.units.count && braces > 0 {
            let next = c.units[c.index]
            if try comment(&c) { continue }
            if next == 34 { try quoted(&c, depth: depth + 1); continue }
            if try heredoc(&c, depth: depth + 1) { continue }
            if next == 123 { braces += 1 }
            if next == 125 { braces -= 1 }
            guard braces <= 128 else { throw EditorLexicalStop.tokenBudget }
            try c.advance()
        }
        return true
    }

    private struct Reference {
        enum Namespace: String { case variable = "var", local, module }
        let namespace: Namespace
        let name: String
        let range: NSRange
        var identifier: String { namespace.rawValue + "." + name }
    }

    static func recognizesReference(in source: NSString, at caret: Int) -> Bool {
        (0...source.length).contains(caret) && reference(in: source, at: caret) != nil
    }

    static func declaration(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let source = draft as NSString
        guard source.length <= 131_072, (0...source.length).contains(caret), !cancelled(),
              let reference = reference(in: source, at: caret) else {
            return .unavailable("Place the caret on var.name, local.name or module.name in this draft.")
        }
        let syntax = TextSyntax.color(draft, language: .hcl, cancelled: cancelled)
        guard case .tokens(let tokens) = syntax,
              let delimiters = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .hcl, cancelled: cancelled) else {
            return .unavailable("The current HCL structure couldn’t be read.")
        }
        guard !tokens.contains(where: { ($0.kind == .string || $0.kind == .comment)
            && NSIntersectionRange($0.range, reference.range).length > 0 }) else {
            return .unavailable("Choose an HCL reference in code.")
        }
        let comments = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        for pair in delimiters.pairs where pair.opening < reference.range.location
            && pair.closing >= NSMaxRange(reference.range) {
            if cancelled() { return .unavailable("The HCL reference check stopped.") }
            if (pair.openingUnit == 91 || pair.openingUnit == 123),
               loopShadows(reference.namespace.rawValue, after: pair.opening, before: pair.closing, in: source, comments: comments) {
                return .unavailable("This name is bound by a for expression.")
            }
        }

        let lines = EditorLineIndex(draft)
        let outline = outline(source, lines: lines, tokens: tokens, delimiters: delimiters, cancelled: cancelled)
        guard !outline.limited, !cancelled() else { return .unavailable("The current HCL structure couldn’t be read.") }
        let declarations: [NSRange]
        switch reference.namespace {
        case .variable, .module:
            let prefix = reference.namespace == .variable ? "variable " : "module "
            guard !outline.entries.contains(where: { $0.title.hasPrefix(prefix) && $0.title.contains("\\") }) else {
                return .unavailable("This draft contains an escaped declaration label. Choose a literal declaration name.")
            }
            let title = prefix + reference.name
            declarations = outline.scopes.compactMap { scope in
                scope.entry.title.utf8.elementsEqual(title.utf8) ? NSRange(location: scope.entry.offset, length: 0) : nil
            }
        case .local:
            let localBodies = Set(outline.scopes.filter { $0.entry.title == "locals" }.compactMap(\.openingOffset))
            var matches: [NSRange] = []
            for token in tokens where token.kind == .property && token.range.length == reference.name.utf16.count {
                if cancelled() { return .unavailable("The HCL reference check stopped.") }
                let offset = token.range.location
                guard source.substring(with: token.range).utf8.elementsEqual(reference.name.utf8),
                      let body = delimiters.pairs.lazy.filter({ $0.opening < offset && offset < $0.closing })
                        .max(by: { $0.opening < $1.opening }),
                      localBodies.contains(body.opening) else { continue }
                matches.append(token.range)
                if matches.count == 2 { break }
            }
            declarations = matches
        }
        guard !cancelled() else { return .unavailable("The HCL reference check stopped.") }
        guard declarations.count == 1 else {
            return .unavailable(declarations.isEmpty ? "No declaration for this name is available in this draft."
                : "More than one declaration for this name appears in this draft.")
        }
        return .locations(declarations, named: reference.identifier, in: draft)
    }

    private static func reference(in source: NSString, at caret: Int) -> Reference? {
        func traversalUnit(_ unit: UInt16) -> Bool { nameUnit(unit) || unit == 46 }
        var start = caret, end = caret
        while start > 0 && caret - start <= 384 && traversalUnit(source.character(at: start - 1)) { start -= 1 }
        while end < source.length && end - start <= 384 && traversalUnit(source.character(at: end)) { end += 1 }
        guard (1...384).contains(end - start) else { return nil }
        var trailingBase = start
        while trailingBase > 0 && start - trailingBase <= 384
            && EditorLexicalCursor.white(source.character(at: trailingBase - 1)) { trailingBase -= 1 }
        guard start - trailingBase <= 384,
              trailingBase == 0 || source.character(at: trailingBase - 1) != 46 else { return nil }
        let parts = source.substring(with: .init(location: start, length: end - start)).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let namespace = Reference.Namespace(rawValue: String(parts[0])) else { return nil }
        let name = parts[1]
        guard name.unicodeScalars.first.map({ $0 == "_" || $0.properties.isXIDStart }) == true,
              name.unicodeScalars.dropFirst().allSatisfy({ $0 == "-" || $0.properties.isXIDContinue }) else { return nil }
        let length = parts[0].utf16.count + 1 + name.utf16.count
        guard caret <= start + length else { return nil }
        return .init(namespace: namespace, name: String(name), range: .init(location: start, length: length))
    }

    private static func loopShadows(_ namespace: String, after opening: Int, before closing: Int,
                                    in source: NSString, comments: [Int: Int]) -> Bool {
        var cursor = opening + 1
        func trivia() {
            while cursor < closing {
                if let end = comments[cursor] { cursor = end }
                else if EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
                else { return }
            }
        }
        func word() -> String {
            trivia()
            let start = cursor
            while cursor < closing && nameUnit(source.character(at: cursor)) { cursor += 1 }
            return source.substring(with: .init(location: start, length: cursor - start))
        }
        guard word() == "for" else { return false }
        let first = word()
        trivia()
        if cursor < closing, source.character(at: cursor) == 44 {
            cursor += 1
            let second = word()
            return word() == "in" && (first == namespace || second == namespace)
        }
        return word() == "in" && first == namespace
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        delimiters: EditorDelimiterWalk.Capture,
                        cancelled: () -> Bool) -> (entries: [Entry], scopes: [Scope], limited: Bool) {
        let strings = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .string }
            .map { ($0.range.location, $0.range) })
        let bodyEnds = Dictionary(uniqueKeysWithValues: delimiters.pairs.lazy
            .filter { $0.openingUnit == 123 && !$0.insideExpression }.map { ($0.opening, $0.closing + 1) })
        var entries: [Entry] = [], scopes: [Scope] = []
        var nesting: [UInt16] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], [], true) }
            let offset = token.range.location
            if token.kind == .punctuation {
                switch source.character(at: offset) {
                case 40: nesting.append(41)
                case 91: nesting.append(93)
                case 123: nesting.append(125)
                case 41, 93, 125:
                    guard nesting.popLast() == source.character(at: offset) else {
                        return (entries, scopes, true)
                    }
                default: break
                }
                continue
            }
            guard nesting.isEmpty, token.kind == .keyword,
                  let position = lines.location(at: offset), position.column <= 257,
                  ((offset - position.column + 1)..<offset).allSatisfy({ EditorLexicalCursor.horizontal(source.character(at: $0)) })
            else { continue }
            let kind = source.substring(with: token.range)
            guard let count = blockLabels[kind],
                  let (labels, opening) = header(after: NSMaxRange(token.range), count: count,
                    in: source, strings: strings) else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else {
                return (entries, scopes, true)
            }
            let title = labels.isEmpty ? kind : kind + " " + labels.joined(separator: ".")
            let entry = Entry(title: title, line: position.line, offset: offset,
                depth: 0, kind: .type, bodyOpening: opening)
            entries.append(entry)
            if let end = bodyEnds[opening] {
                scopes.append(.init(entry: entry, end: end, contentStartsAfterLine: position.line, openingOffset: opening))
            }
        }
        return cancelled() ? ([], [], true) : (entries, scopes, false)
    }

    private static func header(after start: Int, count: Int, in source: NSString,
                               strings: [Int: NSRange]) -> ([String], Int)? {
        let limit = min(source.length, start + 512)
        var offset = start, labels: [String] = []
        func skipSpaces() {
            while offset < limit && EditorLexicalCursor.horizontal(source.character(at: offset)) { offset += 1 }
        }
        for _ in 0..<count {
            let previous = offset
            skipSpaces()
            guard offset < limit, offset > previous else { return nil }
            let value: String
            if source.character(at: offset) == 34, let range = strings[offset],
               range.length >= 2, NSMaxRange(range) <= limit,
               source.character(at: NSMaxRange(range) - 1) == 34 {
                value = source.substring(with: .init(location: offset + 1, length: range.length - 2))
                offset = NSMaxRange(range)
            } else {
                let name = offset
                guard nameStart(source.character(at: offset)) else { return nil }
                repeat { offset += 1 } while offset < limit && nameUnit(source.character(at: offset))
                value = source.substring(with: .init(location: name, length: offset - name))
                guard value.unicodeScalars.dropFirst().allSatisfy({ $0 == "-" || $0.properties.isXIDContinue }),
                      value.unicodeScalars.first.map({ $0 == "_" || $0.properties.isXIDStart }) == true else { return nil }
            }
            guard !value.isEmpty, value.utf16.count <= 180,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !value.contains("$" + "{"), !value.contains("%{") else { return nil }
            labels.append(value)
        }
        skipSpaces()
        return offset < limit && source.character(at: offset) == 123 ? (labels, offset) : nil
    }
}
