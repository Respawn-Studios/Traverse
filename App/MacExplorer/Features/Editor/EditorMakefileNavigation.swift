import Foundation

/// Literal rule navigation in the draft's UTF-16 coordinates. The shared
/// outline establishes rule headers and keeps recipes and definitions out.
enum EditorMakefileNavigation {
    private struct Token {
        let name: String
        let range: NSRange
        var key: Data { Data(name.utf8) }
        func contains(_ caret: Int) -> Bool { range.location <= caret && caret <= NSMaxRange(range) }
    }

    static func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let missing = EditorDraftReferenceResult.unavailable("Place the insertion point on a literal Makefile target or prerequisite.")
        let limited = EditorDraftReferenceResult.unavailable("Traverse couldn’t check all Makefile rules in this draft.")
        guard draft.utf16.count <= 256 << 10, !cancelled() else { return limited }
        let lines = EditorLineIndex(draft)
        let outline = EditorBuildSyntax.prepare(draft, language: .makefile, lines: lines, cancelled: cancelled).1
        guard outline.availability == .ready, !cancelled() else { return limited }
        let source = draft as NSString
        var targets = [Token](), prerequisites = [Token]()
        for rule in outline.entries {
            guard !cancelled(), targets.count + prerequisites.count < 8_192 else { return limited }
            let header = rule.offset..<(rule.offset + rule.title.utf16.count)
            var unusedSeparator = false
            guard let names = scan(header, in: source, prerequisite: false, sawSeparator: &unusedSeparator)?.tokens,
                  !names.isEmpty, names.allSatisfy({ !$0.name.hasPrefix(".") || $0.name.contains("/") }),
                  let uses = rulePrerequisites(rule, lines: lines, source: source, cancelled: cancelled) else { continue }
            targets.append(contentsOf: names)
            prerequisites.append(contentsOf: uses)
        }
        guard !cancelled(), targets.count + prerequisites.count <= 8_192 else { return limited }
        let selected = prerequisites.first { $0.contains(caret) }
        let chosen = selected ?? (direction == .references ? targets.first { $0.contains(caret) } : nil)
        guard let chosen else { return missing }
        let key = chosen.key
        let definitions = targets.filter { $0.key == key }
        guard !definitions.isEmpty else {
            return .unavailable("This prerequisite has no checked target in the current draft.")
        }
        let matches = direction == .target ? definitions : prerequisites.filter { $0.key == key }
        guard !matches.isEmpty else { return .unavailable("No checked prerequisites use this target in the current draft.") }
        return .locations(matches.map(\.range), named: chosen.name, in: draft)
    }

    private static func rulePrerequisites(_ rule: EditorDocumentOutline.Entry, lines: EditorLineIndex, source: NSString,
                                          cancelled: @Sendable () -> Bool) -> [Token]? {
        guard let arguments = rule.valueRange else { return [] }
        // Outside recipes GNU Make joins backslash-newline with whitespace.
        var start = arguments.lowerBound, contentEnd = arguments.upperBound, line = rule.line
        var result = [Token](), sawSeparator = false
        for _ in 0..<32 {
            guard !cancelled(), start <= contentEnd, contentEnd - start <= 4_096 else { return nil }
            var tail = contentEnd
            while tail > start, source.character(at: tail - 1) == 92 { tail -= 1 }
            let continues = (contentEnd - tail) % 2 == 1
            let end = continues ? contentEnd - 1 : contentEnd
            guard let parsed = scan(start..<end, in: source, prerequisite: true, sawSeparator: &sawSeparator),
                  result.count + parsed.tokens.count <= 256 else { return nil }
            result += parsed.tokens
            if parsed.finished || !continues { return result }
            guard let next = lines.contentRange(at: line) else { return nil }
            start = next.location
            contentEnd = NSMaxRange(next)
            if contentEnd > start, source.character(at: contentEnd - 1) == 13 { contentEnd -= 1 }
            line += 1
        }
        return nil
    }

    private static func scan(_ range: Range<Int>, in source: NSString, prerequisite: Bool, sawSeparator: inout Bool)
        -> (tokens: [Token], finished: Bool)? {
        var position = range.lowerBound, tokens = [Token]()
        while position < range.upperBound {
            let unit = source.character(at: position)
            if EditorLexicalCursor.horizontal(unit) { position += 1; continue }
            if prerequisite {
                if unit == 35 || unit == 59 { return (tokens, true) } // comment or inline recipe
                if unit == 124 {
                    guard !sawSeparator else { return nil }
                    sawSeparator = true
                    position += 1
                    continue
                }
                if unit == 36, let end = simpleUnexpandedVariable(in: source, at: position, until: range.upperBound) {
                    position = end
                    continue
                }
            }
            let start = position
            while position < range.upperBound, isLiteralNameUnit(source.character(at: position)) { position += 1 }
            guard position > start, position - start <= 180 else { return nil }
            if position < range.upperBound {
                let boundary = source.character(at: position)
                guard EditorLexicalCursor.horizontal(boundary) || prerequisite && [35, 59, 124].contains(boundary)
                else { return nil }
            }
            let word = NSRange(location: start, length: position - start)
            tokens.append(.init(name: source.substring(with: word), range: word))
        }
        return (tokens, false)
    }

    private static func simpleUnexpandedVariable(in source: NSString, at start: Int, until limit: Int) -> Int? {
        guard limit - start >= 4 else { return nil }
        let opening = source.character(at: start + 1)
        guard opening == 40 || opening == 123 else { return nil }
        var end = start + 2
        guard EditorLexicalCursor.asciiIdentifierStart(source.character(at: end)) else { return nil }
        repeat { end += 1 }
        while end < limit && EditorLexicalCursor.asciiIdentifierContinuation(source.character(at: end))
        guard end < limit, source.character(at: end) == (opening == 40 ? 41 : 125) else { return nil }
        end += 1
        guard end == limit || [9, 32, 35, 59, 124].contains(source.character(at: end)) else { return nil }
        return end
    }

    private static func isLiteralNameUnit(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.name(unit) || EditorLexicalCursor.digit(unit) || [43, 46, 47].contains(unit)
    }
}
