import Foundation

/// Lexical styling for component source. Imported files and framework
/// expressions stay in the editor as text.
enum EditorComponentSyntax {
    static func color(_ units: [UInt16], language: TextSyntaxLanguage, stylesWords: Bool,
                      cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var output = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                if language == .astro { try frontmatter(stylingWords: stylesWords, into: &output) }
                let base = output.index
                let markup = Array(units[base...])
                let result = EditorMarkupSyntax.color(markup, xml: false, component: true, cancelled: cancellation)
                guard case .tokens(let tokens) = result else { return result }
                var tagStart: Int?
                var embedded: (language: TextSyntaxLanguage, start: Int)?
                for (index, token) in tokens.enumerated() {
                    try output.poll()
                    let range = token.range.location..<NSMaxRange(token.range)
                    if let body = embedded, token.kind == .string, range.lowerBound == body.start {
                        try append(range: (base + range.lowerBound)..<(base + range.upperBound),
                            as: body.language, stylingWords: stylesWords, into: &output)
                        embedded = nil
                        continue
                    }
                    embedded = nil
                    if token.kind == .punctuation, range.count == 1, markup[range.lowerBound] == 60 {
                        tagStart = index
                    } else if token.kind == .punctuation, markup[range.upperBound - 1] == 62 {
                        if range.count == 1, let start = tagStart,
                           let matched = embeddedLanguage(tokens, tag: start..<index, markup: markup, component: language) {
                            embedded = (matched, range.upperBound)
                        }
                        tagStart = nil
                    } else if token.kind == .punctuation, markup[range.lowerBound] == 60 {
                        // Closing tags, processing instructions and declarations are not openers.
                        tagStart = nil
                    }
                    try output.emit(base + range.lowerBound, token.kind, end: base + range.upperBound)
                }
                return output.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func frontmatter(stylingWords: Bool, into output: inout EditorLexicalCursor) throws {
        guard let source = try locateFrontmatter(in: &output) else { return }
        try output.emit(source.opening, .punctuation, end: source.opening + 3)
        try append(range: source.body, as: .typescript, stylingWords: stylingWords, into: &output)
        if let closing = source.closing { try output.emit(closing, .punctuation, end: closing + 3) }
    }

    private struct AstroFrontmatter {
        let opening: Int
        let body: Range<Int>
        let closing: Int?
    }

    private static func locateFrontmatter(in output: inout EditorLexicalCursor) throws -> AstroFrontmatter? {
        let first = output.at(0, 0xfeff) ? 1 : 0
        guard let opening = fenceEnd(at: first, output: &output) else { return nil }
        output.index = opening
        while output.index < output.units.count {
            let line = output.index
            if let next = fenceEnd(at: line, output: &output) {
                output.index = next
                return .init(opening: first, body: opening..<line, closing: line)
            }
            while output.index < output.units.count && !output.at(output.index, 10) && !output.at(output.index, 13) {
                try output.advance()
            }
            if output.at(output.index, 13) { try output.advance() }
            if output.at(output.index, 10) { try output.advance() }
        }
        return .init(opening: first, body: opening..<output.units.count, closing: nil)
    }

    private struct SectionTag {
        let name: String
        let range: Range<Int>
        let attributes: Range<Int>
        let closing: Bool
        let selfClosing: Bool

        var isSection: Bool { name == "script" || name == "style" || name == "template" }
    }

    private static func tag(_ tokens: [TextSyntaxToken], at index: Int, in units: [UInt16]) -> SectionTag? {
        let first = tokens[index]
        guard first.kind == .punctuation, units[first.range.location] == 60, index + 1 < tokens.count,
              first.range.length == 1 || (first.range.length == 2 && units[first.range.location + 1] == 47) else { return nil }
        let name = tokens[index + 1]
        guard name.kind == .keyword, name.range.location == NSMaxRange(first.range), name.range.length <= 180 else { return nil }
        let start = index + 2
        for next in start..<min(tokens.count, start + 64) {
            let terminator = tokens[next]
            guard terminator.kind == .punctuation else { continue }
            let location = terminator.range.location, end = NSMaxRange(terminator.range)
            if units[location] == 60 { return nil }
            if units[end - 1] == 62 {
                return .init(name: text(name, in: units).lowercased(), range: first.range.location..<end,
                    attributes: start..<next, closing: first.range.length == 2, selfClosing: terminator.range.length == 2)
            }
        }
        return nil
    }

    static func outline(_ source: String, language: TextSyntaxLanguage, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        withoutActuallyEscaping(cancelled) { cancellation in
            if cancellation() { return .init(availability: .limited, entries: []) }
            let units = Array(source.utf16)
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            var entries: [EditorDocumentOutline.Entry] = []
            var scopes: [EditorDocumentOutline.Scope] = []
            var limited = false

            func section(_ name: String, at offset: Int) -> EditorDocumentOutline.Entry? {
                guard let line = lines.location(at: offset)?.line else { return nil }
                return .init(title: name, line: line, offset: offset, depth: 0, kind: .heading)
            }

            do {
                if language == .astro, let frontmatter = try locateFrontmatter(in: &cursor),
                   let entry = section("Frontmatter", at: frontmatter.opening) {
                    entries.append(entry)
                    if let closing = frontmatter.closing {
                        scopes.append(.init(entry: entry, end: closing + 3))
                    } else { limited = true }
                }
                let base = cursor.index
                let units = Array(units[base...])
                guard case .tokens(let tokens) = EditorMarkupSyntax.color(units, xml: false,
                    component: true, cancelled: cancellation) else { return .init(availability: .limited, entries: entries) }
                var templateNoted = false
                var open: [(name: String, entry: EditorDocumentOutline.Entry?)] = []
                for index in tokens.indices {
                    try cursor.poll()
                    guard let current = tag(tokens, at: index, in: units) else { continue }
                    if current.isSection && current.closing {
                        guard open.last?.name == current.name, let start = open.popLast() else { limited = true; continue }
                        if let entry = start.entry { scopes.append(.init(entry: entry, end: base + current.range.upperBound)) }
                        continue
                    }
                    guard !current.closing else { continue }
                    guard entries.count < EditorDocumentOutline.maximumEntries, open.count < 32 else {
                        limited = true
                        break
                    }
                    let start = base + current.range.lowerBound
                    if !current.isSection {
                        if (language == .astro || language == .svelte), !templateNoted, open.isEmpty,
                           let entry = section(language == .astro ? "Template" : "Markup", at: start) {
                            entries.append(entry)
                            templateNoted = true
                        }
                        continue
                    }
                    let title = if current.name == "style" { "Styles" }
                        else if current.name == "template" { "Template" }
                        else if language == .vue, current.attributes.contains(where: {
                            tokens[$0].kind == .property && text(tokens[$0], in: units) == "setup"
                        }) { "Script Setup" }
                        else if language == .svelte, current.attributes.contains(where: {
                            tokens[$0].kind == .property && text(tokens[$0], in: units) == "module"
                        }) { "Module Script" }
                        else { "Script" }
                    let entry = open.isEmpty ? section(title, at: start) : nil
                    if let entry { entries.append(entry) }
                    if !current.selfClosing { open.append((current.name, entry)) }
                }
                if cancellation() { return .init(availability: .limited, entries: []) }
                let availability: EditorDocumentOutline.Availability = limited || !open.isEmpty ? .limited : .ready
                return .init(availability: availability, entries: entries, scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
            } catch { return .init(availability: .limited, entries: []) }
        }
    }

    private static func fenceEnd(at offset: Int, output: inout EditorLexicalCursor) -> Int? {
        guard output.at(offset, 45), output.at(offset + 1, 45), output.at(offset + 2, 45) else { return nil }
        var end = offset + 3
        // A fence is one line and can have trailing horizontal whitespace.
        while end - offset <= 256 && end < output.units.count && EditorLexicalCursor.horizontal(output.units[end]) { end += 1 }
        if end == output.units.count { return end }
        if output.at(end, 13) { return output.at(end + 1, 10) ? end + 2 : end + 1 }
        return output.at(end, 10) ? end + 1 : nil
    }

    private static func embeddedLanguage(_ tokens: [TextSyntaxToken], tag: Range<Int>, markup: [UInt16],
                                         component: TextSyntaxLanguage) -> TextSyntaxLanguage? {
        guard (2...64).contains(tag.count) else { return nil }
        let name = tokens[tag.lowerBound + 1]
        guard name.kind == .keyword, name.range.location == NSMaxRange(tokens[tag.lowerBound].range) else { return nil }
        let tagName = text(name, in: markup).lowercased()
        guard tagName == "script" || tagName == "style" else { return nil }
        var lang: String?, type: String?
        var index = tag.lowerBound + 2
        while index < tag.upperBound {
            let item = tokens[index]
            index += 1
            guard item.kind == .property, index + 1 < tag.upperBound else { continue }
            let key = text(item, in: markup).lowercased()
            guard key == "lang" || key == "type", text(tokens[index], in: markup) == "=" else { continue }
            let value = tokens[index + 1]
            index += 2
            var spelling = text(value, in: markup).lowercased()
            if value.kind == .string {
                guard let quote = spelling.first, quote == "\"" || quote == "'",
                      spelling.last == quote, spelling.count >= 2 else { return nil }
                spelling = String(spelling.dropFirst().dropLast())
            } else if value.kind != .property { return nil }
            if key == "lang" {
                guard lang == nil else { return nil }
                lang = spelling
            } else {
                guard type == nil else { return nil }
                type = spelling
            }
        }
        if tagName == "style" {
            guard type == nil || type == "text/css" else { return nil }
            return switch lang {
            case nil, "css": .css
            case "scss": .scss
            case "less": .less
            default: nil
            }
        }
        if type == "application/json" || type == "application/ld+json" { return lang == nil ? .json : nil }
        guard type == nil || ["module", "text/javascript", "application/javascript"].contains(type ?? "") else { return nil }
        return switch lang {
        case nil: component == .astro ? .typescript : .javascript
        case "js", "javascript": .javascript
        case "ts", "typescript": .typescript
        default: nil
        }
    }

    private static func text(_ token: TextSyntaxToken, in units: [UInt16]) -> String {
        String(decoding: units[token.range.location..<NSMaxRange(token.range)], as: UTF16.self)
    }

    private static func append(range: Range<Int>, as language: TextSyntaxLanguage, stylingWords: Bool,
                               into output: inout EditorLexicalCursor) throws {
        guard !range.isEmpty else { return }
        let body = String(decoding: output.units[range], as: UTF16.self)
        let tokens = stylingWords ? TextSyntax.color(body, language: language, cancelled: output.cancelled)
            : TextSyntax.contextTokens(body, language: language, cancelled: output.cancelled)
        switch tokens {
        case .plain(.cancelled): throw EditorLexicalStop.cancelled
        case .plain(.tokenBudget): throw EditorLexicalStop.tokenBudget
        case .plain: try output.emit(range.lowerBound, .string, end: range.upperBound)
        case .tokens(let result):
            for token in result {
                try output.poll()
                try output.emit(range.lowerBound + token.range.location, token.kind,
                    end: range.lowerBound + NSMaxRange(token.range))
            }
        }
    }
}
