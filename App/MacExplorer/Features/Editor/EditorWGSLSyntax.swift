import Foundation

/// Lexical presentation and navigation within the current shader draft.
enum EditorWGSLSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let declarations: [String: EditorDocumentOutline.Entry.Kind] = [
        "fn": .function, "struct": .type, "alias": .type, "const": .property, "override": .property, "var": .property,
    ]
    private static let keywords: Set<String> = [
        "alias", "break", "case", "const", "const_assert", "continue", "continuing", "default", "diagnostic", "discard",
        "else", "enable", "fn", "for", "if", "let", "loop", "override", "requires", "return", "struct", "switch", "var", "while",
        "function", "private", "workgroup", "uniform", "storage", "read", "write", "read_write",
    ]
    private static let types: Set<String> = [
        "array", "atomic", "binding_array", "bool", "f16", "f32", "i32", "u32", "ptr", "sampler", "sampler_comparison",
        "vec2", "vec2f", "vec2h", "vec2i", "vec2u", "vec3", "vec3f", "vec3h", "vec3i", "vec3u",
        "vec4", "vec4f", "vec4h", "vec4i", "vec4u", "mat2x2", "mat2x3", "mat2x4", "mat3x2", "mat3x3", "mat3x4",
        "mat4x2", "mat4x3", "mat4x4", "texture_1d", "texture_2d", "texture_3d", "texture_cube", "texture_2d_array",
        "texture_cube_array", "texture_external", "texture_multisampled_2d", "texture_depth_2d", "texture_depth_2d_array",
        "texture_depth_cube", "texture_depth_cube_array", "texture_depth_multisampled_2d", "texture_storage_1d",
        "texture_storage_2d", "texture_storage_2d_array", "texture_storage_3d",
    ]
    private static let number = try? NSRegularExpression(pattern:
        #"\A(?:(?:0|[1-9][0-9]*)[iufh]?|0[xX][0-9a-fA-F]+[iu]?|(?:[0-9]*\.[0-9]+|[0-9]+\.[0-9]*)(?:[eE][+-]?[0-9]+)?[fh]?|[0-9]+[eE][+-]?[0-9]+[fh]?|0[xX](?:(?:[0-9a-fA-F]*\.[0-9a-fA-F]+|[0-9a-fA-F]+\.[0-9a-fA-F]*)(?:[pP][+-]?[0-9]+[fh]?)?|[0-9a-fA-F]+[pP][+-]?[0-9]+[fh]?))\z"#)

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool,
                             cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            var outline = Outline(lines: lines)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if unit == 47, cursor.at(start + 1, 47) {
                        try cursor.advance(2)
                        while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                            try cursor.advance()
                        }
                        try cursor.emit(start, .comment)
                    } else if unit == 47, cursor.at(start + 1, 42) {
                        if try !cursor.consumeNestedBlockComment() { outline.isLimited = true }
                        try cursor.emit(start, .comment)
                    } else if unit == 64 {
                        try cursor.advance()
                        if try cursor.consumeIdentifier(), stylesWords { try cursor.emit(start, .property) }
                    } else if EditorLexicalCursor.digit(unit)
                                || unit == 46 && start + 1 < units.count && EditorLexicalCursor.digit(units[start + 1]) {
                        try consumeNumber(&cursor, stylesWords: stylesWords)
                        outline.punctuation(unit, at: start)
                    } else if try cursor.consumeIdentifier() {
                        guard stylesWords || lines != nil else { continue }
                        guard cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else {
                            outline.punctuation(unit, at: start)
                            continue
                        }
                        let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        let kind = outline.word(word, at: start) ?? colorKind(word)
                        if stylesWords, let kind { try cursor.emit(start, kind) }
                    } else {
                        try cursor.advance()
                        guard !EditorLexicalCursor.white(unit) else { continue }
                        outline.punctuation(unit, at: start)
                        if [40, 41, 44, 58, 59, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                    }
                }
                let syntax = cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, outline.result)
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch let stop as TextSyntaxResult.Fallback { return (.plain(stop), limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private static func colorKind(_ word: String) -> TextSyntaxToken.Kind? {
        if word == "true" || word == "false" { return .literal }
        if types.contains(word) { return .type }
        return keywords.contains(word) ? .keyword : nil
    }

    private static func consumeNumber(_ cursor: inout EditorLexicalCursor, stylesWords: Bool) throws {
        let start = cursor.index
        let hex = cursor.at(start, 48) && (cursor.at(start + 1, 120) || cursor.at(start + 1, 88))
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let next = cursor.units[cursor.index], previous = cursor.units[cursor.index - 1]
            let followsExponent = hex ? previous == 112 || previous == 80 : previous == 101 || previous == 69
            guard EditorLexicalCursor.asciiIdentifierContinuation(next) || next == 46
                    || followsExponent && (next == 43 || next == 45) else { break }
            try cursor.advance()
        }
        let length = cursor.index - start
        guard stylesWords, length <= 128 else { return }
        let text = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
        if number?.firstMatch(in: text, range: .init(location: 0, length: length)) != nil {
            try cursor.emit(start, .number)
        }
    }

    private struct Outline {
        let lines: EditorLineIndex?
        var isLimited = false
        private var braces = 0, parentheses = 0, qualifierDepth = 0
        private var pending: String?
        private var header: Int?
        private var parameters: Int?
        private var opening: Int?
        private var entries: [EditorDocumentOutline.Entry] = []
        private var scopes: [EditorDocumentOutline.Scope] = []

        init(lines: EditorLineIndex?) { self.lines = lines }

        var result: EditorDocumentOutline {
            let incomplete = isLimited || braces != 0 || parentheses != 0 || qualifierDepth != 0 || header != nil || pending != nil
            return .init(availability: incomplete ? .limited : .ready, entries: entries, scopes: scopes)
        }

        mutating func word(_ word: String, at start: Int) -> TextSyntaxToken.Kind? {
            guard braces == 0, parentheses == 0, qualifierDepth == 0 else { return nil }
            if let previous = pending, let kind = declarations[previous], !keywords.contains(word),
               word != "true", word != "false", word != "_" {
                pending = nil
                if let location = lines?.location(at: start) {
                    if entries.count < EditorDocumentOutline.maximumEntries {
                        entries.append(.init(title: word, line: location.line, offset: start, depth: 0, kind: kind))
                        if previous == "fn" || previous == "struct" { header = entries.count - 1; parameters = nil }
                    } else { isLimited = true }
                }
                return kind == .function ? .function : kind == .type ? .type : .property
            }
            pending = declarations[word] == nil ? nil : word
            if pending != nil, header != nil { header = nil; parameters = nil; isLimited = true }
            return nil
        }

        mutating func punctuation(_ unit: UInt16, at start: Int) {
            switch unit {
            case 60 where pending == "var": qualifierDepth += 1
            case 62 where qualifierDepth > 0: qualifierDepth -= 1
            case 40:
                if braces == 0, parentheses == 0, let header, entries[header].kind == .function, parameters == nil {
                    parameters = start
                }
                pending = nil
                parentheses += 1
            case 41:
                if parentheses > 0 { parentheses -= 1 } else { isLimited = true }
            case 123:
                if braces == 0, parentheses == 0, let header, entries[header].kind == .type || parameters != nil {
                    let entry = entries[header]
                    entries[header] = .init(title: entry.title, line: entry.line, offset: entry.offset, depth: 0,
                        kind: entry.kind, parametersOffset: parameters, bodyOpening: start)
                    opening = start
                }
                pending = nil
                braces += 1
            case 125:
                guard braces > 0 else { isLimited = true; return }
                braces -= 1
                if braces == 0 {
                    if let header, let opening, parentheses == 0 {
                        scopes.append(.init(entry: entries[header], end: start + 1,
                            contentStartsAfterLine: lines?.location(at: opening)?.line, openingOffset: opening))
                    }
                    header = nil; parameters = nil; opening = nil
                }
            case 59 where braces == 0 && parentheses == 0:
                pending = nil; header = nil; parameters = nil
            default:
                if qualifierDepth == 0 { pending = nil }
            }
        }
    }
}
