import Foundation

/// Recognize explicitly named top-level build calls inside the captured draft.
/// Arguments, imports and build rules are never evaluated.
enum EditorStarlarkOutline {
    static func isBazelBuildFile(_ name: String?) -> Bool {
        name == "BUILD" || name == "BUILD.bazel"
    }

    static func localLabel(in source: NSString, token: TextSyntaxToken) -> String? {
        let start = token.range.location
        guard token.kind == .string, (4...EditorDocumentOutline.maximumTitleUnits + 3).contains(token.range.length),
              start >= 0, start <= source.length, token.range.length <= source.length - start,
              source.character(at: start + 1) == 58 else { return nil }
        let end = NSMaxRange(token.range)
        let quote = source.character(at: start)
        guard [34, 39].contains(quote), source.character(at: end - 1) == quote,
              start == 0 || !EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: start - 1)) else { return nil }
        // A literal operand in a concatenation does not identify a target.
        let concatenation: [UInt16] = [34, 39, 43, 92]
        guard let left = labelBoundary(in: source, at: start - 1, step: -1),
              let right = labelBoundary(in: source, at: end, step: 1), right != 35,
              !concatenation.contains(left), !concatenation.contains(right) else { return nil }
        let name = source.substring(with: .init(location: start + 2, length: token.range.length - 3))
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf16.allSatisfy {
                EditorLexicalCursor.asciiIdentifierContinuation($0) || [43, 45, 46].contains($0)
            }
        }) else { return nil }
        return name
    }

    private static func labelBoundary(in source: NSString, at offset: Int, step: Int) -> UInt16? {
        var cursor = offset
        for _ in 0..<64 {
            guard cursor >= 0, cursor < source.length else { return 0 }
            let unit = source.character(at: cursor)
            if !EditorLexicalCursor.white(unit) { return unit }
            cursor += step
        }
        return nil
    }

    static func findLocalTarget(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let limited = EditorDraftReferenceResult.unavailable("Traverse couldn’t check all Bazel targets in this draft.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return limited }
        let syntax = TextSyntax.color(draft, language: .starlark, cancelled: cancelled)
        guard case .tokens(let tokens) = syntax else { return limited }
        let source = draft as NSString
        guard let token = tokens.first(where: { NSLocationInRange(caret, $0.range) }),
              let name = localLabel(in: source, token: token) else {
            return .unavailable("Place the insertion point in a simple local Bazel label such as :library.")
        }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .starlark,
            lines: .init(draft), cancelled: cancelled)
        guard outline.availability == .ready, !cancelled() else { return limited }
        let matches = outline.entries.filter { $0.kind == .element && $0.title.utf8.elementsEqual(name.utf8) }
        guard let match = matches.first else { return .unavailable("No Bazel target with this literal name appears in this draft.") }
        guard matches.count == 1 else { return .unavailable("More than one top-level call uses this Bazel target name.") }
        return .locations([.init(location: match.offset, length: 1)], named: name, in: draft)
    }

    static func namedCalls(in source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                           pairs: [EditorDelimiterWalk.Pair], limit: Int, cancelled: () -> Bool)
        -> (scopes: [EditorDocumentOutline.Scope], isLimited: Bool) {
        let opaque = Dictionary(uniqueKeysWithValues: tokens.lazy
            .filter { $0.kind == .string || $0.kind == .comment }.map { ($0.range.location, $0) })
        let endings = Dictionary(uniqueKeysWithValues: pairs.map { ($0.opening, $0.closing) })
        var scopes: [EditorDocumentOutline.Scope] = []
        var cursor = 0, nextCheck = 0
        while cursor < source.length {
            if cursor >= nextCheck {
                if cancelled() { return (scopes, true) }
                nextCheck = cursor + 256
            }
            let opening = cursor
            if let token = opaque[opening] { cursor = NSMaxRange(token.range); continue }
            let unit = source.character(at: opening)
            guard [40, 41, 91, 93, 123, 125].contains(unit) else { cursor += 1; continue }
            guard let closing = endings[opening] else { return (scopes, true) }
            cursor = closing + 1
            guard unit == 40, let start = lines.location(at: opening),
                  let end = lines.location(at: closing), start.column > 1, start.column <= 129,
                  let closingLine = lines.contentRange(at: end.line - 1) else { continue }
            let offset = opening + 1 - start.column
            let prefix = source.substring(with: .init(location: offset, length: opening - offset))
            guard isCallee(prefix), !continuesPreviousLine(start.line, source: source, lines: lines),
                  onlyTrivia(from: cursor, to: NSMaxRange(closingLine), source: source, opaque: opaque),
                  let name = literalName(in: (opening + 1)..<closing, source: source,
                    opaque: opaque, endings: endings, cancelled: cancelled) else { continue }
            guard scopes.count < limit else { return (scopes, true) }
            let entry = EditorDocumentOutline.Entry(title: name, line: start.line, offset: offset, depth: 0, kind: .element)
            scopes.append(.init(entry: entry, end: cursor, openingOffset: opening))
        }
        return (scopes, cancelled())
    }

    private static func isCallee(_ raw: String) -> Bool {
        let callee = raw.trimmingCharacters(in: .whitespaces)
        guard !callee.isEmpty, raw.utf16.first == callee.utf16.first,
              !["load", "def", "if", "for", "return"].contains(callee) else { return false }
        return callee.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { piece in
            piece.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true
                && piece.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation)
        }
    }

    private static func continuesPreviousLine(_ line: Int, source: NSString, lines: EditorLineIndex) -> Bool {
        guard line >= 2, let previous = lines.contentRange(at: line - 2) else { return false }
        var end = NSMaxRange(previous)
        while end > previous.location, EditorLexicalCursor.horizontal(source.character(at: end - 1)) { end -= 1 }
        return end > previous.location && source.character(at: end - 1) == 92
    }

    private static func literalName(in arguments: Range<Int>, source: NSString, opaque: [Int: TextSyntaxToken],
                                    endings: [Int: Int], cancelled: () -> Bool) -> String? {
        var name: String?
        var start = arguments.lowerBound, cursor = start, nextCheck = start
        while cursor <= arguments.upperBound {
            if cursor >= nextCheck {
                if cancelled() { return nil }
                nextCheck = cursor + 256
            }
            if cursor == arguments.upperBound || source.character(at: cursor) == 44 {
                let head = skipTrivia(from: start, to: cursor, source: source, opaque: opaque)
                if cursor - head >= 4, source.substring(with: .init(location: head, length: 4)) == "name" {
                    let equal = skipTrivia(from: head + 4, to: cursor, source: source, opaque: opaque)
                    if equal < cursor, source.character(at: equal) == 61 {
                        let value = skipTrivia(from: equal + 1, to: cursor, source: source, opaque: opaque)
                        guard name == nil, let token = opaque[value], token.kind == .string,
                              (3...EditorDocumentOutline.maximumTitleUnits + 2).contains(token.range.length),
                              onlyTrivia(from: NSMaxRange(token.range), to: cursor, source: source, opaque: opaque)
                        else { return nil }
                        let last = NSMaxRange(token.range) - 1, quote = source.character(at: value)
                        guard [34, 39].contains(quote), source.character(at: last) == quote else { return nil }
                        let literal = source.substring(with: .init(location: value + 1, length: last - value - 1))
                        guard !literal.isEmpty,
                              !literal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                              !literal.contains("\\"), !literal.utf16.contains(quote) else { return nil }
                        name = literal
                    }
                }
                start = cursor + 1
                cursor = start
            } else if let token = opaque[cursor] { cursor = NSMaxRange(token.range) }
            else if let closing = endings[cursor], closing < arguments.upperBound { cursor = closing + 1 }
            else { cursor += 1 }
        }
        return name
    }

    private static func onlyTrivia(from start: Int, to end: Int, source: NSString, opaque: [Int: TextSyntaxToken]) -> Bool {
        skipTrivia(from: start, to: end, source: source, opaque: opaque) == end
    }

    private static func skipTrivia(from start: Int, to end: Int, source: NSString, opaque: [Int: TextSyntaxToken]) -> Int {
        var cursor = start
        while cursor < end {
            if let token = opaque[cursor], token.kind == .comment { cursor = NSMaxRange(token.range) }
            else if EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
            else { break }
        }
        return cursor
    }
}
