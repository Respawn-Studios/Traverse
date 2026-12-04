import Foundation

/// Lightweight Markdown source colors, not a renderer or a complete CommonMark
/// parser. One forward pass handles headings, fences, code and link punctuation.
enum EditorMarkdownSyntax {
    private struct Fence {
        let marker: UInt16
        let start: Int
        let end: Int
        let lineEnd: Int
        let length: Int

        init?(_ units: [UInt16], start: Int, end: Int, poll: () throws -> Void) rethrows {
            guard start < end, units[start] == 96 || units[start] == 126 else { return nil }
            let marker = units[start]
            var next = start
            while next < end, units[next] == marker { next += 1; try poll() }
            guard next - start >= 3 else { return nil }
            self.marker = marker
            self.start = start
            self.end = next
            self.lineEnd = end
            self.length = next - start
        }

        func closes(_ open: Self, in units: [UInt16], before end: Int) -> Bool {
            marker == open.marker && length >= open.length && units[self.end..<end].allSatisfy(EditorLexicalCursor.horizontal)
        }

        func canOpen(in units: [UInt16], before end: Int) -> Bool {
            marker != 96 || !units[self.end..<end].contains(96)
        }
    }

    private static func contentStart(line: Int, end: Int, unit: (Int) -> UInt16) -> Int {
        var content = line
        while content < end, content - line < 3, unit(content) == 32 { content += 1 }
        return content
    }

    /// Continue a conventional list item at the end of its line. A line we
    /// cannot confirm as ordinary Markdown falls through to native Return.
    static func listReturn(in input: NSString, line: Int, caret: Int) -> EditorIndentationReplacement? {
        guard caret > line, caret <= EditorIndentation.lexicalInputLimit,
              caret == input.length || input.character(at: caret) == 10 else { return nil }
        let start = contentStart(line: line, end: caret, unit: input.character(at:))
        guard start + 1 < caret else { return nil }
        switch input.character(at: start) {
        case 42, 43, 45, 48...57: break
        default: return nil
        }
        let units = Array(input.substring(to: caret).utf16)
        guard let marker = listMarker(units, start: start, caret: caret) else { return nil }

        var previousLine = 0, open: Fence?
        while previousLine < line {
            var end = previousLine
            while end < line && units[end] != 10 { end += 1 }
            let content = contentStart(line: previousLine, end: end) { units[$0] }
            if let candidate = Fence(units, start: content, end: end, poll: {}) {
                if let active = open {
                    if candidate.closes(active, in: units, before: end) { open = nil }
                } else if candidate.canOpen(in: units, before: end) {
                    open = candidate
                }
            }
            previousLine = end + 1
        }
        guard open == nil else { return nil }

        var body = marker.end
        while body < caret, EditorLexicalCursor.horizontal(units[body]) { body += 1 }
        var next = marker.next
        if body + 3 < caret, units[body] == 91, [32, 88, 120].contains(units[body + 1]), units[body + 2] == 93,
           EditorLexicalCursor.horizontal(units[body + 3]) {
            next += " [ ]"
            body += 4
            while body < caret, EditorLexicalCursor.horizontal(units[body]) { body += 1 }
        }
        if body == caret {
            return .init(range: .init(location: start, length: caret - start), text: "",
                         selection: .init(location: start, length: 0))
        }
        let value = "\n" + String(repeating: " ", count: start - line) + next + " "
        return .init(range: .init(location: caret, length: 0), text: value,
                     selection: .init(location: caret + value.utf16.count, length: 0))
    }

    private static func listMarker(_ units: [UInt16], start: Int, caret: Int) -> (end: Int, next: String)? {
        let mark = units[start]
        if [42, 43, 45].contains(mark), start + 1 < caret, EditorLexicalCursor.horizontal(units[start + 1]) {
            if mark != 43 {
                let tail = units[start..<caret]
                if tail.allSatisfy({ $0 == mark || EditorLexicalCursor.horizontal($0) }),
                   tail.filter({ $0 == mark }).count >= 3 { return nil }
            }
            return (start + 1, String(decoding: [mark], as: UTF16.self))
        }
        var end = start, number = 0
        while end < caret, end - start < 9, (48...57).contains(units[end]) {
            number = number * 10 + Int(units[end] - 48)
            end += 1
        }
        guard end > start, end + 1 < caret, units[end] == 46 || units[end] == 41,
              EditorLexicalCursor.horizontal(units[end + 1]) else { return nil }
        let digits = String(number + 1)
        guard digits.count <= 9 else { return nil }
        let padding = max(0, end - start - digits.count)
        return (end + 1, String(repeating: "0", count: padding) + digits + String(decoding: [units[end]], as: UTF16.self))
    }

    static func prepare(_ text: String, cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, [Range<Int>]) {
        var blocks: [Range<Int>] = []
        let syntax = color(Array(text.utf16), cancelled: cancelled, closedBlock: { block, _ in
            if blocks.count < EditorDocumentOutline.maximumEntries { blocks.append(block) }
        })
        guard case .tokens = syntax else { return (syntax, []) }
        return (syntax, blocks)
    }

    /// Inspect only the caller's bounded opening sample. Keep line breaks so
    /// language declarations can still be recognized outside code examples.
    static func contentTypeSample(_ text: String, cancelled: @Sendable () -> Bool)
        -> (exterior: String, hasLabelledFence: Bool)? {
        let units = Array(text.utf16)
        var exterior = units
        var hasLabelledFence = false
        func hide(_ block: Range<Int>) {
            for index in block where exterior[index] != 10 && exterior[index] != 13 { exterior[index] = 32 }
        }
        let syntax = color(units, cancelled: cancelled, closedBlock: { block, information in
            // Indented examples can also be part of a configuration value.
            if block.lowerBound == 0 || [10, 13].contains(units[block.lowerBound - 1]) {
                let label = units[information].drop(while: EditorLexicalCursor.horizontal)
                    .prefix { !EditorLexicalCursor.horizontal($0) }
                if (1...32).contains(label.count), let first = label.first,
                   (65...90).contains(first) || (97...122).contains(first),
                   label.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                       || [35, 43, 45, 46, 95].contains($0) }) {
                    hasLabelledFence = true
                }
            }
            hide(block)
        }, openBlock: hide)
        guard case .tokens = syntax, !cancelled() else { return nil }
        return (String(decoding: exterior, as: UTF16.self), hasLabelledFence)
    }

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool,
                      closedBlock: (Range<Int>, Range<Int>) -> Void = { _, _ in },
                      openBlock: (Range<Int>) -> Void = { _ in }) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var c = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&c, closedBlock: closedBlock, openBlock: openBlock) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }
    private static func scan(_ c: inout EditorLexicalCursor, closedBlock: (Range<Int>, Range<Int>) -> Void,
                             openBlock: (Range<Int>) -> Void) throws -> TextSyntaxResult {
        if c.cancelled() { throw EditorLexicalStop.cancelled }
        var fence: Fence?
        while c.index < c.units.count {
            let line = c.index
            var end = line
            while end < c.units.count && c.units[end] != 10 && c.units[end] != 13 { end += 1; try c.poll() }
            let units = c.units
            let content = contentStart(line: line, end: end) { units[$0] }
            let candidate = try Fence(units, start: content, end: end, poll: { try c.poll() })
            if let active = fence {
                let closing = candidate?.closes(active, in: units, before: end) == true
                try c.advance(end - line); try c.emit(line, closing ? .punctuation : .string)
                if closing {
                    closedBlock(active.start..<line, active.end..<active.lineEnd)
                    fence = nil
                }
            } else if let candidate, candidate.canOpen(in: units, before: end) {
                fence = candidate
                try c.advance(end - line); try c.emit(content, .punctuation)
            } else {
                var hashes = content
                while hashes < end && c.units[hashes] == 35 && hashes - content < 7 { hashes += 1 }
                if (1...6).contains(hashes - content) && (hashes == end || EditorLexicalCursor.horizontal(c.units[hashes])) {
                    try c.advance(end - line); try c.emit(content, .keyword)
                } else {
                    try inline(until: end, cursor: &c)
                }
            }
            if c.index < c.units.count {
                let carriageReturn = c.units[c.index] == 13
                try c.advance()
                if carriageReturn, c.index < c.units.count, c.units[c.index] == 10 { try c.advance() }
            }
        }
        if let fence { openBlock(fence.start..<c.units.count) }
        return c.finish()
    }
    private static func inline(until end: Int, cursor c: inout EditorLexicalCursor) throws {
        while c.index < end {
            let start = c.index, u = c.units[start]
            if u == 92 { try c.advance(min(2, end - start)) }
            else if u == 96 {
                while c.index < end && c.units[c.index] == 96 { try c.advance() }
                let width = c.index - start
                while c.index < end {
                    if c.units[c.index] != 96 { try c.advance(); continue }
                    let closing = c.index
                    while c.index < end && c.units[c.index] == 96 { try c.advance() }
                    if c.index - closing == width { break }
                }
                try c.emit(start, .string)
            } else if u == 40 && start > 0 && c.units[start - 1] == 93 {
                try c.advance(); try c.emit(start, .punctuation)
                let destination = c.index
                while c.index < end && c.units[c.index] != 41 {
                    try c.advance(c.units[c.index] == 92 ? min(2, end - c.index) : 1)
                }
                try c.emit(destination, .string)
                if c.index < end { let closing = c.index; try c.advance(); try c.emit(closing, .punctuation) }
            } else {
                try c.advance()
                if [35, 42, 95, 91, 93, 33, 62].contains(u) { try c.emit(start, .punctuation) }
            }
        }
    }
}
