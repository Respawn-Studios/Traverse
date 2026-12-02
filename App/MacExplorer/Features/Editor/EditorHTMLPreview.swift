import Foundation
import libxml2

enum EditorHTMLPreview {
    private static let excluded: Set<String> = [
        "head", "script", "style", "template", "iframe", "frame", "object", "embed",
        "svg", "math", "canvas", "audio", "video", "noscript", "select", "textarea"
    ]
    private static let blocks: Set<String> = [
        "article", "aside", "blockquote", "div", "dl", "dt", "dd", "fieldset", "figcaption", "figure",
        "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main", "nav",
        "ol", "p", "pre", "section", "table", "tr", "ul"
    ]

    static func prepare(_ text: String, cancelled: () -> Bool) -> EditorDocumentPreview? {
        guard !text.utf8.contains(0) else { return .unavailable("HTML Preview cannot read this draft.") }
        if text.allSatisfy(\.isWhitespace) { return .document([]) }
        let options = HTML_PARSE_NODEFDTD.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
            | HTML_PARSE_NONET.rawValue | HTML_PARSE_IGNORE_ENC.rawValue
        // The input is the current UTF-8 draft, with no base URL or I/O
        // callbacks. The HTML parser never receives a file or resource URL.
        guard let doc = text.withCString({ htmlReadMemory($0, Int32(text.utf8.count), nil, "UTF-8", Int32(options)) }) else {
            return .unavailable("HTML Preview could not read this draft.")
        }
        defer { xmlFreeDoc(doc) }
        var collector = Collector()
        do {
            try collector.walk(xmlDocGetRootElement(doc), context: .init(), depth: 0, cancelled: cancelled)
            collector.finishBlock()
            return cancelled() ? nil : .document(collector.blocks)
        } catch is CancellationError { return nil }
        catch { return .unavailable("This draft has too many nested or formatted sections to preview.") }
    }

    static func outline(from document: EditorDocumentPreview, text: String, lines: EditorLineIndex,
                        syntax: TextSyntaxResult, cancelled: () -> Bool) -> EditorDocumentOutline {
        guard case .document(let blocks) = document, case .tokens(let tokens) = syntax else {
            return .init(availability: .limited, entries: [])
        }
        let source = text as NSString
        var openings: [Int: [(offset: Int, level: Int)]] = [:]
        for token in tokens where token.kind == .keyword && token.range.length == 2 {
            if cancelled() { return .init(availability: .limited, entries: []) }
            let start = token.range.location
            guard start > 0, source.character(at: start - 1) == 60,
                  [72, 104].contains(source.character(at: start)),
                  (49...54).contains(source.character(at: start + 1)),
                  let line = lines.location(at: start - 1)?.line else { continue }
            openings[line, default: []].append((start - 1, Int(source.character(at: start + 1) - 48)))
        }

        var entries: [EditorDocumentOutline.Entry] = []
        var limited = false
        for block in blocks {
            guard case .heading(let level) = block.kind else { continue }
            if cancelled() { return .init(availability: .limited, entries: []) }
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; break }
            // The parser supplies a source line, not a column. Require a
            // unique matching source token instead of guessing on that line.
            guard let line = block.sourceLine, let candidates = openings[line], candidates.count == 1,
                  let tag = candidates.first, tag.level == level,
                  (entries.last?.offset ?? -1) < tag.offset else { limited = true; continue }
            let words = block.spans.map(\.text).joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let title = String(String.UnicodeScalarView(words.unicodeScalars.prefix(180)))
            guard !title.isEmpty else { continue }
            entries.append(.init(title: title, line: line, offset: tag.offset, depth: level - 1, kind: .heading))
        }
        let scopes = limited ? [] : EditorOutlineScopes.sectionScopes(entries, end: lines.length)
        return .init(availability: limited ? .limited : .ready, entries: entries, scopes: scopes)
    }

    private struct Context {
        var kind = EditorDocumentPreview.Block.Kind.paragraph
        var sourceLine: Int?
        var emphasis = InlinePresentationIntent()
        var isReference = false
        var quoteDepth = 0
        var listDepth = 0
        var listStart: Int?
        var marker: (node: Int, text: String)?
        var table: Int?
    }

    private enum Failure: Error { case limit }

    private struct Collector {
        private var visited = 0
        private var spanCount = 0
        private var markerNodes: Set<Int> = []
        private var pendingSpace = false
        private var block: EditorDocumentPreview.Block?
        private(set) var blocks: [EditorDocumentPreview.Block] = []

        mutating func walk(_ start: xmlNodePtr?, context inherited: Context, depth: Int,
                           cancelled: () -> Bool) throws {
            guard start != nil else { return }
            guard depth <= 48 else { throw Failure.limit }
            var next = start
            var ordinal = inherited.listStart ?? 1
            var cell = 0
            while let node = next {
                if cancelled() { throw CancellationError() }
                visited += 1
                guard visited <= 16_384 else { throw Failure.limit }
                next = node.pointee.next
                if node.pointee.type == XML_TEXT_NODE || node.pointee.type == XML_CDATA_SECTION_NODE {
                    if let content = node.pointee.content { try append(String(cString: content), context: inherited) }
                    continue
                }
                guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { continue }
                let tag = String(cString: name)
                guard !excluded.contains(tag), attribute("hidden", on: node) == nil else { continue }
                let isBlock = EditorHTMLPreview.blocks.contains(tag)
                var context = inherited
                let line = xmlGetLineNo(node)
                if isBlock {
                    finishBlock()
                    context.sourceLine = (1..<65_535).contains(line) ? line : nil
                } else if context.sourceLine == nil, (1..<65_535).contains(line) {
                    context.sourceLine = line
                }
                switch tag {
                case "b", "strong": context.emphasis.insert(.stronglyEmphasized)
                case "i", "em": context.emphasis.insert(.emphasized)
                case "s", "del": context.emphasis.insert(.strikethrough)
                case "code", "kbd", "samp": context.emphasis.insert(.code)
                case "a": context.isReference = true
                case "h1", "h2", "h3", "h4", "h5", "h6": context.kind = .heading(Int(tag.suffix(1)) ?? 1)
                case "pre": context.kind = .code
                case "blockquote": context.quoteDepth = min(context.quoteDepth + 1, 8)
                case "ul", "ol":
                    context.listDepth = min(context.listDepth + 1, 8)
                    context.listStart = tag == "ol" ? integerAttribute("start", on: node) ?? 1 : nil
                case "li":
                    ordinal = integerAttribute("value", on: node) ?? ordinal
                    context.marker = (visited, context.listStart == nil ? "•" : "\(ordinal).")
                    ordinal += 1
                case "table": context.table = visited
                case "tr": context.kind = .tableRow(header: firstElementName(in: node) == "th", table: context.table ?? visited)
                case "td", "th":
                    if cell > 0 { try append(.columnSeparator, context: context) }
                    cell += 1
                default: break
                }

                switch tag {
                case "br": try append("\n", context: context, verbatim: true)
                case "hr":
                    context.kind = .divider
                    try append(" ", context: context, verbatim: true)
                case "img":
                    context.isReference = true
                    let content = attribute("alt", on: node)?.pointee.children?.pointee.content
                    let alt = content.map { String(cString: $0) }
                    let label = String(alt?.prefix(240) ?? "")
                    try append(label.isEmpty ? "[Image]" : "[Image: \(label)]", context: context)
                default: try walk(node.pointee.children, context: context, depth: depth + 1, cancelled: cancelled)
                }
                if isBlock { finishBlock() }
            }
        }

        private mutating func append(_ value: String, context: Context, verbatim: Bool = false) throws {
            let text: String
            if verbatim || context.kind == .code {
                text = value
                pendingSpace = false
            } else {
                var collapsed = ""
                var hasText = block?.spans.last.map { !$0.text.hasSuffix("\n") } ?? false
                for scalar in value.unicodeScalars {
                    if [9, 10, 12, 13, 32].contains(scalar.value) { pendingSpace = hasText }
                    else {
                        if pendingSpace { collapsed += " "; pendingSpace = false }
                        collapsed.unicodeScalars.append(scalar)
                        hasText = true
                    }
                }
                text = collapsed
            }
            guard !text.isEmpty else { return }
            try append(.init(text: text, emphasis: context.emphasis, isReference: context.isReference), context: context)
        }

        private mutating func append(_ span: EditorDocumentPreview.Span, context: Context) throws {
            if span.isTableSeparator { pendingSpace = false }
            spanCount += 1
            guard spanCount <= EditorDocumentPreview.maximumRuns else { throw Failure.limit }
            if block == nil {
                let listMarker = context.marker.flatMap { markerNodes.insert($0.node).inserted ? $0.text : nil }
                block = .init(kind: context.kind, sourceLine: context.sourceLine, listDepth: context.listDepth,
                              quoteDepth: context.quoteDepth, listMarker: listMarker)
            }
            block?.spans.append(span)
        }

        mutating func finishBlock() {
            if let block { blocks.append(block) }
            block = nil
            pendingSpace = false
        }

        private func attribute(_ key: String, on node: xmlNodePtr) -> xmlAttrPtr? {
            var next = node.pointee.properties
            while let attr = next {
                if let name = attr.pointee.name, String(cString: name) == key { return attr }
                next = attr.pointee.next
            }
            return nil
        }

        private func integerAttribute(_ key: String, on node: xmlNodePtr) -> Int? {
            guard let value = attribute(key, on: node)?.pointee.children?.pointee.content,
                  let integer = Int(String(cString: value)), (-10_000...10_000).contains(integer) else { return nil }
            return integer
        }

        private func firstElementName(in node: xmlNodePtr) -> String? {
            var next = node.pointee.children
            while let child = next {
                if child.pointee.type == XML_ELEMENT_NODE, let name = child.pointee.name { return String(cString: name) }
                next = child.pointee.next
            }
            return nil
        }
    }
}
