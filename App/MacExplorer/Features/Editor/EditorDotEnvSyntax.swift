import Foundation

/// Outline names and direct references from the opened buffer. Values only contribute ranges.
enum EditorDotEnvSyntax {
    private static let maximumReferences = 8_192

    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled))
            do {
                try scanner.read(lines)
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

    static func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let incomplete = EditorDraftReferenceResult.unavailable("Traverse couldn’t check the complete .env draft.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return incomplete }
        return withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(draft.utf16), cancelled: cancelled), collectReferences: true)
            guard (try? scanner.read(.init(draft))) != nil, !scanner.limited, !scanner.navigationLimited,
                  !cancelled() else { return incomplete }
            return scanner.find(at: caret, toward: direction)
        }
    }

    private struct Scanner {
        struct QuotedValue {
            let mark: UInt16
            let entry: EditorDocumentOutline.Entry?
        }

        struct Reference {
            let spelling: Range<Int>
            let name: Range<Int>
            let line: Int
        }

        var cursor: EditorLexicalCursor
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var limited = false
        var navigationLimited = false
        private let collectReferences: Bool
        private var references: [Reference] = []
        private var continuation: QuotedValue?
        private var units: [UInt16] { cursor.units }

        init(cursor: EditorLexicalCursor, collectReferences: Bool = false) {
            self.cursor = cursor
            self.collectReferences = collectReferences
        }

        mutating func read(_ lines: EditorLineIndex) throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            for line in 0..<lines.contentLineCount {
                try cursor.poll()
                guard var range = lines.contentRange(at: line) else { continue }
                if range.length > 0, cursor.at(NSMaxRange(range) - 1, 13) { range.length -= 1 }
                if let value = continuation {
                    if try readQuote(value, from: range.location, emittingFrom: range.location, to: NSMaxRange(range)) != nil {
                        if let entry = value.entry {
                            scopes.append(.init(entry: entry, end: NSMaxRange(range), contentStartsAfterLine: entry.line))
                        }
                        continuation = nil
                    }
                } else {
                    try readLine(range, line: line + 1)
                }
            }
            navigationLimited = navigationLimited || continuation != nil
        }

        func find(at caret: Int, toward direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
            let selected = references.first { $0.spelling.contains(caret) }.map { String(decoding: units[$0.name], as: UTF16.self) }
            let declared = direction == .references ? entries.first { caret >= $0.offset && caret < $0.offset + $0.title.utf16.count }?.title : nil
            guard let name = selected ?? declared else {
                return .unavailable(direction == .target ? "Place the insertion point inside a direct ${NAME} reference."
                    : "Place the insertion point on a variable name or inside a direct ${NAME} reference.")
            }
            if direction == .target {
                let declarations = entries.filter { $0.title == name }
                guard let match = declarations.first else { return .unavailable("This variable has no declaration in the draft.") }
                guard declarations.count == 1 else { return .unavailable("This variable has more than one declaration in the draft.") }
                return .matches(identifier: name, rows: [.init(offset: match.offset, line: match.line, excerpt: name)], hasMore: false)
            }
            let matching = Array(references.lazy.filter { units[$0.name].elementsEqual(name.utf16) }
                .prefix(EditorDraftReferenceResult.maximumMatches + 1))
            guard !matching.isEmpty else { return .unavailable("This variable has no direct references in the draft.") }
            let rows = matching.prefix(EditorDraftReferenceResult.maximumMatches).map {
                EditorDraftReferenceResult.Match(offset: $0.name.lowerBound, line: $0.line, excerpt: "${\(name)}")
            }
            return .matches(identifier: name, rows: rows, hasMore: matching.count > rows.count)
        }

        private mutating func readLine(_ range: NSRange, line: Int) throws {
            let end = NSMaxRange(range)
            let start = try cursor.horizontalEnd(range.location)
            guard start < end else { return }
            if cursor.at(start, 35) { try cursor.emit(start, .comment, end: end); return }
            let firstWord = try identifierEnd(from: start, to: end)
            var name = start
            let hasExport = firstWord < end && EditorLexicalCursor.horizontal(units[firstWord])
                && units[start..<firstWord].elementsEqual("export".utf16)
            if hasExport {
                let after = try cursor.horizontalEnd(firstWord)
                if after < end && !cursor.at(after, 61) { name = after }
            }
            let nameEnd = name == start ? firstWord : try identifierEnd(from: name, to: end)
            let equals = try cursor.horizontalEnd(nameEnd)
            guard nameEnd > name, equals < end, cursor.at(equals, 61) else { return }
            if name > start { try cursor.emit(start, .keyword, end: firstWord) }
            try cursor.emit(name, .property, end: nameEnd)
            try cursor.emit(equals, .punctuation, end: equals + 1)
            let entry = appendName(name..<nameEnd, line: line)
            let value = try cursor.horizontalEnd(equals + 1)
            guard value < end else { return }
            let mark = units[value]
            if mark == 34 || mark == 39 {
                let quote = QuotedValue(mark: mark, entry: entry)
                if let closed = try readQuote(quote, from: value + 1, emittingFrom: value, to: end) {
                    let following = try cursor.horizontalEnd(closed)
                    if mark == 34, following >= end || cursor.at(following, 35) {
                        try readReferences(in: (value + 1)..<(closed - 1), line: line)
                    }
                } else { continuation = quote }
            } else {
                try readLiteral(from: value, to: end, line: line)
            }
        }

        private mutating func identifierEnd(from start: Int, to end: Int) throws -> Int {
            guard start < end, EditorLexicalCursor.asciiIdentifierStart(units[start]) else { return start }
            var next = start + 1
            while next < end, EditorLexicalCursor.asciiIdentifierContinuation(units[next]) {
                next += 1
                try cursor.poll()
            }
            return next
        }

        private mutating func appendName(_ name: Range<Int>, line: Int) -> EditorDocumentOutline.Entry? {
            guard name.count <= EditorDocumentOutline.maximumTitleUnits,
                  entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return nil }
            let entry = EditorDocumentOutline.Entry(title: String(decoding: units[name], as: UTF16.self),
                line: line, offset: name.lowerBound, depth: 0, kind: .property)
            entries.append(entry)
            return entry
        }

        private mutating func readQuote(_ quote: QuotedValue, from start: Int, emittingFrom opening: Int, to end: Int) throws -> Int? {
            var next = start
            while next < end, units[next] != quote.mark {
                let escapes = units[next] == 92 && next + 1 < end && (quote.mark == 34 || units[next + 1] == quote.mark)
                next += escapes ? 2 : 1
                try cursor.poll()
            }
            let closed = next < end
            if closed { next += 1 }
            try cursor.emit(opening, .string, end: next)
            let comment = try cursor.horizontalEnd(next)
            if comment < end, cursor.at(comment, 35) { try cursor.emit(comment, .comment, end: end) }
            return closed ? next : nil
        }

        private mutating func readLiteral(from start: Int, to end: Int, line: Int) throws {
            var stop = start, contentEnd = start
            while stop < end, !cursor.at(stop, 35) {
                if !EditorLexicalCursor.horizontal(units[stop]) { contentEnd = stop + 1 }
                stop += 1
                try cursor.poll()
            }
            try cursor.emit(start, .string, end: contentEnd)
            if stop < end { try cursor.emit(stop, .comment, end: end) }
            try readReferences(in: start..<contentEnd, line: line)
        }

        private mutating func readReferences(in value: Range<Int>, line: Int) throws {
            guard collectReferences, !navigationLimited else { return }
            var index = value.lowerBound
            while index < value.upperBound {
                try cursor.poll()
                // Consume escapes and doubled dollars before checking `${…}`.
                let escapedDollar = (cursor.at(index, 92) || cursor.at(index, 36)) && cursor.at(index + 1, 36)
                if escapedDollar {
                    index += 2
                    if index < value.upperBound, cursor.at(index, 123) { index = try groupEnd(from: index, to: value.upperBound) }
                    continue
                }
                if cursor.at(index, 92) { index += 2; continue }
                if cursor.at(index, 96) { return } // No shell-command parsing.
                let start = index + 2
                guard cursor.at(index, 36), start <= value.upperBound else { index += 1; continue }
                if cursor.at(index + 1, 40) {
                    index = try groupEnd(from: index + 1, to: value.upperBound)
                    continue
                }
                guard cursor.at(index + 1, 123) else { index += 1; continue }
                let stop = try identifierEnd(from: start, to: value.upperBound)
                if stop > start, stop < value.upperBound, cursor.at(stop, 125),
                   stop - start <= EditorDocumentOutline.maximumTitleUnits {
                    guard references.count < EditorDotEnvSyntax.maximumReferences else { navigationLimited = true; return }
                    references.append(.init(spelling: index..<(stop + 1), name: start..<stop, line: line))
                    index = stop + 1
                } else { index = try groupEnd(from: index + 1, to: value.upperBound) }
            }
        }

        private mutating func groupEnd(from start: Int, to limit: Int) throws -> Int {
            let open = units[start], close: UInt16 = open == 123 ? 125 : 41
            var depth = 1, next = start + 1
            while next < limit {
                let unit = units[next]
                try cursor.poll()
                next += 1
                if unit == 92 { next += 1 }
                else if unit == open { depth += 1 }
                else if unit == close {
                    depth -= 1
                    if depth == 0 { return next }
                }
            }
            return limit
        }
    }
}
