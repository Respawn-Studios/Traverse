import Foundation

/// Lists relationship assignments in one draft without resolving installed units or drop-ins.
enum EditorSystemdUnitRelationships {
    enum Group: String, Sendable {
        case ordering = "Ordering"
        case requirement = "Requirements"
        case lifecycle = "Lifecycle"
        case installation = "Installation"
    }

    enum Directive: String, Sendable {
        case after = "After", before = "Before"
        case wants = "Wants", requires = "Requires", conflicts = "Conflicts", requisite = "Requisite", upholds = "Upholds"
        case bindsTo = "BindsTo", partOf = "PartOf", onFailure = "OnFailure", onSuccess = "OnSuccess"
        case joinsNamespaceOf = "JoinsNamespaceOf"
        case propagatesReloadTo = "PropagatesReloadTo", reloadPropagatedFrom = "ReloadPropagatedFrom"
        case propagatesStopTo = "PropagatesStopTo", stopPropagatedFrom = "StopPropagatedFrom"
        case wantedBy = "WantedBy", requiredBy = "RequiredBy", upheldBy = "UpheldBy", also = "Also"

        var group: Group {
            switch self {
            case .after, .before: .ordering
            case .wants, .requires, .conflicts, .requisite, .upholds: .requirement
            case .bindsTo, .partOf, .onFailure, .onSuccess, .joinsNamespaceOf,
                 .propagatesReloadTo, .reloadPropagatedFrom, .propagatesStopTo, .stopPropagatedFrom: .lifecycle
            case .wantedBy, .requiredBy, .upheldBy, .also: .installation
            }
        }
    }

    struct Entry: Sendable, Equatable {
        let directive: Directive
        let unit: String?
        let line: Int
        let offset: Int
    }

    struct Report: Sendable {
        var entries: [Entry] = []
        var hasOmissions = false
    }

    private struct PhysicalLine {
        let number: Int
        let range: NSRange
    }

    private static let maximumEntries = 256
    private static let unitSuffixes = Set(TextSyntaxLanguage.systemdUnitSuffixes)

    static func read(_ text: String) throws -> Report? {
        guard text.utf8.count <= 128 << 10 else { return nil }
        let source = text as NSString
        let lines = EditorLineIndex(text)
        guard lines.contentLineCount <= 8_192 else { return nil }
        var report = Report(), section = ""
        var pending: [PhysicalLine] = []
        for line in 0..<lines.contentLineCount {
            try Task.checkCancellation()
            guard let range = lines.contentRange(at: line) else { continue }
            var start = range.location, end = NSMaxRange(range)
            if start == 0, start < end, source.character(at: start) == 0xfeff { start += 1 }
            if start < end, source.character(at: end - 1) == 13 { end -= 1 }
            while start < end, EditorLexicalCursor.horizontal(source.character(at: start)) { start += 1 }
            if start < end, [35, 59].contains(source.character(at: start)) { continue }
            let continuing = EditorINISyntax.continuesSystemdLine(from: start, to: end) { source.character(at: $0) }
            if continuing { end -= 1 }
            pending.append(.init(number: line + 1, range: .init(location: start, length: end - start)))
            if !continuing {
                try observe(pending, in: source, section: &section, report: &report)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try observe(pending, in: source, section: &section, report: &report)
        return report
    }

    private static func observe(_ lines: [PhysicalLine], in source: NSString, section: inout String,
                                report: inout Report) throws {
        guard let first = lines.first, first.range.length > 0 else { return }
        let header = source.substring(with: first.range).trimmingCharacters(in: .whitespaces)
        if lines.count == 1, header.first == "[" {
            section = header.last == "]" ? String(header.dropFirst().dropLast()) : ""
            return
        }
        guard section == "Unit" || section == "Install" else { return }
        let equal = source.range(of: "=", range: first.range).location
        guard equal != NSNotFound else { return }
        let name = source.substring(with: .init(location: first.range.location, length: equal - first.range.location))
            .trimmingCharacters(in: .whitespaces)
        guard let directive = Directive(rawValue: name), (section == "Install") == (directive.group == .installation) else { return }
        let remaining = maximumEntries - report.entries.count
        var references: [Entry] = [], count = 0
        for (index, line) in lines.enumerated() {
            try Task.checkCancellation()
            var cursor = index == 0 ? equal + 1 : line.range.location
            let end = NSMaxRange(line.range)
            while cursor < end {
                if EditorLexicalCursor.horizontal(source.character(at: cursor)) { cursor += 1; continue }
                let start = cursor
                repeat { cursor += 1 }
                while cursor < end && !EditorLexicalCursor.horizontal(source.character(at: cursor))
                let value = source.substring(with: .init(location: start, length: cursor - start))
                guard isLiteralUnit(value) else {
                    report.hasOmissions = true
                    return
                }
                if count < remaining {
                    references.append(.init(directive: directive, unit: value, line: line.number, offset: start))
                }
                count += 1
            }
        }
        if count == 0, remaining > 0 {
            references.append(.init(directive: directive, unit: nil, line: first.number, offset: first.range.location))
        }
        report.hasOmissions = report.hasOmissions || max(1, count) > remaining
        report.entries.append(contentsOf: references)
    }

    private static func isLiteralUnit(_ value: String) -> Bool {
        guard value.utf8.count <= 255, let dot = value.lastIndex(of: "."), dot != value.startIndex,
              unitSuffixes.contains(String(value[value.index(after: dot)...])) else { return false }
        let name = value[..<dot]
        var hasInstanceMarker = false
        for (index, byte) in name.utf8.enumerated() {
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 58, 95: break
            case 64 where index > 0 && !hasInstanceMarker: hasInstanceMarker = true
            default: return false
            }
        }
        return true
    }
}
