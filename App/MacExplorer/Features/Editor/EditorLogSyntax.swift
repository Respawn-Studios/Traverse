import Foundation

/// Recognizes short severity prefixes in the already-open text. Preserve
/// unrecognized lines, stack traces and message bodies as ordinary text.
enum EditorLogSyntax {
    private static let prefixPattern = try? NSRegularExpression(pattern:
        #"^[ \t]*(?:([0-9]{4}-[0-9]{2}-[0-9]{2}[Tt ][0-9]{2}:[0-9]{2}:[0-9]{2}(?:[.,][0-9]{1,9})?(?:[Zz]|[+-][0-9]{2}:?[0-9]{2})?)[ \t]+)?(?:\[([A-Za-z]{3,8})\]|([A-Za-z]{3,8}))(?=[: \t\r]|$)"#)

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        guard let prefixPattern else { return .tokens([]) }
        var tokens: [TextSyntaxToken] = []
        var start = 0
        while start < units.count {
            if cancelled() { return .plain(.cancelled) }
            let contentEnd = units[start...].firstIndex(of: 10) ?? units.endIndex
            let length = min(128, contentEnd - start)
            let prefix = String(decoding: units[start..<(start + length)], as: UTF16.self)
            let localRange = NSRange(location: 0, length: prefix.utf16.count)
            defer { start = contentEnd + 1 }
            guard let match = prefixPattern.firstMatch(in: prefix, range: localRange),
                  NSMaxRange(match.range) < length || start + length == contentEnd else { continue }
            let time = match.range(at: 1), bracketed = match.range(at: 2)
            let level = bracketed.location == NSNotFound ? match.range(at: 3) : bracketed
            let spelling = (prefix as NSString).substring(with: level), upper = spelling.uppercased()
            guard time.location != NSNotFound || bracketed.location != NSNotFound || spelling == upper else { continue }
            let kind: TextSyntaxToken.Kind
            switch upper {
            case "WARN", "WARNING": kind = .logWarning
            case "ERR", "ERROR", "CRITICAL", "FATAL", "FAULT": kind = .logError
            case "DEBUG", "TRACE": kind = .comment
            case "INFO", "NOTICE": kind = .property
            default: continue
            }
            if time.location != NSNotFound {
                tokens.append(.init(range: .init(location: start + time.location, length: time.length), kind: .comment))
            }
            tokens.append(.init(range: .init(location: start + level.location, length: level.length), kind: kind))
            if tokens.count > TextSyntax.maximumTokens { return .plain(.tokenBudget) }
        }
        return cancelled() ? .plain(.cancelled) : .tokens(tokens)
    }

    static func outlineEntry(for token: TextSyntaxToken, in source: NSString,
                             lines: EditorLineIndex) -> EditorDocumentOutline.Entry? {
        let kind: EditorDocumentOutline.Entry.Kind
        switch token.kind {
        case .logWarning: kind = .logWarning
        case .logError: kind = .logError
        default: return nil
        }
        let start = token.range.location, bodyStart = NSMaxRange(token.range)
        guard let line = lines.location(at: start)?.line, let row = lines.contentRange(at: line - 1),
              bodyStart <= NSMaxRange(row) else { return nil }
        let body = source.substring(with: .init(location: bodyStart, length: min(120, NSMaxRange(row) - bodyStart)))
            .trimmingCharacters(in: CharacterSet(charactersIn: "] :\t\r"))
        let severity = source.substring(with: token.range).uppercased()
        let title = body.isEmpty ? severity : severity + " · " + body
        return .init(title: title, line: line, offset: start, depth: 0, kind: kind)
    }
}
