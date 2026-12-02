import Foundation

/// Presentation of KDL node names from the current draft. Types and values
/// remain source text, including when slashdash disables a node or block.
enum EditorKDLSyntax {
    private static let literals: Set<String> = ["#true", "#false", "#null", "#inf", "#-inf", "#nan"]
    private static let reserved: Set<String> = ["true", "false", "null", "inf", "-inf", "nan"]
    private static let delimiters = Set("\\/(){};[]\"#=".utf16)

    static func prepare(_ text: String, lines: EditorLineIndex? = nil, stylesWords: Bool = true,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        let limited = EditorDocumentOutline(availability: .limited, entries: [])
        guard !cancelled() else { return (.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: check), lines: lines, stylesWords: stylesWords)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, .init(availability: scanner.complete ? .ready : .limited, entries: scanner.entries,
                    scopes: scanner.scopes.sorted { $0.entry.offset < $1.entry.offset }))
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch let stop as TextSyntaxResult.Fallback { return (.plain(stop), limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private struct Node {
        var hasName = false
        var hasChildren = false
        var insideType = false
        var suppressesNext = false
        var suppressed = false
        var entry: EditorDocumentOutline.Entry?
    }

    private struct ChildBlock {
        let parent: Node
        let hidden: Bool
        let opening: Int
    }

    private struct Quote {
        let marks: Int
        let hashes: Int
        let raw: Bool
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex?
        let stylesWords: Bool
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        private var node = Node()
        private var nesting: [ChildBlock] = []
        private var continuedLine = false
        private var limited = false
        var complete: Bool { !limited && nesting.isEmpty && !node.insideType && !node.suppressesNext }

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex?, stylesWords: Bool) {
            self.cursor = cursor
            self.lines = lines
            self.stylesWords = stylesWords
        }

        mutating func read() throws {
            if cursor.at(0, 0xfeff) { try cursor.advance() }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if Self.horizontal(unit) { try cursor.advance(); continue }
                if Self.newline(unit) {
                    try cursor.advance(unit == 13 && cursor.at(start + 1, 10) ? 2 : 1)
                    finishLine()
                    continue
                }
                if unit == 47 && cursor.at(start + 1, 47) {
                    while cursor.index < cursor.units.count && !Self.newline(cursor.units[cursor.index]) { try cursor.advance() }
                    try cursor.emit(start, .comment)
                    continue
                }
                if unit == 47 && cursor.at(start + 1, 42) {
                    try readComment()
                    try cursor.emit(start, .comment)
                    continue
                }
                if unit == 92 {
                    if continuedLine { limited = true }
                    continuedLine = true
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    continue
                }
                if continuedLine { limited = true; continuedLine = false }
                switch unit {
                case 47 where cursor.at(start + 1, 45):
                    if node.suppressesNext || node.insideType { limited = true }
                    node.suppressesNext = true
                    try cursor.advance(2)
                    try cursor.emit(start, .comment)
                case 123, 125, 40, 41, 59, 61, 91, 93, 47:
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    try handlePunctuation(unit, at: start)
                default: try readAtom()
                }
            }
        }

        private mutating func finishLine() {
            if continuedLine { continuedLine = false; return }
            if node.suppressesNext { return }
            if node.insideType { limited = true }
            node = Node()
        }

        private mutating func handlePunctuation(_ unit: UInt16, at offset: Int) throws {
            switch unit {
            case 40:
                if node.insideType { limited = true }
                node.insideType = true
            case 41:
                if !node.insideType { limited = true }
                node.insideType = false
            case 123:
                guard nesting.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                let disabled = node.suppressesNext
                let validChild = node.hasName && !node.insideType && (!node.hasChildren || disabled)
                if !validChild { limited = true }
                let hidden = !validChild || disabled || node.suppressed || nesting.last?.hidden == true
                if !disabled { node.hasChildren = true }
                node.suppressesNext = false
                nesting.append(.init(parent: node, hidden: hidden, opening: offset))
                node = Node()
            case 125:
                if node.insideType || node.suppressesNext { limited = true }
                guard let block = nesting.popLast() else { limited = true; node = Node(); return }
                node = block.parent
                if !block.hidden, let entry = node.entry, let start = lines?.location(at: block.opening)?.line,
                   let end = lines?.location(at: offset)?.line, start < end {
                    scopes.append(.init(entry: entry, end: cursor.index, contentStartsAfterLine: start, openingOffset: block.opening))
                }
            case 59:
                if node.suppressesNext || node.insideType { limited = true }
                node = Node()
            case 61:
                if !node.hasName || node.insideType { limited = true }
            default: limited = true
            }
        }

        private mutating func readAtom() throws {
            let start = cursor.index
            var title: Range<Int>?, style: TextSyntaxToken.Kind?
            if let quote = try openingQuote() {
                let inner = cursor.index
                if let end = try readQuote(quote), quote.marks == 1 { title = inner..<end }
                style = .string
            } else {
                try cursor.advance()
                while cursor.index < cursor.units.count {
                    let next = cursor.units[cursor.index]
                    guard !Self.horizontal(next), !Self.newline(next), !EditorKDLSyntax.delimiters.contains(next) else { break }
                    try cursor.advance()
                }
                let source = start..<cursor.index
                if source.count <= EditorDocumentOutline.maximumTitleUnits {
                    let word = String(decoding: cursor.units[source], as: UTF16.self)
                    let number = Self.numberShaped(word)
                    if EditorKDLSyntax.literals.contains(word) || EditorKDLSyntax.reserved.contains(word) { style = .literal }
                    else if number {
                        if Self.isNumber(word) { style = .number }
                    } else if word.first != "#", !word.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                        title = source
                    }
                }
            }

            let name = !node.hasName && !node.insideType
            if name {
                node.hasName = true
                node.suppressed = node.suppressesNext
                if title == nil { limited = true }
                if let title, !node.suppressed, nesting.last?.hidden != true { record(title) }
            }
            if stylesWords {
                if node.insideType && style == nil { style = .type }
                else if name && title != nil && style == nil { style = .function }
                else if title != nil && !node.insideType {
                    let next = try cursor.horizontalEnd(cursor.index)
                    if cursor.at(next, 61) { style = .property }
                }
            } else if style != .string { style = nil }
            if let style { try cursor.emit(start, style) }
            if !node.insideType { node.suppressesNext = false }
        }

        private mutating func record(_ title: Range<Int>) {
            guard let lines else { return }
            guard (1...EditorDocumentOutline.maximumTitleUnits).contains(title.count),
                  entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            let spelling = String(decoding: cursor.units[title], as: UTF16.self)
            guard spelling.unicodeScalars.allSatisfy({ !CharacterSet.newlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }),
                  let location = lines.location(at: title.lowerBound) else { limited = true; return }
            let entry = EditorDocumentOutline.Entry(title: spelling, line: location.line, offset: title.lowerBound,
                depth: nesting.count, kind: .element)
            node.entry = entry
            entries.append(entry)
        }

        private mutating func readComment() throws {
            try cursor.advance(2)
            var depth = 1
            while cursor.index < cursor.units.count {
                let at = cursor.index
                if cursor.at(at, 47) && cursor.at(at + 1, 42) {
                    guard depth < TextSyntax.maximumCommentNesting else { throw TextSyntaxResult.Fallback.commentNesting }
                    depth += 1
                    try cursor.advance(2)
                } else if cursor.at(at, 42) && cursor.at(at + 1, 47) {
                    depth -= 1
                    try cursor.advance(2)
                    if depth == 0 { return }
                } else { try cursor.advance() }
            }
            limited = true
        }

        private mutating func openingQuote() throws -> Quote? {
            let start = cursor.index
            let legacy = cursor.at(start, 114) && (cursor.at(start + 1, 34) || cursor.at(start + 1, 35))
            let marksStart = legacy ? start + 1 : start
            var quote = marksStart
            while cursor.at(quote, 35) {
                guard quote - marksStart < 16 else { throw TextSyntaxResult.Fallback.stringNesting }
                quote += 1
                try cursor.poll()
            }
            guard cursor.at(quote, 34) else { return nil }
            let hashes = quote - marksStart
            let width = !legacy && cursor.at(quote + 1, 34) && cursor.at(quote + 2, 34) ? 3 : 1
            try cursor.advance(quote - start + width)
            return .init(marks: width, hashes: hashes, raw: legacy || hashes > 0)
        }

        private mutating func readQuote(_ quote: Quote) throws -> Int? {
            while cursor.index < cursor.units.count {
                let at = cursor.index, unit = cursor.units[at]
                if unit == 34, (0..<quote.marks).allSatisfy({ cursor.at(at + $0, 34) }),
                   (0..<quote.hashes).allSatisfy({ cursor.at(at + quote.marks + $0, 35) }) {
                    try cursor.advance(quote.marks + quote.hashes)
                    return at
                }
                if quote.marks == 1 && Self.newline(unit) { break }
                if !quote.raw && unit == 92 {
                    try cursor.advance()
                    if cursor.index < cursor.units.count {
                        if Self.horizontal(cursor.units[cursor.index]) || Self.newline(cursor.units[cursor.index]) {
                            while cursor.index < cursor.units.count {
                                let next = cursor.units[cursor.index]
                                guard Self.horizontal(next) || Self.newline(next) else { break }
                                try cursor.advance()
                            }
                        } else { try cursor.advance() }
                    }
                } else { try cursor.advance() }
            }
            limited = true
            return nil
        }

        private static func horizontal(_ unit: UInt16) -> Bool {
            switch unit {
            case 9, 32, 0x00a0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000: true
            default: false
            }
        }
        private static func newline(_ unit: UInt16) -> Bool {
            (10...13).contains(unit) || unit == 0x0085 || unit == 0x2028 || unit == 0x2029
        }

        private static func numberShaped(_ word: String) -> Bool {
            let magnitude = word.first == "+" || word.first == "-" ? word.dropFirst() : word[...]
            let digits = magnitude.first == "." ? magnitude.dropFirst() : magnitude
            return digits.utf8.first.map { (48...57).contains($0) } == true
        }

        private static func isNumber(_ word: String) -> Bool {
            let compact = word.replacingOccurrences(of: "_", with: "")
            let body = compact.first == "+" || compact.first == "-" ? compact.dropFirst() : compact[...]
            if body.hasPrefix("0x"), body.count > 2 { return body.dropFirst(2).allSatisfy(\.isHexDigit) }
            if body.hasPrefix("0o"), body.count > 2 { return body.dropFirst(2).allSatisfy { ("0"..."7").contains($0) } }
            if body.hasPrefix("0b"), body.count > 2 { return body.dropFirst(2).allSatisfy { $0 == "0" || $0 == "1" } }
            return body.first?.isNumber == true && body.last?.isNumber == true && Double(compact) != nil
        }
    }
}
