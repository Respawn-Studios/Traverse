import Foundation

/// Literal declarations and styling from the draft. Meson is never run and
/// subproject paths, variables and format strings remain source text.
enum EditorMesonSyntax {
    private static let control: Set<String> = [
        "and", "break", "continue", "elif", "else", "endif", "endforeach", "foreach", "if", "in", "not", "or",
    ]
    private static let declarations: [String: EditorDocumentOutline.Entry.Kind] = [
        "project": .heading, "option": .property, "subdir": .heading, "subproject": .heading,
        "executable": .function, "library": .function, "static_library": .function, "shared_library": .function,
        "shared_module": .function, "both_libraries": .function, "build_target": .function, "custom_target": .function,
        "run_target": .function, "alias_target": .function, "test": .function, "benchmark": .function,
    ]
    private static let punctuation = Set("()[]{}.,:+-*/%=!<>?\\".utf16)
    private static let bases = ["0x": 16, "0o": 8, "0b": 2]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { check in
            var cursor = EditorLexicalCursor(units, cancelled: check)
            do { return try scan(&cursor, stylesWords: stylesWords) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func scan(_ cursor: inout EditorLexicalCursor, stylesWords: Bool) throws -> TextSyntaxResult {
        while cursor.index < cursor.units.count {
            let start = cursor.index, unit = cursor.units[start]
            let formatted = unit == 102 && cursor.at(start + 1, 39)
            if unit == 35 {
                try cursor.advance()
                while cursor.index < cursor.units.count && !cursor.at(cursor.index, 10) && !cursor.at(cursor.index, 13) {
                    try cursor.advance()
                }
                try cursor.emit(start, .comment)
            } else if unit == 39 || formatted {
                if formatted { try cursor.advance() }
                try readString(&cursor)
                try cursor.emit(start, .string)
            } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                try cursor.advance()
                while cursor.index < cursor.units.count && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) {
                    try cursor.advance()
                }
                guard stylesWords, cursor.index - start <= 64 else { continue }
                let word = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
                let after = try cursor.horizontalEnd(cursor.index)
                if control.contains(word) { try cursor.emit(start, .keyword) }
                else if word == "true" || word == "false" { try cursor.emit(start, .literal) }
                else if cursor.at(after, 40) { try cursor.emit(start, .function) }
                else if cursor.at(after, 58) { try cursor.emit(start, .property) }
            } else if EditorLexicalCursor.digit(unit) {
                try cursor.advance()
                while cursor.index < cursor.units.count && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) {
                    try cursor.advance()
                }
                guard stylesWords, cursor.index - start <= 64 else { continue }
                let spelling = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
                let radix = bases[String(spelling.prefix(2))] ?? 10
                let digits = radix == 10 ? spelling[...] : spelling.dropFirst(2)
                if UInt64(digits, radix: radix) != nil { try cursor.emit(start, .number) }
            } else {
                try cursor.advance()
                if punctuation.contains(unit) { try cursor.emit(start, .punctuation) }
            }
        }
        return cursor.finish()
    }

    private static func readString(_ cursor: inout EditorLexicalCursor) throws {
        let start = cursor.index
        let multiline = cursor.at(start + 1, 39) && cursor.at(start + 2, 39)
        try cursor.advance(multiline ? 3 : 1)
        while cursor.index < cursor.units.count {
            let index = cursor.index
            if multiline {
                if cursor.at(index, 39) && cursor.at(index + 1, 39) && cursor.at(index + 2, 39) {
                    try cursor.advance(3)
                    return
                }
            } else {
                if cursor.at(index, 10) || cursor.at(index, 13) { return }
                if cursor.at(index, 39) { try cursor.advance(); return }
                if cursor.at(index, 92), index + 1 < cursor.units.count,
                   !cursor.at(index + 1, 10), !cursor.at(index + 1, 13) {
                    try cursor.advance(2)
                    continue
                }
            }
            try cursor.advance()
        }
    }

    static func outline(_ text: String, lines: EditorLineIndex, syntax: TextSyntaxResult, prepared: EditorDelimiterWalk.Capture? = nil,
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        let limited = EditorDocumentOutline(availability: .limited, entries: [])
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes, case .tokens(let tokens) = syntax,
              let pairs = prepared ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .meson, cancelled: cancelled)
        else { return limited }
        let input = Array(text.utf16)
        let source = text as NSString

        func after(_ index: Int) -> Int? {
            var prior = NSMaxRange(tokens[index].range), next = index + 1
            while tokens.indices.contains(next) {
                let token = tokens[next], first = token.range.location
                guard prior <= first, first <= input.count, input[prior..<first].allSatisfy(EditorLexicalCursor.white) else { return nil }
                if token.kind != .comment { return next }
                prior = NSMaxRange(token.range)
                next += 1
            }
            return nil
        }

        func punctuationUnit(_ token: TextSyntaxToken) -> UInt16? {
            let index = token.range.location
            guard token.kind == .punctuation, token.range.length == 1, input.indices.contains(index) else { return nil }
            return input[index]
        }

        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var truncated = false
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return limited }
            guard token.kind == .function, let kind = declarations[source.substring(with: token.range)] else { continue }
            var preceding = token.range.location - 1
            while preceding >= 0 && EditorLexicalCursor.horizontal(input[preceding]) { preceding -= 1 }
            guard preceding < 0 || input[preceding] != 46, let opening = after(index),
                  punctuationUnit(tokens[opening]) == 40 else { continue }
            guard let pair = pairs.matches.matchingOffsets(at: tokens[opening].range), pair.0 < pair.1 else {
                truncated = true
                continue
            }
            guard
                  let quote = after(opening), tokens[quote].kind == .string,
                  let separator = after(quote), let end = punctuationUnit(tokens[separator]), end == 41 || end == 44,
                  tokens[separator].range.location <= pair.1 else { continue }
            let literal = tokens[quote].range
            guard (3...EditorDocumentOutline.maximumTitleUnits + 2).contains(literal.length),
                  input[literal.location] == 39, input[NSMaxRange(literal) - 1] == 39 else { continue }
            let nameRange = (literal.location + 1)..<(NSMaxRange(literal) - 1)
            guard input[nameRange].allSatisfy({ $0 != 39 && $0 != 92 && $0 >= 32 }),
                  let line = lines.location(at: token.range.location)?.line else { continue }
            let name = String(decoding: input[nameRange], as: UTF16.self)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else { truncated = true; break }
            var item = EditorDocumentOutline.Entry(title: name, line: line, offset: token.range.location, depth: 0, kind: kind)
            item.valueRange = nameRange
            entries.append(item)
            if let close = lines.location(at: pair.1), close.line > line {
                scopes.append(.init(entry: item, end: pair.1, contentStartsAfterLine: line))
            }
        }
        return cancelled() ? limited : .init(availability: truncated ? .limited : .ready, entries: entries, scopes: scopes)
    }
}
