import Foundation

/// Checks literal task definitions and calls in the open Task v3 draft.
enum EditorTaskfileNavigation {
    struct Name: Sendable, Equatable {
        let text: String
        let range: NSRange
        let line: Int

        func contains(_ offset: Int) -> Bool {
            NSLocationInRange(offset, range) || offset == NSMaxRange(range)
        }
    }

    struct Definition: Sendable, Equatable {
        let name: Name
        let summary: String?
    }

    struct Report: Sendable {
        let definitions: [Definition]
        let calls: [Name]
        private let callCounts: [String: Int]

        init(definitions: [Definition], calls: [Name]) {
            self.definitions = definitions
            self.calls = calls
            var counts: [String: Int] = [:]
            for call in calls { counts[call.text, default: 0] += 1 }
            callCounts = counts
        }

        func callCount(for name: String) -> Int { callCounts[name, default: 0] }
    }

    private typealias Entry = EditorDocumentOutline.Entry
    private static let filenames: Set<String> = ["taskfile.yml", "taskfile.yaml", "taskfile.dist.yml", "taskfile.dist.yaml"]

    static func supports(filename: String) -> Bool { filenames.contains(filename.lowercased()) }

    static func read(_ draft: String, cancelled: @Sendable () -> Bool) -> Report? {
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled(),
              case .tokens(let tokens) = TextSyntax.color(draft, language: .yaml, cancelled: cancelled) else { return nil }
        let source = draft as NSString
        let outline = EditorYAMLBlockStructure.read(source, lines: .init(draft), tokens: tokens, cancelled: cancelled)
        guard outline.availability == .ready, !cancelled() else { return nil }
        let entries = outline.entries
        let headings = entries.indices.filter { entries[$0].kind == .heading }
        guard headings.isEmpty || (headings == [0] && entries[0].valueRange == nil
            && entries.dropFirst().allSatisfy({ $0.depth > 0 })) else { return nil }
        if let stop = tokens.firstIndex(where: {
            $0.kind == .keyword && $0.range.length == 3 && source.substring(with: $0.range) == "..."
        }), tokens.dropFirst(stop + 1).contains(where: { $0.kind != .comment }) {
            return nil
        }
        let rootDepth = headings.isEmpty ? 0 : 1
        let properties = Dictionary(tokens.lazy.filter { $0.kind == .property }
            .map { ($0.range.location, $0.range) }, uniquingKeysWith: { first, _ in first })

        func key(_ entry: Entry) -> Name? {
            guard entry.kind == .property, let range = properties[entry.offset] else { return nil }
            return literal(from: range.location..<NSMaxRange(range), line: entry.line, source: source)
        }

        let versions = entries.filter { $0.depth == rootDepth && key($0)?.text == "version" }
        guard versions.count == 1, let value = versions.first?.valueRange,
              let version = literal(from: value, line: versions[0].line, source: source) else { return nil }
        let versionParts = version.text.split(separator: ".", omittingEmptySubsequences: false)
        guard versionParts.first == "3", (1...3).contains(versionParts.count), versionParts.allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }

        let taskMaps = entries.indices.filter { entries[$0].depth == rootDepth && key(entries[$0])?.text == "tasks" }
        guard taskMaps.count == 1, let start = taskMaps.first, entries[start].valueRange == nil else { return nil }
        let subsequent = entries.dropFirst(start + 1).prefix { $0.depth > rootDepth }
        var declarations: [Definition] = [], calls: [Name] = []

        for task in blocks(at: rootDepth + 1, within: subsequent) {
            guard !cancelled() else { return nil }
            guard let header = task.first, let name = key(header) else { continue }
            var summary: String?
            let fields = blocks(at: rootDepth + 2, within: task.dropFirst()).compactMap { group in
                group.first.flatMap(key).map { ($0.text, group) }
            }
            let fieldCounts = Dictionary(grouping: fields, by: { $0.0 })
            for (label, field) in fields {
                guard fieldCounts[label]?.count == 1, let entry = field.first else { continue }
                if label == "desc", summary == nil, let value = entry.valueRange {
                    let excerpt = EditorDocumentOutline.title(source, start: value.lowerBound, length: value.count)
                    summary = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard label == "deps" || label == "cmds" else { continue }
                if let value = entry.valueRange {
                    if label == "deps", let names = flowDependencies(value, line: entry.line, source: source) {
                        calls += names
                    }
                    continue
                }
                for item in blocks(at: rootDepth + 3, within: field.dropFirst()) {
                    guard let element = item.first, element.kind == .element else { continue }
                    if let range = element.valueRange {
                        if label == "deps", let target = literal(from: range, line: element.line, source: source) {
                            calls.append(target)
                        }
                    } else {
                        let properties = item.dropFirst().filter { $0.depth == rootDepth + 4 && key($0)?.text == "task" }
                        if properties.count == 1, let member = properties.first, let range = member.valueRange,
                           let name = literal(from: range, line: member.line, source: source) {
                            calls.append(name)
                        }
                    }
                }
            }
            declarations.append(.init(name: name, summary: summary))
        }
        guard !cancelled() else { return nil }
        return .init(definitions: declarations, calls: calls)
    }

    static func find(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard let report = read(draft, cancelled: cancelled) else {
            return .unavailable("Open a complete Task v3 draft with a literal tasks block.")
        }
        let call = report.calls.first { $0.contains(caret) }
        let declaration = report.definitions.first(where: { $0.name.contains(caret) })?.name
        guard let selected = direction == .target ? call : call ?? declaration else {
            return .unavailable("Place the cursor on a local task name.")
        }
        let matches = report.definitions.filter { $0.name.text == selected.text }
        guard matches.count == 1, let target = matches.first?.name else {
            return .unavailable("No unique definition for this task in the current draft.")
        }
        let ranges = direction == .target ? [target.range]
            : report.calls.filter { $0.text == selected.text }.map(\.range)
        guard !ranges.isEmpty else { return .unavailable("No recognized calls to this task in the current draft.") }
        return .locations(ranges, named: selected.text, in: draft)
    }

    private static func blocks(at depth: Int, within entries: ArraySlice<Entry>) -> [ArraySlice<Entry>] {
        let starts = entries.indices.filter { entries[$0].depth == depth }
        return zip(starts, starts.dropFirst() + [entries.endIndex]).map { entries[$0..<$1] }
    }

    private static func trimmed(_ range: Range<Int>, source: NSString) -> Range<Int> {
        func whitespace(_ index: Int) -> Bool {
            let unit = source.character(at: index)
            return unit == 13 || EditorLexicalCursor.horizontal(unit)
        }
        var start = range.lowerBound, end = range.upperBound
        while start < end && whitespace(start) { start += 1 }
        while start < end && whitespace(end - 1) { end -= 1 }
        return start..<end
    }

    private static func literal(from range: Range<Int>, line: Int, source: NSString) -> Name? {
        var span = trimmed(range, source: source)
        guard !span.isEmpty, span.count <= 98 else { return nil }
        let first = source.character(at: span.lowerBound)
        if first == 34 || first == 39 {
            guard span.count >= 3, source.character(at: span.upperBound - 1) == first else { return nil }
            span = (span.lowerBound + 1)..<(span.upperBound - 1)
        }
        let location = NSRange(location: span.lowerBound, length: span.count)
        let name = source.substring(with: location)
        guard name.utf8.allSatisfy({
            EditorLexicalCursor.asciiIdentifierContinuation(UInt16($0)) || $0 == 45 || $0 == 46 || $0 == 58
        }), name.split(separator: ":", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) else { return nil }
        return .init(text: name, range: location, line: line)
    }

    private static func flowDependencies(_ range: Range<Int>, line: Int, source: NSString) -> [Name]? {
        let span = trimmed(range, source: source)
        guard (2...4_096).contains(span.count), source.character(at: span.lowerBound) == 91,
              source.character(at: span.upperBound - 1) == 93 else { return nil }
        let end = span.upperBound - 1
        var values: [Name] = [], start = span.lowerBound + 1
        for next in start...end where next == end || source.character(at: next) == 44 {
            let value = start..<next
            if next == end && trimmed(value, source: source).isEmpty { return values }
            guard values.count < 128, let name = literal(from: value, line: line, source: source) else { return nil }
            values.append(name)
            start = next + 1
        }
        return values
    }
}
