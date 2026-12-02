import Foundation

enum EditorProtobufOutline {
    typealias Entry = EditorDocumentOutline.Entry
    typealias Scope = EditorDocumentOutline.Scope

    static func read(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                     delimiters: EditorDelimiterWalk.Capture,
                     cancelled: () -> Bool) -> (entries: [Entry], scopes: [Scope], limited: Bool) {
        let commentEnds = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment }
            .map { ($0.range.location, NSMaxRange($0.range)) })
        let bodyEnds = Dictionary(uniqueKeysWithValues: delimiters.pairs.lazy
            .filter { $0.openingUnit == 123 && !$0.insideExpression }.map { ($0.opening, $0.closing + 1) })
        var entries: [Entry] = [], scopes: [Scope] = []
        var containers: [Int] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], [], true) }
            guard token.kind == .keyword, token.range.length <= 7 else { continue }
            let keyword = source.substring(with: token.range)
            let kind: Entry.Kind
            switch keyword {
            case "message", "enum", "service": kind = .type
            case "oneof": kind = .property
            case "rpc": kind = .function
            default: continue
            }
            let offset = token.range.location
            let limit = min(source.length, offset + 2_048)
            var cursor = NSMaxRange(token.range)
            func nextUnit() -> UInt16? { cursor < limit ? source.character(at: cursor) : nil }
            func skipTrivia() {
                while let unit = nextUnit() {
                    if EditorLexicalCursor.white(unit) { cursor += 1 }
                    else if let end = commentEnds[cursor], end <= limit { cursor = end }
                    else { break }
                }
            }
            skipTrivia()
            let start = cursor
            guard let first = nextUnit(), isNameStart(first) else { continue }
            while let unit = nextUnit(), isNameStart(unit) || EditorLexicalCursor.digit(unit) { cursor += 1 }
            guard cursor - start <= 180, let line = lines.location(at: offset)?.line else { continue }
            let name = source.substring(with: .init(location: start, length: cursor - start))
            skipTrivia()
            if keyword == "rpc" {
                func skipParameters() -> Bool {
                    guard nextUnit() == 40,
                          let pair = delimiters.matches.matchingOffsets(at: .init(location: cursor, length: 1)),
                          cursor < pair.1 && pair.1 < limit else { return false }
                    cursor = pair.1 + 1
                    skipTrivia()
                    return true
                }
                guard skipParameters(), cursor + 7 < limit,
                      source.substring(with: .init(location: cursor, length: 7)) == "returns" else { continue }
                cursor += 7
                skipTrivia()
                guard skipParameters() else { continue }
            }
            let opening = nextUnit() == 123 ? cursor : nil
            guard opening != nil || keyword == "rpc" && nextUnit() == 59 else { continue }
            while let end = containers.last, end <= offset { containers.removeLast() }
            guard entries.count < EditorDocumentOutline.maximumEntries else { return (entries, scopes, true) }
            let entry = Entry(title: name, line: line, offset: offset, depth: containers.count, kind: kind,
                              bodyOpening: opening)
            entries.append(entry)
            if let opening, let end = bodyEnds[opening] {
                containers.append(end)
                scopes.append(.init(entry: entry, end: end, contentStartsAfterLine: lines.location(at: opening)?.line,
                                    openingOffset: opening))
            }
        }
        return cancelled() ? ([], [], true) : (entries, scopes, false)
    }

    private static func isNameStart(_ unit: UInt16) -> Bool {
        unit == 95 || (65...90).contains(unit) || (97...122).contains(unit)
    }
}
