import Foundation

/// Presentation of Perl source with quoted expressions, POD, and data outside the delimiter walk.
enum EditorPerlSyntax {
    private struct HereDocument {
        let end: Int
        let marker: [UInt16]
        let indented: Bool
    }

    private static let declarations: Set<String> = ["package", "class", "sub", "method"]
    private static let keywords = declarations.union([
        "ADJUST", "BEGIN", "CHECK", "END", "INIT", "UNITCHECK", "continue", "do", "else", "elsif", "eval",
        "field", "for", "foreach", "format", "given", "goto", "if", "last", "local", "my", "next", "no", "our", "redo",
        "require", "return", "state", "unless", "until", "use", "when", "while",
    ])
    private static let beginsTerm: Set<String> = [
        "and", "cmp", "die", "do", "eq", "eval", "ge", "grep", "gt", "if", "le", "lt", "map",
        "ne", "not", "or", "print", "printf", "return", "say", "unless", "until", "warn", "while", "xor",
    ]
    private static let singleQuote: Set<String> = ["q", "qq", "qw", "qx", "qr", "m"]
    private static let doubleQuote: Set<String> = ["s", "tr", "y"]
    private static let brackets: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125, 60: 62]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @escaping @Sendable () -> Bool) -> TextSyntaxResult {
        var scan = EditorLexicalCursor(units, cancelled: cancelled)
        var rowStart = 0, expectsTerm = true
        var hereDocuments: [HereDocument] = []
        do {
            while scan.index < units.count {
                let start = scan.index, unit = units[start]
                if isNewline(unit) {
                    try consumeNewline(&scan)
                    for document in hereDocuments { try consumeHereDocument(document, in: &scan) }
                    hereDocuments.removeAll(keepingCapacity: true)
                    rowStart = scan.index
                } else if EditorLexicalCursor.horizontal(unit) {
                    try scan.advance()
                } else if unit == 35 {
                    try consumeLine(&scan)
                    try scan.emit(start, .comment)
                } else if start == rowStart && unit == 61 && start + 1 < units.count
                            && EditorLexicalCursor.asciiIdentifierStart(units[start + 1]) {
                    try consumePOD(&scan)
                    try scan.emit(start, .comment)
                    rowStart = scan.index
                } else if start == rowStart && (matches("__DATA__", at: start, in: scan) || matches("__END__", at: start, in: scan)) {
                    try scan.emit(start, .comment, end: units.count)
                    return scan.finish()
                } else if unit == 60, scan.at(start + 1, 60),
                          let document = try hereDocument(at: start, in: &scan, expectsTerm: expectsTerm) {
                    guard hereDocuments.count < 8 else { return .plain(.stringNesting) }
                    hereDocuments.append(document)
                    try scan.advance(document.end - start)
                    try scan.emit(start, .string)
                    expectsTerm = false
                } else if unit == 47 && !expectsTerm && scan.at(start + 1, 47) {
                    try scan.advance(2)
                    expectsTerm = true
                } else if unit == 45 && scan.at(start + 1, 62) {
                    try scan.advance(2)
                    expectsTerm = false
                } else if [34, 39, 96].contains(unit) || unit == 47 && expectsTerm {
                    try delimited(in: &scan, opener: unit)
                    try scan.emit(start, .string)
                    expectsTerm = false
                } else if [36, 64, 37].contains(unit), try variable(in: &scan) {
                    try scan.emit(start, .literal)
                    expectsTerm = false
                } else if isNameStart(unit) {
                    try scan.advance()
                    try consumeName(&scan)
                    let word = scan.index - start <= EditorDocumentOutline.maximumTitleUnits
                        ? String(decoding: units[start..<scan.index], as: UTF16.self) : ""
                    let next = try scan.horizontalEnd(scan.index)
                    if word == "format", expectsTerm, try consumeFormat(startingAt: next, in: &scan) {
                        try scan.emit(start, .comment)
                        rowStart = scan.index
                    } else if expectsTerm && (singleQuote.contains(word) || doubleQuote.contains(word)),
                       isQuoteDelimiter(next, in: scan), next == scan.index || !scan.at(next, 35) {
                        try scan.advance(next - scan.index)
                        let opener = units[next]
                        try delimited(in: &scan, opener: opener)
                        if doubleQuote.contains(word) && scan.index < units.count {
                            if brackets[opener] == nil {
                                try delimited(in: &scan, opener: opener, openingAlreadyConsumed: true)
                            } else {
                                let second = try scan.horizontalEnd(scan.index)
                                guard isQuoteDelimiter(second, in: scan) else { return .plain(.ambiguousPerlStructure) }
                                try scan.advance(second - scan.index)
                                try delimited(in: &scan, opener: units[second])
                            }
                        }
                        try scan.emit(start, .string)
                        expectsTerm = false
                    } else {
                        if stylesWords {
                            if keywords.contains(word) || beginsTerm.contains(word) { try scan.emit(start, .keyword) }
                            else if word.contains("::") { try scan.emit(start, .type) }
                            else if scan.at(next, 40) { try scan.emit(start, .function) }
                        }
                        expectsTerm = beginsTerm.contains(word)
                    }
                } else if EditorLexicalCursor.digit(unit) {
                    try scan.advance()
                    while scan.index < units.count,
                          EditorLexicalCursor.asciiIdentifierContinuation(units[scan.index]) { try scan.advance() }
                    if stylesWords { try scan.emit(start, .number) }
                    expectsTerm = false
                } else {
                    try scan.advance()
                    if [40, 41, 44, 59, 91, 93, 123, 125].contains(unit) { try scan.emit(start, .punctuation) }
                    expectsTerm = [33, 38, 40, 42, 43, 44, 45, 47, 58, 59, 60, 61, 62, 63, 91, 94, 123, 124, 126].contains(unit)
                }
            }
            return scan.finish()
        } catch let stop as EditorLexicalStop { return stop.result }
        catch let fallback as TextSyntaxResult.Fallback { return .plain(fallback) }
        catch { return .plain(.ambiguousPerlStructure) }
    }

    private static func isNameStart(_ unit: UInt16) -> Bool { EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 }
    private static func isNamePart(_ unit: UInt16) -> Bool { isNameStart(unit) || EditorLexicalCursor.digit(unit) }
    private static func isNewline(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 }

    private static func consumeName(_ scan: inout EditorLexicalCursor) throws {
        while scan.index < scan.units.count {
            if isNamePart(scan.units[scan.index]) { try scan.advance() }
            else if scan.at(scan.index, 58), scan.at(scan.index + 1, 58), scan.index + 2 < scan.units.count,
                    isNameStart(scan.units[scan.index + 2]) { try scan.advance(2) }
            else { return }
        }
    }

    private static func variable(in scan: inout EditorLexicalCursor) throws -> Bool {
        let start = scan.index
        guard start + 1 < scan.units.count else { return false }
        let next = scan.units[start + 1]
        if isNamePart(next) {
            try scan.advance()
            try consumeName(&scan)
        } else if scan.at(start, 36), [33, 34, 35, 36, 38, 39, 40, 41, 43, 45, 46, 47, 58, 59, 60, 61,
                                                    62, 63, 64, 91, 92, 93, 94, 96, 124, 126].contains(next) {
            try scan.advance(2)
        } else { return false }
        return true
    }

    private static func isQuoteDelimiter(_ offset: Int, in scan: EditorLexicalCursor) -> Bool {
        guard offset < scan.units.count else { return false }
        let unit = scan.units[offset]
        guard (33...126).contains(unit), !isNamePart(unit) else { return false }
        return unit != 92 && !(unit == 61 && scan.at(offset + 1, 62))
    }

    private static func delimited(in scan: inout EditorLexicalCursor, opener: UInt16, openingAlreadyConsumed: Bool = false) throws {
        if !openingAlreadyConsumed { try scan.advance() }
        let closer = brackets[opener] ?? opener
        var depth = 1
        while scan.index < scan.units.count {
            let unit = scan.units[scan.index]
            try scan.advance()
            if unit == 92, scan.index < scan.units.count { try scan.advance() }
            else if unit == closer {
                depth -= 1
                if depth == 0 { return }
            } else if opener != closer && unit == opener {
                depth += 1
                guard depth <= 64 else { throw TextSyntaxResult.Fallback.stringNesting }
            }
        }
    }

    private static func consumeNewline(_ scan: inout EditorLexicalCursor) throws {
        let width = scan.at(scan.index, 13) && scan.at(scan.index + 1, 10) ? 2 : 1
        try scan.advance(width)
    }

    private static func consumeLine(_ scan: inout EditorLexicalCursor) throws {
        while scan.index < scan.units.count && !isNewline(scan.units[scan.index]) { try scan.advance() }
    }

    private static func matches(_ word: String, at offset: Int, in scan: EditorLexicalCursor) -> Bool {
        let spelling = word.utf16, end = offset + spelling.count
        return end <= scan.units.count && scan.units[offset..<end].elementsEqual(spelling)
            && (end == scan.units.count || EditorLexicalCursor.white(scan.units[end]))
    }

    private static func consumePOD(_ scan: inout EditorLexicalCursor) throws {
        while scan.index < scan.units.count {
            let closes = matches("=cut", at: scan.index, in: scan)
            try consumeLine(&scan)
            if scan.index < scan.units.count { try consumeNewline(&scan) }
            if closes { return }
        }
    }

    private static func consumeFormat(startingAt next: Int, in scan: inout EditorLexicalCursor) throws -> Bool {
        var assign = next
        while assign < scan.units.count && (isNamePart(scan.units[assign]) || scan.units[assign] == 58) {
            assign += 1
            try scan.poll()
        }
        assign = try scan.horizontalEnd(assign)
        guard scan.at(assign, 61), !scan.at(assign + 1, 61), !scan.at(assign + 1, 62) else { return false }
        try consumeLine(&scan)
        if scan.index < scan.units.count { try consumeNewline(&scan) }
        while scan.index < scan.units.count {
            let closes = scan.at(scan.index, 46)
                && (scan.index + 1 == scan.units.count || isNewline(scan.units[scan.index + 1]))
            try consumeLine(&scan)
            if scan.index < scan.units.count { try consumeNewline(&scan) }
            if closes { break }
        }
        return true
    }

    private static func hereDocument(at start: Int, in scan: inout EditorLexicalCursor, expectsTerm: Bool) throws -> HereDocument? {
        var offset = start + 2
        let indented = scan.at(offset, 126)
        if indented { offset += 1 }
        let immediate = offset
        offset = try scan.horizontalEnd(offset)
        guard offset < scan.units.count else { return nil }
        let quote = [UInt16(34), 39, 96].contains(scan.units[offset]) ? scan.units[offset] : nil
        if quote == nil && !indented && !expectsTerm { return nil }
        if quote != nil || scan.at(offset, 92) { offset += 1 }
        else if offset != immediate && !indented { return nil }
        let content = offset
        while offset < scan.units.count && offset - content <= 128 && isNamePart(scan.units[offset]) {
            offset += 1
            try scan.poll()
        }
        guard offset > content, offset - content <= 128, quote.map({ scan.at(offset, $0) }) != false else {
            if quote != nil || indented { throw TextSyntaxResult.Fallback.ambiguousPerlStructure }
            return nil
        }
        if quote == nil && !isNameStart(scan.units[content]) { return nil }
        return .init(end: offset + (quote == nil ? 0 : 1), marker: Array(scan.units[content..<offset]), indented: indented)
    }

    private static func consumeHereDocument(_ document: HereDocument, in scan: inout EditorLexicalCursor) throws {
        let start = scan.index
        while scan.index < scan.units.count {
            let line = document.indented ? try scan.horizontalEnd(scan.index) : scan.index
            let end = line + document.marker.count
            let closes = end <= scan.units.count && scan.units[line..<end].elementsEqual(document.marker)
                && (end == scan.units.count || isNewline(scan.units[end]))
            try consumeLine(&scan)
            if scan.index < scan.units.count { try consumeNewline(&scan) }
            if closes { break }
        }
        try scan.emit(start, .string)
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        brackets: EditorDelimiterWalk.MatchIndex, cancelled: () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = [], activeBodies: [Int] = []
        let comments = Dictionary(uniqueKeysWithValues: tokens.filter { $0.kind == .comment }.map { ($0.range.location, NSMaxRange($0.range)) })
        func nextCode(after offset: Int, limit: Int) -> Int {
            var position = offset
            while position < limit {
                if EditorLexicalCursor.white(source.character(at: position)) { position += 1 }
                else if let end = comments[position] { position = end }
                else { break }
            }
            return position
        }
        func identifier(at start: Int, through limit: Int) -> Int {
            guard start < limit, isNameStart(source.character(at: start)) else { return start }
            var end = start + 1
            while end < limit {
                if isNamePart(source.character(at: end)) { end += 1 }
                else if end + 2 < limit, source.character(at: end) == 58, source.character(at: end + 1) == 58,
                        isNameStart(source.character(at: end + 2)) { end += 3 }
                else { break }
            }
            return end
        }
        for token in tokens where token.kind == .keyword {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let word = source.substring(with: token.range)
            guard declarations.contains(word) else { continue }
            let limit = min(source.length, token.range.location + 768)
            let start = nextCode(after: NSMaxRange(token.range), limit: limit)
            let end = identifier(at: start, through: limit)
            guard (1...EditorDocumentOutline.maximumTitleUnits).contains(end - start), end < limit,
                  let line = lines.location(at: start)?.line else { continue }
            let isType = word == "class" || word == "package"
            var body = nextCode(after: end, limit: limit)
            var parameters: Int?
            if !isType, body < limit, source.character(at: body) == 40 {
                parameters = body
                if let closing = brackets.matchingOffsets(at: .init(location: body, length: 1))?.1, closing < limit {
                    body = nextCode(after: closing + 1, limit: limit)
                }
            }
            if isType, body < limit {
                let versionStart = body
                if source.character(at: body) == 118 { body += 1 }
                if body < limit, EditorLexicalCursor.digit(source.character(at: body)) {
                    while body < limit && (EditorLexicalCursor.digit(source.character(at: body)) || source.character(at: body) == 46) { body += 1 }
                    body = nextCode(after: body, limit: limit)
                } else { body = versionStart }
            }
            while body < limit, source.character(at: body) == 58 {
                let attribute = nextCode(after: body + 1, limit: limit)
                let stop = identifier(at: attribute, through: limit)
                guard stop > attribute else { break }
                body = nextCode(after: stop, limit: limit)
                if body < limit, source.character(at: body) == 40 {
                    guard let closing = brackets.matchingOffsets(at: .init(location: body, length: 1))?.1, closing < limit else { break }
                    body = nextCode(after: closing + 1, limit: limit)
                }
            }
            guard body < limit || end == source.length, body >= source.length || [40, 59, 123].contains(source.character(at: body)) else { continue }
            guard entries.count < EditorDocumentOutline.maximumEntries else { return .init(availability: .limited, entries: entries, scopes: scopes) }
            while let last = activeBodies.last, token.range.location >= last { activeBodies.removeLast() }
            let opening = body < source.length && source.character(at: body) == 123 ? body : nil
            let entry = EditorDocumentOutline.Entry(title: source.substring(with: .init(location: start, length: end - start)),
                line: line, offset: start, depth: activeBodies.count, kind: isType ? .type : .function,
                parametersOffset: parameters, bodyOpening: opening)
            entries.append(entry)
            if let opening, let close = brackets.matchingOffsets(at: .init(location: opening, length: 1))?.1, close > opening {
                activeBodies.append(close + 1)
                scopes.append(.init(entry: entry, end: close + 1, openingOffset: opening))
            }
        }
        return .init(availability: .ready, entries: entries, scopes: scopes)
    }
}
