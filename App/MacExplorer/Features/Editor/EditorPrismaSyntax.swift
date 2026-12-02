import Foundation

/// Reads the schema as an open text buffer. Declarations describe written
/// source and do not depend on a project, database, configuration or CLI.
enum EditorPrismaSyntax {
    private static let limited = EditorDocumentOutline(availability: .limited, entries: [])
    private static let scalars: Set<String> = [
        "BigInt", "Boolean", "Bytes", "DateTime", "Decimal", "Float", "Int", "Json", "String", "Unsupported", "Uuid",
    ]
    private static let functions: Set<String> = ["autoincrement", "cuid", "dbgenerated", "env", "now", "ulid", "uuid"]

    static func color(_ units: [UInt16], stylesWords: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(units, lines: nil, stylesWords: stylesWords, cancelled: cancelled).syntax
    }

    static func prepare(_ text: String, lines: EditorLineIndex, cancelled: @Sendable () -> Bool)
        -> (TextSyntaxResult, EditorDocumentOutline) {
        let result = scan(Array(text.utf16), lines: lines, stylesWords: true, cancelled: cancelled)
        return (result.syntax, result.outline)
    }

    static func findType(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                         cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let unavailable = EditorDraftReferenceResult.unavailable("Traverse couldn’t check the complete Prisma schema.")
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else { return unavailable }
        let result = scan(Array(draft.utf16), lines: nil, stylesWords: false, collectingTypes: true, cancelled: cancelled)
        guard !cancelled(), result.outline.availability == .ready else { return unavailable }
        guard let selected = result.types.first(where: { $0.range.contains(caret) || $0.range.upperBound == caret }) else {
            return .unavailable("Place the caret on a Prisma type declaration or a field’s type name.")
        }
        let declared = result.types.filter { $0.declaration && $0.name == selected.name }
        guard declared.count == 1 else {
            return .unavailable(declared.isEmpty ? "This type has no declaration in the open schema."
                : "This schema contains more than one declaration with that name.")
        }
        let matches = direction == .target ? declared : result.types.filter { !$0.declaration && $0.name == selected.name }
        guard !matches.isEmpty else { return .unavailable("This type has no field references in the open schema.") }
        return .locations(matches.map { NSRange(location: $0.range.lowerBound, length: $0.range.count) },
            named: selected.name, in: draft)
    }

    private struct TypeSite {
        let name: String
        let range: Range<Int>
        let declaration: Bool
    }

    private struct Scan {
        let syntax: TextSyntaxResult
        let outline: EditorDocumentOutline
        let types: [TypeSite]

        init(_ syntax: TextSyntaxResult, _ outline: EditorDocumentOutline, types: [TypeSite] = []) {
            self.syntax = syntax; self.outline = outline; self.types = types
        }
    }

    private static func scan(_ units: [UInt16], lines: EditorLineIndex?, stylesWords: Bool,
        collectingTypes: Bool = false, cancelled: @Sendable () -> Bool) -> Scan {
        guard !cancelled() else { return .init(.plain(.cancelled), limited) }
        return withoutActuallyEscaping(cancelled) { check in
            var scanner = Scanner(cursor: .init(units, cancelled: check), lines: lines, stylesWords: stylesWords,
                collectingTypes: collectingTypes)
            do {
                try scanner.read()
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return .init(syntax, limited) }
                return .init(syntax, .init(availability: scanner.incomplete ? .limited : .ready,
                    entries: scanner.entries, scopes: scanner.scopes), types: scanner.types ?? [])
            } catch let stop as EditorLexicalStop { return .init(stop.result, limited) }
            catch let stop as TextSyntaxResult.Fallback { return .init(.plain(stop), limited) }
            catch { return .init(.plain(.cancelled), limited) }
        }
    }

    private enum Form: String {
        case datasource, generator, model, view, type, `enum`
        var kind: EditorDocumentOutline.Entry.Kind { self == .datasource || self == .generator ? .heading : .type }
        var supportsMixin: Bool { self == .model || self == .type || self == .enum }
        var hasTypedFields: Bool { self == .model || self == .view || self == .type }
    }

    private struct Header {
        let form: Form
        var name: Range<Int>?
        var includesMixin = false
    }

    private struct Block {
        let form: Form
        let entry: EditorDocumentOutline.Entry?
        let openingLine: Int?
    }

    private struct Scanner {
        var cursor: EditorLexicalCursor
        let lines: EditorLineIndex?
        let stylesWords: Bool
        var entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        private(set) var types: [TypeSite]?
        var incomplete: Bool { limited || !closers.isEmpty || header != nil }
        private var header: Header?, block: Block?
        private var closers: [UInt16] = []
        private var limited = false, beginsStatement = true

        init(cursor: EditorLexicalCursor, lines: EditorLineIndex?, stylesWords: Bool, collectingTypes: Bool) {
            self.cursor = cursor; self.lines = lines; self.stylesWords = stylesWords
            types = collectingTypes ? [] : nil
        }

        mutating func read() throws {
            while cursor.index < cursor.units.count {
                let start = cursor.index, unit = cursor.units[start]
                if EditorLexicalCursor.white(unit) {
                    if unit == 10 || unit == 13 { beginsStatement = true }
                    try cursor.advance(); continue
                }
                if unit == 47, cursor.at(start + 1, 47) {
                    try cursor.consumeLineComment()
                    try cursor.emit(start, .comment)
                    continue
                }
                if unit == 47, cursor.at(start + 1, 42) {
                    if try !cursor.consumeNestedBlockComment() { limited = true }
                    try cursor.emit(start, .comment)
                    if cursor.units[start..<cursor.index].contains(where: { $0 == 10 || $0 == 13 }) { beginsStatement = true }
                    continue
                }
                if unit == 34 {
                    if try !readString() { limited = true }
                    try cursor.emit(start, .string)
                    header = nil
                } else if unit == 64 {
                    try readAttribute(at: start)
                    header = nil
                } else if try cursor.consumeIdentifier() {
                    try readWord(at: start)
                } else if EditorLexicalCursor.digit(unit) {
                    guard let end = EditorLexicalCursor.scriptNumberEnd(cursor.units, at: start,
                        allowsBinary: false, cancelled: cursor.cancelled) else { throw EditorLexicalStop.cancelled }
                    try cursor.advance(end - start)
                    if stylesWords { try cursor.emit(start, .number) }
                    header = nil
                } else {
                    try punctuation(unit, at: start)
                    beginsStatement = unit == 123
                    continue
                }
                beginsStatement = false
            }
        }

        private mutating func readString() throws -> Bool {
            try cursor.advance()
            while cursor.index < cursor.units.count {
                let unit = cursor.units[cursor.index]
                guard unit != 10 && unit != 13 else { return false }
                try cursor.advance()
                if unit == 34 { return true }
                if unit == 92, cursor.index < cursor.units.count, !cursor.at(cursor.index, 10), !cursor.at(cursor.index, 13) {
                    try cursor.advance()
                }
            }
            return false
        }

        private mutating func readAttribute(at start: Int) throws {
            try cursor.advance(cursor.at(start + 1, 64) ? 2 : 1)
            guard try cursor.consumeIdentifier() else { try cursor.emit(start, .punctuation); return }
            while cursor.at(cursor.index, 46), cursor.index + 1 < cursor.units.count,
                  EditorLexicalCursor.asciiIdentifierStart(cursor.units[cursor.index + 1]) {
                try cursor.advance()
                _ = try cursor.consumeIdentifier()
            }
            if stylesWords { try cursor.emit(start, .keyword) }
        }

        private mutating func readWord(at start: Int) throws {
            let range = start..<cursor.index
            let word = range.count <= EditorDocumentOutline.maximumTitleUnits
                ? String(decoding: cursor.units[range], as: UTF16.self) : ""
            var style: TextSyntaxToken.Kind?
            if closers.isEmpty {
                if var pending = header, pending.name == nil, !word.isEmpty {
                    if word == "mixin", !pending.includesMixin, pending.form.supportsMixin {
                        pending.includesMixin = true; style = .keyword
                    } else { pending.name = range; style = .type }
                    header = pending
                } else if beginsStatement, let form = Form(rawValue: word) {
                    header = .init(form: form); style = .keyword
                } else { header = nil }
            } else if beginsStatement, closers == [125], let block, !word.isEmpty,
                      try isMember(of: block.form) {
                _ = entry(range, depth: 1, kind: .property)
                if types != nil, block.form.hasTypedFields { try recordFieldType() }
                style = .property
            }
            if style == nil {
                if ["true", "false", "null"].contains(word) { style = .literal }
                else if scalars.contains(word) { style = .type }
                else if functions.contains(word), cursor.at(try cursor.horizontalEnd(cursor.index), 40) { style = .function }
            }
            if stylesWords, let style { try cursor.emit(start, style) }
        }

        private mutating func isMember(of form: Form) throws -> Bool {
            if form == .enum { return true }
            let following = try cursor.horizontalEnd(cursor.index)
            if form == .datasource || form == .generator { return cursor.at(following, 61) }
            return following > cursor.index && following < cursor.units.count
                && EditorLexicalCursor.asciiIdentifierStart(cursor.units[following])
        }

        private mutating func recordFieldType() throws {
            let start = try cursor.horizontalEnd(cursor.index)
            var end = start
            while end < cursor.units.count, EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[end]) {
                try cursor.poll()
                end += 1
                guard end - start <= EditorDocumentOutline.maximumTitleUnits else { return }
            }
            guard end > start,
                  end == cursor.units.count || EditorLexicalCursor.white(cursor.units[end]) || [63, 91, 64, 125].contains(cursor.units[end])
            else { return }
            recordType(start..<end, declaration: false)
        }

        private mutating func recordType(_ range: Range<Int>, declaration: Bool) {
            guard let count = types?.count else { return }
            guard count < 4_096 else { limited = true; return }
            let name = String(decoding: cursor.units[range], as: UTF16.self)
            guard !EditorPrismaSyntax.scalars.contains(name) else { return }
            types?.append(.init(name: name, range: range, declaration: declaration))
        }

        private mutating func entry(_ range: Range<Int>, depth: Int, kind: EditorDocumentOutline.Entry.Kind)
            -> EditorDocumentOutline.Entry? {
            guard let lines, let location = lines.location(at: range.lowerBound) else { return nil }
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return nil }
            let value = EditorDocumentOutline.Entry(title: String(decoding: cursor.units[range], as: UTF16.self),
                line: location.line, offset: range.lowerBound, depth: depth, kind: kind)
            entries.append(value)
            return value
        }

        private mutating func punctuation(_ unit: UInt16, at start: Int) throws {
            switch unit {
            case 40, 91, 123:
                guard closers.count < 128 else { throw TextSyntaxResult.Fallback.stringNesting }
                if unit == 123, closers.isEmpty, let header, let name = header.name {
                    block = .init(form: header.form, entry: entry(name, depth: 0, kind: header.form.kind),
                                  openingLine: lines?.location(at: start)?.line)
                    if header.form.kind == .type { recordType(name, declaration: true) }
                }
                closers.append(unit == 40 ? 41 : unit == 91 ? 93 : 125)
            case 41, 93, 125:
                if closers.last == unit {
                    closers.removeLast()
                    if closers.isEmpty, let block {
                        if let entry = block.entry {
                            scopes.append(.init(entry: entry, end: start, contentStartsAfterLine: block.openingLine))
                        }
                        self.block = nil
                    }
                } else {
                    limited = true; block = nil
                    if unit == 125 { closers.removeAll(keepingCapacity: true) }
                }
            default: break
            }
            header = nil
            try cursor.advance()
            if [40, 41, 44, 45, 46, 58, 61, 63, 91, 93, 123, 125].contains(unit) { try cursor.emit(start, .punctuation) }
        }
    }
}
