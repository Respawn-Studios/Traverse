import Foundation

/// The reader covers source boundaries needed for coloring and outline.
/// Every dispatch form is handled as text.
enum EditorClojureSyntax {
    private typealias Entry = EditorDocumentOutline.Entry
    private enum Stop: Error { case incomplete, depthLimit, outlineLimit }
    private enum Form {
        case atom(Range<Int>), string(Range<Int>), other
        var keyRange: Range<Int>? {
            switch self { case .atom(let range), .string(let range): range; case .other: nil }
        }
    }

    private static let declarations: [String: Entry.Kind] = [
        "ns": .heading, "def": .property, "defonce": .property,
        "defn": .function, "defn-": .function, "defmacro": .function, "defmulti": .function,
        "defprotocol": .type, "defrecord": .type, "deftype": .type, "definterface": .type
    ]
    private static let keywords: Set<String> = ["if", "do", "let", "fn", "loop", "recur", "throw", "try", "catch", "finally",
        "quote", "var", "new", "set!", "deftype*", "case", "cond", "when", "when-let", "if-let", "binding", "letfn"]
    private static let literals: Set<String> = ["nil", "true", "false", "##Inf", "##-Inf", "##NaN"]

    static func color(_ units: [UInt16], language: TextSyntaxLanguage, stylesWords: Bool,
                      cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { stop in
            var reader = Reader(cursor: .init(units, cancelled: stop), edn: language == .edn, stylesWords: stylesWords)
            do { try reader.scan(emitting: true) }
            catch let issue as EditorLexicalStop { return issue.result }
            catch Stop.depthLimit { return .plain(.tokenBudget) }
            catch {} // The tokens before an incomplete form still color the draft.
            return reader.cursor.finish()
        }
    }

    static func outline(_ text: String, language: TextSyntaxLanguage, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        guard text.utf16.count <= 131_072 else { return .init(availability: .limited, entries: []) }
        return withoutActuallyEscaping(cancelled) { stop in
            var reader = Reader(cursor: .init(Array(text.utf16), cancelled: stop), edn: language == .edn,
                                stylesWords: false, lines: lines)
            do {
                try reader.scan(emitting: false)
                return .init(availability: .ready, entries: reader.entries, scopes: reader.scopes)
            } catch EditorLexicalStop.cancelled {
                return .init(availability: .limited, entries: [])
            } catch {
                return .init(availability: .limited, entries: reader.entries, scopes: reader.scopes)
            }
        }
    }

    private struct Reader {
        var cursor: EditorLexicalCursor
        let edn: Bool
        let stylesWords: Bool
        var lines: EditorLineIndex? = nil
        var entries: [Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []

        mutating func scan(emitting: Bool) throws {
            while true {
                try ignored(depth: 0, emitting: emitting)
                if cursor.index == cursor.units.count { break }
                _ = try form(depth: 0, emitting: emitting)
            }
            if cursor.cancelled() { throw EditorLexicalStop.cancelled }
        }

        private static func closer(_ unit: UInt16) -> UInt16? {
            switch unit { case 40: 41; case 91: 93; case 123: 125; default: nil }
        }

        private static func stopsAtom(_ unit: UInt16) -> Bool {
            switch unit {
            case 34, 40, 41, 44, 59, 64, 91, 92, 93, 94, 96, 123, 125, 126: true
            default: EditorLexicalCursor.white(unit)
            }
        }

        private mutating func ignored(depth: Int, emitting: Bool) throws {
            guard depth <= 64 else { throw Stop.depthLimit }
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if EditorLexicalCursor.white(unit) || unit == 44 {
                    try cursor.advance()
                } else if unit == 59 || start == 0 && unit == 35 && cursor.at(1, 33) {
                    while cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                        try cursor.advance()
                    }
                    if emitting { try cursor.emit(start, .comment) }
                } else if unit == 35, cursor.at(start + 1, 95) {
                    try cursor.advance(2)
                    do { _ = try form(depth: depth + 1, emitting: false) }
                    catch Stop.incomplete {
                        if emitting { try cursor.emit(start, .comment) }
                        throw Stop.incomplete
                    }
                    if emitting { try cursor.emit(start, .comment) }
                } else { break }
            }
        }

        private mutating func form(depth: Int, emitting: Bool) throws -> Form {
            try ignored(depth: depth, emitting: emitting)
            let start = cursor.index
            guard start < cursor.units.count else { throw Stop.incomplete }
            let unit = cursor.units[start]
            if let close = Self.closer(unit) {
                try collection(closing: close, depth: depth, emitting: emitting)
                return .other
            }
            switch unit {
            case 41, 93, 125: throw Stop.incomplete
            case 34: return try string(start: start, emitting: emitting)
            case 92:
                guard start + 1 < cursor.units.count else { throw Stop.incomplete }
                let first = cursor.units[start + 1]
                try cursor.advance(2)
                if (0xd800...0xdbff).contains(first), cursor.index < cursor.units.count,
                   (0xdc00...0xdfff).contains(cursor.units[cursor.index]) { try cursor.advance() }
                if !Self.stopsAtom(first) { try restOfAtom() }
                if emitting { try cursor.emit(start, .string) }
            case 94:
                try cursor.advance()
                if emitting { try cursor.emit(start, .keyword) }
                _ = try form(depth: depth + 1, emitting: emitting)
                return try form(depth: depth + 1, emitting: emitting)
            case 39, 64, 96, 126:
                try cursor.advance(unit == 126 && cursor.at(start + 1, 64) ? 2 : 1)
                if emitting { try cursor.emit(start, .keyword) }
                _ = try form(depth: depth + 1, emitting: emitting)
            case 35 where !cursor.at(start + 1, 35):
                return try dispatch(start: start, depth: depth, emitting: emitting)
            default:
                try cursor.advance()
                try restOfAtom()
                let range = start..<cursor.index
                if emitting && stylesWords && range.count <= 256 {
                    let text = spelling(range)
                    if text.hasPrefix(":") && range.count > 1 { try cursor.emit(start, .property) }
                    else if literals.contains(text) { try cursor.emit(start, .literal) }
                    else if !edn && (keywords.contains(text) || declarations[text] != nil) { try cursor.emit(start, .keyword) }
                    else {
                        let end = cursor.index - (text.hasSuffix("N") || text.hasSuffix("M") ? 1 : 0)
                        if try cursor.decimal(start, end) { try cursor.emit(start, .number) }
                    }
                }
                return .atom(range)
            }
            return .other
        }

        private mutating func dispatch(start: Int, depth: Int, emitting: Bool) throws -> Form {
            try cursor.advance()
            if cursor.at(cursor.index, 34) { _ = try string(start: start, emitting: emitting); return .other }
            if cursor.at(cursor.index, 123) || cursor.at(cursor.index, 40) {
                if emitting { try cursor.emit(start, .keyword) }
            } else {
                try restOfAtom()
                if emitting { try cursor.emit(start, .keyword) }
            }
            _ = try form(depth: depth + 1, emitting: emitting)
            return .other
        }

        private mutating func restOfAtom() throws {
            while cursor.index < cursor.units.count, !Self.stopsAtom(cursor.units[cursor.index]) {
                try cursor.advance()
            }
        }

        private mutating func string(start: Int, emitting: Bool) throws -> Form {
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                try cursor.advance()
                if unit == 34 {
                    if emitting { try cursor.emit(start, .string) }
                    return .string(start..<cursor.index)
                }
                if unit == 92, cursor.index < cursor.units.count { try cursor.advance() }
            }
            if emitting { try cursor.emit(start, .string) }
            throw Stop.incomplete
        }

        private mutating func collection(closing: UInt16, depth: Int, emitting: Bool) throws {
            let start = cursor.index
            try cursor.advance()
            if emitting { try cursor.emit(start, .punctuation) }
            let mapKeys = depth == 0 && edn && closing == 125 && lines != nil
            let declaration = depth == 0 && !edn && closing == 41 && lines != nil
            var index = 0, head: String?, symbol: Range<Int>?, key: Range<Int>?
            while true {
                try ignored(depth: depth + 1, emitting: emitting)
                if cursor.at(cursor.index, closing) {
                    let end = cursor.index
                    try cursor.advance()
                    if emitting { try cursor.emit(end, .punctuation) }
                    if mapKeys && !index.isMultiple(of: 2) { throw Stop.incomplete }
                    if let head, let symbol, let kind = declarations[head] {
                        try append(symbol, kind: kind, opening: start, end: cursor.index)
                    }
                    return
                }
                let next = try form(depth: depth + 1, emitting: emitting)
                if declaration, case .atom(let range) = next, range.count <= 256 {
                    if index == 0 { head = spelling(range) }
                    else if index == 1, let first = cursor.units[range].first, first != 58, !EditorLexicalCursor.digit(first),
                            !literals.contains(spelling(range)) { symbol = range }
                }
                if mapKeys {
                    if index.isMultiple(of: 2) { key = next.keyRange }
                    else if let key, key.count <= 256 { try append(key, kind: .property) }
                }
                index += 1
            }
        }

        private func spelling(_ range: Range<Int>) -> String { String(decoding: cursor.units[range], as: UTF16.self) }

        private mutating func append(_ range: Range<Int>, kind: Entry.Kind, opening: Int? = nil, end: Int? = nil) throws {
            guard entries.count < EditorDocumentOutline.maximumEntries else { throw Stop.outlineLimit }
            guard let location = lines?.location(at: range.lowerBound) else { return }
            let entry = Entry(title: spelling(range), line: location.line, offset: range.lowerBound, depth: 0, kind: kind)
            entries.append(entry)
            if let opening, let end { scopes.append(.init(entry: entry, end: end, openingOffset: opening)) }
        }
    }
}
