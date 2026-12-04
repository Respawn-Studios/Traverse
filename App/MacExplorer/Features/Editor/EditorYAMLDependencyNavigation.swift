import Foundation

/// Follows literal dependency names in one open workflow or Compose draft.
/// Expressions and aliases are never evaluated, and no other file is opened.
enum EditorYAMLDependencyNavigation: Sendable {
    case workflow, compose

    private struct Name {
        let text: String
        let range: NSRange

        func contains(_ offset: Int) -> Bool {
            NSLocationInRange(offset, range) || offset == NSMaxRange(range)
        }
    }

    static func supportsWorkflow(_ url: URL) -> Bool {
        guard url.isFileURL, ["yml", "yaml"].contains(url.pathExtension.lowercased()) else { return false }
        return url.deletingLastPathComponent().pathComponents.suffix(2).elementsEqual([".github", "workflows"])
    }

    static func supportsCompose(filename: String) -> Bool {
        let name = filename as NSString
        guard ["yml", "yaml"].contains(name.pathExtension.lowercased()) else { return false }
        return ["compose", "compose.override", "docker-compose", "docker-compose.override"]
            .contains(name.deletingPathExtension.lowercased())
    }

    func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
              cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        let document = self == .workflow ? "workflow" : "Compose file"
        let definition = self == .workflow ? "job" : "service"
        let collection = self == .workflow ? "jobs" : "services"
        let dependency = self == .workflow ? "needs" : "depends_on"
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled(),
              case .tokens(let tokens) = TextSyntax.color(draft, language: .yaml, cancelled: cancelled) else {
            return .unavailable("Open a \(document) within the YAML navigation limit.")
        }
        let source = draft as NSString
        let outline = EditorYAMLBlockStructure.read(source, lines: .init(draft), tokens: tokens, cancelled: cancelled)
        let entries = outline.entries
        let heading = entries.indices.filter { entries[$0].kind == .heading }
        guard outline.availability == .ready, !cancelled(),
              heading.isEmpty || (heading == [0] && entries[0].valueRange == nil && entries.dropFirst().allSatisfy { $0.depth > 0 }) else {
            return .unavailable("Dependency navigation needs one complete YAML document.")
        }
        if let end = tokens.firstIndex(where: {
            $0.kind == .keyword && $0.range.length == 3 && source.substring(with: $0.range) == "..."
        }), tokens.dropFirst(end + 1).contains(where: { $0.kind != .comment }) {
            return .unavailable("Dependency navigation needs one complete YAML document.")
        }
        let rootDepth = heading.isEmpty ? 0 : 1
        let keys = Dictionary(tokens.lazy.filter { $0.kind == .property }
            .map { ($0.range.location, $0.range) }, uniquingKeysWith: { first, _ in first })
        func key(_ entry: EditorYAMLBlockStructure.Entry) -> Name? {
            guard entry.kind == .property, let range = keys[entry.offset] else { return nil }
            return literal(range.location..<NSMaxRange(range), in: source)
        }
        let maps = entries.indices.filter { entries[$0].depth == rootDepth && key(entries[$0])?.text == collection }
        guard maps.count == 1, let start = maps.first, entries[start].valueRange == nil else {
            return .unavailable("Open a \(document) with one literal \(collection) mapping.")
        }
        let namedBlocks = entries.dropFirst(start + 1).prefix { $0.depth > rootDepth }
        var declarations: [Name] = []
        var references: [Name] = []
        for block in Self.blocks(at: rootDepth + 1, in: namedBlocks) {
            guard !cancelled() else { return .unavailable("Dependency navigation stopped.") }
            guard let head = block.first, let name = key(head) else { continue }
            declarations.append(name)
            let fields = Self.blocks(at: rootDepth + 2, in: block.dropFirst()).filter { field in
                field.first.flatMap(key)?.text == dependency
            }
            guard fields.count == 1, let field = fields.first, let entry = field.first else { continue }
            if let range = entry.valueRange {
                if self == .workflow, let name = literal(range, in: source) { references.append(name) }
                else if let items = flowList(range, in: source) { references += items }
            } else {
                let elements = field.dropFirst().filter { $0.depth == rootDepth + 3 }
                if self == .compose, elements.allSatisfy({ $0.kind == .property }) {
                    let names = elements.compactMap(key)
                    if names.count == elements.count, Set(names.map(\.text)).count == names.count { references += names }
                } else {
                    let names = elements.compactMap { element in
                        element.kind == .element ? element.valueRange.flatMap { literal($0, in: source) } : nil
                    }
                    if elements.count == names.count { references += names }
                }
            }
        }
        guard !cancelled() else { return .unavailable("Dependency navigation stopped.") }
        let reference = references.first { $0.contains(caret) }
        let selected = direction == .target ? reference : reference ?? declarations.first { $0.contains(caret) }
        guard let selected else { return .unavailable("Place the cursor on a literal \(definition) name or \(dependency) entry.") }
        let matches = declarations.filter { $0.text == selected.text }
        guard matches.count == 1, let declaration = matches.first else {
            return .unavailable("No unique \(definition) matches this name in the open \(document).")
        }
        let ranges = direction == .target ? [declaration.range] : references.filter { $0.text == selected.text }.map(\.range)
        guard !ranges.isEmpty else { return .unavailable("No \(collection) list this name under \(dependency) in the open \(document).") }
        return .locations(ranges, named: selected.text, in: draft)
    }

    private static func blocks(at depth: Int, in entries: ArraySlice<EditorYAMLBlockStructure.Entry>) -> [ArraySlice<EditorYAMLBlockStructure.Entry>] {
        let starts = entries.indices.filter { entries[$0].depth == depth }
        return zip(starts, starts.dropFirst() + [entries.endIndex]).map { entries[$0..<$1] }
    }

    private static func trim(_ input: Range<Int>, in source: NSString) -> Range<Int> {
        var start = input.lowerBound, end = input.upperBound
        if start < end && source.character(at: end - 1) == 13 { end -= 1 }
        while start < end && EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
        while start < end && EditorLexicalCursor.horizontal(source.character(at: end - 1)) { end -= 1 }
        return start..<end
    }

    private func literal(_ range: Range<Int>, in source: NSString) -> Name? {
        var span = Self.trim(range, in: source)
        guard (1...130).contains(span.count) else { return nil }
        let quote = source.character(at: span.lowerBound)
        if quote == 34 || quote == 39 {
            guard span.count > 2, source.character(at: span.upperBound - 1) == quote else { return nil }
            span = (span.lowerBound + 1)..<(span.upperBound - 1)
        }
        guard self == .compose || EditorLexicalCursor.asciiIdentifierStart(source.character(at: span.lowerBound)) else { return nil }
        guard span.allSatisfy({
            let unit = source.character(at: $0)
            return EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || (self == .compose && unit == 46)
        }) else { return nil }
        let location = NSRange(location: span.lowerBound, length: span.count)
        return .init(text: source.substring(with: location), range: location)
    }

    private func flowList(_ range: Range<Int>, in source: NSString) -> [Name]? {
        let span = Self.trim(range, in: source)
        guard (2...4_096).contains(span.count), source.character(at: span.lowerBound) == 91,
              source.character(at: span.upperBound - 1) == 93 else { return nil }
        let end = span.upperBound - 1
        var items: [Name] = []
        var start = span.lowerBound + 1
        for split in start...end where split == end || source.character(at: split) == 44 {
            let value = start..<split
            if split == end && Self.trim(value, in: source).isEmpty { return items }
            guard items.count < 128, let item = literal(value, in: source) else { return nil }
            items.append(item)
            start = split + 1
        }
        return items
    }
}
