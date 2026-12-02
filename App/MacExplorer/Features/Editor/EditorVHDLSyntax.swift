import Foundation

/// Highlights the current draft and locates written design-unit and subprogram declarations.
enum EditorVHDLSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let keywords: Set<String> = ["abs", "access", "after", "alias", "all", "and", "architecture", "array",
        "assert", "attribute", "begin", "block", "body", "buffer", "bus", "case", "component", "configuration", "constant",
        "context", "disconnect", "downto", "else", "elsif", "end", "entity", "exit", "file", "for", "force", "function",
        "generate", "generic", "group", "guarded", "if", "impure", "in", "inertial", "inout", "is", "label", "library",
        "linkage", "literal", "loop", "map", "mod", "nand", "new", "next", "nor", "not", "null", "of", "on", "open", "or",
        "others", "out", "package", "port", "postponed", "procedure", "process", "protected", "pure", "range", "record",
        "register", "reject", "release", "rem", "report", "return", "rol", "ror", "select", "severity", "shared", "signal", "sla",
        "sll", "sra", "srl", "subtype", "then", "to", "transport", "type", "unaffected", "units", "until", "use", "variable",
        "wait", "when", "while", "with", "xnor", "xor"]
    private static let types: Set<String> = ["bit", "bit_vector", "boolean", "character", "integer", "natural", "positive",
        "real", "signed", "std_logic", "std_logic_vector", "std_ulogic", "std_ulogic_vector", "string", "time", "unsigned"]
    private static let bitStringPrefixes: Set<String> = ["b", "o", "x", "d", "ub", "uo", "ux", "sb", "so", "sx"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        let (syntax, outline, _) = scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
        return (syntax, outline)
    }

    static func declaration(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let units = Array(draft.utf16)
        guard (0...units.count).contains(caret), !cancelled() else { return .unavailable("VHDL navigation is unavailable.") }
        let (_, outline, name) = scan(units, lines: .init(draft), stylesWords: false, caret: caret, cancelled: cancelled)
        guard outline.availability == .ready, !cancelled() else {
            return .unavailable("The draft’s VHDL declarations could not all be checked.")
        }
        guard let name else { return .unavailable("Place the insertion point on a VHDL identifier.") }
        let ranges = outline.entries.compactMap { entry -> NSRange? in
            // Package bodies mark their outline title. The source name ends
            // before this marker even for an extended identifier.
            let spelling = entry.title.hasSuffix(" (body)") ? String(entry.title.dropLast(" (body)".count)) : entry.title
            let matches = name.hasPrefix("\\") ? name.utf8.elementsEqual(spelling.utf8) : name.lowercased() == spelling.lowercased()
            guard matches else { return nil }
            return NSRange(location: entry.offset, length: spelling.utf16.count)
        }
        guard !ranges.isEmpty else { return .unavailable("No declaration with that name was found in this VHDL draft.") }
        return .locations(ranges, named: name, in: draft)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool, caret: Int? = nil,
                             cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline, String?) {
        guard !cancelled() else { return (.plain(.cancelled), limited, nil) }
        return withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            var outline = Outline(lines: lines, caret: caret), canSuffix = false
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if EditorLexicalCursor.white(unit) { try cursor.advance(); continue }
                    if unit == 45, cursor.at(start + 1, 45) {
                        while cursor.index < units.count, !newline(units[cursor.index]) { try cursor.advance() }
                        try cursor.emit(start, .comment)
                        continue
                    }
                    if unit == 47, cursor.at(start + 1, 42) {
                        try cursor.advance(2)
                        while cursor.index < units.count, !(cursor.at(cursor.index, 42) && cursor.at(cursor.index + 1, 47)) {
                            try cursor.advance()
                        }
                        if cursor.index < units.count { try cursor.advance(2) }
                        else { outline.isLimited = true }
                        try cursor.emit(start, .comment)
                        continue
                    }
                    switch unit {
                    case 34:
                        if try !delimited(&cursor, by: 34) { outline.isLimited = true }
                        try cursor.emit(start, .string)
                        outline.push(nil); canSuffix = true
                    case 92:
                        if try delimited(&cursor, by: 92), cursor.index > start + 2,
                           cursor.index - start <= EditorDocumentOutline.maximumTitleUnits {
                            outline.word(.init(spelling: String(decoding: units[start..<cursor.index], as: UTF16.self),
                                keyword: nil, offset: start))
                        } else { outline.push(nil); outline.isLimited = true }
                        canSuffix = true
                    case 39 where !canSuffix && cursor.at(start + 2, 39) && units[start + 1] >= 32:
                        try cursor.advance(3); try cursor.emit(start, .string)
                        outline.push(nil); canSuffix = true
                    case _ where EditorLexicalCursor.asciiIdentifierStart(unit):
                        try cursor.advance()
                        while cursor.index < units.count, EditorLexicalCursor.asciiIdentifierContinuation(units[cursor.index]) {
                            try cursor.advance()
                        }
                        guard cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else {
                            outline.push(nil); canSuffix = true; continue
                        }
                        let spelling = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        let lower = spelling.lowercased(), keyword = keywords.contains(lower) ? lower : nil
                        if bitStringPrefixes.contains(lower), cursor.at(cursor.index, 34) {
                            if try !delimited(&cursor, by: 34) { outline.isLimited = true }
                            try cursor.emit(start, .string)
                            outline.push(nil); canSuffix = true
                            continue
                        }
                        if unit != 95, !spelling.hasSuffix("_"), !spelling.contains("__") {
                            outline.word(.init(spelling: spelling, keyword: keyword, offset: start),
                                allowsNavigation: !cursor.at(start - 1, 39))
                        } else { outline.push(nil) }
                        if stylesWords {
                            if keyword != nil { try cursor.emit(start, .keyword) }
                            else if types.contains(lower) { try cursor.emit(start, .type) }
                            else if lower == "true" || lower == "false" { try cursor.emit(start, .literal) }
                        }
                        canSuffix = keyword == nil
                    case _ where EditorLexicalCursor.digit(unit):
                        guard let end = EditorLexicalCursor.scriptNumberEnd(units, at: start, allowsBinary: false,
                            cancelled: check) else { throw EditorLexicalStop.cancelled }
                        try cursor.advance(end - start)
                        if cursor.at(cursor.index, 35), try !basedLiteralTail(&cursor) { outline.isLimited = true }
                        if stylesWords { try cursor.emit(start, .number) }
                        outline.push(nil); canSuffix = false
                    default:
                        try cursor.advance()
                        if unit == 40 || unit == 59 { outline.subprogram() }
                        if [39, 40, 41, 44, 46, 58, 59, 91, 93].contains(unit) { try cursor.emit(start, .punctuation) }
                        outline.push(nil); canSuffix = unit == 41 || unit == 93
                    }
                }
                let syntax = cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited, nil) }
                return (syntax, .init(availability: outline.isLimited ? .limited : .ready, entries: outline.entries), outline.nameAtCaret)
            } catch let stop as EditorLexicalStop { return (stop.result, limited, nil) }
            catch { return (.plain(.cancelled), limited, nil) }
        }
    }

    private static func delimited(_ cursor: inout EditorLexicalCursor, by delimiter: UInt16) throws -> Bool {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            guard !newline(unit) else { return false }
            try cursor.advance()
            if unit == delimiter {
                guard cursor.at(cursor.index, delimiter) else { return true }
                try cursor.advance()
            }
        }
        return false
    }

    private static func newline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }

    private static func basedLiteralTail(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        try cursor.advance()
        while cursor.index < cursor.units.count, !newline(cursor.units[cursor.index]), !cursor.at(cursor.index, 35) {
            try cursor.advance()
        }
        guard cursor.at(cursor.index, 35) else { return false }
        try cursor.advance()
        guard cursor.at(cursor.index, 69) || cursor.at(cursor.index, 101) else { return true }
        let sign = cursor.index + 1
        let digits = cursor.at(sign, 43) || cursor.at(sign, 45) ? sign + 1 : sign
        guard cursor.units.indices.contains(digits), EditorLexicalCursor.digit(cursor.units[digits]) else { return true }
        try cursor.advance(digits - cursor.index)
        while cursor.index < cursor.units.count,
              EditorLexicalCursor.digit(cursor.units[cursor.index]) || cursor.at(cursor.index, 95) { try cursor.advance() }
        return true
    }

    private struct Word {
        let spelling: String
        let keyword: String?
        let offset: Int
    }

    private struct Outline {
        let lines: EditorLineIndex?
        let caret: Int?
        var history: [Word?] = []
        var entries: [EditorDocumentOutline.Entry] = []
        var isLimited = false
        var nameAtCaret: String?

        mutating func push(_ word: Word?) {
            guard lines != nil else { return }
            history.append(word)
            if history.count > 4 { history.removeFirst() }
        }

        private func previous(_ distance: Int) -> Word? {
            guard history.count >= distance else { return nil }
            return history[history.count - distance]
        }

        mutating func word(_ value: Word, allowsNavigation: Bool = true) {
            if allowsNavigation, value.keyword == nil, let caret,
               (value.offset...(value.offset + value.spelling.utf16.count)).contains(caret) {
                nameAtCaret = value.spelling
            }
            if value.keyword == "is" {
                let context = previous(2)?.keyword
                if context == "entity" || context == "package" { append(previous(1), as: .type) }
                else if context == "body", previous(3)?.keyword == "package" { append(previous(1), as: .type, suffix: " (body)") }
                else if context == "of", previous(1)?.keyword == nil, previous(1) != nil,
                        let kind = previous(4)?.keyword, kind == "architecture" || kind == "configuration" {
                    append(previous(3), as: .type)
                }
                subprogram()
            } else if value.keyword == "return" { subprogram() }
            push(value)
        }

        mutating func subprogram() {
            guard let kind = previous(2)?.keyword, kind == "function" || kind == "procedure",
                  previous(3)?.keyword != "end" else { return }
            append(previous(1), as: .function)
        }

        private mutating func append(_ name: Word?, as kind: EditorDocumentOutline.Entry.Kind, suffix: String = "") {
            guard let name, name.keyword == nil, let location = lines?.location(at: name.offset) else { return }
            guard entries.count < EditorDocumentOutline.maximumEntries else { isLimited = true; return }
            entries.append(.init(title: name.spelling + suffix, line: location.line,
                offset: name.offset, depth: 0, kind: kind))
        }
    }
}
