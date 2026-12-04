@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// Projects recognizable block entries from the draft's syntax tokens.
/// Values are source excerpts. Tags and aliases are never evaluated.
enum EditorYAMLBlockStructure {
    typealias Entry = EditorDocumentOutline.Entry

    static func read(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                     cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        guard let reader = scan(source, lines: lines, tokens: tokens, checkingKeys: false, cancelled: cancelled)
        else { return .init(availability: .limited, entries: []) }
        return .init(availability: reader.limited ? .limited : .ready, entries: reader.entries)
    }

    static func checkKeys(_ text: String) throws -> EditorDiagnosticCheck {
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Check a YAML draft of 128 KiB or less.")
        }
        let cancelled: @Sendable () -> Bool = { Task.isCancelled }
        guard case .tokens(let tokens) = TextSyntax.color(text, language: .yaml, cancelled: cancelled),
              let reader = scan(text as NSString, lines: .init(text), tokens: tokens, checkingKeys: true, cancelled: cancelled)
        else {
            try Task.checkCancellation()
            return .unavailable("Traverse could only check part of the YAML draft.")
        }
        if reader.issues.isEmpty, reader.limited || reader.skippedKeys {
            return .unavailable("No repeats in the checked YAML block keys. Some keys could not be checked.")
        }
        return .checked(issues: reader.issues, moreIssues: reader.moreIssues)
    }

    static func localReference(in text: String, selected range: NSRange) throws -> LocalJSONPointer.Lookup<Int> {
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .limit }
        let source = text as NSString
        guard range.location >= 0, range.location <= source.length, range.length >= 0, range.length <= source.length - range.location
        else { return .missing }
        let cancelled: @Sendable () -> Bool = { Task.isCancelled }
        guard case .tokens(let tokens) = TextSyntax.color(text, language: .yaml, cancelled: cancelled),
              let reader = scan(source, lines: .init(text), tokens: tokens, checkingKeys: false,
                                selectedReference: range, cancelled: cancelled) else {
            try Task.checkCancellation()
            return .invalidDocument
        }
        return reader.referenceTarget()
    }

    private static func scan(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken], checkingKeys: Bool,
                             selectedReference: NSRange? = nil, cancelled: @Sendable () -> Bool) -> Reader? {
        var reader = Reader(source: source, checkingKeys: checkingKeys, selectedReference: selectedReference)
        var nextToken = 0, coveredUntil = 0
        var flow: [UInt16] = []
        for line in 0..<lines.contentLineCount {
            if line.isMultiple(of: 64), cancelled() { return nil }
            guard let range = lines.contentRange(at: line) else { break }
            let beginning = range.location, end = NSMaxRange(range)
            let previous = nextToken
            while tokens.indices.contains(nextToken), tokens[nextToken].range.location < end {
                nextToken += 1
            }
            let row = tokens[previous..<nextToken]
            if checkingKeys, row.contains(where: {
                $0.kind == .punctuation && source.character(at: $0.range.location) == 123
            }) { reader.skippedKeys = true }
            let isContinuation = coveredUntil > beginning || !flow.isEmpty
            if let last = row.last { coveredUntil = NSMaxRange(last.range) }
            guard trackFlow(row, in: source, stack: &flow) else { reader.limited = true; break }
            guard !isContinuation else { continue }
            let lastContent = row.first(where: { $0.kind == .comment })?.range.location ?? end
            var start = beginning
            while start < lastContent, source.character(at: start) == 32 { start += 1 }
            guard start < lastContent, source.character(at: start) != 13 else { continue }
            // A block scalar's body token can begin in the line's indentation.
            if let first = row.first, first.kind == .string, first.range.location < start { continue }
            if source.character(at: start) == 9 { reader.limited = true; continue }
            guard reader.addLine(line + 1, beginning: beginning, start: start, end: lastContent, tokens: row) else { break }
        }
        if !flow.isEmpty { reader.limited = true }
        return cancelled() ? nil : reader
    }

    private static func trackFlow(_ tokens: ArraySlice<TextSyntaxToken>, in source: NSString,
                                  stack: inout [UInt16]) -> Bool {
        for token in tokens where token.kind == .punctuation && token.range.length == 1 {
            let marker = source.character(at: token.range.location)
            switch marker {
            case 91, 123:
                guard stack.count < 64 else { return false }
                stack.append(marker == 91 ? 93 : 125)
            case 93, 125:
                guard stack.popLast() == marker else { return false }
            default: break
            }
        }
        return true
    }

    private struct Reader {
        private enum ParentKind { case scalar, mapping, item }
        private struct Key: Hashable {
            let column: Int
            let quoted: Bool
            let bytes: Data
        }
        private struct Parent {
            let column: Int
            let kind: ParentKind
            var member: Data?
            var nextItem = 1
            var keys: [Key: LocalJSONCheck.SourceLocation] = [:]
        }

        let source: NSString
        let checkingKeys: Bool
        var entries: [Entry] = []
        var issues: [EditorDiagnostic] = []
        var moreIssues = false
        var skippedKeys = false
        var limited = false
        private var parents: [Parent] = []
        private var rootKeys: [Key: LocalJSONCheck.SourceLocation] = [:]
        private var document = 0
        private var insideDocument = false
        private var hasDocumentHeading = false
        private var nextRootItem = 1

        private let selectedReference: NSRange?
        private var pointer: LocalJSONPointer?
        private var pathOffsets: [[Data]: Int] = [:]
        private var repeatedPaths: Set<[Data]> = []

        init(source: NSString, checkingKeys: Bool, selectedReference: NSRange?) {
            self.source = source
            self.checkingKeys = checkingKeys
            self.selectedReference = selectedReference
        }

        func referenceTarget() -> LocalJSONPointer.Lookup<Int> {
            guard document == 1, !limited else { return .invalidDocument }
            guard let pointer else { return .missing }
            if pointer.matches(path: []) {
                return entries.first(where: { $0.kind != .heading }).map { .found($0.offset) } ?? .missing
            }
            guard let (path, offset) = pathOffsets.first(where: { pointer.matches(path: $0.key) }) else { return .missing }
            guard !repeatedPaths.contains(where: { path.starts(with: $0) }) else { return .invalidDocument }
            return .found(offset)
        }

        mutating func addLine(_ line: Int, beginning: Int, start: Int, end: Int,
                              tokens: ArraySlice<TextSyntaxToken>) -> Bool {
            if beginning == start, let token = tokens.first, token.kind == .keyword,
               token.range.location == start {
                parents.removeAll(keepingCapacity: true)
                rootKeys.removeAll(keepingCapacity: true)
                nextRootItem = 1
                hasDocumentHeading = source.character(at: start) == 45
                insideDocument = hasDocumentHeading
                guard hasDocumentHeading else { return true }
                document += 1
                let value = excerpt(from: NSMaxRange(token.range), to: end)
                let kept = append("Document \(document)", kind: .heading, line: line, at: start, depth: 0, value: value)
                if value != nil {
                    parents.append(.init(column: -1, kind: .scalar))
                    if checkingKeys { skippedKeys = true }
                }
                return kept
            }
            if start == beginning, source.character(at: start) == 37 { return true } // Directive.
            if !insideDocument { document += 1; insideDocument = true }

            var offset = start, remaining = tokens
            while indicator(45, at: offset, token: remaining.first) {
                guard selectParent(column: offset - beginning, isItem: true) else { return true }
                let next = skipSpace(after: offset + 1, before: end)
                let tail = remaining.dropFirst()
                let compact = indicator(45, at: next, token: tail.first) || mapping(at: next, tokens: tail, before: end) != nil
                let value = compact ? nil : excerpt(from: next, to: end)
                let index = takeItemIndex()
                guard append("Item \(index)", kind: .element, line: line, at: offset, depth: depth, value: value) else { return false }
                let member = selectedReference.map { _ in Data(String(index - 1).utf8) }
                recordPath(member, at: offset)
                parents.append(.init(column: offset - beginning, kind: permitsChildren(value) ? .item : .scalar, member: member))
                guard compact else { return true }
                offset = next; remaining = tail
            }

            let column = offset - beginning
            guard selectParent(column: column, isItem: false) else { return true }
            if let mapping = mapping(at: offset, tokens: remaining, before: end) {
                let label = EditorDocumentOutline.title(source, start: offset, length: mapping.keyLength)
                let value = excerpt(from: mapping.valueStart, to: end)
                guard append(label, kind: .property, line: line, at: offset, depth: depth, value: value) else { return false }
                if checkingKeys { recordKey(at: offset, length: mapping.keyLength, line: line, column: column) }
                let member = referenceMember(at: offset, length: mapping.keyLength, column: column)
                recordPath(member, at: offset)
                if member == Data("$ref".utf8), let selection = selectedReference, let value,
                   selection.location >= value.lowerBound, selection.location < value.upperBound,
                   NSMaxRange(selection) <= value.upperBound {
                    pointer = literalReference(in: value)
                }
                parents.append(.init(column: column, kind: permitsChildren(value) ? .mapping : .scalar, member: member))
                return true
            }

            let value = excerpt(from: offset, to: end)
            let explicitKey = indicator(63, at: offset, token: remaining.first) || indicator(58, at: offset, token: remaining.first)
            let kept = explicitKey || append("Value", kind: .element, line: line, at: offset, depth: depth, value: value)
            parents.append(.init(column: column, kind: .scalar))
            if explicitKey { limited = true }
            return kept
        }

        private mutating func recordKey(at offset: Int, length: Int, line: Int, column: Int) {
            guard (1...EditorDocumentOutline.maximumTitleUnits).contains(length),
                  let key = literalKey(source.substring(with: .init(location: offset, length: length)), column: column)
            else { skippedKeys = true; return }
            let current = LocalJSONCheck.SourceLocation(offset: offset, line: line, column: column + 1)
            let original: LocalJSONCheck.SourceLocation
            if let parent = parents.indices.last {
                original = parents[parent].keys[key, default: current]
                parents[parent].keys[key] = original
            } else {
                original = rootKeys[key, default: current]
                rootKeys[key] = original
            }
            guard original != current else { return }
            guard issues.count < 64 else { moreIssues = true; return }
            issues.append(.init(offset: offset, line: line, column: column + 1,
                message: "This key repeats in the same YAML mapping.", firstProperty: original))
        }

        private func literalKey(_ spelling: String, column: Int) -> Key? {
            guard let first = spelling.first else { return nil }
            if first == "\"" || first == "'" {
                guard spelling.utf16.count >= 2, spelling.last == first else { return nil }
                let value = spelling.dropFirst().dropLast()
                guard !value.contains(first), !value.contains("\\"), !value.contains(where: \.isNewline) else { return nil }
                return .init(column: column, quoted: true, bytes: Data(value.utf8))
            }
            guard spelling.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true,
                  spelling.utf16.allSatisfy({ EditorLexicalCursor.asciiIdentifierContinuation($0) || [32, 45, 46].contains($0) })
            else { return nil }
            return .init(column: column, quoted: false, bytes: Data(spelling.utf8))
        }

        private func referenceMember(at offset: Int, length: Int, column: Int) -> Data? {
            guard selectedReference != nil, (1...EditorDocumentOutline.maximumTitleUnits).contains(length) else { return nil }
            let spelling = source.substring(with: .init(location: offset, length: length))
            if spelling == "$ref" { return Data(spelling.utf8) }
            return literalKey(spelling, column: column)?.bytes
        }

        private mutating func recordPath(_ member: Data?, at offset: Int) {
            guard let member else { return }
            let parentsWithPaths = parents.compactMap(\.member)
            guard parentsWithPaths.count == parents.count else { return }
            let path = parentsWithPaths + [member]
            if pathOffsets.updateValue(offset, forKey: path) != nil { repeatedPaths.insert(path) }
        }

        private func literalReference(in range: Range<Int>) -> LocalJSONPointer? {
            guard (3...4_096).contains(range.count) else { return nil }
            let raw = source.substring(with: .init(location: range.lowerBound, length: range.count))
                .trimmingCharacters(in: .whitespaces)
            guard let quote = raw.first, quote == "'" || quote == "\"", raw.last == quote else { return nil }
            let fragment = raw.dropFirst().dropLast()
            guard !fragment.contains(quote), !fragment.contains("\\"), !fragment.contains(where: \.isWhitespace) else { return nil }
            return LocalJSONPointer(uriFragment: String(fragment))
        }

        private var depth: Int { parents.count + (hasDocumentHeading ? 1 : 0) }

        private mutating func selectParent(column: Int, isItem: Bool) -> Bool {
            while let parent = parents.last {
                if column > parent.column { return parent.kind != .scalar }
                if column == parent.column, isItem, parent.kind == .mapping { return true }
                parents.removeLast()
            }
            return true
        }

        private mutating func takeItemIndex() -> Int {
            if let index = parents.indices.last {
                let item = parents[index].nextItem
                parents[index].nextItem += 1
                return item
            }
            defer { nextRootItem += 1 }
            return nextRootItem
        }

        private mutating func append(_ title: String, kind: Entry.Kind, line: Int, at offset: Int, depth: Int,
                                     value: Range<Int>?) -> Bool {
            guard entries.count < EditorDocumentOutline.maximumEntries, depth <= 64 else { limited = true; return false }
            var entry = Entry(title: title, line: line, offset: offset, depth: depth, kind: kind)
            entry.valueRange = value
            entries.append(entry)
            return true
        }

        private func indicator(_ character: UInt16, at offset: Int, token: TextSyntaxToken?) -> Bool {
            guard let token, token.kind == .punctuation, token.range.length == 1, token.range.location == offset else { return false }
            return source.character(at: offset) == character
        }

        private func mapping(at offset: Int, tokens: ArraySlice<TextSyntaxToken>, before end: Int)
            -> (keyLength: Int, valueStart: Int)? {
            guard let key = tokens.first, key.kind == .property, key.range.location == offset,
                  let separator = tokens.dropFirst().first, separator.range.location < end,
                  indicator(58, at: separator.range.location, token: separator) else { return nil }
            return (key.range.length, NSMaxRange(separator.range))
        }

        private func skipSpace(after offset: Int, before end: Int) -> Int {
            var start = offset
            while start < end, EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
            return start
        }

        private func excerpt(from offset: Int, to end: Int) -> Range<Int>? {
            let start = skipSpace(after: offset, before: end)
            return start < end && source.character(at: start) != 13 ? start..<end : nil
        }

        private func permitsChildren(_ value: Range<Int>?) -> Bool {
            guard let value else { return true }
            guard value.count <= 180 else { return false }
            let words = source.substring(with: .init(location: value.lowerBound, length: value.count))
                .split(whereSeparator: \.isWhitespace)
            guard (1...2).contains(words.count) else { return false }
            let markers = words.compactMap { word -> Character? in
                if word.first == "!", !word.contains(where: { "[]{},".contains($0) }) { return "!" }
                if word.first == "&", word.count > 1, !word.contains(where: { "[]{},".contains($0) }) { return "&" }
                return nil
            }
            return markers.count == words.count && Set(markers).count == words.count
        }
    }
}
