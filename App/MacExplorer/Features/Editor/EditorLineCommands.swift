import ExplorerCore
import Foundation
import FileOperations

enum EditorLineCommand: Equatable, Sendable {
    case duplicateSelectedLines, duplicateSelectedLinesUp, moveLinesUp, moveLinesDown
    case insertLineBelow, insertLineAbove
    case toggleLineComment(EditorLineCommentStyle)
    case formatJSON(EditorJSONFormat, allowsComments: Bool = false)
    case compactJSONRecords
    case repairJSONPunctuation(LocalJSONCheck.PunctuationRepair, allowsComments: Bool)
    case insertXMLClosingTag(EditorMarkupSyntax.MissingClosingTag)
    case moveJSONItem(LocalJSONCheck.SiblingDirection, allowsComments: Bool)
    case sortJSONObjectProperties(allowsComments: Bool)
    case sortSelectedLines(descending: Bool)
    case removeDuplicateLines
    case deleteSelectedLines
    case joinSelectedLines
    case reverseSelectedLines
    case transformCase(TextCaseStyle)
    case trimTrailingWhitespace
    case convertIndentation(EditorIndentationConversion, width: Int, language: TextSyntaxLanguage = .plain)
    case surroundSelection(EditorSurroundingPair)
    case insertHTMLElement(EditorHTMLElement)
    case htmlLink(String)
    case markdownFormat(EditorMarkdownFormat)
    case markdownLink(String)
    case followMarkdownHeading
    case markdownBlockStyle(EditorMarkdownBlockStyle)
    case toggleMarkdownTask
    case markdownTable(EditorMarkdownTableAction)
    case insertSnippet(EditorCodeSnippet, EditorIndentationPreferences)
    case insertPythonDocstring(EditorDocumentOutline.Scope)
    case navigateBrackets(EditorBracketNavigation, TextSyntaxLanguage)
    case expandSelection, selectCodeNamesInScope
    case resolveConflict(EditorConflictMarkers.Resolution)
    case applyComparedChange(EditorComparisonApplication)

    var changesText: Bool {
        switch self {
        case .navigateBrackets, .expandSelection, .selectCodeNamesInScope, .followMarkdownHeading: false
        default: true
        }
    }
}

extension EditorDiagnostic {
    func repair(in language: TextSyntaxLanguage) -> (title: String, command: EditorLineCommand)? {
        switch language {
        case .json, .jsonc:
            guard let jsonRepair else { return nil }
            let title: String
            switch jsonRepair.kind {
            case .insert(.colon): title = "Insert Missing Colon"
            case .insert(.comma): title = "Insert Missing Comma"
            case .insert(.closingBrace): title = "Insert Closing Brace"
            case .insert(.closingBracket): title = "Insert Closing Bracket"
            case .removeTrailingComma: title = "Remove Trailing Comma"
            }
            return (title, .repairJSONPunctuation(jsonRepair, allowsComments: language == .jsonc))
        case .xml:
            return xmlClosingTag.map { ("Insert Missing XML End Tag", .insertXMLClosingTag($0)) }
        default: return nil
        }
    }
}

enum EditorLineCommentStyle: String, Sendable {
    case slash = "//", hash = "#", dash = "--", semicolon = ";", doubleSemicolon = ";;", bang = "!"
    case haskell
    case html = "<!--"
    case cssBlock = "/*"

    var prefix: String { self == .haskell ? Self.dash.rawValue : rawValue }
    var suffix: String? {
        switch self {
        case .html: "-->"
        case .cssBlock: "*/"
        default: nil
        }
    }
}

struct EditorCodeSnippet: Equatable, Sendable {
    private struct Line: Equatable, Sendable {
        let depth: Int
        let text: String

        init(_ depth: Int, _ text: String) { self.depth = depth; self.text = text }
    }

    let title: String
    let header: String
    private let body: [Line]
    private let firstField: String

    private init(_ title: String, header: String, body: String, firstField: String, closing: String? = nil) {
        self.init(title, header: header, body: [.init(1, body)], firstField: firstField, closing: closing)
    }

    private init(_ title: String, header: String, body: [Line], firstField: String, closing: String? = nil) {
        self.title = title; self.header = header; self.firstField = firstField
        if let end = closing ?? (header.hasSuffix("{") ? "}" : nil) {
            self.body = body + [.init(0, end)]
        } else { self.body = body }
    }

    static func available(for language: TextSyntaxLanguage) -> [Self] {
        if language == .python {
            return [
                .init("If Statement", header: "if condition:", body: "pass", firstField: "condition"),
                .init("For Loop", header: "for item in items:", body: "pass", firstField: "items"),
                .init("Function", header: "def name():", body: "pass", firstField: "name"),
                .init("Async Function", header: "async def name():", body: "pass", firstField: "name"),
                .init("Class", header: "class ClassName:", body: "pass", firstField: "ClassName"),
                .init("With Statement", header: "with resource as handle:", body: "pass", firstField: "resource"),
                .init("Try / Except", header: "try:", body: [.init(1, "pass"), .init(0, "except ValueError:"), .init(1, "pass")],
                    firstField: "pass"),
                .init("Match Statement (Python 3.10+)", header: "match value:", body: [.init(1, "case _:"), .init(2, "pass")],
                    firstField: "value")
            ]
        }
        if language == .gdScript {
            return [
                .init("If Statement", header: "if condition:", body: "pass", firstField: "condition"),
                .init("For Loop", header: "for item in items:", body: "pass", firstField: "items"),
                .init("Function", header: "func name() -> void:", body: "pass", firstField: "name"),
                .init("Static Function", header: "static func name() -> void:", body: "pass", firstField: "name"),
                .init("Class", header: "class ClassName:", body: "pass", firstField: "ClassName")
            ]
        }
        if language == .lua {
            return [
                .init("If Statement", header: "if condition then", body: "", firstField: "condition", closing: "end"),
                .init("For Loop", header: "for index, item in ipairs(items) do", body: "", firstField: "items", closing: "end"),
                .init("Local Function", header: "local function name()", body: "", firstField: "name", closing: "end")
            ]
        }
        let condition: String, loop: String, function: String
        switch language {
        case .swift: (condition, loop, function) = ("condition", "item in items", "func name()")
        case .rust: (condition, loop, function) = ("condition", "item in items", "fn name()")
        case .go: (condition, loop, function) = ("condition", "_, item := range items", "func name()")
        case .javascript, .typescript:
            (condition, loop, function) = ("(condition)", "(const item of items)", "function name()")
        default: return []
        }
        var snippets: [Self] = [
            .init("If Statement", header: "if \(condition) {", body: "", firstField: "condition"),
            .init("For Loop", header: "for \(loop) {", body: "", firstField: "items"),
            .init("Function", header: function + " {", body: "", firstField: "name")
        ]
        if language == .swift {
            snippets.append(.init("Do / Catch", header: "do {", body: [.init(1, "try operation()"), .init(0, "} catch {"), .init(1, "")],
                firstField: "operation"))
        }
        if language == .rust {
            snippets.append(.init("Match Expression", header: "match value {", body: "_ => (),", firstField: "value"))
        }
        return snippets
    }

    static func blankIndent(in source: NSString, line range: NSRange) -> String? {
        guard range.length <= 512 else { return nil }
        let prefix = source.substring(with: range)
        return prefix.utf8.allSatisfy { $0 == 32 || $0 == 9 } ? prefix : nil
    }

    func insertion(at range: NSRange, indent: String, preferences: EditorIndentationPreferences) -> EditorIndentationReplacement? {
        guard preferences.isValid else { return nil }
        var selection: NSRange?
        var replacement = ""
        for (index, line) in ([Line(0, header)] + body).enumerated() {
            if index > 0 { replacement += "\n" }
            replacement += preferences.extendingIndentation(indent, by: line.depth)
            if selection == nil {
                let field = (line.text as NSString).range(of: firstField)
                if field.location != NSNotFound {
                    selection = .init(location: range.location + replacement.utf16.count + field.location, length: field.length)
                }
            }
            replacement += line.text
        }
        guard let selection else { return nil }
        return .init(range: range, text: replacement, selection: selection)
    }
}

/// Uses the existing Foundation-only range/text/selection proposal. The caller
/// retains the exact original snapshot, generation, native admission and Undo.
enum EditorLineCommandPlan: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Refusal: Equatable, Sendable {
        case invalidSelection, nonCanonicalText, tooLarge, cannotFormatJSON, noJSONBlock
        case indentationLiteralContext
        case noJSONPunctuationRepair(LocalJSONCheck.PunctuationRepair.Kind)
        case noJSONItemMove(LocalJSONCheck.SiblingMoveUnavailability)
        case noJSONObjectSort(LocalJSONCheck.ObjectSortUnavailability)
        case jsonSyntaxIssue(EditorDiagnostic)
        case noMatchingBracket, noEnclosingBrackets, noCompleteConflict, noXMLClosingTag, noOtherCodeNames, tooManyCodeNames
        case noMarkdownFormat(EditorMarkdownFormat)
        case noMarkdownLink
        case markdownHeadingLink(EditorMarkdownPreview.HeadingLink.Unavailability)
        case invalidHTMLLink
        case noMarkdownBlockStyle
        case noMarkdownCodeBlock
        case noMarkdownTask
        case noMarkdownTable(EditorMarkdownTableAction)
    }
    case unchanged
    case select(NSRange)
    case selectCodeNames([NSRange], origin: NSRange, scopeName: String)
    case refused(Refusal)
    case replace(EditorIndentationReplacement)
    var description: String { "<editor line command plan>" }
    var debugDescription: String { description }
}

/// Pure LF-buffer operations. No AppKit, FileOperations, file URL, I/O, attributes,
/// document format mutation or secondary Undo implementation.
enum EditorLineCommands {
    private static func convertIndentation(_ conversion: EditorIndentationConversion, width: Int, input: NSString,
        lines: ArraySlice<Int>, range: NSRange, selection: NSRange, literals: [NSRange], growthBudget: Int) -> EditorLineCommandPlan {
        let limit = NSMaxRange(range)
        let selectionEnd = NSMaxRange(selection)
        var rendered = ""
        var lastEditEnd = range.location
        var convertedStart = selection.location, convertedEnd = selectionEnd
        var growth = 0
        var literal = 0
        for line in lines {
            if Task.isCancelled { return .unchanged }
            while literal < literals.count, NSMaxRange(literals[literal]) <= line { literal += 1 }
            // A multiline string's closing line can also determine how the
            // language interprets its indentation. Keep that line intact.
            if literal < literals.count, literals[literal].location < line { continue }
            var position = line, columns = 0
            var startColumn = 0, endColumn = 0
            while position < limit {
                if position == selection.location { startColumn = columns }
                if position == selectionEnd { endColumn = columns }
                let character = input.character(at: position)
                if character == 32 { columns += 1 }
                else if character == 9 { columns += width - columns % width }
                else { break }
                position += 1
            }
            guard position > line else { continue }
            let convertedLength = conversion.offset(for: columns, indentation: columns, width: width, roundUp: false)
            let delta = convertedLength - (position - line)
            growth += delta
            guard growth <= growthBudget else { return .refused(.tooLarge) }
            let oldIndentation = input.substring(with: .init(location: line, length: position - line))
            let replacement = conversion.render(columns: columns, width: width)
            guard oldIndentation != replacement else { continue }
            // Preserve the selected content. An endpoint inside spaces that
            // become one tab rounds outward to the nearest available boundary.
            func shift(offset: Int, column: Int, end: Bool) -> Int {
                if offset <= line { return 0 }
                if offset >= position { return delta }
                return conversion.offset(for: column, indentation: columns, width: width, roundUp: end) - (offset - line)
            }
            convertedStart += shift(offset: selection.location, column: startColumn, end: false)
            convertedEnd += shift(offset: selectionEnd, column: endColumn, end: selection.length > 0)
            rendered += input.substring(with: .init(location: lastEditEnd, length: line - lastEditEnd))
            rendered += replacement
            lastEditEnd = position
        }
        guard lastEditEnd != range.location else { return .unchanged }
        rendered += input.substring(with: .init(location: lastEditEnd, length: limit - lastEditEnd))
        return .replace(.init(range: range, text: rendered,
            selection: .init(location: convertedStart, length: convertedEnd - convertedStart)))
    }

    static func plan(_ command: EditorLineCommand, text: String, selection: NSRange,
                     maximumBytes: Int, structure: EditorSelectionStructure? = nil,
                     codeNames: EditorCodeNameSearch.ScopeSelection? = nil) -> EditorLineCommandPlan {
        let currentBytes = text.utf8.count
        guard maximumBytes >= 0, currentBytes <= maximumBytes else { return .refused(.tooLarge) }
        let input = text as NSString
        // Subtraction precedes addition, including for NSNotFound / Int.max.
        guard selection.location >= 0, selection.length >= 0,
              selection.location <= input.length,
              selection.length <= input.length - selection.location else { return .refused(.invalidSelection) }
        let selectionEnd = selection.location + selection.length
        func scalarBoundary(_ offset: Int, in source: NSString) -> Bool {
            guard offset > 0, offset < source.length else { return true }
            return !((0xD800...0xDBFF).contains(source.character(at: offset - 1))
                     && (0xDC00...0xDFFF).contains(source.character(at: offset)))
        }
        guard scalarBoundary(selection.location, in: input), scalarBoundary(selectionEnd, in: input) else {
            return .refused(.invalidSelection)
        }
        // Opened documents and native CRLF paste are already canonicalized by
        // the owner / insertText. Normalizing here would invalidate native offsets.
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0, 13, 0x85, 0x2028, 0x2029: return .refused(.nonCanonicalText)
            default: break
            }
        }
        if case .navigateBrackets(let operation, let language) = command {
            return operation.plan(text: text, selection: selection, language: language)
        }
        if case .repairJSONPunctuation(let repair, let allowsComments) = command {
            return EditorJSONFormatting.repair(repair, in: text, maximumBytes: maximumBytes, allowsComments: allowsComments)
        }
        if case .moveJSONItem(let direction, let allowsComments) = command {
            guard let move = try? LocalJSONCheck.prepareSiblingMove(in: text, selection: selection,
                direction: direction, allowsComments: allowsComments) else { return .unchanged }
            switch move {
            case .unavailable(let reason): return .refused(.noJSONItemMove(reason))
            case .move(let edit):
                if input.substring(with: edit.range).utf16.elementsEqual(edit.text.utf16) { return .select(edit.selection) }
                return .replace(.init(range: edit.range, text: edit.text, selection: edit.selection))
            }
        }
        if case .sortJSONObjectProperties(let allowsComments) = command {
            guard let sorted = try? LocalJSONCheck.prepareObjectPropertySort(in: text, selection: selection,
                allowsComments: allowsComments) else { return .unchanged }
            switch sorted {
            case .unavailable(let reason): return .refused(.noJSONObjectSort(reason))
            case .sorted(let edit): return .replace(.init(range: edit.range, text: edit.text, selection: edit.selection))
            }
        }

        let index = EditorLineIndex(text)
        // Ending at the following line's start excludes that line. A caret at
        // EOF after a final LF addresses the real trailing empty logical line.
        let lastOffset = selection.length == 0 ? selection.location : selectionEnd - 1
        guard let firstLocation = index.location(at: selection.location),
              let lastLocation = index.location(at: lastOffset) else { return .refused(.invalidSelection) }
        let first = firstLocation.line - 1, last = lastLocation.line - 1
        let blockStart = index.starts[first]
        func hasFollowingLine(_ line: Int) -> Bool { line + 1 < index.starts.count }
        func contentEnd(_ line: Int) -> Int {
            hasFollowingLine(line) ? index.starts[line + 1] - 1 : input.length
        }
        func fullEnd(_ line: Int) -> Int {
            hasFollowingLine(line) ? index.starts[line + 1] : input.length
        }
        let bodyRange = NSRange(location: blockStart, length: contentEnd(last) - blockStart)
        let blockEnd = fullEnd(last)
        let bodyUnits = bodyRange.length
        let relativeStart = selection.location - blockStart
        let relativeEnd = selectionEnd - blockStart
        func movedSelection(start: Int, trailingLF: Bool) -> NSRange {
            let capacity = bodyUnits + (trailingLF ? 1 : 0)
            let lower = min(relativeStart, capacity), upper = min(relativeEnd, capacity)
            return NSRange(location: start + lower, length: upper - lower)
        }
        func propose(range: NSRange, replacement: String, resultSelection: NSRange) -> EditorLineCommandPlan {
            let old = input.substring(with: range)
            // Canonically equivalent Unicode is insufficient: line movement
            // must retain the actual code units and may swap NFC/NFD spellings.
            let identical = replacement.utf16.elementsEqual(old.utf16)
            let added = replacement.utf8.count, removed = old.utf8.count
            guard added <= maximumBytes, currentBytes - removed <= maximumBytes - added else {
                return .refused(.tooLarge)
            }
            let resultLength = input.length - range.length + replacement.utf16.count
            guard resultSelection.location >= 0, resultSelection.length >= 0,
                  resultSelection.location <= resultLength,
                  resultSelection.length <= resultLength - resultSelection.location else {
                return .refused(.invalidSelection)
            }
            // The resulting selection lies inside this one replacement. Check
            // its endpoints in that local UTF-16 coordinate space as well.
            let local = resultSelection.location - range.location
            let chunk = replacement as NSString
            guard local >= 0, local <= chunk.length,
                  resultSelection.length <= chunk.length - local,
                  scalarBoundary(local, in: chunk),
                  scalarBoundary(local + resultSelection.length, in: chunk) else {
                return .refused(.invalidSelection)
            }
            if identical { return resultSelection == selection ? .unchanged : .select(resultSelection) }
            return .replace(.init(range: range, text: replacement, selection: resultSelection))
        }
        func surround(opening: String, closing: String) -> EditorLineCommandPlan {
            let selected = input.substring(with: selection)
            return propose(range: selection, replacement: opening + selected + closing,
                resultSelection: .init(location: selection.location + opening.utf16.count, length: selection.length))
        }
        func lineContent(_ line: Int) -> String {
            let start = index.starts[line]
            return input.substring(with: .init(location: start, length: contentEnd(line) - start))
        }
        func replaceLineBlock(with lines: [String]) -> EditorLineCommandPlan {
            let replacement = lines.joined(separator: "\n") + (hasFollowingLine(last) ? "\n" : "")
            return propose(range: .init(location: blockStart, length: blockEnd - blockStart),
                replacement: replacement, resultSelection: .init(location: blockStart, length: replacement.utf16.count))
        }

        switch command {
        case .navigateBrackets, .repairJSONPunctuation, .moveJSONItem, .sortJSONObjectProperties: return .unchanged
        case .convertIndentation(let style, let width, let language):
            guard EditorIndentationPreferences.supportedColumns.contains(width) else { return .unchanged }
            let lines = selection.length == 0 ? 0...(index.starts.count - 1) : first...last
            let lower = index.starts[lines.lowerBound]
            let range = NSRange(location: lower, length: fullEnd(lines.upperBound) - lower)
            let literals: [NSRange]
            switch language {
            case .swift, .python, .go, .rust, .toml:
                guard case .tokens(let tokens) = TextSyntax.contextTokens(text, language: language, cancelled: { Task.isCancelled })
                else { return .refused(.indentationLiteralContext) }
                literals = tokens.compactMap { $0.kind == .string ? $0.range : nil }
            default: literals = []
            }
            return convertIndentation(style, width: width, input: input, lines: index.starts[lines], range: range,
                selection: selection, literals: literals, growthBudget: maximumBytes - currentBytes)
        case .insertXMLClosingTag(let offered):
            guard case .tokens(let tokens) = TextSyntax.color(text, language: .xml, cancelled: { Task.isCancelled }),
                  EditorMarkupSyntax.xmlOutline(input, lines: index, tokens: tokens, cancelled: { Task.isCancelled })
                    .diagnostic?.xmlClosingTag == offered,
                  let opening = index.location(at: offered.opening), let final = index.location(at: offered.insertion) else {
                return .refused(.noXMLClosingTag)
            }
            let start = index.starts[final.line - 1]
            let tail = input.substring(from: start)
            let ownLine = tail.utf16.allSatisfy { $0 == 32 || $0 == 9 }
            let openingStart = index.starts[opening.line - 1]
            let indent = input.substring(with: .init(location: openingStart, length: offered.opening - openingStart))
                .prefix { $0 == " " || $0 == "\t" }
            let insertion = ownLine ? start : offered.insertion
            let replacement = (ownLine ? String(indent) : "") + offered.text
            return propose(range: .init(location: insertion, length: offered.insertion - insertion), replacement: replacement,
                resultSelection: .init(location: insertion + replacement.utf16.count, length: 0))
        case .expandSelection:
            let fullLines = NSRange(location: blockStart, length: blockEnd - blockStart)
            return structure?.expanded(in: input, from: selection, lines: [bodyRange, fullLines]).map(EditorLineCommandPlan.select) ?? .unchanged
        case .selectCodeNamesInScope:
            guard let codeNames, let result = codeNames.query.find(in: text, within: codeNames.range, excluding: codeNames.descendants,
                limit: EditorCodeNameSearch.maximumSelectedMatches, cancelled: { Task.isCancelled }), result.matches.count > 1 else {
                return .refused(.noOtherCodeNames)
            }
            guard !result.isPartial else { return .refused(.tooManyCodeNames) }
            let length = result.name.utf16.count
            return .selectCodeNames(result.matches.map { NSRange(location: $0.offset, length: length) },
                origin: codeNames.query.origin, scopeName: codeNames.name)
        case .applyComparedChange(let edit):
            guard text.utf16.elementsEqual(edit.expectedTarget.utf16),
                  Range(edit.targetRange, in: text) != nil, let donor = Range(edit.sourceRange, in: edit.source) else {
                return .refused(.invalidSelection)
            }
            return propose(range: edit.targetRange, replacement: String(edit.source[donor]),
                resultSelection: .init(location: edit.targetRange.location, length: 0))
        case .resolveConflict(let choice):
            guard let conflict = EditorConflictMarkers.scan(text, index: index).block(containing: selection),
                  let replacement = conflict.replacement(choice, in: input) else { return .refused(.noCompleteConflict) }
            return propose(range: conflict.range, replacement: replacement,
                resultSelection: .init(location: conflict.range.location, length: 0))
        case .surroundSelection(let pair):
            guard selection.length > 0 else { return .unchanged }
            return surround(opening: pair.open, closing: pair.close)
        case .insertHTMLElement(let tag):
            return surround(opening: tag.opening, closing: tag.closing)
        case .htmlLink(let destination):
            guard let opening = EditorLinkMarkup.openingAnchor(destination) else { return .refused(.invalidHTMLLink) }
            return surround(opening: opening, closing: "</a>")
        case .markdownFormat(let format):
            guard let edit = EditorMarkdownPreview.formattingEdit(format, in: text, selection: selection) else {
                return .refused(.noMarkdownFormat(format))
            }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .markdownLink(let destination):
            guard let edit = EditorMarkdownPreview.linkEdit(destination: destination, in: text, selection: selection) else {
                return .refused(.noMarkdownLink)
            }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .followMarkdownHeading:
            guard selection.length == 0 else { return .refused(.markdownHeadingLink(.noLink)) }
            switch EditorMarkdownPreview.headingLink(in: text, at: selection.location, lines: index) {
            case .heading(let offset): return .select(.init(location: offset, length: 0))
            case .unavailable(let reason): return .refused(.markdownHeadingLink(reason))
            }
        case .markdownBlockStyle(let style):
            if style == .codeBlock {
                guard let edit = EditorMarkdownPreview.codeBlockEdit(in: text, lines: (first + 1)...(last + 1),
                    range: bodyRange, selection: selection) else { return .refused(.noMarkdownCodeBlock) }
                return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
            }
            guard first == last, let edit = EditorMarkdownPreview.blockStyleEdit(style, in: text, line: first + 1,
                range: bodyRange, selection: selection) else { return .refused(.noMarkdownBlockStyle) }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .toggleMarkdownTask:
            guard first == last, let edit = EditorMarkdownPreview.taskEdit(in: text, line: bodyRange, selection: selection) else {
                return .refused(.noMarkdownTask)
            }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .markdownTable(let action):
            guard let edit = EditorMarkdownPreview.tableEdit(action, in: text, lines: index, first: first,
                last: last, replacing: bodyRange, selection: selection) else { return .refused(.noMarkdownTable(action)) }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .insertSnippet(let snippet, let preferences):
            guard selection.length == 0, let indent = EditorCodeSnippet.blankIndent(in: input, line: bodyRange),
                  let edit = snippet.insertion(at: bodyRange, indent: indent, preferences: preferences) else { return .unchanged }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .insertPythonDocstring(let scope):
            guard selection.length == 0, let edit = scope.pythonDocstring(at: selection.location, in: input, lines: index)
            else { return .unchanged }
            return propose(range: edit.range, replacement: edit.text, resultSelection: edit.selection)
        case .formatJSON(let style, let allowsComments):
            return EditorJSONFormatting.plan(style, text: text, selection: selection, maximumBytes: maximumBytes,
                                             allowsComments: allowsComments)
        case .compactJSONRecords:
            return EditorJSONFormatting.compactRecords(in: input, selectedLines: first...last, selection: selection,
                                                       index: index, maximumBytes: maximumBytes)
        case .sortSelectedLines(let descending):
            guard first < last else { return .unchanged }
            // Natural ordering keeps item2 before item10. Equal sort keys retain
            // their original order and exact spelling; nothing is deduplicated.
            let lines = (first...last).map { ($0, lineContent($0)) }
            let locale = Locale.current
            let ordered = lines.sorted { lhs, rhs in
                let order = lhs.1.compare(rhs.1, options: [.numeric, .caseInsensitive], locale: locale)
                if order == .orderedSame { return lhs.0 < rhs.0 }
                return descending ? order == .orderedDescending : order == .orderedAscending
            }
            return replaceLineBlock(with: ordered.map(\.1))
        case .removeDuplicateLines:
            guard first < last else { return .unchanged }
            var seen = Set<Data>(), retained: [String] = []
            for line in first...last {
                guard !Task.isCancelled else { return .unchanged }
                let content = lineContent(line)
                // Data equality preserves distinct Unicode spellings and spaces.
                if seen.insert(Data(content.utf8)).inserted { retained.append(content) }
            }
            guard retained.count < last - first + 1 else { return .unchanged }
            return replaceLineBlock(with: retained)
        case .deleteSelectedLines:
            guard let plan = EditorTextTransform.deleteLineRange(in: input, selection: selection) else {
                return .unchanged
            }
            return propose(range: plan.deleteRange, replacement: "", resultSelection: NSRange(location: plan.nextCaret, length: 0))
        case .joinSelectedLines:
            let joinEndLine: Int
            if first == last {
                guard first + 1 < index.starts.count else { return .unchanged }
                joinEndLine = first + 1
            } else {
                joinEndLine = last
            }
            let blockStart = index.starts[first]
            let blockEnd = contentEnd(joinEndLine)
            let range = NSRange(location: blockStart, length: blockEnd - blockStart)
            let slice = input.substring(with: range)
            let joined = EditorTextTransform.joinLines(slice)
            guard joined != slice else { return .unchanged }
            return propose(range: range, replacement: joined,
                           resultSelection: NSRange(location: blockStart, length: (joined as NSString).length))
        case .reverseSelectedLines:
            guard first < last else { return .unchanged }
            let lines = (first...last).map(lineContent)
            let reversed = Array(lines.reversed())
            guard reversed != lines else { return .unchanged }
            return replaceLineBlock(with: reversed)
        case .transformCase(let style):
            guard selection.length > 0 else { return .unchanged }
            let slice = input.substring(with: selection)
            let transformed = EditorTextTransform.transformCase(slice, style: style)
            guard transformed != slice else { return .unchanged }
            return propose(range: selection, replacement: transformed,
                           resultSelection: NSRange(location: selection.location, length: (transformed as NSString).length))
        case .trimTrailingWhitespace:
            // This is an explicit document command, never a Save side effect.
            // Preserve newlines and nonbreaking/other Unicode whitespace.
            var removed: [NSRange] = []
            for line in index.starts.indices {
                let end = contentEnd(line)
                var start = end
                while start > index.starts[line], [9, 32].contains(input.character(at: start - 1)) { start -= 1 }
                if start < end { removed.append(.init(location: start, length: end - start)) }
            }
            guard !removed.isEmpty else { return .unchanged }
            var replacement = "", cursor = 0
            for range in removed {
                replacement += input.substring(with: .init(location: cursor, length: range.location - cursor))
                cursor = NSMaxRange(range)
            }
            replacement += input.substring(from: cursor)
            func mapped(_ offset: Int) -> Int {
                offset - removed.reduce(0) { total, range in
                    total + max(0, min(range.length, offset - range.location))
                }
            }
            let lower = mapped(selection.location), upper = mapped(selectionEnd)
            return propose(range: .init(location: 0, length: input.length), replacement: replacement,
                resultSelection: .init(location: lower, length: upper - lower))
        case .toggleLineComment(let style):
            let prefix = style.prefix, prefixLength = prefix.utf16.count
            if let suffix = style.suffix {
                let suffixLength = suffix.utf16.count
                // Block-comment style (HTML/XML <!-- ... --> or CSS /* ... */)
                let targetRange: NSRange = selection.length > 0 ? selection : bodyRange
                guard targetRange.location >= 0, NSMaxRange(targetRange) <= input.length else {
                    return .refused(.invalidSelection)
                }
                let raw = input.substring(with: targetRange)
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix(prefix) && trimmed.hasSuffix(suffix)
                    && trimmed.utf16.count >= prefixLength + suffixLength {
                    // Unwrap block comment
                    let nsRaw = raw as NSString
                    let openLoc = nsRaw.range(of: prefix).location
                    let closeRange = nsRaw.range(of: suffix, options: .backwards)
                    if openLoc != NSNotFound, closeRange.location != NSNotFound, closeRange.location >= openLoc + prefixLength {
                        var innerStart = openLoc + prefixLength
                        if innerStart < closeRange.location && nsRaw.character(at: innerStart) == 32 { innerStart += 1 }
                        var innerEnd = closeRange.location
                        if innerEnd > innerStart && nsRaw.character(at: innerEnd - 1) == 32 { innerEnd -= 1 }
                        let leading = nsRaw.substring(to: openLoc)
                        let inner = nsRaw.substring(with: NSRange(location: innerStart, length: innerEnd - innerStart))
                        let trailing = nsRaw.substring(from: NSMaxRange(closeRange))
                        let replacement = leading + inner + trailing
                        let resultSelection = selection.length == 0
                            ? NSRange(location: max(targetRange.location, min(targetRange.location + replacement.utf16.count, selection.location - (innerStart - openLoc))), length: 0)
                            : NSRange(location: targetRange.location, length: replacement.utf16.count)
                        return propose(range: targetRange, replacement: replacement, resultSelection: resultSelection)
                    }
                }
                let addition = prefix.utf8.count + suffix.utf8.count + 2
                guard addition <= maximumBytes - currentBytes else { return .refused(.tooLarge) }
                let wrapped: String
                let resultSelection: NSRange
                if selection.length > 0 {
                    wrapped = "\(prefix) \(raw) \(suffix)"
                    resultSelection = NSRange(location: targetRange.location, length: wrapped.utf16.count)
                } else {
                    // Preserve leading indentation when commenting a single line
                    var indentEnd = targetRange.location
                    while indentEnd < NSMaxRange(targetRange) && [9, 32].contains(input.character(at: indentEnd)) { indentEnd += 1 }
                    let indentLen = indentEnd - targetRange.location
                    let indent = input.substring(with: NSRange(location: targetRange.location, length: indentLen))
                    let content = input.substring(with: NSRange(location: indentEnd, length: NSMaxRange(targetRange) - indentEnd))
                    wrapped = content.isEmpty ? "\(indent)\(prefix)  \(suffix)" : "\(indent)\(prefix) \(content) \(suffix)"
                    let caret = content.isEmpty
                        ? indentEnd + prefixLength + 1
                        : max(indentEnd + prefixLength + 1, min(targetRange.location + wrapped.utf16.count, selection.location + prefixLength + 1))
                    resultSelection = NSRange(location: caret, length: 0)
                }
                return propose(range: targetRange, replacement: wrapped, resultSelection: resultSelection)
            }
            struct Line {
                let start: Int, end: Int, insertion: Int, isBlank: Bool, isCommented: Bool
            }
            let lines = (first...last).map { line -> Line in
                let start = index.starts[line], end = contentEnd(line)
                var insertion = start
                while insertion < end && [9, 32].contains(input.character(at: insertion)) { insertion += 1 }
                let commented = if style == .haskell {
                    EditorHaskellSyntax.beginsLineComment(at: insertion, end: end, unit: input.character(at:))
                } else {
                    end - insertion >= prefixLength && input.substring(with: .init(location: insertion, length: prefixLength)) == prefix
                }
                return .init(start: start, end: fullEnd(line), insertion: insertion,
                    isBlank: insertion == end, isCommented: commented)
            }
            let meaningful = lines.filter { !$0.isBlank }
            if meaningful.isEmpty && selection.length > 0 { return .unchanged }
            let removes = !meaningful.isEmpty && meaningful.allSatisfy(\.isCommented)
            var replacement = "", newCaret = selection.location, growth = 0
            for line in lines {
                // Keep blank selected lines intact. A lone caret on a blank
                // line can still insert a comment ready for typing.
                guard !line.isBlank || selection.length == 0 else {
                    replacement += input.substring(with: .init(location: line.start, length: line.end - line.start))
                    continue
                }
                let removed: Int
                let inserted: String
                if removes {
                    removed = prefixLength + (line.insertion + prefixLength < line.end
                        && input.character(at: line.insertion + prefixLength) == 32 ? 1 : 0)
                    inserted = ""
                } else {
                    removed = 0; inserted = prefix + " "
                    guard inserted.utf8.count <= maximumBytes - currentBytes - growth else { return .refused(.tooLarge) }
                    growth += inserted.utf8.count
                }
                replacement += input.substring(with: .init(location: line.start, length: line.insertion - line.start))
                    + inserted + input.substring(with: .init(location: line.insertion + removed, length: line.end - line.insertion - removed))
                if selection.length == 0, selection.location >= line.insertion {
                    newCaret = max(line.insertion, selection.location - removed) + inserted.utf16.count
                }
            }
            let resultSelection = selection.length == 0 ? NSRange(location: newCaret, length: 0)
                : NSRange(location: blockStart, length: replacement.utf16.count)
            return propose(range: .init(location: blockStart, length: blockEnd - blockStart),
                replacement: replacement, resultSelection: resultSelection)

        case .duplicateSelectedLines:
            // Count growth before constructing the copy. Every duplicate adds
            // one LF plus the selected block's body, even at unterminated EOF.
            guard let swiftBody = Range(bodyRange, in: text) else { return .refused(.invalidSelection) }
            let bodyBytes = text[swiftBody].utf8.count
            let remaining = maximumBytes - currentBytes
            guard remaining >= 1, bodyBytes <= remaining - 1 else { return .refused(.tooLarge) }
            let body = input.substring(with: bodyRange)
            let terminated = hasFollowingLine(last)
            let inserted = terminated ? body + "\n" : "\n" + body
            let newStart = blockEnd + (terminated ? 0 : 1)
            return propose(range: .init(location: blockEnd, length: 0), replacement: inserted,
                resultSelection: movedSelection(start: newStart, trailingLF: terminated))

        case .duplicateSelectedLinesUp:
            guard let swiftBody = Range(bodyRange, in: text) else { return .refused(.invalidSelection) }
            let bodyBytes = text[swiftBody].utf8.count
            let remaining = maximumBytes - currentBytes
            guard remaining >= 1, bodyBytes <= remaining - 1 else { return .refused(.tooLarge) }
            let body = input.substring(with: bodyRange)
            let inserted = body + "\n"
            return propose(range: .init(location: blockStart, length: 0), replacement: inserted,
                resultSelection: movedSelection(start: blockStart, trailingLF: true))

        case .insertLineBelow:
            let lineStart = index.starts[last]
            let lineContentEnd = contentEnd(last)
            var indentEnd = lineStart
            while indentEnd < lineContentEnd && [9, 32].contains(input.character(at: indentEnd)) { indentEnd += 1 }
            let indent = input.substring(with: NSRange(location: lineStart, length: indentEnd - lineStart))
            let inserted = "\n" + indent
            guard inserted.utf8.count <= maximumBytes - currentBytes else { return .refused(.tooLarge) }
            let caret = lineContentEnd + inserted.utf16.count
            return propose(range: NSRange(location: lineContentEnd, length: 0), replacement: inserted,
                resultSelection: NSRange(location: caret, length: 0))

        case .insertLineAbove:
            let lineStart = index.starts[first]
            let lineContentEnd = contentEnd(first)
            var indentEnd = lineStart
            while indentEnd < lineContentEnd && [9, 32].contains(input.character(at: indentEnd)) { indentEnd += 1 }
            let indent = input.substring(with: NSRange(location: lineStart, length: indentEnd - lineStart))
            let inserted = indent + "\n"
            guard inserted.utf8.count <= maximumBytes - currentBytes else { return .refused(.tooLarge) }
            let caret = lineStart + indent.utf16.count
            return propose(range: NSRange(location: lineStart, length: 0), replacement: inserted,
                resultSelection: NSRange(location: caret, length: 0))

        case .moveLinesUp:
            guard first > 0 else { return .unchanged }
            let previous = first - 1, previousStart = index.starts[previous]
            let before = input.substring(with: .init(location: previousStart, length: contentEnd(previous) - previousStart))
            let body = input.substring(with: bodyRange)
            // Keep the region's final LF only if a further line follows it.
            // The swapped previous line supplies the selected block's new LF.
            let replacement = body + "\n" + before + (hasFollowingLine(last) ? "\n" : "")
            return propose(range: .init(location: previousStart, length: blockEnd - previousStart),
                replacement: replacement, resultSelection: movedSelection(start: previousStart, trailingLF: true))

        case .moveLinesDown:
            guard hasFollowingLine(last) else { return .unchanged }
            let following = last + 1, followingStart = index.starts[following]
            let after = input.substring(with: .init(location: followingStart, length: contentEnd(following) - followingStart))
            let body = input.substring(with: bodyRange)
            let terminated = hasFollowingLine(following)
            let replacement = after + "\n" + body + (terminated ? "\n" : "")
            let newStart = blockStart + after.utf16.count + 1
            return propose(range: .init(location: blockStart, length: fullEnd(following) - blockStart),
                replacement: replacement, resultSelection: movedSelection(start: newStart, trailingLF: terminated))
        }
    }
}

/// The current syntax preparation supplies tokens and known scope ends. The
/// native word range and logical line remain available in ordinary text.
struct EditorSelectionStructure: Sendable {
    let word: NSRange?
    let tokens: [TextSyntaxToken]
    let scopes: [EditorDocumentOutline.Scope]
    let language: TextSyntaxLanguage?

    func expanded(in source: NSString, from current: NSRange, lines: [NSRange]) -> NSRange? {
        let end = NSMaxRange(current)
        var closest: NSRange?
        func consider(_ candidate: NSRange) {
            guard candidate.length > current.length, candidate.location <= current.location,
                  NSMaxRange(candidate) >= end, NSMaxRange(candidate) <= source.length,
                  closest.map({ candidate.length < $0.length }) ?? true,
                  source.rangeOfComposedCharacterSequences(for: candidate) == candidate else { return }
            closest = candidate
        }
        if let word { consider(word) }
        for token in tokens {
            if token.range.location > current.location { break }
            if token.kind == .string || token.kind == .comment { consider(token.range) }
        }
        let beforePairs = closest
        let completion = EditorDelimiterWalk.pairs(in: source, tokens: tokens, language: language, cancelled: { Task.isCancelled }) { pair in
            consider(.init(location: pair.opening + 1, length: pair.closing - pair.opening - 1))
            consider(.init(location: pair.opening, length: pair.closing - pair.opening + 1))
            return true
        }
        switch completion {
        case .complete: break
        case .stopped, .cancelled, .depthLimit: closest = beforePairs
        }
        for scope in scopes where scope.entry.offset <= current.location {
            consider(.init(location: scope.entry.offset, length: min(source.length, scope.end) - scope.entry.offset))
        }
        lines.forEach(consider)
        consider(.init(location: 0, length: source.length))
        return Task.isCancelled ? nil : closest
    }
}

enum EditorBracketNavigation: Equatable, Sendable {
    case matching, enclosing

    static func supports(_ language: TextSyntaxLanguage) -> Bool {
        switch language {
        case .swift, .python, .gdScript, .starlark, .rust, .json, .jsonc, .c, .cpp, .objectiveC, .objectiveCPP, .go, .kotlin, .java, .graphql, .protobuf, .hcl, .dart, .lua, .elixir, .csharp, .powershell, .fsharp, .haskell, .ocaml, .latex, .bibtex, .php, .perl, .r, .julia, .meson, .kdl, .nushell, .groovy, .scala, .clojure, .edn: true
        default: false
        }
    }

    func plan(text: String, selection: NSRange, language: TextSyntaxLanguage) -> EditorLineCommandPlan {
        let refusal: EditorLineCommandPlan = .refused(self == .matching ? .noMatchingBracket : .noEnclosingBrackets)
        guard Self.supports(language), self != .matching || selection.length <= 1,
              case .tokens(let tokens) = TextSyntax.color(text, language: language, cancelled: { Task.isCancelled }) else { return refusal }
        var enclosing: NSRange?
        var exact: Int?
        var preceding: Int?
        let completion = EditorDelimiterWalk.pairs(in: text as NSString, tokens: tokens, language: language, cancelled: { Task.isCancelled }) { pair in
            if self == .matching {
                if selection.location == pair.opening { exact = pair.closing; return false }
                if selection.location == pair.closing { exact = pair.opening; return false }
                if selection.length == 0, selection.location == pair.opening + 1 { preceding = pair.closing }
                if selection.length == 0, selection.location == pair.closing + 1 { preceding = pair.opening }
            } else {
                let interior = NSRange(location: pair.opening + 1, length: pair.closing - pair.opening - 1)
                let atOpeningBracket = selection.length == 0 && selection.location == pair.opening
                if interior.length > 0, interior != selection,
                   atOpeningBracket || (selection.location >= interior.location && NSMaxRange(selection) <= pair.closing),
                   enclosing.map({ interior.length < $0.length }) ?? true { enclosing = interior }
            }
            return true
        }
        switch completion {
        case .cancelled: return .unchanged
        case .depthLimit: return refusal
        case .complete, .stopped: break
        }
        if let enclosing { return .select(enclosing) }
        if let offset = exact ?? preceding { return .select(.init(location: offset, length: 0)) }
        return refusal
    }
}
