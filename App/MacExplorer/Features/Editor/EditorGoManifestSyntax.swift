import Foundation

/// Presentation of the already-open draft. Directives and group boundaries
/// are kept in source order, without querying the Go toolchain or module graph.
enum EditorGoManifestSyntax {
    enum Format {
        case module, workspace

        init?(_ language: TextSyntaxLanguage) {
            switch language {
            case .goModule: self = .module
            case .goWorkspace: self = .workspace
            default: return nil
            }
        }

        var directives: Set<String> {
            switch self {
            case .module: ["module", "go", "toolchain", "godebug", "require", "replace", "exclude", "retract", "tool", "ignore"]
            case .workspace: ["go", "toolchain", "godebug", "use", "replace"]
            }
        }
    }

    static func prepare(_ text: String, format: Format, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), directives: format.directives)
            do {
                for line in 0..<lines.contentLineCount {
                    guard let range = lines.contentRange(at: line) else { continue }
                    try scanner.readLine(range, number: line + 1)
                }
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                let availability: EditorDocumentOutline.Availability = scanner.limited || scanner.group != nil ? .limited : .ready
                return (syntax, .init(availability: availability, entries: scanner.entries, scopes: scanner.scopes))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Word {
        let range: Range<Int>
        let kind: TextSyntaxToken.Kind
    }

    private struct Group {
        let heading: EditorDocumentOutline.Entry?
        var foldable = true
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let directives: Set<String>
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var group: Group?
        var limited = false

        mutating func readLine(_ range: NSRange, number: Int) throws {
            var words: [Word] = []
            var invalid = false
            cursor.index = range.location
            let lineEnd = NSMaxRange(range)
            let end = cursor.at(lineEnd - 1, 13) && lineEnd > range.location ? lineEnd - 1 : lineEnd
            while cursor.index < end {
                let position = cursor.index, unit = cursor.units[position]
                if EditorLexicalCursor.horizontal(unit) || unit == 13 {
                    try cursor.advance()
                    continue
                }
                if cursor.at(position, 47), cursor.at(position + 1, 47) { break }
                if cursor.at(position, 47), cursor.at(position + 1, 42) { invalid = true; break }
                let kind: TextSyntaxToken.Kind
                if unit == 34 || unit == 96 {
                    kind = .string
                    try cursor.advance()
                    while cursor.index < end, !cursor.at(cursor.index, unit) {
                        if unit == 34, cursor.at(cursor.index, 92), cursor.index + 1 < end { try cursor.advance() }
                        try cursor.advance()
                    }
                    if cursor.index < end { try cursor.advance() }
                    else { invalid = true }
                } else if [UInt16(40), 41, 44, 91, 93, 123, 125].contains(unit) {
                    kind = .punctuation
                    try cursor.advance()
                } else {
                    repeat {
                        try cursor.advance()
                    } while cursor.index < end && continuesWord(at: cursor.index)
                    if cursor.index - position == 2, cursor.at(position, 61), cursor.at(position + 1, 62) { kind = .punctuation }
                    else if EditorLexicalCursor.digit(unit)
                        || unit == 118 && position + 1 < cursor.index && EditorLexicalCursor.digit(cursor.units[position + 1]) { kind = .number }
                    else { kind = .property }
                }
                words.append(.init(range: position..<cursor.index, kind: kind))
                if words.count == 64 && cursor.index < end { invalid = true; break }
            }
            if invalid { limited = true; group?.foldable = false }
            let directive = words.first.flatMap { word -> String? in
                guard group == nil, word.kind == .property, word.range.count <= 16 else { return nil }
                let title = String(decoding: cursor.units[word.range], as: UTF16.self)
                return directives.contains(title) ? title : nil
            }
            for (i, word) in words.enumerated() {
                try cursor.emit(word.range.lowerBound, i == 0 && directive != nil ? .keyword : word.kind, end: word.range.upperBound)
            }
            if !invalid, cursor.index < end { try cursor.emit(cursor.index, .comment, end: end) }
            guard !invalid, let first = words.first, let last = words.last else { return }
            let startsClosing = first.kind == .punctuation && cursor.at(first.range.lowerBound, 41)
            if let open = group {
                if startsClosing, words.count == 1 {
                    if let heading = open.heading, open.foldable {
                        scopes.append(.init(entry: heading, end: range.location, contentStartsAfterLine: heading.line))
                    }
                    group = nil
                } else if words.contains(where: isParenthesis) {
                    limited = true
                    group?.foldable = false
                } else if open.heading != nil {
                    _ = addEntry(words, number: number, depth: 1, kind: .property)
                }
            } else if words.count == 2, last.kind == .punctuation, cursor.at(last.range.lowerBound, 40) {
                let heading = directive == nil ? nil : addEntry([first], number: number, depth: 0, kind: .heading)
                group = .init(heading: heading)
                if directive == nil { limited = true }
            } else if words.contains(where: isParenthesis) {
                limited = true
            } else if directive != nil {
                if words.count > 1 { _ = addEntry(words, number: number, depth: 0, kind: .property) }
                else { limited = true }
            }
        }

        private func isParenthesis(_ word: Word) -> Bool {
            word.kind == .punctuation && (cursor.at(word.range.lowerBound, 40) || cursor.at(word.range.lowerBound, 41))
        }

        private func continuesWord(at index: Int) -> Bool {
            let unit = cursor.units[index]
            return ![UInt16(9), 13, 32, 34, 40, 41, 44, 91, 93, 96, 123, 125].contains(unit)
                && !(unit == 47 && (cursor.at(index + 1, 47) || cursor.at(index + 1, 42)))
        }

        private mutating func addEntry(_ words: [Word], number: Int, depth: Int, kind: EditorDocumentOutline.Entry.Kind)
            -> EditorDocumentOutline.Entry? {
            guard entries.count < EditorDocumentOutline.maximumEntries, let first = words.first, let last = words.last else {
                limited = true
                return nil
            }
            let start = first.range.lowerBound
            let end = min(last.range.upperBound, start + EditorDocumentOutline.maximumTitleUnits)
            let spelling = String(decoding: cursor.units[start..<end], as: UTF16.self)
            let title = end == last.range.upperBound ? spelling : spelling + "…"
            let entry = EditorDocumentOutline.Entry(title: title, line: number, offset: start, depth: depth, kind: kind)
            entries.append(entry)
            return entry
        }
    }
}
