import Foundation

/// One opened OpenSSH configuration buffer supplies the colors and sections.
enum EditorSSHConfigSyntax {
    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.limited ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.scopes))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var limited = false
        private var section: EditorDocumentOutline.Entry?

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        private var units: [UInt16] { cursor.units }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            for line in 0..<lines.contentLineCount {
                try cursor.poll()
                guard let range = lines.contentRange(at: line) else { continue }
                let end = NSMaxRange(range)
                let start = try cursor.horizontalEnd(range.location)
                guard start < end else { continue }
                if units[start] == 35 {
                    try cursor.emit(start, .comment, end: end)
                    continue
                }
                var afterKeyword = start
                while afterKeyword < end, EditorLexicalCursor.asciiIdentifierContinuation(units[afterKeyword]) {
                    afterKeyword += 1
                    try cursor.poll()
                }
                guard afterKeyword > start, afterKeyword - start <= 128,
                      afterKeyword == end || EditorLexicalCursor.horizontal(units[afterKeyword]) || units[afterKeyword] == 61 else { continue }
                let keyword = String(decoding: units[start..<afterKeyword], as: UTF16.self).lowercased()
                let beginsSection = keyword == "host" || keyword == "match"
                if beginsSection { closeSection(at: range.location) }
                try cursor.emit(start, beginsSection || keyword == "include" ? .keyword : .property, end: afterKeyword)
                var value = try cursor.horizontalEnd(afterKeyword)
                if value < end, units[value] == 61 {
                    try cursor.emit(value, .punctuation, end: value + 1)
                    value = try cursor.horizontalEnd(value + 1)
                }
                let arguments = try scanArguments(from: min(value, end), to: end)
                if beginsSection, arguments.complete, value < arguments.end, units[value] != 61 {
                    openSection(keyword: keyword, from: value, to: arguments.end, at: start, line: line + 1)
                }
            }
            closeSection(at: units.count)
        }

        private mutating func scanArguments(from start: Int, to end: Int) throws -> (end: Int, complete: Bool) {
            var offset = start, lastContent = start
            while offset < end {
                let unit = units[offset]
                if unit == 35 {
                    try cursor.emit(offset, .comment, end: end)
                    break
                }
                if unit == 34 || unit == 39 {
                    let quote = offset
                    offset += 1
                    while offset < end, units[offset] != unit {
                        offset += units[offset] == 92 && offset + 1 < end ? 2 : 1
                        try cursor.poll()
                    }
                    let complete = offset < end
                    if complete { offset += 1 }
                    try cursor.emit(quote, .string, end: offset)
                    if !complete { return (offset, false) }
                } else if unit == 92 && offset + 1 < end {
                    offset += 2
                } else {
                    offset += 1
                }
                if !EditorLexicalCursor.horizontal(unit) { lastContent = offset }
                try cursor.poll()
            }
            return (lastContent, true)
        }

        private mutating func openSection(keyword: String, from start: Int, to end: Int, at offset: Int, line: Int) {
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            let head = keyword == "host" ? "Host " : "Match "
            let maximum = EditorDocumentOutline.maximumTitleUnits - head.utf16.count
            var stop = end - start > maximum ? start + maximum - 1 : end
            if (0xD800...0xDBFF).contains(units[stop - 1]) { stop -= 1 }
            let title = head + String(decoding: units[start..<stop], as: UTF16.self) + (end > stop ? "…" : "")
            let entry = EditorDocumentOutline.Entry(title: title, line: line, offset: offset, depth: 0, kind: .heading)
            entries.append(entry)
            section = entry
        }

        private mutating func closeSection(at end: Int) {
            guard let section else { return }
            scopes.append(.init(entry: section, end: end, contentStartsAfterLine: section.line))
            self.section = nil
        }
    }
}
