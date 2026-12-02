import Foundation

enum EditorINISyntax {
    enum Style { case ini, editorConfig, systemd, desktopEntry }

    static func color(_ units: [UInt16], style: Style, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            var continuedDirective = false
            do {
                while cursor.index < units.count {
                    let content = style == .systemd && cursor.index == 0 && cursor.at(0, 0xfeff) ? 1 : cursor.index
                    let start = try cursor.horizontalEnd(content)
                    cursor.index = start
                    while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                        try cursor.advance()
                    }
                    let end = cursor.index
                    let isUnitData = style == .systemd && !cursor.at(start, 35) && !cursor.at(start, 59)
                    if isUnitData && continuedDirective {
                        try cursor.emit(start, .string, end: end)
                    } else {
                        try colorLine(from: start, through: end, style: style, cursor: &cursor)
                    }
                    if isUnitData {
                        continuedDirective = continuesSystemdLine(from: start, to: end) { cursor.units[$0] }
                    }
                    if end < units.count { try cursor.advance(cursor.at(end, 13) && cursor.at(end + 1, 10) ? 2 : 1) }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop {
                return stop.result
            } catch {
                return .plain(.cancelled)
            }
        }
    }

    static func continuesSystemdLine(from start: Int, to end: Int, unitAt: (Int) -> UInt16) -> Bool {
        var cursor = end
        while cursor > start, unitAt(cursor - 1) == 92 { cursor -= 1 }
        return !(end - cursor).isMultiple(of: 2)
    }

    private static func colorLine(from start: Int, through end: Int, style: Style,
                                  cursor: inout EditorLexicalCursor) throws {
        guard start < end else { return }
        if cursor.at(start, 35) || (style != .desktopEntry && cursor.at(start, 59)) {
            try cursor.emit(start, .comment, end: end)
            return
        }
        var tail = end
        while tail > start, EditorLexicalCursor.horizontal(cursor.units[tail - 1]) {
            tail -= 1
            try cursor.poll()
        }
        if tail - start >= (style == .editorConfig ? 2 : 3), cursor.at(start, 91), cursor.at(tail - 1, 93) {
            if style == .desktopEntry, !cursor.units[(start + 1)..<(tail - 1)].allSatisfy({
                (32...126).contains($0) && $0 != 91 && $0 != 93
            }) { return }
            try cursor.emit(start, .keyword, end: tail)
            return
        }
        var delimiter = start
        while delimiter < tail, !cursor.at(delimiter, 61), style != .ini || !cursor.at(delimiter, 58) {
            delimiter += 1
            try cursor.poll()
        }
        guard delimiter > start, delimiter < tail else { return }
        var keyEnd = delimiter
        while keyEnd > start, EditorLexicalCursor.horizontal(cursor.units[keyEnd - 1]) {
            keyEnd -= 1
            try cursor.poll()
        }
        guard keyEnd > start else { return }
        if style == .desktopEntry, !desktopEntryKey(cursor.units[start..<keyEnd]) { return }
        try cursor.emit(start, .property, end: keyEnd)
        try cursor.emit(delimiter, .punctuation, end: delimiter + 1)
        let value = try cursor.horizontalEnd(delimiter + 1)
        guard value < tail else { return }
        if style == .desktopEntry {
            let word = tail - value <= 5 ? String(decoding: cursor.units[value..<tail], as: UTF16.self) : ""
            try cursor.emit(value, word == "true" || word == "false" ? .literal : .string, end: tail)
            return
        }
        if style == .editorConfig {
            if try cursor.decimal(value, tail) { try cursor.emit(value, .number, end: tail) }
            else {
                let word = tail - value <= 12 ? String(decoding: cursor.units[value..<tail], as: UTF16.self).lowercased() : ""
                let literal = ["true", "false", "unset", "space", "tab", "lf", "cr", "crlf"].contains(word)
                try cursor.emit(value, literal ? .literal : .string, end: tail)
            }
            return
        }
        let quote = cursor.units[value]
        if tail - value >= 2, (quote == 34 || quote == 39), cursor.at(tail - 1, quote) {
            try cursor.emit(value, .string, end: tail)
        } else if try cursor.decimal(value, tail) {
            try cursor.emit(value, .number, end: tail)
        } else if tail - value <= 5 {
            let word = String(decoding: cursor.units[value..<tail], as: UTF16.self).lowercased()
            if ["true", "false", "yes", "no", "on", "off"].contains(word) {
                try cursor.emit(value, .literal, end: tail)
            }
        }
    }

    private static func desktopEntryKey(_ units: ArraySlice<UInt16>) -> Bool {
        func keyCharacter(_ unit: UInt16) -> Bool {
            (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit) || unit == 45
        }
        guard let locale = units.firstIndex(of: 91) else { return units.allSatisfy(keyCharacter) }
        guard locale > units.startIndex, locale + 2 < units.endIndex, units.last == 93,
              units[..<locale].allSatisfy(keyCharacter) else { return false }
        return units[(locale + 1)..<(units.endIndex - 1)].allSatisfy {
            keyCharacter($0) || $0 == 95 || $0 == 46 || $0 == 64
        }
    }

    static func desktopEntryDiagnostic(in source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                                       cancelled: @Sendable () -> Bool) -> EditorDiagnostic? {
        var groups = Set<String>(), keys = Set<String>()
        var index = 0
        for line in 0..<lines.contentLineCount {
            guard !cancelled(), let range = lines.contentRange(at: line) else { return nil }
            let end = NSMaxRange(range)
            var start = range.location
            while start < end && EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
            guard start < end else { continue }
            while index < tokens.count && tokens[index].range.location < start { index += 1 }
            let first = index < tokens.count && tokens[index].range.location == start ? tokens[index] : nil
            if first?.kind == .comment { continue }
            let name = first.map { source.substring(with: $0.range) }
            let message: String
            if groups.isEmpty, first?.kind != .keyword || name != "[Desktop Entry]" {
                message = "Start the file with a [Desktop Entry] group."
            } else if let name, first?.kind == .keyword {
                if groups.insert(name).inserted {
                    keys.removeAll(keepingCapacity: true)
                    continue
                }
                message = "This group already appears in the file."
            } else if let name, first?.kind == .property {
                if keys.insert(name).inserted { continue }
                message = "This key already appears in this group."
            } else {
                message = "Use a bracketed group or a valid key followed by an equals sign."
            }
            return .init(offset: start, line: line + 1, column: start - range.location + 1, message: message)
        }
        return nil
    }

    /// Assist editing the current file. Unknown properties are valid input,
    /// and later assignments may intentionally override earlier ones.
    static func editorConfigDiagnostic(in source: NSString, lines: EditorLineIndex,
                                       cancelled: @Sendable () -> Bool) -> EditorDiagnostic? {
        var afterHeader = false
        for index in 0..<lines.contentLineCount {
            guard !cancelled(), let range = lines.contentRange(at: index) else { return nil }
            let line = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.first == "#" || line.first == ";" { continue }
            if line.first == "[", line.last == "]" {
                afterHeader = true
                continue
            }
            let message: String
            if let equal = line.firstIndex(of: "=") {
                let key = line[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces).lowercased()
                if key.isEmpty { message = "Enter a key before the equals sign." }
                else if key == "root" && afterHeader { message = "Move the root setting above the first section." }
                else if ["root", "trim_trailing_whitespace", "insert_final_newline"].contains(key),
                        !["true", "false", "unset"].contains(value) {
                    message = "Use true, false or unset for this setting."
                } else { continue }
            } else { message = "Use a bracketed section or put an equals sign between the key and its value." }
            let first = source.range(of: line, options: [], range: range).location
            let offset = first == NSNotFound ? range.location : first
            return .init(offset: offset, line: index + 1, column: offset - range.location + 1, message: message)
        }
        return nil
    }
}
