import Foundation

struct EditorIndentationPreferences: Codable, Equatable, Sendable {
    enum Insertion: String, Codable, Sendable { case spaces, tabs }
    var columns: Int
    var insertion: Insertion
    var continuesIndentation: Bool
    var tabColumns: Int? = nil

    static let fresh = Self(columns: 4, insertion: .spaces, continuesIndentation: true)
    static let legacy = Self(columns: 4, insertion: .tabs, continuesIndentation: false)
    static let presetColumns = [2, 4, 8]
    static let supportedColumns = 1...16
    var tabStopColumns: Int { tabColumns ?? columns }
    var isValid: Bool { Self.supportedColumns.contains(columns) && Self.supportedColumns.contains(tabStopColumns) }

    func leadingColumns(_ prefix: String) -> Int {
        prefix.utf8.reduce(0) { column, byte in
            byte == 9 ? column + tabStopColumns - column % tabStopColumns : column + 1
        }
    }

    func leadingWhitespace(for width: Int, startingAt column: Int = 0) -> String {
        let conversion: EditorIndentationConversion = insertion == .tabs ? .tabs : .spaces
        if insertion == .tabs, !column.isMultiple(of: tabStopColumns) {
            let nextStop = tabStopColumns - column % tabStopColumns
            if width < nextStop { return String(repeating: " ", count: width) }
            return "\t" + conversion.render(columns: width - nextStop, width: tabStopColumns)
        }
        return conversion.render(columns: width, width: tabStopColumns)
    }

    func extendingIndentation(_ prefix: String, by levels: Int = 1) -> String {
        guard levels > 0 else { return prefix }
        if tabStopColumns == columns {
            return prefix + String(repeating: leadingWhitespace(for: columns), count: levels)
        }
        return leadingWhitespace(for: leadingColumns(prefix) + levels * columns)
    }
}

enum EditorIndentationStyle: Equatable, Sendable {
    case spaces(Int), tabs

    func apply(to defaults: EditorIndentationPreferences) -> EditorIndentationPreferences {
        var result = defaults
        switch self {
        case .spaces(let width): result.columns = width; result.insertion = .spaces
        case .tabs: result.insertion = .tabs
        }
        return result
    }
}

enum EditorIndentationChoice: Int, CaseIterable {
    case settings, matchFile, twoSpaces, fourSpaces, eightSpaces, tabs

    var title: String {
        switch self {
        case .settings: "Use Editor Settings"
        case .matchFile: "Match File Indentation"
        case .twoSpaces: "2 Spaces"
        case .fourSpaces: "4 Spaces"
        case .eightSpaces: "8 Spaces"
        case .tabs: "Tabs"
        }
    }

    var style: EditorIndentationStyle? {
        switch self {
        case .settings, .matchFile: nil
        case .twoSpaces: .spaces(2)
        case .fourSpaces: .spaces(4)
        case .eightSpaces: .spaces(8)
        case .tabs: .tabs
        }
    }
}

enum EditorIndentationCommand: Sendable { case indent, outdent, newline }

enum EditorIndentationConversion: Int, CaseIterable, Sendable {
    case spaces, tabs

    var title: String {
        switch self {
        case .spaces: "Convert Indentation to Spaces"
        case .tabs: "Convert Indentation to Tabs"
        }
    }

    func render(columns: Int, width: Int) -> String {
        switch self {
        case .spaces: String(repeating: " ", count: columns)
        case .tabs: String(repeating: "\t", count: columns / width) + String(repeating: " ", count: columns % width)
        }
    }

    func offset(for column: Int, indentation: Int, width: Int, roundUp: Bool) -> Int {
        switch self {
        case .spaces: return column
        case .tabs:
            let tabs = indentation / width
            if column >= tabs * width { return tabs + column - tabs * width }
            return column / width + (roundUp && !column.isMultiple(of: width) ? 1 : 0)
        }
    }
}

struct EditorIndentationReplacement: Equatable, Sendable {
    let range: NSRange
    let text: String
    let selection: NSRange
}

struct EditorProjectWhitespaceEdit: Sendable {
    static let maximumBytes = 256 << 10
    enum Failure: Error { case tooLarge, invalidSelection }

    let replacement: EditorIndentationReplacement
    let trimmedLines: Int
    /// Positive adds the final newline, negative removes terminal line breaks.
    let finalNewlines: Int

    static func plan(in draft: String, selection: NSRange, trimTrailing: Bool, finalNewline: Bool?) throws -> Self? {
        guard draft.utf8.prefix(maximumBytes + 1).count <= maximumBytes else { throw Failure.tooLarge }
        let lines = EditorLineIndex(draft), input = draft as NSString
        guard selection.location >= 0, selection.length >= 0, selection.location <= lines.length,
              selection.length <= lines.length - selection.location, Range(selection, in: draft) != nil
        else { throw Failure.invalidSelection }

        var output = "", trimmedLines = 0, finalNewlines = 0
        var removedBeforeStart = 0, removedBeforeEnd = 0
        output.reserveCapacity(draft.utf8.count)
        for line in 0..<lines.contentLineCount {
            try Task.checkCancellation()
            guard let range = lines.contentRange(at: line) else { continue }
            let hasNewline = line + 1 < lines.starts.count
            let end = NSMaxRange(range)
            var kept = end
            if trimTrailing && (hasNewline || finalNewline == true) {
                while kept > range.location, let scalar = Unicode.Scalar(input.character(at: kept - 1)),
                      CharacterSet.whitespaces.contains(scalar) { kept -= 1 }
            }
            if kept < end {
                trimmedLines += 1
                removedBeforeStart += max(0, min(end, selection.location) - kept)
                removedBeforeEnd += max(0, min(end, NSMaxRange(selection)) - kept)
            }
            output += input.substring(with: NSRange(location: range.location, length: kept - range.location))
            if hasNewline { output += "\n" }
        }
        if finalNewline == true, !output.isEmpty, output.last != "\n" {
            output += "\n"
            finalNewlines = 1
        } else if finalNewline == false {
            while output.last == "\n" {
                output.removeLast()
                finalNewlines -= 1
            }
        }
        guard trimmedLines > 0 || finalNewlines != 0 else { return nil }
        let keptLength = output.utf16.count - max(0, finalNewlines)
        let start = min(keptLength, selection.location - removedBeforeStart)
        let end = min(keptLength, NSMaxRange(selection) - removedBeforeEnd)
        return .init(replacement: .init(range: NSRange(location: 0, length: lines.length), text: output,
            selection: NSRange(location: start, length: end - start)), trimmedLines: trimmedLines, finalNewlines: finalNewlines)
    }
}

enum EditorIndentationPlan: Equatable, Sendable {
    enum Refusal: Equatable, Sendable { case invalidSelection, invalidPreferences, tooLarge }
    case native
    case unchanged
    case refused(Refusal)
    case replace(EditorIndentationReplacement)
}

/// Pure editing proposal only. The caller retains native input, admission,
/// Undo and generation delivery. No plan installs attributes or changes text.
enum EditorIndentation {
    private static let braceLanguages: Set<TextSyntaxLanguage> = [
        .swift, .rust, .javascript, .typescript, .c, .cpp, .objectiveC, .objectiveCPP, .css, .scss, .less, .go, .kotlin, .java,
        .graphql, .protobuf, .hcl, .zig, .zon, .nix, .dart, .lua, .elixir, .csharp, .powershell, .php, .groovy, .scala, .clojure, .edn,
        .prisma, .wgsl
    ]
    static let lexicalInputLimit = 65_536

    /// Sample only the opened buffer. Leave mixed or inconclusive files on the
    /// configured defaults. A tab's display width cannot be inferred from bytes.
    static func detectStyle(in text: String) -> EditorIndentationStyle? {
        let sample = text.utf8.prefix(16 << 10)
        let lines = sample.split(separator: 10, maxSplits: 160).prefix(160)
        var usesMargin = false, tabbedLines = 0
        var spaceWidths: [Int: Int] = [:]
        for line in lines {
            let leading = line.prefix { $0 == 9 || $0 == 32 }
            guard leading.count < line.count else { continue }
            guard let first = leading.first else { usesMargin = true; continue }
            guard leading.allSatisfy({ $0 == first }) else { return nil }
            if first == 9 { tabbedLines += 1 }
            else { spaceWidths[leading.count, default: 0] += 1 }
        }
        guard usesMargin else { return nil }
        if tabbedLines > 0 { return tabbedLines >= 3 && spaceWidths.isEmpty ? .tabs : nil }
        guard let width = spaceWidths.keys.min(), EditorIndentationPreferences.presetColumns.contains(width),
              spaceWidths[width, default: 0] >= 3, spaceWidths.keys.allSatisfy({ $0.isMultiple(of: width) }) else { return nil }
        return .spaces(width)
    }

    static func supportsCodeStructure(_ language: TextSyntaxLanguage) -> Bool {
        language == .python || language == .gdScript || language == .starlark || language == .fsharp || language == .haskell
            || language == .ocaml || braceLanguages.contains(language)
    }

    /// A bounded leading-space lookbehind, independent of asynchronous syntax
    /// and line indexing. Mixed whitespace and ordinary content stay native.
    static func backspaceRange(in input: NSString, selection: NSRange,
                               preferences: EditorIndentationPreferences) -> NSRange? {
        guard preferences.isValid, preferences.insertion == .spaces,
              selection.length == 0, selection.location > 0,
              selection.location <= input.length else { return nil }
        var start = selection.location
        while start > 0, input.character(at: start - 1) != 10 {
            guard selection.location - start < 1024,
                  input.character(at: start - 1) == 32 else { return nil }
            start -= 1
        }
        let columns = selection.location - start
        let remainder = columns % preferences.columns
        let count = remainder == 0 ? min(columns, preferences.columns) : remainder
        guard count > 1 else { return nil }
        return .init(location: selection.location - count, length: count)
    }

    static func plan(_ command: EditorIndentationCommand, text: String,
                     selection: NSRange, preferences: EditorIndentationPreferences,
                     maximumBytes: Int, language: TextSyntaxLanguage = .plain,
                     indentsJSONBlocks: Bool = true, indentsCodeBlocks: Bool = true) -> EditorIndentationPlan {
        guard preferences.isValid else { return .refused(.invalidPreferences) }
        let currentBytes = text.utf8.count
        guard maximumBytes >= 0, currentBytes <= maximumBytes else { return .refused(.tooLarge) }
        let input = text as NSString
        guard selection.location >= 0, selection.length >= 0,
              selection.location <= input.length,
              selection.length <= input.length - selection.location,
              Range(selection, in: text) != nil else { return .refused(.invalidSelection) }
        func scalarBoundary(_ offset: Int) -> Bool {
            guard offset > 0, offset < input.length else { return true }
            return !((0xD800...0xDBFF).contains(input.character(at: offset - 1))
                     && (0xDC00...0xDFFF).contains(input.character(at: offset)))
        }
        guard scalarBoundary(selection.location), scalarBoundary(NSMaxRange(selection)) else {
            return .refused(.invalidSelection)
        }

        func lineStart(_ offset: Int) -> Int {
            var start = offset
            while start > 0 && input.character(at: start - 1) != 10 { start -= 1 }
            return start
        }
        func insertion(_ inserted: String) -> EditorIndentationPlan {
            let added = inserted.utf8.count
            guard added <= maximumBytes, currentBytes <= maximumBytes - added else { return .refused(.tooLarge) }
            return .replace(.init(range: selection, text: inserted,
                                  selection: .init(location: selection.location + inserted.utf16.count, length: 0)))
        }
        let width = preferences.columns
        let tabWidth = preferences.tabStopColumns
        let usesSeparateTabWidth = width != tabWidth

        func indentBlock(start: Int, closing: Int?) -> EditorIndentationPlan {
            let end = pastIndentation(in: input, from: start, to: selection.location)
            let prefix = input.substring(with: .init(location: start, length: end - start))
            let inner = "\n" + preferences.extendingIndentation(prefix)
            let inserted = inner + (closing != nil ? "\n" + prefix : "")
            let range = NSRange(location: selection.location, length: (closing ?? selection.location) - selection.location)
            let added = inserted.utf8.count
            guard added <= maximumBytes, currentBytes - range.length <= maximumBytes - added else {
                return .refused(.tooLarge)
            }
            return .replace(.init(range: range, text: inserted,
                selection: .init(location: selection.location + inner.utf16.count, length: 0)))
        }

        if case .newline = command {
            guard selection.length == 0 else { return .native }
            let start = lineStart(selection.location)
            let end = pastIndentation(in: input, from: start, to: selection.location)
            if indentsCodeBlocks {
                let continuation: EditorIndentationReplacement? = switch language {
                case .yaml: EditorYAMLSyntax.blockReturn(in: input, lineStart: start, caret: selection.location, width: width)
                case .markdown: EditorMarkdownSyntax.listReturn(in: input, line: start, caret: selection.location)
                case .swift, .rust: docCommentReturn(in: input, lineStart: start, commentStart: end,
                    caret: selection.location, language: language)
                default: nil
                }
                if let continuation {
                    guard continuation.text.utf8.count <= maximumBytes - currentBytes + continuation.range.length else {
                        return .refused(.tooLarge)
                    }
                    return .replace(continuation)
                }
            }
            if indentsCodeBlocks, (language == .xml || language == .html), input.length <= lexicalInputLimit {
                let closing = pastIndentation(in: input, from: selection.location, to: input.length)
                if language == .xml, let opening = EditorMarkupSyntax.openingTag(in: text, endingAt: selection.location, closedAt: closing) {
                    return indentBlock(start: lineStart(opening), closing: closing)
                }
                if language == .html, EditorMarkupSyntax.isEmptyHTMLBlock(in: text, opening: end, caret: selection.location, closing: closing) {
                    return indentBlock(start: start, closing: closing)
                }
            }
            if indentsCodeBlocks, language == .latex,
               let environment = EditorLaTeXSyntax.openingEnvironment(in: input, from: end, to: selection.location) {
                let after = pastIndentation(in: input, from: selection.location, to: input.length)
                let closing = "\\end{\(environment)}"
                let count = closing.utf16.count
                let matches = input.length - after >= count
                    && input.substring(with: .init(location: after, length: count)) == closing
                return indentBlock(start: start, closing: matches ? after : nil)
            }
            if indentsCodeBlocks, language == .bibtex,
               let closer = EditorBibTeXSyntax.openingEntry(in: input, from: end, to: selection.location) {
                let after = pastIndentation(in: input, from: selection.location, to: input.length)
                return indentBlock(start: start, closing: after < input.length && input.character(at: after) == closer ? after : nil)
            }
            if let block = blockOpening(in: input, lineStart: start, caret: selection.location,
                    language: language, allowsJSON: indentsJSONBlocks, allowsCode: indentsCodeBlocks) {
                let after = pastIndentation(in: input, from: selection.location, to: input.length)
                let closing = after < input.length && block.closer == input.character(at: after) ? after : nil
                return indentBlock(start: block.lineStart, closing: closing)
            }
            guard preferences.continuesIndentation, end > start else { return .native }
            // Leading spaces/tabs are ASCII, so their byte and UTF-16 counts
            // agree. Refuse before constructing a repeated oversized prefix.
            let added = end - start + 1
            guard added <= maximumBytes, currentBytes <= maximumBytes - added else { return .refused(.tooLarge) }
            return insertion("\n" + input.substring(with: .init(location: start, length: end - start)))
        }

        if selection.length == 0, case .indent = command {
            guard preferences.insertion == .spaces || usesSeparateTabWidth else { return .native }
            let start = lineStart(selection.location)
            var position = start, column = 0
            while position < selection.location {
                let unit = input.character(at: position)
                if unit == 32 { column += 1 }
                else if unit == 9 { column += tabWidth - column % tabWidth }
                else { break }
                position += 1
            }
            let count = position == selection.location ? width - column % width : width
            if usesSeparateTabWidth, position == selection.location {
                let end = pastIndentation(in: input, from: position, to: input.length)
                let range = NSRange(location: start, length: end - start)
                let oldWidth = preferences.leadingColumns(input.substring(with: range))
                let newColumn = column + count
                let prefix = preferences.leadingWhitespace(for: newColumn)
                let remainder = preferences.leadingWhitespace(for: oldWidth - column, startingAt: newColumn)
                let replacement = prefix + remainder
                guard replacement.utf8.count <= maximumBytes - currentBytes + range.length else { return .refused(.tooLarge) }
                return .replace(.init(range: range, text: replacement,
                    selection: .init(location: start + prefix.utf16.count, length: 0)))
            }
            guard preferences.insertion == .spaces else { return .native }
            return insertion(String(repeating: " ", count: count))
        }

        let start = lineStart(selection.location)
        // A selection ending at the next line's start does not touch that line.
        // NSString scans code units; only complete logical-line boundaries are
        // later used to construct String ranges.
        let last = selection.length == 0 ? selection.location : NSMaxRange(selection) - 1
        var end = last
        while end < input.length && input.character(at: end) != 10 { end += 1 }
        if end < input.length { end += 1 }

        struct Line {
            let range: NSRange
            let removedPrefix: Int
            let insertedPrefix: String
        }
        var lines: [Line] = []
        var position = start, removedBytes = 0, addedBytes = 0
        let indent = preferences.leadingWhitespace(for: width)
        repeat {
            var next = position
            while next < end && input.character(at: next) != 10 { next += 1 }
            if next < end { next += 1 }
            var removed = 0
            var replacement = ""
            if usesSeparateTabWidth {
                let leading = pastIndentation(in: input, from: position, to: next) - position
                let prefix = input.substring(with: .init(location: position, length: leading))
                let current = preferences.leadingColumns(prefix)
                let target = command == .indent ? current + width : max(0, current - width)
                if target != current {
                    removed = leading
                    replacement = preferences.leadingWhitespace(for: target)
                }
            } else if case .indent = command {
                replacement = indent
            } else if position < next {
                if input.character(at: position) == 9 { removed = 1 }
                else {
                    while removed < width && position + removed < next
                        && input.character(at: position + removed) == 32 { removed += 1 }
                }
            }
            lines.append(.init(range: .init(location: position, length: next - position),
                               removedPrefix: removed, insertedPrefix: replacement))
            removedBytes += removed
            let amount = replacement.utf8.count
            guard amount <= maximumBytes - addedBytes else { return .refused(.tooLarge) }
            addedBytes += amount
            position = next
        } while position < end

        if case .outdent = command, removedBytes == 0 { return .unchanged }
        guard addedBytes <= maximumBytes,
              currentBytes - removedBytes <= maximumBytes - addedBytes else { return .refused(.tooLarge) }
        let span = NSRange(location: start, length: end - start)
        guard let swiftSpan = Range(span, in: text) else { return .refused(.invalidSelection) }
        let spanBytes = text[swiftSpan].utf8.count
        var replacement = ""
        replacement.reserveCapacity(spanBytes - removedBytes + addedBytes)
        for line in lines {
            replacement += line.insertedPrefix
            replacement += input.substring(with: .init(location: line.range.location + line.removedPrefix,
                                                       length: line.range.length - line.removedPrefix))
        }
        let resultSelection: NSRange
        if selection.length == 0 {
            let line = lines[0], inserted = line.insertedPrefix.utf16.count, offset = selection.location - start
            let updatedOffset = offset >= line.removedPrefix ? offset + inserted - line.removedPrefix : min(offset, inserted)
            resultSelection = .init(location: start + updatedOffset, length: 0)
        } else {
            resultSelection = .init(location: start, length: replacement.utf16.count)
        }
        return .replace(.init(range: span, text: replacement, selection: resultSelection))
    }

    private static func pastIndentation(in input: NSString, from start: Int, to limit: Int) -> Int {
        var end = start
        while end < limit, isIndentation(input.character(at: end)) { end += 1 }
        return end
    }

    private static func isIndentation(_ unit: UInt16) -> Bool { unit == 9 || unit == 32 }

    private static func docCommentReturn(in input: NSString, lineStart: Int, commentStart: Int,
                                         caret: Int, language: TextSyntaxLanguage) -> EditorIndentationReplacement? {
        let contentStart = commentStart + 3
        guard caret >= contentStart, caret <= lexicalInputLimit,
              caret == input.length || input.character(at: caret) == 10 else { return nil }
        let marker = input.substring(with: NSRange(location: commentStart, length: 3))
        switch marker {
        case "///":
            guard contentStart == caret || input.character(at: contentStart) != 47 else { return nil }
        case "//!" where language == .rust: break
        default: return nil
        }
        let comment = NSRange(location: commentStart, length: caret - commentStart)
        guard case .tokens(let tokens) = TextSyntax.contextTokens(input.substring(to: caret), language: language),
              tokens.last?.kind == .comment, tokens.last?.range == comment else { return nil }
        if pastIndentation(in: input, from: contentStart, to: caret) == caret {
            return .init(range: comment, text: "", selection: .init(location: commentStart, length: 0))
        }
        let indent = input.substring(with: NSRange(location: lineStart, length: commentStart - lineStart))
        let inserted = "\n" + indent + marker + " "
        return .init(range: .init(location: caret, length: 0), text: inserted,
            selection: .init(location: caret + inserted.utf16.count, length: 0))
    }

    private struct BlockOpening {
        let lineStart: Int
        let closer: UInt16?
    }

    private static func blockOpening(in input: NSString, lineStart: Int, caret: Int,
                                     language: TextSyntaxLanguage, allowsJSON: Bool, allowsCode: Bool) -> BlockOpening? {
        let isJSON = allowsJSON && [.json, .jsonc, .json5].contains(language)
        let isCode = allowsCode && supportsCodeStructure(language)
        guard isJSON || isCode else { return nil }
        var before = caret
        while before > lineStart, isIndentation(input.character(at: before - 1)) { before -= 1 }
        guard before > lineStart else { return nil }
        let marker = before - 1
        let opener = input.character(at: marker)
        if isJSON {
            guard (opener == 123 || opener == 91), jsonCode(at: marker, in: input, json5: language == .json5) else { return nil }
            return .init(lineStart: lineStart, closer: opener == 123 ? 125 : 93)
        }
        if language == .clojure || language == .edn {
            let closer: UInt16? = switch opener { case 40: 41; case 91: 93; case 123: 125; default: nil }
            guard let closer, before <= lexicalInputLimit,
                  case .tokens(let tokens) = TextSyntax.contextTokens(input.substring(to: before), language: language),
                  tokens.last?.kind == .punctuation, tokens.last?.range.location == marker else { return nil }
            return .init(lineStart: lineStart, closer: closer)
        }
        if language == .lua, before <= lexicalInputLimit, [41, 101, 110, 111, 116].contains(opener) {
            let end = pastIndentation(in: input, from: caret, to: input.length)
            if end == input.length || input.character(at: end) == 10,
               let header = EditorLuaSyntax.indentationHeader(in: input.substring(to: before), currentLine: lineStart) {
                return .init(lineStart: header, closer: nil)
            }
        }
        if language == .elixir, before <= lexicalInputLimit, before == input.length || input.character(at: before) != 58,
           case .tokens(let tokens) = TextSyntax.color(input.substring(to: before), language: language),
           let keyword = tokens.last, keyword.kind == .keyword, NSMaxRange(keyword.range) == before,
           keyword.range.location >= lineStart, input.substring(with: keyword.range) == "do" {
            let prior = tokens.dropLast().last
            if prior?.kind != .punctuation || prior.map({ input.character(at: $0.range.location) }) != 46 {
                return .init(lineStart: lineStart, closer: nil)
            }
        }
        if (language == .fsharp || language == .haskell || language == .ocaml), before <= lexicalInputLimit,
           case .tokens(let tokens) = TextSyntax.color(input.substring(to: before), language: language),
           let terminal = tokens.last, NSMaxRange(terminal.range) == before, terminal.range.location >= lineStart {
            let text = input.substring(with: terminal.range)
            let layout = switch language {
            case .fsharp: ["then", "else", "do", "with", "try", "finally"]
            case .ocaml: ["begin", "do", "else", "function", "object", "sig", "struct", "then", "try", "with"]
            default: ["where", "let", "do", "of"]
            }
            let moduleHeader = language == .haskell && text == "where" && tokens.contains {
                $0.range.location >= lineStart && $0.kind == .keyword && input.substring(with: $0.range) == "module"
            }
            if terminal.kind == .keyword && layout.contains(text) && !moduleHeader
                || terminal.kind == .punctuation && ["=", "->"].contains(text) {
                return .init(lineStart: lineStart, closer: nil)
            }
        }
        let usesColon = language == .python || language == .gdScript || language == .starlark
        guard opener == (usesColon ? 58 : 123),
              let opaque = codeRanges(at: marker, lineStart: lineStart, in: input, language: language) else { return nil }
        if usesColon {
            guard let header = colonHeaderStart(in: input, endingAt: marker, skipping: opaque, language: language) else { return nil }
            return .init(lineStart: header, closer: nil)
        }
        return .init(lineStart: lineStart, closer: 125)
    }

    /// Input may arrive before the debounced syntax presentation. Lex the
    /// exact bounded prefix when a structural keystroke needs context.
    static func codeRanges(at marker: Int, lineStart: Int, in input: NSString, language: TextSyntaxLanguage,
                           checkingRustCharacter: Bool = false) -> [NSRange]? {
        guard marker >= lineStart, marker < input.length, marker < lexicalInputLimit,
              case .tokens(let tokens) = TextSyntax.contextTokens(input.substring(to: marker + 1), language: language) else { return nil }
        let opaque = tokens.compactMap { token in token.kind == .string || token.kind == .comment ? token.range : nil }
        guard !opaque.contains(where: { NSLocationInRange(marker, $0) }) else { return nil }
        if language.isStylesheet || [.c, .cpp, .objectiveC, .objectiveCPP, .php].contains(language),
           !tokens.contains(where: { $0.kind == .punctuation && $0.range.location == marker }) { return nil }

        let script = language == .javascript || language == .typescript
        let checksSlash = language == .swift || script
        let checksQuote = language == .rust && checkingRustCharacter
        if checksSlash || checksQuote {
            // The highlighting lexer cannot identify every bare regex or an
            // incomplete Rust character literal. Leave those keystrokes native.
            var skip = 0
            for offset in lineStart..<marker {
                let unit = input.character(at: offset)
                guard checksSlash && unit == 47 || checksQuote && unit == 39 else { continue }
                while skip < opaque.count, NSMaxRange(opaque[skip]) <= offset { skip += 1 }
                if skip < opaque.count, NSLocationInRange(offset, opaque[skip]) { continue }
                if unit == 39 || script || !isIndentation(input.character(at: offset + 1)) { return nil }
            }
        }
        return opaque
    }

    private static func colonHeaderStart(in input: NSString, endingAt colon: Int, skipping opaque: [NSRange],
                                         language: TextSyntaxLanguage) -> Int? {
        var start = 0, offset = 0, skip = 0, lastCodeOffset = -2
        var closes: [UInt16] = []
        while offset < colon {
            if skip < opaque.count, offset == opaque[skip].location {
                offset = NSMaxRange(opaque[skip])
                skip += 1
                continue
            }
            switch input.character(at: offset) {
            case 40: closes.append(41)
            case 91: closes.append(93)
            case 123: closes.append(125)
            case 41, 93, 125:
                guard closes.popLast() == input.character(at: offset) else { return nil }
            case 10 where closes.isEmpty:
                let continued = lastCodeOffset == offset - 1 && input.character(at: lastCodeOffset) == 92
                if !continued { start = offset + 1 }
            default: break
            }
            guard closes.count <= 128 else { return nil }
            lastCodeOffset = offset
            offset += 1
        }
        guard closes.isEmpty else { return nil }
        let first = pastIndentation(in: input, from: start, to: colon)
        var header = input.substring(with: .init(location: first, length: colon - first))[...]
        func nextWord() -> Substring {
            header = header.drop(while: { $0 == " " || $0 == "\t" })
            let word = header.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            header = header.dropFirst(word.count)
            return word
        }
        let keyword = nextWord()
        if language == .gdScript {
            let introducer = keyword == "static" ? nextWord() : keyword
            if keyword == "static", introducer != "func", introducer != "var" { return nil }
            let hasBody = header.contains { $0 != " " && $0 != "\t" }
            switch introducer {
            case "else": return hasBody ? nil : start
            case "class", "func", "if", "elif", "for", "while", "match": return hasBody ? start : nil
            case "var", "get", "set":
                let after = pastIndentation(in: input, from: colon + 1, to: input.length)
                guard after == input.length || input.character(at: after) == 10 || input.character(at: after) == 13 else { return nil }
                if introducer == "get" { return hasBody ? nil : start }
                if introducer == "set" {
                    let parameter = header.trimmingCharacters(in: .whitespaces)
                    guard parameter.first == "(", parameter.last == ")",
                          EditorDocumentOutline.isIdentifier(parameter.dropFirst().dropLast().trimmingCharacters(in: .whitespaces),
                            language: .gdScript) else { return nil }
                    return start
                }
                guard EditorDocumentOutline.isIdentifier(String(nextWord()), language: .gdScript) else { return nil }
                let declaration = header.trimmingCharacters(in: .whitespaces)
                guard declaration.first == ":" || declaration.first == "=" else { return nil }
                // A bare `var name:` can still be a type annotation in progress.
                let specification = declaration.dropFirst(declaration.hasPrefix(":=") ? 2 : 1)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return specification.isEmpty || specification.first == "=" ? nil : start
            default: return nil
            }
        }
        if keyword == "async", !["def", "for", "with"].contains(nextWord()) { return nil }
        let remainder = header.drop(while: { $0 == " " || $0 == "\t" })
        switch keyword {
        case "try", "else", "finally": return remainder.isEmpty ? start : nil
        case "except": return start
        case "class", "def", "async", "if", "elif", "for", "while", "with", "match", "case":
            return remainder.isEmpty ? nil : start
        default: return nil
        }
    }

    /// Return must retain native typing order. Bound the synchronous lexical
    /// lookbehind rather than trusting asynchronous, potentially stale syntax.
    /// Beyond this prefix budget Return still continues existing indentation.
    static func jsonCode(at target: Int, in input: NSString, json5: Bool = false) -> Bool {
        jsonContext(at: target, in: input, json5: json5) == .code
    }

    enum JSONContext: Equatable { case code, string(UInt16), lineComment, blockComment }

    static func jsonContext(at target: Int, in input: NSString, json5: Bool = false) -> JSONContext? {
        guard target >= 0, target <= input.length, target < lexicalInputLimit else { return nil }
        var state = JSONContext.code, position = 0
        while position < target {
            let unit = input.character(at: position)
            let next = position + 1 < input.length ? input.character(at: position + 1) : 0
            switch state {
            case .code:
                if unit == 34 || json5 && unit == 39 { state = .string(unit) }
                else if unit == 47 && next == 47 { state = .lineComment; position += 1 }
                else if unit == 47 && next == 42 { state = .blockComment; position += 1 }
            case .string(let quote):
                if unit == 92 { position += 1 }
                else if unit == quote { state = .code }
            case .lineComment:
                if unit == 10 || json5 && [13, 0x2028, 0x2029].contains(unit) { state = .code }
            case .blockComment:
                if unit == 42 && next == 47 { state = .code; position += 1 }
            }
            position += 1
        }
        return state
    }
}
