import Foundation

/// Bound the structural pass used for JavaScript and TypeScript declarations.
/// Ambiguous slash, JSX and template contexts withhold this source lookup.
enum EditorJavaScriptStructure {
    private enum Unavailable: Error { case ambiguous, depthLimit }
    private enum Position {
        case expression, operand, control, member, ambiguous
    }

    static func opaqueTokens(in text: String, cancelled: @Sendable () -> Bool) -> [TextSyntaxToken]? {
        withoutActuallyEscaping(cancelled) { enclosed in
            var pass = Scanner(cursor: .init(Array(text.utf16), cancelled: enclosed))
            do {
                try pass.scan()
                return enclosed() ? nil : pass.cursor.tokens
            } catch { return nil }
        }
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        private var position = Position.expression
        private var afterLineBreak = false
        private var controlGroups: [Bool] = []

        init(cursor: EditorLexicalCursor) { self.cursor = cursor }

        mutating func scan() throws {
            while cursor.index < cursor.units.count {
                let start = cursor.index
                let unit = cursor.units[start]
                if EditorJavaScriptStructure.whitespace(unit) {
                    afterLineBreak = afterLineBreak || EditorJavaScriptStructure.lineBreak(unit)
                    try cursor.advance()
                    continue
                }
                if unit == 47 && cursor.at(start + 1, 47)
                    || (start == 0 || start == 1 && cursor.at(0, 0xFEFF)) && unit == 35 && cursor.at(start + 1, 33) {
                    try lineComment(from: start)
                    continue
                }
                if unit == 47 && cursor.at(start + 1, 42) {
                    try blockComment(from: start)
                    continue
                }
                if EditorJavaScriptStructure.identifierUnit(unit) {
                    try word(from: start)
                    afterLineBreak = false
                    continue
                }
                switch unit {
                case 34, 39, 96:
                    try quoted(unit, from: start)
                    position = .operand
                case 47:
                    switch position {
                    case .expression:
                        try regex(from: start)
                        position = .operand
                    case .operand where !afterLineBreak:
                        try cursor.advance()
                        position = .expression
                    default: throw Unavailable.ambiguous
                    }
                case 40:
                    guard controlGroups.count < 256 else { throw Unavailable.depthLimit }
                    controlGroups.append(position == .control)
                    try cursor.advance()
                    position = .expression
                case 41:
                    guard let closesControl = controlGroups.popLast() else { throw Unavailable.ambiguous }
                    try cursor.advance()
                    position = closesControl ? .expression : .operand
                case 93:
                    try cursor.advance()
                    position = .operand
                case 125, 62:
                    // A brace or greater-than token can have different lexical
                    // goals. The end of an arrow expects an expression.
                    let arrow = unit == 62 && cursor.at(start - 1, 61)
                    try cursor.advance()
                    position = arrow ? .expression : .ambiguous
                case 60:
                    guard position == .operand, !afterLineBreak, !cursor.at(start + 1, 33) else { throw Unavailable.ambiguous }
                    try cursor.advance()
                    position = .expression
                case 46:
                    let spread = cursor.at(start + 1, 46) && cursor.at(start + 2, 46)
                    try cursor.advance(spread ? 3 : 1)
                    position = spread ? .expression : .member
                case 43, 45:
                    let doubled = cursor.at(start + 1, unit)
                    if doubled, unit == 45, cursor.at(start + 2, 62) { throw Unavailable.ambiguous }
                    try cursor.advance(doubled ? 2 : 1)
                    if !doubled || position != .operand || afterLineBreak { position = .expression }
                case 92:
                    // Escaped identifiers can change the lexical role of a word.
                    throw Unavailable.ambiguous
                default:
                    try cursor.advance()
                    position = .expression
                }
                afterLineBreak = false
            }
        }

        private mutating func word(from start: Int) throws {
            repeat { try cursor.advance() }
            while cursor.index < cursor.units.count && EditorJavaScriptStructure.identifierUnit(cursor.units[cursor.index])
            guard position != .member, cursor.index - start <= 10 else {
                position = .operand
                return
            }
            let spelling = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
            switch spelling {
            case "if", "while", "with", "switch", "for", "catch":
                position = .control
            case "await" where position == .control:
                break
            case "return", "throw", "case", "typeof", "void", "delete", "instanceof", "in", "else", "do", "default":
                position = .expression
            case "await", "yield", "of":
                position = .ambiguous
            default:
                position = .operand
            }
        }

        private mutating func lineComment(from start: Int) throws {
            try cursor.advance(2)
            while cursor.index < cursor.units.count && !EditorJavaScriptStructure.lineBreak(cursor.units[cursor.index]) {
                try cursor.advance()
            }
            try cursor.emit(start, .comment)
        }

        private mutating func blockComment(from start: Int) throws {
            try cursor.advance(2)
            while cursor.index < cursor.units.count {
                if cursor.at(cursor.index, 42), cursor.at(cursor.index + 1, 47) {
                    try cursor.advance(2)
                    break
                }
                afterLineBreak = afterLineBreak || EditorJavaScriptStructure.lineBreak(cursor.units[cursor.index])
                try cursor.advance()
            }
            try cursor.emit(start, .comment)
        }

        private mutating func quoted(_ quote: UInt16, from start: Int) throws {
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let index = cursor.index
                let unit = cursor.units[index]
                if unit == quote {
                    try cursor.advance()
                    break
                }
                if unit == 92, index + 1 < cursor.units.count {
                    try cursor.advance(cursor.at(index + 1, 13) && cursor.at(index + 2, 10) ? 3 : 2)
                    continue
                }
                if quote == 96 {
                    if unit == 36, cursor.at(index + 1, 123) { throw Unavailable.ambiguous }
                } else if EditorJavaScriptStructure.lineBreak(unit) {
                    throw Unavailable.ambiguous
                }
                try cursor.advance()
            }
            try cursor.emit(start, .string)
        }

        private mutating func regex(from start: Int) throws {
            var inClass = false, hasNestedClass = false
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let index = cursor.index
                let unit = cursor.units[index]
                guard !EditorJavaScriptStructure.lineBreak(unit) else { throw Unavailable.ambiguous }
                if unit == 92 {
                    guard index + 1 < cursor.units.count, !EditorJavaScriptStructure.lineBreak(cursor.units[index + 1]) else {
                        throw Unavailable.ambiguous
                    }
                    try cursor.advance(2)
                    continue
                }
                if unit == 47 && !inClass {
                    try cursor.advance()
                    var flags = Set<UInt16>()
                    while cursor.index < cursor.units.count, EditorJavaScriptStructure.identifierUnit(cursor.units[cursor.index]) {
                        let flag = cursor.units[cursor.index]
                        guard [100, 103, 105, 109, 115, 117, 118, 121].contains(flag), flags.insert(flag).inserted else {
                            throw Unavailable.ambiguous
                        }
                        try cursor.advance()
                    }
                    if flags.contains(118), hasNestedClass || flags.contains(117) { throw Unavailable.ambiguous }
                    try cursor.emit(start, .string)
                    return
                }
                if unit == 91 {
                    hasNestedClass = hasNestedClass || inClass
                    inClass = true
                } else if unit == 93 { inClass = false }
                try cursor.advance()
            }
            throw Unavailable.ambiguous
        }
    }

    static func directName(before offset: Int, in source: NSString, ignoring opaque: [TextSyntaxToken],
                           forCall: Bool) -> String? {
        let end = beforeTrivia(offset, in: source, ignoring: opaque)
        let start = wordStart(before: end, in: source)
        guard (1...180).contains(end - start),
              EditorLexicalCursor.asciiIdentifierStart(source.character(at: start)) || source.character(at: start) == 36,
              start == 0 || source.character(at: start - 1) < 128 else { return nil }
        let prefix = beforeTrivia(start, in: source, ignoring: opaque)
        if prefix > 0, [35, 46, 92].contains(source.character(at: prefix - 1)) { return nil }
        if forCall {
            let word = wordStart(before: prefix, in: source)
            let previous = source.substring(with: .init(location: word, length: prefix - word))
            if ["function", "new"].contains(previous) { return nil }
        }
        return source.substring(with: .init(location: start, length: end - start))
    }

    static func plainClassName(_ scope: EditorDocumentOutline.Scope, in source: NSString) -> NSRange? {
        let start = scope.entry.offset
        guard scope.entry.kind == .type, scope.entry.depth == 0, let opening = scope.openingOffset,
              (6...512).contains(opening - start) else { return nil }
        let line = source.lineRange(for: .init(location: start, length: 0))
        let prefix = source.substring(with: .init(location: line.location, length: start - line.location))
            .split(whereSeparator: \.isWhitespace)
        guard prefix.isEmpty || prefix == ["export"] || prefix == ["export", "default"] else { return nil }
        let end = beforeTrivia(opening, in: source, ignoring: [])
        let name = wordStart(before: end, in: source)
        guard name >= start + 6, source.substring(with: .init(location: start, length: name - start))
            .split(whereSeparator: \.isWhitespace) == ["class"],
              source.substring(with: .init(location: name, length: end - name)).utf16.elementsEqual(scope.entry.title.utf16)
        else { return nil }
        return .init(location: name, length: end - name)
    }

    static func constructedName(before opening: Int, in source: NSString, ignoring opaque: [TextSyntaxToken]) -> NSRange? {
        let end = beforeTrivia(opening, in: source, ignoring: opaque)
        let start = wordStart(before: end, in: source)
        guard directName(before: opening, in: source, ignoring: opaque, forCall: false) != nil else { return nil }
        let prefix = beforeTrivia(start, in: source, ignoring: opaque)
        let word = wordStart(before: prefix, in: source)
        let beforeNew = beforeTrivia(word, in: source, ignoring: opaque)
        guard source.substring(with: .init(location: word, length: prefix - word)) == "new",
              word == 0 || source.character(at: word - 1) < 128,
              beforeNew == 0 || source.character(at: beforeNew - 1) != 46 else { return nil }
        return .init(location: start, length: end - start)
    }

    static func constructorMember(before offset: Int, within classOpening: Int, in source: NSString,
                                  ignoring opaque: [TextSyntaxToken], typed: Bool) -> Int? {
        let end = beforeTrivia(offset, in: source, ignoring: opaque), start = wordStart(before: end, in: source)
        guard start > classOpening, source.substring(with: .init(location: start, length: end - start)) == "constructor"
        else { return nil }
        var prefix = beforeTrivia(start, in: source, ignoring: opaque)
        let modifier = wordStart(before: prefix, in: source)
        if typed, source.substring(with: .init(location: modifier, length: prefix - modifier)) == "public" {
            prefix = beforeTrivia(modifier, in: source, ignoring: opaque)
        }
        guard prefix > classOpening, [123, 125, 59].contains(source.character(at: prefix - 1)) else { return nil }
        return start
    }

    static func isFollowedByBody(_ closing: Int, in source: NSString, ignoring opaque: [TextSyntaxToken]) -> Bool {
        bodyOpening(after: closing, in: source, ignoring: opaque) != nil
    }

    static func bodyOpening(after closing: Int, in source: NSString, ignoring opaque: [TextSyntaxToken]) -> Int? {
        var offset = closing + 1
        for comment in opaque where comment.kind == .comment && comment.range.location >= offset {
            while offset < source.length, whitespace(source.character(at: offset)) { offset += 1 }
            guard comment.range.location == offset else { break }
            offset = NSMaxRange(comment.range)
        }
        while offset < source.length, whitespace(source.character(at: offset)) { offset += 1 }
        return offset < source.length && source.character(at: offset) == 123 ? offset : nil
    }

    private static func wordStart(before offset: Int, in source: NSString) -> Int {
        var index = offset
        while index > 0, offset - index <= 180 {
            let unit = source.character(at: index - 1)
            guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 36 else { break }
            index -= 1
        }
        return index
    }

    private static func beforeTrivia(_ offset: Int, in source: NSString, ignoring opaque: [TextSyntaxToken]) -> Int {
        var end = offset
        while end > 0 {
            while end > 0, whitespace(source.character(at: end - 1)) { end -= 1 }
            var lower = 0, upper = opaque.count
            while lower < upper {
                let midpoint = lower + (upper - lower) / 2
                if NSMaxRange(opaque[midpoint].range) <= end { lower = midpoint + 1 }
                else { upper = midpoint }
            }
            guard lower > 0, opaque[lower - 1].kind == .comment, NSMaxRange(opaque[lower - 1].range) == end else { return end }
            end = opaque[lower - 1].range.location
        }
        return end
    }

    private static func lineBreak(_ unit: UInt16) -> Bool { [10, 13, 0x2028, 0x2029].contains(unit) }

    private static func whitespace(_ unit: UInt16) -> Bool {
        if unit < 128 { return EditorLexicalCursor.white(unit) || unit == 11 || unit == 12 }
        return unit == 0xFEFF || lineBreak(unit) || Unicode.Scalar(unit)?.properties.generalCategory == .spaceSeparator
    }

    private static func identifierUnit(_ unit: UInt16) -> Bool {
        EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 36 || unit >= 128 && !whitespace(unit)
    }
}
