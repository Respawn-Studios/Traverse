import Foundation
@_spi(ApplicationOwnership) import FileOperations

/// An inert, bounded preview of an open draft. Spans carry styles and text,
/// never executable content, attachments or URLs.
enum EditorDocumentPreview: Sendable {
    static let maximumBytes = 128 << 10
    static let maximumRuns = 4_096

    enum Format: Equatable, Sendable {
        case markdown, notebook, html, csv, tsv, json, jsonc, jsonLines, xml, propertyList, toml, ini, editorConfig, yaml, gitIgnore, gitAttributes, javaProperties, appleStrings, xcodeProject, makefile, justfile, meson, kdl

        init?(_ language: TextSyntaxLanguage?) {
            switch language {
            case .markdown: self = .markdown
            case .html: self = .html
            case .csv: self = .csv
            case .tsv: self = .tsv
            case .json: self = .json
            case .jsonc: self = .jsonc
            case .jsonLines: self = .jsonLines
            case .xml: self = .xml
            case .toml: self = .toml
            case .ini: self = .ini
            case .editorConfig: self = .editorConfig
            case .yaml: self = .yaml
            case .gitIgnore: self = .gitIgnore
            case .gitAttributes: self = .gitAttributes
            case .javaProperties: self = .javaProperties
            case .appleStrings: self = .appleStrings
            case .xcodeProject: self = .xcodeProject
            case .makefile: self = .makefile
            case .justfile: self = .justfile
            case .meson: self = .meson
            case .kdl: self = .kdl
            default: return nil
            }
        }

        func supports(_ language: TextSyntaxLanguage) -> Bool {
            switch self {
            case .propertyList: language == .xml
            case .notebook: language == .json
            default: Self(language) == self
            }
        }

        var name: String {
            switch self {
            case .markdown: "Markdown"
            case .notebook: "Notebook"
            case .html: "HTML"
            case .csv: "CSV"
            case .tsv: "TSV"
            case .json: "JSON"
            case .jsonc: "JSONC"
            case .jsonLines: "JSON Lines"
            case .xml: "XML"
            case .propertyList: "Property List"
            case .toml: "TOML"
            case .ini: "INI"
            case .editorConfig: "EditorConfig"
            case .yaml: "YAML"
            case .gitIgnore: "Git Ignore"
            case .gitAttributes: "Git Attributes"
            case .javaProperties: "Java Properties"
            case .appleStrings: "Apple Strings"
            case .xcodeProject: "Xcode Project"
            case .makefile: "Makefile"
            case .justfile: "Justfile"
            case .meson: "Meson"
            case .kdl: "KDL"
            }
        }
        var title: String {
            if self == .notebook { return "Notebook Source Preview" }
            if self == .yaml { return "YAML Block Structure" }
            if self == .xml { return "XML Element Structure" }
            if self == .gitIgnore || self == .gitAttributes { return name + " Rules" }
            if self == .makefile { return "Makefile Targets" }
            if self == .justfile { return "Justfile Recipes" }
            if self == .appleStrings { return "Strings Table" }
            if self == .xcodeProject { return "Xcode Targets and Configurations" }
            return name + (usesStructure ? " Structure" : " Preview")
        }

        var usesStructure: Bool {
            switch self {
            case .json, .jsonc, .jsonLines, .xml, .propertyList, .toml, .ini, .editorConfig, .yaml, .gitIgnore, .gitAttributes, .javaProperties, .appleStrings, .xcodeProject, .makefile, .justfile, .meson, .kdl: true
            default: false
            }
        }
        var delimiter: EditorDelimitedPreview.Delimiter? {
            switch self {
            case .csv: .comma
            case .tsv: .tab
            default: nil
            }
        }
    }

    case document([Block])
    case unavailable(String)

    struct Span: Sendable {
        static let columnSeparator = Self(text: "\t│\t", isTableSeparator: true)

        let text: String
        var emphasis = InlinePresentationIntent()
        var isReference = false
        var isTableSeparator = false
    }

    struct Block: Sendable {
        struct LineAnchor: Sendable {
            let line: Int
            let bodyOffset: Int
        }

        enum Kind: Sendable, Equatable {
            case paragraph, heading(Int), code, tableRow(header: Bool, table: Int), divider, raw, structure(depth: Int)
        }
        enum JSONRole: Sendable { case value, property }
        let kind: Kind
        let sourceLine: Int?
        let listDepth: Int
        let quoteDepth: Int
        let listMarker: String?
        var spans: [Span] = []
        var columnAlignments: [PresentationIntent.TableColumn.Alignment] = []
        var codeTokens: [TextSyntaxToken] = []
        var lineAnchors: [LineAnchor] = []
        var sourceOffset: Int?
        var sourceRange: Range<Int>?
        var jsonRole: JSONRole?
        var propertyListBoolean: EditorPropertyListStructure.BooleanValue?
        var tableIdentity: Int? {
            if case .tableRow(_, let table) = kind { return table }
            return nil
        }

        static func structure(depth: Int, line: Int?, offset: Int, spans: [Span], jsonRole: JSONRole? = nil,
                              propertyListBoolean: EditorPropertyListStructure.BooleanValue? = nil) -> Self {
            .init(kind: .structure(depth: depth), sourceLine: line, listDepth: 0, quoteDepth: 0,
                  listMarker: nil, spans: spans, sourceOffset: offset, jsonRole: jsonRole, propertyListBoolean: propertyListBoolean)
        }
    }

    static func prepare(_ text: String, format: Format, outline: EditorDocumentOutline? = nil, syntax: TextSyntaxResult? = nil,
                        encoding: TextDocumentFormat.Encoding = .utf8, cancelled: @Sendable () -> Bool) -> Self? {
        guard !cancelled() else { return nil }
        guard text.utf8.count <= maximumBytes else { return .unavailable("\(format.title) supports drafts up to 128 KiB.") }
        switch format {
        case .markdown: return EditorMarkdownPreview.prepare(text, cancelled: cancelled)
        case .notebook: return EditorNotebookPreview.prepare(text, cancelled: cancelled)
        case .html: return EditorHTMLPreview.prepare(text, cancelled: cancelled)
        case .propertyList: return EditorPropertyListStructure.prepare(text, outline: outline, encoding: encoding, cancelled: cancelled)
        case .xml: return outlineStructure(text, as: .xml, outline: outline, syntax: syntax, cancelled: cancelled)
        case .gitIgnore: return outlineStructure(text, as: .gitIgnore, outline: outline, syntax: syntax, cancelled: cancelled)
        case .gitAttributes: return outlineStructure(text, as: .gitAttributes, outline: outline, syntax: syntax, cancelled: cancelled)
        case .javaProperties: return outlineStructure(text, as: .javaProperties, outline: outline, syntax: syntax, cancelled: cancelled)
        case .appleStrings: return outlineStructure(text, as: .appleStrings, outline: outline, syntax: syntax, cancelled: cancelled)
        case .xcodeProject: return outlineStructure(text, as: .xcodeProject, outline: outline, syntax: syntax, cancelled: cancelled)
        case .makefile:
            let rules = outline ?? EditorBuildSyntax.prepare(text, language: .makefile, lines: .init(text), cancelled: cancelled).1
            return outlineStructure(text, as: .makefile, outline: rules, cancelled: cancelled)
        case .justfile:
            let declarations = outline ?? EditorJustfileSyntax.prepare(text, lines: .init(text), cancelled: cancelled).1
            return outlineStructure(text, as: .justfile, outline: declarations, cancelled: cancelled)
        case .meson:
            return outlineStructure(text, as: .meson, outline: outline, syntax: syntax, cancelled: cancelled)
        case .kdl: return outlineStructure(text, as: .kdl, outline: outline, syntax: syntax, cancelled: cancelled)
        case .toml, .ini:
            return outlineStructure(text, as: format == .toml ? .toml : .ini,
                outline: outline, syntax: syntax, cancelled: cancelled)
        case .editorConfig: return outlineStructure(text, as: .editorConfig, outline: outline, syntax: syntax, cancelled: cancelled)
        case .yaml:
            guard case .tokens(let tokens) = syntax ?? TextSyntax.color(text, language: .yaml, cancelled: cancelled) else {
                return cancelled() ? nil : .unavailable("This draft exceeds the structure preview limit.")
            }
            let blockOutline = EditorYAMLBlockStructure.read(text as NSString, lines: EditorLineIndex(text),
                tokens: tokens, cancelled: cancelled)
            return outlineStructure(text, as: .yaml, outline: blockOutline, cancelled: cancelled)
        case .json, .jsonc, .jsonLines:
            return withoutActuallyEscaping(cancelled) {
                jsonStructure(text, format: format, outline: outline, syntax: syntax, cancelled: $0)
            }
        case .csv, .tsv:
            guard let delimiter = format.delimiter else { return nil }
            return EditorDelimitedPreview.prepare(text, delimiter: delimiter, cancelled: cancelled)?.preview
        }
    }

    private static func outlineStructure(_ text: String, as language: TextSyntaxLanguage,
                                         outline prepared: EditorDocumentOutline?, syntax: TextSyntaxResult? = nil,
                                         cancelled: @Sendable () -> Bool) -> Self? {
        let source = text as NSString
        let outline = prepared ?? EditorDocumentOutline.prepare(text: text,
            syntax: syntax ?? TextSyntax.color(text, language: language, cancelled: cancelled), language: language,
            lines: EditorLineIndex(text), cancelled: cancelled)
        guard !cancelled() else { return nil }
        let issue = [.xml, .appleStrings, .javaProperties, .editorConfig].contains(language) ? outline.diagnostic : nil
        if outline.entries.isEmpty, outline.availability != .ready, issue == nil {
            if language == .xcodeProject { return .unavailable("No complete Xcode targets or configurations could be read.") }
            return .unavailable(language == .yaml ? "No recognizable YAML block entries." : "This draft exceeds the structure preview limit.")
        }
        var blocks: [Block] = []
        for entry in outline.entries {
            guard !cancelled() else { return nil }
            let label: String
            if entry.kind == .heading, language != .yaml, language != .meson {
                let array = language == .toml && entry.offset + 1 < source.length && source.character(at: entry.offset + 1) == 91
                label = array ? "[[\(entry.title)]]" : "[\(entry.title)]"
            } else { label = language == .xcodeProject ? entry.displayTitle : entry.title }
            var spans: [Span] = [.init(text: label, emphasis: .stronglyEmphasized)]
            if let detail = entry.headingDetail, language != .xcodeProject, language != .xml { spans.append(.init(text: "  " + detail)) }
            if let range = entry.valueRange, language != .meson {
                let raw = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if language == .xml {
                    let visible = raw.prefix(160)
                    if !visible.isEmpty {
                        let excerpt = String(visible.map { $0.isNewline || $0 == "\t" ? " " : $0 })
                        spans.append(.init(text: "  " + excerpt + (visible.endIndex != raw.endIndex ? "…" : "")))
                    }
                } else {
                    let visible = raw.prefix { !$0.isNewline }.prefix(160)
                    let value: String
                    if language == .editorConfig && raw.lowercased() == "unset" { value = "unset · Clears the inherited value" }
                    else if raw.isEmpty { value = language == .toml ? "Value incomplete" : "Empty value" }
                    else { value = String(visible) + (visible.endIndex != raw.endIndex ? "…" : "") }
                    spans.append(.init(text: "  " + value))
                }
            } else if language == .gitIgnore {
                spans.append(.init(text: entry.title.hasPrefix("!") ? "  Negated pattern" : "  Ignore pattern"))
            } else if language == .appleStrings {
                spans.append(.init(text: "  Uses key as value"))
            } else if entry.kind == .property, language == .toml {
                spans.append(.init(text: "  Value incomplete"))
            }
            blocks.append(.structure(depth: entry.depth, line: entry.line, offset: entry.offset, spans: spans))
        }
        if let issue {
            let spans: [Span] = [
                .init(text: "Line \(issue.line)  ", emphasis: .stronglyEmphasized),
                .init(text: issue.message, emphasis: .emphasized)]
            blocks.append(blocks.isEmpty || [.appleStrings, .javaProperties, .editorConfig].contains(language)
                ? .structure(depth: 0, line: issue.line, offset: issue.offset, spans: spans)
                : .init(kind: .paragraph, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil, spans: spans))
        } else if outline.availability == .limited {
            let notice: String = switch language {
            case .yaml: "Showing recognizable block entries."
            case .xml: "Showing recognizable elements."
            case .gitIgnore, .gitAttributes: "Showing the first \(outline.entries.count) patterns."
            case .makefile: "Showing recognizable targets."
            case .justfile: "Showing recognizable Justfile declarations."
            case .xcodeProject: "Showing recognizable targets and configurations."
            default: "Showing the statements that could be read."
            }
            blocks.append(.init(kind: .paragraph, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil,
                spans: [.init(text: notice, isReference: true)]))
        }
        return .document(blocks)
    }

    private static func jsonStructure(_ text: String, format: Format, outline: EditorDocumentOutline?, syntax: TextSyntaxResult?,
                                      cancelled: @escaping @Sendable () -> Bool) -> Self? {
        if format != .jsonLines && text.utf8.allSatisfy({ EditorLexicalCursor.white(UInt16($0)) }) { return .document([]) }
        let structure: LocalJSONStructure.Result
        do {
            structure = try format == .jsonLines
                ? LocalJSONStructure.readLines(text, cancelled: cancelled)
                : LocalJSONStructure.read(text, allowsComments: format == .jsonc, cancelled: cancelled)
        } catch { return nil }
        switch structure {
        case .invalidDocument(let issue):
            let language: TextSyntaxLanguage = format == .jsonc ? .jsonc : .json
            let prepared = outline ?? EditorDocumentOutline.prepare(text: text,
                syntax: syntax ?? TextSyntax.color(text, language: language, cancelled: cancelled),
                language: language, lines: .init(text), cancelled: cancelled)
            guard !cancelled() else { return nil }
            let finding = Block.structure(depth: 0, line: issue.line, offset: issue.offset, spans: [
                .init(text: "Line \(issue.line)  ", emphasis: .stronglyEmphasized),
                .init(text: issue.message, emphasis: .emphasized)])
            let keys = prepared.entries.filter { $0.kind == .property }.map {
                Block.structure(depth: 0, line: $0.line, offset: $0.offset,
                                spans: [.init(text: $0.title, emphasis: .stronglyEmphasized)])
            }
            guard !keys.isEmpty else { return .document([finding]) }
            let notice = Block(kind: .paragraph, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil,
                spans: [.init(text: "Showing the issue and recognizable keys. Fix the draft to see the full structure.", isReference: true)])
            return .document([notice] + (keys + [finding]).sorted { ($0.sourceOffset ?? 0) < ($1.sourceOffset ?? 0) })
        case .limit:
            return .unavailable("This draft exceeds the structure preview limit.")
        case .structure(let rows, let incomplete):
            let index = EditorLineIndex(text)
            var blocks: [Block] = []
            for row in rows {
                if cancelled() { return nil }
                let value: Span = switch row.value {
                case .object(let count): .init(text: "Object · \(count) " + (count == 1 ? "property" : "properties"))
                case .array(let count): .init(text: "Array · \(count) " + (count == 1 ? "item" : "items"))
                case .literal(let text): .init(text: text)
                case .recordProblem(let message): .init(text: message, emphasis: .emphasized)
                }
                let label = row.name.map { [Span(text: $0 + "  ", emphasis: .stronglyEmphasized)] } ?? []
                let role: Block.JSONRole? = format == .jsonLines ? nil : (row.isProperty ? .property : .value)
                blocks.append(.structure(depth: row.depth, line: index.location(at: row.sourceOffset)?.line,
                    offset: row.sourceOffset, spans: label + [value], jsonRole: role))
            }
            if incomplete {
                blocks.append(.init(kind: .paragraph, sourceLine: nil, listDepth: 0, quoteDepth: 0, listMarker: nil,
                    spans: [.init(text: "Showing the first \(rows.count) values.", isReference: true)]))
            }
            return .document(blocks)
        }
    }
}
