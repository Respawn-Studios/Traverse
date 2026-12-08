import Foundation

/// Text case transformation styles supported by Traverse Editor.
public enum TextCaseStyle: String, CaseIterable, Sendable {
    case uppercase
    case lowercase
    case titleCase
    case camelCase
    case pascalCase
    case snakeCase
    case kebabCase

    public var title: String {
        switch self {
        case .uppercase: "UPPERCASE"
        case .lowercase: "lowercase"
        case .titleCase: "Title Case"
        case .camelCase: "camelCase"
        case .pascalCase: "PascalCase"
        case .snakeCase: "snake_case"
        case .kebabCase: "kebab-case"
        }
    }
}

/// Pure, bounded, deterministic text-editing transforms and command-palette
/// ranking utilities shared across Traverse Editor and tests.
public enum EditorTextTransform {
    // MARK: - Case Transforms

    public static func transformCase(_ text: String, style: TextCaseStyle) -> String {
        guard !text.isEmpty else { return text }
        switch style {
        case .uppercase:
            return text.localizedUppercase
        case .lowercase:
            return text.localizedLowercase
        case .titleCase:
            return mapLinesPreservingEndings(text) { line in
                transformLinePreservingOuterWhitespace(line) { core in
                    core.localizedCapitalized
                }
            }
        case .camelCase:
            return mapLinesPreservingEndings(text) { line in
                transformLinePreservingOuterWhitespace(line) { core in
                    let words = splitIdentifierWords(core)
                    guard let first = words.first else { return core }
                    let head = first.lowercased()
                    let tail = words.dropFirst().map { capitalizeWord($0) }.joined()
                    return head + tail
                }
            }
        case .pascalCase:
            return mapLinesPreservingEndings(text) { line in
                transformLinePreservingOuterWhitespace(line) { core in
                    let words = splitIdentifierWords(core)
                    guard !words.isEmpty else { return core }
                    return words.map { capitalizeWord($0) }.joined()
                }
            }
        case .snakeCase:
            return mapLinesPreservingEndings(text) { line in
                transformLinePreservingOuterWhitespace(line) { core in
                    let words = splitIdentifierWords(core)
                    guard !words.isEmpty else { return core }
                    return words.map { $0.lowercased() }.joined(separator: "_")
                }
            }
        case .kebabCase:
            return mapLinesPreservingEndings(text) { line in
                transformLinePreservingOuterWhitespace(line) { core in
                    let words = splitIdentifierWords(core)
                    guard !words.isEmpty else { return core }
                    return words.map { $0.lowercased() }.joined(separator: "-")
                }
            }
        }
    }

    /// Splits identifiers and phrases into semantic words while respecting
    /// acronyms (`HTTPServer` → `["HTTP", "Server"]`, `parseJSONv2` → `["parse", "JSONv2"]`,
    /// `my_var-name` → `["my", "var", "name"]`).
    static func splitIdentifierWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(text)

        func flush() {
            if !current.isEmpty {
                words.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }

        for index in chars.indices {
            let ch = chars[index]
            if ch == "_" || ch == "-" || ch == "." || ch == "/" || ch.isWhitespace {
                flush()
                continue
            }
            if !current.isEmpty, let prev = current.last {
                let prevIsLower = prev.isLowercase
                let prevIsUpper = prev.isUppercase
                let prevIsDigit = prev.isNumber
                let curIsUpper = ch.isUppercase
                let curIsLower = ch.isLowercase
                let nextIsLower = (index + 1 < chars.count) ? chars[index + 1].isLowercase : false

                if (prevIsLower && curIsUpper) || (prevIsDigit && curIsUpper) {
                    flush()
                } else if prevIsUpper && curIsUpper && nextIsLower {
                    flush()
                } else if prevIsDigit && curIsLower && current.count > 1 && chars[index - 1].isNumber {
                    // Keep `v2` together, split `123abc` only if needed; leave compact tokens intact.
                }
            }
            current.append(ch)
        }
        flush()
        return words
    }

    private static func capitalizeWord(_ word: String) -> String {
        guard let first = word.first else { return "" }
        return String(first).uppercased() + word.dropFirst().lowercased()
    }

    private static func mapLinesPreservingEndings(_ text: String, _ transform: (String) -> String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var start = text.startIndex
        while start < text.endIndex {
            if let nl = text[start...].firstIndex(of: "\n") {
                let line = String(text[start..<nl])
                result.append(transform(line))
                result.append("\n")
                start = text.index(after: nl)
            } else {
                let line = String(text[start...])
                result.append(transform(line))
                break
            }
        }
        return result
    }

    private static func transformLinePreservingOuterWhitespace(_ line: String, _ transform: (String) -> String) -> String {
        guard let firstNonWS = line.firstIndex(where: { !$0.isWhitespace }),
              let lastNonWS = line.lastIndex(where: { !$0.isWhitespace }) else {
            return line
        }
        let leading = line[..<firstNonWS]
        let core = String(line[firstNonWS...lastNonWS])
        let trailing = line[line.index(after: lastNonWS)...]
        return String(leading) + transform(core) + String(trailing)
    }

    // MARK: - Line Transforms

    /// Joins lines with single spaces, trimming trailing horizontal whitespace
    /// from earlier lines and leading horizontal whitespace from continuation lines.
    public static func joinLines(_ text: String) -> String {
        guard text.contains("\n") else { return text }
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var joined: [String] = []
        for (index, raw) in rawLines.enumerated() {
            let trimmed: Substring
            if index == 0 {
                trimmed = trimTrailingHorizontalWhitespace(raw)
            } else if index == rawLines.count - 1 {
                trimmed = trimLeadingHorizontalWhitespace(raw)
            } else {
                trimmed = trimTrailingHorizontalWhitespace(trimLeadingHorizontalWhitespace(raw))
            }
            if !trimmed.isEmpty {
                joined.append(String(trimmed))
            }
        }
        return joined.joined(separator: " ")
    }

    /// Reverses the order of lines while preserving whether `text` ended with `\n`.
    public static func reverseLines(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let hasTrailingNewline = text.hasSuffix("\n")
        let body = hasTrailingNewline ? String(text.dropLast()) : text
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let reversed = lines.reversed().joined(separator: "\n")
        return hasTrailingNewline ? reversed + "\n" : reversed
    }

    /// Computes the exact UTF-16 deletion range covering all lines touched by
    /// `selection` and the resulting caret offset.
    public static func deleteLineRange(
        in source: NSString,
        selection: NSRange
    ) -> (deleteRange: NSRange, nextCaret: Int)? {
        let total = source.length
        guard total > 0, selection.location >= 0, selection.location <= total,
              selection.length >= 0, selection.length <= total - selection.location else {
            return nil
        }

        // If selection ends at the start of a new line (non-empty selection ending right after '\n'),
        // don't include that trailing untouched line.
        let effectiveSelection: NSRange
        if selection.length > 0,
           NSMaxRange(selection) > selection.location,
           source.character(at: NSMaxRange(selection) - 1) == 10 {
            effectiveSelection = NSRange(location: selection.location, length: selection.length - 1)
        } else {
            effectiveSelection = selection
        }

        let fullLineRange = source.lineRange(for: effectiveSelection)
        var deleteRange = fullLineRange

        // Deleting the final line when it has no trailing '\n' should also remove
        // the preceding '\n' so no dangling blank line is left behind.
        if NSMaxRange(deleteRange) == total,
           deleteRange.location > 0,
           source.character(at: NSMaxRange(deleteRange) - 1) != 10,
           source.character(at: deleteRange.location - 1) == 10 {
            deleteRange = NSRange(location: deleteRange.location - 1, length: deleteRange.length + 1)
        }

        let nextCaret = min(deleteRange.location, total - deleteRange.length)
        return (deleteRange, max(0, nextCaret))
    }

    // MARK: - Command Palette Fuzzy Scoring

    /// Deterministic ranked matcher for Editor Command Palette queries.
    /// Higher score = stronger match; returns `nil` when `query` does not match.
    public static func fuzzyCommandScore(
        query: String,
        title: String,
        category: String,
        shortcut: String
    ) -> Int? {
        let foldedQuery = fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !foldedQuery.isEmpty else { return 0 }

        let foldedTitle = fold(title)
        let foldedHaystack = fold(title + " " + category + " " + shortcut)
        let terms = foldedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return 0 }

        // 1. Exact title prefix
        if foldedTitle.hasPrefix(foldedQuery) {
            return 1000 - min(200, foldedTitle.count - foldedQuery.count)
        }

        // 2. All whitespace-separated terms present as substrings
        if terms.allSatisfy({ foldedHaystack.contains($0) }) {
            var score = 500
            let titleWords = foldedTitle.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            for term in terms {
                if foldedTitle.hasPrefix(term) { score += 120 }
                else if titleWords.contains(where: { $0.hasPrefix(term) }) { score += 90 }
                else if foldedTitle.contains(term) { score += 50 }
                else { score += 15 }
            }
            return score
        }

        // 3. Single-term ordered subsequence / acronym match against title (e.g. "jti" -> "Jump to Import…")
        if terms.count == 1, let subScore = subsequenceScore(needle: terms[0], haystack: foldedTitle) {
            return 200 + subScore
        }

        return nil
    }

    private static func subsequenceScore(needle: String, haystack: String) -> Int? {
        guard !needle.isEmpty else { return nil }
        let nChars = Array(needle)
        let hChars = Array(haystack)
        var nIndex = 0
        var bonus = 0
        var lastMatch = -2

        for (hIndex, ch) in hChars.enumerated() {
            guard nIndex < nChars.count else { break }
            if ch == nChars[nIndex] {
                let isWordStart = hIndex == 0 || !hChars[hIndex - 1].isLetter && !hChars[hIndex - 1].isNumber
                if isWordStart { bonus += 25 }
                if hIndex == lastMatch + 1 { bonus += 15 }
                lastMatch = hIndex
                nIndex += 1
            }
        }
        guard nIndex == nChars.count else { return nil }
        return max(1, bonus - (hChars.count - nChars.count))
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func trimLeadingHorizontalWhitespace(_ text: Substring) -> Substring {
        text.drop(while: { $0 == " " || $0 == "\t" })
    }

    private static func trimTrailingHorizontalWhitespace(_ text: Substring) -> Substring {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == " " || ch == "\t" { end = prev }
            else { break }
        }
        return text[..<end]
    }
}
