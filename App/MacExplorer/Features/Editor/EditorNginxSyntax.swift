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

    private struct UpstreamName {
        let context: Int?
        let name: String
        let range: NSRange

        func matches(_ other: Self) -> Bool { context == other.context && name == other.name }
    }

    static func findUpstream(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection = .target,
                             cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let limited = EditorDraftReferenceResult.unavailable("The nginx draft could not be checked for upstream navigation.")
        let noReference = EditorDraftReferenceResult.unavailable(direction == .target
            ? "Place the caret in a literal proxy_pass upstream name."
            : "Place the caret on an upstream name or its literal proxy_pass reference.")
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
        let scopes = Dictionary(uniqueKeysWithValues: outline.scopes.compactMap { scope in
            scope.openingOffset.map { ($0, scope) }
        })
        let modules = Set(outline.scopes.compactMap { scope -> Int? in
            guard scope.entry.depth == 0, ["http", "stream"].contains(scope.entry.title) else { return nil }
            return scope.entry.offset
        })
        var path: [EditorDocumentOutline.Scope] = []
        var exactModules = Set<Int>(), declarations: [UpstreamName] = [], references: [UpstreamName] = []
        for index in tokens.indices {
            guard !cancelled() else { return limited }
            let token = tokens[index], offset = token.range.location
            if punctuation(token, is: 123) {
                guard let scope = scopes[offset] else { return limited }
                path.append(scope)
                if index > 0, modules.contains(scope.entry.offset),
                   tokens[index - 1].range.location == scope.entry.offset { exactModules.insert(scope.entry.offset) }
                continue
            }
            if punctuation(token, is: 125) {
                guard path.popLast()?.end == NSMaxRange(token.range) else { return limited }
                continue
            }
            guard token.kind == .keyword, index + 2 < tokens.count, tokens[index + 1].kind == .string else { continue }
            let directive = source.substring(with: token.range)
            let context = path.first.flatMap { exactModules.contains($0.entry.offset) ? $0 : nil }
            let admitsUpstream = context != nil ? path.count == 1 : modules.isEmpty && path.isEmpty
            if directive == "upstream", admitsUpstream,
               let block = scopes[tokens[index + 2].range.location], block.entry.offset == offset,
               let range = literal(tokens[index + 1].range, in: source) {
                let name = source.substring(with: range)
                if isGroupName(name[...]) {
                    declarations.append(.init(context: context?.entry.offset, name: name.lowercased(), range: range))
                }
            } else if directive == "proxy_pass", punctuation(tokens[index + 2], is: 59) {
                if let reference = proxyUpstream(tokens[index + 1].range, in: source, path: path,
                                                 context: context, allowsFragment: modules.isEmpty) {
                    references.append(reference)
                }
            }
        }
        guard !cancelled(), path.isEmpty else { return limited }
        let selected = references.first { NSLocationInRange(caret, $0.range) }
            ?? (direction == .references ? declarations.first { NSLocationInRange(caret, $0.range) } : nil)
        guard let selected else { return noReference }
        let targets = declarations.filter { $0.matches(selected) }
        guard targets.count == 1 else {
            return .unavailable("The current nginx context does not contain one unique upstream with this name.")
        }
        let matches = direction == .target ? targets : references.filter { $0.matches(selected) }
        guard !matches.isEmpty else { return .unavailable("No literal proxy_pass directives reference this upstream in the current draft.") }
        return .locations(matches.map(\.range), named: source.substring(with: selected.range), in: draft)
    }

    private static func proxyUpstream(_ argument: NSRange, in source: NSString, path: [EditorDocumentOutline.Scope],
                                      context: EditorDocumentOutline.Scope?, allowsFragment: Bool) -> UpstreamName? {
        guard let outermost = path.first, let inner = path.last,
              context != nil || (allowsFragment && outermost.entry.title == "server"),
              let address = literal(argument, in: source) else { return nil }
        let stream = context?.entry.title == "stream", serverDepth = context == nil ? 0 : 1
        guard stream ? inner.entry.title == "server" && path.count == 2
                     : inner.entry.title == "location" && path.contains(where: { $0.entry.title == "server" && $0.entry.depth == serverDepth })
        else { return nil }
        let offered = source.substring(with: address)
        let prefix: String
        if stream { prefix = "" }
        else {
            guard let protocolPrefix = ["http://", "https://"].first(where: offered.hasPrefix) else { return nil }
            prefix = protocolPrefix
        }
        let host = offered.dropFirst(prefix.count).prefix { stream || $0 != "/" }
        guard isGroupName(host) else { return nil }
        let range = NSRange(location: address.location + prefix.utf16.count, length: host.utf16.count)
        return .init(context: context?.entry.offset, name: host.lowercased(), range: range)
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
