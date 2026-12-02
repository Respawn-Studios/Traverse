import Foundation

/// The core text format and spec-test scripts are edited as text. This pass
/// recognizes written names, without resolving imports or running a module.
enum EditorWebAssemblySyntax {
    private static let empty = EditorDocumentOutline(availability: .limited, entries: [])
    private static let fieldKinds: [String: EditorDocumentOutline.Entry.Kind] = [
        "func": .function, "type": .type, "global": .property, "table": .property,
        "memory": .property, "tag": .property, "elem": .property, "data": .property,
    ]
    private static let types: Set<String> = [
        "i32", "i64", "f32", "f64", "v128", "funcref", "externref", "anyref",
        "eqref", "i31ref", "structref", "arrayref", "exnref", "nullref", "ref",
    ]
    private static let keywords: Set<String> = [
        "module", "import", "export", "start", "param", "result", "local", "mut", "struct", "array",
        "sub", "final", "rec", "declare", "shared", "block", "loop", "if", "then", "else", "end",
        "try_table", "throw", "throw_ref", "catch", "catch_all", "catch_ref", "catch_all_ref", "br",
        "br_if", "br_table", "br_on_null", "br_on_non_null", "call", "call_indirect", "call_ref",
        "return", "return_call", "return_call_ref", "return_call_indirect", "drop", "select",
        "nop", "unreachable", "register", "invoke", "get", "assert_return", "assert_trap",
        "assert_exhaustion", "assert_invalid", "assert_malformed", "assert_unlinkable",
    ]
    private static let instructionFamilies: Set<String> = [
        "i32", "i64", "f32", "f64", "v128", "i8x16", "i16x8", "i32x4", "i64x2", "f32x4", "f64x2",
        "local", "global", "memory", "table", "ref", "i31", "array", "struct", "data", "elem",
    ]
    private static let idPunctuation = Set("!#$%&'*+-./:<=>?@\\^_`|~".utf8)
    private static let number = try? NSRegularExpression(pattern:
        #"\A[+-]?(?:inf|nan(?::0x[0-9a-fA-F](?:_?[0-9a-fA-F])*)?|[0-9](?:_?[0-9])*(?:\.(?:[0-9](?:_?[0-9])*)?)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?|0x[0-9a-fA-F](?:_?[0-9a-fA-F])*(?:\.(?:[0-9a-fA-F](?:_?[0-9a-fA-F])*)?)?(?:[pP][+-]?[0-9](?:_?[0-9])*)?)\z"#)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool,
                             cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), empty) }
        return withoutActuallyEscaping(cancelled) { check in
            var c = EditorLexicalCursor(units, cancelled: check)
            var outline = Outline(lines: lines)
            do {
                while c.index < units.count {
                    let start = c.index, unit = units[start]
                    switch unit {
                    case 40 where c.at(start + 1, 59):
                        if try !blockComment(&c) { outline.limited = true }
                        try c.emit(start, .comment)
                    case 59 where c.at(start + 1, 59):
                        try c.advance(2)
                        while c.index < units.count, !c.at(c.index, 10), !c.at(c.index, 13) { try c.advance() }
                        try c.emit(start, .comment)
                    case 34:
                        outline.other()
                        if try !string(&c) { outline.limited = true }
                        try c.emit(start, .string)
                    case 40, 41:
                        outline.parenthesis(opening: unit == 40)
                        try c.advance()
                        try c.emit(start, .punctuation)
                    case 9, 10, 13, 32:
                        try c.advance()
                    case 59:
                        outline.other()
                        outline.limited = true
                        try c.advance()
                    default:
                        try c.advance()
                        while c.index < units.count, !separator(units[c.index]) { try c.advance() }
                        guard stylesWords || lines != nil else { continue }
                        guard c.index - start <= EditorDocumentOutline.maximumTitleUnits else {
                            outline.other()
                            continue
                        }
                        let word = String(decoding: units[start..<c.index], as: UTF16.self)
                        let identifier = isIdentifier(word)
                        outline.word(word, at: start, identifier: identifier)
                        if stylesWords, let kind = kind(of: word, identifier: identifier) { try c.emit(start, kind) }
                    }
                }
                let syntax = c.finish()
                guard case .tokens = syntax else { return (syntax, empty) }
                return (syntax, outline.result)
            } catch let limit as EditorLexicalStop { return (limit.result, empty) }
            catch let reason as TextSyntaxResult.Fallback { return (.plain(reason), empty) }
            catch { return (.plain(.cancelled), empty) }
        }
    }

    private struct Outline {
        let lines: EditorLineIndex?
        var limited = false
        private var depth = 0
        private var insideModule = false
        private var expectsHead = false
        private var pendingName: EditorDocumentOutline.Entry.Kind?
        private var entries: [EditorDocumentOutline.Entry] = []

        init(lines: EditorLineIndex?) { self.lines = lines }

        var result: EditorDocumentOutline {
            .init(availability: limited || depth != 0 ? .limited : .ready, entries: entries)
        }

        mutating func parenthesis(opening: Bool) {
            other()
            if opening {
                depth += 1
                expectsHead = true
            } else if depth > 0 {
                if depth == 1 { insideModule = false }
                depth -= 1
            } else { limited = true }
        }

        mutating func other() {
            expectsHead = false
            pendingName = nil
        }

        mutating func word(_ word: String, at offset: Int, identifier: Bool) {
            guard let lines else { return }
            let kind = pendingName
            pendingName = nil
            if expectsHead {
                if depth == 1 && word == "module" {
                    insideModule = true
                    pendingName = .heading
                } else if depth == 1 || (depth == 2 && insideModule) {
                    pendingName = fieldKinds[word]
                }
                expectsHead = false
            } else if identifier, let kind, let location = lines.location(at: offset) {
                guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
                entries.append(.init(title: word, line: location.line, offset: offset, depth: depth - 1, kind: kind))
            }
        }
    }

    private static func blockComment(_ c: inout EditorLexicalCursor) throws -> Bool {
        try c.advance(2)
        var nesting = 1
        while c.index < c.units.count {
            if c.at(c.index, 40), c.at(c.index + 1, 59) {
                guard nesting < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                nesting += 1
                try c.advance(2)
            } else if c.at(c.index, 59), c.at(c.index + 1, 41) {
                nesting -= 1
                try c.advance(2)
                if nesting == 0 { return true }
            } else { try c.advance() }
        }
        return false
    }

    private static func string(_ c: inout EditorLexicalCursor) throws -> Bool {
        try c.advance()
        while c.index < c.units.count, !c.at(c.index, 10), !c.at(c.index, 13) {
            if c.at(c.index, 34) { try c.advance(); return true }
            if c.at(c.index, 92) {
                try c.advance()
                if c.index < c.units.count, !c.at(c.index, 10), !c.at(c.index, 13) { try c.advance() }
            } else { try c.advance() }
        }
        return false
    }

    private static func separator(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.white(unit) || unit == 40 || unit == 41 || unit == 34 || unit == 59
    }

    private static func isIdentifier(_ word: String) -> Bool {
        let bytes = word.utf8
        return bytes.first == 36 && bytes.count > 1 && bytes.dropFirst().allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || idPunctuation.contains($0)
        }
    }

    private static func kind(of word: String, identifier: Bool) -> TextSyntaxToken.Kind? {
        if identifier { return .property }
        if types.contains(word) { return .type }
        if fieldKinds[word] != nil || keywords.contains(word) { return .keyword }
        if let dot = word.firstIndex(of: "."), dot != word.index(before: word.endIndex),
           instructionFamilies.contains(String(word[..<dot])) { return .keyword }
        if let first = word.utf8.first, (48...57).contains(first) || first == 43 || first == 45 || first == 105 || first == 110,
           number?.firstMatch(in: word, range: .init(location: 0, length: word.utf16.count)) != nil { return .number }
        return nil
    }
}
