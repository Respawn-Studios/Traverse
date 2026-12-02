import Foundation

/// YAML lexical hints and source navigation. No tag construction, merge
/// processing, interpolation or external-resource loading.
enum EditorYAMLSyntax {
    private struct Block {
        let base: Int
        var contentIndent: Int?
    }
    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&cursor) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    static func anchor(forAlias index: Int, in source: NSString, tokens: [TextSyntaxToken]) -> NSRange? {
        anchorIndex(forAlias: index, in: source, tokens: tokens).map { tokens[$0].range }
    }

    private static func anchorIndex(forAlias index: Int, in source: NSString, tokens: [TextSyntaxToken]) -> Int? {
        guard tokens.indices.contains(index), tokens[index].kind == .yamlAlias else { return nil }
        let alias = tokens[index].range
        let name = referenceName(alias, in: source)
        for previous in tokens.indices.prefix(index).reversed() {
            let token = tokens[previous]
            if token.kind == .keyword { break }  // YAML document marker.
            guard token.kind == .yamlAnchor, token.range.length == alias.length else { continue }
            if referenceName(token.range, in: source).utf16.elementsEqual(name.utf16) { return previous }
        }
        return nil
    }

    struct AliasQuery: Sendable {
        let text: String
        let tokens: [TextSyntaxToken]
        let reference: Int

        struct Match: Equatable, Sendable {
            let offset: Int
            let line: Int
            let label: String
        }

        struct Result: Sendable {
            let matches: [Match]
            let overflow: Bool
        }

        func results(cancelled: () -> Bool) -> Result? {
            guard tokens.indices.contains(reference), !cancelled() else { return nil }
            let source = text as NSString
            let anchor = tokens[reference].kind == .yamlAnchor ? reference
                : EditorYAMLSyntax.anchorIndex(forAlias: reference, in: source, tokens: tokens)
            guard let anchor else { return nil }
            let definition = tokens[anchor].range
            let name = EditorYAMLSyntax.referenceName(definition, in: source)
            let lines = EditorLineIndex(text)
            var matches: [Match] = []
            for token in tokens[(anchor + 1)...] {
                guard !cancelled() else { return nil }
                if token.kind == .keyword { break }
                guard token.kind == .yamlAlias || token.kind == .yamlAnchor,
                      token.range.length == definition.length,
                      EditorYAMLSyntax.referenceName(token.range, in: source).utf16.elementsEqual(name.utf16) else { continue }
                if token.kind == .yamlAnchor { break } // Later aliases belong to the new definition.
                if matches.count == 128 { return .init(matches: matches, overflow: true) }
                guard let excerpt = EditorFindPlan.excerpt(for: token.range, in: source, lines: lines) else { return nil }
                matches.append(.init(offset: token.range.location, line: excerpt.line, label: excerpt.text))
            }
            return .init(matches: matches, overflow: false)
        }

        func rename(cancelled: () -> Bool) -> AnchorRename? {
            guard tokens.indices.contains(reference), !cancelled() else { return nil }
            let source = text as NSString
            let anchor = tokens[reference].kind == .yamlAnchor ? reference
                : EditorYAMLSyntax.anchorIndex(forAlias: reference, in: source, tokens: tokens)
            guard let anchor else { return nil }
            let before = tokens[..<anchor].lastIndex { $0.kind == .keyword }
            let after = tokens[(anchor + 1)...].firstIndex { $0.kind == .keyword }
            let start = before.map { NSMaxRange(tokens[$0].range) } ?? 0
            let end = after.map { tokens[$0].range.location } ?? source.length
            guard EditorYAMLSyntax.hasUnclassifiedReferences(in: source, tokens: tokens,
                only: start..<end, cancelled: cancelled) == false else { return nil }

            let original = EditorYAMLSyntax.referenceName(tokens[anchor].range, in: source)
            let originalKey = Data(original.utf8)
            var ranges = [EditorYAMLSyntax.nameRange(tokens[anchor].range)]
            var used: Set<Data> = []
            var active = true
            for index in (before.map { $0 + 1 } ?? 0)..<(after ?? tokens.count) {
                guard !cancelled() else { return nil }
                let token = tokens[index]
                guard token.kind == .yamlAnchor || token.kind == .yamlAlias else { continue }
                let key = Data(EditorYAMLSyntax.referenceName(token.range, in: source).utf8)
                if key != originalKey { used.insert(key); continue }
                guard index > anchor, active else { continue }
                if token.kind == .yamlAnchor { active = false; continue }
                guard ranges.count <= 128 else { return nil }
                ranges.append(EditorYAMLSyntax.nameRange(token.range))
            }
            return .init(name: original, text: text, ranges: ranges,
                         focus: EditorYAMLSyntax.nameRange(tokens[reference].range), alreadyUsed: used)
        }
    }

    struct AnchorRename: Sendable {
        let name: String
        private let text: String
        private let ranges: [NSRange]
        private let focus: NSRange
        private let alreadyUsed: Set<Data>
        var aliasCount: Int { ranges.count - 1 }

        fileprivate init(name: String, text: String, ranges: [NSRange], focus: NSRange, alreadyUsed: Set<Data>) {
            self.name = name
            self.text = text
            self.ranges = ranges
            self.focus = focus
            self.alreadyUsed = alreadyUsed
        }

        func validationMessage(_ newName: String) -> String? {
            let units = Array(newName.utf16.prefix(129))
            guard (1...128).contains(units.count), units.allSatisfy({
                EditorLexicalCursor.asciiIdentifierContinuation($0) || $0 == 45 || $0 == 46
            }) else { return "Use up to 128 letters, digits, periods, hyphens or underscores." }
            if units.elementsEqual(name.utf16) { return "Enter a different anchor name." }
            if alreadyUsed.contains(Data(newName.utf8)) { return "That name is already used in this YAML document." }
            return nil
        }

        func replacement(for newName: String) -> EditorIndentationReplacement? {
            guard validationMessage(newName) == nil, let first = ranges.first, let last = ranges.last else { return nil }
            let span = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
            let original = (text as NSString).substring(with: span)
            let output = NSMutableString(string: original)
            for range in ranges.reversed() {
                output.replaceCharacters(in: .init(location: range.location - span.location, length: range.length), with: newName)
            }
            let length = newName.utf16.count
            let shift = ranges.prefix(while: { $0.location < focus.location }).reduce(0) { $0 + length - $1.length }
            return .init(range: span, text: output as String,
                selection: .init(location: focus.location + shift, length: length))
        }
    }

    struct ReferenceReport: Sendable {
        struct Anchor: Sendable {
            let range: NSRange
            var aliases = 0
        }

        var anchors: [Anchor] = []
        var firstUnresolved: NSRange?
        var hasMoreAnchors = false
        var coverageIsPartial = false
    }

    /// Traverse source from left to right. A later definition of the same
    /// spelling shadows the earlier one only within that document.
    static func references(in source: NSString, tokens: [TextSyntaxToken], maximumAnchors: Int,
                           cancelled: () -> Bool) -> ReferenceReport? {
        var active: [Data: Int] = [:]
        var report = ReferenceReport()
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return nil }
            switch token.kind {
            case .keyword:
                active.removeAll(keepingCapacity: true)
            case .yamlAnchor:
                let key = Data(referenceName(token.range, in: source).utf8)
                if report.anchors.count < maximumAnchors {
                    active[key] = report.anchors.count
                    report.anchors.append(.init(range: token.range))
                } else {
                    report.hasMoreAnchors = true
                    active[key] = -1
                }
            case .yamlAlias:
                let key = Data(referenceName(token.range, in: source).utf8)
                if let anchor = active[key] {
                    if anchor >= 0 { report.anchors[anchor].aliases += 1 }
                } else if report.firstUnresolved == nil { report.firstUnresolved = token.range }
            default: break
            }
        }
        guard let partial = hasUnclassifiedReferences(in: source, tokens: tokens, cancelled: cancelled) else { return nil }
        report.coverageIsPartial = partial
        return report
    }

    static func referenceIssue(in source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                               cancelled: () -> Bool) -> (diagnostic: EditorDiagnostic?, partial: Bool) {
        guard let report = references(in: source, tokens: tokens, maximumAnchors: 0, cancelled: cancelled),
              !report.coverageIsPartial else { return (nil, true) }
        guard let problem = report.firstUnresolved, let location = lines.location(at: problem.location) else { return (nil, false) }
        return (.init(offset: problem.location, line: location.line, column: location.column,
            message: "This YAML alias has no earlier anchor in this document."), false)
    }

    /// Colored references deliberately cover a conservative subset. An
    /// indicator outside that subset could introduce an earlier definition.
    /// Keep its document partial instead of reporting an unproven missing node.
    private static func hasUnclassifiedReferences(in source: NSString, tokens: [TextSyntaxToken], only region: Range<Int>? = nil,
                                                 cancelled: () -> Bool) -> Bool? {
        guard source.length > 1 else { return false }
        var tokenIndex = 0
        let target = (region ?? 0..<source.length).clamped(to: 0..<(source.length - 1))
        for offset in target {
            if offset.isMultiple(of: 512), cancelled() { return nil }
            let unit = source.character(at: offset)
            guard unit == 38 || unit == 42 else { continue }
            if offset > 0 {
                let before = source.character(at: offset - 1)
                guard EditorLexicalCursor.white(before) || [44, 45, 58, 63, 91, 123].contains(before) else { continue }
            }
            let after = source.character(at: offset + 1)
            guard !EditorLexicalCursor.white(after), ![35, 44, 91, 93, 123, 125].contains(after) else { continue }
            while tokenIndex < tokens.count, NSMaxRange(tokens[tokenIndex].range) <= offset { tokenIndex += 1 }
            guard tokens.indices.contains(tokenIndex), NSLocationInRange(offset, tokens[tokenIndex].range) else { return true }
            let token = tokens[tokenIndex]
            switch token.kind {
            case .yamlAnchor, .yamlAlias, .string, .comment: continue
            case .property:
                let quote = source.character(at: token.range.location)
                if quote == 34 || quote == 39 { continue }
                return true
            default: return true
            }
        }
        return false
    }

    private static func referenceName(_ range: NSRange, in source: NSString) -> String {
        source.substring(with: nameRange(range))
    }

    private static func nameRange(_ token: NSRange) -> NSRange {
        .init(location: token.location + 1, length: token.length - 1)
    }

    /// Keep YAML block indentation based on the same context as coloring.
    static func blockReturn(in text: NSString, lineStart: Int, caret: Int,
                            width: Int) -> EditorIndentationReplacement? {
        guard lineStart >= 0, caret > lineStart, caret <= text.length,
              caret <= EditorIndentation.lexicalInputLimit else { return nil }
        var firstContent = lineStart
        while firstContent < caret && text.character(at: firstContent) == 32 { firstContent += 1 }
        let isBlockItem = firstContent < caret && text.character(at: firstContent) == 45
        guard isBlockItem || (lineStart..<caret).contains(where: { offset in
            let character = text.character(at: offset)
            return character == 58 || character == 124 || character == 62
        }) else { return nil }
        var suffix = caret
        while suffix < text.length && EditorLexicalCursor.horizontal(text.character(at: suffix)) {
            guard suffix - caret < 1024 else { return nil }
            suffix += 1
        }
        guard suffix == text.length || text.character(at: suffix) == 10 || text.character(at: suffix) == 13,
              case .tokens(let tokens) = TextSyntax.contextTokens(text.substring(to: caret), language: .yaml) else { return nil }
        let lineBeginning = tokens.lastIndex { $0.range.location < lineStart }.map { $0 + 1 } ?? 0
        var line = tokens[lineBeginning...]
        let ending = line.last.flatMap { $0.kind == .comment ? $0.range.location : nil } ?? caret
        if line.last?.kind == .comment { line = line.dropLast() }
        guard let first = line.first, first.range.location == firstContent,
              let last = line.last, NSMaxRange(last.range) <= ending else { return nil }
        var flowDepth = 0
        for token in tokens where token.kind == .punctuation && token.range.length == 1 {
            switch text.character(at: token.range.location) {
            case 91, 123: flowDepth += 1
            case 93, 125: flowDepth = max(0, flowDepth - 1)
            default: break
            }
        }
        guard flowDepth == 0 else { return nil }
        func dash(_ token: TextSyntaxToken) -> Bool {
            token.kind == .punctuation && token.range.length == 1 && text.character(at: token.range.location) == 45
        }
        func mappingColumn(_ head: ArraySlice<TextSyntaxToken>) -> Int? {
            guard let colon = head.last, colon.kind == .punctuation, colon.range.length == 1,
                  text.character(at: colon.range.location) == 58,
                  let property = head.dropLast().last, property.kind == .property else { return nil }
            if head.count == 2 || head.count == 3 && dash(first) { return property.range.location - lineStart }
            return nil
        }

        if last.kind == .yamlAnchor {
            let head = line.dropLast()
            if let column = mappingColumn(head) { return indent(column + width, at: caret) }
            if head.count == 1 && dash(first) { return indent(firstContent - lineStart + width, at: caret) }
            return nil
        }

        if last.kind == .punctuation,
           (NSMaxRange(last.range)..<ending).allSatisfy({ EditorLexicalCursor.horizontal(text.character(at: $0)) }) {
            if let column = mappingColumn(line) { return indent(column + width, at: caret) }
            let marker = text.character(at: last.range.location)
            if marker == 124 || marker == 62 {
                var header = line.dropLast()
                if header.last?.kind == .yamlAnchor { header = header.dropLast() }
                let base: Int
                if let column = mappingColumn(header) { base = column }
                else if header.count == 1, dash(first) { base = firstContent - lineStart }
                else { return nil }
                let explicit = (last.range.location + 1..<NSMaxRange(last.range))
                    .lazy.map { text.character(at: $0) }.first { (49...57).contains($0) }
                return indent(base + (explicit.map { Int($0 - 48) } ?? width), at: caret)
            }
        }
        guard dash(first), firstContent - lineStart <= 1024 else { return nil }
        return sequenceReturn(in: text, body: line.dropFirst(), lineStart: lineStart,
                              marker: firstContent, contentEnd: ending, caret: caret, lineEnd: suffix)
    }

    private static func indent(_ columns: Int, at caret: Int, through end: Int? = nil,
                               marker: String = "") -> EditorIndentationReplacement {
        let inserted = "\n" + String(repeating: " ", count: columns) + marker
        return .init(range: .init(location: caret, length: (end ?? caret) - caret), text: inserted,
                     selection: .init(location: caret + inserted.utf16.count, length: 0))
    }

    private static func sequenceReturn(in text: NSString, body: ArraySlice<TextSyntaxToken>,
                                       lineStart: Int, marker: Int, contentEnd: Int, caret: Int,
                                       lineEnd: Int) -> EditorIndentationReplacement? {
        var start = marker + 1
        while start < contentEnd && text.character(at: start) == 32 { start += 1 }
        if start == contentEnd {
            guard contentEnd == caret else { return nil }
            return .init(range: .init(location: marker, length: lineEnd - marker), text: "",
                         selection: .init(location: marker, length: 0))
        }
        guard start > marker + 1 else { return nil }
        let mapping = body.first.flatMap { $0.kind == .property && $0.range.location == start ? $0 : nil }
        var values = body
        if mapping != nil {
            guard let colon = body.dropFirst().first, colon.kind == .punctuation,
                  colon.range.length == 1, text.character(at: colon.range.location) == 58 else { return nil }
            start = NSMaxRange(colon.range)
            while start < contentEnd && text.character(at: start) == 32 { start += 1 }
            values = body.dropFirst(2)
        }
        // Continue simple plain scalars. Flow collections, quoted values and
        // properties such as tags can have additional structure on later lines.
        guard start < contentEnd, text.character(at: start) != 9,
              !"!\"%&'*?,@[]`{|}>".utf16.contains(text.character(at: start)),
              values.allSatisfy({ $0.kind == .number || $0.kind == .literal }) else { return nil }
        if let mapping {
            return indent(mapping.range.location - lineStart, at: caret, through: lineEnd)
        }
        return indent(marker - lineStart, at: caret, through: lineEnd, marker: "- ")
    }

    private static func separation(_ offset: Int, _ c: EditorLexicalCursor) -> Bool {
        offset >= c.units.count || EditorLexicalCursor.white(c.units[offset]) || [44, 91, 93, 123, 125].contains(c.units[offset])
    }
    private static func mappingColon(_ offset: Int, _ c: EditorLexicalCursor) -> Bool {
        c.at(offset, 58) && separation(offset + 1, c)
    }

    private static func referenceEnd(_ c: EditorLexicalCursor, lineStart: Int) -> Int? {
        let start = c.index
        // A continuation line can contain apparent markers inside a plain
        // scalar. Recognize only a value after a delimiter on the same line.
        guard let previous = c.tokens.last, previous.range.location >= lineStart,
              NSMaxRange(previous.range) <= start,
              (NSMaxRange(previous.range)..<start).allSatisfy({ EditorLexicalCursor.horizontal(c.units[$0]) }) else { return nil }
        let marker = c.units[previous.range.location]
        guard previous.kind == .punctuation && previous.range.length == 1 && [44, 45, 58, 63, 91, 123].contains(marker)
                  || previous.kind == .keyword && marker == 45 else { return nil }
        var end = start + 1
        while end < c.units.count {
            let unit = c.units[end]
            guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || unit == 46 else { break }
            end += 1
            if end - start > 129 { return nil }
        }
        return end > start + 1 && separation(end, c) ? end : nil
    }
    /// A valid block header's marker/options end; trailing whitespace/comment
    /// is scanned separately. No unbounded regex/backtracking or header storage.
    private static func blockHeader(_ c: inout EditorLexicalCursor) throws -> (end: Int, indent: Int?)? {
        var next = c.index + 1, indentation: Int?, chomp = false
        while next < c.units.count {
            let unit = c.units[next]
            if (unit == 43 || unit == 45) && !chomp { chomp = true }
            else if (49...57).contains(unit) && indentation == nil { indentation = Int(unit - 48) }
            else { break }
            next += 1; try c.poll()
        }
        let end = next
        next = try c.horizontalEnd(next)
        guard next == c.units.count || c.at(next, 10) || c.at(next, 13) || c.at(next, 35) && next > end else { return nil }
        return (end, indentation)
    }
    private static func scan(_ c: inout EditorLexicalCursor) throws -> TextSyntaxResult {
        if c.cancelled() { throw EditorLexicalStop.cancelled }
        var lineStart = true, lineOffset = 0, lineIndent = 0, scalarBase = 0, keyIndent = 0
        var scalarStart = true, flowDepth = 0
        var quotedFlowColon: Int?
        var block: Block?
        let literals: Set<String> = ["true", "True", "TRUE", "false", "False", "FALSE", "null", "Null", "NULL", "~"]
        while c.index < c.units.count {
            if lineStart {
                lineOffset = c.index
                var content = c.index
                while content < c.units.count && c.units[content] == 32 { content += 1; try c.poll() }
                lineIndent = content - c.index; scalarBase = lineIndent; keyIndent = lineIndent
                let blank = content == c.units.count || c.at(content, 10) || c.at(content, 13)
                if var active = block {
                    if !blank && active.contentIndent == nil && lineIndent > active.base { active.contentIndent = lineIndent }
                    if blank || lineIndent > active.base && lineIndent >= (active.contentIndent ?? Int.max) {
                        let start = c.index
                        while c.index < c.units.count && !c.at(c.index, 10) { try c.advance() }
                        if c.at(c.index, 10) { try c.advance() }
                        try c.emit(start, .string); block = active; continue
                    }
                    block = nil
                }
                lineStart = false; scalarStart = true
                if content > c.index { try c.advance(content - c.index); continue }
            }
            let start = c.index, unit = c.units[c.index]
            if unit == 10 || unit == 13 {
                try c.advance(); lineStart = true; continue
            }
            if EditorLexicalCursor.horizontal(unit) { try c.advance(); continue }
            if start == lineOffset, flowDepth == 0, unit == 45 || unit == 46,
               c.at(start + 1, unit), c.at(start + 2, unit),
               start + 3 == c.units.count || EditorLexicalCursor.white(c.units[start + 3]) {
                try c.advance(3); try c.emit(start, .keyword); continue
            }
            if unit == 35 && (start == 0 || EditorLexicalCursor.white(c.units[start - 1])) {
                while c.index < c.units.count && !c.at(c.index, 10) { try c.advance() }
                try c.emit(start, .comment); continue
            }
            if unit == 34 || unit == 39 {
                try c.advance()
                while c.index < c.units.count {
                    if unit == 34 && c.at(c.index, 92) { try c.advance(min(2, c.units.count - c.index)) }
                    else if unit == 39 && c.at(c.index, 39) && c.at(c.index + 1, 39) { try c.advance(2) }
                    else if c.at(c.index, unit) { try c.advance(); break }
                    else { try c.advance() }
                }
                let after = try c.horizontalEnd(c.index)
                // YAML 1.2.2 section 7.4.2: quoted (JSON-like) flow keys
                // may have an adjacent value. Record this exact delimiter;
                // plain scalars/URLs retain their separation-based rule.
                let adjacentKey = flowDepth > 0 && c.at(after, 58)
                let key = mappingColon(after, c) || adjacentKey
                quotedFlowColon = adjacentKey ? after : nil
                if key { keyIndent = start - lineOffset }
                try c.emit(start, key ? .property : .string); scalarStart = false; continue
            }
            if scalarStart, unit == 38 || unit == 42, let end = referenceEnd(c, lineStart: lineOffset) {
                try c.advance(end - start)
                let isAnchor = unit == 38
                try c.emit(start, isAnchor ? .yamlAnchor : .yamlAlias)
                scalarStart = isAnchor
                continue
            }
            if flowDepth == 0 && scalarStart && (unit == 124 || unit == 62), let header = try blockHeader(&c) {
                try c.advance(header.end - c.index)
                try c.emit(start, .punctuation)
                block = .init(base: scalarBase, contentIndent: header.indent.map { scalarBase + $0 })
                scalarStart = false; continue
            }
            if [44, 91, 93, 123, 125].contains(unit) || mappingColon(start, c) || quotedFlowColon == start
                || (unit == 45 || unit == 63) && scalarStart && separation(start + 1, c) {
                try c.advance(); try c.emit(start, .punctuation)
                quotedFlowColon = nil
                if unit == 91 || unit == 123 { flowDepth += 1 }
                if unit == 93 || unit == 125 { flowDepth = max(0, flowDepth - 1) }
                if unit == 58 { scalarBase = keyIndent }
                scalarStart = unit != 93 && unit != 125; continue
            }
            // Plain scalar/key: # is ordinary content unless separated by
            // whitespace; colons in URLs and words remain inside the lexeme.
            var significantEnd = start
            while c.index < c.units.count {
                let next = c.units[c.index]
                if next == 10 || next == 13 || flowDepth > 0 && [44, 91, 93, 123, 125].contains(next)
                    || mappingColon(c.index, c)
                    || next == 35 && (c.index == start || EditorLexicalCursor.white(c.units[c.index - 1])) { break }
                try c.advance()
                if !EditorLexicalCursor.horizontal(next) { significantEnd = c.index }
            }
            if c.index == start { try c.advance(); scalarStart = false; continue }
            if mappingColon(c.index, c) {
                keyIndent = start - lineOffset
                try c.emit(start, .property, end: significantEnd)
            } else if significantEnd > start {
                if significantEnd - start <= 5 && literals.contains(String(decoding: c.units[start..<significantEnd], as: UTF16.self)) {
                    try c.emit(start, .literal, end: significantEnd)
                } else if try c.decimal(start, significantEnd) { try c.emit(start, .number, end: significantEnd) }
            }
            scalarStart = false
        }
        return c.finish()
    }
}
