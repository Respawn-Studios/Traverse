import Foundation

/// Resolve literal references to messages and enums declared in the open schema.
enum EditorProtobufReferences {
    static func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection = .references,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let incomplete = EditorDraftReferenceResult.unavailable("Traverse couldn’t check the complete Protocol Buffers draft.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return incomplete }
        let syntax = TextSyntax.color(draft, language: .protobuf, cancelled: cancelled)
        guard case .tokens(let syntaxTokens) = syntax else { return incomplete }
        return withoutActuallyEscaping(cancelled) { cancelled in
            guard let lexed = try? Tokens(draft, syntax: syntaxTokens, cancelled: cancelled) else { return incomplete }
            var schema = Schema(tokens: lexed, cancelled: cancelled)
            guard schema.read(lexed.values.indices, in: .file, path: []), !cancelled() else { return incomplete }
            return schema.find(at: caret, in: draft, toward: direction)
        }
    }

    private enum Element: Equatable {
        case word(String), integer, mark(UInt16), opaque
        var word: String? { if case .word(let value) = self { value } else { nil } }
    }

    private struct Token {
        let element: Element
        let span: Range<Int>
    }

    private enum Malformed: Error { case draft }

    private struct Tokens {
        let values: [Token]
        let ends: [Int: Int]

        init(_ draft: String, syntax: [TextSyntaxToken], cancelled: @escaping @Sendable () -> Bool) throws {
            var hidden = syntax.lazy.filter { $0.kind == .string || $0.kind == .comment }.makeIterator()
            var nextHidden = hidden.next()
            var scan = EditorLexicalCursor(Array(draft.utf16), cancelled: cancelled)
            let units = scan.units
            var values: [Token] = []
            var ends: [Int: Int] = [:]
            var stack: [(index: Int, expected: UInt16)] = []
            while scan.index < units.count {
                let start = scan.index, unit = units[start]
                let element: Element
                if let item = nextHidden, item.range.location == start {
                    let end = NSMaxRange(item.range)
                    nextHidden = hidden.next()
                    try scan.advance(end - start)
                    if item.kind == .comment {
                        if scan.at(start + 1, 42), !(end - start >= 4 && units[end - 2] == 42 && units[end - 1] == 47) {
                            throw Malformed.draft
                        }
                        continue
                    }
                    guard end - start >= 2, units[end - 1] == unit else { throw Malformed.draft }
                    var beforeQuote = end - 2
                    while beforeQuote > start && units[beforeQuote] == 92 {
                        beforeQuote -= 1
                        try scan.poll()
                    }
                    guard (end - 2 - beforeQuote).isMultiple(of: 2) else { throw Malformed.draft }
                    element = .opaque
                } else if EditorLexicalCursor.white(unit) || (start == 0 && unit == 0xfeff) {
                    try scan.advance()
                    continue
                } else if EditorLexicalCursor.asciiIdentifierContinuation(unit) {
                    try scan.advance()
                    while scan.index < units.count && EditorLexicalCursor.asciiIdentifierContinuation(units[scan.index]) {
                        try scan.advance()
                    }
                    guard scan.index - start <= EditorDocumentOutline.maximumTitleUnits else { throw Malformed.draft }
                    let literal = String(decoding: units[start..<scan.index], as: UTF16.self)
                    if EditorLexicalCursor.digit(unit) {
                        let radix = literal.hasPrefix("0x") || literal.hasPrefix("0X") ? 16 : literal.hasPrefix("0") ? 8 : 10
                        let digits = radix == 16 ? literal.dropFirst(2) : literal[...]
                        element = UInt64(digits, radix: radix).map { (1...536_870_911).contains($0) } == true ? .integer : .opaque
                    } else {
                        element = .word(literal)
                    }
                } else {
                    try scan.advance()
                    element = .mark(unit)
                    switch unit {
                    case 40, 91, 123:
                        guard stack.count < 64 else { throw Malformed.draft }
                        stack.append((values.count, unit == 40 ? 41 : unit == 91 ? 93 : 125))
                    case 41, 93, 125:
                        guard let open = stack.popLast(), open.expected == unit else { throw Malformed.draft }
                        ends[open.index] = values.count
                    default: break
                    }
                }
                guard values.count < TextSyntax.maximumTokens else { throw Malformed.draft }
                values.append(.init(element: element, span: start..<scan.index))
            }
            guard stack.isEmpty, !cancelled() else { throw Malformed.draft }
            self.values = values
            self.ends = ends
        }
    }

    private struct Name {
        let parts: [String]
        let tokens: Range<Int>
        let absolute: Bool
    }

    private struct Reader {
        var remaining: ArraySlice<Token>
        var current: Element? { remaining.first?.element }

        mutating func take(_ element: Element) -> Bool {
            guard current == element else { return false }
            remaining.removeFirst()
            return true
        }

        mutating func word() -> String? {
            guard let name = current?.word else { return nil }
            remaining.removeFirst()
            return name
        }

        mutating func name() -> Name? {
            let start = remaining.startIndex
            let absolute = take(.mark(46))
            guard let first = word() else { return nil }
            var parts = [first]
            while take(.mark(46)) {
                guard parts.count < 32, let component = word() else { return nil }
                parts.append(component)
            }
            return .init(parts: parts, tokens: start..<remaining.startIndex, absolute: absolute)
        }
    }

    private enum Scope { case file, message, oneof, service }
    private enum Kind { case message, enumeration, service }
    private struct Declaration {
        let name: Int
        let kind: Kind
    }
    private struct Use {
        let name: Name
        let path: [String]
        let messageOnly: Bool
    }

    private struct Schema {
        let tokens: Tokens
        let cancelled: @Sendable () -> Bool
        private(set) var package: [String]?
        private var hasImport = false
        private var hasOtherDeclarations = false
        private var declarations: [[String]: Declaration] = [:]
        private var uses: [Use] = []

        private static let scalars: Set<String> = ["double", "float", "int32", "int64", "uint32", "uint64",
            "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64", "bool", "string", "bytes"]

        mutating func read(_ body: Range<Int>, in scope: Scope, path: [String]) -> Bool {
            var start = body.lowerBound
            var index = start
            while index < body.upperBound {
                if cancelled() { return false }
                let element = tokens.values[index].element
                if element == .mark(59) {
                    guard statement(start..<index, in: scope, path: path) else { return false }
                    start = index + 1
                } else if element == .mark(123), let close = tokens.ends[index], close < body.upperBound {
                    guard block(start..<index, body: (index + 1)..<close, in: scope, path: path) else { return false }
                    index = close
                    start = close + 1
                } else if let close = tokens.ends[index], close < body.upperBound {
                    index = close
                }
                index += 1
            }
            return start == body.upperBound
        }

        private mutating func block(_ header: Range<Int>, body: Range<Int>, in scope: Scope, path: [String]) -> Bool {
            var reader = Reader(remaining: tokens.values[header])
            guard let command = reader.word() else { return false }
            if command == "option" { return true }
            if command == "rpc", scope == .service {
                return readRPC(&reader, path: path)
            }
            if command == "extend" || command == "group"
                || (["optional", "required", "repeated"].contains(command) && reader.current == .word("group")) {
                hasOtherDeclarations = true
                return true
            }
            let nameIndex = reader.remaining.startIndex
            guard let name = reader.word(), reader.remaining.isEmpty else { return false }
            if command == "oneof", scope == .message { return read(body, in: .oneof, path: path) }
            let kind: Kind
            switch (scope, command) {
            case (.file, "message"), (.message, "message"): kind = .message
            case (.file, "enum"), (.message, "enum"): kind = .enumeration
            case (.file, "service"): kind = .service
            default: return false
            }
            let child = path + [name]
            guard declarations.count < EditorDocumentOutline.maximumEntries, declarations[child] == nil else { return false }
            declarations[child] = .init(name: nameIndex, kind: kind)
            switch kind {
            case .message: return read(body, in: .message, path: child)
            case .service: return read(body, in: .service, path: child)
            case .enumeration: return true
            }
        }

        private mutating func statement(_ range: Range<Int>, in scope: Scope, path: [String]) -> Bool {
            guard !range.isEmpty else { return true }
            var reader = Reader(remaining: tokens.values[range])
            if scope == .file {
                if reader.take(.word("package")) {
                    guard package == nil, let name = reader.name(), !name.absolute, reader.remaining.isEmpty else { return false }
                    package = name.parts
                } else if reader.take(.word("import")) {
                    hasImport = true
                }
                return true
            }
            if scope == .service {
                return !reader.take(.word("rpc")) || readRPC(&reader, path: path)
            }
            if [Element.word("option"), .word("reserved"), .word("extensions")].contains(reader.current ?? .opaque) { return true }
            if scope == .message {
                if !reader.take(.word("optional")), !reader.take(.word("repeated")) { _ = reader.take(.word("required")) }
            }
            let isMap = scope == .message && reader.take(.word("map"))
            if isMap {
                guard reader.take(.mark(60)), reader.word() != nil, reader.take(.mark(44)) else { return false }
            }
            guard let type = reader.name(), !isMap || reader.take(.mark(62)),
                  reader.word() != nil, reader.take(.mark(61)), reader.take(.integer) else { return false }
            if !reader.remaining.isEmpty {
                let first = reader.remaining.startIndex
                guard reader.current == .mark(91), tokens.ends[first] == range.upperBound - 1 else { return false }
            }
            if type.absolute || type.parts.count > 1 || !Self.scalars.contains(type.parts[0]) {
                uses.append(.init(name: type, path: path, messageOnly: false))
            }
            return true
        }

        private mutating func readRPC(_ reader: inout Reader, path: [String]) -> Bool {
            func parameter(_ reader: inout Reader) -> Name? {
                guard reader.take(.mark(40)) else { return nil }
                if reader.remaining.dropFirst().first?.element != .mark(41) { _ = reader.take(.word("stream")) }
                guard let name = reader.name(), reader.take(.mark(41)) else { return nil }
                return name
            }
            guard reader.word() != nil, let input = parameter(&reader), reader.take(.word("returns")),
                  let output = parameter(&reader), reader.remaining.isEmpty else { return false }
            uses.append(.init(name: input, path: path, messageOnly: true))
            uses.append(.init(name: output, path: path, messageOnly: true))
            return true
        }

        func find(at caret: Int, in draft: String, toward direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
            let package = package ?? []
            let symbols = Dictionary(uniqueKeysWithValues: declarations.map { (package + $0.key, $0.value) })
            let packages = Set(package.indices.map { Array(package.prefix($0 + 1)) })
            func target(of use: Use) -> [String]? {
                func valid(_ key: [String]) -> [String]? {
                    guard let symbol = symbols[key], symbol.kind != .service,
                          !use.messageOnly || symbol.kind == .message else { return nil }
                    return key
                }
                if use.name.absolute { return valid(use.name.parts) }
                guard !hasImport, !hasOtherDeclarations else { return nil }
                let origin = package + use.path
                for depth in stride(from: origin.count, through: 0, by: -1) {
                    let base = Array(origin.prefix(depth))
                    let first = base + [use.name.parts[0]]
                    if symbols[first] != nil || packages.contains(first) { return valid(base + use.name.parts) }
                }
                return nil
            }
            func selected(_ name: Name) -> Bool {
                name.tokens.contains { tokens.values[$0].span.contains(caret) }
            }
            let selectedDeclaration = symbols.first { $0.value.kind != .service && tokens.values[$0.value.name].span.contains(caret) }?.key
            let selectedUse = uses.first { selected($0.name) }
            guard let key = selectedDeclaration ?? selectedUse.flatMap(target(of:)), let symbol = symbols[key] else {
                if let selectedUse, !selectedUse.name.absolute && (hasImport || hasOtherDeclarations) {
                    return .unavailable("Use an absolute type name to check a reference when the draft imports or extends other types.")
                }
                return .unavailable("Place the insertion point on a message, enum, or reference declared in this draft.")
            }
            let name = "." + key.joined(separator: ".")
            if direction == .target {
                let span = tokens.values[symbol.name].span
                return .locations([.init(location: span.lowerBound, length: span.count)], named: name, in: draft)
            }
            var ranges: [NSRange] = []
            for use in uses {
                if cancelled() { return .unavailable("") }
                guard target(of: use) == key else { continue }
                let first = tokens.values[use.name.tokens.lowerBound].span
                let last = tokens.values[use.name.tokens.upperBound - 1].span
                ranges.append(.init(location: first.lowerBound, length: last.upperBound - first.lowerBound))
                if ranges.count > EditorDraftReferenceResult.maximumMatches { break }
            }
            guard !ranges.isEmpty else { return .unavailable("This type has no checked references in the draft.") }
            return .locations(ranges, named: name, in: draft)
        }
    }
}
