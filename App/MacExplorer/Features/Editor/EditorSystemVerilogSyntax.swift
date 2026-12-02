import Foundation

/// Presentation of written declarations. Macros and includes stay as source text.
enum EditorSystemVerilogSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let endings = ["module": "endmodule", "macromodule": "endmodule", "interface": "endinterface",
        "program": "endprogram", "package": "endpackage", "class": "endclass", "function": "endfunction", "task": "endtask"]
    private static let closingWords = Set(endings.values)
    private static let keywords: Set<String> = ["always", "always_comb", "always_ff", "always_latch", "assign", "assert", "automatic",
        "begin", "break", "case", "casex", "casez", "continue", "default", "do", "else", "end", "endcase", "endgenerate",
        "enum", "export", "extends", "extern", "final", "for", "foreach", "forever", "fork", "generate", "if", "import", "initial",
        "inout", "input", "interface", "join", "join_any", "join_none", "localparam", "modport", "new", "output", "package",
        "parameter", "posedge", "negedge", "priority", "property", "pure", "ref", "repeat", "return", "signed", "static", "struct",
        "super", "this", "typedef", "union", "unique", "unsigned", "virtual", "wait", "while", "with"]
    private static let types: Set<String> = ["bit", "byte", "chandle", "event", "int", "integer", "logic", "longint", "real",
        "realtime", "reg", "shortint", "shortreal", "string", "time", "tri", "void", "wire"]
    private static let directives: Set<String> = ["begin_keywords", "celldefine", "default_nettype", "define", "else", "elsif",
        "end_keywords", "endcelldefine", "endif", "ifdef", "ifndef", "include", "line", "nounconnected_drive", "pragma",
        "resetall", "timescale", "unconnected_drive", "undef", "undefineall"]
    private static let number = try? NSRegularExpression(pattern:
        #"\A(?:(?:[0-9][0-9_]*)?'[sS]?(?:[bB][01xXzZ?][01xXzZ?_]*|[oO][0-7xXzZ?][0-7xXzZ?_]*|[dD](?:[0-9][0-9_]*|[xXzZ?]_*)|[hH][0-9a-fA-FxXzZ?][0-9a-fA-FxXzZ?_]*)|'[01xXzZ]|[0-9][0-9_]*(?:\.[0-9][0-9_]*)?(?:[eE][+-]?[0-9][0-9_]*)?(?:fs|ps|ns|us|ms|s)?)\z"#)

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
                    if EditorLexicalCursor.white(unit) { try cursor.advance(); continue }
                    if unit == 47, cursor.at(start + 1, 47) {
                        while cursor.index < units.count, !isNewline(units[cursor.index]) { try cursor.advance() }
                        try cursor.emit(start, .comment)
                    } else if (unit == 47 || unit == 40), cursor.at(start + 1, 42) {
                        if try !block(&cursor, closing: unit == 47 ? 47 : 41, permitsStrings: unit == 40) {
                            outline.isLimited = true
                        }
                        try cursor.emit(start, unit == 47 || !stylesWords ? .comment : .property)
                    } else if unit == 34 {
                        if try !quoted(&cursor) { outline.isLimited = true }
                        try cursor.emit(start, .string)
                    } else if unit == 96 {
                        let isDirective = try directive(&cursor)
                        if !isDirective { outline.skipMacroName() }
                        try cursor.emit(start, stylesWords ? .property : .comment)
                    } else if unit == 92 || unit == 36 || EditorLexicalCursor.asciiIdentifierStart(unit) {
                        try cursor.advance()
                        while cursor.index < units.count {
                            let next = units[cursor.index]
                            guard unit == 92 ? !EditorLexicalCursor.white(next) : isWordUnit(next) else { break }
                            try cursor.advance()
                        }
                        guard cursor.index - start <= EditorDocumentOutline.maximumTitleUnits else {
                            outline.skipMacroName()
                            continue
                        }
                        let word = String(decoding: units[start..<cursor.index], as: UTF16.self)
                        outline.word(word, at: start, escaped: unit == 92)
                        if stylesWords, let kind = style(word) { try cursor.emit(start, kind) }
                    } else if EditorLexicalCursor.digit(unit) || unit == 39 && start + 1 < units.count && isWordUnit(units[start + 1]) {
                        try consumeNumber(&cursor, stylesWords: stylesWords)
                    } else {
                        try cursor.advance()
                        outline.punctuation(unit, at: start)
                        if [40, 41, 44, 58, 59, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
                    }
                }
                let syntax = cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, outline.result)
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private static func style(_ word: String) -> TextSyntaxToken.Kind? {
        if word.hasPrefix("$"), word.count > 1 { return .function }
        if types.contains(word) { return .type }
        return isKeyword(word) ? .keyword : nil
    }

    private static func isKeyword(_ word: String) -> Bool {
        keywords.contains(word) || endings[word] != nil || closingWords.contains(word)
    }

    private static func isNewline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }
    private static func isWordUnit(_ unit: UInt16) -> Bool { EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 36 }

    private static func quoted(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let unit = cursor.units[cursor.index]
            if isNewline(unit) { return false }
            try cursor.advance()
            if unit == 34 { return true }
            if unit == 92, cursor.index < cursor.units.count {
                if cursor.at(cursor.index, 13), cursor.at(cursor.index + 1, 10) { try cursor.advance(2) }
                else { try cursor.advance() }
            }
        }
        return false
    }

    private static func block(_ cursor: inout EditorLexicalCursor, closing: UInt16, permitsStrings: Bool) throws -> Bool {
        try cursor.advance(2)
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, closing) { try cursor.advance(2); return true }
            if permitsStrings, cursor.at(cursor.index, 34) { _ = try quoted(&cursor) }
            else { try cursor.advance() }
        }
        return false
    }

    private static func directive(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        try cursor.advance()
        let start = cursor.index
        while cursor.index < cursor.units.count, isWordUnit(cursor.units[cursor.index]) { try cursor.advance() }
        guard cursor.index - start <= 32, directives.contains(String(decoding: cursor.units[start..<cursor.index], as: UTF16.self))
        else { return false }
        while cursor.index < cursor.units.count {
            if isNewline(cursor.units[cursor.index]) {
                guard cursor.at(cursor.index - 1, 92) else { break }
                if cursor.at(cursor.index, 13), cursor.at(cursor.index + 1, 10) { try cursor.advance(2); continue }
            }
            try cursor.advance()
        }
        return true
    }

    private static func consumeNumber(_ cursor: inout EditorLexicalCursor, stylesWords: Bool) throws {
        let start = cursor.index
        try cursor.advance()
        while cursor.index < cursor.units.count {
            let next = cursor.units[cursor.index], previous = cursor.units[cursor.index - 1]
            guard isWordUnit(next) || [39, 46, 63].contains(next)
                    || (previous == 101 || previous == 69) && (next == 43 || next == 45) else { break }
            try cursor.advance()
        }
        let length = cursor.index - start
        guard stylesWords, length <= 128 else { return }
        let text = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
        if number?.firstMatch(in: text, range: .init(location: 0, length: length)) != nil { try cursor.emit(start, .number) }
    }

    private struct Outline {
        struct Header {
            var spelling: String
            var name: (title: String, offset: Int)? = nil
            var arguments: Int? = nil
            var skippedName = false
            let scope: Bool
            var isFunction: Bool { spelling == "function" || spelling == "task" }
        }
        let lines: EditorLineIndex?
        var isLimited = false
        private var header: Header?
        private var closers: [UInt16] = []
        private var scopes: [EditorDocumentOutline.Scope] = []
        private var opens: [(ending: String, entry: EditorDocumentOutline.Entry)] = []
        private var entries: [EditorDocumentOutline.Entry] = []
        private var prototype = false
        private var previous: String?
        private var afterHash = false

        init(lines: EditorLineIndex?) { self.lines = lines }

        var result: EditorDocumentOutline {
            let incomplete = isLimited || header != nil || !opens.isEmpty || !closers.isEmpty
            return .init(availability: incomplete ? .limited : .ready, entries: entries, scopes: scopes)
        }

        mutating func skipMacroName() {
            guard closers.isEmpty, let header, header.arguments == nil else { return }
            if header.isFunction || header.name == nil { self.header?.skippedName = true }
        }

        mutating func word(_ word: String, at offset: Int, escaped: Bool) {
            guard lines != nil, closers.isEmpty else { return }
            defer { previous = word; afterHash = false }
            if !escaped, closingWords.contains(word) {
                if header != nil { header = nil; isLimited = true }
                if opens.last?.ending == word, let open = opens.popLast() {
                    scopes.append(.init(entry: open.entry, end: offset + word.utf16.count, openingOffset: open.entry.bodyOpening))
                } else { isLimited = true }
                prototype = false
                return
            }
            if var current = header {
                if !escaped, current.spelling == "interface", current.name == nil, word == "class" {
                    current.spelling = "class"
                    header = current
                    return
                }
                let validName = escaped ? word.count > 1 : ((!isKeyword(word) && !types.contains(word) && !word.hasPrefix("$"))
                    || (current.isFunction && word == "new"))
                guard !current.skippedName, current.arguments == nil, current.isFunction || current.name == nil,
                      validName else { return }
                current.name = (word, offset)
                header = current
                return
            }
            if !escaped, ["extern", "pure", "typedef", "import", "export"].contains(word) { prototype = true }
            if !escaped, endings[word] != nil, (word != "interface" || previous != "virtual") {
                header = .init(spelling: word, scope: !prototype)
            }
        }

        mutating func punctuation(_ unit: UInt16, at offset: Int) {
            guard let lines else { return }
            defer { previous = nil; afterHash = unit == 35 }
            switch unit {
            case 40, 91, 123:
                if unit == 40, !afterHash, closers.isEmpty, header?.isFunction == true,
                   header?.name != nil, header?.arguments == nil { header?.arguments = offset }
                guard closers.count < 128 else { isLimited = true; return }
                closers.append(unit == 40 ? 41 : unit == 91 ? 93 : 125)
            case 41, 93, 125:
                if closers.last == unit { closers.removeLast() }
                else { isLimited = true }
            case 59 where closers.isEmpty:
                defer { header = nil; prototype = false }
                guard let header else { return }
                guard let name = header.name, !header.skippedName, let location = lines.location(at: name.offset),
                      let ending = endings[header.spelling], entries.count < EditorDocumentOutline.maximumEntries else {
                    isLimited = true
                    return
                }
                let entry = EditorDocumentOutline.Entry(title: name.title, line: location.line, offset: name.offset,
                    depth: opens.count, kind: header.isFunction ? .function : .type,
                    parametersOffset: header.arguments, bodyOpening: header.scope ? offset : nil)
                entries.append(entry)
                if header.scope { opens.append((ending, entry)) }
            default: break
            }
        }
    }
}
