import Foundation

/// Recognizes English Gherkin structure in the current buffer.
enum EditorGherkinSyntax {
    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled))
            do {
                try scanner.read(lines)
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.limited ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.limited ? [] : scanner.scopes))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private enum Section {
        case feature, rule, background, scenario, outline, examples

        var level: Int {
            switch self {
            case .feature: 0
            case .rule: 1
            case .background, .scenario, .outline: 2
            case .examples: 3
            }
        }
    }

    private static let headers: [(String, Section)] = [
        ("Feature", .feature), ("Rule", .rule), ("Background", .background),
        ("Scenario Outline", .outline), ("Scenario Template", .outline),
        ("Scenario", .scenario), ("Example", .scenario), ("Examples", .examples), ("Scenarios", .examples),
    ]
    private static let steps = ["Given", "When", "Then", "And", "But", "*"]

    private struct Scanner {
        typealias Entry = EditorDocumentOutline.Entry
        typealias Scope = EditorDocumentOutline.Scope

        var cursor: EditorLexicalCursor
        var entries: [Entry] = []
        var scopes: [Scope] = []
        var limited = false
        private var stack: [(Section, Entry)] = []
        private var fence: UInt16?
        private var pendingTags: Int?
        private var sawContent = false
        private var english = true
        private var units: [UInt16] { cursor.units }

        init(cursor: EditorLexicalCursor) { self.cursor = cursor }

        mutating func read(_ lines: EditorLineIndex) throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            for line in 0..<lines.contentLineCount {
                try cursor.poll()
                guard let range = lines.contentRange(at: line) else { continue }
                let end = NSMaxRange(range) - (range.length > 0 && cursor.at(NSMaxRange(range) - 1, 13) ? 1 : 0)
                let start = try cursor.horizontalEnd(range.location)
                guard start < end else { continue }
                if let fence {
                    try cursor.emit(start, .string, end: end)
                    if fenceMark(at: start, end: end) == fence, try cursor.horizontalEnd(start + 3) >= end { self.fence = nil }
                } else if cursor.at(start, 35) {
                    try cursor.emit(start, .comment, end: end)
                    if !sawContent, starts("# language:", at: start, end: end) {
                        let dialect = String(decoding: units[(start + 11)..<end], as: UTF16.self).trimmingCharacters(in: .whitespaces)
                        english = english && dialect == "en"
                    }
                } else if english {
                    sawContent = true
                    try readContent(start: start, end: end, line: line + 1, lineStart: range.location)
                }
            }
            limited = limited || !english || fence != nil
            closeSections(from: 0, at: units.count)
        }

        private mutating func readContent(start: Int, end: Int, line: Int, lineStart: Int) throws {
            if cursor.at(start, 64), try readTags(from: start, to: end) {
                pendingTags = pendingTags ?? lineStart
                return
            }
            let boundary = pendingTags ?? lineStart
            pendingTags = nil
            if let mark = fenceMark(at: start, end: end) {
                fence = mark
                try cursor.emit(start, .string, end: end)
            } else if let (name, section) = EditorGherkinSyntax.headers.first(where: { starts($0.0 + ":", at: start, end: end) }) {
                let colon = start + name.utf16.count
                try cursor.emit(start, .keyword, end: colon)
                try cursor.emit(colon, .punctuation, end: colon + 1)
                let titleStart = try cursor.horizontalEnd(colon + 1)
                try startSection(section, keyword: name, title: min(titleStart, end)..<end, at: start, line: line, boundary: boundary)
            } else if let step = EditorGherkinSyntax.steps.first(where: {
                let after = start + $0.utf16.count
                return after < end && starts($0, at: start, end: end) && EditorLexicalCursor.horizontal(units[after])
            }) {
                let tail = start + step.utf16.count
                try cursor.emit(start, .keyword, end: tail)
                if stack.last?.0 == .outline { try readPlaceholders(from: tail, to: end) }
            } else if cursor.at(start, 124) {
                var index = start
                while index < end {
                    try cursor.poll()
                    if cursor.at(index, 124) { try cursor.emit(index, .punctuation, end: index + 1) }
                    index += cursor.at(index, 92) ? 2 : 1
                }
            }
        }

        private func starts(_ text: String, at start: Int, end: Int) -> Bool {
            let stop = start + text.utf16.count
            return stop <= end && units[start..<stop].elementsEqual(text.utf16)
        }

        private func fenceMark(at start: Int, end: Int) -> UInt16? {
            guard start + 3 <= end else { return nil }
            let mark = units[start]
            return (mark == 34 || mark == 96) && cursor.at(start + 1, mark) && cursor.at(start + 2, mark) ? mark : nil
        }

        private mutating func startSection(_ section: Section, keyword: String, title: Range<Int>, at start: Int,
                                            line: Int, boundary: Int) throws {
            if section == .feature ? !entries.isEmpty : stack.first?.0 != .feature { limited = true; return }
            closeSections(from: section.level, at: boundary)
            if section == .examples, stack.last?.0 != .outline { limited = true; return }
            var textEnd = title.upperBound
            while textEnd > title.lowerBound, EditorLexicalCursor.horizontal(units[textEnd - 1]) {
                textEnd -= 1
                try cursor.poll()
            }
            guard textEnd - title.lowerBound <= EditorDocumentOutline.maximumTitleUnits,
                  entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            let title = textEnd > title.lowerBound ? String(decoding: units[title.lowerBound..<textEnd], as: UTF16.self) : keyword
            let entry = Entry(title: title, line: line, offset: start, depth: stack.count, kind: .heading)
            entries.append(entry)
            stack.append((section, entry))
        }

        private mutating func closeSections(from level: Int, at boundary: Int) {
            while let (section, entry) = stack.last, section.level >= level {
                stack.removeLast()
                scopes.append(.init(entry: entry, end: boundary, contentStartsAfterLine: entry.line))
            }
        }

        private mutating func readTags(from start: Int, to end: Int) throws -> Bool {
            var index = start
            while index < end {
                guard cursor.at(index, 64) else { return false }
                var stop = index + 1
                while stop < end, !EditorLexicalCursor.horizontal(units[stop]) { stop += 1; try cursor.poll() }
                guard stop > index + 1 else { return false }
                try cursor.emit(index, .property, end: stop)
                index = try cursor.horizontalEnd(stop)
            }
            return true
        }

        private mutating func readPlaceholders(from start: Int, to end: Int) throws {
            var opening: Int?
            for index in start..<end {
                try cursor.poll()
                switch units[index] {
                case 60: opening = index
                case 62:
                    if let opening, (2...182).contains(index - opening + 1), index > opening + 1 {
                        try cursor.emit(opening, .property, end: index + 1)
                    }
                    opening = nil
                default: break
                }
            }
        }
    }
}
