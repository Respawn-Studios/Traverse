import Foundation
@_spi(ApplicationOwnership) import FileOperations

/// Reads notebook source cells from an open draft. The projected contents have
/// no kernel, saved output, attachment, external resource or executable view.
enum EditorNotebookPreview {
    private typealias Block = EditorDocumentPreview.Block
    private static let maximumCells = 128
    private static let maximumSourceUnits = 64 << 10
    private static let maximumBlocks = 512
    private static let limitMessage = "This notebook has too much cell source to preview."
    private static let invalidMessage = "This draft isn’t a supported version 4 Jupyter notebook."

    struct Presentation: Sendable {
        let outline: EditorDocumentOutline
        let preview: EditorDocumentPreview?
    }

    enum CellSource: Sendable {
        case found(index: Int, text: String)
        case noSelectedCell, emptyCell
        case unavailable(String)
    }

    private enum CheckedSource {
        case notebook(Notebook, ranges: [Range<Int>])
        case unavailable(String)
    }

    private struct Notebook: Decodable {
        enum CodingKeys: String, CodingKey {
            case version = "nbformat", minor = "nbformat_minor", cells, metadata
        }

        struct Metadata: Decodable {
            enum CodingKeys: String, CodingKey { case languageInfo = "language_info", kernelspec }
            struct Language: Decodable { let name: String? }
            struct Kernel: Decodable { let language: String? }
            let languageInfo: Language?
            let kernelspec: Kernel?
        }

        struct Cell: Decodable {
            enum CodingKeys: String, CodingKey { case type = "cell_type", source }
            enum Kind: String, Decodable { case code, markdown, raw }
            let kind: Kind
            let source: String

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                kind = try fields.decode(Kind.self, forKey: .type)
                if let text = try? fields.decode(String.self, forKey: .source) { source = text }
                else { source = try fields.decode([String].self, forKey: .source).joined() }
            }
        }

        enum Failure: Error { case version, limit }
        let cells: [Cell]
        let language: TextSyntaxLanguage?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            guard try fields.decode(Int.self, forKey: .version) == 4, try fields.decode(Int.self, forKey: .minor) >= 0
            else { throw Failure.version }
            var entries = try fields.nestedUnkeyedContainer(forKey: .cells)
            guard let count = entries.count, count <= EditorNotebookPreview.maximumCells else { throw Failure.limit }
            var result: [Cell] = []
            var sourceUnits = 0
            while !entries.isAtEnd {
                let cell = try entries.decode(Cell.self)
                sourceUnits += cell.source.utf16.count
                guard sourceUnits <= EditorNotebookPreview.maximumSourceUnits else { throw Failure.limit }
                result.append(cell)
            }
            let metadata = try fields.decodeIfPresent(Metadata.self, forKey: .metadata)
            let name = metadata?.languageInfo?.name ?? metadata?.kernelspec?.language
            language = name.flatMap(EditorNotebookPreview.language(named:))
            cells = result
        }
    }

    static func prepare(_ text: String, cancelled: @Sendable () -> Bool) -> EditorDocumentPreview? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(limitMessage) }
        return preparePresentation(text, lines: EditorLineIndex(text), rendersPreview: true, cancelled: cancelled)?.preview
    }

    static func preparePresentation(_ text: String, lines: EditorLineIndex, rendersPreview: Bool,
                                    cancelled: @Sendable () -> Bool) -> Presentation? {
        func unavailable(_ message: String) -> Presentation {
            .init(outline: .init(availability: .limited, entries: []),
                preview: rendersPreview ? .unavailable(message) : nil)
        }
        let notebook: Notebook, ranges: [Range<Int>]
        switch checkedSource(text, cancelled: cancelled) {
        case .notebook(let value, let locations): (notebook, ranges) = (value, locations)
        case .unavailable(let message): return unavailable(message)
        case nil: return nil
        }
        var entries: [EditorDocumentOutline.Entry] = []
        for (index, cell) in notebook.cells.enumerated() {
            guard !cancelled() else { return nil }
            let range = ranges[index]
            let kind = switch cell.kind {
            case .code: notebook.language.map(\.title) ?? "Code"
            case .markdown: "Markdown"
            case .raw: "Raw text"
            }
            guard let line = lines.location(at: range.lowerBound)?.line
            else { return unavailable(invalidMessage) }
            let title = "Cell \(index + 1) · \(kind)"
            var entry = EditorDocumentOutline.Entry(title: title, line: line, offset: range.lowerBound, depth: 0,
                kind: cell.kind == .markdown ? .heading : .element)
            if let summary = cell.source.split(whereSeparator: \.isNewline)
                .lazy.map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
                entry.headingDetail = "\(title) · \(summary.prefix(56))"
            }
            entries.append(entry)
        }
        let outline = EditorDocumentOutline(availability: .ready, entries: entries)
        guard rendersPreview else { return .init(outline: outline, preview: nil) }
        let preview = render(notebook, entries: entries, ranges: ranges, cancelled: cancelled)
        return cancelled() ? nil : .init(outline: outline, preview: preview)
    }

    static func cellSource(in text: String, selection: NSRange, cancelled: @Sendable () -> Bool) -> CellSource? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(limitMessage) }
        guard Range(selection, in: text) != nil else { return .noSelectedCell }
        switch checkedSource(text, cancelled: cancelled) {
        case .notebook(let notebook, let ranges):
            guard let index = ranges.firstIndex(where: { $0.contains(selection.location) && NSMaxRange(selection) <= $0.upperBound })
            else { return .noSelectedCell }
            let source = notebook.cells[index].source
            return source.isEmpty ? .emptyCell : .found(index: index + 1, text: source)
        case .unavailable(let message): return .unavailable(message)
        case nil: return nil
        }
    }

    private static func checkedSource(_ text: String, cancelled: @Sendable () -> Bool) -> CheckedSource? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= EditorDocumentPreview.maximumBytes else { return .unavailable(limitMessage) }
        let index: LocalJSONStructure.ObjectArrayRanges
        do {
            index = try withoutActuallyEscaping(cancelled) {
                try LocalJSONStructure.objectRanges(forArray: "cells", in: text, maximumCount: maximumCells, cancelled: $0)
            }
        } catch { return nil }
        let ranges: [Range<Int>]
        switch index {
        case .ranges(let values): ranges = values
        case .limit: return .unavailable(limitMessage)
        case .invalidDocument: return .unavailable(invalidMessage)
        }
        let notebook: Notebook
        do { notebook = try JSONDecoder().decode(Notebook.self, from: Data(text.utf8)) }
        catch Notebook.Failure.limit { return .unavailable(limitMessage) }
        catch { return .unavailable(invalidMessage) }
        guard ranges.count == notebook.cells.count else { return .unavailable(invalidMessage) }
        for cell in notebook.cells {
            guard !cancelled() else { return nil }
            guard cell.source.unicodeScalars.allSatisfy({ [9, 10, 13].contains($0.value) || !CharacterSet.controlCharacters.contains($0) })
            else { return .unavailable("This notebook contains unsupported control characters in cell source.") }
        }
        return cancelled() ? nil : .notebook(notebook, ranges: ranges)
    }

    private static func render(_ notebook: Notebook, entries: [EditorDocumentOutline.Entry], ranges: [Range<Int>],
                               cancelled: @Sendable () -> Bool) -> EditorDocumentPreview? {
        var blocks: [Block] = [], runs = 0
        for (index, cell) in notebook.cells.enumerated() {
            guard !cancelled() else { return nil }
            let entry = entries[index], range = ranges[index]
            blocks.append(.init(kind: .heading(3), sourceLine: entry.line,
                listDepth: 0, quoteDepth: 0, listMarker: nil, spans: [.init(text: entry.title)],
                sourceOffset: entry.offset, sourceRange: range))
            let cellBlocks: [Block]
            if cell.kind == .markdown {
                switch EditorMarkdownPreview.prepare(cell.source, cancelled: cancelled) {
                case .document(let values):
                    cellBlocks = values.map { value in
                        .init(kind: value.kind, sourceLine: nil, listDepth: value.listDepth, quoteDepth: value.quoteDepth,
                              listMarker: value.listMarker, spans: value.spans, columnAlignments: value.columnAlignments, codeTokens: value.codeTokens)
                    }
                case .unavailable: return .unavailable("A Markdown cell could not be previewed.")
                case nil: return nil
                }
            } else {
                var tokens: [TextSyntaxToken] = []
                if cell.kind == .code, let language = notebook.language,
                   case .tokens(let styled) = TextSyntax.color(cell.source, language: language, cancelled: cancelled) { tokens = styled }
                cellBlocks = [.init(kind: .code, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil,
                                    spans: [.init(text: cell.source)], codeTokens: tokens)]
            }
            runs += 1 + cellBlocks.reduce(0) { $0 + $1.spans.count + $1.codeTokens.count }
            guard blocks.count + cellBlocks.count <= maximumBlocks, runs <= EditorDocumentPreview.maximumRuns else {
                return .unavailable(limitMessage)
            }
            blocks += cellBlocks
        }
        if blocks.isEmpty {
            blocks = [.init(kind: .paragraph, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil,
                            spans: [.init(text: "This notebook has no cells.")])]
        }
        return cancelled() ? nil : .document(blocks)
    }

    private static func language(named name: String) -> TextSyntaxLanguage? {
        guard name.utf8.count <= 32 else { return nil }
        let key = name.lowercased()
        if key == "python3" || key == "ipython" { return .python }
        return TextSyntaxLanguage.allCases.first { $0 != .plain && $0.rawValue.lowercased() == key }
    }
}
