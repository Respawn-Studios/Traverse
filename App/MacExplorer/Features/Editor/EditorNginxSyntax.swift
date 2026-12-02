import Foundation

/// Bounded highlighting and block navigation for the current configuration.
enum EditorNginxSyntax {
    static func prepare(_ text: String, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: lines)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.limited ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.scopes.sorted { $0.entry.offset < $1.entry.offset }))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    static func findUpstream(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let limited = EditorDraftReferenceResult.unavailable("The nginx draft could not be checked for upstream navigation.")
        let noReference = EditorDraftReferenceResult.unavailable("Place the caret in a literal proxy_pass upstream name.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return limited }
        let source = draft as NSString
        guard (0..<source.length).contains(caret) else { return noReference }
        let (syntax, outline) = prepare(draft, lines: .init(draft), cancelled: cancelled)
        guard case .tokens(let styled) = syntax, outline.availability == .ready, !cancelled() else { return limited }
        let tokens = styled.filter { $0.kind != .comment }
        func punctuation(_ token: TextSyntaxToken, is character: UInt16) -> Bool {
            token.kind == .punctuation && source.character(at: token.range.location) == character
        }
        let opens = tokens.lazy.filter { punctuation($0, is: 123) }.count
        let closes = tokens.lazy.filter { punctuation($0, is: 125) }.count
        guard opens == closes, opens == outline.scopes.count, !cancelled() else { return limited }
        guard let argument = tokens.firstIndex(where: { NSLocationInRange(caret, $0.range) }),
              argument > 0, argument + 1 < tokens.count, tokens[argument - 1].kind == .keyword,
              source.substring(with: tokens[argument - 1].range) == "proxy_pass", tokens[argument].kind == .string,
              punctuation(tokens[argument + 1], is: 59) else { return noReference }

        let parents = outline.scopes.filter { scope in
            scope.openingOffset.map { $0 < caret && caret < scope.end } == true
        }
        guard let outermost = parents.first, let inner = parents.last else { return noReference }
        let namedContext = outermost.entry.title == "http" || outermost.entry.title == "stream"
        let stream = outermost.entry.title == "stream"
        if namedContext {
            guard let index = tokens.firstIndex(where: { $0.range.location == outermost.entry.offset }),
                  index + 1 < tokens.count, tokens[index + 1].range.location == outermost.openingOffset else { return limited }
        } else {
            // A standalone fragment can contain siblings from an enclosing http module.
            guard outermost.entry.title == "server", !outline.scopes.contains(where: {
                $0.entry.depth == 0 && ($0.entry.title == "http" || $0.entry.title == "stream")
            }) else { return noReference }
        }
        let serverDepth = namedContext ? 1 : 0
        guard stream ? inner.entry.title == "server" && parents.count == 2
                     : inner.entry.title == "location" && parents.contains(where: { $0.entry.title == "server" && $0.entry.depth == serverDepth }),
              let address = literal(tokens[argument].range, in: source) else { return noReference }
        let offered = source.substring(with: address)
        let prefix: String
        if stream { prefix = "" }
        else {
            guard let protocolPrefix = ["http://", "https://"].first(where: offered.hasPrefix) else { return noReference }
            prefix = protocolPrefix
        }
        let host = offered.dropFirst(prefix.count).prefix { stream || $0 != "/" }
        let reference = NSRange(location: address.location + prefix.utf16.count, length: host.utf16.count)
        guard isGroupName(host), NSLocationInRange(caret, reference) else { return noReference }

        var declarations: [NSRange] = []
        for scope in outline.scopes where scope.entry.title == "upstream" && scope.entry.depth == (namedContext ? 1 : 0) {
            if cancelled() { return limited }
            if namedContext, !(outermost.entry.offset < scope.entry.offset && scope.end < outermost.end) { continue }
            guard let index = tokens.firstIndex(where: { $0.range.location == scope.entry.offset }),
                  index + 2 < tokens.count, tokens[index + 1].kind == .string,
                  tokens[index + 2].range.location == scope.openingOffset,
                  let name = literal(tokens[index + 1].range, in: source) else { continue }
            let spelling = source.substring(with: name)
            if isGroupName(spelling[...]), spelling.lowercased() == host.lowercased() { declarations.append(name) }
        }
        guard !cancelled() else { return limited }
        guard declarations.count == 1 else {
            return .unavailable("The current nginx context does not contain one unique upstream with this name.")
        }
        return .locations(declarations, named: String(host), in: draft)
    }

    private static func literal(_ range: NSRange, in source: NSString) -> NSRange? {
        guard range.length > 0 else { return nil }
        var value = range
        let first = source.character(at: range.location)
        if first == 34 || first == 39 {
            guard range.length > 2, source.character(at: NSMaxRange(range) - 1) == first else { return nil }
            value = .init(location: range.location + 1, length: range.length - 2)
        }
        let units = source.substring(with: value).utf16
        guard !units.contains(where: { EditorLexicalCursor.white($0) || [34, 36, 39, 92].contains($0) }) else { return nil }
        return value
    }

    private static func isGroupName(_ name: Substring) -> Bool {
        (1...EditorDocumentOutline.maximumTitleUnits).contains(name.utf8.count)
            && name.utf16.allSatisfy { EditorLexicalCursor.asciiIdentifierContinuation($0) || $0 == 45 || $0 == 46 }
    }

    private struct Scanner {
        struct Section {
            let entry: EditorDocumentOutline.Entry
            let brace: Int
        }
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var limited = false
        private var hasDirective = false
        private var head: Range<Int>?
        private var sections: [Section?] = []
        private var units: [UInt16] { cursor.units }

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex) {
            self.cursor = cursor
            self.lines = lines
        }

        mutating func read() throws {
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
            while cursor.index < units.count {
                let start = cursor.index, unit = units[start]
                switch unit {
                case _ where EditorLexicalCursor.white(unit):
                    try cursor.advance()
                case 35:
                    try readComment(at: start)
                case 59, 123, 125: // ;, {, }
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    if unit == 123 { try openSection(at: start) }
                    if unit == 125 { closeSection(at: cursor.index) }
                    head = nil
                    hasDirective = false
                default:
                    if unit == 34 || unit == 39 {
                        try readQuoted(unit, at: start)
                    } else {
                        try readWord(at: start)
                    }
                    hasDirective = true
                }
            }
        }

        private mutating func readComment(at start: Int) throws {
            while cursor.index < units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                try cursor.advance()
            }
            try cursor.emit(start, .comment)
        }

        private mutating func readQuoted(_ quotation: UInt16, at start: Int) throws {
            try cursor.advance()
            while cursor.index < units.count, !cursor.at(cursor.index, quotation) {
                try cursor.advance(cursor.at(cursor.index, 92) && cursor.index + 1 < units.count ? 2 : 1)
            }
            if cursor.at(cursor.index, quotation) { try cursor.advance() }
            try cursor.emit(start, .string)
        }

        private mutating func readWord(at start: Int) throws {
            while cursor.index < units.count {
                let offset = cursor.index, unit = units[offset]
                if EditorLexicalCursor.white(unit) || unit == 35 || unit == 59 || unit == 123 || unit == 125 { break }
                if unit == 92 && offset + 1 < units.count {
                    try cursor.advance(2)
                } else if unit == 36, cursor.at(offset + 1, 123) {
                    var end = offset + 2
                    while end < units.count, EditorLexicalCursor.asciiIdentifierContinuation(units[end]) {
                        end += 1
                        try cursor.poll()
                    }
                    try cursor.advance(end > offset + 2 && cursor.at(end, 125) ? end + 1 - offset : 1)
                } else {
                    try cursor.advance()
                }
            }
            let word = start..<cursor.index
            if !hasDirective, word.count <= EditorDocumentOutline.maximumTitleUnits,
               EditorLexicalCursor.asciiIdentifierStart(units[start]), units[word].allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation) {
                head = word
                try cursor.emit(start, .keyword)
            } else {
                try cursor.emit(start, .string)
            }
        }

        private mutating func openSection(at brace: Int) throws {
            guard sections.count < 128 else { throw EditorLexicalStop.tokenBudget }
            guard let head, let position = lines.location(at: head.lowerBound) else { sections.append(nil); return }
            guard entries.count < EditorDocumentOutline.maximumEntries else {
                sections.append(nil)
                limited = true
                return
            }
            let entry = EditorDocumentOutline.Entry(title: String(decoding: units[head], as: UTF16.self),
                line: position.line, offset: head.lowerBound, depth: sections.count, kind: .heading)
            entries.append(entry)
            sections.append(.init(entry: entry, brace: brace))
        }

        private mutating func closeSection(at end: Int) {
            guard !sections.isEmpty, let open = sections.removeLast(), let header = lines.location(at: open.brace)?.line else { return }
            scopes.append(.init(entry: open.entry, end: end, contentStartsAfterLine: header, openingOffset: open.brace))
        }
    }
}
