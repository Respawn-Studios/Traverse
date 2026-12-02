import Foundation

enum EditorZigOutline {
    static func read(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                     delimiters: EditorDelimiterWalk.Capture?, cancelled: () -> Bool) -> EditorDocumentOutline {
        let opaque = Dictionary(uniqueKeysWithValues: tokens.lazy.filter { $0.kind == .comment || $0.kind == .string }
            .map { ($0.range.location, $0) })
        let bodies = Dictionary(uniqueKeysWithValues: (delimiters?.pairs ?? []).lazy.filter { $0.openingUnit == 123 }
            .map { ($0.opening, $0.closing + 1) })
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var enclosingEnds: [Int] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            guard token.kind == .keyword, token.range.length <= 5 else { continue }
            let word = source.substring(with: token.range)
            guard ["const", "fn", "test"].contains(word) else { continue }
            let start = token.range.location
            let limit = min(source.length, start + 2_048)
            var next = NSMaxRange(token.range)
            func unit(_ offset: Int) -> UInt16? { offset < limit ? source.character(at: offset) : nil }
            func skipTrivia() {
                while let value = unit(next) {
                    if EditorLexicalCursor.white(value) { next += 1 }
                    else if let comment = opaque[next], comment.kind == .comment, NSMaxRange(comment.range) <= limit {
                        next = NSMaxRange(comment.range)
                    } else { break }
                }
            }
            func identifier() -> Range<Int>? {
                let start = next
                if unit(next) == 64, unit(next + 1) == 34,
                   let name = opaque[next], name.kind == .string, NSMaxRange(name.range) <= limit,
                   unit(NSMaxRange(name.range) - 1) == 34 {
                    next = NSMaxRange(name.range)
                } else {
                    guard let first = unit(next), EditorLexicalCursor.asciiIdentifierStart(first) else { return nil }
                    next += 1
                    while let value = unit(next), EditorLexicalCursor.asciiIdentifierContinuation(value) { next += 1 }
                }
                return start..<next
            }
            func skipBalanced() -> Bool {
                guard let pair = delimiters?.matches.matchingOffsets(at: .init(location: next, length: 1)),
                      pair.1 > next, pair.1 < limit else { return false }
                next = pair.1 + 1
                return true
            }
            skipTrivia()
            let kind: EditorDocumentOutline.Entry.Kind
            let name: Range<Int>
            var opening: Int?
            var parameters: Int?
            switch word {
            case "const":
                guard let declared = identifier() else { continue }
                name = declared
                skipTrivia()
                guard unit(next) == 61 else { continue }
                next += 1
                skipTrivia()
                let beforeModifier = next
                if let modifier = identifier(), ["packed", "extern"].contains(string(modifier, in: source)) {
                    skipTrivia()
                } else { next = beforeModifier }
                guard let container = identifier(), ["struct", "enum", "union", "opaque"].contains(string(container, in: source)) else { continue }
                skipTrivia()
                if unit(next) == 40 {
                    guard skipBalanced() else { continue }
                    skipTrivia()
                }
                guard unit(next) == 123 else { continue }
                opening = next
                kind = .type
            case "fn":
                guard let declared = identifier() else { continue }
                name = declared
                skipTrivia()
                guard unit(next) == 40 else { continue }
                let parameterStart = next
                kind = .function
                if skipBalanced() {
                    parameters = parameterStart
                    var anonymousType = false
                    while next < limit {
                        skipTrivia()
                        guard let value = unit(next), value != 59, value != 61, value != 125 else { break }
                        if value == 123 {
                            if !anonymousType { opening = next }
                            break
                        }
                        if value == 40 || value == 91 {
                            guard skipBalanced() else { break }
                        } else if let token = opaque[next], NSMaxRange(token.range) <= limit {
                            next = NSMaxRange(token.range)
                        } else if let type = identifier() {
                            anonymousType = ["struct", "union", "enum", "opaque", "error"].contains(string(type, in: source))
                        } else { next += 1 }
                    }
                }
            default:
                guard unit(next) == 34, let label = opaque[next], label.kind == .string,
                      label.range.length > 2, NSMaxRange(label.range) <= limit,
                      unit(NSMaxRange(label.range) - 1) == 34 else { continue }
                name = (next + 1)..<(NSMaxRange(label.range) - 1)
                next = NSMaxRange(label.range)
                skipTrivia()
                guard unit(next) == 123 else { continue }
                opening = next
                kind = .heading
            }
            guard let line = lines.location(at: start)?.line else { continue }
            if entries.count == EditorDocumentOutline.maximumEntries { return .init(availability: .limited, entries: entries, scopes: scopes) }
            while let end = enclosingEnds.last, end <= start { enclosingEnds.removeLast() }
            let entry = EditorDocumentOutline.Entry(title: EditorDocumentOutline.title(source, start: name.lowerBound, length: name.count),
                line: line, offset: start, depth: enclosingEnds.count, kind: kind, parametersOffset: parameters, bodyOpening: opening)
            entries.append(entry)
            if let opening, let end = bodies[opening] {
                enclosingEnds.append(end)
                scopes.append(.init(entry: entry, end: end, contentStartsAfterLine: lines.location(at: opening)?.line, openingOffset: opening))
            }
        }
        if cancelled() { return .init(availability: .limited, entries: []) }
        return .init(availability: delimiters == nil ? .limited : .ready, entries: entries, scopes: scopes)
    }

    private static func string(_ range: Range<Int>, in source: NSString) -> String {
        source.substring(with: NSRange(location: range.lowerBound, length: range.count))
    }
}
