import Foundation

/// Free source form, with statement-level declarations and checked end markers.
enum EditorFortranSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let types: Set<String> = ["character", "class", "complex", "double", "integer", "logical", "real", "type"]
    private static let modifiers: Set<String> = ["elemental", "impure", "module", "non_recursive", "pure", "recursive"]
    private static let keywords: Set<String> = [
        "abstract", "allocate", "allocatable", "associate", "backspace", "bind", "block", "call", "case", "close", "common",
        "contains", "continue", "cycle", "data", "deallocate", "dimension", "do", "else", "elseif", "end", "entry", "equivalence",
        "error", "exit", "extends", "external", "final", "forall", "format", "function", "generic", "goto", "if", "implicit", "import",
        "include", "inquire", "intent", "interface", "intrinsic", "none", "nullify", "only", "open", "optional", "parameter", "pointer",
        "precision", "print", "private", "procedure", "program", "protected", "public", "read", "result", "return", "rewind", "save",
        "select", "stop", "submodule", "subroutine", "target", "then", "use", "value", "volatile", "wait", "where", "while", "write",
    ]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).0
    }

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
    }

    static func callParameters(in text: String, at caret: Int, includeArgumentTemplate: Bool,
                               cancelled: @escaping @Sendable () -> Bool)
        -> EditorCallParameterQuery.Result? {
        guard !cancelled() else { return nil }
        var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), lines: .init(text), stylesWords: false)
        scanner.callCaret = caret
        guard (try? scanner.read()) != nil, !cancelled(), !scanner.limited, scanner.blocks.isEmpty else { return nil }
        return scanner.callParameters(templateSource: includeArgumentTemplate ? (text as NSString) : nil)
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool,
                             cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        guard !cancelled() else { return (.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var scanner = Scanner(cursor: .init(units, cancelled: check), lines: lines, stylesWords: stylesWords)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, limited) }
                return (syntax, .init(availability: scanner.limited || !scanner.blocks.isEmpty ? .limited : .ready,
                                     entries: scanner.entries, scopes: scanner.scopes.sorted { $0.entry.offset < $1.entry.offset }))
            } catch let stop as EditorLexicalStop { return (stop.result, limited) }
            catch { return (.plain(.cancelled), limited) }
        }
    }

    private enum Form: String {
        case program, module, submodule, subroutine, function, procedure, type, interface

        var kind: EditorDocumentOutline.Entry.Kind {
            switch self {
            case .program, .module, .submodule: .heading
            case .function, .subroutine, .procedure: .function
            case .type, .interface: .type
            }
        }
    }

    private struct Part {
        var word: String? = nil
        var symbol: UInt16? = nil
        var label = false
        let span: Range<Int>
    }

    private struct Block {
        let form: Form
        let name: String?
        let entry: EditorDocumentOutline.Entry
        let headerLine: Int
        var containsProcedures = false
        var dummyNames: Set<String> = []
    }

    private struct ArgumentList {
        let open: Int
        let close: Int
        let commas: [Int]
        let values: [ArraySlice<Part>]

        init?(_ parts: ArraySlice<Part>) {
            guard parts.count >= 2, let first = parts.first, let last = parts.last,
                  first.symbol == 40, last.symbol == 41 else { return nil }
            let body = parts.dropFirst().dropLast()
            var closing: [UInt16] = [], commas: [Int] = [], values: [ArraySlice<Part>] = []
            var start = body.startIndex
            for index in body.indices {
                switch body[index].symbol {
                case 40: closing.append(41)
                case 91: closing.append(93)
                case 41, 93:
                    guard closing.popLast() == body[index].symbol else { return nil }
                case 44 where closing.isEmpty:
                    guard start < index, commas.count < 31 else { return nil }
                    values.append(body[start..<index])
                    commas.append(body[index].span.lowerBound)
                    start = index + 1
                default: break
                }
            }
            guard closing.isEmpty, body.isEmpty || start < body.endIndex else { return nil }
            if !body.isEmpty { values.append(body[start...]) }
            self.open = first.span.lowerBound
            self.close = last.span.lowerBound
            self.commas = commas
            self.values = values
        }

        func binding(to names: [String]) -> [Int]? {
            var byName = false, selected: [Int] = []
            for value in values {
                let equals = value.dropFirst().first
                let after = value.dropFirst(2).first
                let index: Int?
                if let label = value.first?.word, let equals, equals.symbol == 61,
                   after?.symbol != 61 || after?.span.lowerBound != equals.span.upperBound {
                    guard after != nil, after?.symbol != 62 else { return nil }
                    byName = true
                    index = names.firstIndex(of: label)
                } else {
                    guard !byName, value.first?.symbol != 42 else { return nil }
                    index = selected.count < names.count ? selected.count : nil
                }
                guard let index, !selected.contains(index) else { return nil }
                selected.append(index)
            }
            return selected
        }
    }

    private struct DirectCall {
        let name: String
        let spelling: String
        let owner: Int
        let enclosing: Int?
        let arguments: ArgumentList
    }

    private struct Routine {
        let name: String
        let owner: Int
        let labels: [String]?
        let entry: EditorDocumentOutline.Entry
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex?
        let stylesWords: Bool
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = [], blocks: [Block] = []
        var limited = false
        var callCaret: Int?
        private var currentCall: DirectCall?
        private var routines: [Routine] = []
        private var externalBindings: Set<Int> = []
        private var parts: [Part] = [], oversized = false
        private var startsLine = true, trailingAmpersand = false, continuing = false

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex?, stylesWords: Bool) {
            self.cursor = cursor
            self.lines = lines
            self.stylesWords = stylesWords
        }

        mutating func read() throws {
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if unit == 10 || unit == 13 {
                    if !startsLine {
                        continuing = trailingAmpersand
                        if !continuing { finishStatement() }
                    }
                    startsLine = true
                    trailingAmpersand = false
                    try cursor.advance(unit == 13 && cursor.at(start + 1, 10) ? 2 : 1)
                    continue
                }
                if EditorLexicalCursor.white(unit) { try cursor.advance(); continue }
                if unit == 33 || unit == 35 && startsLine {
                    try cursor.consumeLineComment()
                    try cursor.emit(start, .comment)
                    continue
                }
                if unit == 38 {
                    trailingAmpersand = !startsLine || !continuing
                    startsLine = false
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                    continue
                }
                startsLine = false
                trailingAmpersand = false
                if unit == 59 {
                    finishStatement()
                    try cursor.advance()
                    try cursor.emit(start, .punctuation)
                } else if unit == 39 || unit == 34 {
                    if try !readQuoted(unit) { limited = true }
                    try cursor.emit(start, .string)
                    append(.init(span: start..<cursor.index))
                } else if unit == 46, try readDottedWord(at: start) {
                    append(.init(span: start..<cursor.index))
                } else if EditorLexicalCursor.digit(unit) || unit == 46 && digit(at: start + 1) {
                    let decimal = try readNumber()
                    if stylesWords { try cursor.emit(start, .number) }
                    append(.init(label: decimal && cursor.index - start <= 5, span: start..<cursor.index))
                } else if EditorLexicalCursor.asciiIdentifierStart(unit) {
                    try readWord(at: start)
                } else {
                    try cursor.advance()
                    if [40, 41, 42, 43, 44, 45, 46, 47, 58, 60, 61, 62, 91, 93, 95].contains(unit) {
                        try cursor.emit(start, .punctuation)
                    }
                    append(.init(symbol: unit, span: start..<cursor.index))
                }
            }
            if !trailingAmpersand && !(continuing && startsLine) { finishStatement() }
            else if !parts.isEmpty { limited = true }
        }

        private mutating func append(_ part: Part) {
            guard lines != nil, !oversized else { return }
            if parts.count == 160 { oversized = true }
            else { parts.append(part) }
        }

        private mutating func readWord(at start: Int) throws {
            repeat { try cursor.advance() }
            while cursor.index < cursor.units.count && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index])
            let word = cursor.index - start <= 63 ? String(decoding: cursor.units[start..<cursor.index], as: UTF16.self).lowercased() : nil
            if stylesWords, let word {
                if types.contains(word) { try cursor.emit(start, .type) }
                else if keywords.contains(word) || modifiers.contains(word) || (word.hasPrefix("end") && Form(rawValue: String(word.dropFirst(3))) != nil) {
                    try cursor.emit(start, .keyword)
                }
            }
            append(.init(word: cursor.units[start] == 95 ? nil : word, span: start..<cursor.index))
        }

        private func digit(at index: Int) -> Bool {
            index < cursor.units.count && EditorLexicalCursor.digit(cursor.units[index])
        }

        private mutating func readNumber() throws -> Bool {
            let start = cursor.index
            while digit(at: cursor.index) { try cursor.advance() }
            var decimal = cursor.index > start
            if cursor.at(cursor.index, 46), digit(at: cursor.index + 1) || !hasDottedWord(at: cursor.index) {
                decimal = false
                try cursor.advance()
                while digit(at: cursor.index) { try cursor.advance() }
            }
            if cursor.index < cursor.units.count, [69, 68, 81, 101, 100, 113].contains(cursor.units[cursor.index]) {
                var digits = cursor.index + 1
                if cursor.at(digits, 43) || cursor.at(digits, 45) { digits += 1 }
                if digit(at: digits) {
                    decimal = false
                    try cursor.advance(digits - cursor.index)
                    while digit(at: cursor.index) { try cursor.advance() }
                }
            }
            if cursor.at(cursor.index, 95), cursor.index + 1 < cursor.units.count,
               EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index + 1]) {
                decimal = false
                repeat { try cursor.advance() }
                while cursor.index < cursor.units.count && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index])
            }
            return decimal
        }

        private func dottedWordEnd(at start: Int) -> Int? {
            var end = start + 1
            while end < cursor.units.count && end - start <= 63,
                  EditorLexicalCursor.asciiIdentifierStart(cursor.units[end]), cursor.units[end] != 95 { end += 1 }
            return end > start + 1 && cursor.at(end, 46) ? end : nil
        }

        private func hasDottedWord(at start: Int) -> Bool { dottedWordEnd(at: start) != nil }

        private mutating func readDottedWord(at start: Int) throws -> Bool {
            guard let end = dottedWordEnd(at: start) else { return false }
            let word = String(decoding: cursor.units[(start + 1)..<end], as: UTF16.self).lowercased()
            try cursor.advance(end + 1 - start)
            if stylesWords { try cursor.emit(start, word == "true" || word == "false" ? .literal : .punctuation) }
            return true
        }

        private mutating func readQuoted(_ quote: UInt16) throws -> Bool {
            try cursor.advance()
            var lastContent: UInt16 = 0
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                if unit == quote {
                    try cursor.advance()
                    guard cursor.at(cursor.index, quote) else { return true }
                    lastContent = quote
                } else if unit == 10 || unit == 13 {
                    guard lastContent == 38, let marker = try nextStringContinuation() else { return false }
                    try cursor.advance(marker + 1 - cursor.index)
                    lastContent = 0
                    continue
                } else if !EditorLexicalCursor.horizontal(unit) { lastContent = unit }
                try cursor.advance()
            }
            return false
        }

        private mutating func nextStringContinuation() throws -> Int? {
            var end = cursor.index
            while cursor.at(end, 10) || cursor.at(end, 13) {
                try cursor.poll()
                end = try cursor.horizontalEnd(end + (cursor.at(end, 13) && cursor.at(end + 1, 10) ? 2 : 1))
                if cursor.at(end, 33) {
                    while end < cursor.units.count && !cursor.at(end, 10) && !cursor.at(end, 13) { end += 1; try cursor.poll() }
                }
            }
            return cursor.at(end, 38) ? end : nil
        }

        private mutating func finishStatement() {
            defer { parts.removeAll(keepingCapacity: true); oversized = false }
            guard !oversized, let lines, let first = parts.first, let last = parts.last else { return }
            let tokens = first.label ? parts.dropFirst() : parts[...]
            guard let head = tokens.first, let keyword = head.word else { return }
            let suffix = tokens.dropFirst()
            if callCaret != nil { inspectStatement(keyword, suffix: suffix) }
            if keyword == "end" || keyword.hasPrefix("end") && Form(rawValue: String(keyword.dropFirst(3))) != nil {
                close(tokens, at: head.span.lowerBound, lines: lines)
                return
            }
            guard let (form, name) = opening(keyword, in: tokens, after: suffix),
                  let position = lines.location(at: head.span.lowerBound), let end = lines.location(at: last.span.upperBound - 1) else { return }
            guard entries.count < EditorDocumentOutline.maximumEntries, blocks.count < 128 else { limited = true; return }
            let title = name.map { String(decoding: cursor.units[$0.span], as: UTF16.self) } ?? "Interface"
            let entry = EditorDocumentOutline.Entry(title: title, line: position.line,
                offset: name?.span.lowerBound ?? head.span.lowerBound, depth: blocks.count, kind: form.kind)
            var block = Block(form: form, name: name?.word, entry: entry, headerLine: end.line)
            if callCaret != nil, let name, let word = name.word, let nameIndex = tokens.firstIndex(where: { $0.span == name.span }) {
                let tail = tokens[(nameIndex + 1)...]
                let labels = form == .subroutine || form == .function ? dummyArguments(tail) : nil
                block.dummyNames = Set(labels?.map { $0.lowercased() } ?? [])
                if labels == nil, form == .function || form == .subroutine { externalBindings.insert(entry.offset) }
                if let owner = blocks.last, owner.containsProcedures {
                    routines.append(.init(name: word, owner: owner.entry.offset, labels: form == .subroutine ? labels : nil, entry: entry))
                }
            }
            entries.append(entry)
            blocks.append(block)
        }

        private mutating func inspectStatement(_ keyword: String, suffix: ArraySlice<Part>) {
            guard let owner = blocks.last, !blocks.contains(where: { $0.form == .interface || $0.form == .type }) else { return }
            if keyword == "contains", suffix.isEmpty, let last = blocks.indices.last {
                blocks[last].containsProcedures = true
            }
            if ["use", "import", "external", "intrinsic", "procedure", "entry"].contains(keyword) {
                externalBindings.insert(owner.entry.offset)
            }
            guard keyword == "call", !owner.containsProcedures, let name = suffix.first, let word = name.word,
                  !owner.dummyNames.contains(word),
                  let caret = callCaret, let arguments = ArgumentList(suffix.dropFirst()),
                  caret > arguments.open, caret <= arguments.close else { return }
            let parent = blocks.dropLast().last.flatMap { $0.containsProcedures ? $0.entry.offset : nil }
            currentCall = .init(name: word, spelling: String(decoding: cursor.units[name.span], as: UTF16.self),
                                owner: owner.entry.offset, enclosing: parent, arguments: arguments)
        }

        private func dummyArguments(_ parts: ArraySlice<Part>) -> [String]? {
            if parts.isEmpty { return [] }
            guard let arguments = ArgumentList(parts) else { return nil }
            var labels: [String] = []
            for value in arguments.values {
                guard value.count == 1, let part = value.first, let label = part.word,
                      !labels.contains(where: { $0.lowercased() == label }) else { return nil }
                labels.append(String(decoding: cursor.units[part.span], as: UTF16.self))
            }
            return labels
        }

        func callParameters(templateSource: NSString?) -> EditorCallParameterQuery.Result? {
            guard let call = currentCall, let caret = callCaret else { return nil }
            var matching = routines.filter { $0.name == call.name && $0.owner == call.owner }
            if matching.isEmpty, !externalBindings.contains(call.owner), let parent = call.enclosing {
                matching = routines.filter { $0.name == call.name && $0.owner == parent }
            }
            guard matching.count == 1, let routine = matching.first, let labels = routine.labels,
                  let binding = call.arguments.binding(to: labels.map { $0.lowercased() }) else { return nil }
            let index = call.arguments.commas.prefix(while: { $0 < caret }).count
            let parameter = binding.indices.contains(index) ? labels[binding[index]] : nil
            let empty: NSRange?, template: EditorArgumentTemplate?
            if let templateSource {
                guard routine.owner == call.owner, !externalBindings.contains(call.owner), call.arguments.values.isEmpty,
                      let interior = EditorArgumentTemplate.emptyInterior(at: caret, in: templateSource),
                      interior.location == call.arguments.open + 1, NSMaxRange(interior) == call.arguments.close,
                      let proposed = EditorArgumentTemplate(fortran: labels) else { return nil }
                empty = interior
                template = proposed
            } else {
                empty = nil
                template = nil
            }
            let candidate = EditorCallParameterQuery.Candidate(signature: "\(routine.entry.title)(\(labels.joined(separator: ", ")))",
                parameter: parameter, entry: routine.entry, argumentTemplate: template)
            return .init(name: call.spelling, argument: parameter == nil ? nil : index + 1, candidates: [candidate],
                         hasMore: false, emptyArguments: empty)
        }

        private func opening(_ keyword: String, in tokens: ArraySlice<Part>, after suffix: ArraySlice<Part>) -> (Form, Part?)? {
            switch keyword {
            case "program", "module":
                if suffix.count == 1, let name = suffix.first, let word = name.word,
                   !["procedure", "subroutine", "function"].contains(word), let form = Form(rawValue: keyword) {
                    return (form, name)
                }
                if keyword == "module", blocks.last?.form == .submodule, suffix.count == 2,
                   suffix.first?.word == "procedure", let name = suffix.last, name.word != nil { return (.procedure, name) }
            case "submodule":
                guard suffix.first?.symbol == 40, let end = suffix.firstIndex(where: { $0.symbol == 41 }),
                      end + 2 == suffix.endIndex, suffix[end + 1].word != nil else { return nil }
                return (.submodule, suffix[end + 1])
            case "type" where suffix.first?.symbol != 40:
                if let name = suffix.first, name.word != nil, suffix.count == 1 { return (.type, name) }
                if let colon = suffix.firstIndex(where: { $0.symbol == 58 }), colon + 2 < suffix.endIndex,
                   suffix[colon + 1].symbol == 58, suffix[colon + 2].word != nil, [nil, 44, 58].contains(suffix.first?.symbol) {
                    let remaining = suffix[(colon + 2)...]
                    if remaining.count == 1 || remaining.dropFirst().first?.symbol == 40 && remaining.last?.symbol == 41 {
                        return (.type, remaining.first)
                    }
                }
            case "abstract" where suffix.count == 1 && suffix.first?.word == "interface": return (.interface, nil)
            case "interface" where suffix.isEmpty || suffix.count == 1 && suffix.first?.word != nil: return (.interface, suffix.first)
            default: break
            }
            return procedure(in: tokens)
        }

        private func procedure(in tokens: ArraySlice<Part>) -> (Form, Part)? {
            var index = tokens.startIndex, hasType = false
            while index < tokens.endIndex, let word = tokens[index].word {
                index += 1
                if word == "function" || word == "subroutine" {
                    guard index < tokens.endIndex, tokens[index].word != nil,
                          let kind = Form(rawValue: word), !hasType || kind == .function else { return nil }
                    let rest = tokens.dropFirst(index - tokens.startIndex + 1)
                    guard kind == .subroutine && rest.isEmpty || rest.first?.symbol == 40,
                          !rest.contains(where: { $0.symbol == 61 }) else { return nil }
                    return (kind, tokens[index])
                }
                if modifiers.contains(word) { continue }
                guard types.contains(word), !hasType else { return nil }
                hasType = true
                if word == "double" {
                    guard index < tokens.endIndex, tokens[index].word == "precision" || tokens[index].word == "complex" else { return nil }
                    index += 1
                }
                if index < tokens.endIndex, tokens[index].symbol == 40 {
                    var depth = 1
                    index += 1
                    while depth > 0, index < tokens.endIndex {
                        if tokens[index].symbol == 40 { depth += 1 }
                        if tokens[index].symbol == 41 { depth -= 1 }
                        index += 1
                    }
                    if depth != 0 { return nil }
                }
            }
            return nil
        }

        private mutating func close(_ tokens: ArraySlice<Part>, at offset: Int, lines: EditorLineIndex) {
            guard let block = blocks.last, let word = tokens.first?.word else { return }
            let rest = tokens.dropFirst()
            if word == "end" && rest.isEmpty {
                guard [.program, .module, .submodule, .subroutine, .function].contains(block.form) else { return }
            } else {
                let kind = word == "end" ? rest.first?.word : String(word.dropFirst(3))
                guard let kind, let form = Form(rawValue: kind) else { return }
                let name = word == "end" ? rest.dropFirst() : rest
                guard name.count <= 1, name.isEmpty || name.first?.word != nil else { return }
                guard form == block.form, name.isEmpty || name.first?.word == block.name else { limited = true; return }
            }
            blocks.removeLast()
            if let close = lines.location(at: offset), close.line > block.headerLine {
                scopes.append(.init(entry: block.entry, end: offset, contentStartsAfterLine: block.headerLine))
            }
        }
    }
}
