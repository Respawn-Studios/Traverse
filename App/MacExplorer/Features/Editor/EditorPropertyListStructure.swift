import FileOperations
import Foundation

/// A projection of checked XML source. Values keep their authored spelling,
/// and keys use the editor's existing exact tag positions.
enum EditorPropertyListStructure {
    struct BooleanValue: Equatable, Sendable {
        let isTrue: Bool
        let opening: Range<Int>
        let closing: Range<Int>?

        var action: String { isTrue ? "Set to False" : "Set to True" }

        func replacement(in text: String) -> EditorIndentationReplacement? {
            let source = text as NSString
            let original = isTrue ? "true" : "false", changed = isTrue ? "false" : "true"
            let end = closing?.upperBound ?? opening.upperBound
            guard opening.lowerBound >= 0, opening.upperBound <= source.length, end <= source.length,
                  source.substring(with: NSRange(location: opening.lowerBound, length: opening.count)) == original else { return nil }
            var replacement = changed
            if let closing {
                guard closing.lowerBound >= opening.upperBound,
                      source.substring(with: NSRange(location: closing.lowerBound, length: closing.count)) == original else { return nil }
                let separator = NSRange(location: opening.upperBound, length: closing.lowerBound - opening.upperBound)
                replacement += source.substring(with: separator) + changed
            }
            return .init(range: NSRange(location: opening.lowerBound, length: end - opening.lowerBound), text: replacement,
                         selection: NSRange(location: opening.lowerBound, length: changed.utf16.count))
        }
    }

    private struct Container {
        let tag: String
        let depth: Int
        let row: Int?
        var count = 0
        var key: EditorDocumentOutline.Entry?
    }

    static func prepare(_ text: String, outline prepared: EditorDocumentOutline?, encoding: TextDocumentFormat.Encoding,
                        cancelled: @Sendable () -> Bool) -> EditorDocumentPreview? {
        if text.utf8.allSatisfy({ EditorLexicalCursor.white(UInt16($0)) }) { return .document([]) }
        let outline = prepared ?? EditorDocumentOutline.prepare(text: text,
            syntax: TextSyntax.color(text, language: .xml, cancelled: cancelled), language: .xml,
            lines: EditorLineIndex(text), cancelled: cancelled)
        if cancelled() { return nil }
        guard outline.availability == .ready else { return .unavailable("This draft exceeds the property list structure limit.") }
        guard outline.diagnostic == nil, outline.entries.first?.title == "plist",
              case .checked(let issues, false)? = try? EditorXMLCheck.check(text, propertyList: true, encoding: encoding), issues.isEmpty else {
            return .unavailable("Use Check Property List to review the draft before opening its structure.")
        }
        if cancelled() { return nil }
        let source = text as NSString
        let tags = Dictionary(uniqueKeysWithValues: outline.scopes.compactMap { scope in scope.tags.map { (scope.entry.offset, $0) } })
        func value(at entry: EditorDocumentOutline.Entry) -> String {
            guard let pair = tags[entry.offset] else { return "" }
            let start = pair.opening.upperBound
            let raw = source.substring(with: .init(location: start, length: pair.closing.lowerBound - start))
            let prefix = raw.unicodeScalars.prefix(160)
            return String(String.UnicodeScalarView(prefix)) + (prefix.endIndex != raw.unicodeScalars.endIndex ? "…" : "")
        }
        var blocks: [EditorDocumentPreview.Block] = []
        var ancestors = [Container(tag: "plist", depth: 0, row: nil)]
        let invalid = EditorDocumentPreview.unavailable("This property list uses an unsupported value structure.")

        func finish(_ container: Container) -> Bool {
            guard container.key == nil else { return false }
            guard let row = container.row else { return container.count == 1 }
            let kind = container.tag == "dict" ? "Dictionary" : "Array"
            let singular = container.tag == "dict" ? "entry" : "item"
            let plural = container.tag == "dict" ? "entries" : "items"
            blocks[row].spans.append(.init(text: "\(kind) · \(container.count) " + (container.count == 1 ? singular : plural)))
            return true
        }

        for entry in outline.entries.dropFirst() {
            if cancelled() { return nil }
            while let last = ancestors.last, last.depth >= entry.depth {
                guard finish(ancestors.removeLast()) else { return invalid }
            }
            guard let index = ancestors.indices.last, ancestors[index].depth + 1 == entry.depth else { return invalid }
            let parent = ancestors[index].tag
            if entry.title == "key" {
                guard parent == "dict", ancestors[index].key == nil else { return invalid }
                ancestors[index].key = entry
                continue
            }
            let key = ancestors[index].key
            guard parent != "dict" || key != nil else { return invalid }
            let name = if let key { String(reflecting: value(at: key)) }
                else if parent == "array" { "[\(ancestors[index].count)]" }
                else { "" }
            ancestors[index].key = nil
            ancestors[index].count += 1
            let anchor = key ?? entry
            let row = blocks.count
            var spans: [EditorDocumentPreview.Span] = name.isEmpty ? [] : [.init(text: name + "  ", emphasis: .stronglyEmphasized)]
            var boolean: BooleanValue?
            switch entry.title {
            case "dict", "array":
                ancestors.append(.init(tag: entry.title, depth: entry.depth, row: row))
            case "string": spans.append(.init(text: "String · " + String(reflecting: value(at: entry))))
            case "integer", "real", "date", "data":
                let raw = value(at: entry).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                spans.append(.init(text: entry.title.capitalized + " · " + raw))
            case "true", "false":
                spans.append(.init(text: "Boolean · " + entry.title))
                let nameStart = entry.offset + 1, nameLength = entry.title.utf16.count
                let closing = tags[entry.offset].map { pair in
                    let start = pair.closing.lowerBound + 2
                    return start..<(start + nameLength)
                }
                boolean = .init(isTrue: entry.title == "true", opening: nameStart..<(nameStart + nameLength), closing: closing)
            default: return invalid
            }
            blocks.append(.structure(depth: entry.depth - 1, line: anchor.line, offset: anchor.offset, spans: spans,
                                     propertyListBoolean: boolean))
        }
        while let container = ancestors.popLast() {
            guard finish(container) else { return invalid }
        }
        return .document(blocks)
    }
}
