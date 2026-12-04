import AppKit
import FileOperations

struct EditorTextStatistics: Equatable, Sendable {
    struct Counts: Equatable, Sendable {
        var lines = 0
        var words = 0
        var characters = 0
        var bytes = 0
    }

    struct UnicodeSelection: Equatable, Sendable {
        let codePoints: [UInt32]
        let hasMore: Bool

        var displayValue: String {
            let exact = codePoints.map { String(format: "U+%04X", $0) }.joined(separator: "  ")
            return hasMore ? exact + "  …" : exact
        }
    }

    let document: Counts
    let selection: Counts?
    let unicodeSelection: UnicodeSelection?

    static func measure(_ text: String, format: TextDocumentFormat, selected ranges: [NSRange]) throws -> Self {
        try Task.checkCancellation()
        let value = try TextDocumentValue.edited(text, format: format)
        let document = Counts(lines: value.lines, words: try words(in: value.text),
            characters: value.text.count, bytes: value.encoded.count)
        let selected = ranges.filter { $0.length > 0 }.sorted { $0.location < $1.location }
        guard !selected.isEmpty else { return .init(document: document, selection: nil, unicodeSelection: nil) }
        guard selected.count <= 128, value.text.utf16.elementsEqual(text.utf16) else { throw TextDocumentFailure.staleEdit }

        let index = EditorLineIndex(value.text)
        let selectionFormat = TextDocumentFormat(bom: false, lineEnding: format.lineEnding, encoding: format.encoding)
        var selection = Counts(), lastOffset = 0, lastLine = 0
        var unicodeSelection: UnicodeSelection?
        for range in selected {
            try Task.checkCancellation()
            guard range.location >= lastOffset, range.location < index.length, range.length <= index.length - range.location,
                  let span = Range(range, in: value.text), let start = index.location(at: range.location)?.line,
                  let end = index.location(at: NSMaxRange(range) - 1)?.line else { throw TextDocumentFailure.staleEdit }
            let selectedValue = try TextDocumentValue.edited(String(value.text[span]), format: selectionFormat)
            selection.lines += end - max(start, lastLine + 1) + 1
            selection.words += try words(in: selectedValue.text)
            selection.characters += selectedValue.text.count
            selection.bytes += selectedValue.encoded.count
            if selected.count == 1, selection.characters == 1 {
                let shown = Array(value.text[span].unicodeScalars.prefix(9))
                unicodeSelection = .init(codePoints: shown.prefix(8).map(\.value), hasMore: shown.count > 8)
            }
            lastOffset = NSMaxRange(range)
            lastLine = end
        }
        return .init(document: document, selection: selection, unicodeSelection: unicodeSelection)
    }

    private static func words(in text: String) throws -> Int {
        var count = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, _, _, stop in
            if count.isMultiple(of: 128), Task.isCancelled { stop = true }
            else { count += 1 }
        }
        try Task.checkCancellation()
        return count
    }
}

@MainActor final class EditorTextStatisticsPopover: NSViewController {
    let generation: UUID
    let format: TextDocumentFormat
    let ranges: [NSRange]

    init(_ statistics: EditorTextStatistics, generation: UUID, format: TextDocumentFormat, ranges: [NSRange]) {
        self.generation = generation
        self.format = format
        self.ranges = ranges
        super.init(nibName: nil, bundle: nil)

        func label(_ text: String, heading: Bool = false) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = InterfaceMetrics.font(12, weight: heading ? .semibold : .regular)
            if !heading { field.textColor = .secondaryLabelColor }
            return field
        }
        var heading = [label("Document Statistics", heading: true), label("Document", heading: true)]
        if statistics.selection != nil { heading.append(label("Selection", heading: true)) }
        let metrics: [(String, KeyPath<EditorTextStatistics.Counts, Int>)] = [
            ("Lines", \.lines), ("Words", \.words), ("Characters", \.characters), ("Saved bytes", \.bytes)
        ]
        let rows = [heading] + metrics.map { title, key in
            var row = [label(title), label(statistics.document[keyPath: key].formatted())]
            if let selected = statistics.selection { row.append(label(selected[keyPath: key].formatted())) }
            return row
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = InterfaceMetrics.points(6)
        grid.columnSpacing = InterfaceMetrics.points(15)
        for column in 1..<heading.count { grid.column(at: column).xPlacement = .trailing }
        let content = NSStackView(views: [grid])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = InterfaceMetrics.points(6)
        if let unicode = statistics.unicodeSelection {
            let entry = NSTextField(wrappingLabelWithString: unicode.displayValue)
            entry.font = .monospacedSystemFont(ofSize: InterfaceMetrics.points(11), weight: .regular)
            entry.textColor = .secondaryLabelColor
            entry.isSelectable = true
            entry.preferredMaxLayoutWidth = max(grid.fittingSize.width, InterfaceMetrics.points(240))
            entry.setAccessibilityLabel("Selected Unicode code points")
            content.setCustomSpacing(InterfaceMetrics.points(12), after: grid)
            content.addArrangedSubview(label("Unicode", heading: true))
            content.addArrangedSubview(entry)
        }
        let inset = InterfaceMetrics.points(14)
        let fitted = content.fittingSize
        view = NSView(frame: .init(x: 0, y: 0, width: fitted.width + 2 * inset, height: fitted.height + 2 * inset))
        view.setAccessibilityIdentifier("editor-document-statistics")
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: view.topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -inset)
        ])
    }

    required init?(coder: NSCoder) { nil }
}
