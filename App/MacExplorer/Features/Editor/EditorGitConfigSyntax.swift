import Foundation

/// Git configuration highlighting and navigation from the open editor buffer.
enum EditorGitConfigSyntax {
    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                let scopes = EditorOutlineScopes.sectionScopes(scanner.entries, end: scanner.cursor.units.count)
                return (syntax, .init(availability: scanner.isLimited ? .limited : .ready,
                                      entries: scanner.entries, scopes: scopes, diagnostic: scanner.diagnostic))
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
        var diagnostic: EditorDiagnostic?
        var isLimited = false
        private var insideSection = false
        private var pendingQuote: Bool?

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            for index in 0..<lines.contentLineCount {
                try cursor.poll()
                guard let range = lines.contentRange(at: index) else { continue }
                let lineEnd = NSMaxRange(range)
                let end = lineEnd > range.location && cursor.at(lineEnd - 1, 13) ? lineEnd - 1 : lineEnd
                if let quote = pendingQuote {
                    pendingQuote = try readValue(from: range.location, to: end, quoted: quote)
                    continue
                }
                var start = try cursor.horizontalEnd(range.location)
                if cursor.at(start, 91), start < end {
                    guard let close = try sectionEnd(from: start, to: end) else {
                        report("Use a section name or a section with a quoted subsection.", at: start)
                        continue
                    }
                    insideSection = true
                    try cursor.emit(start, .keyword, end: close + 1)
                    addEntry(from: start + 1, to: close, at: start, line: index + 1, kind: .heading)
                    start = try cursor.horizontalEnd(close + 1)
                }
                guard start < end else { continue }
                if isComment(start) { try cursor.emit(start, .comment, end: end); continue }
                try readSetting(from: start, to: end, line: index + 1)
            }
            if pendingQuote == true, let last = lines.contentRange(at: lines.contentLineCount - 1) {
                report("Close the double-quoted value.", at: max(last.location, NSMaxRange(last) - 1))
            }
        }

        private mutating func sectionEnd(from start: Int, to end: Int) throws -> Int? {
            var offset = start + 1
            while offset < end, isName(cursor.units[offset]) || cursor.at(offset, 46) {
                offset += 1
                try cursor.poll()
            }
            guard offset > start + 1, offset < end else { return nil }
            if cursor.at(offset, 93) { return offset }
            guard EditorLexicalCursor.horizontal(cursor.units[offset]) else { return nil }
            offset = try cursor.horizontalEnd(offset)
            guard offset < end, cursor.at(offset, 34) else { return nil }
            offset += 1
            while offset < end {
                if cursor.at(offset, 34) { return offset + 1 < end && cursor.at(offset + 1, 93) ? offset + 1 : nil }
                if cursor.at(offset, 92) { offset += 1 }
                guard offset < end, !cursor.at(offset, 0) else { return nil }
                offset += 1
                try cursor.poll()
            }
            return nil
        }

        private mutating func readSetting(from start: Int, to end: Int, line: Int) throws {
            guard insideSection else { report("Put this setting inside a section.", at: start); return }
            guard isLetter(cursor.units[start]) else { report("Start a setting name with a letter.", at: start); return }
            var keyEnd = start + 1
            while keyEnd < end, isName(cursor.units[keyEnd]) { keyEnd += 1; try cursor.poll() }
            let separator = try cursor.horizontalEnd(keyEnd)
            guard separator == end || cursor.at(separator, 61) else {
                report("Use an equals sign after the setting name, or leave the name alone for true.", at: separator)
                return
            }
            try cursor.emit(start, .property, end: keyEnd)
            addEntry(from: start, to: keyEnd, at: start, line: line, kind: .property)
            if separator < end {
                try cursor.emit(separator, .punctuation, end: separator + 1)
                let value = try cursor.horizontalEnd(separator + 1)
                pendingQuote = try readValue(from: value, to: end, quoted: false)
            }
        }

        /// A non-nil result carries quote state across a backslash-newline.
        private mutating func readValue(from start: Int, to end: Int, quoted: Bool) throws -> Bool? {
            var quote = quoted, offset = start, contentEnd = start
            while offset < end {
                if !quote && isComment(offset) { break }
                let unit = cursor.units[offset]
                if unit == 92 {
                    if offset + 1 == end {
                        try cursor.emit(start, .string, end: end)
                        return quote
                    }
                    guard [UInt16(34), 92, 98, 110, 116].contains(cursor.units[offset + 1]) else {
                        report("Git values support \\n, \\t, \\b, \\\\ and \\\" escapes.", at: offset)
                        return nil
                    }
                    offset += 2
                    contentEnd = offset
                } else {
                    if unit == 34 { quote.toggle() }
                    offset += 1
                    if quote || !EditorLexicalCursor.horizontal(unit) { contentEnd = offset }
                }
                try cursor.poll()
            }
            if quote { report("Close the double-quoted value.", at: max(start, contentEnd - 1)) }
            if contentEnd > start {
                let literal = !quoted && contentEnd - start <= 5 && ["true", "false", "on", "off", "yes", "no"].contains(
                    String(decoding: cursor.units[start..<contentEnd], as: UTF16.self).lowercased())
                try cursor.emit(start, literal ? .literal : .string, end: contentEnd)
            }
            if offset < end { try cursor.emit(offset, .comment, end: end) }
            return nil
        }

        private func isComment(_ index: Int) -> Bool { cursor.at(index, 35) || cursor.at(index, 59) }
        private func isLetter(_ unit: UInt16) -> Bool { EditorLexicalCursor.asciiIdentifierStart(unit) && unit != 95 }
        private func isName(_ unit: UInt16) -> Bool { isLetter(unit) || EditorLexicalCursor.digit(unit) || unit == 45 }

        private mutating func addEntry(from start: Int, to end: Int, at offset: Int, line: Int,
                                       kind: EditorDocumentOutline.Entry.Kind) {
            guard entries.count < EditorDocumentOutline.maximumEntries else { isLimited = true; return }
            let maximum = EditorDocumentOutline.maximumTitleUnits
            var stop = end - start > maximum ? start + maximum - 1 : end
            if stop > start, (0xd800...0xdbff).contains(cursor.units[stop - 1]) { stop -= 1 }
            let title = String(decoding: cursor.units[start..<stop], as: UTF16.self) + (stop < end ? "…" : "")
            entries.append(.init(title: title, line: line, offset: offset, depth: kind == .heading ? 0 : 1, kind: kind))
        }

        private mutating func report(_ message: String, at offset: Int) {
            guard diagnostic == nil, let location = lines.location(at: offset) else { return }
            diagnostic = .init(offset: offset, line: location.line, column: location.column, message: message)
        }
    }
}
