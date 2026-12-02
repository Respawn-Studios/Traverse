import Foundation

enum EditorGettextSyntax {
    static func prepare(_ text: String, lines: EditorLineIndex,
        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.limited ? .limited : .ready, entries: scanner.entries))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private enum Role { case context, source, plural, translation }

    private struct Field {
        let role: Role
        let line: Int
        let offset: Int
        var prefix: [UInt16] = []
        var hasText = false

        mutating func append(_ text: ArraySlice<UInt16>) {
            hasText = hasText || !text.isEmpty
            let limit = role == .context ? 40 : 100
            if role == .source || role == .context {
                prefix.append(contentsOf: text.prefix(limit + 1 - prefix.count))
            }
        }

        var caption: String {
            let limit = role == .context ? 40 : 100
            guard prefix.count > limit else { return String(decoding: prefix, as: UTF16.self) }
            var preview = prefix.prefix(limit)
            if let last = preview.last, (0xD800...0xDBFF).contains(last) { preview = preview.dropLast() }
            return String(decoding: preview, as: UTF16.self) + "…"
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var limited = false
        private var active: Field?
        private var source: Field?
        private var context: Field?
        private var translation: Field?
        private var hasEmptyTranslation = false
        private var fuzzy = false
        private var malformed = false
        private var units: [UInt16] { cursor.units }

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            for line in 0..<lines.contentLineCount {
                try cursor.poll()
                guard let range = lines.contentRange(at: line) else { continue }
                let end = NSMaxRange(range)
                let start = try skipSpace(from: range.location, to: end)
                guard start < end else { finishEntry(); continue }
                if units[start] == 35 {
                    if active != nil || source != nil { finishEntry() }
                    try cursor.emit(start, .comment, end: end)
                    if start + 1 < end, units[start + 1] == 44, end - start <= 1024 {
                        let flags = String(decoding: units[(start + 2)..<end], as: UTF16.self)
                        fuzzy = fuzzy || flags.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "fuzzy" }
                    }
                } else if units[start] == 34, var field = active {
                    malformed = try !readStrings(from: start, to: end, into: &field) || malformed
                    active = field
                } else {
                    try startField(from: start, to: end, line: line)
                }
            }
            finishEntry()
        }

        private mutating func startField(from start: Int, to end: Int, line: Int) throws {
            finishField()
            let word = units[start..<min(end, start + 24)].prefix { !EditorLexicalCursor.horizontal($0) }
            let role: Role
            let title = String(decoding: word, as: UTF16.self)
            switch title {
            case "msgctxt": role = .context
            case "msgid": role = .source
            case "msgid_plural": role = .plural
            case "msgstr": role = .translation
            default:
                let plural = word.dropFirst(7).dropLast()
                guard title.hasPrefix("msgstr["), title.hasSuffix("]"), (1...3).contains(plural.count),
                      plural.allSatisfy(EditorLexicalCursor.digit) else {
                    malformed = true
                    return
                }
                role = .translation
            }
            if (role == .source || role == .context), source != nil { finishEntry() }
            try cursor.emit(start, role == .translation ? .property : .keyword, end: word.endIndex)
            let opening = try skipSpace(from: word.endIndex, to: end)
            var field = Field(role: role, line: line + 1, offset: opening + 1)
            guard opening < end, try readStrings(from: opening, to: end, into: &field) else {
                malformed = true
                return
            }
            active = field
        }

        private mutating func readStrings(from start: Int, to end: Int, into field: inout Field) throws -> Bool {
            var index = start
            while index < end {
                let opening = index
                guard units[opening] == 34 else { return false }
                index += 1
                while index < end, units[index] != 34 {
                    index += units[index] == 92 ? 2 : 1
                    try cursor.poll()
                }
                guard index < end else { return false }
                field.append(units[(opening + 1)..<index])
                try cursor.emit(opening, .string, end: index + 1)
                index = try skipSpace(from: index + 1, to: end)
            }
            return true
        }

        private mutating func skipSpace(from start: Int, to end: Int) throws -> Int {
            var index = start
            while index < end, EditorLexicalCursor.horizontal(units[index]) { index += 1; try cursor.poll() }
            return index
        }

        private mutating func finishField() {
            guard let active else { return }
            self.active = nil
            switch active.role {
            case .source: source = active
            case .context: context = active
            case .plural: malformed = malformed || source == nil
            case .translation:
                if translation == nil { translation = active }
                hasEmptyTranslation = hasEmptyTranslation || !active.hasText
            }
        }

        private mutating func finishEntry() {
            finishField()
            defer {
                source = nil
                context = nil
                translation = nil
                hasEmptyTranslation = false
                fuzzy = false
                malformed = false
            }
            guard !malformed else { limited = true; return }
            guard let source else {
                limited = limited || context != nil || translation != nil
                return
            }
            guard let translation else { limited = true; return }
            guard source.hasText else { return } // The catalog header has an empty source ID.
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            var title = source.caption
            if let context, context.hasText { title += " · " + context.caption }
            if fuzzy { title += " · Needs Review" }
            else if hasEmptyTranslation { title += " · Untranslated" }
            entries.append(.init(title: title, line: translation.line, offset: translation.offset, depth: 0, kind: .property))
        }
    }
}
