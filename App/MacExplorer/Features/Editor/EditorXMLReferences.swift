import ExplorerCore
import FileOperations
import Foundation

/// Literal in-draft XML IDs and the SVG attribute forms that refer to them.
/// This does not interpret CSS stylesheets or load resources.
enum EditorXMLReferences {
    enum Query {
        case id(String), atCaret(Int, EditorDraftReferenceDirection)
    }

    private static let presentationAttributes: Set<String> = [
        "clip-path", "fill", "filter", "marker", "marker-start", "marker-mid", "marker-end", "mask", "stroke"
    ]
    static let maximumIDInputBytes = 1_024

    static func requestedID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = value.hasPrefix("#") ? value.dropFirst() : value[...]
        return isID(id) ? String(id) : nil
    }

    static func find(_ query: Query, in draft: String, encoding: TextDocumentFormat.Encoding) throws -> EditorDraftReferenceResult {
        switch try EditorXMLCheck.check(draft, processingNamespaces: true, encoding: encoding) {
        case .unavailable(let reason): return .unavailable(reason)
        case .checked(let issues, let more) where !issues.isEmpty || more:
            return .unavailable("Check the XML syntax before using element IDs.")
        case .checked: break
        }
        let limit = EditorDraftReferenceResult.unavailable("This draft exceeds the XML structure limit for element IDs.")
        guard case .tokens(let tokens) = TextSyntax.color(draft, language: .xml, cancelled: { Task.isCancelled }) else {
            try Task.checkCancellation()
            return limit
        }
        let source = draft as NSString
        let outline = EditorMarkupSyntax.xmlOutline(source, lines: .init(draft), tokens: tokens, cancelled: { Task.isCancelled })
        try Task.checkCancellation()
        guard !outline.limited, outline.diagnostic == nil else { return limit }
        let caret: Int? = if case .atCaret(let offset, _) = query { offset } else { nil }
        var declarations: [Data: [NSRange]] = [:]
        var uses: [Data: [NSRange]] = [:]
        var declarationAtCaret: Data?
        var useAtCaret: Data?
        var hasBase = false

        for entry in outline.entries {
            try Task.checkCancellation()
            if entry.title.split(separator: ":").last == "base" { hasBase = true }
            guard let range = entry.valueRange else { continue }
            guard let attributes = EditorMarkupSyntax.attributes(in: range, source: source) else { return limit }
            for attribute in attributes {
                if attribute.name == "xml:base" { hasBase = true }
                if attribute.name == "id" || attribute.name == "xml:id" {
                    let value = source.substring(with: attribute.value)
                    guard !value.contains("&"), !value.utf16.contains(where: EditorLexicalCursor.white) else {
                        return .unavailable("Element IDs must be literal and contain no spaces or entity references.")
                    }
                    guard isID(value[...]) else { continue }
                    let id = Data(value.utf8)
                    declarations[id, default: []].append(attribute.value)
                    if contains(caret, in: attribute.value) { declarationAtCaret = id }
                } else if let id = fragment(in: attribute, source: source) {
                    uses[id, default: []].append(attribute.value)
                    if contains(caret, in: attribute.value) { useAtCaret = id }
                }
            }
        }
        let requested: Data?
        var findUses = false
        switch query {
        case .id(let name):
            requested = requestedID(name).map { Data($0.utf8) }
        case .atCaret(_, let direction):
            guard !hasBase else { return .unavailable("A base URL can point these references to another document.") }
            findUses = direction == .references
            requested = findUses ? declarationAtCaret : useAtCaret
        }
        guard let id = requested else {
            switch query {
            case .id: return .unavailable("Enter an XML element ID.")
            case .atCaret(_, .references): return .unavailable("Place the caret in an id or xml:id value.")
            case .atCaret(_, .target): return .unavailable("Place the caret in a literal #ID or url(#ID) reference.")
            }
        }
        guard let matching = declarations[id], !matching.isEmpty else {
            return .unavailable("No matching element ID was found in this draft.")
        }
        guard matching.count == 1 else { return .unavailable("This element ID is declared more than once.") }
        let results = findUses ? uses[id] ?? [] : matching
        guard !results.isEmpty else { return .unavailable("No supported references to this ID were found in the draft.") }
        return .locations(results, named: String(decoding: id, as: UTF8.self), in: draft)
    }

    private static func contains(_ caret: Int?, in value: NSRange) -> Bool {
        guard let caret else { return false }
        return (value.location...NSMaxRange(value)).contains(caret)
    }

    private static func isID(_ value: Substring) -> Bool {
        value.utf16.count <= 256 && EditorMarkupSyntax.TagRename.isName(value)
    }

    private static func fragment(in attribute: EditorMarkupSyntax.Attribute, source: NSString) -> Data? {
        guard attribute.name == "href" || presentationAttributes.contains(attribute.name),
              (2...262).contains(attribute.value.length) else { return nil }
        let value = source.substring(with: attribute.value)
        let id: Substring
        if attribute.name == "href", value.hasPrefix("#") { id = value.dropFirst() }
        else if attribute.name != "href", value.hasPrefix("url(#"), value.hasSuffix(")") {
            id = value.dropFirst(5).dropLast()
        } else { return nil }
        return isID(id) ? Data(id.utf8) : nil
    }

}
