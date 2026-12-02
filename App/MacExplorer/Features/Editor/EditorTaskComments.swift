import Foundation

/// Only the lexer can admit a comment. The task list retains bounded snippets
/// from the prepared buffer and uses the editor's UTF-16 navigation offsets.
struct EditorTaskComments: Sendable, CustomDebugStringConvertible {
    struct Entry: Equatable, Sendable, CustomDebugStringConvertible {
        let marker: String
        let range: NSRange
        let line: Int
        let excerpt: String
        var debugDescription: String { "<editor task comment>" }
    }

    static let maximumEntries = 128
    let entries: [Entry]
    let hasMore: Bool
    var debugDescription: String { "<editor task comments>" }

    private static let heading = try? NSRegularExpression(
        pattern: #"^[\t /#*;<!\-]*(TODO|FIXME)(?![\p{L}\p{M}\p{N}_])"#,
        options: [.anchorsMatchLines, .caseInsensitive])

    static func supports(_ language: TextSyntaxLanguage) -> Bool {
        language != .plain && language != .json && language != .jsonLines
    }

    static func prepare(text: String, syntax: TextSyntaxResult, lines: EditorLineIndex,
                        cancelled: () -> Bool) -> Self? {
        guard case .tokens(let tokens) = syntax, let heading, !cancelled() else { return nil }
        let source = text as NSString
        var entries: [Entry] = []
        for token in tokens where token.kind == .comment {
            if cancelled() { return nil }
            guard token.range.location >= 0, NSMaxRange(token.range) <= source.length else { return nil }
            var hasMore = false
            heading.enumerateMatches(in: text, options: [], range: token.range) { match, _, stop in
                if cancelled() { stop.pointee = true; return }
                guard let match else { return }
                let range = match.range(at: 1)
                guard let location = lines.location(at: range.location), entries.last?.line != location.line else { return }
                if entries.count == maximumEntries { hasMore = true; stop.pointee = true; return }
                let marker = source.substring(with: range).uppercased()
                let lineEnd = lines.start(ofLine: location.line + 1).map { $0 - 1 } ?? source.length
                let excerpt = excerpt(in: source, after: NSMaxRange(range), until: min(lineEnd, NSMaxRange(token.range)))
                entries.append(Entry(marker: marker, range: range, line: location.line, excerpt: excerpt))
            }
            if hasMore { return Self(entries: entries, hasMore: true) }
        }
        return cancelled() ? nil : Self(entries: entries, hasMore: false)
    }

    private static func excerpt(in source: NSString, after start: Int, until limit: Int) -> String {
        guard start < limit else { return "" }
        var end = min(start + 112, limit)
        if end < limit && (0xDC00...0xDFFF).contains(source.character(at: end)) { end -= 1 }
        var detail = source.substring(with: .init(location: start, length: end - start))
            .trimmingCharacters(in: .whitespaces)
        if end == limit, let delimiter = ["*/", "-->"].first(where: detail.hasSuffix) {
            detail = detail.dropLast(delimiter.count).trimmingCharacters(in: .whitespaces)
        }
        if detail.first == ":" { detail = detail.dropFirst().trimmingCharacters(in: .whitespaces) }
        return end < limit ? detail + "…" : detail
    }
}
