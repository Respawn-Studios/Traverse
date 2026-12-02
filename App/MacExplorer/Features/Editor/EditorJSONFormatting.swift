import Foundation
import FileOperations

enum EditorJSONFormat: Equatable, Sendable {
    case indented(EditorIndentationPreferences), asWritten(EditorIndentationPreferences), compact
    case enclosingBlock(EditorIndentationPreferences)
    case repairAndIndent(EditorIndentationPreferences, LocalJSONCheck.PunctuationRepair)
}

/// Output copies the original tokens after checking their grammar. Key order,
/// escapes, numeric spellings and JSONC comments stay intact.
enum EditorJSONFormatting {
    static func repair(_ offered: LocalJSONCheck.PunctuationRepair, in text: String,
                       maximumBytes: Int, allowsComments: Bool) -> EditorLineCommandPlan {
        guard text.utf8.count < maximumBytes else { return .refused(.tooLarge) }
        let refused = EditorLineCommandPlan.refused(.noJSONPunctuationRepair(offered.kind))
        do {
            guard try LocalJSONCheck.singlePunctuationRepair(in: text, allowsComments: allowsComments) == offered else {
                return refused
            }
            let range: NSRange
            let replacement: String
            switch offered.kind {
            case .insert(let delimiter):
                range = .init(location: offered.offset, length: 0)
                replacement = delimiter.rawValue
            case .removeTrailingComma:
                range = .init(location: offered.offset, length: 1)
                replacement = ""
            }
            return .replace(.init(range: range, text: replacement,
                                  selection: .init(location: range.location + replacement.utf16.count, length: 0)))
        } catch is CancellationError { return .unchanged }
        catch { return refused }
    }

    static func plan(_ style: EditorJSONFormat, text: String, selection: NSRange,
                     maximumBytes: Int, allowsComments: Bool = false,
                     lineIndent: [UInt8] = []) -> EditorLineCommandPlan {
        guard maximumBytes >= 0, text.utf8.count <= maximumBytes else { return .refused(.tooLarge) }
        let length = text.utf16.count
        guard selection.location >= 0, selection.length >= 0, selection.location <= length,
              selection.length <= length - selection.location,
              let selected = Range(selection, in: text) else { return .refused(.invalidSelection) }
        let lower = text.utf8.distance(from: text.utf8.startIndex, to: selected.lowerBound)
        let upper = text.utf8.distance(from: text.utf8.startIndex, to: selected.upperBound)
        let pretty: Bool, tolerant: Bool, indent: [UInt8]
        switch style {
        case .repairAndIndent(let preferences, let offered):
            return repairAndIndent(offered, in: text, selection: selection, preferences: preferences,
                                   maximumBytes: maximumBytes, allowsComments: allowsComments)
        case .enclosingBlock(let preferences):
            return enclosingBlock(in: text, selection: selection, bytes: lower..<upper, preferences: preferences,
                                  maximumBytes: maximumBytes, allowsComments: allowsComments)
        case .compact: pretty = false; tolerant = false; indent = []
        case .indented(let value), .asWritten(let value):
            guard value.isValid else { return .refused(.invalidSelection) }
            pretty = true
            tolerant = if case .asWritten = style { true } else { false }
            indent = value.insertion == .tabs ? [9] : Array(repeating: 32, count: value.columns)
        }
        guard !Task.isCancelled else { return .unchanged }
        let input = Array(text.utf8)
        if !tolerant {
            do {
                switch try LocalJSONCheck.checkGrammar(input, allowsComments: allowsComments) {
                case .checked(let issues, _):
                    if let issue = issues.first { return .refused(.jsonSyntaxIssue(EditorDiagnostic(issue))) }
                case .unavailable:
                    return .refused(.cannotFormatJSON)
                }
            } catch is CancellationError { return .unchanged }
            catch { return .refused(.cannotFormatJSON) }
        }
        guard !Task.isCancelled else { return .unchanged }
        var output: [UInt8] = []; output.reserveCapacity(min(maximumBytes, input.count))
        var cursor = 0, previousEnd = 0, openers: [UInt8] = []
        var pending = Spacing.none, previous: Kind?, previousSyntax: Kind?
        var selectedLower: Int?, selectedUpper: Int?
        func append(_ bytes: ArraySlice<UInt8>) throws {
            guard bytes.count <= maximumBytes - output.count else { throw TooLarge() }
            output.append(contentsOf: bytes)
        }
        func byte(_ value: UInt8) throws {
            guard output.count < maximumBytes else { throw TooLarge() }
            output.append(value)
        }
        func spacing(_ value: Spacing) throws {
            guard !output.isEmpty else { return }
            if value == .line {
                let amount = lineIndent.count + openers.count * indent.count
                guard amount < maximumBytes - output.count else { throw TooLarge() }
                try byte(10)
                try append(lineIndent[...])
                for _ in openers { try append(indent[...]) }
            } else if value == .space { try byte(32) }
        }
        do {
            while let token = try JSONTextTokens.next(input, cursor: &cursor, allowsComments: allowsComments) {
                try Task.checkCancellation()
                let originalSpacing = input[previousEnd..<token.range.lowerBound]
                let startsLine = originalSpacing.contains { $0 == 10 || $0 == 13 }
                var separation = pending
                switch token.kind {
                case .symbol(let value) where value == 125 || value == 93:
                    let opening: UInt8 = value == 125 ? 123 : 91
                    if openers.last == opening { openers.removeLast() }
                    else if !tolerant { return .refused(.cannotFormatJSON) }
                    if pretty, previous != .symbol(opening) { separation = .line }
                    else if pretty { separation = .none }
                case .lineComment, .blockComment:
                    if pretty && (startsLine || pending == .line) { separation = .line }
                    else if pending != .line { separation = .space }
                default:
                    if pretty, previous == .blockComment, startsLine { separation = .line }
                }
                if tolerant, let container = openers.last, Self.canEndValue(previousSyntax) {
                    if container == 91, token.kind == .value || token.kind == .symbol(91) || token.kind == .symbol(123) {
                        separation = .line
                    } else if container == 123, token.kind == .value, input[token.range.lowerBound] == 34,
                              try Self.followedByColon(input, after: cursor, allowsComments: allowsComments) {
                        separation = .line
                    }
                }
                // In malformed inputs, removing a separator could turn
                // two tokens such as 1 and 2 into a single number.
                if tolerant, separation == .none, !originalSpacing.isEmpty, previous == .value, token.kind == .value {
                    separation = startsLine ? .line : .space
                }
                try spacing(separation)
                if selectedLower == nil, lower < token.range.lowerBound { selectedLower = output.count }
                if selectedUpper == nil, upper < token.range.lowerBound { selectedUpper = output.count }
                if selectedLower == nil, token.range.contains(lower) || lower == token.range.upperBound {
                    selectedLower = output.count + lower - token.range.lowerBound
                }
                if selectedUpper == nil, token.range.contains(upper) || upper == token.range.upperBound {
                    selectedUpper = output.count + upper - token.range.lowerBound
                }
                try append(input[token.range])
                switch token.kind {
                case .symbol(let value) where value == 123 || value == 91:
                    guard openers.count < 512 else { return .refused(.cannotFormatJSON) }
                    openers.append(value)
                    pending = pretty ? .line : .none
                case .symbol(44): pending = pretty ? .line : .none
                case .symbol(58): pending = pretty ? .space : .none
                case .lineComment: pending = .line // Required even for Compact: don't swallow the next token.
                case .blockComment: pending = pretty ? .space : .none
                default: pending = .none
                }
                if token.kind != .lineComment && token.kind != .blockComment { previousSyntax = token.kind }
                previous = token.kind; previousEnd = token.range.upperBound
            }
            if pretty && input.last == 10 { try byte(10) }
        } catch is CancellationError { return .unchanged }
        catch is JSONTextTokens.Incomplete {
            guard tolerant else { return .refused(.cannotFormatJSON) }
            // A partially typed string or comment has no safe token end.
            // Format the preceding tokens and keep its original tail intact.
            if selectedLower == nil { selectedLower = output.count + lower - previousEnd }
            if selectedUpper == nil { selectedUpper = output.count + upper - previousEnd }
            do { try append(input[previousEnd...]) }
            catch { return .refused(.tooLarge) }
        }
        catch { return .refused(.tooLarge) }
        if lower == input.count { selectedLower = output.count }
        if upper == input.count { selectedUpper = output.count }
        guard !Task.isCancelled else { return .unchanged }
        let formatted = String(decoding: output, as: UTF8.self)
        if formatted.utf16.elementsEqual(text.utf16) { return .unchanged }
        let location = String(decoding: output.prefix(selectedLower ?? output.count), as: UTF8.self).utf16.count
        let end = String(decoding: output.prefix(selectedUpper ?? output.count), as: UTF8.self).utf16.count
        return .replace(.init(range: .init(location: 0, length: text.utf16.count), text: formatted,
                              selection: .init(location: location, length: max(0, end - location))))
    }

    private static func repairAndIndent(_ offered: LocalJSONCheck.PunctuationRepair, in text: String,
        selection: NSRange, preferences: EditorIndentationPreferences, maximumBytes: Int,
        allowsComments: Bool) -> EditorLineCommandPlan {
        let correction = repair(offered, in: text, maximumBytes: maximumBytes, allowsComments: allowsComments)
        guard case .replace(let edit) = correction else { return correction }
        let source = text as NSString
        let corrected = source.replacingCharacters(in: edit.range, with: edit.text)
        func remap(_ offset: Int, afterInsertion: Bool) -> Int {
            if offset < edit.range.location || (offset == edit.range.location && !afterInsertion) { return offset }
            return max(edit.range.location, offset - edit.range.length) + edit.text.utf16.count
        }
        let start = remap(selection.location, afterInsertion: true)
        let end = remap(NSMaxRange(selection), afterInsertion: selection.length == 0)
        let remapped = NSRange(location: start, length: max(0, end - start))
        let original = NSRange(location: 0, length: source.length)
        let formatted = plan(.indented(preferences), text: corrected, selection: remapped,
                             maximumBytes: maximumBytes, allowsComments: allowsComments)
        guard !Task.isCancelled else { return .unchanged }
        switch formatted {
        case .replace(let result): return .replace(.init(range: original, text: result.text, selection: result.selection))
        case .unchanged: return .replace(.init(range: original, text: corrected, selection: remapped))
        case .select(let selected): return .replace(.init(range: original, text: corrected, selection: selected))
        case .selectCodeNames: return .refused(.invalidSelection)
        case .refused: return formatted
        }
    }

    private static func enclosingBlock(in text: String, selection: NSRange, bytes: Range<Int>,
                                       preferences: EditorIndentationPreferences, maximumBytes: Int,
                                       allowsComments: Bool) -> EditorLineCommandPlan {
        let input = Array(text.utf8)
        do {
            guard let region = try block(in: input, containing: bytes) else { return .refused(.noJSONBlock) }
            let segment = String(decoding: input[region], as: UTF8.self)
            let startUTF16 = String(decoding: input[..<region.lowerBound], as: UTF8.self).utf16.count
            let offset = NSRange(location: selection.location - startUTF16, length: selection.length)
            let lineStart = (input[..<region.lowerBound].lastIndex(of: 10) ?? -1) + 1
            let indent = Array(input[lineStart..<region.lowerBound].prefix { $0 == 32 || $0 == 9 })
            let budget = maximumBytes - (input.count - region.count)
            let plan = Self.plan(.indented(preferences), text: segment, selection: offset,
                                 maximumBytes: budget, allowsComments: allowsComments, lineIndent: indent)
            switch plan {
            case .replace(let edit):
                return .replace(.init(range: .init(location: startUTF16, length: segment.utf16.count),
                    text: edit.text, selection: .init(location: startUTF16 + edit.selection.location,
                                                     length: edit.selection.length)))
            case .refused(.jsonSyntaxIssue(let issue)):
                guard let located = documentDiagnostic(issue, blockStart: startUTF16, lines: EditorLineIndex(text)) else {
                    return .refused(.cannotFormatJSON)
                }
                return .refused(.jsonSyntaxIssue(located))
            default: return plan
            }
        } catch is CancellationError { return .unchanged }
        catch is BlockTooDeep { return .refused(.cannotFormatJSON) }
        catch { return .refused(.noJSONBlock) }
    }

    static func checkEnclosingBlock(in text: String, selection: NSRange, allowsComments: Bool) throws -> EditorDiagnosticCheck {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        let length = text.utf16.count
        guard selection.location >= 0, selection.location <= length, selection.length >= 0,
              selection.length <= length - selection.location, let selected = Range(selection, in: text) else {
            return .unavailable("Place the caret in a JSON object or array.")
        }
        let lower = text.utf8.distance(from: text.utf8.startIndex, to: selected.lowerBound)
        let upper = text.utf8.distance(from: text.utf8.startIndex, to: selected.upperBound)
        let input = Array(text.utf8)
        let region: Range<Int>
        do {
            guard let found = try block(in: input, containing: lower..<upper) else {
                return .unavailable("Place the caret in an object or array with opening and closing delimiters.")
            }
            region = found
        } catch is BlockTooDeep {
            return .unavailable("This block exceeds the JSON nesting limit.")
        } catch is JSONTextTokens.Incomplete {
            return .unavailable("Finish the open string or comment, then check the JSON block again.")
        }
        let segment = String(decoding: input[region], as: UTF8.self)
        switch try LocalJSONCheck.check(segment, allowsComments: allowsComments) {
        case .unavailable(let message): return .unavailable(message)
        case .checked(let issues, let more):
            guard !issues.isEmpty else { return .checked(issues: [], moreIssues: false) }
            let start = String(decoding: input[..<region.lowerBound], as: UTF8.self).utf16.count
            let lines = EditorLineIndex(text)
            let diagnostics = issues.compactMap { documentDiagnostic(EditorDiagnostic($0), blockStart: start, lines: lines) }
            guard diagnostics.count == issues.count else {
                return .unavailable("Traverse could not locate the JSON issue in this draft.")
            }
            return .checked(issues: diagnostics, moreIssues: more)
        }
    }

    private static func documentDiagnostic(_ issue: EditorDiagnostic, blockStart: Int, lines: EditorLineIndex) -> EditorDiagnostic? {
        let offset = blockStart + issue.offset
        guard let location = lines.location(at: offset) else { return nil }
        let firstProperty = issue.firstProperty.flatMap { property -> LocalJSONCheck.SourceLocation? in
            let offset = blockStart + property.offset
            guard let location = lines.location(at: offset) else { return nil }
            return .init(offset: offset, line: location.line, column: location.column)
        }
        // A scoped check says nothing about whether repairing the entire draft is safe.
        return .init(offset: offset, line: location.line, column: location.column, message: issue.message,
                     marksPreviousCharacter: issue.marksPreviousCharacter, firstProperty: firstProperty)
    }

    static func compactRecords(in source: NSString, selectedLines: ClosedRange<Int>, selection: NSRange,
                               index: EditorLineIndex, maximumBytes: Int) -> EditorLineCommandPlan {
        guard let first = index.contentRange(at: selectedLines.lowerBound),
              let last = index.contentRange(at: selectedLines.upperBound) else { return .unchanged }
        var formatted = ""
        var changed = false
        var resultSelection: NSRange?
        let single = selectedLines.count == 1
        for line in selectedLines {
            guard !Task.isCancelled else { return .unchanged }
            guard let scope = index.contentRange(at: line) else { return .refused(.invalidSelection) }
            let record = source.substring(with: scope)
            let local: NSRange
            if single {
                let start = selection.location - scope.location
                local = .init(location: start, length: min(selection.length, scope.length - start))
            } else { local = .init(location: 0, length: 0) }
            if line != selectedLines.lowerBound { formatted.append("\n") }
            switch plan(.compact, text: record, selection: local, maximumBytes: maximumBytes) {
            case .unchanged:
                formatted.append(record)
            case .replace(let edit):
                changed = true
                formatted.append(edit.text)
                if single {
                    resultSelection = .init(location: scope.location + edit.selection.location, length: edit.selection.length)
                }
            case .refused(.jsonSyntaxIssue(let issue)):
                guard let located = documentDiagnostic(issue, blockStart: scope.location, lines: index) else {
                    return .refused(.cannotFormatJSON)
                }
                return .refused(.jsonSyntaxIssue(located))
            case .refused(let reason): return .refused(reason)
            case .select, .selectCodeNames: return .refused(.invalidSelection)
            }
        }
        guard changed, !Task.isCancelled else { return .unchanged }
        let range = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        return .replace(.init(range: range, text: formatted,
            selection: resultSelection ?? .init(location: range.location, length: formatted.utf16.count)))
    }

    private static func block(in input: [UInt8], containing selection: Range<Int>) throws -> Range<Int>? {
        var cursor = 0
        var open: [(offset: Int, closing: UInt8)] = []
        while let token = try JSONTextTokens.next(input, cursor: &cursor, allowsComments: true) {
            try Task.checkCancellation()
            guard case .symbol(let marker) = token.kind else { continue }
            if marker == 123 || marker == 91 {
                guard open.count < 512 else { throw BlockTooDeep() }
                open.append((token.range.lowerBound, marker == 123 ? 125 : 93))
            } else if marker == 125 || marker == 93 {
                guard let start = open.popLast(), start.closing == marker else { open.removeAll(); continue }
                let end = token.range.upperBound
                if start.offset <= selection.lowerBound, selection.lowerBound < end, selection.upperBound <= end {
                    return start.offset..<end
                }
            }
        }
        return nil
    }

    private typealias Kind = JSONTextTokens.Kind

    private static func canEndValue(_ kind: Kind?) -> Bool {
        kind == .value || kind == .symbol(93) || kind == .symbol(125)
    }

    private static func followedByColon(_ input: [UInt8], after end: Int, allowsComments: Bool) throws -> Bool {
        var cursor = end
        do {
            while let next = try JSONTextTokens.next(input, cursor: &cursor, allowsComments: allowsComments) {
                if next.kind != .lineComment && next.kind != .blockComment { return next.kind == .symbol(58) }
            }
        } catch is JSONTextTokens.Incomplete {
            // The main pass preserves this unfinished string or comment.
            return false
        }
        return false
    }

    private enum Spacing { case none, space, line }
    private struct TooLarge: Error {}
    private struct BlockTooDeep: Error {}
}
