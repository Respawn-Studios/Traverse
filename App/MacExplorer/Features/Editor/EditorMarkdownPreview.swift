import Foundation

enum EditorMarkdownFormat: Int, CaseIterable, Sendable {
    case bold, italic, inlineCode, strikethrough

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .inlineCode: "Markdown Inline Code"
        case .strikethrough: "Strikethrough"
        }
    }

    var key: String {
        switch self {
        case .bold: "b"
        case .italic: "i"
        case .inlineCode, .strikethrough: ""
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .inlineCode: "chevron.left.forwardslash.chevron.right"
        case .strikethrough: "strikethrough"
        }
    }
}

enum EditorMarkdownBlockStyle: Int, CaseIterable, Sendable {
    case paragraph, heading1, heading2, heading3, heading4, heading5, heading6
    case bulletedList, numberedList, quote, checklistItem, codeBlock
    static let uncheckedTaskPrefix = "[ ] "

    var title: String {
        switch self {
        case .paragraph: "Body Text"
        case .bulletedList: "Bulleted List"
        case .numberedList: "Numbered List"
        case .quote: "Quote"
        case .checklistItem: "Checklist Item"
        case .codeBlock: "Code Block"
        default: "Heading \(rawValue)"
        }
    }

    var marker: String {
        switch self {
        case .paragraph: ""
        case .bulletedList: "- "
        case .numberedList: "1. "
        case .quote: "> "
        case .checklistItem: "- " + Self.uncheckedTaskPrefix
        case .codeBlock: "```"
        default: String(repeating: "#", count: rawValue) + " "
        }
    }

    var isHeading: Bool { (1...6).contains(rawValue) }

    static func style(for intent: PresentationIntent) -> Self? {
        let kinds = intent.components.map(\.kind)
        if kinds == [.paragraph] { return .paragraph }
        if kinds == [.paragraph, .blockQuote] { return .quote }
        if kinds.count == 1, case .header(let level) = kinds[0], (1...6).contains(level) { return .init(rawValue: level) }
        guard kinds.count == 3, kinds[0] == .paragraph, case .listItem = kinds[1] else { return nil }
        return switch kinds[2] {
        case .unorderedList: .bulletedList
        case .orderedList: .numberedList
        default: nil
        }
    }
}

enum EditorMarkdownTableAction: Int, CaseIterable, Sendable {
    case insert, convertSelection, alignLeft, alignCenter, alignRight, insertRowBelow

    var title: String {
        switch self {
        case .insert: "Insert Table"
        case .convertSelection: "Convert Tab-Separated Selection to Table"
        case .insertRowBelow: "Insert Table Row Below"
        case .alignLeft: "Align Column Left"
        case .alignCenter: "Center Column"
        case .alignRight: "Align Column Right"
        }
    }

    var alignment: PresentationIntent.TableColumn.Alignment? {
        switch self {
        case .insert, .convertSelection, .insertRowBelow: nil
        case .alignLeft: .left
        case .alignCenter: .center
        case .alignRight: .right
        }
    }
}

enum EditorMarkdownPreview {
    private typealias Block = EditorDocumentPreview.Block
    private static let maximumBytes = EditorDocumentPreview.maximumBytes
    private static let maximumRuns = EditorDocumentPreview.maximumRuns
    private static let taskPrefix = try? NSRegularExpression(pattern: #"[ \t]*(?:>[ \t]*)*(?:[-+*]|[0-9]{1,9}[.)])[ \t]+(\[[ xX]\])[ \t]+"#)
    private static let underline = try? NSRegularExpression(pattern: #"(?m)^ {0,3}(-+|=+)[ \t]*\r?$"#)
    private static let headingCharacters = CharacterSet.alphanumerics.union(.nonBaseCharacters)

    struct Link: Sendable {
        let label: String
        let target: String
        let isImage: Bool
        let line: Int
        let offset: Int
    }

    enum LinkReview: Sendable {
        case links([Link], limited: Bool)
        case unavailable(String)
    }

    enum HeadingLink: Equatable, Sendable {
        enum Unavailability: Equatable, Sendable { case noLink, noHeading, partialDraft }
        case heading(offset: Int)
        case unavailable(Unavailability)
    }

    static func reviewLinks(_ text: String) throws -> LinkReview {
        try Task.checkCancellation()
        guard text.utf8.count <= maximumBytes else {
            return .unavailable("Markdown link review supports drafts up to 128 KiB.")
        }
        guard let parsed = try? parseDraft(text) else {
            return .unavailable("This draft could not be read as Markdown.")
        }
        guard parsed.runs.count <= maximumRuns else {
            return .unavailable("This draft contains too many formatted sections to review.")
        }
        let maximumLinks = 256
        var links: [Link] = []
        for (index, run) in parsed.runs.enumerated() {
            if index.isMultiple(of: 32) { try Task.checkCancellation() }
            guard let target = run.imageURL ?? run.link, let position = run.markdownSourcePosition,
                  let range = Range(position, in: text) else { continue }
            guard links.count < maximumLinks else { return .links(links, limited: true) }
            let label = String(parsed.characters[run.range].prefix(180)).split(whereSeparator: \.isNewline)
                .joined(separator: " ").trimmingCharacters(in: .whitespaces)
            links.append(.init(label: label, target: target.relativeString, isImage: run.imageURL != nil,
                               line: position.startLine, offset: NSRange(range, in: text).location))
        }
        try Task.checkCancellation()
        return .links(links, limited: false)
    }

    static func headingLink(in text: String, at caret: Int, lines: EditorLineIndex) -> HeadingLink {
        guard !Task.isCancelled, text.utf8.count <= maximumBytes, let parsed = try? parseDraft(text),
              parsed.runs.count <= maximumRuns else { return .unavailable(.partialDraft) }
        var fragment: String?
        for (index, run) in parsed.runs.enumerated() {
            if index.isMultiple(of: 32), Task.isCancelled { return .unavailable(.partialDraft) }
            guard run.imageURL == nil, let link = run.link?.relativeString, link.hasPrefix("#"),
                  let target = link.dropFirst().removingPercentEncoding, !target.isEmpty,
                  let position = run.markdownSourcePosition, let range = Range(position, in: text),
                  NSLocationInRange(caret, NSRange(range, in: text)) else { continue }
            fragment = target
            break
        }
        guard let fragment else { return .unavailable(.noLink) }

        var used = Set<String>(), nextSuffix: [String: Int] = [:]
        for heading in headings(in: parsed, cancelled: { Task.isCancelled }) {
            if Task.isCancelled { return .unavailable(.partialDraft) }
            let base = headingSlug(heading.title)
            guard !base.isEmpty else { continue }
            var anchor = base
            if !used.insert(anchor).inserted {
                var suffix = nextSuffix[base, default: 1]
                repeat {
                    anchor = "\(base)-\(suffix)"
                    suffix += 1
                } while !used.insert(anchor).inserted
                nextSuffix[base] = suffix
            }
            if anchor == fragment, let offset = lines.start(ofLine: heading.firstLine) { return .heading(offset: offset) }
        }
        return .unavailable(Task.isCancelled ? .partialDraft : .noHeading)
    }

    private static func headingSlug(_ title: String) -> String {
        var slug = ""
        for scalar in title.lowercased().unicodeScalars {
            if scalar == " " { slug.append("-") }
            else if scalar == "-" || scalar == "_" || headingCharacters.contains(scalar) { slug.unicodeScalars.append(scalar) }
        }
        return slug
    }

    private struct TaskMarker {
        let range: NSRange
        let isChecked: Bool
        var glyph: String { isChecked ? "☑" : "☐" }
    }

    private static func taskMarker(in text: String, line: NSRange) -> TaskMarker? {
        guard let match = taskPrefix?.firstMatch(in: text, options: .anchored, range: line) else { return nil }
        let marker = match.range(at: 1)
        return .init(range: marker, isChecked: (text as NSString).character(at: marker.location + 1) != 32)
    }

    static func prepare(_ text: String, cancelled: @Sendable () -> Bool) -> EditorDocumentPreview? {
        guard !cancelled() else { return nil }
        guard let parsed = try? parseDraft(text) else {
            return .unavailable("The Markdown preview could not read this draft.")
        }
        return render(parsed, in: text, lines: EditorLineIndex(text), cancelled: cancelled)
    }

    /// The formatter supplies the block semantics for underlined headings.
    /// Without an open preview, skip parsing drafts that have no candidate.
    static func preparePresentation(_ text: String, lines: EditorLineIndex, syntax: TextSyntaxResult,
                                    rendersPreview: Bool, cancelled: @Sendable () -> Bool)
        -> (outline: EditorDocumentOutline, preview: EditorDocumentPreview?) {
        let withinLimit = text.utf8.count <= maximumBytes
        let hasCandidate = withinLimit && !cancelled()
            && underline?.firstMatch(in: text, range: .init(location: 0, length: lines.length)) != nil
        let parsed = withinLimit && !cancelled() && (rendersPreview || hasCandidate) ? try? parseDraft(text) : nil
        let headings = hasCandidate ? parsed.map { underlinedHeadings($0, in: text, lines: lines, cancelled: cancelled) } ?? [] : []
        let outline = EditorDocumentOutline.markdown(text, lines: lines, syntax: syntax,
                                                     underlined: headings, cancelled: cancelled)
        guard rendersPreview, !cancelled() else { return (outline, nil) }
        guard withinLimit else { return (outline, .unavailable("Markdown Preview supports drafts up to 128 KiB.")) }
        guard let parsed else { return (outline, .unavailable("The Markdown preview could not read this draft.")) }
        return (outline, render(parsed, in: text, lines: lines, cancelled: cancelled))
    }

    private static func underlinedHeadings(_ parsed: AttributedString, in text: String, lines: EditorLineIndex,
                                          cancelled: () -> Bool)
        -> [(entry: EditorDocumentOutline.Entry, underlineLine: Int)] {
        guard let underline else { return [] }
        let source = text as NSString
        return headings(in: parsed, cancelled: cancelled).compactMap { heading in
            guard heading.isTopLevel, heading.level <= 2, let start = lines.start(ofLine: heading.firstLine),
                  let rule = lines.contentRange(at: heading.lastLine),
                  let marker = underline.firstMatch(in: text, options: .anchored, range: rule), marker.range == rule,
                  source.character(at: marker.range(at: 1).location) == (heading.level == 1 ? 61 : 45) else { return nil }
            let title = EditorDocumentOutline.title(heading.title as NSString, start: 0, length: heading.title.utf16.count)
            guard !title.isEmpty else { return nil }
            return (.init(title: title, line: heading.firstLine, offset: start, depth: heading.level - 1, kind: .heading),
                    heading.lastLine + 1)
        }
    }

    private struct Heading {
        let title: String
        let level: Int
        let firstLine: Int
        let lastLine: Int
        let isTopLevel: Bool
    }

    private static func headings(in parsed: AttributedString, cancelled: () -> Bool) -> [Heading] {
        guard parsed.runs.count <= maximumRuns else { return [] }
        struct Header {
            let id: Int
            let level: Int
            let isTopLevel: Bool
            var bounds: Range<AttributedString.Index>
            var firstLine: Int?
            var lastLine: Int?
        }
        var headings: [Heading] = []
        var current: Header?
        func finish(_ header: Header?) {
            guard let header, let first = header.firstLine, let last = header.lastLine else { return }
            let content = String(parsed.characters[header.bounds]).split(whereSeparator: \.isNewline)
                .joined(separator: " ").trimmingCharacters(in: .whitespaces)
            headings.append(.init(title: content, level: header.level, firstLine: first, lastLine: last, isTopLevel: header.isTopLevel))
        }
        for (index, run) in parsed.runs.enumerated() {
            if index.isMultiple(of: 32), cancelled() { return [] }
            guard let components = run.presentationIntent?.components, let component = components.first,
                  case .header(let level) = component.kind, (1...6).contains(level) else {
                finish(current)
                current = nil
                continue
            }
            if current?.id != component.identity {
                finish(current)
                current = .init(id: component.identity, level: level, isTopLevel: components.count == 1, bounds: run.range)
            }
            guard var header = current else { continue }
            header.bounds = header.bounds.lowerBound..<run.range.upperBound
            if let position = run.markdownSourcePosition, position.startLine > 0, position.endLine >= position.startLine {
                header.firstLine = header.firstLine ?? position.startLine
                header.lastLine = max(header.lastLine ?? 0, position.endLine)
            }
            current = header
        }
        finish(current)
        return headings
    }

    private static func render(_ parsed: AttributedString, in text: String, lines: EditorLineIndex,
                               cancelled: @Sendable () -> Bool) -> EditorDocumentPreview? {
        let limit = "This draft contains too many formatted sections to preview."
        let runCount = parsed.runs.count
        guard runCount <= maximumRuns else { return .unavailable(limit) }
        var blocks: [Block] = []
        var codeBlocks: [(Int, TextSyntaxLanguage)] = []
        var previousID: Int?, column = 0, columnCount = 0
        var remainingSeparators = maximumRuns - runCount
        var remainingAnchors = maximumRuns
        var bodyOffset = 0
        var renderedListItems: Set<Int> = []
        let source = text as NSString

        // Empty table cells have no attributed runs. Use the parser's
        // column positions to retain their places around the visible cells.
        func advanceColumn(to next: Int) -> Bool {
            let count = next - column
            guard count >= 0, count <= remainingSeparators, next < columnCount else { return false }
            if count > 0 {
                blocks[blocks.count - 1].spans.append(contentsOf: repeatElement(.columnSeparator, count: count))
                remainingSeparators -= count
                column = next
            }
            return true
        }

        for (index, run) in parsed.runs.enumerated() {
            if index.isMultiple(of: 32), cancelled() { return nil }
            let emphasis = run.inlinePresentationIntent ?? []
            let components = run.presentationIntent?.components ?? []
            let row = components.first { intent in
                if case .tableHeaderRow = intent.kind { return true }
                if case .tableRow = intent.kind { return true }
                return false
            }
            let group = row ?? components.first
            let groupID = group?.identity ?? -(index + 1)
            let line = run.markdownSourcePosition?.startLine
            var value = String(parsed.characters[run.range])
            if previousID != groupID {
                if columnCount > 0, !advanceColumn(to: columnCount - 1) { return .unavailable(limit) }
                column = 0; columnCount = 0
                let table = row == nil ? nil : components.first { component in
                    if case .table = component.kind { return true }
                    return false
                }
                if case .table(let columns) = table?.kind { columnCount = columns.count }
                let taskGlyph: String? = {
                    guard group?.kind == .paragraph, emphasis.isEmpty, run.link == nil, run.imageURL == nil,
                          let line, let body = lines.contentRange(at: line - 1), let task = taskMarker(in: text, line: body),
                          let position = run.markdownSourcePosition, let source = Range(position, in: text),
                          let raw = Range(task.range, in: text), source.lowerBound == raw.lowerBound,
                          value.hasPrefix(text[raw]) else { return nil }
                    return task.glyph
                }()
                var block = makeBlock(group: group?.kind, line: line, components: components,
                    table: table?.identity, renderedListItems: &renderedListItems,
                    raw: emphasis.contains(.blockHTML) || emphasis.contains(.inlineHTML),
                    taskGlyph: taskGlyph)
                if case .table(let columns) = table?.kind { block.columnAlignments = columns.map(\.alignment) }
                if let taskGlyph, block.listMarker == taskGlyph {
                    value = String(value.dropFirst(3).drop(while: { $0 == " " || $0 == "\t" }))
                }
                if case .codeBlock(let hint) = group?.kind, let language = fenceLanguage(hint) {
                    codeBlocks.append((blocks.count, language))
                }
                if block.kind == .code, let position = run.markdownSourcePosition {
                    block.lineAnchors = fencedLineAnchors(in: value, source: source, lines: lines,
                        position: position, limit: remainingAnchors)
                    remainingAnchors -= block.lineAnchors.count
                }
                blocks.append(block)
                bodyOffset = 0
                previousID = groupID
            }
            let current = blocks.count - 1
            if case .tableCell(let cell) = components.first?.kind, columnCount > 0, !advanceColumn(to: cell) {
                return .unavailable(limit)
            }
            let span: EditorDocumentPreview.Span = if run.imageURL != nil {
                .init(text: value.isEmpty ? "[Image]" : "[Image: \(value)]", isReference: true)
            } else { .init(text: value, emphasis: emphasis, isReference: run.link != nil) }
            let linksSourceLines = switch blocks[current].kind {
            case .paragraph, .heading: true
            default: false
            }
            if linksSourceLines, let line, remainingAnchors > 0, !span.text.isEmpty,
               let previousLine = blocks[current].lineAnchors.last?.line ?? blocks[current].sourceLine,
               line > previousLine, lines.start(ofLine: line) != nil {
                blocks[current].lineAnchors.append(.init(line: line, bodyOffset: bodyOffset))
                remainingAnchors -= 1
            }
            blocks[current].spans.append(span)
            bodyOffset += span.text.utf16.count
        }
        if columnCount > 0, !advanceColumn(to: columnCount - 1) { return .unavailable(limit) }
        var remainingTokens = remainingSeparators
        for (index, language) in codeBlocks where remainingTokens > 0 {
            if cancelled() { return nil }
            let code = blocks[index].spans.map(\.text).joined()
            if case .tokens(let tokens) = TextSyntax.color(code, language: language, cancelled: cancelled),
               tokens.count <= remainingTokens {
                blocks[index].codeTokens = tokens
                remainingTokens -= tokens.count
            }
        }
        return cancelled() ? nil : .document(blocks)
    }

    private static func fencedLineAnchors(in code: String, source: NSString, lines: EditorLineIndex,
                                          position: AttributedString.MarkdownSourcePosition,
                                          limit: Int) -> [Block.LineAnchor] {
        let firstLine = position.startLine + 1
        guard limit > 0, position.startColumn == 1, let fence = lines.contentRange(at: position.startLine - 1),
              fence.length >= 3, let bodyStart = lines.start(ofLine: firstLine) else { return [] }
        let marker = source.character(at: fence.location)
        guard marker == 96 || marker == 126, source.character(at: fence.location + 1) == marker,
              source.character(at: fence.location + 2) == marker else { return [] }

        // Foundation reports the opening fence as the first source position.
        // Only map body lines when the rendered code matches these source bytes.
        let body = EditorLineIndex(code)
        guard (1...limit).contains(body.contentLineCount), firstLine + body.contentLineCount - 1 <= position.endLine,
              body.length <= source.length - bodyStart,
              source.substring(with: .init(location: bodyStart, length: body.length)).utf16.elementsEqual(code.utf16)
        else { return [] }
        return body.starts.prefix(body.contentLineCount).enumerated().map {
            .init(line: firstLine + $0.offset, bodyOffset: $0.element)
        }
    }

    private static func fenceLanguage(_ hint: String?) -> TextSyntaxLanguage? {
        guard let hint else { return nil }
        let name: Substring?
        if hint.first == "{", hint.last == "}", hint.utf8.count <= 256 {
            name = hint.dropFirst().dropLast().split(maxSplits: 1) { $0.isWhitespace || $0 == "," }.first
        } else {
            name = hint.split(maxSplits: 1, whereSeparator: \.isWhitespace).first
        }
        guard let name, name.utf8.count <= 32 else { return nil }
        let key = name.lowercased()
        let language: TextSyntaxLanguage = switch key {
        case "c++": .cpp
        case "objective-c", "objc": .objectiveC
        case "objective-c++", "objc++": .objectiveCPP
        default: TextSyntaxLanguage.allCases.first { $0.rawValue.lowercased() == key }
            ?? .inferred(extension: key)
        }
        return language == .plain ? nil : language
    }

    static func tableEdit(_ action: EditorMarkdownTableAction, in text: String, lines: EditorLineIndex,
                          first: Int, last: Int, replacing range: NSRange, selection: NSRange) -> EditorIndentationReplacement? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled else { return nil }
        let source = text as NSString
        let selected = source.substring(with: range)
        let cells: [[String]]
        switch action {
        case .insert:
            guard selection.length == 0, EditorCodeSnippet.blankIndent(in: source, line: range) != nil else { return nil }
            cells = [["Column 1", "Column 2"], ["", ""]]
        case .convertSelection:
            guard selection.length > 0, selection.location == range.location,
                  NSMaxRange(selection) == NSMaxRange(range)
                    || (last + 1 < lines.starts.count && NSMaxRange(selection) == lines.starts[last + 1]),
                  let scanned = EditorDelimitedPreview.prepare(selected, delimiter: .tab, cancelled: { Task.isCancelled }),
                  case .document(let rows) = scanned.preview else { return nil }
            cells = rows.map { $0.spans.filter { !$0.isTableSeparator }.map(\.text) }
        case .alignLeft, .alignCenter, .alignRight:
            guard first == last, let alignment = action.alignment else { return nil }
            return alignTableColumn(alignment, in: text, lines: lines, selection: selection)
        case .insertRowBelow:
            guard first == last, selection.length == 0 else { return nil }
            return insertTableRow(in: text, lines: lines, at: first + 1)
        }
        guard let header = cells.first, header.count >= 2, cells.allSatisfy({ $0.count == header.count }) else { return nil }

        func needsSeparator(at line: Int) -> Bool {
            guard let range = lines.contentRange(at: line) else { return false }
            return !source.substring(with: range).allSatisfy { $0 == " " || $0 == "\t" }
        }
        let table = ([tableLine(header.map(literalTableCell)), tableLine(Array(repeating: "---", count: header.count))]
            + cells.dropFirst().map { tableLine($0.map(literalTableCell)) }).joined(separator: "\n")
        let prefix = needsSeparator(at: first - 1) ? "\n" : ""
        let replacement = prefix + table + (needsSeparator(at: last + 1) ? "\n" : "")
        let next = source.replacingCharacters(in: range, with: replacement)
        // Require a top-level table in the complete draft.
        guard next.utf8.count <= maximumBytes, !Task.isCancelled, let parsed = try? parseDraft(next),
              parsed.runs.count <= maximumRuns,
              isTopLevelTable(parsed, at: first + 1 + prefix.utf16.count, columns: header.count) else { return nil }
        let start = range.location + prefix.utf16.count
        let result = action == .insert ? NSRange(location: start + 2, length: "Column 1".utf16.count)
            : NSRange(location: start, length: table.utf16.count)
        return .init(range: range, text: replacement, selection: result)
    }

    private static func insertTableRow(in text: String, lines: EditorLineIndex, at sourceLine: Int) -> EditorIndentationReplacement? {
        guard let parsed = try? parseDraft(text), parsed.runs.count <= maximumRuns,
              let row = parsed.runs.first(where: { run in
                  run.markdownSourcePosition?.startLine == sourceLine && run.presentationIntent?.components.last.map {
                      if case .table = $0.kind { return true }
                      return false
                  } == true
              }), let parts = row.presentationIntent?.components, let table = parts.last,
              case .table(let columns) = table.kind, (1...maximumRuns).contains(columns.count) else { return nil }
        let isHeader = parts.contains { $0.kind == .tableHeaderRow }
        let precedingLine = sourceLine + (isHeader ? 1 : 0)
        guard let preceding = lines.contentRange(at: precedingLine - 1) else { return nil }
        let firstCell = "New value"
        let replacement = "\n" + tableLine([firstCell] + Array(repeating: "", count: columns.count - 1))
        let range = NSRange(location: NSMaxRange(preceding), length: 0)
        let updated = (text as NSString).replacingCharacters(in: range, with: replacement)
        guard updated.utf8.count <= maximumBytes, !Task.isCancelled,
              let verified = try? parseDraft(updated), verified.runs.count <= maximumRuns,
              verified.runs.contains(where: { run in
                  guard run.markdownSourcePosition?.startLine == precedingLine + 1,
                        let components = run.presentationIntent?.components, components.last == table,
                        components.first?.kind == .tableCell(columnIndex: 0) else { return false }
                  return components.contains { if case .tableRow = $0.kind { return true }; return false }
              }) else { return nil }
        return .init(range: range, text: replacement,
                     selection: .init(location: range.location + "\n| ".utf16.count, length: firstCell.utf16.count))
    }

    private static func tableLine(_ cells: [String]) -> String {
        "| " + cells.joined(separator: " | ") + " |"
    }

    private static func alignTableColumn(_ alignment: PresentationIntent.TableColumn.Alignment,
                                        in text: String, lines: EditorLineIndex, selection: NSRange) -> EditorIndentationReplacement? {
        guard let parsed = try? parseDraft(text), parsed.runs.count <= maximumRuns,
              let selected = Range(selection, in: text) else { return nil }
        let target = parsed.runs.lazy.compactMap { run -> (table: Int, column: Int, columns: [PresentationIntent.TableColumn])? in
            guard let position = run.markdownSourcePosition, let cell = Range(position, in: text),
                  cell.lowerBound <= selected.lowerBound, selected.upperBound <= cell.upperBound,
                  let components = run.presentationIntent?.components,
                  case .tableCell(let column) = components.first?.kind,
                  let root = components.last, case .table(let columns) = root.kind,
                  columns.indices.contains(column) else { return nil }
            return (root.identity, column, columns)
        }.first
        guard let target, let header = parsed.runs.first(where: { run in
            guard let components = run.presentationIntent?.components, components.last?.identity == target.table else { return false }
            return components.contains { if case .tableHeaderRow = $0.kind { true } else { false } }
        }), let headerLine = header.markdownSourcePosition?.startLine,
              let line = lines.contentRange(at: headerLine), let delimiter = Range(line, in: text) else { return nil }
        let raw = text[delimiter]
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var markers = raw.split(separator: "|", omittingEmptySubsequences: false)[...]
        if trimmed.first == "|" { markers = markers.dropFirst() }
        if trimmed.last == "|" { markers = markers.dropLast() }
        guard markers.count == target.columns.count else { return nil }
        let cell = markers[markers.startIndex + target.column]
        guard let start = cell.firstIndex(where: { !$0.isWhitespace }), let end = cell.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let marker = start..<text.index(after: end)
        let old = text[marker]
        let dashes = old.dropFirst(old.first == ":" ? 1 : 0).dropLast(old.last == ":" ? 1 : 0)
        guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
        let replacement: String
        switch alignment {
        case .left: replacement = ":" + dashes
        case .center: replacement = ":" + dashes + ":"
        case .right: replacement = dashes + ":"
        @unknown default: return nil
        }

        // Only one parsed table's column intent may change. The rest of the
        // rendered document, including literal text and links, must match.
        var columns = target.columns
        columns[target.column] = .init(alignment: alignment)
        let table = PresentationIntent(.table(columns: columns), identity: target.table, parent: nil)
        var expected = parsed
        for run in parsed.runs {
            if Task.isCancelled { return nil }
            guard let parts = run.presentationIntent?.components, parts.last?.identity == target.table else { continue }
            expected[run.range].presentationIntent = parts.dropLast().reversed().reduce(table) { parent, member in
                PresentationIntent(member.kind, identity: member.identity, parent: parent)
            }
        }
        guard verifies(expected, in: text, replacing: marker, with: replacement) else { return nil }
        let range = NSRange(marker, in: text), enclosing = NSUnionRange(range, selection)
        let unchanged = (text as NSString).substring(with: enclosing) as NSString
        let updated = unchanged.replacingCharacters(in: .init(location: range.location - enclosing.location, length: range.length),
            with: replacement)
        let shift = range.location < selection.location ? replacement.utf16.count - range.length : 0
        return .init(range: enclosing, text: updated, selection: .init(location: selection.location + shift, length: selection.length))
    }

    private static func isTopLevelTable(_ parsed: AttributedString, at line: Int, columns: Int) -> Bool {
        parsed.runs.contains { run in
            guard run.markdownSourcePosition?.startLine == line, let parts = run.presentationIntent?.components,
                  let root = parts.last, case .table(let definitions) = root.kind, definitions.count == columns else { return false }
            return parts.contains { if case .tableHeaderRow = $0.kind { true } else { false } }
        }
    }

    private static func literalTableCell(_ value: String) -> String {
        let leading = value.prefix { $0 == " " }.count, trailing = value.reversed().prefix { $0 == " " }.count
        let lastContent = value.count - trailing
        return value.enumerated().reduce(into: "") { result, element in
            let (index, character) = element
            switch character {
            case " " where index < leading || index >= lastContent: result += "&#32;"
            case "|": result += "&#124;"
            case "\\": result += "&#92;"
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "*", "_", "~", "`", "[", "]", "!": result += "\\" + String(character)
            default: result.append(character)
            }
        }
    }

    static func formattingEdit(_ format: EditorMarkdownFormat, in text: String,
                               selection: NSRange) -> EditorIndentationReplacement? {
        let intent: InlinePresentationIntent, fences: [String]
        switch format {
        case .inlineCode: return inlineCodeEdit(in: text, selection: selection)
        case .bold: (intent, fences) = (.stronglyEmphasized, ["**", "__"])
        case .italic: (intent, fences) = (.emphasized, ["*", "_"])
        case .strikethrough: (intent, fences) = (.strikethrough, ["~~"])
        }
        guard var span = inlineSpan(in: text, selection: selection), let fence = fences.first else { return nil }
        let body = text[span.selected], width = fence.utf16.count
        let editRange: Range<String.Index>, replacement: String, prefix: Int
        if span.intent.contains(intent) {
            // Remove a whole style span only, with the matching delimiters.
            guard span.selected == span.source,
                  let opening = text.index(span.selected.lowerBound, offsetBy: -width, limitedBy: text.startIndex),
                  let closing = text.index(span.selected.upperBound, offsetBy: width, limitedBy: text.endIndex),
                  fences.contains(String(text[opening..<span.selected.lowerBound])),
                  text[opening..<span.selected.lowerBound] == text[span.selected.upperBound..<closing] else { return nil }
            editRange = opening..<closing
            replacement = String(body)
            prefix = 0
        } else {
            editRange = span.selected
            replacement = fence + body + fence
            prefix = width
        }
        let updated = span.intent.symmetricDifference(intent)
        span.document[span.rendered].inlinePresentationIntent = updated.isEmpty ? nil : updated
        guard verifies(span.document, in: text, replacing: editRange, with: replacement) else { return nil }
        let range = NSRange(editRange, in: text)
        return .init(range: range, text: replacement,
                     selection: .init(location: range.location + prefix, length: body.utf16.count))
    }

    static func linkEdit(destination: String, in text: String, selection: NSRange) -> EditorIndentationReplacement? {
        guard let target = EditorLinkMarkup.target(destination), var span = inlineSpan(in: text, selection: selection) else { return nil }
        let body = text[span.selected]
        let replacement = "[\(body)](<\(target.text)>)"
        span.document[span.rendered].link = target.url
        guard verifies(span.document, in: text, replacing: span.selected, with: replacement) else { return nil }
        let range = NSRange(span.selected, in: text)
        return .init(range: range, text: replacement, selection: .init(location: range.location + 1, length: body.utf16.count))
    }

    static func taskEdit(in text: String, line: NSRange, selection: NSRange) -> EditorIndentationReplacement? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled,
              selection.location >= line.location, NSMaxRange(selection) <= NSMaxRange(line),
              let marker = taskMarker(in: text, line: line),
              var span = inlineSpan(in: text, selection: marker.range),
              let block = span.document[span.rendered].presentationIntent, block.components.first?.kind == .paragraph,
              block.components.contains(where: { if case .listItem = $0.kind { return true }; return false }),
              let attributes = span.document[span.rendered].runs.first?.attributes else { return nil }
        let replacement = marker.isChecked ? "[ ]" : "[x]"
        span.document.replaceSubrange(span.rendered, with: AttributedString(replacement, attributes: attributes))
        guard verifies(span.document, in: text, replacing: span.selected, with: replacement) else { return nil }
        let body = (text as NSString).substring(with: line) as NSString
        let range = NSRange(location: marker.range.location - line.location, length: marker.range.length)
        return .init(range: line, text: body.replacingCharacters(in: range, with: replacement), selection: selection)
    }

    private struct InlineSpan {
        var document: AttributedString
        let selected: Range<String.Index>
        let source: Range<String.Index>
        let rendered: Range<AttributedString.Index>
        let intent: InlinePresentationIntent
    }

    private static func inlineSpan(in text: String, selection: NSRange) -> InlineSpan? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled,
              let selection = Range(selection, in: text), !text[selection].contains(where: \.isNewline),
              let start = text[selection].firstIndex(where: { !$0.isWhitespace }),
              let last = text[selection].lastIndex(where: { !$0.isWhitespace }),
              let expected = try? parseDraft(text), expected.runs.count <= maximumRuns else { return nil }

        let trimmed = start..<text.index(after: last)
        let body = text[trimmed]
        for run in expected.runs {
            if Task.isCancelled { return nil }
            let current = run.inlinePresentationIntent ?? []
            guard current.subtracting([.stronglyEmphasized, .emphasized, .strikethrough]).isEmpty,
                  run.link == nil, run.imageURL == nil, let position = run.markdownSourcePosition,
                  let source = Range(position, in: text), source.lowerBound <= trimmed.lowerBound,
                  trimmed.upperBound <= source.upperBound,
                  text[source].utf16.elementsEqual(String(expected.characters[run.range]).utf16) else { continue }

            let preceding = String(expected.characters[..<run.range.lowerBound]).utf16.count
            let rendered = String(expected.characters)
            let editStart = preceding + text[source.lowerBound..<start].utf16.count
            guard let characters = Range(NSRange(location: editStart, length: body.utf16.count), in: rendered),
                  let styled = Range(characters, in: expected) else { return nil }
            return .init(document: expected, selected: trimmed, source: source, rendered: styled, intent: current)
        }
        return nil
    }

    private static func verifies(_ document: AttributedString, in text: String, replacing range: Range<String.Index>,
                                 with replacement: String) -> Bool {
        let candidate = text.replacingCharacters(in: range, with: replacement)
        guard candidate.utf8.count <= maximumBytes, !Task.isCancelled,
              var verified = try? parseDraft(candidate), verified.runs.count <= maximumRuns else { return false }
        var expected = document
        expected.markdownSourcePosition = nil
        verified.markdownSourcePosition = nil
        // Exact visible content and attributes catch unintended markup changes.
        return !Task.isCancelled && expected == verified
    }

    private static func inlineCodeEdit(in text: String, selection: NSRange) -> EditorIndentationReplacement? {
        let available = maximumBytes - text.utf8.count
        guard available >= 2, let range = Range(selection, in: text), !range.isEmpty else { return nil }
        let body = text[range]
        guard !body.contains(where: \.isNewline) else { return nil }

        let bytes = body.utf8
        var currentRun = 0, longestRun = 0
        for byte in bytes {
            currentRun = byte == 96 ? currentRun + 1 : 0
            longestRun = max(longestRun, currentRun)
        }
        let width = longestRun + 1
        let backtickAtEdge = bytes.first == 96 || bytes.last == 96
        let spacesOnBothSides = bytes.first == 32 && bytes.last == 32 && bytes.contains { $0 != 32 }
        let padding = backtickAtEdge || spacesOnBothSides ? " " : ""
        guard 2 * (width + padding.utf8.count) <= available, !Task.isCancelled else { return nil }
        let fence = String(repeating: "`", count: width)
        let replacement = fence + padding + body + padding + fence
        let candidate = text.replacingCharacters(in: range, with: replacement)
        let content = NSRange(location: selection.location + width, length: selection.length + 2 * padding.utf16.count)

        // Check the surrounding Markdown with the same parser used by Preview.
        // A fence, escape or existing markup can prevent an inline span here.
        guard let parsed = try? parseDraft(candidate), !Task.isCancelled,
              parsed.runs.contains(where: { run in
                  guard run.inlinePresentationIntent?.contains(.code) == true,
                        let position = run.markdownSourcePosition, let source = Range(position, in: candidate),
                        NSRange(source, in: candidate) == content else { return false }
                  return String(parsed.characters[run.range]).utf16.elementsEqual(body.utf16)
              }) else { return nil }
        return .init(range: selection, text: replacement,
                     selection: .init(location: content.location + padding.utf16.count, length: selection.length))
    }

    static func codeBlockEdit(in text: String, lines: ClosedRange<Int>, range: NSRange,
                              selection: NSRange) -> EditorIndentationReplacement? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled, let bodyRange = Range(range, in: text) else { return nil }
        let body = text[bodyRange]
        if selection.length == 0 {
            guard body.utf8.allSatisfy({ $0 == 32 || $0 == 9 }) else { return nil }
        } else {
            guard selection.location == range.location,
                  selection.length == range.length || selection.length == range.length + 1 else { return nil }
        }

        var longest = 0, run = 0
        for byte in body.utf8 {
            run = byte == 96 ? run + 1 : 0
            longest = max(longest, run)
        }
        let width = max(EditorMarkdownBlockStyle.codeBlock.marker.utf16.count, longest + 1)
        guard 2 * width + 2 <= maximumBytes - text.utf8.count else { return nil }
        let fence = String(repeating: "`", count: width)
        let replacement = fence + "\n" + body + "\n" + fence
        let candidate = text.replacingCharacters(in: bodyRange, with: replacement)
        guard let before = fenceContext(in: text, lines: lines),
              let after = fenceContext(in: candidate, lines: lines.lowerBound...(lines.upperBound + 2), code: String(body) + "\n"),
              before == after else { return nil }

        return .init(range: range, text: replacement,
            selection: .init(location: selection.location + width + 1, length: selection.length))
    }

    private struct FenceContextRun: Equatable {
        let followsFence: Bool?
        let block: [BlockPart]
        let content: AttributedString
    }

    private static func fenceContext(in text: String, lines: ClosedRange<Int>, code: String? = nil) -> [FenceContextRun]? {
        guard !Task.isCancelled, let parsed = try? parseDraft(text), parsed.runs.count <= maximumRuns else { return nil }
        func touchedLines(_ run: AttributedString.Runs.Run) -> ClosedRange<Int>? {
            guard let position = run.markdownSourcePosition, position.startLine > 0,
                  position.endLine >= position.startLine else { return nil }
            return position.startLine...position.endLine
        }
        // A list, quote or wrapped paragraph can span the selection even when
        // each rendered run appears to belong to a separate line.
        var blockLines: [Int: ClosedRange<Int>] = [:]
        for run in parsed.runs {
            if Task.isCancelled { return nil }
            guard let identity = run.presentationIntent?.components.last?.identity, let span = touchedLines(run) else { continue }
            let previous = blockLines[identity] ?? span
            blockLines[identity] = min(span.lowerBound, previous.lowerBound)...max(span.upperBound, previous.upperBound)
        }

        var foundCode = false
        var identities: [Int: Int] = [:]
        var outside: [FenceContextRun] = []
        for run in parsed.runs {
            if Task.isCancelled { return nil }
            let parts = run.presentationIntent?.components ?? []
            let span = parts.last.flatMap { blockLines[$0.identity] } ?? touchedLines(run)
            if let span, span.overlaps(lines) {
                guard lines.contains(span.lowerBound), lines.contains(span.upperBound) else { return nil }
                if let code {
                    guard !foundCode, parts.count == 1, case .codeBlock = parts[0].kind, span == lines,
                          String(parsed.characters[run.range]).utf16.elementsEqual(code.utf16) else { return nil }
                    foundCode = true
                }
                continue
            }
            let block = parts.map { part in
                let identity = identities[part.identity] ?? identities.count
                identities[part.identity] = identity
                return BlockPart(kind: part.kind, identity: identity)
            }
            var content = AttributedString(parsed[run.range])
            content.presentationIntent = nil
            content.markdownSourcePosition = nil
            outside.append(.init(followsFence: span.map { $0.lowerBound > lines.upperBound }, block: block, content: content))
        }
        return code == nil || foundCode ? outside : nil
    }

    static func blockStyleEdit(_ style: EditorMarkdownBlockStyle, in text: String, line: Int,
                               range: NSRange, selection: NSRange) -> EditorIndentationReplacement? {
        if style == .checklistItem { return makeChecklistItem(in: text, line: line, range: range, selection: selection) }
        guard text.utf8.count <= maximumBytes, !Task.isCancelled, range.length > 0,
              NSMaxRange(selection) <= NSMaxRange(range), let parsed = try? parseDraft(text),
              let original = normalizedBlock(parsed, on: line) else { return nil }
        let source = text as NSString
        let originalLine = source.substring(with: range)
        let body = originalLine as NSString
        func advance(from start: Int, while predicate: (UInt16) -> Bool) -> Int {
            var end = start
            while end < body.length, predicate(body.character(at: end)) { end += 1 }
            return end
        }
        let indent = advance(from: 0) { $0 == 32 }
        guard indent <= 3, indent < body.length, body.character(at: indent) != 9 else { return nil }
        let markerEnd: Int
        let first = body.character(at: indent)
        switch original.style {
        case .paragraph: markerEnd = indent
        case .bulletedList:
            guard first == 42 || first == 43 || first == 45 else { return nil }
            markerEnd = indent + 1
        case .numberedList:
            let digits = advance(from: indent) { (48...57).contains($0) }
            guard (1...9).contains(digits - indent), digits < body.length else { return nil }
            let delimiter = body.character(at: digits)
            guard delimiter == 41 || delimiter == 46 else { return nil }
            markerEnd = digits + 1
        case .quote:
            guard first == 62 else { return nil }
            markerEnd = indent + 1
        default:
            guard advance(from: indent, while: { $0 == 35 }) == indent + original.style.rawValue,
                  indent + original.style.rawValue < body.length,
                  EditorLexicalCursor.horizontal(body.character(at: indent + original.style.rawValue)) else { return nil }
            markerEnd = indent + original.style.rawValue
        }
        let contentStart = advance(from: markerEnd, while: EditorLexicalCursor.horizontal)
        guard contentStart < body.length else { return nil }
        if original.style == style { return .init(range: range, text: originalLine, selection: selection) }

        let marker = if original.style.isHeading && style.isHeading {
            String(style.marker.dropLast()) + body.substring(with: .init(location: markerEnd, length: contentStart - markerEnd))
        } else { style.marker }
        let prefix = body.substring(to: indent) + marker
        var contentEnd = body.length
        if original.style.isHeading && !style.isHeading {
            var end = contentEnd
            while end > contentStart, EditorLexicalCursor.horizontal(body.character(at: end - 1)) { end -= 1 }
            var closing = end
            while closing > contentStart, body.character(at: closing - 1) == 35 { closing -= 1 }
            if closing < end, closing > contentStart, EditorLexicalCursor.horizontal(body.character(at: closing - 1)) {
                while closing > contentStart, EditorLexicalCursor.horizontal(body.character(at: closing - 1)) { closing -= 1 }
                contentEnd = closing
            }
        }
        let content = body.substring(with: NSRange(location: contentStart, length: contentEnd - contentStart))
        let replacement = prefix + content
        let candidate = source.replacingCharacters(in: range, with: replacement)
        guard candidate.utf8.count <= maximumBytes, !Task.isCancelled,
              let rebuilt = try? parseDraft(candidate), let changed = normalizedBlock(rebuilt, on: line),
              changed.style == style, original.content == changed.content,
              original.surrounding == changed.surrounding else { return nil }

        // Keep the caret or selected body text in place. A selection on a
        // removed marker moves to the nearest remaining character.
        func mapped(_ offset: Int) -> Int {
            let relative = offset - range.location
            return range.location + prefix.utf16.count + min(max(0, relative - contentStart), contentEnd - contentStart)
        }
        let start = mapped(selection.location), end = mapped(NSMaxRange(selection))
        return .init(range: range, text: replacement, selection: .init(location: start, length: end - start))
    }

    private static func makeChecklistItem(in text: String, line: Int, range: NSRange,
                                          selection: NSRange) -> EditorIndentationReplacement? {
        guard text.utf8.count <= maximumBytes, !Task.isCancelled,
              let bullet = blockStyleEdit(.bulletedList, in: text, line: line, range: range, selection: selection) else { return nil }
        if taskMarker(in: text, line: range) != nil {
            return .init(range: range, text: (text as NSString).substring(with: range), selection: selection)
        }
        let draft = (text as NSString).replacingCharacters(in: range, with: bullet.text)
        let body = bullet.text as NSString
        var offset = 0
        while offset < body.length, body.character(at: offset) == 32 { offset += 1 }
        guard offset < body.length, [42, 43, 45].contains(body.character(at: offset)) else { return nil }
        offset += 1
        while offset < body.length, EditorLexicalCursor.horizontal(body.character(at: offset)) { offset += 1 }
        let location = range.location + offset
        guard let insertion = Range(NSRange(location: location, length: 0), in: draft),
              var expected = try? parseDraft(draft), expected.runs.count <= maximumRuns,
              let run = expected.runs.first(where: { $0.markdownSourcePosition?.startLine == line }),
              let block = run.presentationIntent, EditorMarkdownBlockStyle.style(for: block) == .bulletedList else { return nil }
        let start = run.range.lowerBound, prefix = EditorMarkdownBlockStyle.uncheckedTaskPrefix
        var marker = AttributedString(prefix, attributes: run.attributes)
        marker.inlinePresentationIntent = nil; marker.link = nil; marker.imageURL = nil
        expected.replaceSubrange(start..<start, with: marker)
        guard verifies(expected, in: draft, replacing: insertion, with: prefix) else { return nil }
        let replacement = body.replacingCharacters(in: .init(location: offset, length: 0), with: prefix)
        func afterMarker(_ position: Int) -> Int { position >= location ? position + prefix.utf16.count : position }
        let startSelection = afterMarker(bullet.selection.location), endSelection = afterMarker(NSMaxRange(bullet.selection))
        return .init(range: range, text: replacement, selection: .init(location: startSelection, length: endSelection - startSelection))
    }

    private struct BlockPart: Equatable {
        let kind: PresentationIntent.Kind
        let identity: Int
    }

    private static func normalizedBlock(_ parsed: AttributedString, on line: Int)
        -> (style: EditorMarkdownBlockStyle, content: AttributedString, surrounding: [[BlockPart]])? {
        guard !Task.isCancelled, parsed.runs.count <= maximumRuns else { return nil }
        let block = parsed.runs.first { $0.markdownSourcePosition?.startLine == line }?.presentationIntent
        guard let block, let style = EditorMarkdownBlockStyle.style(for: block) else { return nil }
        let occupied = Set(block.components.map(\.identity))
        var identities: [Int: Int] = [:], surrounding: [[BlockPart]] = []
        var target: Range<AttributedString.Index>?
        for (index, run) in parsed.runs.enumerated() {
            if index.isMultiple(of: 32), Task.isCancelled { return nil }
            if run.presentationIntent == block {
                guard let position = run.markdownSourcePosition, position.startLine == line, position.endLine == line else { return nil }
                if let previous = target {
                    guard previous.upperBound == run.range.lowerBound else { return nil }
                    target = previous.lowerBound..<run.range.upperBound
                } else { target = run.range }
                surrounding.append([])
                continue
            }
            let parts = run.presentationIntent?.components ?? []
            guard !parts.contains(where: { occupied.contains($0.identity) }),
                  run.markdownSourcePosition?.startLine != line else { return nil }
            // The parser renumbers later blocks when a list or quote adds
            // nesting. Compare their group relationships and kinds instead.
            surrounding.append(parts.map { part in
                let identity = identities[part.identity] ?? identities.count
                identities[part.identity] = identity
                return .init(kind: part.kind, identity: identity)
            })
        }
        guard let target else { return nil }
        var content = parsed
        if #available(macOS 26.0, *) { content[target].listItemDelimiter = nil }
        content.presentationIntent = nil
        content.markdownSourcePosition = nil
        return (style, content, surrounding)
    }

    private static func parseDraft(_ text: String) throws -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .throwError, appliesSourcePositionAttributes: true)
        return try AttributedString(markdown: text, options: options)
    }

    private static func makeBlock(group: PresentationIntent.Kind?, line: Int?, components: [PresentationIntent.IntentType],
                                  table: Int?, renderedListItems: inout Set<Int>, raw: Bool, taskGlyph: String?) -> Block {
        let kind: Block.Kind = switch group {
        case .header(let level): .heading(level)
        case .codeBlock: .code
        case .tableHeaderRow: .tableRow(header: true, table: table ?? 0)
        case .tableRow: .tableRow(header: false, table: table ?? 0)
        case .thematicBreak: .divider
        default: raw ? .raw : .paragraph
        }
        let lists = components.filter { $0.kind == .orderedList || $0.kind == .unorderedList }
        let quoteDepth = components.filter { $0.kind == .blockQuote }.count
        var marker: String?
        if let item = components.first(where: { if case .listItem = $0.kind { return true }; return false }),
           renderedListItems.insert(item.identity).inserted, case .listItem(let ordinal) = item.kind {
            marker = taskGlyph ?? (lists.first?.kind == .orderedList ? "\(ordinal)." : "•")
        }
        return .init(kind: kind, sourceLine: line.flatMap { $0 > 0 ? $0 : nil },
            listDepth: min(lists.count, 8), quoteDepth: min(quoteDepth, 8), listMarker: marker)
    }
}
