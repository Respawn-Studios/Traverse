import Foundation

/// Draft-only highlighting and a list of written labels. Arguments and
/// environment substitutions stay as text.
enum EditorWindowsBatchSyntax {
    private static let commands: Set<String> = [
        "call", "cd", "chdir", "choice", "copy", "del", "dir", "echo", "endlocal", "erase", "exit",
        "for", "goto", "if", "md", "mkdir", "move", "pause", "popd", "pushd", "rd", "ren",
        "rename", "rmdir", "set", "setlocal", "shift", "start", "type",
    ]
    private static let empty = EditorDocumentOutline(availability: .limited, entries: [])

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, cancelled: cancelled)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), empty) }
        return withoutActuallyEscaping(cancelled) { check in
            var c = EditorLexicalCursor(units, cancelled: check)
            var labels: [EditorDocumentOutline.Entry] = []
            var continued = false, limited = false
            do {
                while c.index < units.count {
                    let first = try c.horizontalEnd(c.index)
                    while c.index < units.count, !c.at(c.index, 13), !c.at(c.index, 10) { try c.advance() }
                    let end = c.index
                    if first < end, !continued, c.at(first, 58) {
                        if c.at(first + 1, 58) { try c.emit(first, .comment, end: end) }
                        else if let entry = try label(at: first, end: end, lines: lines, cursor: &c) {
                            if labels.count < EditorDocumentOutline.maximumEntries { labels.append(entry) }
                            else { limited = true }
                        }
                    } else {
                        continued = try commandLine(from: first, end: end, startsCommand: !continued, cursor: &c)
                    }
                    if c.at(c.index, 13) { try c.advance() }
                    if c.at(c.index, 10) { try c.advance() }
                }
                let syntax = c.finish()
                guard case .tokens = syntax else { return (syntax, empty) }
                return (syntax, .init(availability: limited ? .limited : .ready, entries: labels))
            } catch let limit as EditorLexicalStop { return (limit.result, empty) }
            catch { return (.plain(.cancelled), empty) }
        }
    }

    private static func label(at start: Int, end: Int, lines: EditorLineIndex?,
                              cursor c: inout EditorLexicalCursor) throws -> EditorDocumentOutline.Entry? {
        let name = start + 1
        var last = end
        while last > name, EditorLexicalCursor.horizontal(c.units[last - 1]) { last -= 1; try c.poll() }
        guard (1...EditorDocumentOutline.maximumTitleUnits).contains(last - name),
              c.units[name..<last].allSatisfy({ isName($0) || $0 == 32 }) else { return nil }
        try c.emit(start, .function, end: last)
        guard let position = lines?.location(at: start) else { return nil }
        return .init(title: String(decoding: c.units[name..<last], as: UTF16.self),
            line: position.line, offset: start, depth: 0, kind: .heading)
    }

    private static func commandLine(from start: Int, end: Int, startsCommand: Bool,
                                    cursor c: inout EditorLexicalCursor) throws -> Bool {
        var next = start, commandPosition = startsCommand
        while next < end {
            try c.poll()
            let unit = c.units[next], first = next
            next += 1
            switch unit {
            case 9, 32: continue
            case 64 where commandPosition:
                try c.emit(first, .punctuation, end: next)
                continue
            case 94:
                if next < end { next += 1 }
                try c.emit(first, .punctuation, end: next)
                if end == first + 1 { return true }
            case 38, 124, 40, 41, 60, 62:
                commandPosition = unit == 38 || unit == 124 || unit == 40
                try c.emit(first, .punctuation, end: next)
                continue
            case 34:
                while next < end, !c.at(next, 34) { next += 1; try c.poll() }
                if next < end { next += 1 }
                try c.emit(first, .string, end: next)
            case 37, 33:
                if let last = try substitution(at: first, end: end, cursor: &c) {
                    next = last
                    try c.emit(first, .property, end: next)
                }
            default:
                if commandPosition, EditorLexicalCursor.asciiIdentifierStart(unit) {
                    while next < end, EditorLexicalCursor.asciiIdentifierContinuation(c.units[next]) { next += 1; try c.poll() }
                    if next - first <= 12 {
                        let word = String(decoding: c.units[first..<next], as: UTF16.self).lowercased()
                        if word == "rem", next == end || EditorLexicalCursor.horizontal(c.units[next]) {
                            try c.emit(first, .comment, end: end)
                            return false
                        }
                        if commands.contains(word), next == end || EditorLexicalCursor.horizontal(c.units[next]) {
                            try c.emit(first, .keyword, end: next)
                        }
                    }
                }
            }
            commandPosition = false
        }
        return false
    }

    private static func substitution(at start: Int, end: Int, cursor c: inout EditorLexicalCursor) throws -> Int? {
        let marker = c.units[start]
        var next = start + 1
        guard next < end else { return nil }
        if marker == 37 {
            if EditorLexicalCursor.digit(c.units[next]) || c.at(next, 42) { return next + 1 }
            if c.at(next, 37) {
                return next + 1 < end && EditorLexicalCursor.asciiIdentifierStart(c.units[next + 1]) ? next + 2 : nil
            }
            if c.at(next, 126) {
                next += 1
                while next < end, next - start <= 12, (65...90).contains(c.units[next]) || (97...122).contains(c.units[next]) {
                    next += 1
                }
                return next < end && EditorLexicalCursor.digit(c.units[next]) ? next + 1 : nil
            }
        }
        while next < end, next - start <= 128, isName(c.units[next]) { next += 1; try c.poll() }
        return next > start + 1 && next < end && c.at(next, marker) ? next + 1 : nil
    }

    private static func isName(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || unit == 46
    }
}
