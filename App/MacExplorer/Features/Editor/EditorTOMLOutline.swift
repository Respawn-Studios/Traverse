import Foundation

enum EditorTOMLOutline {
    typealias Entry = EditorDocumentOutline.Entry

    static func read(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                     cancelled: () -> Bool) -> (entries: [Entry], limited: Bool, diagnostic: EditorDiagnostic?) {
        var result = scan(source, lines: lines, tokens: tokens, cancelled: cancelled, checkingDefinitions: true, observing: nil)
        if !result.limited && result.diagnostic == nil {
            describePackageTables(in: &result.entries, source: source, cancelled: cancelled)
        }
        return result
    }

    /// Cargo features refer to literal keys in this package's own [features]
    /// table. Dependency feature paths and inferred optional dependencies are
    /// outside the current draft.
    static func cargoFeature(in draft: String, at caret: Int, cancelled: @Sendable () -> Bool)
        -> EditorDraftReferenceResult {
        let invalid = EditorDraftReferenceResult.unavailable("Check the TOML syntax before following a Cargo feature.")
        guard draft.utf8.count <= 128 << 10,
              case .tokens(let tokens) = TextSyntax.contextTokens(draft, language: .toml, cancelled: cancelled) else { return invalid }
        let source = draft as NSString
        var statements: [Statement] = []
        let outline = scan(source, lines: .init(draft), tokens: tokens, cancelled: cancelled, checkingDefinitions: true) {
            statements.append($0)
        }
        guard !cancelled(), !outline.limited, outline.diagnostic == nil else { return invalid }
        var inFeatures = false
        var features: [Data: (key: NSRange, values: Range<Int>)] = [:]
        for (entry, statement) in zip(outline.entries, statements) {
            guard let components = keyComponents(of: statement, in: source) else { return invalid }
            if statement.kind == .heading {
                inFeatures = !statement.isArrayTable && components.map(\.identity) == [Data("features".utf8)]
            } else if inFeatures, components.count == 1, let values = entry.valueRange {
                features[components[0].identity] = (statement.keyRange, values)
            }
        }
        let placeCaret = EditorDraftReferenceResult.unavailable("Place the caret on a feature name inside a [features] array.")
        guard let reference = features.values.first(where: { $0.values.contains(caret) }) else { return placeCaret }
        var opaque: [Int: TextSyntaxToken] = [:]
        for token in tokens where token.kind == .string || token.kind == .comment {
            opaque[token.range.location] = token
        }
        guard let strings = cargoFeatureArray(in: source, range: reference.values, opaque: opaque, cancelled: cancelled),
              let selected = strings.first(where: { NSLocationInRange(caret, $0) }),
              let value = KeyComponent(source.substring(with: selected)) else { return placeCaret }
        let name = String(decoding: value.identity, as: UTF8.self)
        let scalars = name.unicodeScalars
        guard let first = scalars.first, first.properties.isXIDStart || first == "_" || (48...57).contains(first.value),
              scalars.dropFirst().allSatisfy({ $0.properties.isXIDContinue || $0 == "-" || $0 == "+" || $0 == "." }),
              let target = features[value.identity],
              cargoFeatureArray(in: source, range: target.values, opaque: opaque, cancelled: cancelled) != nil else {
            return .unavailable("There is no matching feature declaration in this Cargo.toml draft.")
        }
        return .locations([target.key], named: name, in: draft)
    }

    private static func cargoFeatureArray(in source: NSString, range: Range<Int>, opaque: [Int: TextSyntaxToken],
                                          cancelled: () -> Bool) -> [NSRange]? {
        var cursor = range.lowerBound
        func skipSpace() {
            while cursor < range.upperBound {
                if EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
                else if let token = opaque[cursor], token.kind == .comment, NSMaxRange(token.range) <= range.upperBound {
                    cursor = NSMaxRange(token.range)
                } else { return }
            }
        }
        skipSpace()
        guard cursor < range.upperBound, source.character(at: cursor) == 91 else { return nil }
        cursor += 1
        var values: [NSRange] = []
        var acceptsValue = true
        while cursor < range.upperBound, !cancelled() {
            skipSpace()
            guard cursor < range.upperBound else { return nil }
            let unit = source.character(at: cursor)
            if unit == 93 {
                cursor += 1; skipSpace()
                return cursor == range.upperBound ? values : nil
            }
            if !acceptsValue {
                guard unit == 44 else { return nil }
                cursor += 1; acceptsValue = true
                continue
            }
            guard unit == 34 || unit == 39, let token = opaque[cursor], token.kind == .string, (2...512).contains(token.range.length),
                  NSMaxRange(token.range) <= range.upperBound, source.character(at: NSMaxRange(token.range) - 1) == unit,
                  !(token.range.length >= 3 && source.character(at: cursor + 1) == unit && source.character(at: cursor + 2) == unit),
                  values.count < EditorDocumentOutline.maximumEntries else { return nil }
            values.append(token.range)
            cursor = NSMaxRange(token.range)
            acceptsValue = false
        }
        return nil
    }

    /// Lock files often have many indistinguishable `[[package]]` headings.
    /// Describe each direct literal record without changing its source range.
    private static func describePackageTables(in entries: inout [Entry], source: NSString, cancelled: () -> Bool) {
        var heading: Int?
        var name: String?, version: String?

        func describeHeading() {
            if let heading, let name, let version { entries[heading].headingDetail = name + " " + version }
        }

        for index in entries.indices {
            if index.isMultiple(of: 128), cancelled() { return }
            let entry = entries[index]
            if entry.kind == .heading {
                describeHeading()
                heading = entry.title == "package" && entry.offset + 1 < source.length
                    && source.character(at: entry.offset + 1) == 91 ? index : nil
                name = nil; version = nil
            } else if heading != nil, entry.kind == .property, let range = entry.valueRange {
                switch entry.title {
                case "name": name = packageLabel(from: source, range: range)
                case "version": version = packageLabel(from: source, range: range)
                default: break
                }
            }
        }
        describeHeading()
    }

    private static func packageLabel(from source: NSString, range: Range<Int>) -> String? {
        guard range.count <= 160 else { return nil }
        let literal = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let quote = literal.first, quote == "\"" || quote == "'", literal.last == quote,
              literal.utf8.count >= 3 else { return nil }
        let label = literal.dropFirst().dropLast()
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard let first = label.utf8.first, isAlphanumeric(first), label.utf8.count <= 120,
              label.utf8.allSatisfy({ isAlphanumeric($0) || [43, 45, 46, 95].contains($0) }) else { return nil }
        return String(label)
    }

    private static func scan(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken], cancelled: () -> Bool,
                             checkingDefinitions: Bool = false,
                             observing statementFound: ((Statement) -> Void)?)
        -> (entries: [Entry], limited: Bool, diagnostic: EditorDiagnostic?) {
        var opaque: [Int: TextSyntaxToken] = [:]
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], true, nil) }
            if token.kind == .string || token.kind == .comment { opaque[token.range.location] = token }
        }
        var entries: [Entry] = [], closes: [(opening: Int, expected: UInt16)] = []
        var diagnostic: EditorDiagnostic?
        let keySpace = checkingDefinitions ? KeySpace() : nil
        var limitedInlineTables = false, inlineAssignments = 0
        var pendingValue: (index: Int, start: Int)?
        func report(_ message: String, at offset: Int) {
            guard diagnostic == nil, let location = lines.location(at: offset) else { return }
            diagnostic = .init(offset: offset, line: location.line, column: location.column, message: message)
        }
        func finishValue(at end: Int) {
            guard let pending = pendingValue else { return }
            entries[pending.index].valueRange = pending.start..<end
            pendingValue = nil
            if diagnostic == nil, !(pending.start..<end).contains(where: { offset in
                let unit = source.character(at: offset)
                return !EditorLexicalCursor.horizontal(unit) && unit != 13
            }) {
                report("Enter a value after =.", at: pending.start - 1)
            } else if checkingDefinitions, diagnostic == nil, !limitedInlineTables {
                let inline = InlineKeyScan(source: source, opaque: opaque, limit: end)
                let (issue, limited) = inline.checkDefinitions(startingAt: pending.start, counted: &inlineAssignments, cancelled: cancelled)
                limitedInlineTables = limited
                if let issue { report(issue.message, at: issue.offset) }
            }
        }
        var offset = 0, hasTable = false, startsLine = true
        var untilPoll = 0
        while offset < source.length {
            if offset >= untilPoll {
                if cancelled() { return ([], true, nil) }
                untilPoll = offset + 256
            }
            let unit = source.character(at: offset)
            if unit == 10 {
                if closes.isEmpty { finishValue(at: offset) }
                startsLine = true
            } else if !EditorLexicalCursor.horizontal(unit) {
                if startsLine, closes.isEmpty {
                    if let statement = Statement(source, at: offset, opaque: opaque,
                                                 capturesComponents: checkingDefinitions || statementFound != nil),
                       let location = lines.location(at: offset) {
                        if entries.count == EditorDocumentOutline.maximumEntries { return (entries, true, diagnostic) }
                        if statement.kind == .heading { hasTable = true }
                        entries.append(.init(title: EditorDocumentOutline.title(source, start: statement.keyRange.location,
                            length: statement.keyRange.length), line: location.line, offset: offset,
                            depth: statement.kind == .property && hasTable ? 1 : 0, kind: statement.kind))
                        statementFound?(statement)
                        if let keySpace, diagnostic == nil {
                            if let key = keyComponents(of: statement, in: source) {
                                if let issue = keySpace.observe(statement, components: key) { report(issue.message, at: issue.offset) }
                            } else {
                                let invalid = statement.components.first { KeyComponent(source.substring(with: $0)) == nil }
                                report("This quoted TOML key uses invalid characters or escapes.", at: invalid?.location ?? offset)
                            }
                        }
                        if statement.kind == .property { pendingValue = (entries.count - 1, statement.end) }
                        offset = statement.end
                        startsLine = false
                        continue
                    }
                    if statementFound != nil, unit != 13, opaque[offset]?.kind != .comment {
                        report("Finish this TOML key or table header first.", at: offset)
                        return (entries, true, diagnostic)
                    }
                }
                startsLine = false
                if let token = opaque[offset] {
                    if token.kind == .comment, closes.isEmpty { finishValue(at: offset) }
                    offset = NSMaxRange(token.range)
                    continue
                }
                switch unit {
                case 91, 123:
                    guard closes.count < 64 else { return (entries, true, diagnostic) }
                    closes.append((offset, unit == 91 ? 93 : 125))
                case 93, 125:
                    guard closes.popLast()?.expected == unit else {
                        report(unit == 93 ? "Unexpected closing bracket ]." : "Unexpected closing brace }.", at: offset)
                        return (entries, true, diagnostic)
                    }
                default: break
                }
            }
            offset += 1
        }
        finishValue(at: source.length)
        if let close = closes.last {
            report(close.expected == 93 ? "This bracket needs a closing ]." : "This brace needs a closing }.", at: close.opening)
        }
        return (entries, !closes.isEmpty || keySpace?.limited == true || limitedInlineTables, diagnostic)
    }

    private struct Statement {
        let keyRange: NSRange
        let kind: Entry.Kind
        let end: Int
        let components: [NSRange]
        let isArrayTable: Bool

        init?(_ source: NSString, at start: Int, opaque: [Int: TextSyntaxToken], capturesComponents: Bool, maximumKeyUnits: Int = 1_024) {
            let limit = min(source.length, start + maximumKeyUnits)
            func character(_ offset: Int) -> UInt16? { offset < limit ? source.character(at: offset) : nil }
            func spaces(after offset: Int) -> Int {
                var end = offset
                while character(end).map(EditorLexicalCursor.horizontal) == true { end += 1 }
                return end
            }
            func keyUnit(_ unit: UInt16) -> Bool {
                unit == 45 || unit == 95 || (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit)
            }
            func componentEnd(_ offset: Int) -> Int? {
                if let quote = character(offset), quote == 34 || quote == 39 {
                    guard let token = opaque[offset], token.kind == .string, token.range.length >= 2 else { return nil }
                    let end = NSMaxRange(token.range)
                    guard end <= limit, character(end - 1) == quote,
                          !(character(offset + 1) == quote && character(offset + 2) == quote),
                          source.range(of: "\n", options: .literal, range: token.range).location == NSNotFound,
                          source.range(of: "\r", options: .literal, range: token.range).location == NSNotFound else { return nil }
                    return end
                }
                var end = offset
                while character(end).map(keyUnit) == true { end += 1 }
                return end > offset ? end : nil
            }

            let brackets = character(start) == 91 ? (character(start + 1) == 91 ? 2 : 1) : 0
            let keyStart = spaces(after: start + brackets)
            var component = keyStart, keyEnd: Int
            var delimiter: Int
            var components: [NSRange] = []
            while true {
                guard let next = componentEnd(component) else { return nil }
                if capturesComponents { components.append(.init(location: component, length: next - component)) }
                keyEnd = next
                delimiter = spaces(after: next)
                if character(delimiter) != 46 { break }
                component = spaces(after: delimiter + 1)
            }
            keyRange = NSRange(location: keyStart, length: keyEnd - keyStart)
            self.components = components
            isArrayTable = brackets == 2
            if brackets == 0 {
                guard character(delimiter) == 61 else { return nil }
                kind = .property
                end = delimiter + 1
            } else {
                guard character(delimiter) == 93, brackets == 1 || character(delimiter + 1) == 93 else { return nil }
                let tail = spaces(after: delimiter + brackets)
                guard tail == source.length || character(tail).map({ [10, 13, 35].contains($0) }) == true else { return nil }
                kind = .heading
                end = delimiter + brackets
            }
        }
    }

    /// Headers and assignments share a namespace, but only a header may
    /// descend into the latest element of an array of tables.
    private final class KeySpace {
        enum Origin { case implicit, header, dotted }
        private enum Definition {
            case value
            case table(Table)
            case arrayTable(Table)
        }
        private final class Table {
            var origin: Origin
            var entries: [Data: Definition] = [:]
            init(_ origin: Origin) { self.origin = origin }
        }

        struct Diagnosis {
            let offset: Int
            let message: String
        }
        private struct Key {
            let decoded: Data
            let offset: Int
        }
        private let root: Table
        private var current: Table
        private(set) var limited = false

        init() {
            let root = Table(.header)
            self.root = root
            current = root
        }

        func observe(_ statement: Statement, components: [KeyComponent]) -> Diagnosis? {
            guard !limited else { return nil }
            guard components.count <= 64 else { limited = true; return nil }
            let keys = zip(statement.components, components).map { Key(decoded: $1.identity, offset: $0.location) }
            guard let leaf = keys.last else { return nil }
            let isHeader = statement.kind == .heading
            var table = isHeader ? root : current
            for key in keys.dropLast() {
                switch table.entries[key.decoded] {
                case .value:
                    return .init(offset: key.offset, message: "This TOML value cannot also be a table.")
                case .arrayTable(let latest) where isHeader:
                    table = latest
                case .arrayTable:
                    return .init(offset: key.offset, message: "A dotted key cannot extend this array of tables.")
                case .table(let child):
                    if !isHeader {
                        guard child.origin != .header else {
                            return .init(offset: key.offset, message: "A dotted key cannot redefine this declared table.")
                        }
                        child.origin = .dotted
                    }
                    table = child
                case nil:
                    let child = Table(isHeader ? .implicit : .dotted)
                    table.entries[key.decoded] = .table(child)
                    table = child
                }
            }
            let present = table.entries[leaf.decoded]
            guard isHeader else {
                guard present == nil else {
                    return .init(offset: leaf.offset, message: "This TOML key is already defined.")
                }
                table.entries[leaf.decoded] = .value
                return nil
            }
            if statement.isArrayTable {
                switch present {
                case nil, .arrayTable:
                    let next = Table(.header)
                    table.entries[leaf.decoded] = .arrayTable(next)
                    current = next
                    return nil
                default:
                    return .init(offset: leaf.offset, message: "This name is already used by a TOML key or table.")
                }
            }
            switch present {
            case nil:
                let next = Table(.header)
                table.entries[leaf.decoded] = .table(next)
                current = next
            case .table(let existing) where existing.origin == .implicit:
                existing.origin = .header
                current = existing
            default:
                return .init(offset: leaf.offset, message: "This TOML table is already defined or uses an existing key.")
            }
            return nil
        }
    }

    enum KeyPathLookup: Equatable, Sendable { case found(String), noKey, arrayTable, ambiguous, unavailable }
    enum KeyLocation: Equatable, Sendable { case found(Int), invalidPath, missing, arrayTable, ambiguous, unavailable }

    struct KeyRename: Sendable {
        let name: String
        let range: NSRange
        fileprivate let identity: Data
        fileprivate let siblingNames: Set<Data>

        func validationMessage(_ entered: String) -> String? {
            guard let candidate = Self.checkedName(entered) else { return "Enter one bare or quoted TOML key." }
            if candidate == identity { return "Choose a different key name." }
            if siblingNames.contains(candidate) { return "That key name is already used here." }
            return nil
        }

        func replacement(for entered: String) -> EditorIndentationReplacement? {
            guard validationMessage(entered) == nil else { return nil }
            let name = entered.trimmingCharacters(in: .whitespaces)
            return .init(range: range, text: name, selection: .init(location: range.location, length: name.utf16.count))
        }

        private static func checkedName(_ input: String) -> Data? {
            guard input.utf8.count <= 1_024, let path = try? EditorTOMLOutline.pathComponents(input), path.count == 1 else { return nil }
            return path.first
        }
    }

    private struct LocatedKey {
        let key: [KeyComponent]
        let identity: [Data]
        let start: Int
        let end: Int
        let acceptsEndCaret: Bool
        let isArrayTable: Bool
        let isInlineTable: Bool
        let renameRange: NSRange?

        func contains(_ selection: NSRange) -> Bool {
            start <= selection.location && NSMaxRange(selection) <= end && (selection.location < end || acceptsEndCaret)
        }
    }

    static func renameTarget(in text: String, selection: NSRange) throws -> KeyRename? {
        let length = (text as NSString).length
        guard selection.location >= 0, selection.location <= length,
              (0...(length - selection.location)).contains(selection.length),
              let locations = try locatedKeys(in: text),
              let selected = locations.first(where: { key in
                  guard let range = key.renameRange else { return false }
                  return range.location <= selection.location && NSMaxRange(selection) <= NSMaxRange(range)
              }),
              let range = selected.renameRange, let leaf = selected.key.last,
              !hasConflictingInlineScope(selected.identity, in: locations)
        else { return nil }
        var siblings = Set<Data>()
        var ancestors = Set<[Data]>()
        let parent = selected.identity.dropLast()
        for item in locations {
            try Task.checkCancellation()
            guard item.start != selected.start else { continue }
            if item.identity.starts(with: selected.identity) { return nil }
            if selected.identity.starts(with: item.identity) {
                guard !item.isArrayTable, item.renameRange == nil, ancestors.insert(item.identity).inserted else { return nil }
            }
            if item.identity.count > parent.count && item.identity.starts(with: parent) {
                siblings.insert(item.identity[parent.count])
            }
        }
        return .init(name: leaf.spelling, range: range, identity: leaf.identity, siblingNames: siblings)
    }

    static func keyPath(in text: String, selection: NSRange) throws -> KeyPathLookup {
        guard text.utf8.count <= 1 << 20, selection.location != NSNotFound else { return .unavailable }
        let source = text as NSString
        guard selection.location >= 0, selection.location <= source.length,
              (0...(source.length - selection.location)).contains(selection.length) else { return .noKey }
        guard let locations = try locatedKeys(in: text) else { return .unavailable }
        guard let selected = locations.filter({ $0.contains(selection) }).max(by: { $0.start < $1.start })
        else { return .noKey }
        if locations.contains(where: { $0.isArrayTable && selected.identity.starts(with: $0.identity) }) { return .arrayTable }
        guard !hasConflictingInlineScope(selected.identity, in: locations),
              locations.filter({ $0.identity == selected.identity }).count == 1 else { return .ambiguous }
        let path = selected.key.map(\.spelling).joined(separator: ".")
        return path.utf8.count <= 4_096 ? .found(path) : .unavailable
    }

    static func location(of path: String, in text: String) throws -> KeyLocation {
        guard let identity = try pathComponents(path) else { return .invalidPath }
        guard let locations = try locatedKeys(in: text) else { return .unavailable }
        if locations.contains(where: { $0.isArrayTable && identity.starts(with: $0.identity) }) { return .arrayTable }
        if hasConflictingInlineScope(identity, in: locations) { return .ambiguous }
        let matches = locations.filter { $0.identity == identity }
        guard let first = matches.first else { return .missing }
        return matches.count == 1 ? .found(first.start) : .ambiguous
    }

    private static func hasConflictingInlineScope(_ identity: [Data], in locations: [LocatedKey]) -> Bool {
        locations.contains { table in
            table.isInlineTable && identity.starts(with: table.identity) && locations.contains { other in
                !(table.start..<table.end).contains(other.start) && other.identity.starts(with: table.identity)
            }
        }
    }

    private static func pathComponents(_ input: String) throws -> [Data]? {
        guard input.utf8.count <= 4_096,
              input.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let augmented = input.trimmingCharacters(in: .whitespaces) + "="
        let source = augmented as NSString
        guard case .tokens(let tokens) = TextSyntax.contextTokens(augmented, language: .toml, cancelled: { Task.isCancelled })
        else { try Task.checkCancellation(); return nil }
        var quoted: [Int: TextSyntaxToken] = [:]
        for token in tokens where token.kind == .string { quoted[token.range.location] = token }
        guard let statement = Statement(source, at: 0, opaque: quoted, capturesComponents: true, maximumKeyUnits: 4_097),
              statement.kind == .property, statement.end == source.length else { return nil }
        return keyComponents(of: statement, in: source)?.map(\.identity)
    }

    private static func keyComponents(of statement: Statement, in source: NSString) -> [KeyComponent]? {
        let components = statement.components.compactMap { KeyComponent(source.substring(with: $0)) }
        return components.count == statement.components.count && !components.isEmpty ? components : nil
    }

    private static func locatedKeys(in text: String) throws -> [LocatedKey]? {
        guard text.utf8.count <= 1 << 20 else { return nil }
        let source = text as NSString
        guard case .tokens(let tokens) = TextSyntax.contextTokens(text, language: .toml, cancelled: { Task.isCancelled })
        else { try Task.checkCancellation(); return nil }
        var statements: [Statement] = []
        let outline = scan(source, lines: .init(text), tokens: tokens, cancelled: { Task.isCancelled }) { statements.append($0) }
        try Task.checkCancellation()
        guard !outline.limited, outline.diagnostic == nil else { return nil }
        var opaque: [Int: TextSyntaxToken] = [:]
        for token in tokens where token.kind == .string || token.kind == .comment { opaque[token.range.location] = token }
        var table: [KeyComponent] = []
        var locations: [LocatedKey] = []
        for (entry, statement) in zip(outline.entries, statements) {
            try Task.checkCancellation()
            guard let components = keyComponents(of: statement, in: source) else { return nil }
            if statement.kind == .heading { table = components }
            let path = statement.kind == .heading ? table : table + components
            let end = entry.valueRange?.upperBound ?? statement.end
            let atEndOfLine = end == source.length || [10, 13].contains(source.character(at: end))
            let scan = InlineKeyScan(source: source, opaque: opaque, limit: end)
            let start = try scan.horizontalSpaces(after: statement.end)
            let isInlineTable = statement.kind == .property && scan.unit(at: start) == 123
            guard locations.count < EditorDocumentOutline.maximumEntries else { return nil }
            locations.append(.init(key: path, identity: path.map(\.identity), start: entry.offset,
                end: end, acceptsEndCaret: atEndOfLine, isArrayTable: statement.isArrayTable, isInlineTable: isInlineTable,
                renameRange: statement.kind == .property && !isInlineTable ? statement.components.last : nil))
            if isInlineTable {
                let closing = try scan.readTable(at: start, below: path, depth: 0, cancelled: { Task.isCancelled }) {
                    _, assignment, child, end, nested in
                    guard locations.count < EditorDocumentOutline.maximumEntries else { return false }
                    locations.append(.init(key: child, identity: child.map(\.identity), start: assignment.keyRange.location,
                        end: end, acceptsEndCaret: false, isArrayTable: false, isInlineTable: nested,
                        renameRange: nested ? nil : assignment.components.last))
                    return true
                }
                guard let closing,
                      try scan.trivia(after: closing) == end else { return nil }
            }
        }
        return locations
    }

    private struct InlineKeyScan {
        let source: NSString
        let opaque: [Int: TextSyntaxToken]
        let limit: Int

        func unit(at offset: Int) -> UInt16? { offset < limit ? source.character(at: offset) : nil }

        func horizontalSpaces(after offset: Int) throws -> Int {
            var cursor = offset
            while unit(at: cursor).map(EditorLexicalCursor.horizontal) == true {
                if cursor.isMultiple(of: 256) { try Task.checkCancellation() }
                cursor += 1
            }
            return cursor
        }

        func trivia(after offset: Int) throws -> Int {
            var cursor = offset
            while let next = unit(at: cursor) {
                if cursor.isMultiple(of: 256) { try Task.checkCancellation() }
                if opaque[cursor]?.kind == .comment, let token = opaque[cursor] {
                    cursor = NSMaxRange(token.range)
                } else if EditorLexicalCursor.horizontal(next) || next == 10 || next == 13 {
                    cursor += 1
                } else {
                    break
                }
            }
            return cursor
        }

        /// Values may contain independent inline tables, including inside arrays.
        /// Each brace pair has its own immutable namespace after it closes.
        func checkDefinitions(startingAt start: Int, counted: inout Int, cancelled: () -> Bool) -> (KeySpace.Diagnosis?, Bool) {
            var cursor = start, nextPoll = start
            var inspected = Set<Int>()
            var issue: KeySpace.Diagnosis?
            while cursor < limit {
                if cursor >= nextPoll {
                    if cancelled() { return (nil, true) }
                    nextPoll = cursor + 256
                }
                if let token = opaque[cursor] {
                    cursor = NSMaxRange(token.range)
                    continue
                }
                if unit(at: cursor) == 123, inspected.insert(cursor).inserted {
                    var namespaces: [Int: KeySpace] = [:]
                    var earliest: KeySpace.Diagnosis?
                    guard (try? readTable(at: cursor, below: [], depth: 0, cancelled: cancelled, observing: {
                        scope, assignment, child, _, _ in
                        guard counted < EditorDocumentOutline.maximumEntries else { return false }
                        counted += 1
                        inspected.insert(scope)
                        let keySpace = namespaces[scope] ?? KeySpace()
                        namespaces[scope] = keySpace
                        let relative = Array(child.suffix(assignment.components.count))
                        if let found = keySpace.observe(assignment, components: relative),
                           earliest.map({ found.offset < $0.offset }) ?? true {
                            earliest = found
                        }
                        return !keySpace.limited
                    })) != nil else { return (issue, true) }
                    if let earliest, issue.map({ earliest.offset < $0.offset }) ?? true { issue = earliest }
                }
                cursor += 1
            }
            return (issue, false)
        }

        func readTable(at opening: Int, below path: [KeyComponent], depth: Int, cancelled: () -> Bool,
            observing: (Int, Statement, [KeyComponent], Int, Bool) -> Bool) throws -> Int? {
            guard depth < 32 else { return nil }
            var cursor = try trivia(after: opening + 1)
            while unit(at: cursor) != 125 {
                try Task.checkCancellation()
                guard cursor < limit, !cancelled(),
                      let assignment = Statement(source, at: cursor, opaque: opaque, capturesComponents: true),
                      assignment.kind == .property, assignment.end <= limit,
                      let key = keyComponents(of: assignment, in: source) else { return nil }
                let child = path + key
                let value = try horizontalSpaces(after: assignment.end)
                let nested = unit(at: value) == 123
                let end = try nested
                    ? readTable(at: value, below: child, depth: depth + 1, cancelled: cancelled, observing: observing)
                    : endOfValue(at: value)
                guard let end, observing(opening, assignment, child, end, nested) else { return nil }
                cursor = try trivia(after: end)
                if unit(at: cursor) == 125 { break }
                guard unit(at: cursor) == 44 else { return nil }
                cursor = try trivia(after: cursor + 1)
            }
            return cursor + 1
        }

        private func endOfValue(at start: Int) throws -> Int? {
            if let token = opaque[start], token.kind == .string { return NSMaxRange(token.range) }
            var cursor = start, end = start
            var closings: [UInt16] = []
            while let next = unit(at: cursor) {
                if cursor.isMultiple(of: 256) { try Task.checkCancellation() }
                if let token = opaque[cursor] {
                    if closings.isEmpty {
                        if token.kind == .comment { break }
                        return nil
                    }
                    cursor = NSMaxRange(token.range)
                    end = cursor
                    continue
                }
                if closings.isEmpty, [10, 13, 44, 125].contains(next) { break }
                switch next {
                case 91, 123:
                    guard closings.count < 64, cursor == start && next == 91 || !closings.isEmpty else { return nil }
                    closings.append(next == 91 ? 93 : 125)
                case 93, 125:
                    guard closings.popLast() == next else { return nil }
                    if closings.isEmpty { return cursor + 1 }
                case 61 where closings.isEmpty: return nil
                default: break
                }
                cursor += 1
                if !EditorLexicalCursor.horizontal(next) { end = cursor }
            }
            return closings.isEmpty && end > start ? end : nil
        }
    }

    private struct KeyComponent {
        let spelling: String
        let identity: Data

        init?(_ spelling: String) {
            self.spelling = spelling
            switch spelling.first {
            case "\"":
                guard let value = Self.basicString(spelling) else { return nil }
                identity = Data(value.utf8)
            case "'":
                let literal = spelling.dropFirst().dropLast()
                guard literal.unicodeScalars.allSatisfy({ $0.value == 9 || ($0.value >= 32 && $0.value != 127) }) else { return nil }
                identity = Data(literal.utf8)
            default: identity = Data(spelling.utf8)
            }
        }

        private static func basicString(_ spelling: String) -> String? {
            let units = Array(spelling.unicodeScalars.dropFirst().dropLast())
            var value = String.UnicodeScalarView()
            var offset = 0
            while offset < units.count {
                let unit = units[offset]
                offset += 1
                if unit.value != 92 {
                    guard unit.value == 9 || (unit.value >= 32 && unit.value != 127) else { return nil }
                    value.append(unit)
                    continue
                }
                guard offset < units.count else { return nil }
                let escaped = units[offset]
                offset += 1
                let code: UInt32
                switch escaped {
                case "b": code = 8
                case "t": code = 9
                case "n": code = 10
                case "f": code = 12
                case "r": code = 13
                case "e": code = 27
                case "\"", "\\": code = escaped.value
                case "x", "u", "U":
                    let width = escaped == "x" ? 2 : escaped == "u" ? 4 : 8
                    guard offset + width <= units.count else { return nil }
                    let digits = units[offset..<offset + width]
                    guard digits.allSatisfy({ (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value) }),
                          let scalar = UInt32(String(String.UnicodeScalarView(digits)), radix: 16) else { return nil }
                    code = scalar
                    offset += width
                default: return nil
                }
                guard let scalar = UnicodeScalar(code) else { return nil }
                value.append(scalar)
            }
            return String(value)
        }
    }
}
