import Foundation

/// Source highlighting and navigation for two plain-text documentation formats.
/// Directives, anchors and literals are lexical ranges in the current buffer.
enum EditorProseMarkupSyntax {
    static func prepare(_ text: String, language: TextSyntaxLanguage, lines: EditorLineIndex,
        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scan = Scanner(text: text, lines: lines, cancelled: cancelled)
            do {
                try scan.read(asciiDoc: language == .asciidoc)
                let syntax = scan.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                let scopes = EditorOutlineScopes.sectionScopes(scan.entries, end: scan.limited ? nil : lines.length,
                    headerEnds: scan.headerEnds)
                return (syntax, .init(availability: scan.limited ? .limited : .ready, entries: scan.entries, scopes: scopes))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Scanner {
        struct Line {
            let start: Int
            let content: Range<Int>
            var indented: Bool { content.lowerBound > start && !content.isEmpty }
        }

        struct Adornment: Hashable {
            let unit: UInt16
            let overlined: Bool
        }

        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var units: [UInt16] { cursor.units }
        var entries: [EditorDocumentOutline.Entry] = []
        var headerEnds: [Int: Int] = [:]
        var limited = false

        init(text: String, lines: EditorLineIndex, cancelled: @escaping @Sendable () -> Bool) {
            cursor = .init(Array(text.utf16), cancelled: cancelled)
            self.lines = lines
        }

        mutating func line(_ index: Int) throws -> Line? {
            guard let line = lines.contentRange(at: index) else { return nil }
            let start = line.location
            var first = start, end = NSMaxRange(line)
            while end > start, EditorLexicalCursor.white(units[end - 1]) { end -= 1; try cursor.poll() }
            while first < end, EditorLexicalCursor.horizontal(units[first]) { first += 1; try cursor.poll() }
            return .init(start: start, content: first..<end)
        }

        mutating func read(asciiDoc: Bool) throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            if asciiDoc { try readAsciiDoc() }
            else { try readReStructuredText() }
        }

        private mutating func emit(_ range: Range<Int>, _ kind: TextSyntaxToken.Kind) throws {
            try cursor.emit(range.lowerBound, kind, end: range.upperBound)
        }

        private mutating func heading(_ title: Range<Int>, on line: Int, through last: Int, at offset: Int, depth: Int) throws {
            try emit(title, .keyword)
            guard entries.count < EditorDocumentOutline.maximumEntries,
                  title.count <= EditorDocumentOutline.maximumTitleUnits else { limited = true; return }
            var entry = EditorDocumentOutline.Entry(title: String(decoding: units[title], as: UTF16.self),
                line: line + 1, offset: offset, depth: depth, kind: .heading)
            entry.valueRange = title
            entries.append(entry)
            headerEnds[line + 1] = last + 1
        }

        private func asciiDocFence(_ range: Range<Int>) -> [UInt16]? {
            guard (2...80).contains(range.count), let first = units[range].first else { return nil }
            let body = units[range]
            if body.count == 2 { return body.allSatisfy { $0 == 45 } ? Array(body) : nil }
            guard body.count >= 4 else { return nil }
            if [124, 33, 44, 58].contains(first), body.dropFirst().allSatisfy({ $0 == 61 }) { return Array(body) }
            return [45, 46, 43, 95, 42, 61, 47].contains(first) && body.allSatisfy({ $0 == first }) ? Array(body) : nil
        }

        private mutating func readAsciiDoc() throws {
            var block: [UInt16]?
            for row in 0..<lines.contentLineCount {
                try cursor.poll()
                guard let line = try line(row), !line.content.isEmpty else { continue }
                let range = line.content
                let fence = line.indented ? nil : asciiDocFence(range)
                if let current = block {
                    let closes = current == fence
                    try emit(range, current.first == 47 ? .comment : closes ? .punctuation : .string)
                    if closes { block = nil }
                } else if let fence {
                    block = fence
                    try emit(range, fence.first == 47 ? .comment : .punctuation)
                } else if !line.indented {
                    try asciiDocLine(line, row: row)
                } else {
                    try inlineLiterals(range, delimiterLength: 1)
                }
            }
            limited = limited || block != nil
        }

        private mutating func asciiDocLine(_ line: Line, row: Int) throws {
            let range = line.content
            let count = units[range.prefix(7)].prefix { $0 == 61 }.count
            if (1...6).contains(count), range.count > count, units[range.lowerBound + count] == 32 {
                var start = range.lowerBound + count + 1
                while start < range.upperBound, EditorLexicalCursor.horizontal(units[start]) { start += 1; try cursor.poll() }
                if start < range.upperBound {
                    try emit(range.lowerBound..<start, .punctuation)
                    try heading(start..<range.upperBound, on: row, through: row, at: line.start, depth: count - 1)
                    return
                }
            }
            let sample = String(decoding: units[range.prefix(256)], as: UTF16.self)
            if sample.hasPrefix("//") {
                try emit(range, .comment)
            } else if range.count <= 256, sample.hasPrefix("["), sample.hasSuffix("]") {
                try emit(range, .property)
            } else if let directive = ["include::", "image::", "audio::", "video::", "toc::"].first(where: sample.hasPrefix) {
                try emit(range.lowerBound..<(range.lowerBound + directive.utf16.count), .type)
            } else if try !field(range, delimiterLength: 1) {
                try inlineLiterals(range, delimiterLength: 1)
            }
        }

        private func adornment(_ line: Line) -> UInt16? {
            let range = line.content
            guard !line.indented, (1...512).contains(range.count), let first = units[range].first,
                  (33...126).contains(first), !EditorLexicalCursor.asciiIdentifierStart(first) || first == 95,
                  !EditorLexicalCursor.digit(first), units[range].allSatisfy({ $0 == first })
            else { return nil }
            return first
        }

        private func canTitle(_ line: Line, markedBy mark: Line) -> Bool {
            !line.indented && !line.content.isEmpty && line.content.count <= mark.content.count
                && adornment(line) == nil && !units[line.content].starts(with: [46, 46, 32])
                && units[line.content].first != 58
        }

        private mutating func readReStructuredText() throws {
            var styles = [Adornment: Int]()
            var body: TextSyntaxToken.Kind?
            var row = 0, followsBlank = true
            while row < lines.contentLineCount {
                try cursor.poll()
                guard let current = try line(row) else { break }
                let range = current.content
                if range.isEmpty {
                    followsBlank = true
                    row += 1
                    continue
                }
                if let kind = body, current.indented {
                    try emit(range, kind)
                    row += 1
                    continue
                }
                body = nil
                if followsBlank, let next = try line(row + 1) {
                    if let mark = adornment(current), let bottom = try line(row + 2),
                       adornment(bottom) == mark, bottom.content.count == current.content.count, canTitle(next, markedBy: bottom) {
                        let style = Adornment(unit: mark, overlined: true)
                        let depth = styles[style] ?? styles.count
                        styles[style] = depth
                        try emit(range, .punctuation)
                        try heading(next.content, on: row + 1, through: row + 2, at: next.start, depth: depth)
                        try emit(bottom.content, .punctuation)
                        row += 3
                        followsBlank = false
                        continue
                    }
                    if let mark = adornment(next), canTitle(current, markedBy: next) {
                        let style = Adornment(unit: mark, overlined: false)
                        let depth = styles[style] ?? styles.count
                        styles[style] = depth
                        try heading(range, on: row, through: row + 1, at: current.start, depth: depth)
                        try emit(next.content, .punctuation)
                        row += 2
                        followsBlank = false
                        continue
                    }
                }
                let sample = units[range.prefix(256)]
                if !current.indented, sample.elementsEqual([46, 46]) || sample.starts(with: [46, 46, 32]) {
                    let prefix = String(decoding: sample, as: UTF16.self)
                    if let marker = prefix.range(of: "::"), marker.lowerBound > prefix.index(prefix.startIndex, offsetBy: 3) {
                        try emit(range.lowerBound..<(range.lowerBound + prefix[..<marker.upperBound].utf16.count), .type)
                        let directive = prefix[..<marker.lowerBound].dropFirst(3)
                        if ["code", "code-block", "sourcecode", "literalinclude", "parsed-literal", "raw"].contains(directive) { body = .string }
                    } else if prefix.hasPrefix(".. _"), prefix.contains(":") {
                        try emit(range, .property)
                    } else {
                        try emit(range, .comment)
                        body = .comment
                    }
                } else {
                    if try !field(range, delimiterLength: 2) { try inlineLiterals(range, delimiterLength: 2) }
                    if !current.indented, units[range].suffix(2).elementsEqual([58, 58]) { body = .string }
                }
                followsBlank = false
                row += 1
            }
        }

        private mutating func field(_ range: Range<Int>, delimiterLength: Int) throws -> Bool {
            guard units[range].first == 58 else { return false }
            let name = units[range.prefix(82)].dropFirst()
            guard let colon = name.firstIndex(of: 58), colon > range.lowerBound + 1,
                  name[..<colon].allSatisfy({ EditorLexicalCursor.name($0) || EditorLexicalCursor.digit($0) })
            else { return false }
            try emit(range.lowerBound..<(colon + 1), .property)
            try inlineLiterals((colon + 1)..<range.upperBound, delimiterLength: delimiterLength)
            return true
        }

        private mutating func inlineLiterals(_ range: Range<Int>, delimiterLength: Int) throws {
            var open: Int?
            var index = range.lowerBound
            while index < range.upperBound {
                try cursor.poll()
                if units[index] == 92 { index += 2; continue }
                let next = index + delimiterLength
                if units[index] == 96, next <= range.upperBound, delimiterLength == 1 || units[index + 1] == 96 {
                    if let start = open {
                        if index > start + delimiterLength { try emit(start..<next, .string) }
                        open = nil
                    } else {
                        open = index
                    }
                    index = next
                } else {
                    index += 1
                }
            }
        }
    }
}
