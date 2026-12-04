import Foundation

/// Colors the draft and locates its written targets. Includes and command
/// bindings are text. Variable expansions are never evaluated.
enum EditorNinjaSyntax {
    private static let statements: Set<String> = ["build", "rule", "pool", "default", "include", "subninja"]
    private struct RuleMention {
        let range: NSRange
        let isDeclaration: Bool
    }

    private struct Header {
        let entry: EditorDocumentOutline.Entry
        let rule: RuleMention?
    }

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        let (syntax, outline, _) = scan(Array(text.utf16), lines: lines, cancelled: cancelled)
        return (syntax, outline)
    }

    static func findRule(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                         cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let limited = EditorDraftReferenceResult.unavailable("Traverse couldn’t check all Ninja rules in this draft.")
        let missing = EditorDraftReferenceResult.unavailable(direction == .target
            ? "Place the caret on the rule name after the colon in a build statement."
            : "Place the caret on a Ninja rule name in a rule or build statement.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return limited }
        let source = draft as NSString
        guard (0..<source.length).contains(caret) else { return missing }
        let (syntax, outline, rules) = scan(Array(draft.utf16), lines: .init(draft), collectingRules: true, cancelled: cancelled)
        guard case .tokens = syntax, outline.availability == .ready, !cancelled() else { return limited }
        guard let selected = rules.first(where: {
            NSLocationInRange(caret, $0.range) && (direction == .references || !$0.isDeclaration)
        }) else { return missing }
        let name = source.substring(with: selected.range)
        if name == "phony" { return .unavailable("phony is a built-in Ninja rule.") }
        let matching = rules.filter { source.substring(with: $0.range) == name }
        let declarations = matching.filter(\.isDeclaration)
        guard declarations.count == 1 else {
            return .unavailable("This draft does not contain one unique rule with that name.")
        }
        let locations = direction == .target ? declarations : matching.filter { !$0.isDeclaration }
        guard !cancelled() else { return limited }
        guard !locations.isEmpty else { return .unavailable("No build statements in this draft use that rule.") }
        return .locations(locations.map(\.range), named: name, in: draft)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, collectingRules: Bool = false, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline, [RuleMention]) {
        var entries: [EditorDocumentOutline.Entry] = []
        var rules: [RuleMention] = []
        let unavailable = EditorDocumentOutline(availability: .limited, entries: [])
        guard !cancelled() else { return (.plain(.cancelled), unavailable, []) }
        return withoutActuallyEscaping(cancelled) { check in
            var c = EditorLexicalCursor(units, cancelled: check)
            var continuation = false, limited = false
            do {
                while c.index < units.count {
                    let line = c.index
                    let first = try c.horizontalEnd(line)
                    while c.index < units.count, !c.at(c.index, 10), !c.at(c.index, 13) { try c.advance() }
                    let end = c.index
                    if first < end, !continuation, c.at(first, 35) {
                        try c.emit(first, .comment, end: end)
                    } else if first < end {
                        if !continuation {
                            if let statement = try header(from: first, through: end, topLevel: first == line, lines: lines,
                                                          collectingRules: collectingRules, cursor: &c) {
                                if entries.count < EditorDocumentOutline.maximumEntries {
                                    entries.append(statement.entry)
                                    if let rule = statement.rule { rules.append(rule) }
                                } else { limited = true }
                            }
                        }
                        try substitutions(from: first, through: end, cursor: &c)
                    }
                    let fullComment = !continuation && first < end && c.at(first, 35)
                    var marker = end
                    while marker > first, c.at(marker - 1, 36) { marker -= 1; try c.poll() }
                    continuation = !fullComment && (end - marker) % 2 == 1
                    if c.at(c.index, 13) { try c.advance() }
                    if c.at(c.index, 10) { try c.advance() }
                }
                let syntax = c.finish()
                guard case .tokens = syntax else { return (syntax, unavailable, []) }
                return (syntax, .init(availability: limited ? .limited : .ready, entries: entries), rules)
            } catch let limit as EditorLexicalStop { return (limit.result, unavailable, []) }
            catch { return (.plain(.cancelled), unavailable, []) }
        }
    }

    private static func header(from start: Int, through end: Int, topLevel: Bool, lines: EditorLineIndex?,
                               collectingRules: Bool, cursor c: inout EditorLexicalCursor) throws -> Header? {
        let wordEnd = try nameEnd(start, end, cursor: &c)
        guard wordEnd > start, wordEnd - start <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let next = try c.horizontalEnd(wordEnd)
        if next < end, c.at(next, 61) {
            try c.emit(start, .property, end: wordEnd)
            return nil
        }
        let word = String(decoding: c.units[start..<wordEnd], as: UTF16.self)
        guard topLevel, next > wordEnd, next < end, statements.contains(word) else { return nil }
        try c.emit(start, .keyword, end: wordEnd)
        guard let lines, let position = lines.location(at: next) else { return nil }
        let kind: EditorDocumentOutline.Entry.Kind
        let titleEnd: Int
        var mention: RuleMention?
        switch word {
        case "rule", "pool":
            kind = word == "rule" ? .function : .type
            titleEnd = try nameEnd(next, end, cursor: &c)
            guard try c.horizontalEnd(titleEnd) == end else { return nil }
            if collectingRules, word == "rule" {
                mention = .init(range: NSRange(location: next, length: titleEnd - next), isDeclaration: true)
            }
        case "build":
            kind = .heading
            titleEnd = try firstPathEnd(next, end, cursor: &c)
            guard let separator = try buildSeparator(from: titleEnd, through: end, cursor: &c) else { return nil }
            let rule = try c.horizontalEnd(separator + 1)
            let ruleEnd = try nameEnd(rule, end, cursor: &c)
            guard ruleEnd > rule else { return nil }
            if collectingRules, !c.units[next..<separator].contains(35),
               ruleEnd == end || EditorLexicalCursor.horizontal(c.units[ruleEnd]) || c.at(ruleEnd, 124) {
                mention = .init(range: NSRange(location: rule, length: ruleEnd - rule), isDeclaration: false)
            }
        default: return nil
        }
        guard titleEnd > next, titleEnd - next <= EditorDocumentOutline.maximumTitleUnits else { return nil }
        let title = String(decoding: c.units[next..<titleEnd], as: UTF16.self)
        return .init(entry: .init(title: title, line: position.line, offset: next, depth: 0, kind: kind), rule: mention)
    }

    private static func nameEnd(_ start: Int, _ end: Int, cursor c: inout EditorLexicalCursor) throws -> Int {
        var index = start
        while index < end, acceptsName(c.units[index], dots: true) { index += 1; try c.poll() }
        return index
    }

    private static func acceptsName(_ unit: UInt16, dots: Bool) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || dots && unit == 46
    }

    private static func firstPathEnd(_ first: Int, _ end: Int, cursor c: inout EditorLexicalCursor) throws -> Int {
        var index = first
        while index < end {
            let value = c.units[index]
            if EditorLexicalCursor.horizontal(value) || value == 58 || value == 124 { break }
            index += value == 36 && index + 1 < end ? 2 : 1
            try c.poll()
        }
        return index
    }

    private static func buildSeparator(from start: Int, through end: Int, cursor c: inout EditorLexicalCursor) throws -> Int? {
        var index = start
        while index < end {
            if c.at(index, 58) { return index }
            index += c.at(index, 36) && index + 1 < end ? 2 : 1
            try c.poll()
        }
        return nil
    }

    private static func substitutions(from start: Int, through end: Int, cursor c: inout EditorLexicalCursor) throws {
        var index = start
        while index < end {
            try c.poll()
            guard c.at(index, 36) else { index += 1; continue }
            let marker = index
            index += 1
            if index == end { try c.emit(marker, .punctuation, end: index); break }
            if [UInt16(32), 36, 58].contains(c.units[index]) {
                index += 1
                try c.emit(marker, .punctuation, end: index)
                continue
            }
            let braced = c.at(index, 123)
            if braced { index += 1 }
            let name = index
            while index < end, acceptsName(c.units[index], dots: braced) { index += 1; try c.poll() }
            guard index > name, !braced || index < end && c.at(index, 125) else { continue }
            if braced { index += 1 }
            try c.emit(marker, .property, end: index)
        }
    }
}
